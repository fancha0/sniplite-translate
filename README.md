<div align="center">

<img src="pics/icon.png" width="96" alt="sniplite icon">

# sniplite-translate

**Lightweight macOS and Windows screenshot tool with built-in screenshot translation**

[![English](https://img.shields.io/badge/English-1677e5?style=flat-square)](README.md) [![简体中文](https://img.shields.io/badge/%E7%AE%80%E4%BD%93%E4%B8%AD%E6%96%87-eaeef2?style=flat-square)](docs/README.zh-CN.md)

[![release](https://img.shields.io/github/v/release/fancha0/sniplite-translate?sort=date&label=release&style=flat-square&color=1677e5)](https://github.com/fancha0/sniplite-translate/releases/latest) [![system](https://img.shields.io/badge/system-macOS%2014%2B%20arm64%20%7C%20Windows%2010%202004%2B%20x64-3b82f6?style=flat-square)](#compatibility) [![license](https://img.shields.io/badge/license-MIT-3b82f6?style=flat-square)](LICENSE)

[**Download**](#download) | [Screenshot translation](#screenshot-translation) | [Basic shortcuts](#basic-shortcuts) | [Build](#build)

</div>

This is a standalone macOS and Windows build based on [MrTangLuyao/sniplite](https://github.com/MrTangLuyao/sniplite), adding screenshot translation on top of capture, annotations, pinning, OCR, long screenshots, and screen recording.

## Screenshot translation

Translate the current selection in place without leaving the capture overlay. Text is rendered over the selected region, and copy, save, and pin include the translated view.

### Setup

1. Open **Settings → Translation** and enable **Enable translation**.
2. Choose a **Translation service**:

   | Service | Configuration |
   | --- | --- |
   | **DeepL** | Enter your DeepL API key. The default endpoint is `https://api-free.deepl.com/v2/translate` for Free keys; use `https://api.deepl.com/v2/translate` for Pro keys. DeepL translates text only, so local OCR runs first. |
   | **OpenAI-compatible** | Enter the API base URL, model name, and API key. Optional **Multimodal one-step processing (experimental)** sends the selected image directly to a vision model instead of using local OCR; vision image size can be limited to 768, 1024, 1280, or 1600 px (default 1024). |

3. Choose a **Target language**: Follow UI language, 简体中文, 繁體中文, English, 日本語, 한국어, Français, Deutsch, Español, or a custom target. DeepL maps the built-in languages to its target codes; custom values are passed through as the DeepL target language.
4. Click **Test connection** to verify the endpoint, key, and model.

Translation API keys are stored per provider in the **macOS Keychain** on macOS and in **Windows Credential Manager** on Windows. Non-secret settings such as provider, endpoint, model, and target language are saved in `~/Library/Application Support/sniplite/sniplite.ini` on macOS, or in `sniplite.ini` beside the executable (or the configured folder) on Windows.

> On Windows, DeepL and non-multimodal OpenAI-compatible translation require the optional offline OCR module. Install it from the standard installer (check **Also install text recognition**), from **Settings → OCR**, or use the portable `sniplite-ocr.exe` build. Multimodal vision translation encodes the selected image directly and does not require local OCR.

### Using translation

- Press the capture hotkey (`F1` by default), select a region, then click the **Translate** button in the toolbar. Selecting a region alone does not start translation.
- The adjacent language button changes the target language.
- Click **Translate** again to hide or show the completed translation without resending the request. Use **Undo** to remove the translation overlay.
- Copy, save, and pin operate on the translated view when translation is visible.
- A global **Translate** hotkey can be assigned in **Settings → Hotkeys** (default: `None`). Pressing it opens capture with translation active.
- Translation requests are batched: up to 40 OCR lines or 6000 characters per request. The selected region is sent to the translation service you configure; local OCR is used for DeepL and for OpenAI-compatible requests with multimodal mode disabled.

## Download

Get the latest packages from [Releases](https://github.com/fancha0/sniplite-translate/releases/latest).

### macOS

- **macOS installer (Apple Silicon)**: [`sniplite-macOS-arm64.dmg`](https://github.com/fancha0/sniplite-translate/releases/latest/download/sniplite-macOS-arm64.dmg)

#### Install (macOS)

1. Open the DMG and drag **sniplite.app** to **Applications**.
2. Launch sniplite and grant **Screen Recording** permission in **System Settings → Privacy & Security → Screen Recording** (restart the app if prompted).
3. The macOS build is ad-hoc signed. If Gatekeeper blocks the first launch, right-click the app and choose **Open**, or run:
   ```bash
   xattr -dr com.apple.quarantine /Applications/sniplite.app
   ```
4. Replacing an ad-hoc signed build can reset macOS privacy grants; grant Screen Recording again after upgrading.

### Windows

- **Standard installer (x64)**: [`sniplite_win_setup_amd64.exe`](https://github.com/fancha0/sniplite-translate/releases/latest/download/sniplite_win_setup_amd64.exe)
- **Portable (x64)**: [`sniplite.exe`](https://github.com/fancha0/sniplite-translate/releases/latest/download/sniplite.exe)
- **Portable with OCR (x64)**: [`sniplite-ocr.exe`](https://github.com/fancha0/sniplite-translate/releases/latest/download/sniplite-ocr.exe)

#### Install (Windows)

1. Run `sniplite_win_setup_amd64.exe`. It installs per user to `%LOCALAPPDATA%\Programs\sniplite` and does not require administrator rights. Leave **Also install text recognition** checked if you want DeepL or text-mode translation (or OCR); this downloads the offline OCR module after setup.
2. The installer is not code-signed. If Windows SmartScreen warns, choose **More info → Run anyway**.
3. The installed app can also install the OCR module later from **Settings → OCR**. Portable builds are self-contained executables; automatic updates report the portable state. Use `sniplite-ocr.exe` when you need offline OCR (and therefore DeepL or non-multimodal translation) without installing anything.
4. Windows settings are saved in `sniplite.ini` beside the executable unless you choose another configuration folder; translation API keys are stored in Windows Credential Manager.

## Compatibility

- **macOS**: macOS 14 or later, Apple Silicon (arm64)
- **Windows**: Windows 10 2004 or later, x86-64 (amd64); Windows 11 supported
- **Display**: Multi-monitor, mixed-DPI/Retina scaling, and HDR (Windows)
- **Permissions**: macOS Screen Recording (required), Microphone (only when recording with a microphone); translation API keys use macOS Keychain or Windows Credential Manager
- **Network**: Required for translation requests, initial Windows OCR download, and updates
- **Recording**: MP4 / GIF on macOS; MP4 / WMV / GIF on Windows (one monitor at a time on Windows)
- **Packaging**: macOS build is ad-hoc signed and not notarized; Windows build is not code-signed

## Basic shortcuts

| Key | Action |
| --- | --- |
| `F1` | Capture |
| `F3` | Pin clipboard image or text |
| `Shift+F3` | Hide / show all pins |
| `F4` | Capture & OCR |
| `Enter` | Copy capture |
| `Ctrl+S` | Save capture |
| `Ctrl+T` / `Middle click` | Pin directly |
| `Ctrl+L` | Long screenshot |
| `Ctrl+Shift+R` | Start or stop recording (MP4 / GIF; WMV on Windows) |
| `Esc` | Cancel |
| Translate button / optional Translate hotkey | Translate the selected region (default hotkey: `None`) |

Right-click the menu bar/tray icon → **Settings** for translation, OCR, recording, and shortcut options. Most shortcuts can be remapped.

## Command line

Works from terminals or scripts in both macOS and Windows builds. Run `sniplite help` for usage.

| Command | Action |
| --- | --- |
| `sniplite capture` | Interactive capture (same as `F1`) |
| `sniplite capture --full --out a.png` | Headless full-screen capture to file |
| `sniplite capture --rect 0,0,800,600` | Headless region capture to clipboard |
| `sniplite capture --wait --once` | Wait until done; quit afterwards if not already running |
| `sniplite pin [image]` | Pin an image (or clipboard if omitted) |
| `sniplite pick` | Open color picker |
| `sniplite ocr [--copy]` | Select area for OCR (`--copy` copies right away) |
| `sniplite settings [page]` | Open Settings (`ocr`, `hotkeys`, `record`, etc.) |
| `sniplite update [--install]` | Check for updates (`--install` updates automatically) |
| `sniplite status` / `quit` / `version` | Status / quit / version |

## Build

Zig 0.17.x is required.

### macOS

Requires macOS 14+ and Xcode Command Line Tools.

```bash
zig build
zig build test
```

`zig build` produces `zig-out/bin/sniplite`. To create the app bundle and DMG, run `zig build package` (outputs `zig-out/sniplite.app` and `zig-out/sniplite-macOS-arm64.dmg`).

### Windows

On Windows, build with Zig 0.17.x; from macOS or Linux, cross-compile with `-Dtarget=x86_64-windows-gnu`.

```bash
zig build -Dtarget=x86_64-windows-gnu
zig build test
```

Packaging requires NSIS 3 Unicode (`makensis`). The packaging step also needs the pinned OCR archive (`ocr-2/sniplite_ocr.zip`); it is downloaded automatically (with curl) and verified if absent.

```bash
zig build package -Dtarget=x86_64-windows-gnu -Dmakensis=/path/to/makensis --prefix zig-out
```

On Windows the default output is under `zig-out/packages/` (or the chosen `--prefix`): `sniplite_win_setup_amd64.exe`, `sniplite.exe`, and `sniplite-ocr.exe`. When packaging from macOS with Homebrew's `makensis`, set a UTF-8 locale such as `LC_ALL=en_GB.UTF-8` if `makensis` aborts with `std::bad_alloc`.

## License

Open source under the [MIT](LICENSE) License. Based on [MrTangLuyao/sniplite](https://github.com/MrTangLuyao/sniplite).

The optional offline OCR module includes:

- [ONNX Runtime](https://github.com/microsoft/onnxruntime) (MIT) and the [VC++ runtime](https://learn.microsoft.com/cpp/windows/redistributing-visual-cpp-files)
- [PaddleOCR](https://github.com/PaddlePaddle/PaddleOCR) PP-OCRv6 models (Apache 2.0), ONNX conversion from [RapidOCR](https://github.com/RapidAI/RapidOCR)
