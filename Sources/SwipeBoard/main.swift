import AppKit
import Carbon
import SwipeCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var panel: KeyboardPanel!
    private var controller: InputController!
    private var hotKey: HotKey?
    private var statusItem: NSStatusItem!
    private let inputSource = InputSourceGuard()

    func applicationDidFinishLaunching(_ note: Notification) {
        guard let recognizer = loadRecognizer() else {
            let alert = NSAlert()
            alert.messageText = "找不到英文词表 words-en.txt"
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        controller = InputController(sink: EventTextSink(), recognizer: recognizer)
        let view = KeyboardView(controller: controller)
        controller.onChange = { [weak view] in view?.needsDisplay = true }
        panel = KeyboardPanel(view: view)

        hotKey = HotKey(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey | optionKey)) { [weak self] in
            self?.toggle()
        }
        setUpStatusItem()

        // 第一次运行会弹出系统授权提示。
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)

        if CommandLine.arguments.contains("--show") { show() }
    }

    private func loadRecognizer() -> SwipeRecognizer? {
        guard let url = Lexicon.defaultURL(), let words = try? Lexicon.load(from: url) else { return nil }
        return SwipeRecognizer(lexicon: words)
    }

    private func setUpStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: "SwipeBoard")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    @objc func toggle() {
        panel.isVisible ? hide() : show()
    }

    func show() {
        controller.reset()
        inputSource.switchToASCII()
        panel.placeOnCurrentScreen()
        panel.orderFrontRegardless()
    }

    func hide() {
        panel.orderOut(nil)
        controller.reset()
        inputSource.restore()
    }

    @objc func pickSize(_ sender: NSMenuItem) {
        var p = panel.placement
        p.width = KeyboardPanel.Placement.presets[sender.tag].1
        panel.setPlacement(p)
    }

    @objc func resetPlacement() {
        panel.setPlacement(KeyboardPanel.Placement())
    }

    @objc func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
}

extension AppDelegate: NSMenuDelegate {
    // 每次打开菜单时重建，权限状态保持最新。
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let toggleItem = NSMenuItem(title: panel.isVisible ? "收起键盘" : "显示键盘", action: #selector(toggle), keyEquivalent: " ")
        toggleItem.keyEquivalentModifierMask = [.control, .option]
        toggleItem.target = self
        menu.addItem(toggleItem)

        let sizeItem = NSMenuItem(title: "大小", action: nil, keyEquivalent: "")
        let sizeMenu = NSMenu()
        let current = panel.placement.width
        for (i, preset) in KeyboardPanel.Placement.presets.enumerated() {
            let item = NSMenuItem(title: "\(preset.0)（屏幕宽度 \(Int(preset.1 * 100))%）", action: #selector(pickSize(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
            item.state = abs(current - preset.1) < 0.01 ? .on : .off
            sizeMenu.addItem(item)
        }
        sizeItem.submenu = sizeMenu
        menu.addItem(sizeItem)
        let resetItem = NSMenuItem(title: "恢复默认大小和位置", action: #selector(resetPlacement), keyEquivalent: "")
        resetItem.target = self
        menu.addItem(resetItem)
        menu.addItem(.separator())
        if AXIsProcessTrusted() {
            menu.addItem(NSMenuItem(title: "辅助功能权限：已授权", action: nil, keyEquivalent: ""))
        } else {
            let item = NSMenuItem(title: "辅助功能权限：未授权（点此打开设置）", action: #selector(openAccessibilitySettings), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "退出 SwipeBoard", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }
}

/// `SwipeBoard --snapshot out.png [word]`：离屏画一张键盘截图（含一次模拟滑动），不需要任何权限。
enum Snapshot {
    final class NullSink: TextSink {
        var text = ""
        func insert(_ s: String) { text += s }
        func deleteBackward(_ n: Int) { text.removeLast(min(n, text.count)) }
        func pressReturn() {}
    }

    static func run(path: String, word: String) -> Int32 {
        guard let url = Lexicon.defaultURL(), let words = try? Lexicon.load(from: url) else { return 1 }
        let sink = NullSink()
        let controller = InputController(sink: sink, recognizer: SwipeRecognizer(lexicon: words))
        let view = KeyboardView(controller: controller)
        let w: CGFloat = 1200
        view.frame = CGRect(x: 0, y: 0, width: w, height: KeyboardView.height(forWidth: w))
        var rng = SeededRandom(seed: 3)
        view.simulateSwipe(units: SwipeSynth.path(for: word, noise: 0.2, rng: &rng))
        print("模拟滑动 \(word) → 插入 \(sink.text.debugDescription)，候选 \(controller.candidates)")
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return 1 }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return 1 }
        do { try png.write(to: URL(fileURLWithPath: path)) } catch { print(error); return 1 }
        print("已写入 \(path)")
        return 0
    }
}

let args = CommandLine.arguments
if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
    _ = NSApplication.shared
    exit(Snapshot.run(path: args[i + 1], word: i + 2 < args.count ? args[i + 2] : "hello"))
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
