<div align="center">

<img src="pics/icon.png" width="96" alt="sniplite icon">

# sniplite-translate

**Lightweight macOS screenshot tool with built-in screenshot translation**

[![English](https://img.shields.io/badge/English-1677e5?style=flat-square)](README.md) [![简体中文](https://img.shields.io/badge/%E7%AE%80%E4%BD%93%E4%B8%AD%E6%96%87-eaeef2?style=flat-square)](docs/README.zh-CN.md)

[![release](https://img.shields.io/github/v/release/fancha0/sniplite-translate?sort=date&label=release&style=flat-square&color=1677e5)](https://github.com/fancha0/sniplite-translate/releases/latest) [![system](https://img.shields.io/badge/system-macOS%2014%2B%20arm64-3b82f6?style=flat-square)](#compatibility) [![license](https://img.shields.io/badge/license-MIT-3b82f6?style=flat-square)](LICENSE)

[**Download**](#download) | [Screenshot translation](#screenshot-translation) | [Basic shortcuts](#basic-shortcuts) | [Build](#build)

</div>

This is a standalone macOS build based on [MrTangLuyao/sniplite](https://github.com/MrTangLuyao/sniplite), adding screenshot translation on top of capture, annotations, pinning, OCR, long screenshots, and screen recording.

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

Translation API keys are stored in the macOS Keychain, separately for each provider. Non-secret settings such as provider, endpoint, model, and target language are saved in `~/Library/Application Support/sniplite/sniplite.ini`.

### Using translation

- Press the capture hotkey (`F1` by default), select a region, then click the **Translate** button in the toolbar. Selecting a region alone does not start translation.
- The adjacent language button changes the target language.
- Click **Translate** again to hide or show the completed translation without resending the request. Use **Undo** to remove the translation overlay.
- Copy, save, and pin operate on the translated view when translation is visible.
- A global **Translate** hotkey can be assigned in **Settings → Hotkeys** (default: `None`). Pressing it opens capture with translation active.
- Translation requests are batched: up to 40 OCR lines or 6000 characters per request. The selected region is sent to the translation service you configure; local OCR is used for DeepL and for OpenAI-compatible requests with multimodal mode disabled.

## Download

Get the latest macOS installer from [Releases](https://github.com/fancha0/sniplite-translate/releases/latest):

- **macOS installer (Apple Silicon)**: [`sniplite-macOS-arm64.dmg`](https://github.com/fancha0/sniplite-translate/releases/latest/download/sniplite-macOS-arm64.dmg)

### Install

1. Open the DMG and drag **sniplite.app** to **Applications**.
2. Launch sniplite and grant **Screen Recording** permission in **System Settings → Privacy & Security → Screen Recording** (restart the app if prompted).
3. The macOS build is ad-hoc signed. If Gatekeeper blocks the first launch, right-click the app and choose **Open**, or run:
   ```bash
   xattr -dr com.apple.quarantine /Applications/sniplite.app
   ```
4. Replacing an ad-hoc signed build can reset macOS privacy grants; grant Screen Recording again after upgrading.

## Compatibility

- **OS**: macOS 14 or later
- **Architecture**: Apple Silicon (arm64)
- **Display**: Multi-monitor and Retina scaling
- **Permissions**: Screen Recording (required), Microphone (only when recording with a microphone), Keychain (translation API key)
- **Network**: Required for translation requests
- **Packaging**: Ad-hoc signed, not notarized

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
| `Ctrl+Shift+R` | Start or stop recording (MP4 / GIF) |
| `Esc` | Cancel |
| Translate button / optional Translate hotkey | Translate the selected region (default hotkey: `None`) |

Right-click the menu bar icon → **Settings** for translation, OCR, recording, and shortcut options. Most shortcuts can be remapped.

## Command line

Run `sniplite help` for usage.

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
| `sniplite status` / `quit` / `version` | Status / quit / version |

## Build

Requires macOS 14+, Xcode Command Line Tools, and Zig 0.17.x.

```bash
zig build
zig build test
```

`zig build` produces `zig-out/bin/sniplite`. To create the app bundle and DMG, run `zig build package` (outputs `zig-out/sniplite.app` and `zig-out/sniplite-macOS-arm64.dmg`).

## License

Open source under the [MIT](LICENSE) License. Based on [MrTangLuyao/sniplite](https://github.com/MrTangLuyao/sniplite).

The optional offline OCR module includes:

- [ONNX Runtime](https://github.com/microsoft/onnxruntime) (MIT) and the [VC++ runtime](https://learn.microsoft.com/cpp/windows/redistributing-visual-cpp-files)
- [PaddleOCR](https://github.com/PaddlePaddle/PaddleOCR) PP-OCRv6 models (Apache 2.0), ONNX conversion from [RapidOCR](https://github.com/RapidAI/RapidOCR)
