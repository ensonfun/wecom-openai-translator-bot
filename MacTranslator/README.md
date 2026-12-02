# Mac Translator

一个完全在本机运行的原生 macOS 对话入口。它不依赖企业微信，直接调用 OpenAI Responses API，并保持原 `wecom_translator` 的 prompt 与命令行为。

## 命令

```text
hello world
t she no went to the market.
s 这个需求我晚点跟进，先回滚 prod
```

- 无前缀：翻译为简体中文
- `t ` / `T `：英文标准化、中文解释与中文翻译
- `s ` / `S `：生成两版适合 Slack 的英文消息，并提供反馈

每条请求独立调用模型；窗口会保留本地显示历史，但不会把前文自动发给模型。这与原企业微信版本的行为一致。

## Personal English Teacher

主窗口左侧可以在 **Chat** 和 **Learn** 之间切换；侧栏可以收起为窄图标栏，减少对内容区域的占用。Learn 专注于一条简单的真实表达练习：

1. 自动发现尚未分析的完整 Chat 记录。
2. 只增量发送新记录，不重复发送完整历史。
3. 从近期历史中选择真实表达意图，并对人名、URL、ticket ID、密钥等细节做脱敏。
4. 每批一次生成 5 段中文，让用户集中用英文自然表达。
5. 5 道全部完成后一次提交、统一判题；每道仍按意思完整度、自然度、语法、用词、搭配和工作语气独立判断，并接受多种自然说法。
6. 纯大小写、明显拼写手误和任何标点问题都不会扣分、不会显示为问题，也不会进入专项练习。
7. 整批判题后逐道给出推荐表达、自然替代说法、常见句式和针对性的中文重点讲解。
8. 一批达到 4/5 只算“今天通过”；低于 4/5 时同一知识点当天最多再练一批（每个知识点每天最多两批），仍未通过就延后到之后的日子。每天最多练三个知识点（Weakness Practice 与 Scene Fluency 合计），用完后显示“今天完成了”。判题模型没有把握而弃判的题不算答错：一批里弃判多到足以改变结果时，这一批不计入掌握度和复习计划。
9. 长期间隔按整批、跨天的成功回忆推进：1、3、7、14、30、60、120 天；同一天多答对几题不会跳过多个阶段。
10. 每日计划优先处理到期和遗忘内容，并按大约两轮旧知识复习搭配一轮近期 Chat 新内容；稳定掌握的内容仍保留低频维护复习。
11. 后台继续记录实质性弱项和延迟复习证据，App 中断后可从已保存的答案或练习继续。
12. 点击 Learn 顶部的瓢虫按钮，可以查看本次运行期间各学习请求的 instructions、input、模型原始输出、耗时以及 input/output/total token 用量。
13. Learn 的 LLM 请求使用 Responses API Background mode：先创建后台响应，然后每 2 秒按 response ID 查询状态；顶部停止按钮会同时取消本地等待和 OpenAI 后台响应。

自动历史分析会累计尚未分析的已完成 Chat turn；少于 50 条时不会调用 Learn LLM，达到 50 条后才批量增量分析。Learn 顶部的刷新按钮仍可忽略阈值，立即手动同步。

创建后台响应的请求超时为 20 秒。如果它没有拿到 response ID 就结束（超时、连接断开或 5xx），App 无法确定 OpenAI 是否已经开始推理，因此不会自动重发，而是报告创建结果未知：手动发起的操作会在错误提示里给出 Retry 按钮（重试可能产生第二份推理），自动历史分析则结束本次运行，等下一次触发。只有请求确定没有被受理时才会自动重发，最多 3 次：连接从未建立，或 OpenAI 返回限流 429（按 `Retry-After` 等待，超过 60 秒则直接报错；额度或账单类的 429 不重发）。结构化输出不完整或无法解码时，App 会再发起一次新的后台响应。

拿到 response ID 之后，模型推理较慢时会持续查询同一个响应；查询期间的临时网络错误只重试 `GET`（逐步退避，最多 9 次，约 1 分钟），不会重新 `POST`。查询无法恢复、总等待超过 45 分钟，或者点了停止按钮时，App 会请求 OpenAI 取消该后台响应。按照 OpenAI 的 Background mode 约束，后台响应会在服务端临时保留约 10 分钟以支持轮询，因此该模式不兼容 Zero Data Retention。

学习域使用事件溯源：聊天分析、问题、答案、判题和 session 状态都保存为只追加事件；当前知识点画像和复习队列是可以从事件重新生成的投影。

默认的长期掌握条件不是“答对一次”，而是需要按期完成多次跨天回忆。只有完成 1、3、7、14、30 天等阶段后才会进入稳定掌握；即使进入稳定掌握，后续仍会安排 60、120 天的维护复习。每个日历日最多推进一个间隔阶段。

聊天记录会自动保存在 SQLite：

```text
~/Library/Application Support/MacTranslator/chat-history.sqlite3
```

重新启动 App 时会自动恢复。点击 “Clear” 会删除原始聊天记录，但保留已经提炼的学习事件和画像。旧版 `chat-history.json` 会在首次启动时自动迁移到 SQLite 并删除。

同一个数据库还会保存：

- 稳定的 chat turn ID 与请求元数据
- 只追加的学习事件
- 可重建的知识点、session、同步覆盖和复习投影

Settings 的 Learning 页面可以：

- 重建学习画像
- 重置练习进度并保留聊天弱项
- 永久删除全部学习事件和派生示例

Learn 页面可以单独导出完整的学习事件归档 JSON。

右上角的导出按钮可以将当前完整记录导出为格式化 JSON。聊天正文只保存在本机；API Key 仍然只保存在 macOS Keychain。

如果 Chat 流式请求在尚未返回任何文字时遇到临时网络错误，App 会自动重试最多 3 次（首次请求加三次重试，共最多 4 次请求）。在收到任何响应之前连接断开时，第一次重试会立即在新的连接上发出。一旦已经返回部分文字，后续断线不会自动重试，以免产生重复或不一致的回答；已返回的部分仍会保留在聊天记录中。Learn 使用上面的 Background mode 策略。

Chat 和 Learn 共用一个 App 自己管理的 `URLSession`。距上一次 OpenAI 网络活动超过约 45 秒时，下一个请求会换用新的 session，也就是新的连接，避免复用已经被网络链路丢弃的空闲连接。

诊断日志位于：

```text
~/Library/Logs/MacTranslator/MacTranslator.log
```

日志采用 JSON Lines 格式，单个文件达到 5 MiB 后自动轮转，最多保留 7 个旧文件（`.1` 到 `.7`）。日志会记录足够还原问题现场的信息，包括：

- App 版本、macOS 版本、启动、正常退出与上次异常退出
- Chat 的命令、prompt、输入、完整或部分模型输出及持久化状态
- OpenAI 请求阶段、模型、reasoning effort、HTTP 状态、request ID、重试、耗时、token 用量和错误详情
- 每次 OpenAI 请求尝试的连接指标（`request_transaction_metrics`）：是否复用连接、协议、收发字节数和各阶段耗时，不含 header 或正文内容
- Learn 的历史同步、证据提取、出题、答案、判题、讲解和 session 状态
- SQLite 事件写入、投影重建、Keychain、设置与全局快捷键操作
- 错误域、错误码、错误说明、源代码位置和调用栈

只有 OpenAI API Key 会被强制脱敏；即使 Key 出现在聊天正文、错误信息或 Authorization 文本中也会替换为 `<redacted-api-key>`。为了能够在无需复现的情况下定位问题，其他聊天与学习内容会写入本机日志。

Settings → Diagnostics 可以在 Finder 中打开日志目录，也可以把当前文件和所有轮转文件合并导出为一个 `.jsonl` 文件。

App 的界面语言为英文。

Settings → Prompts 可以编辑 Chat 的 Default、`t` 和 `s` prompt，以及 Learn 的历史分析、常规出题、常规判题、Scene Fluency 出题和 Scene Fluency 判题 prompt。点击 **Save** 后，修改会用于后续请求。要恢复某一项，选中它并点击 **Restore Default**，再点击 **Save**。修改历史分析 prompt 后，过去已分析的记录仍保留原有分析结果。

Chat 请求只发送当前消息和本次选中的 prompt。Learn 会另外发送尚未分析的少量完整 Chat 记录；每批出题时只发送当前知识点和少量近期脱敏场景，每批判题时只发送当前 5 道练习及答案，不会发送完整事件归档。

Chat 和 Learn 共用 Settings → OpenAI 中的同一个 API Key。模型配置按工作负载分开：Chat 使用自己的模型；Learn 的历史分析以及互动出题/判题各自使用独立的模型和 reasoning effort。默认情况下，历史分析使用 `gpt-5.6-terra` + `high`，互动出题和判题使用 `gpt-5.6-luna` + `medium`。

如果 macOS 返回 Keychain 错误 `-25293`，设置页会提供 **Reconnect and Save**。该操作让系统重新连接 login keychain，并由 macOS 自己询问 Mac 登录密码；应用不会读取或保存这段登录密码。

输入框默认按 Return 发送；Shift+Return 或 Command+Return 插入换行。聊天区与输入区之间的分隔条可以上下拖动，调整两块区域的高度。

Settings 的 General 页面可以启用并录制一个系统级快捷键，在其他应用中快速呼出 Mac Translator。默认建议组合为 `⌃⌥M`，但首次安装不会自动启用。

应用图标的 1024px 主图和 macOS `.icns` 文件分别位于 `Resources/AppIcon.png` 与 `Resources/AppIcon.icns`。

## 运行

要求 macOS 14 或更高版本。

```bash
cd MacTranslator
swift run MacTranslator
```

首次打开后进入“设置”，填写 OpenAI API Key。Key 只会保存到 macOS Keychain，也可以在从终端启动时通过 `OPENAI_API_KEY` 环境变量提供。

Chat 默认模型是 `gpt-5.4-mini`。Learn 默认使用 `gpt-5.6-terra` + `high` 分析历史，使用 `gpt-5.6-luna` + `medium` 出题和判题；这些配置都可以在设置中修改。

## 生成 `.app`

```bash
cd MacTranslator
./build-app.sh
open dist/MacTranslator.app
```

生成的应用是同时支持 Apple Silicon 与 Intel Mac 的 Universal 2 二进制，并使用 ad-hoc 签名。若要消除其他用户首次打开时的 Gatekeeper 警告，还需要配置 Apple Developer ID 签名与 notarization。

## 生成 DMG

```bash
cd MacTranslator
./build-dmg.sh
```

产物位于 `dist/MacTranslator-<version>.dmg`，同时生成对应的 `.sha256` 校验文件。仓库中的 GitHub Actions 工作流会在推送 `v<version>` tag 时构建相同产物并创建 GitHub Release。

## 测试

```bash
cd MacTranslator
swift run MacTranslatorSelfTests
```

这里使用零依赖自检程序，是因为只有 Command Line Tools、未安装完整 Xcode 的机器通常不包含 `XCTest` 框架。其中连接复用和换 session 的自检会在 `127.0.0.1` 的临时端口上启动一个本地 HTTP 服务，不访问外部网络。

需要验证真实 Responses API 的流式与结构化学习闭环时：

```bash
cd MacTranslator
OPENAI_API_KEY=... swift run MacTranslatorSelfTests --live-openai
```

真实闭环测试只使用合成句子，并将临时数据库写入系统临时目录，不读取正式聊天记录。
