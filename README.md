<p align="center"><img src="docs/images/icon.png" width="112" alt="SwipeBoard icon"></p>

<h1 align="center">SwipeBoard</h1>

**English** · [简体中文](README.zh-CN.md)

<p align="center">
  <img src="docs/images/banner.png" width="820" alt="SwipeBoard: swipe typing for a Mac on the TV, from the sofa">
</p>

**A swipe keyboard for macOS, made for typing on a TV from the sofa, with a trackpad or a mouse.**

A large keyboard floats on screen. Swipe across the letters of a word in one stroke (press and drag with a mouse or trackpad, or three-finger drag) and SwipeBoard types it into the app in front. You can also tap keys. English comes out as words; for Chinese you swipe Pinyin and macOS's own Pinyin input source turns it into characters.

## Highlights

**Typing**
- One word per stroke, or several at once (`whatis` → `what is`, `wode` → 我的).
- Three suggestions after each stroke; tap one to swap it in. Backspace removes the whole word you just swiped.
- After a space or a comma, the candidate bar suggests the next word; tap one to keep going.
- English uses the previous word to guess the next one. On the public FUTO swipe dataset (3,000 strokes) the first suggestion is right 86.9% of the time.
- Learns the words you use, including names and other words missing from its list (can be turned off).

**Chinese**
- Swipe in Pinyin to see the macOS candidates numbered 1–0. Tap a candidate or press its number. Tap Space to pick the first one. In Settings → Big-screen mode → Viewing aids, you can also show the first candidate on the space bar.
- Tap the arrow on the right to expand the candidate list across the keyboard. Tap it again to collapse. Once you finish choosing characters by tapping candidates or Space in SwipeBoard, you can tap successive suggestions. Punctuation fills unused slots.
- Remembers Chinese phrases you type often. Start one again and the rest of it is a suggestion. Turn it off or forget phrases under Frequent Phrases in the menu bar menu.
- System Pinyin is the default. Turn on Independent Chinese in Settings to choose characters from the bundled dictionaries. You can swipe `wancheng` and tap `l` to get 完成了.

**Editing**
- Hold space and slide to move the cursor.
- Hold backspace and slide left to pick words to delete. They are highlighted in the text field, and you release to delete. An undo button (then redo) sits at the left end of the candidate bar.
- Microphone button for dictation with macOS Dictation, [Handy](https://handy.computer) or [Wispr Flow](https://wisprflow.ai).

**Made for the TV**
- Big-screen mode: the key under the pointer lifts up, a bubble shows the current guess while you swipe, tapped letters pop up, text can be larger, and there is a high-contrast style.
- Recognition runs in the background, so swiping stays smooth (measured at 100 Hz with almost no dropped frames).

**Stays out of the way**
- `⌃⌥Space`, a four-finger tap or the menu bar icon shows and hides it; so does the − button in its corner.
- Flick it sideways or drag it past the screen edge to tuck it into a small edge icon.
- Hides while the front app is full screen.
- Optional: *Follow the text field* pops the keyboard up next to the field you click into, without covering it, and hides it when you leave.

## Screenshots

| | |
|:---:|:---:|
| <img src="docs/images/keyboard-light.png" width="400" alt="Light mode"> | <img src="docs/images/keyboard-chinese.png" width="400" alt="Chinese with system candidates"> |
| Light mode follows the system appearance | Chinese: system candidates on the keyboard |
| <img src="docs/images/keyboard-high-contrast.png" width="400" alt="High-contrast big-screen mode"> | <img src="docs/images/follow-text-field.png" width="400" alt="Keyboard placed under a text field"> |
| Big-screen mode, high contrast, key under the pointer lifted | *Follow the text field*: placed right under the field |

## Install

Requires macOS 13 or later.

### Download

Pre-release builds for Apple silicon Macs are on the [Releases](https://github.com/SkywingJam/SwipeBoard/releases) page.

1. Download `SwipeBoard-<version>-arm64.zip`, unzip it and move `SwipeBoard.app` to Applications.
2. Open it. macOS blocks it the first time because the app isn't notarized by Apple: go to System Settings → Privacy & Security, scroll down and click **Open Anyway**.
3. Allow SwipeBoard under System Settings → Privacy & Security → Accessibility when the settings window asks.

Later versions are signed with the same certificate, so updating doesn't ask for the permission again.

### Build from source

Needs the Xcode Command Line Tools (Swift 5.10+).

```sh
git clone https://github.com/SkywingJam/SwipeBoard.git
cd SwipeBoard
scripts/build-app.sh --open
```

The app is built to `build/SwipeBoard.app` and a keyboard icon appears in the menu bar.

- **Accessibility permission**: on first run the settings window asks you to turn on SwipeBoard under System Settings → Privacy & Security → Accessibility. SwipeBoard types into other apps by simulating key presses and reads the system Pinyin candidates, so it needs this.
- **Chinese**: enable the “Pinyin – Simplified” input source in System Settings.
- **Signing**: the build script prefers a self-signed code-signing certificate named “SwipeBoard Dev” in your login keychain, so the permission survives rebuilds. Without it the app is ad-hoc signed and you have to grant the permission again after every build. How to create the certificate: [docs/development.md](docs/development.md) (Chinese).

## Quick reference

| Do this | To |
|---|---|
| Press and drag (or three-finger drag) across letters | Type one or more words |
| Tap a suggestion | Swap the word for it |
| Number keys 1–0 (Chinese) | Pick that system candidate |
| Tap Space with Pinyin candidates on screen | Pick the first candidate |
| 🌐 key | Switch EN / 中 (the system input source switches too) |
| Tap backspace | Delete the word just swiped, otherwise one character |
| Hold backspace, slide left | Pick words to delete; release to delete, slide back to cancel |
| ↩︎ / ↪︎ at the left of the candidate bar | Undo / redo that delete |
| 🎤 at the right of the candidate bar | Start / stop dictation |
| Hold space, slide | Move the cursor |
| Drag the top bar / top-right grip | Move / resize |
| − at the top-left | Hide |
| Flick sideways, or drag past the left or right edge | Tuck into an edge icon |
| `⌃⌥Space`, four-finger tap | Show / hide |

Key presses go to the frontmost app, so click into the text field you want first (or turn on *Follow the text field*).

Size presets (25%–80% of the screen width), big-screen mode and the other options are in the menu bar icon and the settings window. The interface is in English or Chinese, following the system language.

## Privacy

Everything stays on this Mac. SwipeBoard never records audio; the microphone button only starts the dictation tool you chose.

- **Learned words and Chinese phrases** are stored locally and can be cleared in Settings. A phrase is saved to disk once you have typed it twice. Nothing is learned in password fields.
- **Everyday recording** is off by default. When on, it keeps swipe paths and the inferred words to improve recognition. It never keeps tapped keys, input in password fields, rare words such as names, the app, the surrounding text or the time.

## Documentation

The project documents are in Chinese.

- [docs/plan.md](docs/plan.md): direction and design principles
- [docs/status.md](docs/status.md): current features, measured results, to-dos
- [docs/development.md](docs/development.md): code layout, building and signing, tests and evaluation, debug flags
- [docs/experiments.md](docs/experiments.md): how the recognizer evolved and what each investigation found
- [docs/voice-input.md](docs/voice-input.md): voice input, the study and what was built
- [docs/design/](docs/design/): UI mockups (open in a browser)

## Data sources

| File | Source | License |
|---|---|---|
| `Resources/words-en.txt` | Word frequencies from [wordfreq](https://github.com/rspeer/wordfreq) by Robyn Speer (`large_en`, which combines Wikipedia, OpenSubtitles and SUBTLEX subtitles, NewsCrawl, Google Books Ngrams, OSCAR web text, Twitter and Reddit), filtered with [FrequencyWords](https://github.com/hermitdave/FrequencyWords) `en_full` (OpenSubtitles 2018). SUBTLEX data is credited to its authors (Brysbaert, New and colleagues) and is freely available | wordfreq data: CC BY-SA 4.0; FrequencyWords content: CC BY-SA 4.0 |
| `Resources/bigrams-en.txt` | Word-pair counts computed from the English [Wikipedia](https://dumps.wikimedia.org/enwiki/) article dump (2026-11-01, first four parts) and [Tatoeba](https://tatoeba.org/en/downloads) English sentences | Wikipedia text: CC BY-SA 4.0 / GFDL; Tatoeba: CC BY 2.0 FR |
| `Resources/pinyin-zh.txt` | Mainly FrequencyWords `zh_cn_full` (OpenSubtitles), supplemented by jieba `dict.txt`; Pinyin from pypinyin; Traditional → Simplified with OpenCC | CC BY-SA 4.0; jieba and pypinyin are MIT; OpenCC is Apache-2.0 |
| `Resources/Chinese/` | Rime simplified Pinyin for optional direct selection, plus T2Ranking, Tatoeba and hand-written phrases for Chinese suggestions | [Sources and terms by file](Resources/Chinese/NOTICE.md) |
| Evaluation only (not in the repo) | FUTO swipe dataset (swipe.futo.org) | MIT |

## License

The source code is released under the [MIT License](LICENSE). The three `.txt` word lists in `Resources/` are derived from the data above and are distributed under CC BY-SA 4.0; see [Resources/LICENSE.md](Resources/LICENSE.md). The app bundle carries compact `.bin` encodings of these files (same data, same license), generated at build time.
