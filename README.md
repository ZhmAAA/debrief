<img src="design/logo.png" width="88" alt="Debrief 图标">

# Debrief

Debrief 是一个 macOS 菜单栏小工具：把录音麦克风插上电脑，录音会自动导入、转写，并整理成飞书文档。

*A macOS menu bar app that turns recordings from a clip-on recorder into Feishu (Lark) docs: plug in, transcribe, summarize.*

<p>
<img src="design/panel-light.png" width="270" alt="选择录音、场景和方式">
<img src="design/panel-running.png" width="270" alt="处理进度">
<img src="design/panel-finished.png" width="270" alt="完成">
</p>

## 它做什么

- **自动导入**：插上设备后自动识别，把新录音拷到本机，已经导过的会跳过。
- **合并片段**：同一次开机内、间隔不超过 10 分钟的片段，自动合并成一场录音。
- **按场景出文档**：场景可以多选，每个场景各生成一篇飞书文档。
  - 会议：会议纪要、访谈记录、逐字稿整理三种模板。
  - 客户现场：需求清单模板，整理出需求表、逐条说明、待澄清问题和现场承诺。
- **转写可选**：飞书妙记（能区分说话人），或者本地的 whisper.cpp。
- **整理可选**：Codex 命令行、本地模型（OpenAI 兼容接口），或者不整理、只出逐字稿。
- **换模板不重传**：逐字稿缓存在本地，换场景或模板重新生成时不会再上传音频。
- **电量显示**：设备通过蓝牙连着这台 Mac 时，面板右上角显示电量。

## 支持的设备

目前只在 **DJI Mic Mini 2S** 的发射器上测试过。它插上 USB 后是一个 U 盘（介质名 `Mic Tx`），录音放在形如 `TX_MIC001_20261201_145657/` 的文件夹里，格式是 WAV，48 kHz / 24 bit / 单声道。其他设备没有测试过。

## 依赖

| 用途 | 需要 |
|---|---|
| 运行和构建 | macOS 14 或更高；Xcode 命令行工具（Swift 5.9+，不需要完整的 Xcode） |
| 核心流程 | 系统自带的 `python3`（只用标准库）、`ffmpeg` |
| 飞书妙记转写、写入飞书文档 | 飞书命令行工具 `lark-cli`，并且已经用自己的账号登录 |
| 用 Codex 整理（可选） | `codex` 命令行，并且已经登录 |
| 本地转写（可选） | `whisper-cli`（whisper.cpp）和一个 ggml 模型文件 |
| 本地模型整理（可选） | 一个 OpenAI 兼容的本地服务，例如 Ollama |

## 构建与安装

```bash
./build.sh            # 生成 build/Debrief.app
./build.sh --install  # 安装到 ~/Applications 并启动
```

第一次构建会用 `tools/make_icon.swift` 生成 App 图标。

## 使用

1. 启动后菜单栏会出现图标。
2. 插上设备，新录音自动导入到 `~/Debrief/recordings/`，导入完成后可以拔出。
3. 点开面板，勾选录音，选择场景、转写方式和整理方式，点“生成飞书文档”。
4. 处理过程中可以关闭面板，完成后会收到系统通知，点开就是飞书文档。

模型、飞书文件夹、开机自动启动、导入满 7 天后清理设备上的录音等选项，都在面板右上角的设置里。

## 命令行

菜单栏 App 只是外壳，整条流程在 `core/debrief.py` 里，可以单独运行：

```bash
python3 core/debrief.py import --volume "/Volumes/NO NAME"
python3 core/debrief.py list
python3 core/debrief.py run --group 20261201_145658 \
    --asr feishu --engine codex --template meeting,requirements
```

- 所有输出都是 JSON；`run` 会逐行输出进度事件。
- 加 `--no-publish` 只在本地生成 `doc.md`，不写入飞书。

## 数据目录

默认在 `~/Debrief/`，可以用环境变量 `DEBRIEF_HOME` 改到别处。

```
~/Debrief/
├── recordings/<设备文件夹>/<片段>.wav   从设备导入的原始录音
├── jobs/<录音编号>/                      合并后的音频、逐字稿、整理结果、job.json
└── templates/                            自定义模板（和内置模板同名时会覆盖）
```

## 自定义模板

在 `~/Debrief/templates/` 里放一个 Markdown 文件即可，开头写模板信息，正文写给 AI 的要求：

```markdown
---
id: weekly
name: 周会纪要
icon: calendar
scenario: meeting
doc_title: "{date} 周会｜{topic}"
---
你是会议记录员。根据逐字稿写一份周会纪要，包含本周进展、风险和下周计划。
```

`scenario` 取 `meeting`（会议）或 `customer`（客户现场），决定模板出现在哪个场景下。

## 隐私

- 选择飞书妙记转写时，音频会上传到你自己的飞书云盘并生成妙记。
- 选择 Codex 整理时，逐字稿会发送给 Codex。
- 转写和整理都选本地时，录音和文字都不离开这台电脑；只有最后写飞书文档这一步会联网。

## 开发

```
Sources/Debrief/     SwiftUI 菜单栏 App（面板、设置、设备识别、电量、通知）
core/debrief.py      导入、合并、转写、整理、写入飞书的整条流程
core/templates/      内置模板
tools/make_icon.swift 生成 App 图标
build.sh             打包、签名、安装
design/              图标和界面效果图
```

两个调试参数，直接运行 App 包里的可执行文件时可用：

- `--snapshot <目录>`：把各个界面状态渲染成 PNG，不需要屏幕录制权限。
- `--autorun`：不点界面，按当前设置把流程跑一遍，进度打印到终端。可以加 `--all`（处理全部录音）和 `--no-publish`（不写飞书）。

只装了命令行工具、没装完整 Xcode 时，当前 macOS SDK 里 SwiftUI 的 `@State` 需要一个缺失的宏插件，所以代码里统一用 `@StateObject` 代替。

## 状态

早期版本（0.3.0），个人自用的工具。

从旧名字 Mini2S 升级时：新版首次启动会把 `~/Mini2S` 改名为 `~/Debrief`，并拷贝原来的设置。系统通知需要重新允许一次；如果之前开了“登录时自动启动”，需要在设置里重新打开。

- 只在一台设备上测试过。
- “本地模型整理”这条路还没有充分测试。

## 许可证

[MIT](LICENSE)
