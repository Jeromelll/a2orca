# a2orca

选中文字或文件，一次按键送进 Orca 的某个 Bot。默认落到该 bot 固定的「入口」会话，⌘/Ctrl+Enter 才另开新会话。

主入口是 `app/`（菜单栏 App），Chrome 扩展可选。

v1 的四个入口共用同一套发送桥（`bridge/a2orca`）：Chrome 划词、任意 App 的服务菜单、终端、管道。

## 目录

| 路径 | 作用 |
|---|---|
| `bridge/a2orca` | 命令行发送桥。前台落 pending outbox 后立即返回 accepted → detached 后台 worker 路由并经 `orca agent launch/send` 发到 bot 会话 → 失败重试一次并弹通知 |
| `bridge/lib/` | 正文拼装、配置、入口会话、outbox、bot 列表、截图持久化、orca 调用 |
| `native/host.js`、`native/host.sh`、`native/install.sh` | Chrome 原生消息宿主与安装脚本 |
| `extension/` | Chrome 扩展 0.2（`core.js` 纯逻辑，`content.js` 只做 DOM） |
| `workflows/gen.mjs` | 生成两个 Automator 动作到 `dist/` |
| `workflows/install.sh` | 装到 `~/Library/Services` 并注册；`--enable` 才写 pbs 状态 |
| `app/` | v2 菜单栏 App（`com.onorca.entry`）：源码、`build.sh`、`make-icon.sh`、`install.sh`。唤起快捷键默认双击 ⌥，可在 Orca 右侧栏 A2Orca 面板改为双击其他修饰键或组合键（如 ⌥⌘J、F6），保存后即时生效；3.5.5 起组合键模式同时保留双击 ⌥ 备用触发（如 ⌥P 与双击 ⌥ 均可唤起）。3.5.2 起唤起后截图或选中文字任一先到即先弹面板，AX / OCR / 选字回退在后台流式补齐，发送时若仍未完成最多等待 0.9s 后按已就绪部分降级发送；选字读取按源 App PID 定向校验，整屏回退截图不会截到已上屏的 A2Orca 面板。3.5.4 起选区读取以只读 AX 为主，按 `AXRole` + `AXSubrole` 识别真实密码框（`AXTextField` + `AXSecureTextField`）与模态弹窗（`AXWindow` + `AXDialog`/`AXSystemDialog`）并拦截，只在上下文安全且 AX 未确认空选区时才允许 ⌘C 回退（确认空仅限原生单一文本控件；容器角色空 marker/ranges 不再误判空）；读到选中文字后祖先只做 role/subrole 安全门、不再重复查选区属性；首次触发 Chromium/Electron 与 GPU 终端在无焦点元素时经 `kAXFocusedWindowAttribute` 验证窗口非模态后允许回退；微信按聊天窗与图片查看器精确区分；Preview 全程只走只读 AX，锁定 PDF、图片查看器、密码框与模态弹窗不再触发复制/密码弹窗或「已复制」toast。3.5.1 起派活面板顶部提供关闭 / 最小化 / 最大化（还原）窗口按钮，纯鼠标可操作；最小化采用可恢复收起态，再次唤起恢复原面板与草稿。见 [docs/v2-app.md](docs/v2-app.md) |
| `verify.sh` | 一条命令验收：测试套件、工作流 plist、发送桥、扩展无硬编码默认新建会话、App 编译与自检 |
| `test/` | `node --test` 用例，全部用假 orca stub，不碰真实 Orca |

## 装

需要 Node 22+。

```sh
git clone https://github.com/Jeromelll/a2orca.git
cd a2orca
mkdir -p ~/.local/bin
ln -sf "$PWD/bridge/a2orca" ~/.local/bin/a2orca

# Chrome 原生消息宿主（写 ~/Library/Application Support/Google/Chrome/NativeMessagingHosts）
./native/install.sh

# Automator 两个动作
node workflows/gen.mjs
workflows/install.sh            # 只装不勾；--enable 才写 pbs
```

Chrome 里打开 `chrome://extensions`，开开发者模式，「加载已解压的扩展程序」选 `extension/`。加载后的 ID 必须是 `enpglegfekldjaiagkkoofkcglhmidoc`（清单里的 `key` 决定，换 ID 原生宿主就拒收）。改完扩展代码点一次刷新。

ego lite 同样加载（默认 profile「Profile 4」）：`chrome://extensions` → 开发者模式 → 加载未打包的扩展程序 → 选 `extension/`，确认 ID 为 `enpglegfekldjaiagkkoofkcglhmidoc`。ego lite 的 native messaging 清单目录是 `~/Library/Application Support/Citro Labs/ego lite/NativeMessagingHosts/`，把 `com.onorca.select.json` 复制进去（Chrome 那份仍在原处，互不影响）。

服务启用：系统设置 → 键盘 → 键盘快捷键 → 服务。「文本」勾「向 Orca 提问」，「文件与文件夹」勾「发送到 Orca」，右边「添加快捷键」绑键。

## 用

### 命令行

```sh
a2orca send --text "看一下这段" --title "页面标题"          # 直接给正文
pbpaste | a2orca send                                     # 从 stdin 读
a2orca send --file ~/a.pdf --file ~/b.xlsx --instruction "对比这两份"
a2orca send --image shot.png --appshot-context context.json # 带窗口 AX 上下文的窗口截图
a2orca send --dry-run --text "x"                          # 只打印 argv 与正文，不落盘不发

# 旗标值可以以 -- 开头（--总结、---divider、--notes.txt）；`--` 之后一律当原样正文
a2orca send --text "---divider"
a2orca send --instruction "--总结" --text "上面"
a2orca send -- "-- 这段不会被当成旗标"

a2orca target                  # 看当前目标 bot 与入口会话
a2orca target 投研｜周会        # 换目标 bot
a2orca queue                   # 看 outbox
a2orca sweep                   # 只清扫超过 3 分钟的陈旧 pending（标 failed + 通知，不重发）
a2orca retry                   # 重发所有 failed
a2orca ping                    # orca 命令与运行时是否可达
```

`send` 不带 `--text` / `--text-file` 时从 stdin 读；stdin 是终端或空内容时直接退出，不等。

`--file` 只把**绝对路径写进正文**（新通道 `orca agent launch/send` 没有附件参数）。要真附件，走 Orca 界面。

### 发送通道与会话

发送不再走 `orca orchestration send --to bot:<名>`（服务端会自动往消息里塞 `[Reply: orca orchestration reply ...]` 与 `botRequest`，Bot 一调用就报 `terminal_not_found`）。现在直接调用 Orca 的普通聊天通道：

- 解析 bot 主目录：扫描 `$HOME/.orca/bots/<目录>/bot.json`，按 `name` 匹配目标 bot，取目录路径（`--worktree path:<bot 主目录>`）和 `agent`。例如一个 Bot 名为 `助理` 时，它的目录是 `~/.orca/bots/<目录>`，agent 取自该目录 `bot.json`。
- 新会话：`orca agent launch --environment local --agent <agent> --worktree path:<bot 主目录> --surface chat --prompt <完整文本> --json`，从返回的 `result.outcome.sessionId` 取新会话 id；成功后 `orca chat rename` 成 `<from>: <subject>`（最多 80 字，`from` 归一化为 `app:a2orca`，Chrome 扩展保留 `ext:orca-select`）。不改 `entryChats`。
- 入口会话：每个 bot 一个固定会话，标题 `[入口] <bot>`。第一次发送用 `agent launch` 建一次并记住 `outcome.sessionId`，之后用 `orca agent send --environment local --id <chatId> --text <完整文本> --json` 复用。`agent send` 报会话失效/已关闭时改用 `agent launch` 重建并把新 id 覆盖回配置；瞬时错误只重试一次、不换会话。
- 结果未知（`operation_unknown` / `runtime_timeout` / spawn 超时 / 无 JSON）：launch 带 `error.data.operationId` 时第二次用同一命令加 `--retry-launch <id>` 重放；send 带 `error.data.orchestrationRequestId` / `orchestration_request_id` / `requestId` / `request_id` 时加 `--retry-request <id>` 重放（重放失败文案改为「已按原 ID 重放仍未确认，请先核对会话」）。拿不到 id 不自动 fresh 重试，直接写 outbox failed 并提示「结果未知，未自动重试，请先核对会话」，核对后由 `a2orca retry` 手动重发；明确失败（如 `invalid_argument`、`chat_not_found`、`agent_unknown`、`agent_invalid_id`）才允许一次普通重试或失效入口 fallback（非 stale 的泛化 code 仍回看 message 的 stale 线索；stale fallback 的 launch 遇到 replay id 也会再重放一次）。
- `orca agent launch` 返回的 `outcome.kind` 存在且不是 `structured`（例如回退成 `terminal`）时直接判失败、不重试，outbox 记 failed 并带上 kind / worktreeId / handle 线索。整次投递共享总预算 `AGENT_TOTAL_BUDGET_MS = 32s`（低于 App 侧 45 秒）：每次 `orca agent launch/send` 超时取 min(单次上限 30s, 剩余预算)，重试延迟计时入预算，`chat rename` 最多 8s 且同样受剩余预算约束；预算耗尽直接按结果未知失败、不再调用 orca，保证重试/fallback/rename 最坏路径仍小于 45 秒。
- `--from` 只用于会话标题与 outbox 记录，不再作为 `--from` 传给 orca。outbox 里仍保存 composeBody 原正文；发出去的 prompt 在正文前加一行 A2Orca 消息头：

```
[来自 A2Orca]
Subject: <subject>

<正文>
```

旧 outbox 条目（包括 orchestration 时代留下的）`a2orca retry` 时也统一走这套新通道。

默认发送是异步的：`a2orca send` / Chrome native host / App 面板确认发送后，先同步落一条 `pending` outbox 就立即返回 accepted 并收起面板；自动路由（OCR/检索/LLM）、`orca agent launch/send` 与改名/outbox 收口都由 detached 的看门狗（`bridge/lib/send-watchdog.js`）拉起的后台 worker（`bridge/lib/send-worker.js`）完成，不占用前台。看门狗等待 worker 退出（默认 90s，`A2ORCA_WATCHDOG_TIMEOUT_MS` 可调）；worker 以独立进程组（detached）拉起，超时或异常退出时按进程组 `-child.pid` 先 SIGTERM 宽限再 SIGKILL 清理 worker 及其 orca/rename 子进程，确认进程组退出后才标记失败；worker 内的 `orca agent launch/send` 与 `chat rename` 也用 SIGKILL 硬超时。worker 正常退出 0（含重复 spawn / claim_busy skip）不动作；非 0 / 信号终止 / 超时且 outbox 仍是 pending 时，把同一条目标 `failed` + 失败通知 + 脱敏日志；agent 投递确认成功后立即先把 outbox 落 `sent`，再做改名/入口记录/话题提交等 best-effort 收尾，改名慢或失败不会把已送达条目标成 failed。worker 已自己标 failed/通知过的不会二次通知。worker 通过原子 claim 锁保证同一条目只投递一次；并发 `a2orca retry` 或重复 worker 会跳过已接管/已完成的条目。后台 worker 启动时（以及同步回退路径、`a2orca queue` / `a2orca sweep` / `a2orca retry`，以及 App 打开/刷新历史记录时异步触发的 `a2orca sweep`）会把超过 3 分钟安全阈值的陈旧 pending 标 `failed` + 通知，随后可由 `a2orca retry` 接管；前台 `send` 不做这轮扫描，保证立即 accepted。后台失败会把同一条 outbox 标为 `failed` 并走原有失败通知；`a2orca retry [<id>]` 可重发；陈旧/未处理条目被别的进程占锁时 `retry` 返回非 0 而不谎报成功。`A2ORCA_ASYNC=off` 强制同步执行（detached spawn 失败时也会自动同步回退并返回实际结果）。后台与回退日志在 `<A2ORCA_HOME>/logs/send.log`，每行只按严格字段白名单记录（时间戳、outbox id、event、action、bot、mode、ok、status、chatId、attempts、confidence、degraded、totalMs、pid 等）；LLM 自由 reason 只记安全枚举码，错误只记安全 code 与前缀哈希，不记正文、OCR/选中文字、prompt、token 或 worker 原始 stderr。

⌘/Ctrl+Enter 是唯一的例外：显式新开会话，不改变入口。

### Chrome 扩展

选中文字 → 出现 Orca 按钮 → 面板顶部选「发给」哪个 bot（选择存 `chrome.storage.sync`）→ 写指令。

- `Enter`：发到该 bot 的入口会话
- `⌘Enter`（Windows 是 `Ctrl+Enter`）：新会话
- 失败时面板不关、草稿不清空，红字显示桥返回的错误；发送中滚动页面或点外面不会关面板
- 桥已把消息写进 outbox（可重试）时，提示「已入队，运行 a2orca retry 重发」并收起

bot 下拉来自桥的 `bots` 请求（`orca bot list`）。本机实测 `orca bot list` 会卡住不返回，所以桥带 8 秒硬超时，拉不到就退回 `~/.orca/bots/<目录>/bot.json` 的元数据；下拉里会列出全部 bot，当前目标默认选中。也可以先用 `a2orca target <名>` 定死。

### Automator 服务

- **向 Orca 提问**：任意 App 选中文字 → 服务菜单 / 快捷键 → 选中内容经 stdin 进 `a2orca send`
- **发送到 Orca**：Finder 选中文件 → 服务菜单 → 逐个 `--file` 进 `a2orca send`（最多 32 个）

两个脚本自带 PATH（`/opt/homebrew/bin`、`~/.local/bin` 等），因为服务进程拿不到你终端里的 PATH。`~/.local/bin/a2orca` 不存在时会弹通知提醒先装。

## 正文格式

```
来源：<标题 | 来源 App | 剪贴板/服务>
URL：<有才写>
来源 App：<有才写>

已附当前窗口截图（AppShot）：
App：Google Chrome（com.google.Chrome）
窗口：<窗口标题>
![窗口截图](</持久化/绝对路径/sha1-appshot.png>)
原图文件：/持久化/绝对路径/sha1-appshot.png

窗口文字（AX）：
<窗口标题>
<扁平可读文本流：每行一个真正带文字的节点；空容器不出行；链接保留 URL>
[OCR 补充]
<截图上可见但 AX 漏掉的文字（去重后追加）>

选中内容：
> 每行都加引用前缀

文件：
- /绝对/路径

指令：<--instruction | 配置里的 defaultInstruction | 请按上下文处理，必要时先问我。>
```

截图（`--image`）会先复制到 `~/Library/Application Support/a2orca/screenshots/`（测试或 `A2ORCA_HOME` 下是 `<home>/screenshots/`），文件名由内容 sha1 + 原 basename 组成，同一张图重复发送复用同一文件、不增生；正文用 CommonMark 尖括号目标内联 markdown 图片，路径含空格也能显示，并另附「原图文件：」一行。`--dry-run` 只规划持久路径，不创建目录也不复制。源图缺失或复制失败时逐张回退原路径并写 stderr 提示，发送流程不中断。**不做自动清理任务**：截图文件很小，持久保留以便回看历史会话。

AppShot 的窗口文字通过临时 JSON sidecar 传入（不在 argv 里塞 AX 正文）：`a2orca send --image <截图> --appshot-context <文件>`，sidecar 字段为 `{appName, bundleId, windowTitle, axStatus, axText, windowTextSource}`（App 3.3.0 起自动写临时文件、权限 0600，发送后清理并在启动时无条件清掉遗留 `appshot-context-*.json`；测试或手工调用时自备）。`--appshot-context` 只在同时带 `--image` 时输出 AppShot 块，单独传会被忽略。bridge 读取失败、缺失或 JSON 不合法时优雅忽略，仍按旧格式发送截图；outbox 存的是拼好的完整正文，之后 `a2orca retry` 重发不依赖这个临时文件。带 sidecar 时 AppShot 块顶部出现 `App：<App 名>（<bundleId>）` 与 `窗口：<窗口标题>`，图片后附 `窗口文字（AX / AX + OCR / 截图 OCR；AX 不可用）：` 与扁平可读文本流：每行一个真正带文字的节点，空容器不出行但仍向下遍历；不设固定深度截断（按时间/节点预算全量遍历，预算耗尽时追加剩余分支尾注）；内容节点上限 600、输出字符上限 8000；段落不按 200 字截断；AXLink 保留 URL；`AXSecureTextField` 跳过读取并脱敏。截图完成后并行运行本机 Apple Vision OCR，与 AX 文本合并去重（重复/近似重复行只保留一份，OCR 漏掉的可见文字以 `[OCR 补充]` 追加，来源写入 `windowTextSource`）；AX 完全不可用时不静默丢，直接降级为 OCR 文本并标注 `ocr`。可选 `visionWindowText` 设置/环境变量 `A2ORCA_VISION_WINDOW_TEXT=1` 会在面板后台通过本机 Magpie 网关视觉模型补充窗口文字（8 秒超时、默认关闭、慢或失败静默降级，不阻塞发送）。AX 降级且 OCR 也没有文字时正文保留截图并写明可读原因与标记：`ax_not_granted`（未授辅助功能）、`ax_timeout`（读取超时）、`ax_unavailable`（窗口无法读取）、`ax_empty`（窗口没有可读文字，含只有容器空壳或已脱敏 `AXSecureTextField` 的情况）、`ax_no_window`（屏幕回退未定位到窗口）。不传 `--appshot-context` 时正文与旧格式完全一致（Chrome 扩展走这条路）。

选中内容超过 12000 字截断，并在块尾注明原文字数。subject 是 `[入口] <标题前 60 字>`；没标题时用 `[入口] 选中内容 <n> 字` 或 `[入口] <n> 个文件`。`--new-chat` 的 subject 优先取指令摘要，不带 `[入口]` 前缀。

## 配置与队列

`~/Library/Application Support/a2orca/config.json`（不存在自动建，0644）：

```json
{
  "targetBot": "助理",
  "entryChats": { "助理": "orca agent launch 返回的 outcome.sessionId" },
  "defaultInstruction": "请按上下文处理，必要时先问我。",
  "routerModels": []
}
```

`routerModels` 可选配置自动路由分类模型链（字符串数组，也兼容逗号分隔字符串）；优先级为环境变量 `A2ORCA_ROUTER_MODELS`（逗号分隔） > `config.json` 的 `routerModels` > 内置默认链（`volcengine/deepseek-v4.1-flash-1214` → `omp-pass/deepseek/deepseek-v4.1-flash` → `fireworks-nexus/accounts/fireworks/routers/deepseek-v4p1-flash-1214-ultrafast`）。空数组、缺省或没有合法模型 ID 时回退默认链；按顺序逐家降级，失败诊断只记安全错误码、模型名、长度/哈希摘要与脱敏后的提供商错误，不记模型输出、用户正文或凭据原文（`logs/router-llm.log`，连续 3 次 `llm_error` 会通过跨 Bot 故障总线上报）。

默认/兜底 Bot 由运行时动态解析：配置里的 `targetBot` 非空且存在于当前 Bot 列表时优先用它；否则若存在名为 `主` 的 Bot 则兼容用它；否则若存在名为 `总管` 的 Bot 则用它（无「主」时优先「总管」）；否则取当前 Bot 列表第一个；列表为空则不发明任何 Bot 名。

`entryChats` 删掉某个 bot 的条目 = 下次重新建入口会话。

`screenshots/` 存 `--image` 复制来的窗口截图，供 Bot 会话里的 markdown 图片回看；不自动清理。`outbox/` 每条一个 JSON：`pending` → `sent` / `failed`。发送前先落盘（临时文件 + rename 原子写），成功静默、`failed` 带错误摘要，`a2orca retry` 就地重发；后台执行时 `pending` 期间由 claim 锁占位，失败落 `failed` 并走失败通知，找不到 `orca` 命令时也会先落一条 `failed`，内容不会凭空消失。`logs/send.log` 记后台发送诊断日志（字段白名单脱敏，不记正文与原始错误文本），超过 5MB 轮转到 `send.log.1`。测试或临时运行可用 `A2ORCA_HOME` 指到别的目录。

## 排障

| 现象 | 处理 |
|---|---|
| 扩展点了没反应 | `chrome://extensions` 看扩展报错；ID 是否为 `enpglegf…`；`native/install.sh` 的清单路径是否指向本仓库的 `native/host.sh` |
| 红字「找不到 orca 命令」 | `a2orca ping`；确认 `/Applications/Orca.app/Contents/Resources/bin/orca status` 能跑；或 `ORCA_CLI_COMMAND` 指定路径 |
| 服务菜单里没有 | 先 `workflows/install.sh`，再注销重登；系统设置 → 键盘 → 键盘快捷键 → 服务里确认勾选 |
| 发送失败但不想丢内容 | `a2orca queue` 看记录，修好 orca 后 `a2orca retry` |
| 下拉里 bot 很多 | 本机 `orca bot list` 卡住时的兜底列表，包含全部 bot；用 `a2orca target` 定死目标 |
| 想换入口会话 | 编辑 `config.json` 删掉对应 `entryChats` 条目，或改成另一个会话 id |
| 报「找不到 bot：…」 | 确认 `~/.orca/bots/<目录>/bot.json` 里的 `name` 与目标 bot 名一致，且带 `agent` 字段 |

## 开发与验收

```sh
npm test        # node --test --test-force-exit；套件自己退出，不会挂住
./verify.sh     # 测试 + 工作流 plist + 假 orca 发送探针 + 扩展静态检查
```

测试全部通过假 `orca` / `osascript` stub 跑，不会往真实 Orca 发消息。改了 `bridge/lib/compose.js` 必须同步 `extension/core.js`，`test/core.test.js` 会逐例比对两份拼装结果。

## 回滚

```sh
rm -f ~/.local/bin/a2orca
rm -rf ~/Library/Services/"Orca - 提问.workflow" ~/Library/Services/"Orca - 送文件.workflow"
rm -f ~/Library/Application\ Support/Google/Chrome/NativeMessagingHosts/com.onorca.select.json
# Chrome 里移除扩展；配置与队列按需删：rm -rf ~/Library/Application\ Support/a2orca
```

不动 `~/orca-select`，两者互不影响。

## 许可

MIT，见 [LICENSE](LICENSE)。
