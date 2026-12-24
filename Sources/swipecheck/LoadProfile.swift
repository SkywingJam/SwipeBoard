import Foundation
import Darwin
import SwipeCore

/// `swipecheck --load-profile 资源目录 [--json 输出文件]`：按 App 启动的顺序从 App 包的资源目录
/// （`SwipeBoard.app/Contents/Resources`）加载中英文解码器，报出每一步的内存、耗时、各数组的字节数，
/// 以及第一笔和稳定后的识别耗时。每次用新进程跑：峰值和第一笔都只有一次。
/// 最后模拟系统内存紧张：每笔之前把映射文件的页全部赶出内存，识别时从磁盘读回，和同一笔不赶时比。
func runLoadProfile(resources: URL, jsonPath: String?) throws {
    var m: [String: Double] = [:]
    // 轨迹等加载量完再生成：先分配再释放的内存会被加载重新用上，phys_footprint 不会如实加回来。
    let base = MemoryNow()
    func step(_ name: String) {
        let now = MemoryNow()
        print(String(format: "  %@ 占用 %6.2f MB，峰值 %6.2f；脏页 %6.2f（其中 malloc %6.2f），映射文件在内存 %6.2f；malloc 在用 %6.2f",
                     name.padding(toLength: 14, withPad: " ", startingAt: 0), now.footprint, now.peak,
                     now.dirty, now.mallocDirty, now.fileResident, now.mallocInUse))
    }
    print("[加载] \(resources.path)")
    step("加载前")
    func ms(_ t: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds - t) / 1_000_000 }

    var t = DispatchTime.now().uptimeNanoseconds
    let en = try Lexicon.loadDecoder(named: "words-en", resourceDirectory: resources, sourceDirectory: nil)
    m["load_en_ms"] = ms(t)
    step("英文词表")
    t = DispatchTime.now().uptimeNanoseconds
    try Lexicon.installBigrams(named: "bigrams-en", into: en, resourceDirectory: resources, sourceDirectory: nil)
    m["load_bigrams_ms"] = ms(t)
    step("英文二元组")
    t = DispatchTime.now().uptimeNanoseconds
    let zh = try Lexicon.loadDecoder(named: "pinyin-zh", resourceDirectory: resources, sourceDirectory: nil)
    m["load_zh_ms"] = ms(t)
    step("拼音词表")
    m["load_ms"] = m["load_en_ms"]! + m["load_bigrams_ms"]! + m["load_zh_ms"]!
    let loaded = MemoryNow()
    m["loaded_mb"] = loaded.footprint - base.footprint
    m["peak_mb"] = loaded.peak - base.footprint
    m["loaded_dirty_mb"] = loaded.dirty - base.dirty
    m["malloc_in_use_mb"] = loaded.mallocInUse - base.mallocInUse
    m["file_resident_mb"] = loaded.fileResident - base.fileResident

    print("[识别]")
    let enStrokes = try makePerfStrokes(lang: "en", name: "words-en", joiner: " ")
    let zhStrokes = try makePerfStrokes(lang: "zh", name: "pinyin-zh", joiner: "")
    for (lang, decoder, strokes) in [("en", en, enStrokes), ("zh", zh, zhStrokes)] {
        var times: [Double] = []
        for round in 0..<3 {
            for (k, c) in strokes.enumerated() {
                let context = lang == "en" && k > 0 ? strokes[k - 1].0.split(separator: " ").last.map(String.init) : nil
                t = DispatchTime.now().uptimeNanoseconds
                _ = decoder.recognize(c.1, limit: 3, context: context, times: c.2)
                let d = ms(t)
                if round == 0, k == 0 { m["\(lang)_first_ms"] = d }
                if round > 0 { times.append(d) }
            }
        }
        // 第一笔的轨迹稳定后再识别的耗时，和第一笔直接比。
        let again = (0..<9).map { _ -> Double in
            t = DispatchTime.now().uptimeNanoseconds
            _ = decoder.recognize(strokes[0].1, limit: 3, context: nil, times: strokes[0].2)
            return ms(t)
        }.sorted()[4]
        m["\(lang)_first_again_ms"] = again
        times.sort()
        m["\(lang)_p50_ms"] = times[times.count / 2]
        m["\(lang)_p95_ms"] = times[Int(Double(times.count) * 0.95)]
    }
    step("识别之后")
    let files = try ["words-en", "bigrams-en", "pinyin-zh"].map { try EvictableFile(resources.appendingPathComponent("\($0).bin")) }
    for (lang, decoder, strokes) in [("en", en, enStrokes), ("zh", zh, zhStrokes)] {
        var cold: [Double] = [], extra: [Double] = []
        for k in stride(from: 0, to: strokes.count, by: 10) {
            func once() -> Double {
                t = DispatchTime.now().uptimeNanoseconds
                _ = decoder.recognize(strokes[k].1, limit: 3, context: lang == "en" ? "the" : nil, times: strokes[k].2)
                return ms(t)
            }
            files.forEach { $0.evict() }
            if k == 0 { m["evicted_file_mb"] = MemoryNow().fileResident - base.fileResident }
            let first = once()
            cold.append(first)
            extra.append(first - min(once(), once()))
        }
        cold.sort(); extra.sort()
        m["\(lang)_cold_p50_ms"] = cold[cold.count / 2]
        m["\(lang)_cold_max_ms"] = cold.last!
        m["\(lang)_cold_extra_p50_ms"] = extra[extra.count / 2]
    }
    m["after_decode_mb"] = MemoryNow().footprint - base.footprint
    m["after_decode_dirty_mb"] = MemoryNow().dirty - base.dirty
    t = DispatchTime.now().uptimeNanoseconds
    malloc_zone_pressure_relief(nil, 0)
    m["relief_ms"] = ms(t)
    step("归还空闲页")
    let relieved = MemoryNow()
    m["relieved_mb"] = relieved.footprint - base.footprint
    m["relieved_dirty_mb"] = relieved.dirty - base.dirty
    // 归还之后的第一笔要重新要内存。
    t = DispatchTime.now().uptimeNanoseconds
    _ = en.recognize(enStrokes[0].1, limit: 3, context: nil, times: enStrokes[0].2)
    m["en_after_relief_ms"] = ms(t)

    print("[数组]")
    for (name, decoder) in [("英文", en), ("拼音", zh)] {
        var total = 0
        for c in decoder.storageReport {
            total += c.bytes
            print("  \(name) \(c.name.padding(toLength: 16, withPad: " ", startingAt: 0)) \(String(format: "%8d 项 %8.1f KB", c.count, Double(c.bytes) / 1024))")
        }
        print(String(format: "  %@ 合计 %.2f MB", name, Double(total) / 1_048_576))
        m["arrays_mb", default: 0] += Double(total) / 1_048_576
    }
    print("[数字]")
    for (k, v) in m.sorted(by: { $0.key < $1.key }) { print(String(format: "  %-20@ %8.2f", k as NSString, v)) }
    if let jsonPath {
        try JSONSerialization.data(withJSONObject: m, options: [.sortedKeys, .prettyPrinted])
            .write(to: URL(fileURLWithPath: jsonPath))
    }
}

/// 把一个文件的缓存页全部赶出内存，别的映射里的也一样。私有映射的 msync 不管用，要另开一份共享映射。
private struct EvictableFile {
    private let start: UnsafeMutableRawPointer, length: Int
    init(_ url: URL) throws {
        let data = try FileHandle(forReadingFrom: url)
        length = Int(try data.seekToEnd())
        start = mmap(nil, length, PROT_READ, MAP_SHARED, data.fileDescriptor, 0)
        guard start != MAP_FAILED else { throw CocoaError(.fileReadUnknown) }
    }
    func evict() { msync(start, length, MS_INVALIDATE) }
}

/// 某一刻的内存，单位 MB。占用（phys_footprint）和“活动监视器”同一口径，但被释放又重新用上的 malloc 页可能漏算，
/// 所以另把各内存区的脏页（含压缩、换出的）加起来。映射文件的干净页不算占用，记在 fileResident。
struct MemoryNow {
    let footprint: Double, peak: Double, fileResident: Double, mallocInUse: Double
    let dirty: Double, mallocDirty: Double

    init() {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)

        var all = 0, malloc = 0
        var address: mach_vm_address_t = 0, size: mach_vm_size_t = 0, depth: natural_t = 0
        while true {
            var region = vm_region_submap_info_data_64_t()
            var n = mach_msg_type_number_t(MemoryLayout<vm_region_submap_info_data_64_t>.size / MemoryLayout<natural_t>.size)
            let kr = withUnsafeMutablePointer(to: &region) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) {
                    mach_vm_region_recurse(mach_task_self_, &address, &size, &depth, $0, &n)
                }
            }
            guard kr == KERN_SUCCESS else { break }
            if region.is_submap != 0 { depth += 1; continue }
            // 系统共享库的数据页（共享区里的）每个进程都有，不算。
            if region.share_mode != UInt8(SM_SHARED), depth == 0 {
                let pages = Int(region.pages_dirtied) + Int(region.pages_swapped_out)
                all += pages
                if (1...12).contains(region.user_tag) || region.user_tag == UInt32(VM_MEMORY_MALLOC_NANO) { malloc += pages }
            }
            address += size
        }
        func mb<T: BinaryInteger>(_ n: T) -> Double { Double(n) / 1_048_576 }
        footprint = mb(info.phys_footprint)
        peak = mb(info.ledger_phys_footprint_peak)
        fileResident = mb(info.external)
        mallocInUse = mb(stats.size_in_use)
        dirty = mb(all * Int(vm_kernel_page_size))
        mallocDirty = mb(malloc * Int(vm_kernel_page_size))
    }
}
