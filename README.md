<div align="center">

<img src="design/logo.png" width="96" alt="Debrief 图标">

# Debrief

**插上麦克风，纪要自己进飞书。**

macOS 菜单栏小工具：把录音麦克风插上电脑，录音自动导入、转写，按场景整理成飞书文档。

[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-111?logo=apple&logoColor=white)](#依赖)
[![Swift 5.9](https://img.shields.io/badge/Swift-5.9-F05138?logo=swift&logoColor=white)](Package.swift)
[![Python 3.9 stdlib](https://img.shields.io/badge/Python-3.9%20stdlib-3776AB?logo=python&logoColor=white)](core/debrief.py)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue)](LICENSE)
[![CI](https://github.com/ZhmAAA/debrief/actions/workflows/ci.yml/badge.svg)](https://github.com/ZhmAAA/debrief/actions/workflows/ci.yml)

[English](#english) · [快速开始](#快速开始) · [更新日志](CHANGELOG.md)

<br>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="design/panel-dark.png">
  <img src="design/panel-light.png" width="300" alt="Debrief 面板：录音列表、四个场景、转写和整理方式">
</picture>
<img src="design/panel-running.png" width="300" alt="处理进度：合并、上传、转写、整理">

</div>

## 为什么做这个

录完会，真正费时间的是后面几步：把文件从录音设备里导出来、上传转写、对着逐字稿写纪要、再贴进飞书。Debrief 把这几步收进菜单栏里的一个按钮：设备一插上，录音就进了本机；选好场景点一下，飞书文档就生成了。

## 它做什么

```mermaid
flowchart LR
    A["插上 Mic Mini 2S"] --> B["导入到本机<br/>合并片段"]
    B --> C{"转写"}
    C -->|"飞书妙记"| D["逐字稿"]
    C -->|"本地 whisper.cpp"| D
    D --> E{"整理"}
    E -->|"Codex / 本地模型"| F["按场景生成飞书文档"]
    E -->|"不整理"| F
```

- **自动导入**：插上设备后自动识别，把新录音拷到本机，已经导过的会跳过，导完就可以拔。
- **插上就生成（可选）**：在设置 › 服务里打开“插上设备后自动生成”，导入完成后按上次选的场景和方式直接开始，不用再点。
- **合并片段**：同一次开机内、间隔不超过 10 分钟的片段，自动合并成一场录音（设备每 30 分钟自动切一个文件，中途停一下再录也会产生新文件，见[关于设备](#关于设备)）。
- **四个场景，可以多选**：一段录音选几个场景，就各生成一篇飞书文档。

  | 场景 | 生成什么 |
  |---|---|
  | 会议纪要 | 一句话结论、决策、待办（负责人、截止时间）、讨论要点、未决问题 |
  | 访谈记录 | 受访者背景、核心观点（带原话）、痛点与需求、值得追问的问题 |
  | 逐字稿整理 | 去掉口水词、按话题分段加小标题，不删观点 |
  | 客户现场 | 需求清单表、逐条的痛点 / 期望 / 验收、待澄清问题、现场承诺 |

- **模板可改**：每个场景背后的提示词都能在设置里编辑（按 Markdown 写，边写边显示格式），也能新建自己的模板，用开关决定哪些出现在面板里。
- **转写可选**：飞书妙记（能区分说话人），或者本地的 whisper.cpp。
- **整理可选**：Codex 命令行、Cursor（cursor-agent）、本地模型（OpenAI 兼容接口，例如 Ollama），或者不整理、只出逐字稿。Codex 和 Cursor 都只在空目录里做文字整理，不让它们读文件、跑命令。
- **用量一目了然**：Codex 和 Cursor 本周用了多少、什么时候重置、积分余额，在设置和面板顶部用小圆圈显示，快用完时变色提醒。查询不消耗额度，每次打开面板都会刷新。
- **换模板不重传**：逐字稿缓存在本地，换场景或模板重新生成时不会再上传音频。
- **录音状态一目了然**：未处理的都列出来；最近 7 天已生成的置灰，旁边一键打开文档；刚生成还没打开的带小蓝点；更早的收进「更早的录音」。
- **从列表移除**：右键一场录音选“从列表移除”，以后插上设备也不会再导入；本地和设备上的文件都不删，几秒内可以撤销。
- **在访达中显示**：右键一场录音可以在访达里打开本机的录音文件；设备插着时，还能直接定位到设备上对应的原始文件。
- **静音保护**：录音里没识别出说话内容时直接停下并提示，不会生成空文档，也不会反复上传。
- **断了能接着做**：失败、取消、退出 App 后再处理，已上传的音频、已生成的妙记和文档都会复用，不会重复上传、不会出重复文档。一批里有一场失败，其余照常处理。
- **开始前先检查**：缺 ffmpeg、飞书 CLI、Codex、Cursor，或者没登录时，面板顶部会说明缺什么、怎么解决。
- **电量显示**：设备通过蓝牙连着这台 Mac 时，面板顶部显示电量。
- **使用情况**：设置里有每日录音热力图、会议场数和时长、场景分布等统计。

<p align="center">
<img src="design/panel-finished.png" width="280" alt="完成后：顶部提示刚生成的文档，可以全部打开">
<img src="design/template-editor.png" width="420" alt="设置：编辑模板">
</p>
<p align="center"><img src="design/settings-usage.png" width="420" alt="设置：使用情况（截图为演示数据）"><br><sub>使用情况页（截图里是演示数据）</sub></p>

## 快速开始

**1. 装依赖**

```bash
xcode-select --install                  # Xcode 命令行工具（不需要完整的 Xcode）
brew install ffmpeg                     # 合并、转码音频
npm install -g @larksuite/cli           # 飞书 CLI：妙记转写、写飞书文档
lark-cli auth login                     # 用自己的飞书账号登录
```

可选：

- 用 Codex 整理：安装 Codex 命令行，再运行 `codex login` 登录。
- 用 Cursor 整理：安装 Cursor 命令行 `cursor-agent` 并登录；模型在 设置 → 服务 → Cursor 里填，留空用 Auto。
- 本地转写：`brew install whisper-cpp`，另需下载一个 ggml 模型文件，在 设置 → 服务 → 本地 里填它的路径，并选择转写语言（中文、英文或自动识别）。

**2. 构建并安装**

```bash
git clone https://github.com/ZhmAAA/debrief.git
cd debrief
./build.sh --install    # 编译、打包，安装到 ~/Applications/Debrief.app 并启动
```

**3. 使用**

1. 菜单栏出现图标后，插上设备，新录音会自动导入到 `~/Debrief/recordings/`。
2. 点开面板，勾选录音，选择场景、转写和整理方式，点“生成飞书文档”。
3. 处理时可以关掉面板，完成后会收到系统通知。回到面板，刚生成的录音带蓝点，顶部可以“全部打开”。

面板底部的“设置”有三页：**使用情况**；**模板**（开关、编辑、新建）；**服务**（飞书账号和文件夹、Codex 模型和推理强度、本地录音库、清理设备、登录时启动、本地模型）。

## 依赖

| 用途 | 需要 |
|---|---|
| 运行和构建 | macOS 14 或更高（macOS 26 上面板使用 Liquid Glass 材质）；Xcode 命令行工具，Swift 5.9+ |
| 核心流程 | 系统自带的 `python3`（只用标准库）、`ffmpeg` |
| 飞书妙记转写、写入飞书文档 | [飞书 CLI](https://www.npmjs.com/package/@larksuite/cli) `lark-cli`，并且已经登录 |
| 用 Codex 整理（可选） | `codex` 命令行，并且已经登录；模型在设置里选，能用哪些取决于你的 Codex 账号 |
| 用 Cursor 整理（可选） | `cursor-agent` 命令行，并且已经登录；能用哪些模型取决于你的 Cursor 套餐 |
| 本地转写（可选） | `whisper-cli`（whisper.cpp）和一个 ggml 模型文件 |
| 本地模型整理（可选） | 一个 OpenAI 兼容的本地服务，例如 Ollama |

## 关于设备

目前只在 **DJI Mic Mini 2S** 的发射器上测试过，其他设备没有测试。

- **怎么连**：用磁吸充电线把发射器接到电脑，或者把发射器放进“双发一收”充电盒再用数据线连电脑。手机接收器配的小充电盒不能导出录音。连上后它是一个 U 盘（介质名 `Mic Tx`）。
- **发射器电源键**：长按 2 秒开关机；**单击开始或停止内录**；双击开关降噪。没有“暂停”，每次停止再开始都会生成一个新文件。
- **文件**：WAV，48 kHz / 24 bit / 单声道，放在形如 `TX_MIC001_20261201_145657/` 的文件夹里，单机内录每 30 分钟自动切一个文件。Debrief 会把这些片段合并回一场。
- **原始文件和处理后文件**：大疆 Mimo App 里可以选内录存原始文件（`_orig`）还是处理后文件（`_edit`）。降噪等处理只体现在处理后文件里。两种 Debrief 都能识别，同一段同时有两份时用原始文件。
- **密码保护**：发射器开了密码保护时电脑读不到文件，需要先在 Mimo 里解锁。

## 隐私

- 选择飞书妙记转写时，音频会上传到你自己的飞书云盘并生成妙记。
- 选择 Codex 整理时，逐字稿会发送给 Codex。Debrief 调用 Codex 时不加载你的 Codex 配置、插件和 MCP 服务器，并关掉运行命令、浏览器等工具，在一个空目录里只做文字整理，逐字稿里的内容没法借它读取电脑上的文件。
- 转写和整理都选本地时，录音和文字都不离开这台电脑，只有最后写飞书文档这一步会联网。
- 录音和处理记录都保存在本机的 `~/Debrief/`，Debrief 本身不收集任何数据。

## 常见问题

**插上设备没反应**
确认插的是发射器（不是接收器），并且是用磁吸线或双发一收充电盒连的；发射器开了密码保护时要先在 Mimo 里解锁。设备在访达里出现为 `NO NAME` 时，Debrief 会按设备名识别，不依赖这个卷名。

**提示飞书没登录或者令牌过期**
在终端运行 `lark-cli auth login` 重新登录。设置 → 服务里能看到当前登录的飞书账号。

**Codex 整理失败，提示模型不可用**
在设置 → 服务 → Codex 里填一个你的账号能用的模型。留空时用 Codex 自带的默认模型（不读你的 Codex 配置文件）。

**提示“没有识别到说话内容”**
录音可能是静音，或者离麦克风太远。这种情况下 Debrief 会停下，不会生成空文档，这场录音也不会再自动勾选。可以在失败页或右键菜单里把它从列表移除。

**面板顶部显示“开始之前还差一步”**
当前选的转写、整理方式需要的工具没装好或没登录。按提示做完后点“重新检查”。设置 → 服务 → “当前方式需要的工具”里能看到每一项的状态。

**插上设备没有自动导入**
Debrief 必须在运行。到设置 → 服务里打开“登录时自动启动”；如果提示需要允许，到 系统设置 → 通用 → 登录项 里允许 Debrief。

**没收到完成通知**
到 系统设置 → 通知 → Debrief 里打开通知。

## 命令行

菜单栏 App 只是外壳，整条流程在 `core/debrief.py` 里，可以在终端单独运行，所有输出都是 JSON：

```bash
python3 core/debrief.py import --volume "/Volumes/NO NAME"
python3 core/debrief.py list
python3 core/debrief.py run --group 20261201_145658 \
    --asr feishu --engine codex --template meeting,requirements
python3 core/debrief.py stats          # 使用情况统计
python3 core/debrief.py account        # 飞书 CLI 当前账号
python3 core/debrief.py doctor --asr feishu --engine codex   # 检查需要的工具和登录状态
python3 core/debrief.py usage --service codex                # Codex 用量（cursor 同理），不消耗额度
python3 core/debrief.py locate --group 20261201_145658 --volume "/Volumes/NO NAME"   # 这场录音在本机和设备上的文件
```

- `run` 会逐行输出进度事件；加 `--no-publish` 只在本地生成 `doc.md`，不写入飞书。
- 数据默认在 `~/Debrief/`，可以用环境变量 `DEBRIEF_HOME` 改到别处：

```
~/Debrief/
├── recordings/<设备文件夹>/<片段>.wav   从设备导入的原始录音
├── jobs/<录音编号>/                      合并后的音频、逐字稿、整理结果、job.json
└── templates/                            自定义模板（和内置模板同名时会覆盖）
```

## 自定义模板

最方便的是在设置的“模板”页里新建或编辑。模板就是 `~/Debrief/templates/` 里的一个 Markdown 文件，开头写模板信息，正文写给 AI 的要求：

```markdown
---
id: weekly
name: 周会纪要
desc: 进展、风险、下周计划
icon: calendar
doc_title: "{date} 周会｜{topic}"
---
你是会议记录员。根据逐字稿写一份周会纪要，包含本周进展、风险和下周计划。
```

`name` 和 `desc` 显示在面板的场景里，`icon` 是 SF Symbols 的名字。和内置模板同 id 的文件会覆盖内置版本（设置里显示“已修改”，可以恢复默认）。

## 开发

```
Sources/Debrief/       SwiftUI 菜单栏 App（面板、设置三页、模板编辑器、设备识别、电量、通知）
core/debrief.py        导入、合并、转写、整理、写入飞书的整条流程
core/templates/        内置模板
tools/make_icon.swift  生成 App 图标（第一次构建时自动运行）
build.sh               打包、签名、安装
design/                图标和界面效果图
```

<details>
<summary>测试、调试参数和构建说明</summary>

核心流程的单元测试只用标准库，用系统自带的 Python 跑，不联网，也不碰 `~/Debrief`：

```bash
/usr/bin/python3 -m unittest discover -s tests -v
```

每次推送到 GitHub，[CI](.github/workflows/ci.yml) 会在 macOS 26 上跑这些测试并编译打包 App，打好的 `Debrief.zip` 可以在那次运行的页面下载（临时签名，第一次打开要右键选“打开”）。

直接运行 App 包里的可执行文件时可用：

- `--snapshot <目录>`：把各个界面状态渲染成 PNG，不需要屏幕录制权限；加 `--real` 只按当前真实数据渲染。
- `--autorun`：不点界面，按当前设置把流程跑一遍，进度打印到终端。可以加 `--all`（处理全部录音）和 `--no-publish`（不写飞书）。

只装了命令行工具、没装完整 Xcode 时，当前 macOS SDK 里 SwiftUI 的 `@State` 需要一个缺失的宏插件，所以代码里统一用 `@StateObject` 代替。

`build.sh` 用临时签名（ad-hoc）签名，App 只适合在自己构建的这台 Mac 上运行。

</details>

## 状态与计划

早期版本（0.6.0），个人自用的工具，只在一台设备上测试过；“本地模型整理”这条路还没有充分测试。

接下来考虑：

- 客户现场场景提取出的需求，确认后一键建成任务（Multica）。
- 支持更多录音设备。
- 提供构建好的安装包。

问题和建议欢迎提 [Issue](https://github.com/ZhmAAA/debrief/issues)。

## 作者

**HuangMing** · X [@Zhm20220917](https://x.com/Zhm20220917) · GitHub [@ZhmAAA](https://github.com/ZhmAAA)

## 许可证

[MIT](LICENSE)

---

<a id="english"></a>

## English

**Debrief** is a macOS menu bar app for people who record meetings with a clip-on wireless mic. Plug the transmitter into your Mac and Debrief imports the new recordings, merges the segments of each session, transcribes them (Feishu/Lark Minutes, or local whisper.cpp), organizes the transcript with Codex or a local model, and writes the result as Feishu (Lark) docs.

- Four built-in scenarios, pick any combination per recording: meeting notes, interview notes, cleaned-up transcript, and customer-site requirements. Each one becomes its own doc.
- Every scenario is a Markdown prompt template you can edit or add to in Settings.
- Transcripts are cached locally, so switching templates never re-uploads audio.
- Choose local transcription and a local model, and audio and text never leave your Mac; only the final doc is written to Feishu.

Tested only with the **DJI Mic Mini 2S** transmitter so far. Requires macOS 14+, the Xcode Command Line Tools, `ffmpeg`, and the Feishu CLI (`@larksuite/cli`). Build with `./build.sh --install`. The UI and docs are in Chinese. MIT licensed.

Made by HuangMing ([@Zhm20220917](https://x.com/Zhm20220917) on X).
