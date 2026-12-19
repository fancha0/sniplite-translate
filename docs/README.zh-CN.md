<div align="center">

<img src="../pics/icon.png" width="96" alt="sniplite 图标">

# sniplite-translate

**轻量级 macOS / Windows 截屏工具，内置截图翻译**

[![English](https://img.shields.io/badge/English-eaeef2?style=flat-square)](../README.md) [![简体中文](https://img.shields.io/badge/%E7%AE%80%E4%BD%93%E4%B8%AD%E6%96%87-1677e5?style=flat-square)](README.zh-CN.md)

[![版本](https://img.shields.io/github/v/release/fancha0/sniplite-translate?sort=date&label=%E7%89%88%E6%9C%AC&style=flat-square&color=1677e5)](https://github.com/fancha0/sniplite-translate/releases/latest) [![系统](https://img.shields.io/badge/%E7%B3%BB%E7%BB%9F-macOS%2014%2B%20arm64%20%7C%20Windows%2010%202004%2B%20x64-3b82f6?style=flat-square)](#兼容性) [![许可证](https://img.shields.io/badge/%E8%AE%B8%E5%8F%AF%E8%AF%81-MIT-3b82f6?style=flat-square)](../LICENSE)

[**下载**](#下载) | [截图翻译](#截图翻译) | [默认快捷键](#默认快捷键) | [编译](#编译)

</div>

本项目是基于 [MrTangLuyao/sniplite](https://github.com/MrTangLuyao/sniplite) 的独立 macOS / Windows 版本，在截图、标注、贴图、OCR、长截图和录屏的基础上增加了截图翻译功能。

## 截图翻译

在截图选框中直接覆盖显示译文，无需离开截图界面。复制、保存和贴图都会包含当前翻译结果。

### 配置步骤

1. 打开 **首选项 → 翻译**，勾选 **启用翻译**。
2. 选择 **翻译服务**：

   | 服务 | 配置说明 |
   | --- | --- |
   | **DeepL** | 填写 DeepL API Key。Free Key 默认地址为 `https://api-free.deepl.com/v2/translate`；Pro Key 请改为 `https://api.deepl.com/v2/translate`。DeepL 只支持文本翻译，因此选区会先在本地进行 OCR。 |
   | **OpenAI 兼容** | 填写 API 地址、模型名称和 API 密钥。可选的 **多模态一步处理（实验）** 会直接把选区图片发送给视觉模型，而不使用本地 OCR；视觉图片边长可选 768、1024、1280 或 1600 px（默认 1024）。 |

3. 选择 **目标语言**：跟随界面语言、简体中文、繁體中文、English、日本語、한국어、Français、Deutsch、Español 或自定义。DeepL 会自动将内置语言映射到对应的目标语言代码；自定义值会直接作为 DeepL 目标语言代码发送。
4. 点击 **测试连接** 验证地址、密钥和模型是否可用。

翻译 API 密钥会按翻译服务分别保存：macOS 使用 **钥匙串**，Windows 使用 **Windows 凭据管理器**。翻译服务、地址、模型、目标语言等非敏感配置在 macOS 保存于 `~/Library/Application Support/sniplite/sniplite.ini`，在 Windows 默认保存在程序旁的 `sniplite.ini`（或你选择的配置目录）。

> 在 Windows 上，DeepL 和未启用多模态的 OpenAI 兼容翻译需要可选的离线 OCR 模块。可通过标准安装包勾选 **同时安装文字识别模块**、在 **首选项 → OCR** 中安装，或直接使用便携版 `sniplite-ocr.exe`。多模态视觉翻译会直接编码选区图片，不依赖本地 OCR。

### 使用方法

- 按截图快捷键（默认 `F1`）框选区域后，点击工具栏中的 **翻译** 按钮开始翻译；仅框选区域不会自动翻译。
- 工具栏中的目标语言按钮可快速切换目标语言。
- 再次点击 **翻译** 可隐藏或重新显示已完成的译文，不会重新发送请求；点击 **撤销** 可移除翻译覆盖层。
- 译文显示时，复制、保存和贴图都会包含译文。
- 可在 **首选项 → 快捷键** 中为 **翻译** 分配全局快捷键（默认 `None`）。按下后会以翻译模式打开截图界面。
- 翻译请求每批最多包含 40 行 OCR 文本或 6000 个字符。选区内容会发送到你配置的翻译服务；使用 DeepL 或关闭多模态时，会先在本地执行 OCR。

## 下载

前往 [Releases](https://github.com/fancha0/sniplite-translate/releases/latest) 下载最新版本。

### macOS

- **macOS 安装包（Apple Silicon）**：[`sniplite-macOS-arm64.dmg`](https://github.com/fancha0/sniplite-translate/releases/latest/download/sniplite-macOS-arm64.dmg)

#### 安装（macOS）

1. 打开 DMG，将 **sniplite.app** 拖入 **应用程序**。
2. 启动 sniplite，在 **系统设置 → 隐私与安全性 → 屏幕录制** 中授予权限（如提示需要重启，请重新打开应用）。
3. macOS 版本使用 ad-hoc 签名。如果首次启动被 Gatekeeper 阻止，请右键点击应用并选择 **打开**，或在终端执行：
   ```bash
   xattr -dr com.apple.quarantine /Applications/sniplite.app
   ```
4. 替换 ad-hoc 签名的应用后，macOS 可能重置隐私授权，升级后需要重新授予屏幕录制权限。

### Windows

- **标准安装包（x64）**：[`sniplite_win_setup_amd64.exe`](https://github.com/fancha0/sniplite-translate/releases/latest/download/sniplite_win_setup_amd64.exe)
- **便携版（x64）**：[`sniplite.exe`](https://github.com/fancha0/sniplite-translate/releases/latest/download/sniplite.exe)
- **便携版含 OCR（x64）**：[`sniplite-ocr.exe`](https://github.com/fancha0/sniplite-translate/releases/latest/download/sniplite-ocr.exe)

#### 安装（Windows）

1. 运行 `sniplite_win_setup_amd64.exe`。安装程序按当前用户安装到 `%LOCALAPPDATA%\Programs\sniplite`，不需要管理员权限。如需使用 DeepL、文本模式翻译或 OCR，请保留 **同时安装文字识别模块** 选项，安装完成后会下载离线 OCR 模块。
2. 安装包未做代码签名。如果 Windows SmartScreen 提示风险，请选择 **更多信息 → 仍要运行**。
3. 安装版之后也可以在 **首选项 → OCR** 中安装 OCR 模块。便携版是自包含的可执行文件，自动更新会显示为便携版状态、不会自动覆盖；如果便携版需要离线 OCR（因此也需要 DeepL 或非多模态翻译），推荐直接使用 `sniplite-ocr.exe`，无需安装任何文件。
4. Windows 的配置默认保存在程序旁的 `sniplite.ini`（或自定义配置目录）；翻译 API 密钥保存在 Windows 凭据管理器中。

## 兼容性

- **macOS**：macOS 14 或更高版本，Apple Silicon（arm64）
- **Windows**：Windows 10 2004 或更高版本，x86-64（amd64）；支持 Windows 11
- **显示**：多显示器、混合 DPI / Retina 缩放、HDR（Windows）
- **权限**：macOS 需要屏幕录制权限（必需），使用麦克风录屏时需要麦克风权限；翻译 API 密钥使用 macOS 钥匙串或 Windows 凭据管理器
- **网络**：翻译请求、Windows 首次下载 OCR 模块和自动更新需要联网
- **录屏**：macOS 支持 MP4 / GIF；Windows 支持 MP4 / WMV / GIF（Windows 一次录制一个显示器）
- **打包**：macOS 版本为 ad-hoc 签名，未做公证；Windows 版本未做代码签名

## 默认快捷键

| 按键 | 作用 |
| --- | --- |
| `F1` | 开始截图 |
| `F3` | 贴图（剪贴板图片或文字） |
| `Shift+F3` | 隐藏 / 显示所有贴图 |
| `F4` | 截图并识别文字 |
| `Enter` | 复制截图 |
| `Ctrl+S` | 保存截图 |
| `Ctrl+T` / `鼠标中键` | 直接贴图 |
| `Ctrl+L` | 长截图 |
| `Ctrl+Shift+R` | 开始或停止录屏（MP4 / GIF；Windows 还支持 WMV） |
| `Esc` | 取消 |
| 工具栏「翻译」按钮 / 可选翻译快捷键 | 翻译选中区域（默认快捷键：`None`） |

在菜单栏/托盘图标上右键选择 **首选项**，可配置翻译、OCR、录屏和快捷键等功能，大部分快捷键都可以修改。

## 命令行

在 macOS 和 Windows 的终端或脚本中均可使用。运行 `sniplite help` 可查看帮助。

| 命令 | 作用 |
| --- | --- |
| `sniplite capture` | 交互截图（同 `F1`） |
| `sniplite capture --full --out a.png` | 无界面截全屏并保存 |
| `sniplite capture --rect 0,0,800,600` | 无界面截取指定区域到剪贴板 |
| `sniplite capture --wait --once` | 等待截完返回；未运行时截完即退出 |
| `sniplite pin [图片]` | 贴图（省略路径则贴剪贴板） |
| `sniplite pick` | 打开取色器 |
| `sniplite ocr [--copy]` | 框选识字（`--copy` 直接复制） |
| `sniplite settings [页面]` | 打开首选项（可指定 `ocr`、`hotkeys`、`record` 等页面） |
| `sniplite update [--install]` | 检查更新（`--install` 自动更新） |
| `sniplite status` / `quit` / `version` | 查看状态 / 退出 / 版本号 |

## 编译

需要 Zig 0.17.x。

### macOS

需要 macOS 14+ 和 Xcode Command Line Tools。

```bash
zig build
zig build test
```

`zig build` 会生成 `zig-out/bin/sniplite`。执行 `zig build package` 可生成应用包和 DMG（输出 `zig-out/sniplite.app` 与 `zig-out/sniplite-macOS-arm64.dmg`）。

### Windows

在 Windows 上可直接用 Zig 0.17.x 编译；在 macOS 或 Linux 上可交叉编译，添加 `-Dtarget=x86_64-windows-gnu`。

```bash
zig build -Dtarget=x86_64-windows-gnu
zig build test
```

打包需要 NSIS 3 Unicode（`makensis`）。打包过程还需要固定版本的 OCR 压缩包（`ocr-2/sniplite_ocr.zip`），若不存在会自动用 curl 下载并校验。

```bash
zig build package -Dtarget=x86_64-windows-gnu -Dmakensis=/path/to/makensis --prefix zig-out
```

Windows 上默认在 `zig-out/packages/`（或指定的 `--prefix`）输出 `sniplite_win_setup_amd64.exe`、`sniplite.exe` 和 `sniplite-ocr.exe`。在 macOS 上使用 Homebrew 版 `makensis` 打包时，如果遇到 `std::bad_alloc`，请设置 UTF-8 locale，例如 `LC_ALL=en_GB.UTF-8`。

## 许可证

本项目基于 [MIT](../LICENSE) 协议开源，源自 [MrTangLuyao/sniplite](https://github.com/MrTangLuyao/sniplite)。

可选的离线 OCR 模块包含以下第三方组件：

- [ONNX Runtime](https://github.com/microsoft/onnxruntime)（MIT）及 [VC++ 运行库](https://learn.microsoft.com/cpp/windows/redistributing-visual-cpp-files)
- [PaddleOCR](https://github.com/PaddlePaddle/PaddleOCR) PP-OCRv6 模型（Apache 2.0），ONNX 转换自 [RapidOCR](https://github.com/RapidAI/RapidOCR)
