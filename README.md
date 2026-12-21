# AgentSessionBar

[**Download / 下载 v0.2.0 ZIP**](https://github.com/Mrright36988/AgentSessionBar/releases/download/v0.2.0/AgentSessionBar-0.2.0.zip) · [Release notes / 版本说明](https://github.com/Mrright36988/AgentSessionBar/releases/tag/v0.2.0) · macOS 14+ · Apple silicon / Intel

[English](#english) · [中文](#中文) · [Build from source](#build-from-source) · [从源码构建](#从源码构建)

**AgentSessionBar** (formerly agent-deck) is a macOS menu bar app for monitoring AI coding agents. One inbox shows which sessions need a reply, which just finished and which are still running across Cursor, T3 Code, Orca and desktop apps. Track daily token usage for Claude Code, OpenAI Codex, OpenCode and DeepSeek Harness.

<p align="center">
  <img src="docs/images/inbox.png" alt="AgentSessionBar inbox showing sessions grouped by status across apps" width="350">
  <img src="docs/images/islands.png" alt="AgentSessionBar island map grouping sessions by app or Cursor window" width="350">
  <br>
  <sub>Inbox and island map with demo data · 收件箱与岛屿地图，使用演示数据</sub>
</p>

---

## English

- macOS 14 or later. The UI is in Chinese. Discovery and daily totals work without hooks.
- T3 Code and Orca can host multiple agents. Cursor keeps its per-window map and optional interactive controls.

### Install

[**Download AgentSessionBar-0.2.0.zip**](https://github.com/Mrright36988/AgentSessionBar/releases/download/v0.2.0/AgentSessionBar-0.2.0.zip) for Apple silicon and Intel Macs · [v0.2.0 release notes](https://github.com/Mrright36988/AgentSessionBar/releases/tag/v0.2.0)

1. Unzip the download. If you're updating, quit the old version first.
2. Drag `AgentSessionBar.app` to Applications and open it.
3. The app isn't notarized. If macOS blocks the first launch, go to System Settings → Privacy & Security and click **Open Anyway**.

Allow notifications when prompted or in System Settings → Notifications → AgentSessionBar. To start at login, add AgentSessionBar in System Settings → General → Login Items.

#### Optional Claude Code and Codex hooks

Hooks report prompt events and let you approve Claude Code requests in Cursor. The bundled installer backs up your settings first.

```sh
/usr/bin/python3 /Applications/AgentSessionBar.app/Contents/Resources/scripts/install.py install
```

If you [built from source](#build-from-source), run `/usr/bin/python3 scripts/install.py install` from the repository root instead.

Claude Code picks up the hooks immediately. In Cursor, open Codex settings → Hooks and trust each `agentsessionbar-hook` entry. Codex only runs trusted hooks.

Use `status` to check installed hooks and Codex trust. `doctor` also checks whether the app is reachable. Run `uninstall` before deleting the app. It removes the hooks and restores your settings byte for byte if nothing else changed. After an update, run `uninstall` then `install` to refresh the hooks.

### Local sources

| Agent | Read-only session and usage data |
| --- | --- |
| Codex | `sessions`, `session_index.jsonl` and `archived_sessions` under `~/.codex`, `CODEX_HOME`, enabled Codex providers' `config.homePath` in `~/.t3/userdata/settings.json`, and Orca's `~/Library/Application Support/orca/codex-runtime-home/home`. Rollout metadata identifies Cursor, T3 Code, Orca and Codex Desktop. |
| OpenCode | v2 sessions and completed assistant responses in `~/.local/share/opencode/opencode.db` or `$XDG_DATA_HOME/opencode/opencode.db`. |
| Claude Code | Live processes in `~/.claude/sessions`, transcripts in `~/.claude/projects` and Claude Desktop session metadata. Claude quota information is separate. |
| DeepSeek Harness | v7 session projections under `~/.dsh/storages/session_projcache/sessions` and compressed v4 logs in `~/.dsh/sessions`. Daily tokens require `zstd` in `/opt/homebrew/bin` or `/usr/local/bin`. |

The readers do not write to agent data or install hooks. T3 Code and Orca's local databases link native session IDs to apps and titles. An unverified host has no jump action. Sharing a project folder does not imply sharing a window. An Orca Bot's `Home` chat shows `Orca` on the first line and the bot name on the second, using a read-only lookup by session ID in Orca's `profiles/local-default/profile-state.db` and falling back to the folder name.

### What it does

- **Inbox (收件箱).** Hook requests come first, then pending replies, unread completions, running sessions and a collapsed read section. Each session appears once, newest first within its section. A T3 Code question can stay open while work continues. Its row shows the running badge and still counts as running. Questions and result excerpts appear when available.
- **Actions.** Click a row or press Space to expand it. Use ↑/↓ to select, Return to raise the Cursor workspace or activate an already-running app, and Esc to collapse. Pick the tab in the app. Opening a row or following a notification never marks a result read. Choose **标为已读** to mark it read and **撤销** to undo it for that turn.
- **Island map (岛屿地图).** Switch to the map to browse by host app or Cursor window. Amber = approval or reply needed, blue = running, green = just finished, grey = read. Click an island to see its sessions. The six busiest groups appear on the map, with the rest listed below.
- **Cursor controls.** Answer Claude Code permission and `AskUserQuestion` prompts through a waiting hook. Send a follow-up to a finished Cursor Codex thread with `codex queue`. Other hosts are read-only.
- **Usage.** Expand the footer for daily totals, input, cache hits and output per agent, plus Claude quota rings, resets and forecasts. Missing and partial records are flagged.
- **Menu bar and notifications.** Requests take priority and a checkmark shows unread completions even with notifications off. New T3 Code requests and completions can trigger notifications without including the question or result excerpt. Reply in T3 Code. Completed turns aren't replayed on startup. Pin a **floating panel** across Spaces.
- Follows the system's **Reduce Motion** setting.

### How it works

```mermaid
flowchart LR
  A["Claude Code / Codex<br/>(Cursor extensions)"] -- "hook event, JSON on stdin" --> B["agentsessionbar-hook<br/>(Python)"]
  B -- "one JSON line<br/>over a unix socket" --> C["AgentSessionBar app"]
  C -- "answer to PermissionRequest" --> B
  B -- "decision on stdout" --> A
  D[("Local logs, registries and SQLite")] --> F["AgentSource readers"]
  F -- "sessions every 5 s, tokens every minute" --> C
  C -- "cursor CLI" --> E["the Cursor window"]
  C -- "activate by bundle ID" --> G["running host app"]
```

- **Hooks.** `install.py` registers `agentsessionbar-hook` for `SessionStart`, `UserPromptSubmit`, `PermissionRequest`, `PostToolUse` and `Stop` in Claude Code and Codex, plus `StopFailure` in Claude Code and `SessionEnd` in Codex. Each event goes to the app over `~/Library/Application Support/AgentSessionBar/hook.sock` as one line of JSON, such as `{"v":1,"tool":"claude","event":"PermissionRequest","wait":true,"payload":{…}}`. Only `PermissionRequest` waits for a reply (`{"output": …}`), which the hook prints as its decision. If the app is not running, the hook exits within about 0.1 s and the session carries on as if nothing were installed.
- **Cursor's own agent.** Cursor also runs the hooks in `~/.claude/settings.json` for its built-in agent (Settings → Third-Party Imports). `agentsessionbar-hook` ignores those calls. Claude Code gets no `SessionEnd` hook because Cursor makes a closing window wait for it. The app notices an ended Claude session on its next scan instead.
- **Discovery.** Every five seconds the app reads recent main sessions (two hours) and live Cursor Claude Code sessions. Known sub-agents, delegated threads, `claude -p` and `codex exec` stay out of the list and running count. Explicit activity can correct a missed hook. A file's modification time alone never means running. A stale scan cannot reopen a closed turn or override a newer hook.
- **Cursor.** The Claude Code extension's `~/.claude/ide/*.lock` files identify windows. The `cursor` CLI raises the matching folder, saved `.code-workspace` or untitled workspace. Controls require a matching Cursor lock and no conflicting host claim.
- **Usage.** Every minute, local calendar-day totals include sub-agents. Codex sums `token_usage_record.usage` across accounts and archives with one response-ID set across all homes. Cached input is part of input. Total usage is input plus output. The separate Claude quota comes from the local Claude Code binary's `get_usage` request.

### Safety

- Answers go through the official hook decision channel only. AgentSessionBar never types into a session or fakes user input.
- The `agentsessionbar://diag/…` URLs used for development can raise windows and render images, but can never answer a prompt.
- Everything stays on your Mac.

### Limitations

- Only local records in supported formats are visible. Older, missing or unreadable data can leave gaps. Token counts are not bills or account quotas. A GUI app may not inherit shell environment variables.
- Claude Code has no official channel for sending free text into an extension session, so typed replies to Claude still go through the extension's input box.
- Codex approvals are informational. Answer them in the original app. OpenCode sessions without host evidence are visible but cannot be activated.

### Build from source

The Xcode Command Line Tools provide Swift 6 and `/usr/bin/python3`. Install them with `xcode-select --install` if needed. You don't need the full Xcode app.

```sh
git clone --branch main https://github.com/Mrright36988/AgentSessionBar.git
cd AgentSessionBar
./scripts/build_app.sh
open build/AgentSessionBar.app
```

See [Install](#install) for first launch, notifications and optional hooks.

- **Optional signing.** `scripts/make_signing_identity.sh` creates a local code-signing identity so macOS permissions survive rebuilds. Trust its certificate once. Without it the app is signed ad hoc.
- **Start at login.** `scripts/autostart.sh on` installs a per-user LaunchAgent that starts the app at login and restarts it if it crashes (quitting from the menu stays quit). `autostart.sh off` removes it. It is also listed under System Settings → General → Login Items.
- **Upgrading from agent-deck.** `install.py uninstall` also removes the old agent-deck hooks, and `autostart.sh on` (or `off`) removes the old login agent and quits the old app. If you use hooks, run `install.py install` and trust the Codex hooks again in Cursor, even if `status` says they are trusted (it sees the old trust records). If you had made a local signing identity, run `make_signing_identity.sh` again and trust the new certificate.

### Development

```
Sources/DeckCore/          pure logic without AppKit, hook protocol and socket server, inbox state machine,
                           on-disk session formats, window/workspace resolution, isometric map layout, usage parsing
Sources/AgentSessionBar/   the menu bar app, DeckStore (state and actions), UI/, Window/ (jumping),
                           Discovery/, Notify/, Codex/, Usage/, Diagnostics/
Tests/DeckCoreTests/       Swift tests for DeckCore
hook/                      agentsessionbar_hook.py, the command Claude Code and Codex run, with its tests
scripts/                   install.py (hooks), build_app.sh, release.sh, autostart.sh, make_signing_identity.sh
docs/                      requirements and research notes (in Chinese, written before the rename), spike probes, images
```

```sh
swift test                                                    # DeckCore
/usr/bin/python3 -m unittest discover -s hook -p 'test_*.py'
/usr/bin/python3 -m unittest discover -s scripts -p 'test_*.py'
open -g "agentsessionbar://diag/demo?windows=8"   # renders made-up sessions to ~/Library/Application Support/AgentSessionBar/demo-8.png
scripts/release.sh 0.2.0                          # universal zip in dist/, signed ad hoc, and its sha256
```

Other diagnostics include `diag/status`, `diag/dump` (state counts, agents, hosts and aggregate token counts), `diag/snapshot` (a redacted layout PNG), `diag/panel` and `diag/notify`.

### Contribute an agent

Start with the [compilable fifth-source example](Tests/DeckCoreTests/AgentSourceExampleTests.swift). Run `swift test --filter registeringAFifthSource`.

1. Implement [`AgentSource`](Sources/DeckCore/AgentSource.swift) with a unique `Tool`, `sessions(in:)` and `usage(in:)`. Return native IDs, explicit activity timestamps and a verified `AgentHost` or `.unknown`. Use `nil` for unknown activity or unavailable usage. Optional `sessionBatch(in:)` can report retirements and stopped processes separately from completions.
2. Add the reader to `AgentRegistry.standard` and rebuild. The existing scan, inbox, map and usage UI consume it automatically. Registration grants no hook, approval or reply capabilities.
3. Add synthetic fixtures for duplicate IDs, child sessions and local-day boundaries. Keep readers bounded and read-only, and keep real user data out of tests.

### License

[MIT](LICENSE)

---

## 中文

**AgentSessionBar** 是一款 macOS 菜单栏应用，为 Claude Code、OpenAI Codex、OpenCode 和 DeepSeek Harness 等 AI 编程助手提供会话监控和每日 Token 用量统计。打开收件箱，就能看到 Cursor、T3 Code 和 Orca 里哪些会话待回复、刚完成或还在跑。

- 支持 macOS 14 及以上，中文界面。查看会话和每日用量不需要安装 hook。
- T3 Code 和 Orca 可以承载多种 agent。Cursor 保留按窗口分组和可选的交互能力。

### 安装

[**下载 AgentSessionBar-0.2.0.zip**](https://github.com/Mrright36988/AgentSessionBar/releases/download/v0.2.0/AgentSessionBar-0.2.0.zip)，适用于 Apple silicon 和 Intel Mac · [v0.2.0 版本说明](https://github.com/Mrright36988/AgentSessionBar/releases/tag/v0.2.0)

1. 解压下载的 ZIP 文件。如果是升级，请先退出旧版。
2. 将 `AgentSessionBar.app` 拖到“应用程序”并打开。
3. 应用未经苹果公证，首次打开如果被系统拦下，到“系统设置 → 隐私与安全性”点**仍要打开**。

按提示允许通知，没弹窗时到“系统设置 → 通知 → AgentSessionBar”开启。如需登录时自动启动，在“系统设置 → 通用 → 登录项”里添加 AgentSessionBar。

#### 可选安装 Claude Code 和 Codex hook

安装 hook 后可接收提示事件，在 Cursor 中就地审批 Claude Code 请求。应用自带的安装脚本会先备份配置。

```sh
/usr/bin/python3 /Applications/AgentSessionBar.app/Contents/Resources/scripts/install.py install
```

[从源码构建](#从源码构建)的用户可改在仓库根目录执行 `/usr/bin/python3 scripts/install.py install`。

Claude Code 装完立即生效。Codex 只执行受信任的 hook，请在 Cursor 里打开 Codex 设置 → Hooks，逐条信任 `agentsessionbar-hook`。

用 `status` 检查安装情况和 Codex 信任状态，`doctor` 还会检查能否连上应用。删除应用前先运行 `uninstall` 移除 hook，若配置没有其他改动，会逐字节还原原文件。更新后先运行 `uninstall` 再运行 `install`，让 hook 和新版本一致。

### 本地数据源

| Agent | 只读的会话和用量数据 |
| --- | --- |
| Codex | 读取 `~/.codex`、`CODEX_HOME`、`~/.t3/userdata/settings.json` 中已启用 Codex 实例的 `config.homePath` 和 Orca 的 `~/Library/Application Support/orca/codex-runtime-home/home` 下的 `sessions`、`session_index.jsonl`、`archived_sessions`。通过记录识别 Cursor、T3 Code、Orca 和 Codex Desktop。 |
| OpenCode | `~/.local/share/opencode/opencode.db` 或 `$XDG_DATA_HOME/opencode/opencode.db` 中的 v2 会话和已完成的助手响应。 |
| Claude Code | `~/.claude/sessions` 的存活进程、`~/.claude/projects` 的会话记录和 Claude Desktop 会话元数据。Claude 额度单独显示。 |
| DeepSeek Harness | `~/.dsh/storages/session_projcache/sessions` 下的 v7 会话缓存和 `~/.dsh/sessions` 下的 v4 压缩日志。统计 token 需要 `/opt/homebrew/bin` 或 `/usr/local/bin` 中的 `zstd`。 |

数据源不会写入客户端数据或安装 hook。通过 T3 Code 和 Orca 本地数据库中的原生会话 ID 识别宿主和标题。同目录下的不同应用分开显示。无法确认宿主时保留会话，隐藏跳转入口。Orca Bot 的 `Home` 主聊天首行显示 `Orca`，第二行按会话 ID 只读查询 Orca 的 `profiles/local-default/profile-state.db` 显示 Bot 名称，查不到时显示目录名。

### 能做什么

- **收件箱** 默认跨应用显示审批与提问、待回复、新完成、在跑、已读，组内最近的排在前面，已读默认折叠。每个会话只出现一次。T3 Code 边跑边等回复时，行内标注“在跑”，计入运行数。有问题原文或结果摘要时直接展示。
- **操作** 点行或按空格展开，↑↓ 选择，回车切到对应的 Cursor 窗口或已运行的宿主应用，Esc 收起。具体标签页需手动选择。展开、跳转或点通知都不会标为已读。点“标为已读”后可在提示条里“撤销”，只对本轮有效。
- **岛屿地图** 切换到地图，按宿主应用或 Cursor 窗口查看。琥珀色表示待审批或待回复，蓝色表示在跑，绿色表示刚完成，灰点表示已读。点岛屿查看会话。最忙的 6 组显示在地图上，其余列在下方。
- **Cursor 交互** 通过仍在等待的 hook 处理 Claude Code 的权限请求和 `AskUserQuestion`。用 `codex queue` 给已完成的 Cursor Codex 会话发下一条消息。其他宿主只读。
- **用量** 展开底栏，按 agent 看今日总量、输入、缓存命中和输出，以及 Claude 额度圆环、重置时间和预计用完时间。缺数和部分统计会单独提示。
- **菜单栏与通知** 菜单栏优先显示待处理数，有新完成时显示对勾，关闭系统通知也可见。T3 Code 新问题和任务完成通知不含问题原文或结果摘要，请回 T3 Code 回复。启动时不补发历史完成通知，支持钉成跨桌面的**悬浮面板**。
- 跟随系统的**减弱动态效果**设置。

### 工作原理

（流程图见上方英文部分）

- **Hook** `install.py` 在 Claude Code 和 Codex 里为 `SessionStart`、`UserPromptSubmit`、`PermissionRequest`、`PostToolUse`、`Stop` 注册 `agentsessionbar-hook`，Claude Code 另加 `StopFailure`，Codex 另加 `SessionEnd`。每个事件通过 `~/Library/Application Support/AgentSessionBar/hook.sock` 以一行 JSON 发给应用，例如 `{"v":1,"tool":"claude","event":"PermissionRequest","wait":true,"payload":{…}}`。只有 `PermissionRequest` 会等待回复（`{"output": …}`），hook 把它作为决定输出。app 没在运行时，hook 约 0.1 秒内退出，会话照常进行，就像没装过一样。
- **Cursor 自带的 Agent** Cursor 也会拿 `~/.claude/settings.json` 里的 hook 去跑它自带的 Agent（设置 → Third-Party Imports），`agentsessionbar-hook` 会忽略这些调用。Claude Code 不注册 `SessionEnd`，因为 Cursor 关窗时要等它跑完。Claude 会话结束改由 app 下一次扫描发现。
- **发现会话** 每 5 秒扫描最近两小时的主会话和存活的 Cursor Claude Code 会话。已识别的子 agent、委派线程、`claude -p`、`codex exec` 不进列表和运行计数。只用明确的活动记录校正状态，不凭文件修改时间推断“在跑”。旧扫描不会覆盖新 hook 或复活已结束的任务。
- **Cursor** 通过 Claude Code 插件锁文件 `~/.claude/ide/*.lock` 识别窗口，用 `cursor` 命令拉起目录、已保存或未保存的多根 workspace。审批和回复要求匹配已打开的 Cursor 窗口，且无其他宿主归属证据。
- **用量** 按本机自然日统计，包含子 agent，每分钟刷新。Codex 从各账号及归档日志的 `token_usage_record.usage` 读取逐次用量，跨目录按响应 ID 去重。缓存命中属于输入，总量为输入加输出。Claude 额度由本机 Claude Code 程序响应 `get_usage` 请求。

### 安全

- 只通过官方的 hook 决定通道作答，从不往会话里打字，也不伪造用户输入。
- 开发用的 `agentsessionbar://diag/…` 链接能拉起窗口、渲染图片，但不能回答任何请求。
- 所有数据都留在本机。

### 已知限制

- 只统计本机可读且格式受支持的记录。日志缺失、版本变化或读取失败可能导致用量不完整。Token 消耗不代表账号额度或账单。图形应用可能不会继承终端环境变量。
- Claude Code 没有向插件会话发送文字的官方通道，给 Claude 打字回复仍要在插件输入框里完成。
- Codex 审批只展示，请在原应用处理。未识别宿主的 OpenCode 会话可查看，无法跳转。

### 从源码构建

需要 Xcode Command Line Tools 提供的 Swift 6 和 `/usr/bin/python3`。如未安装，运行 `xcode-select --install` 即可，无需安装完整的 Xcode。

```sh
git clone --branch main https://github.com/Mrright36988/AgentSessionBar.git
cd AgentSessionBar
./scripts/build_app.sh
open build/AgentSessionBar.app
```

首次打开、通知权限和可选 hook 见[安装](#安装)。

- **可选签名** `scripts/make_signing_identity.sh` 生成本地签名证书，手动信任一次后，重新构建不会丢失系统权限。默认使用临时签名。
- **登录自启** `scripts/autostart.sh on` 会装一个用户级 LaunchAgent，登录时启动应用，崩溃后自动重启。在菜单里点“退出”就是真的退出。用 `autostart.sh off` 移除，也可以在“系统设置 → 通用 → 登录项”里关闭。
- **从 agent-deck 升级** `install.py uninstall` 会一并移除旧的 agent-deck hook，`autostart.sh on` 或 `off` 会移除旧的登录项并退出旧应用。如需继续用 hook，运行 `install.py install` 并在 Cursor 里重新信任 Codex hook。即使 `status` 显示已信任也要做，因为它看到的是旧的信任记录。如果之前生成过本地签名证书，重新跑一次 `make_signing_identity.sh` 并信任新证书。

### 开发

目录结构、测试命令和诊断链接见上方英文部分。`docs/` 里是需求文档和验证记录（中文，写于改名之前）。

### 贡献新的 agent

从[可编译的第五个数据源示例](Tests/DeckCoreTests/AgentSourceExampleTests.swift)开始，用 `swift test --filter registeringAFifthSource` 验证。

1. 实现 [`AgentSource`](Sources/DeckCore/AgentSource.swift) 的唯一 `Tool`、`sessions(in:)` 和 `usage(in:)`。返回原生 ID、明确的状态时间和已确认的 `AgentHost`，宿主未知用 `.unknown`，状态或用量未知用 `nil`。有明确归档或进程退出信号时可实现 `sessionBatch(in:)`，避免误报完成。
2. 将实例加入 `AgentRegistry.standard` 并重新构建。扫描、收件箱、地图和用量界面会自动接入。注册数据源不会授予 hook、审批或发送消息的能力。
3. 用合成数据覆盖重复 ID、子会话和跨日统计。仅读取客户端指定的本地目录，测试不使用真实用户数据。

### 许可证

[MIT](LICENSE)
