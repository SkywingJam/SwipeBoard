# SwipeBoard

**English** · [简体中文](README.zh-CN.md)

An on-screen swipe keyboard for macOS, built for a Mac connected to a TV and used from the sofa with nothing but a trackpad.

A large QWERTY keyboard floats on screen. Press and drag on the trackpad (or three-finger drag) across the letters of a word in one stroke; SwipeBoard recognizes it and types it into the current app. You can also tap keys. English comes out as words; for Chinese you swipe Pinyin and macOS's built-in Pinyin input source turns it into characters.

## Features

- **Swipe typing**: one word per stroke, or several words in one stroke (`whatis` → `what is`, `wode` → 我的). English uses the previous word to predict the next one. Recognition runs in the background, so the keyboard stays smooth (measured at 100 Hz with almost no dropped frames).
- **Chinese**: swipe Pinyin; the system "Pinyin – Simplified" input source converts it. Its candidates appear on the keyboard numbered 1–0; tap one or press its number.
- **Candidates**: three suggestions per stroke, tap to replace. Backspace removes the whole word you just swiped.
- **Learns your words** (can be turned off): words and Pinyin you pick or correct to rank higher over time, including English words missing from the list such as names. Stored only on this Mac; nothing is learned in password fields.
- **Editing gestures** (like Gboard):
  - Hold space and slide left or right to move the cursor.
  - Hold backspace and slide left to select words to delete (highlighted live in the text field); release to delete. The undo button at the left end of the candidate bar undoes it, then turns into redo.
- **Voice input**: the microphone button at the right end of the candidate bar starts and stops dictation with macOS Dictation or [Handy](https://handy.computer) (choose in Settings). SwipeBoard only triggers the tool; it never records audio itself.
- **Look**: follows the system appearance — dark frosted glass in Dark Mode, a light keyboard in Light Mode.
- **Big-screen mode** (for TVs, off by default): the key under the pointer lifts up, a bubble shows the current top suggestion while you swipe, tapped letters pop up enlarged, text can be made larger, and there is a high-contrast style (black, bold, yellow accents). It remembers its own keyboard size and position.
- **Show and hide**:
  - `⌃⌥Space`, a four-finger tap on the trackpad, the menu bar icon, or the − button at the keyboard's top-left (hide only).
  - Drag the keyboard past the left or right edge of the screen, or flick it sideways, to tuck it into a small edge icon; click the icon to bring it back.
  - Hides automatically while the front app is full screen (e.g. watching a video) and comes back afterwards.
  - Optional *Follow the text field* (Settings): clicking into a text field shows the keyboard right next to it without covering it, and it hides again when you leave the field.
- **Size and position**: drag the top bar to move; drag the top-right grip to resize (the grip follows the pointer). Size presets from 25% to 80% of the screen width are in the menu. Stored as a fraction of the screen, so it carries over to a TV.
- **Settings window**: general options, big-screen mode, permissions and data in one place; on first run it explains and requests the Accessibility permission.
- **Interface language**: English or Chinese, following the system language.
- **Test bench**: record swipe samples and run typing tests; the full input process is logged to improve recognition.
- **Everyday recording (optional, off by default)**: swipes are recorded on this Mac with personal details removed, to improve recognition. Tapped keys, input in password fields and rare words (such as names) are never recorded.

## Install

Requires macOS 13 or later and the Xcode Command Line Tools (Swift 5.10+).

```sh
git clone https://github.com/SkywingJam/SwipeBoard.git
cd SwipeBoard
scripts/build-app.sh --open
```

The app is built to `build/SwipeBoard.app` and a keyboard icon appears in the menu bar.

On first run, the settings window asks you to turn on SwipeBoard under System Settings → Privacy & Security → Accessibility. SwipeBoard types into other apps by simulating key presses, and reads the system Pinyin candidates, so it needs this permission.

For Chinese, enable the "Pinyin – Simplified" input source in System Settings.

Signing: the script prefers a self-signed code-signing certificate named "SwipeBoard Dev" in your login keychain, so the Accessibility permission survives rebuilds. Without it the app is ad-hoc signed and you have to grant the permission again after every build. See [docs/development.md](docs/development.md) (Chinese) for how to create the certificate.

## Quick reference

| Action | Result |
|---|---|
| Press and drag / three-finger drag across letters | Swipe one or more words |
| Tap a candidate | Replace the word with it (in Chinese mode the large row shows system candidates) |
| Number keys 1–0 | Pick the numbered system candidate while typing Chinese |
| 🌐 key | Switch EN / 中 (the system input source switches too) |
| 🎤 button (candidate bar) | Start / stop dictation |
| Tap backspace | Delete the word just swiped, otherwise one character |
| Hold backspace and slide left | Select words to delete; release to delete, slide back to cancel |
| Hold space and slide | Move the cursor |
| Drag the top bar / top-right grip | Move / resize the keyboard |
| Drag past the left or right edge, or flick sideways | Tuck into a small icon |
| `⌃⌥Space`, four-finger tap | Show / hide (expands it when tucked away) |
| − button (top-left) | Hide |

Note: simulated key presses go to the frontmost app. Click the text field you want to type into first.

## Documentation

The project documents are written in Chinese.

- [docs/plan.md](docs/plan.md): direction and design principles
- [docs/status.md](docs/status.md): current features, measured results, to-dos
- [docs/development.md](docs/development.md): code layout, building and signing, tests and evaluation, debug flags, data sources
- [docs/experiments.md](docs/experiments.md): how the recognizer evolved and what each investigation found
- [docs/voice-input.md](docs/voice-input.md): voice input: feasibility study and what is built
- [docs/design/](docs/design/): UI mockups (open in a browser)
- [docs/archive/](docs/archive/): older documents

## Data sources

| File | Source | License |
|---|---|---|
| `Resources/words-en.txt`, `bigrams-en.txt` | Peter Norvig's Google Web word counts `count_1w` / `count_2w`, filtered with FrequencyWords (OpenSubtitles) | Word counts: see norvig.com/ngrams; FrequencyWords content is CC BY-SA 4.0 |
| `Resources/pinyin-zh.txt` | Mainly FrequencyWords `zh_cn_full` (OpenSubtitles), supplemented by jieba `dict.txt`; Pinyin from pypinyin; Traditional → Simplified with OpenCC | CC BY-SA 4.0; jieba and pypinyin are MIT; OpenCC is Apache-2.0 |
| Evaluation only (not in the repo) | FUTO swipe dataset (swipe.futo.org) | MIT |

This is a personal project and has no public release.
