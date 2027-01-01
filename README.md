# SyTools

一个原生的 macOS 效率工具：按 ⌥Space 打开启动器，搜书签、开应用、翻译、转格式，都在同一个输入框里。

用 SwiftUI 和 AppKit 编写，界面为中文。翻译可以用系统自带的离线翻译（macOS 26 起），格式转换全部在本机进行。

## 功能

- **启动器**：搜书签、应用和命令，支持拼音和首字母；每个工具都能设全局快捷键。
- **书签**：文件夹、标签、星标、一键收藏浏览器当前网页；用 iCloud 在多台 Mac 之间同步。
- **翻译**：输入、划词、截图三种方式（⌥A、⌥D、⌥S）。可用系统翻译（macOS 26 起）、系统词典，或接入自己的大模型（DeepSeek、通义千问、Kimi、智谱、豆包、OpenAI、Gemini、Claude、Ollama 等）。API Key 存在本机钥匙串里，可以选择用 iCloud 钥匙串同步。
- **格式转换**：图片、视频、音频、文档互转，带转换前后的预览。
- **Markdown 编辑**：粘贴 Markdown，边改边看排好版的 PDF；也能导出 Word 和网页。支持公式、代码高亮、脚注、目录。
- **图片转 PDF**：粘贴或拖入图片，排序、裁剪、调整版式后合成 PDF。
- **设置同步**（默认关闭）：大模型服务、翻译偏好、搜索引擎、转换和 PDF 的默认选项可以用 iCloud 在多台 Mac 之间同步；API Key 走端到端加密的 iCloud 钥匙串，快捷键可以选。
- **照片信息**：查看 EXIF、IPTC、XMP 和内容凭证（C2PA），只读，不改原文件。

### 能转的格式

| 类型 | 转成 |
|---|---|
| 图片 | JPEG、PNG、HEIC、AVIF、WebP、TIFF、GIF、BMP、ICO、ICNS、PDF |
| 视频 | MP4、MOV（H.264、HEVC、ProRes）、WebM、GIF |
| 音频 | M4A（AAC、ALAC）、MP3、WAV、AIFF、FLAC、Opus |
| 文档 | PDF、Word、RTF、HTML、纯文本、Markdown、ODT、EPUB |

部分格式需要自己装 `ffmpeg` 或 `cwebp`，装好后会自动启用。

## 下载

在 [Releases](https://github.com/MoonWeSif/SyTools/releases) 下载 `SyTools-<版本>.dmg`，打开后把 SyTools 拖到「应用程序」文件夹。安装包经过 Developer ID 签名和 Apple 公证，可以直接打开。标着「Pre-release」的是测试版。

需要 macOS 15 或更新版本，Apple 芯片和 Intel 都可以。macOS 15 上没有系统翻译，翻译要接入自己的大模型；macOS 26.4 起系统翻译可以选「高质量」模型。没有自动更新，新版本要自己下载替换。

## 编译

需要 Xcode 27。没有付费的 Apple 开发者账号也能编译，只是不能用 iCloud 同步：

```bash
xcodebuild -project SyTools.xcodeproj -scheme SyTools -configuration Debug \
  -derivedDataPath build/DerivedData.noindex build \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- CODE_SIGN_ENTITLEMENTS= DEVELOPMENT_TEAM=
```

编译结果在 `build/DerivedData.noindex/Build/Products/Debug/SyTools.app`。

要用 iCloud 同步，需要付费的 Apple 开发者账号，并换成自己的标识：

1. 在 `SyTools.xcodeproj` 里改开发团队（`DEVELOPMENT_TEAM`）和 Bundle ID；
2. 在 `Config/*.entitlements` 里换成自己的 iCloud 容器（设置同步用的键值存储和钥匙串访问组会跟着团队和 Bundle ID 变，不用改）；
3. 把 `Config/CloudKitSchema.ckdb` 里的数据结构导入到这个容器。

之后用 `scripts/build.sh` 编译，`scripts/test.sh` 跑测试。`scripts/install.sh` 和 `scripts/share.sh` 是作者自己打包、公证用的，里面的团队编号也要换。

## 发版

推送到 `main` 或提 PR 时，GitHub Actions 会编译并跑全部测试。发新版本时推一个标签：

```bash
git tag v0.2.0 && git push origin v0.2.0
```

测试通过、在 GitHub 上批准之后，会自动打包、签名、公证，做成 DMG 发到 Releases。`v0.2.0-beta.1` 这样带后缀的标签发成预发布。签名用的密钥用 `scripts/setup-release-secrets.sh` 存进仓库的 `release` 环境。

GitHub 带 Xcode 27 的机器有时排不上，任务会自动重跑，最多 5 次。一直排不上时，推送标签后可以在本机发版，成品一样：

```bash
scripts/release-local.sh v0.2.0
```

## 目录

| 位置 | 内容 |
|---|---|
| `SyTools/App` | 启动、窗口管理、调试参数 |
| `SyTools/Core` | 启动器、快捷键等公用部分 |
| `SyTools/Tools` | 各个工具，每个一个文件夹 |
| `SyToolsTests` | 单元测试 |
| `Vendor/Weavon` | 内置的文档转换程序 |
| `scripts` | 编译、测试、打包脚本 |

代码注释里提到的 `docs/*.md` 是内部设计记录，没有放进这个仓库。

## 许可证

[PolyForm Noncommercial 1.0.0](LICENSE.md)：可以免费使用、修改和分发，**禁止商业用途**。

因为限制了商用，它属于「源码公开」，不是 OSI 定义的开源许可证。第三方组件按各自的许可证授权，见 [NOTICE.md](NOTICE.md)。
