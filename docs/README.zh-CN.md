<div align="center">

<img src="../pics/icon.png" width="96" alt="sniplite 图标">

# sniplite-translate

**轻量级 macOS 截屏工具，内置截图翻译**

[![English](https://img.shields.io/badge/English-eaeef2?style=flat-square)](../README.md) [![简体中文](https://img.shields.io/badge/%E7%AE%80%E4%BD%93%E4%B8%AD%E6%96%87-1677e5?style=flat-square)](README.zh-CN.md)

[![版本](https://img.shields.io/github/v/release/fancha0/sniplite-translate?sort=date&label=%E7%89%88%E6%9C%AC&style=flat-square&color=1677e5)](https://github.com/fancha0/sniplite-translate/releases/latest) [![系统](https://img.shields.io/badge/%E7%B3%BB%E7%BB%9F-macOS%2014%2B%20arm64-3b82f6?style=flat-square)](#兼容性) [![许可证](https://img.shields.io/badge/%E8%AE%B8%E5%8F%AF%E8%AF%81-MIT-3b82f6?style=flat-square)](../LICENSE)

[**下载**](#下载) | [截图翻译](#截图翻译) | [默认快捷键](#默认快捷键) | [编译](#编译)

</div>

本项目是基于 [MrTangLuyao/sniplite](https://github.com/MrTangLuyao/sniplite) 的独立 macOS 版本，在截图、标注、贴图、OCR、长截图和录屏的基础上增加了截图翻译功能。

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

翻译 API 密钥保存在 macOS 钥匙串中，并按翻译服务分别保存。翻译服务、地址、模型、目标语言等非敏感配置保存在 `~/Library/Application Support/sniplite/sniplite.ini`。

### 使用方法

- 按截图快捷键（默认 `F1`）框选区域后，点击工具栏中的 **翻译** 按钮开始翻译；仅框选区域不会自动翻译。
- 工具栏中的目标语言按钮可快速切换目标语言。
- 再次点击 **翻译** 可隐藏或重新显示已完成的译文，不会重新发送请求；点击 **撤销** 可移除翻译覆盖层。
- 译文显示时，复制、保存和贴图都会包含译文。
- 可在 **首选项 → 快捷键** 中为 **翻译** 分配全局快捷键（默认 `None`）。按下后会以翻译模式打开截图界面。
- 翻译请求每批最多包含 40 行 OCR 文本或 6000 个字符。选区内容会发送到你配置的翻译服务；使用 DeepL 或关闭多模态时，会先在本地执行 OCR。

## 下载

前往 [Releases](https://github.com/fancha0/sniplite-translate/releases/latest) 下载最新的 macOS 安装包：

- **macOS 安装包（Apple Silicon）**：[`sniplite-macOS-arm64.dmg`](https://github.com/fancha0/sniplite-translate/releases/latest/download/sniplite-macOS-arm64.dmg)

### 安装

1. 打开 DMG，将 **sniplite.app** 拖入 **应用程序**。
2. 启动 sniplite，在 **系统设置 → 隐私与安全性 → 屏幕录制** 中授予权限（如提示需要重启，请重新打开应用）。
3. macOS 版本使用 ad-hoc 签名。如果首次启动被 Gatekeeper 阻止，请右键点击应用并选择 **打开**，或在终端执行：
   ```bash
   xattr -dr com.apple.quarantine /Applications/sniplite.app
   ```
4. 替换 ad-hoc 签名的应用后，macOS 可能重置隐私授权，升级后需要重新授予屏幕录制权限。

## 兼容性

- **系统**：macOS 14 或更高版本
- **架构**：Apple Silicon（arm64）
- **显示**：多显示器与 Retina 缩放
- **权限**：屏幕录制（必需）、麦克风（仅使用麦克风录屏时需要）、钥匙串（保存翻译 API 密钥）
- **网络**：翻译请求需要联网
- **签名**：ad-hoc 签名，未做公证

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
| `Ctrl+Shift+R` | 开始或停止录屏（MP4 / GIF） |
| `Esc` | 取消 |
| 工具栏「翻译」按钮 / 可选翻译快捷键 | 翻译选中区域（默认快捷键：`None`） |

在菜单栏图标上右键选择 **首选项**，可配置翻译、OCR、录屏和快捷键等功能，大部分快捷键都可以修改。

## 命令行

运行 `sniplite help` 可查看帮助。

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
| `sniplite status` / `quit` / `version` | 查看状态 / 退出 / 版本号 |

## 编译

需要 macOS 14+、Xcode Command Line Tools 和 Zig 0.17.x。

```bash
zig build
zig build test
```

`zig build` 会生成 `zig-out/bin/sniplite`。执行 `zig build package` 可生成应用包和 DMG（输出 `zig-out/sniplite.app` 与 `zig-out/sniplite-macOS-arm64.dmg`）。

## 许可证

本项目基于 [MIT](../LICENSE) 协议开源，源自 [MrTangLuyao/sniplite](https://github.com/MrTangLuyao/sniplite)。

可选的离线 OCR 模块包含以下第三方组件：

- [ONNX Runtime](https://github.com/microsoft/onnxruntime)（MIT）及 [VC++ 运行库](https://learn.microsoft.com/cpp/windows/redistributing-visual-cpp-files)
- [PaddleOCR](https://github.com/PaddlePaddle/PaddleOCR) PP-OCRv6 模型（Apache 2.0），ONNX 转换自 [RapidOCR](https://github.com/RapidAI/RapidOCR)
