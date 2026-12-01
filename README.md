<img src="design/logo.png" width="88" alt="Debrief 图标">

# Debrief

Debrief 是一个 macOS 菜单栏小工具：把录音麦克风插上电脑，录音会自动导入、转写，并整理成飞书文档。

*A macOS menu bar app that turns recordings from a clip-on recorder into Feishu (Lark) docs: plug in, transcribe, summarize.*

<p>
<img src="design/panel-light.png" width="260" alt="选择录音、场景和方式">
<img src="design/panel-running.png" width="260" alt="处理进度">
<img src="design/panel-finished.png" width="260" alt="完成后回到面板，新文档带蓝点">
</p>
<p>
<img src="design/settings-usage.png" width="400" alt="设置：使用情况">
<img src="design/template-editor.png" width="400" alt="编辑模板">
</p>

## 它做什么

- **自动导入**：插上设备后自动识别，把新录音拷到本机，已经导过的会跳过。
- **合并片段**：同一次开机内、间隔不超过 10 分钟的片段，自动合并成一场录音。
- **按场景出文档**：会议纪要、访谈记录、逐字稿整理、客户现场（需求清单）四个场景平级，可以多选，每个场景各生成一篇飞书文档。
- **模板可改**：每个场景背后的提示词都能在设置里编辑（按 Markdown 写，边写边显示格式），也能新建自己的模板、用开关决定哪些出现在面板里。
- **录音状态一目了然**：未处理的都列出来；最近 7 天已生成的置灰，旁边一键打开文档；刚生成还没打开过的带小蓝点；更早的收进「更早的录音」。
- **从列表移除**：右键一场录音选“从列表移除”，以后插上设备也不会再导入；本地和设备上的文件都不删，几秒内可以撤销。
- **使用情况**：设置里有 GitHub 风格的每日录音热力图、会议场数和时长、场景分布等统计。
- **转写可选**：飞书妙记（能区分说话人），或者本地的 whisper.cpp。
- **整理可选**：Codex 命令行、本地模型（OpenAI 兼容接口），或者不整理、只出逐字稿。
- **换模板不重传**：逐字稿缓存在本地，换场景或模板重新生成时不会再上传音频。
- **电量显示**：设备通过蓝牙连着这台 Mac 时，面板右上角显示电量。
- **设备名自动识别**：面板标题显示识别到的设备名（蓝牙名优先，否则用 U 盘的介质名）。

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
4. 处理过程中可以关闭面板，完成后会收到系统通知。回到面板，刚生成的录音带蓝点，顶部可以“全部打开”。

面板底部的“设置…”有三页：使用情况；模板（开关、编辑、新建）；服务（飞书账号和文件夹、Codex 模型、本地录音库、清理设备、开机启动、本地模型）。

## 命令行

菜单栏 App 只是外壳，整条流程在 `core/debrief.py` 里，可以单独运行：

```bash
python3 core/debrief.py import --volume "/Volumes/NO NAME"
python3 core/debrief.py list
python3 core/debrief.py run --group 20261201_145658 \
    --asr feishu --engine codex --template meeting,requirements
python3 core/debrief.py stats          # 使用情况统计
python3 core/debrief.py account        # 飞书 CLI 当前账号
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

最方便的是在设置的“模板”页里新建或编辑。模板也就是 `~/Debrief/templates/` 里的一个 Markdown 文件，开头写模板信息，正文写给 AI 的要求：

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

## 隐私

- 选择飞书妙记转写时，音频会上传到你自己的飞书云盘并生成妙记。
- 选择 Codex 整理时，逐字稿会发送给 Codex。
- 转写和整理都选本地时，录音和文字都不离开这台电脑；只有最后写飞书文档这一步会联网。

## 开发

```
Sources/Debrief/     SwiftUI 菜单栏 App（面板、设置三页、模板编辑器、设备识别、电量、通知）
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

早期版本（0.4.0），个人自用的工具。

从旧名字 Mini2S 升级时：新版首次启动会把 `~/Mini2S` 改名为 `~/Debrief`，并拷贝原来的设置。系统通知需要重新允许一次；如果之前开了“登录时自动启动”，需要在设置里重新打开。

- 只在一台设备上测试过。
- “本地模型整理”这条路还没有充分测试。

## 许可证

[MIT](LICENSE)
