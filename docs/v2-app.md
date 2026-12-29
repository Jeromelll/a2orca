# v2 / v3：桌面常驻 Helper App（A2Orca 3.5.6）

*最后更新：2026-12-29*

v1 的四个入口（Chrome 划词、Automator 服务、终端、管道）继续照旧可用。v2/v3 是同一套发送桥上的原生 macOS Helper App——3.0.0 起默认无感后台驻留（`Settings.showInDock` 默认 `false`，隐藏 Dock 图标，由仓库内 Orca 原生插件 `orca-plugin/` 接管底部状态栏与右侧栏控制台；用户先前已开启过 Dock 图标的继续保留偏好，也可在插件或控制台里随时切换）。在任意 App 里按下唤起快捷键（默认连续两下左或右 `⌥`；3.5.0 起可在 Orca 右侧栏 A2Orca 面板改为双击 `⌘` / `⌃` / `⇧` 或组合键如 `⌥⌘J`、`F6`；3.5.5 起组合键模式同时保留双击 `⌥` 备用触发，可同时用 `⌥P` 与双击 `⌥` 唤起），默认静默抓取当前前台窗口截图（AppShot）与目标窗口的辅助功能（AX）文本树，若同时选中了文字也会并行抓出并标为「选中内容（重点强调）」一并附带 → 在鼠标边弹出浮动面板（先隐藏后台控制台、不把大窗口拉到前景，关闭或发送后自动把焦点还给来源 App）→ Enter 派活。

两者共用一个发送桥 `~/.local/bin/a2orca`，所以 outbox、入口会话、失败重试、bot 列表全部一致，不存在第二套发送逻辑。v2/v3 也不装服务、不写 `~/Library/Services`、不改 Chrome 扩展。

- Bundle ID：`com.onorca.entry`，显示名 `A2Orca`，Info.plist 保留 `LSUIElement=1`（确保静默启动不抢焦点），启动后按 `Settings.showInDock`（3.0.0 起默认 `false`）动态切换 `NSApp.setActivationPolicy(.regular / .accessory)`，默认无感隐藏 Dock 图标，也可在 Orca 插件面板或控制台里随时开启/关闭
- 3.0.0 纯 CLI 协议（`app/Sources/HelperCLI.swift`）：在 `NSApplication` 启动前执行完直接 `exit`，零窗口、零激活，支持 `--defaults-suite` / `--config-path` / `--launch-agent-dir` / `--status-file`（及对应环境变量 `A2ORCA_DEFAULTS_SUITE`、`A2ORCA_CONFIG_PATH`、`A2ORCA_LAUNCH_AGENT_DIR`、`A2ORCA_HELPER_STATUS_PATH`）注入测试隔离路径：
  - **真实权限采集机制（`helper-status.json`）**：运行中的 Helper 本体在启动、激活、权限刷新、15s 定时刷新及收到偏好变更时，原子写入 `~/Library/Application Support/a2orca/helper-status.json`（含 `pid`、`version`、`bundleIdentifier`、`accessibilityTrusted`、`screenCaptureGranted`、`updatedAt`），退出时若 `pid` 归属自身则清理；CLI 子进程**绝不自调 `AXIsProcessTrusted()` / `CGPreflightScreenCaptureAccess()`**（避免 macOS TCC 将 CLI 子进程归属给父进程 Orca/终端而报假绿灯）。
  - `A2Orca --status-json`：单行 JSON 输出 `version`、`bundleIdentifier`、`helperRunning`、`helperPids`、`accessibilityTrusted`、`screenCaptureGranted` 及 `settings`（`defaultNewChat`、`autoAppShot`、`showInDock`、`launchAtLogin`、`visionWindowText`、`targetBot`、`triggerShortcut`、`triggerShortcutDisplay`、`triggerShortcutStatus`、`triggerShortcutMessage`）；`triggerShortcut` 为当前生效快捷键的规范存储值（默认 `double-option`，组合键为 `⌥⌘J` / `F6` 等），`triggerShortcutStatus` 为 `active` / `conflict` / `error` / `inactive` 并附中文提示；仅当 `helperRunning == true` 且状态文件 PID 属于存活 `helperPids` 且未过期（≤120s）时输出布尔权限值，其余情况（未运行、缺失、PID 不匹配、过期）一律输出 `null`
  - `A2Orca --set-pref <defaultNewChat|autoAppShot|showInDock|launchAtLogin|visionWindowText> <true|false>`：持久化后广播 `com.onorca.entry.prefsChanged` 分布式通知并携带 `object: "<key>=<true|false>"`，运行中的 Helper 主线程直接写入自身 `Settings`、即时更新 `NSApp.setActivationPolicy` 与 `helper-status.json`，彻底消除跨进程 `UserDefaults` 磁盘缓存延迟（`launchAtLogin` 走 `LaunchAgentManager`）
  - `A2Orca --set-pref triggerShortcut <double-option|double-command|double-control|double-shift|⌥⌘J|F6|...>`：3.5.0 起支持字符串快捷键配置；规范化为 HotKeySpec 写法后持久化并广播 `object: "triggerShortcut=<规范写法>"`。运行中的 Helper 立即切换监听（双击修饰键切 NSEvent 监听，组合键切 Carbon `RegisterEventHotKey`）；新快捷键冲突/失败时保留上一个可用快捷键，回写 `Settings.triggerShortcut` 并以非 0 退出码与中文原因反馈给调用方
  - `A2Orca --trigger recordShortcut`：打开原生快捷键录制浮窗，用户直接按下组合键即保存并即时生效（Esc 取消）
  - `A2Orca --open-privacy <accessibility|screen>`：打开对应 macOS 隐私设置页（仅由用户操作触发）
  - `A2Orca --trigger <compose|shot>`：通过 `com.onorca.entry.triggerCompose` / `triggerShot` 通知运行中的 Helper 触发派活或框选截图（未运行则返回非 0 与清晰报错）
- 自带图标：`app/make-icon.sh` 把 `app/icon-source.png`（深蓝底虎鲸）裁成 macOS 圆角透明底 1024 PNG，再 `sips` + `iconutil` 打包成 `.icns`，`build.sh` 自动调用（没有第三方依赖）
- 唤起快捷键：默认 **双击 `⌥`（连按两下左或右 Option）**；3.5.0 起可在 Orca 右侧栏 A2Orca 面板实时改为双击 `⌘` / `⌃` / `⇧`（左右键都识别），或 Carbon 组合键（预设 + 直接按下录制，如 `⌥⌘J`、`F6`）。双击修饰键沿用辅助功能权限；组合键走 Carbon 全局热键，触发本身不需要辅助功能权限，抓取选中文字仍需辅助功能。系统占用组合（如 `⌥⌘Space`、`⌘Space`、`⌘Tab`）会被拦截并提示原因，不覆盖原设置；预设已移除 `⌥⌘Space`。组合键被其他程序占用或注册失败时，面板与 `--status-json` 会显示明确的冲突/失败原因，并自动回退保留上一个可用快捷键。缺少权限且没有选中文字和窗口截图时只发轻量系统通知，不弹空面板。默认自动附带当前前台窗口截图（AppShot）与窗口文字（全量 AX + 本机 Vision OCR 合并），有选字一并附带作为重点强调（面板内提供窗口文字预览与「移除窗口文字」一键只发截图、「框选」一键换局部截图与「×」一键移除截图；控制台可关闭「默认附带窗口截图」回退到无选字手动框选模式，并可选开启「视觉模型补充窗口文字」默认关闭）
- 控制台主窗口（`DashboardWindowController`）：点 Dock 图标（仅开启 Dock 时）/ Spotlight / 菜单栏「打开控制台…」/ `A2Orca --show` 打开，统一承载顶部状态条 + 「状态与设置」/「历史记录」双标签页；点红叉或 `⌘W` 仅隐藏窗口，绝不退出后台进程
- 源码：`app/Sources/*.swift`（AppKit + Carbon + CoreGraphics，无第三方依赖）

## 装

需要 Command Line Tools 里的 `swiftc`（`swiftc --version` 有输出就行，不需要完整 Xcode）。

```sh
git clone https://github.com/Jeromelll/a2orca.git
cd a2orca
./app/install.sh
```

只想要图标可以单独跑：

```sh
./app/make-icon.sh                    # 出 app/.build/A2Orca.icns 与 1024 PNG
```

`install.sh` 会做四件事：编译 → 清掉旧流程留在 `dist/` 的副本 → 装到 `/Applications/A2Orca.app`（旧实例先退出再替换）→ 注销并删除构建副本，最后以 `open -g -a /Applications/A2Orca.app --args --background` 静默后台启动（清理全部非白名单 `ORCA_*` 变量、不弹主窗口、不抢焦点；3.0.0 起默认无感驻留、不在 Dock 显示图标，菜单栏图标与 Orca 插件入口同时可用）。注意：`open -g -a ... --args --background` 仅在 App 尚未运行时生效（若 App 已在运行，请用 Orca 插件面板、`A2Orca --show` 或 `open -a A2Orca` 唤出控制台；App 内置单实例保护，重复拉起 `--background` 会静默退出、普通拉起会唤起已有实例的控制台）。

### 安装 Orca 原生插件（`orca-plugin/`）

3.2.0 配套的 Orca 原生插件位于仓库 `orca-plugin/`（`id: "a2orca-control"`，`execution: "trusted-worker"`，`capabilities: ["notifications:show"]`；历史台账按本机本地时区展示时间，点击记录直接在 Orca 内跳转到对应会话，失败记录支持行内重发）。安装与审批须由用户亲自核对权限与指纹后执行：

```sh
# 1. 只读校验并查看贡献项、权限与摘要
orca plugin validate ./orca-plugin --json
orca plugin inspect ./orca-plugin --json

# 2. 发起安装，首次返回 approval_required（exit 3）并打印本次授权指纹 <fingerprint>
orca plugin install ./orca-plugin --json

# 3. 核对权限清单无误后，用上一步输出的真实 <fingerprint> 显式批准
orca plugin install ./orca-plugin --approve <fingerprint> --json
```

构建产物放在 `app/.build/A2Orca.app`，不是仓库根。`app/.build` 是点开头的目录，LaunchServices/Spotlight 默认不索引，所以 Launchpad 里只会看到 `/Applications` 那一份；`install.sh` 装完还会把构建副本 `lsregister -u` 注销并删掉，并对装好的包 `lsregister -f` 重新登记。

只想编译不安装：

```sh
./app/build.sh                       # 产物在 app/.build/A2Orca.app，用固定自签身份签名
open app/.build/A2Orca.app            # 只想试一下；不要拖进 /Applications（用 install.sh）
```

### 固定签名身份（升级不用重新授权）

`app/build.sh` 默认用自签身份 `A2Orca Self-Signed` 签名。身份不存在时会自动退回 ad-hoc 并打警告。

```sh
./app/make-signing-identity.sh            # 建（已有可用的身份就跳过）
./app/make-signing-identity.sh --check    # 只查身份是否存在，不触碰私钥、不触发钥匙串弹窗（0=存在，1=不存在）
./app/make-signing-identity.sh --dry-run  # 只生成证书和 p12 看属性，不导入钥匙串
```

为什么值得：ad-hoc 签名每次重编译 CDHash 都变，macOS 的 TCC 把新包当成另一个程序，升级一次就要重勾一次权限；固定证书后，包的 designated requirement 写的是这张证书的指纹（`identifier "com.onorca.entry" and certificate leaf = H"…"`），重编译、重装都不变。

脚本做的事：`openssl` 生成 10 年自签证书（`keyUsage=digitalSignature`、`extendedKeyUsage=codeSigning`）→ `openssl pkcs12 -export -legacy`（不加 `-legacy` 时 Security.framework 读不了 pkcs12，导入报 MAC 校验失败）→ `security import -T /usr/bin/codesign` 到登录钥匙串。全程不需要管理员，不碰系统钥匙串、不写 TCC 数据库。

唯一需要人动手的一次：私钥 ACL 第一次让 `codesign` 用时，macOS 会弹「codesign 想要使用钥匙串中的密钥」，点「始终允许」。在那之前 `codesign -s "A2Orca Self-Signed"` 报 `errSecInternalComponent`，脚本会识别这个状态、打印「等主人在钥匙串弹窗点始终允许」并以 1 退出，不会假装成功（这时 `build.sh` 会退回 ad-hoc）。点完之后重跑一次就是 ✓，不会重建身份。

`security find-identity -v -p codesigning` 的「Valid identities only」是 0 条属正常：自签证书不在系统信任链上，所以 `-v` 不列它；不带 `-v` 的 `find-identity -p codesigning` 能列出，`codesign -s` 也能用。**判断能不能签要以真签一次为准**，脚本就是这么判的。

手动验收二进制（不开界面）：

```sh
/Applications/A2Orca.app/Contents/MacOS/A2Orca --self-check   # 0 通过 / 1 失败
```

`--self-check` 会打印唤起快捷键解析/格式化、泛化双击修饰键检测器（⌥/⌘/⌃/⇧ 左右键与 `resetForBlocked`）、热键换算、发送/重发/切换默认 bot argv（含 `--from app:a2orca`、`--new-chat`、`--image`、`--title`、`retry [id]`、`target <bot>` 与 `ORCA_*` 前缀环境变量清理）、截图坐标与刘海屏裁剪、双击修饰键 2.3.0 AppShot 分流与 `WindowTargetSelector`、3.1.0 AX 文本树格式化/深度与节点与字符截断/省略标记、`AXCaptureTarget` 降级状态与 `AppShotContext` sidecar 往返（0600）、仅容器无文字判 `ax_empty`、Chromium/Electron `AXManualAccessibility`/`AXEnhancedUserInterface` 访问开关、`AXSecureTextField` 值脱敏、AX 窗口匹配纯函数、`--appshot-context` argv、AX 三态、Esc 判定、动态 `defaultNewChat` 路由、3.2.1 面板自动路由起始 @ 提示、Enter/⌘Enter 入口分流文案与底部展开 visibleFrame 夹取、HistoryStore 解析、单实例与外部前台应用追踪、强制激活策略、3.0.0 `showInDock` 默认 `false` 与 `HelperCLI`（`--status-json` 从状态文件读真实权限与快捷键状态、缺失/PID 不匹配返回 `null`、`--set-pref` 携带 `key=value` 通知负载、`--trigger` / `--open-privacy`）、3.5.0 唤起快捷键（设置缺省与非法回退、双击修饰键泛化、组合键解析格式化、冲突映射与即时切换回退、录制映射、`triggerShortcut` 字符串通知热更新）、3.5.1 窗口按钮 tooltip 与最大化 frame 留边距/极小屏夹取、状态项可见性、bot 数量检查（self-check 共 105 项，全过退出 0）；它不弹窗、不申请权限、不发送任何东西。最后两项权限只打印原始值、标注「仅供参考」，**不计入通过率**——从终端或 CLI 跑时这两个值可能继承调用方的授权（比如终端本身已授权），并不代表 app 本体被授权。`verify.sh` 还会以 `.prohibited` 离屏方式编译并运行 `app/tests/offscreen-ui/main.swift`（覆盖强制跨应用激活与五场景自动聚焦指令框、`WindowTargetSelector` 窗口筛选与 3.0s 共享预算、2.3.0 并行 AppShot + 选字分流、3.1.0 AppShot AX 文本树格式化/多窗口匹配/focusedWindow 兜底/五种降级状态与取消令牌/离屏 `.prohibited` 不触碰真实 AX、ComposePanel AX 上下文透传与「含窗口文字」/降级短标、sidecar 发送与清理、移除/框选清空 AX 上下文、面板截图/强调选字双展示与「框选」/「×」按钮及移图框选取消保留按钮、控制台主窗口离屏构造/切页/设置联动/重发报错反馈/后台异步加载、HistoryStore 文件名先截断解析、BotCatalog 共享目录锁与坏 JSON 防覆盖保护、LaunchAgentManager 临时目录 plist 读写、ExternalAppTracker 焦点还原（含过滤已退出应用）与单实例策略、3.0.0 `HelperStatusStore` 原子落盘/清理、`--status-json` 真实权限与 `null` 降级边界、携带 `key=value` 的分布式通知热更新、双击 `⌥` 状态机含左右键重叠与 `resetForBlocked`、AX 三态严格判定与慢 App 剪贴板回退、面板 Esc 闭环、IME 组字保护、发送中防误关、标准编辑快捷键、Enter/⌘Enter/⇧Enter 动态路由、3.2.0 ComposePanel 重设计（无 Bot 选择器 / 自动路由提示 / 指令占位符 / 上下文卡片按需展示 / 即发即关 / 无内容守卫）、3.2.1 面板近屏幕底部多行状态展开不越界与占位符绘于光标之下、3.5.1 面板顶部关闭/最小化/最大化·还原三按钮存在与热区/不遮挡、发送中禁用与关闭同 Esc/cancel 语义、最小化收起保留草稿并按当前屏恢复、最大化铺满 visibleFrame 留 12pt 边距且各预览区伸展无约束冲突、还原 460 宽自适应高度、并发取消剪贴板与多屏坐标，全程零弹窗）。

## 控制台主窗口、Dock 显示与菜单栏入口

3.0.0 起默认关闭「在 Dock 显示图标」（无感后台驻留，由 Orca 原生插件 `orca-plugin/` 在 Orca 底部状态栏与右侧栏提供统一控制入口；用户可在插件面板或控制台随时开启 Dock 图标），且无论菜单栏是否拥挤都随时能通过 Orca 插件或 `--show` 控制：

- **静默后台启动（`--background`）与单实例保护**：`app/install.sh` 与开机自动启动 LaunchAgent 均传 `--background`，仅在后台常驻（不弹主窗口、不抢焦点；仅开启 Dock 时在 Dock 显示运行点）。`open -g -a ... --args --background` 仅在 App 未运行时生效；启动时检查同 Bundle ID 是否已有运行实例，有则 `--background` 静默退出、普通启动则通过分布式通知唤起已有实例控制台并退出，杜绝双进程。
- **随时打开「A2Orca 控制台」**：
  - 点击 Dock 图标（仅开启 Dock 时）、Spotlight 搜索 A2Orca、访达双击或 `open -a A2Orca`（走 `applicationShouldHandleReopen`，窗口最小化到 Dock 时先 `deminiaturize(nil)` 再前置）
  - 终端：`/Applications/A2Orca.app/Contents/MacOS/A2Orca --show`（已经在跑的话通知运行实例把控制台叫出来，自己退出 0）
  - 菜单栏图标 →「打开控制台…」「历史记录…」「框选截图」「试着派活」「退出 A2Orca」
- **关窗不退出**：点控制台红叉或按 `⌘W` 只关闭隐藏窗口（`applicationShouldTerminateAfterLastWindowClosed` 返回 `false`），后台继续监听唤起快捷键（默认双击 `⌥`，可在 Orca 面板修改）。
- **单窗激活、自动聚焦指令框与焦点归还**：弹出 `ComposePanel` 或 `CaptureOverlay` 之前，若控制台主窗口正处于可见态，先调用 `orderOut(nil)` 隐藏，再通过强制激活 `NSApp.activate(ignoringOtherApps: true)` 接管键盘焦点（macOS 14–26 的无参 `NSApp.activate()` 属协作式激活，Chrome/Cursor/Orca 等前台 App 未主动调用 `yieldActivation` 时会被系统直接忽略，导致面板浮在最前却无法直接打字）。面板设 `becomesKeyOnlyIfNeeded = false`、`initialFirstResponder = instructionTextView`，并在 `show(near:)`、首次 `windowDidBecomeKey` 与下一轮主线程 runloop 自动把光标落进「指令」输入框末尾（零点击直接打字，且用户主动点进上方选字框后绝不抢回焦点）；同时 `AppDelegate` 监听 `NSWorkspace.didActivateApplicationNotification` 持续记录最近外部前台应用，关闭或发送后准确把焦点还回用户原本使用的外部 App。
- **清爽无噪音**：菜单栏图标在有空位时照常可用；控制台不再展示「菜单栏图标被挤到屏幕外了」红色横幅，避免冗余干扰（Dock 图标与 `--show` 已提供稳定入口）。

判断「在不在屏幕上」用的是整块屏幕的 `frame`，不是 `visibleFrame`：菜单栏本身就在 `visibleFrame` 之外（visibleFrame 从菜单栏下沿开始），拿它判断会把正常显示的项也判成看不见。要求九成宽高都落在屏幕内才算可见——被挤出去的项实测 frame 是 `{0, -22, 24, 22}`，只与屏幕上沿重叠 0～十几个点。

控制台里的权限状态、设置与历史台账都会在窗口打开、获得焦点或 App 激活时自动刷新，控制台与面板文案跟随当前唤起快捷键；辅助功能新授权时自动重挂双击修饰键监听，不需要重启。

## 两项授权

App 不会跑 `tccutil`、不会改系统库文件，只在首次引导或触发用到时指引授权。

**辅助功能**（**双击修饰键类唤起快捷键在外部 App 生效以及读取当前选中文字的前提**；组合键走 Carbon 全局热键，不需要辅助功能权限；未授辅助功能前，macOS 全局键盘监听在外部 App 收不到事件，仅可从菜单栏点「框选截图」或在本 App 窗口内使用）：在引导窗口点「去授权」。

1. 系统设置 → 隐私与安全性 → 辅助功能
2. 打开 `A2Orca`

辅助功能加完后，App 的低频状态检查与窗口激活回调会自动重新挂载双击修饰键全局监听，即时生效无需重启（屏幕录制不同，见下面第 3 条）。

如果系统设置里还留着旧的 `A2Orca` 条目（换过包、签名变了留下的），那条勾上也不生效：先点 `−` 删掉，再用引导窗口里的「去授权」重新添加。换到固定签名身份之后，这一步只需要做一次。

**屏幕录制**（无选字时按唤起快捷键自动进入框选截图）：在引导窗口点「去授权」，或从菜单点「框选截图」触发系统提示。

1. 系统设置 → 隐私与安全性 → 屏幕录制
2. 打开 `A2Orca`
3. 系统会要求「退出并重新打开」App —— 这是 macOS 对屏幕录制的固定要求，不是 App 的行为

## 怎么用：唤起快捷键（默认双击 `⌥`）附带 AppShot + 选中文字强调

**默认唤起快捷键：双击 `⌥`（连按两下左或右 Option 键）；3.5.0 起在 Orca 右侧栏 A2Orca 面板「常规设置 → 唤起快捷键」可改为双击 `⌘`/`⌃`/`⇧`（左或右键都识别）或组合键（预设 + 直接按下录制，如 `⌥⌘J`、`F6`）**

- 判定阈值：两次完整「按下→松开」，每次按住 `≤ 0.35s`、两次间隔 `≤ 0.35s`，触发后进入 `0.50s` 冷却期防三击抖动。
- 零误触发保护：双击修饰键过程中只要夹杂其他修饰键（如双击 `⌥` 时按了 `⌘`，即 `⌥⌘O`）、任意普通按键（如 `⌥+←` 跳词、`⌥+e` 输入符号）或鼠标点击/拖拽（如 `⌥+拖拽`），状态机立即重置，绝不误触发；`CapsLock` 不影响双击。

**并行抓取与自动分流（默认 `autoAppShot = true`）**：

1. **自动抓前台窗口截图（AppShot）**：
   - `WindowTargetSelector` 遍历 `CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements])`，按 z-order 选出当前前台外部 App 的最顶层正常可见窗口（`layer == 0`、`alpha > 0`、`width >= 80 && height >= 80`），窗口与屏幕回退共享统一 `3.0s` 总预算（窗口 `-x -o -l <windowID>` 最多占 `2.0s`，失败且剩余预算 `> 0.25s` 时回退捕获鼠标所在整屏 `-x -R`，绝不超总预算；调度看门狗超时 `4.0s` 严格大于 AppShot 总预算，支持取消令牌并收割超时子进程）。3.5.2 起截图本身不再总是面板弹出前完成：窗口截图一落盘即先弹面板；若选字先读到有效文本则先弹面板，窗口 `-l` 截图继续在后台补齐。面板一旦已上屏就立即取消整屏回退令牌（`screenFallbackCancellation`），只允许只截目标外部窗口的 `-l` 截图、禁止整屏 `screencapture -R` 回退，绝不把已上屏的 A2Orca 自身窗口截进图里；AX 遍历 / Vision OCR / `⌘C` 选字回退继续在后台补齐，不再等全量上下文才上屏。
   - **3.5.2 渐进式上下文（流式回填）**：截图阶段产物先以 `windowTextPending=true` 上屏（只显示截图，不提前展示降级标签；但保留 App/bundleId/窗口标题元数据，发送时若仍 pending 会写 `axStatus=ax_timeout` 的降级 sidecar，bridge 据此回退 OCR/路由）；AX 拿到非空文本后先回填 AX 文本（不等 OCR 完成），Vision OCR 合并完成后再回填 `ax+ocr`（或最终降级状态）；选字（含 `⌘C` 回退）迟到时回填内容卡片，不覆盖用户已编辑/已有内容，用户点过「移除窗口文字/截图」或切到框选后迟到回填被丢弃。选字读取以 source PID 为目标：`AXUIElementCreateApplication(pid)` 优先并用 `AXUIElementGetPid` 校验归属，SystemWide 不属源 PID 时丢弃；`⌘C` 用 `CGEvent.postToPid` 定向投递。选字先弹面板后会立即取消整屏回退截图（只允许窗口 `-l` 截图继续），绝不再把已上屏的 A2Orca 面板截进 AppShot；点「框选」进入遮罩不清空后台会话，取消遮罩保留旧窗口文字并继续补齐，只有新 region 截图确认替换时才作废旧 generation。发送时若确实有后台任务仍在跑，面板才显示「正在补齐窗口上下文…」并最多等待 `0.9s`（`TriggerContextSession.defaultSendWait` / `ComposePanelController.defaultContextWaitTimeout`）等它补齐，到点按已就绪部分带来源标记降级发送，发送前恢复「正在发送…」状态；发送请求一旦构造即冻结后续回填，绝不改写已发内容或重复发送。最小化保留同一面板与后台补齐；关闭、取消、发送、切到框选并替换或新一轮唤起会取消上一轮令牌并递增 generation，丢弃所有迟到回调与未交付的临时截图。
   - **3.3.0 窗口文字（全量 AX + Vision OCR）**：窗口截图的同时在后台线程（绝不在主线程）用 `AXUIElementCreateApplication(目标 pid)` 读 `kAXWindowsAttribute`，按窗口标题（空白规范化后精确）或 CGWindow bounds 与 AXPosition/AXSize（容差 24pt）匹配目标窗口；匹配不到再退 `kAXFocusedWindowAttribute`（仅当焦点窗口标题与目标标题一致），否则记 `ax_unavailable`。只读目标 App 的窗口列表标题/几何用于定位，并只遍历目标窗口子树，不读取其他 App 或全局屏幕内容；对 Chromium/Electron（Chrome、飞书、Slack、Cursor、VS Code 等）会先对目标 App 元素尝试 `AXUIElementSetAttributeValue(..., "AXManualAccessibility" / "AXEnhancedUserInterface", kCFBooleanTrue)` 打开内容 AX 子树，非 Chromium App 返回不支持/失败时静默忽略。读取 `kAXValueAttribute` 时若角色为 `AXSecureTextField`，或角色为 `AXTextField`／`AXTextArea`／`AXComboBox` 等文本控件且 `kAXSubroleAttribute` 为 `AXSecureTextField`（AppKit 真实密码框）直接跳过不读，密码值不会进正文。迭代 DFS 按时间（0.8s）/访问节点（12000）/内容节点（600）预算全量遍历，**不设固定深度截断**；容器角色（AXWindow/AXGroup/AXScrollArea/AXWebArea/AXList/…）跳过 title/value/desc/AXURL 读取且不占内容节点预算；预算耗尽时保留已读内容并追加「还有 N 个分支未读取」尾注。输出扁平可读文本流：每行一个真正带文字的节点，不出现 `AXRole "..." desc="..."` 字段拼装，title/description 重复自动去掉，AXLink 保留 AXURL，段落/文本区单节点保留至 4000 字（总字符上限 8000）；只有容器壳无文字返回 `ax_empty`。窗口截图落盘后并行运行本机 Apple Vision OCR，与 AX 文本按行合并去重（规范化匹配 + 长行二元组覆盖率），OCR 补充带 `[OCR 补充]`，来源写入 sidecar `windowTextSource`（`ax` / `ax+ocr` / `ocr` / `+vision`）；AX 不可用或未暴露内容时不静默丢，直接以 OCR 文本兜底并标注来源。可选 `visionWindowText`（默认关闭，环境变量 `A2ORCA_VISION_WINDOW_TEXT` 优先）在面板后台异步调用本机 Magpie 网关（`http://127.0.0.1:3425`，模型按 `/v1/models` 的 `modalities.input` 含 image 选择，8 秒超时，不直连外部 provider、不存 key）；超时/失败静默降级且不阻塞面板收起与发送。App 的 bundle id 与本地化名称取 `NSRunningApplication(processIdentifier:)` 的 `bundleIdentifier` / `localizedName`（名称可退 `CGWindow` ownerName）。截图走 screenFallback 时仍带 frontmost app 的 bundleId/appName、窗口标题为空并标 `ax_no_window`；AX 与 OCR 都无文字时照常发纯截图并带对应降级状态（`ax_not_granted` / `ax_timeout` / `ax_unavailable` / `ax_empty` / `ax_no_window`）。
   - 与 AppShot 并行执行 `SelectionReader`：先做只读 AX 探测（Chromium/Electron 才尝试打开内容 AX 子树且按 PID 只尝试一次，两个 AX 开关 Set 前都重算剩余超时；沿焦点元素祖先链最多 32 层，`CFEqual` 防循环；总预算 0.6s、单次请求超时按剩余预算动态收缩，遇到 `cannotComplete`/`apiDisabled`/`invalidUIElement` 立即早退，包括 `AXParent`/`AXWindow` 查询错误也 fail-closed）。每个节点先读 `AXRole` + `AXSubrole` 并直接检查焦点元素 `kAXWindowAttribute` 的窗口 role/subrole：真实密码框（`AXTextField` + `AXSecureTextField`）只读角色/子角色后立即判 `.unavailable`，绝不读取 `AXSelectedText` / `AXSelectedTextRange` / `StringForRange`；模态弹窗按 role/subrole 的 `AXSheet` / `AXDialog` / `AXSystemDialog` 拦截，且先扫完整条祖先链再决定是否返回文字。支持 `AXSelectedText`、`AXSelectedTextRange` + `StringForRange`、`AXSelectedTextMarkerRange` + `StringForTextMarkerRange`、`AXSelectedTextRanges`；一旦读到有效文字，当前节点跳过剩余选区属性，后续祖先只读 role+subrole+parent（≤3 IPC/层）。`.confirmedEmpty` 仅限原生单一文本控件（`AXTextField`/`AXTextArea`/`AXComboBox`），`AXWebArea`/`AXGroup` 等容器角色空 marker/ranges 不判空；空文本/无法解析的 `SelectedTextRanges` 数组也不会误判空。3.5.4 起不再对「AX 没给选区」盲发 `⌘C`：只有上下文安全（非密码框/模态弹窗、非 Preview、非图片查看器/锁定容器、系统未处于 Secure Event Input）且 AX 未确认空选区时才回退 `⌘C`（0.55s/0.65s 稳健探测并原样还原剪贴板，带 `org.nspasteboard.TransientType`）；Chrome/Electron WebArea、终端、编辑器等安全文本上下文在 AX 未暴露选区属性时仍可回退；首次触发 Chromium/Electron 或 GPU 终端（Alacritty/Kitty/WezTerm 等）在 `kAXFocusedUIElementAttribute` 返回 `.noValue`/`.attributeUnsupported` 时，经 `kAXFocusedWindowAttribute` 验证窗口非 `AXSheet`/`AXDialog`/`AXSystemDialog`、非安全输入后允许回退；`.cannotComplete`/`.apiDisabled` 立即中止且不回退 SystemWide。微信不整包加白名单，按窗口/元素特征区分聊天窗（允许回退）与图片查看器（`AXImage`/图片窗标题/容器，永不回退）。读到文本直接返回，确认空选区记 `.confirmedEmpty` 绝不复制，Preview 全程禁用复制回退只用只读 AX，图片查看器/未知容器记 `.unavailable` 且零键盘合成、零剪贴板读写。
3. **汇总弹出派活面板（3.2.0 紧凑三段式，3.5.1 增加窗口控制按钮）**：
   - **顶部窗口控制与来源上下文**：左上角三枚交通灯按钮（红关闭 / 黄最小化 / 绿最大化·还原，22×22 热区、带中文 tooltip，悬停/按下有明暗与光晕反馈）紧邻来源 App 图标、名称与可选窗口标题；3.5.1 起纯鼠标也能关闭、收起或放大面板：关闭与 `Esc`/「取消」同语义（发送中三按钮禁用并拦截，防误关丢草稿；正常关闭走 `cancel()` 清理与焦点归还，最大化态发送中 tooltip 明确写「还原窗口（发送中暂不可用）」）；最小化真正收起面板并保留草稿/截图与缩放态（默认 accessory App 无 Dock 图标，系统最小化到 Dock 不可靠，因此采用 `orderOut` + 可恢复收起态；再次按唤起快捷键、点菜单栏「试着派活」或在 Orca 插件面板点「试着派活」会原样恢复同一面板，并夹回当前屏 visibleFrame）；最大化铺满当前屏 `visibleFrame` 并留 12pt 边距（不盖菜单栏/程序坞），最大化态禁用背景拖动与窗口移动，任何拖动/移动后都会按当前屏 visibleFrame 夹回，窗口始终不出屏；普通态拖动同样夹回 visibleFrame。指令输入框、选字卡片、窗口文字预览、截图预览随宽度/高度伸展且无约束冲突，再次点击还原为 460 宽自适应高度并回到当前屏可见范围。有截图时显示紧凑截图卡片（缩略图 + 「窗口截图 · <窗口/App 名>」徽标；AX 有文本时追加「· 含窗口文字」，降级时显示「无窗口文字 · 未授权/超时/不可用/空」短标），有选中文字时显示紧凑选字卡片（与截图同时存在时标注「选中内容 · 重点强调」），空卡片不占位。
   - **有 AppShot + 无选中文字**：直接弹出带窗口截图的紧凑面板（隐藏空选字框，不再强迫手动拖框）。
   - **无 AppShot + 有选中文字**（如未授屏幕录制权限或关闭了默认 AppShot）：弹出带选中文字的面板（未授录屏时给柔和提示）。
   - **无 AppShot 且无选中文字**：严守「绝不弹空面板」红线，仅发非阻塞轻量通知指引授权。
   - **面板截图与窗口文字快捷操作**：截图卡片右上角提供「**框选**」（一键收起同一面板切入局部框选遮罩替换整窗 AppShot，不关闭重建面板，保留已输指令草稿、选中文字与缩放态，遮罩中按 `Esc` 取消或截图失败也会原样带回旧图、窗口文字和草稿；框选成功替换成 `regionSelection` 时清掉原窗口 AX 文本，不把原窗口文字冒充选区上下文）与「**×**」（一键移除本次截图并清掉 AX 文本，标题变为「未附截图」并保留「框选」按钮方便继续补图；移除截图后也可以只填非空指令直接发送）；有窗口文字时另有一张预览卡片展示本次将附带的文本（来源与字数），「**移除窗口文字**」一键只发截图，面板状态与发送 payload（不带 `--appshot-context`）一致。
   - **关闭默认 AppShot**：在控制台关闭「默认附带窗口截图」后，回退为经典的「有选字发文字、无选字进手动框选截图」行为。
4. **派活面板操作**：
   - 鼠标边弹出浮动面板并立即获得键盘焦点（先隐藏可能可见的后台控制台，关闭或发送后自动把焦点还给来源 App）；支持标准编辑快捷键（`⌘V` / `⌘C` / `⌘X` / `⌘A` / `⌘Z` / `⇧⌘Z`）。
   - **主指令输入框**自动聚焦并显示占位提示「要它做什么…」（占位符绘在正文/光标之下，空态聚焦不会盖住插入光标）；下方一行浅色提示「自动路由 · 指令开头写 @Bot名 / @新会话 可指定」。3.2.0 起面板不再展示「发给」Bot 下拉或固定默认 Bot 目标，发送由桥自动按话题路由；面板按当前 Bot 列表与 `config.targetBot` 动态解析出默认 Bot 后发送 `--bot <默认 Bot>` 进入自动路由入口（解析规则：配置的 `targetBot` 有效时优先 → 存在名为「主」的 Bot 时兼容用它 → 否则存在名为「总管」的 Bot 时优先用它 → 否则列表第一个；列表为空不发明 Bot）。需要指定目标时只在指令**开头**连续写 `@Bot名` / `@新会话`（router.parseOverrides 只匹配开头的 @ token），写在指令中间不会生效；IME 组字/取消组字和直接改写输入框文字都会显式触发整视图重绘，占位提示不会残留碎片或消失。底部状态/错误/提示展开时面板会按当前所在屏的 visibleFrame（8pt 安全边距）重新定位：顶部有空间保持顶边向下展开，靠屏幕底部时保持底边向上展开，不会把状态或按钮挤出屏幕。
   - **底部操作区**：快捷键提示为「Enter 新建（自动路由）· ⌘Enter 入口（固定入口）· ⇧Enter 换行 · Esc 取消」（`defaultNewChat=false` 时反转为「Enter 入口（固定入口）· ⌘Enter 新建（自动路由）…」），独立占一行整宽，460pt 面板宽度下完整可见；状态（仅发送中/失败/入队时内联显示）与「取消」/「发送」同行，footer 信息最大宽度与状态文本折行宽度对齐。顶部来源 App 名保留完整，超长窗口标题先截断。
   - **默认 `Enter`（或点「发送」按钮）按控制台「默认 Enter 投递」设置执行**（默认「新建独立会话」，传 `--new-chat`，走自动路由，发完立刻出现在目标 bot 会话列表顶部，标题优先取指令摘要，不带 `[入口]` 前缀，多任务互不阻塞）、**`⌘Enter` 自动走另一种投递方式**（默认走 `mode=entry`：App 入口跳过自动路由、固定发到默认 Bot 的入口会话 `[入口] <默认 Bot>`；指令开头显式 `@Bot` 覆盖仍生效），底部快捷键提示与发送按钮 tooltip 随设置实时同步；`⇧Enter` 换行、`Esc` 取消（由 local key monitor + `performKeyEquivalent` + `NSTextViewDelegate` + 窗口层组成闭环；中文输入法组字态 `hasMarkedText()` 按 `Esc` / `Enter` / `⇧Enter` / `⌘Enter` 均交还输入法绝不误关/误发；`F5` / `⌥Esc` 不会误关面板）。每次发送结束（成功或失败）自动刷新控制台「历史记录」标签页。

发送走 `a2orca send --bot <解析出的默认 Bot> --source-app <App 名> --text-file - --from app:a2orca [--new-chat] [--title <窗口标题>] [--image <截图>] [--file <附件>] [--appshot-context <临时 JSON sidecar>] [--instruction <输入>]`（默认 Bot 是自动路由兜底，也可由指令开头的 `@Bot名` / `@新会话` 覆盖），选中文字经 stdin 送进去；AX 文本不塞 argv，App 在有窗口上下文时把 `{appName, bundleId, windowTitle, axStatus, axText, windowTextSource}` 写到临时目录 sidecar（JSON）并传 `--appshot-context <路径>`，bridge 读取后交给 `composeBody`，读取失败/缺失时优雅忽略该参数、不影响截图发送；发送完成或失败回调后 App 清理临时文件，启动时 `Screenshot.sweepStale` 会无条件清掉所有 `appshot-context-*.json`（截图仍按一天前清理）；sidecar 文件权限固定 `0600`。`--appshot-context` 只在同时带 `--image` 时输出 AppShot 块，单独传会被忽略。3.5.2 起路由阶段需要 OCR 背景时，会优先复用正文里 AppShot 已带出的窗口文字（`routeMeta.ocrReused=true`），不再重复拉起 Python Vision OCR；仅当窗口文字为空/降级时才回退原有 OCR。outbox 里存的是拼好的最终完整正文，之后 `a2orca retry` 重发不依赖临时 sidecar。当同时传 `--image` 与选中文字时，正文会清晰分成「已附当前窗口截图（AppShot）：」与「选中内容（重点强调）：」两块；带 `--appshot-context` 时 AppShot 块顶部加 `App：<App 名>（<bundleId>）` 与 `窗口：<窗口标题>`，图片下方附 `窗口文字（AX / AX + OCR / 截图 OCR；AX 不可用）：` 与扁平可读文本流（或带中文说明的降级标记 `ax_not_granted` / `ax_timeout` / `ax_unavailable` / `ax_empty` / `ax_no_window`）；Chrome 扩展不传该参数，正文与旧格式完全兼容。指令原样传：含换行、含引号、以 `-` 开头、带缩进都不裁不改。子进程环境会按前缀剔除全部非白名单 `ORCA_*` 变量（含 `ORCA_TERMINAL_HANDLE`、`ORCA_PANE_KEY`、`ORCA_ENVIRONMENT`、`ORCA_PAIRING_CODE`、`ORCA_*_TOKEN` 及任意未知键，仅白名单保留 `ORCA_CLI_COMMAND` 与 `ORCA_BIN`），`app/install.sh` 拉起 App 时同样先全量清理；发送桥调用 `orca agent launch` / `orca agent send` 与 `orca chat rename` 均显式传 `--environment local`，在目标 bot 主目录（`~/.orca/bots/*/bot.json` 按 `name` 匹配）里建/复用普通聊天会话，prompt 前带 A2Orca 消息头 `[来自 A2Orca]`，不再走 `orchestration send`、不再出现 `botRequest` / `Reply:` 指令。`--from` 只用于会话标题与 outbox 记录（`app:a2orca`，Chrome 扩展保留 `ext:orca-select`，旧 outbox 条目中的 `a2orca` 或空值重发时归一化为 `app:a2orca`）。发送成功面板收起并归还焦点，不弹通知，1.6 秒内不再响应唤起快捷键（防止连按开出两个面板）。失败时**面板留着、草稿留着**，底部状态行显示桥返回的原因：

- 一般失败：红字，可以原地按 `Enter` 重发
- 退出码 2（已经写进 outbox）：橙字提示「要重发运行 `a2orca retry`」，并把发送按钮禁用（标成「已入队」），避免再按 `Enter` 多出一条重复条目

发送中受保护：正在调用发送桥期间禁用「取消」与顶部三枚窗口按钮并拦截 `Esc`（状态行提示发送中暂不关闭），防止误关丢草稿；发送失败或入队后立即恢复可关闭。面板最小化只收起窗口、不取消任务也不清截图草稿，焦点还给来源 App；再次唤起时恢复原面板与草稿。

也可以随时从菜单栏点「框选截图」直接框选，或点「试着派活」打开手动输入面板：面板处于最小化收起态时，「试着派活」恢复原面板与草稿；「框选截图」保持面板隐藏直到框选完成（避免恢复出来的面板被截进选区），选完复用同一面板替换截图并保留草稿与缩放态，失败或 Esc 取消则保留原截图与窗口文字原样恢复。选区会在拖拽的那块屏幕内裁掉越界部分；多屏各拖各的，不跨屏框选。

## 截图坐标怎么换算

`-R` 吃的是**点**，不是像素。本机实测：在 2x 屏上抓 `-R 0,0,100,100`，落盘 PNG 是 200×200。所以传给 `screencapture` 的宽高保持点值，Retina 缩放由 `screencapture` 自己处理，不需要乘 2。

坐标系要翻一次。AppKit 的原点在主屏左下、y 向上；`screencapture -R` 的原点在主屏左上、y 向下（CoreGraphics 全局坐标）：

```
cgX = appKitX
cgY = 主屏高 - (appKitY + h)
w   = appKitW
h   = appKitH
```

主屏 origin 是 (0,0)，所以「主屏高」就是 `NSScreen.screens[0].frame.maxY`。副屏在主屏左侧或上方时坐标是负的，公式不变（副屏在主屏上方会出现负的 cgY，`-R` 接受）。

落盘像素尺寸 = 选区点数 × 该屏 `backingScaleFactor`（`--self-check` 里断言了 300×100 点 → 600×200 像素）。多屏不同缩放混用时，每块屏按自己的缩放因子出图。

## 无权限时怎么降级

| 情况 | 行为 |
|---|---|
| 没给辅助功能 | **双击修饰键类唤起快捷键在外部 App 生效与读取选中文字需要「辅助功能」**（未授权前 `NSEvent` 全局监听在外部 App 收不到键盘事件，仅可从菜单栏点「框选截图」或在本 App 窗口内点「试着派活」/ 本地触发；组合键走 Carbon 全局热键不需要辅助功能即可触发）；本 App 窗口内触发若已授录屏会切入框选截图并提示补授辅助功能，双权限缺失则仅发轻量通知绝不弹空面板 |
| 给了辅助功能但没选中文字 | 只读 AX 沿焦点元素祖先链探测（role+subrole+窗口安全门、最多 32 层、0.6s 预算；找到文字后祖先不再查选区属性）；读到文本直接用，原生单一文本控件双确认空记 `.confirmedEmpty`（容器角色空 marker/ranges 不判空），密码框/模态弹窗/Preview 锁定文档/图片查看器/未知容器记 `.unavailable`，两者都不发 `⌘C`、不读写剪贴板；安全文本上下文（Chrome/Electron WebArea、终端、GPU 终端、编辑器、微信聊天窗等）在 AX 未暴露选区属性或首次触发无焦点元素时经窗口安全门验证后可走 `0.55s`/`0.65s` 稳健 `⌘C` 探测并原样还原剪贴板（带 `TransientType`）；微信图片查看器永不回退；Preview 永不走复制回退。确认无选字后：有录屏自动进入框选截图，无录屏发轻量通知，绝不弹空面板 |
| 菜单栏图标看不到（被挤出去） | 推荐在 Orca 右侧栏 A2Orca 插件面板管理，或运行 `--show` / `open -a A2Orca` 打开控制台（亦可在设置里开启 Dock 图标） |
| 面板打开时桥失败 | 面板和草稿都留着，状态行红字给出原因，可原地重试；发送中拦截 Esc 防误关丢草稿 |
| 找不到 `~/.orca/bots` 下的任何 bot | 发轻量通知指出检查目录（不弹阻塞弹窗），不发送 |
| `~/.local/bin/a2orca` 不存在 | 状态行红字提示先按 v1 文档建软链，不静默失败 |
| GUI 启动后每次发送都失败（退出码 127 / `env: node: No such file or directory`） | 已修：`SendRequest.swift` 给子进程显式设 `PATH`，前缀 `/opt/homebrew/bin:~/.local/bin:/usr/local/bin`。从 Finder / Launchpad / 登录项起的 App 只继承 `/usr/bin:/bin:/usr/sbin:/sbin`，而发送桥的 shebang 是 `#!/usr/bin/env node` |

## 控制台：状态与设置 / 历史记录

点 Dock 图标（仅开启 Dock 时）或菜单栏「打开控制台…」进入 `A2Orca 控制台`（约 `680×560`，可缩放，最小 `600×460`）：

1. **顶部常驻状态条**：显示虎鲸图标、`A2Orca 3.5.6` 与实时运行指示灯（辅助功能已授为绿灯，未授为橙灯），文案跟随当前唤起快捷键，右侧提供「试着派活」「框选截图」「退出 A2Orca」。
2. **标签页「状态与设置」**：
   - **系统权限区**：实时检查辅助功能与屏幕录制，提供「去授权」/「打开设置」按钮。
   - **默认目标 Bot（自动路由兜底 Bot，同时兼容 CLI / 旧入口）**：从 `~/.orca/bots/*/bot.json` 读取，修改后在后台调用 `a2orca target <bot>`（与发送桥共用同一 `config.json.lock` 目录锁写口，失败时自动回滚下拉选中并提示错误；直写工具函数同样持锁且遇到损坏 JSON 绝不覆盖），完整保留 `entryChats`、`defaultInstruction` 等已有字段。自动路由未命中专职 Bot、以及 CLI / 旧入口发送时使用这个默认 Bot；面板发送的 `--bot <默认 Bot>` 会被路由器视为自动路由基线，不算手动定向。
   - **默认 `Enter` 投递方式**：可在「新建独立会话」与「复用固定入口会话」间切换（持久化至 `Settings.defaultNewChat`，默认「新建独立会话」）；修改后，下次打开 `ComposePanel` 时按新设置映射 `Enter`/`⌘Enter` 并显示对应底部提示文案（新建走自动路由；入口为 `mode=entry`、App 入口跳过自动路由固定入口）。
   - **唤起快捷键**：可在 Orca 右侧栏 A2Orca 面板修改（默认双击 `⌥`；双击 `⌘`/`⌃`/`⇧` 或组合键预设/直接按下录制），持久化到 `Settings.triggerShortcut`，修改后通过分布式通知即时切换监听、无需重启；组合键冲突或失败时显示原因并保留上一个可用快捷键。3.5.5 起使用组合键（如 `⌥P`）时同时启用双击 `⌥` 备用触发，两种方式都可用；双击 `⌥` 需要辅助功能权限（组合键本身仍不需要）。
   - **默认附带窗口截图（AppShot）**：开关默认开启（`Settings.autoAppShot`），开启后按当前唤起快捷键自动附带当前前台窗口截图并并行附带选中文字（重点强调）；关闭后回退到无选字时手动框选截图。
   - **在 Dock 显示图标**：开关 3.0.0 起默认关闭（`Settings.showInDock`），切换即时生效（通过 `--set-pref` 修改也会通过分布式通知热刷新，无需重启）。
   - **开机自动启动**：由 `LaunchAgentManager` 管理 `~/Library/LaunchAgents/com.onorca.entry.plist`（`ProgramArguments = ["/Applications/A2Orca.app/Contents/MacOS/A2Orca", "--background"]`、`RunAtLoad = true`、`KeepAlive = false`，不调用外部进程）。
3. **标签页「历史记录」**：
   - 由 `HistoryStore.loadRecent` 先按文件名倒序截断再解析 `~/Library/Application Support/a2orca/outbox/*.json`（取最近 100 条，坏 JSON 容错），并在后台队列异步刷新（带递增 generation 防过期结果覆盖；App 重新激活仅刷新权限与运行状态，不触发全量历史解析）。打开控制台、切到历史页或点刷新时会异步调用 `a2orca sweep` 清扫超过 3 分钟的陈旧 pending，完成后回主线程重载台账（不阻塞 UI、不抢焦点、不触发重发）。顶部展示总计/已送达/失败统计、「刷新」、「重发全部失败」（走干净环境调用 `a2orca retry`）与「在访达中显示台账」；重发失败或超时时在历史页状态区明确给出错误提示。
   - 原生 `NSTableView` 列表 + 下方只读详情区（展示记录 ID、状态、时间、目标 Bot 与模式、来源、会话/消息 ID、失败原因及完整正文）；选中失败条目或超过 3 分钟的陈旧 pending 时提供一键「重发此条」（调用 `a2orca retry <id>`），「重发全部失败」同样把陈旧 pending 视为可重试。

## 重编译之后要不要重新授权

正常情况不用。`build.sh` 默认用固定的自签身份 `A2Orca Self-Signed`，包的 designated requirement 是证书指纹，重编译、重装都不变，TCC 的辅助功能/屏幕录制授权会延续。

会需要重新授权的情况只有一个：构建时警告「用不了 A2Orca Self-Signed，退回 ad-hoc」。这时每次重编译 CDHash 都变，TCC 会把新包当成另一个程序：

0. 换包后如果系统设置里还有旧的 `A2Orca` 条目，先删掉再用「去授权」重新加一次——固定签名身份下这是最后一次
1. 先修身份：`app/make-signing-identity.sh`（可能要主人在钥匙串弹窗点一次「始终允许」）
2. 如果已经用 ad-hoc 包覆盖装过：系统设置 → 隐私与安全性 → 辅助功能 / 屏幕录制 → 把 `A2Orca` 删掉（点 `−`）→ 重新按热键让 App 再弹一次提示

`./app/install.sh` 会在替换前读旧包的签名（designated requirement）、替换后读新包的，两者不同就打印「需要在系统设置里把旧的 A2Orca 删掉再重勾」。

## 回退到 v1

v1 一点没动：Chrome 扩展、`bridge/`、`~/Library/Services` 里的两个 Automator 服务都还在，服务菜单和 Chrome 划词照常可用。回退只是停用 v2：

```sh
osascript -e 'tell application "A2Orca" to quit'
rm -rf /Applications/A2Orca.app          # 想彻底清理再执行
rm -f ~/Library/Preferences/com.onorca.entry.plist
```

删除 App 后系统设置里可能还留着一条 A2Orca 的授权记录，手动点 `−` 清掉即可。不动 `~/.local/bin/a2orca`、`~/.orca/bots`、`~/Library/Application Support/a2orca/`，因为这些是 v1 和 v2 共用的。

## 排障

| 现象 | 查什么 |
|---|---|
| 菜单栏没有图标 | `pgrep -f A2Orca`；直接跑 `/Applications/A2Orca.app/Contents/MacOS/A2Orca` 看终端报错 |
| 按唤起快捷键没反应 | 打开 Orca 面板或引导窗口（`A2Orca --show`）看当前快捷键与注册状态（`active` / `conflict` / `error`）；双击修饰键需检查辅助功能是否已授权，组合键被占用时换一个快捷键或回退上一个可用快捷键；如系统设置里有旧签名条目，点 `−` 删掉再重新授权（授权后自动重挂监听无需重启） |
| 面板不出现 | 面板出现在鼠标附近；如果鼠标所在屏幕是「显示器镜像」或某些远程桌面，先看 `--self-check` 的坐标输出 |
| 截图全黑或空白 | 屏幕录制授权后没重启 App；macOS 要求退出重开 |
| 发送一直失败 | 终端手动跑一次同一套 argv：`printf 'x' \| a2orca send --bot <默认 Bot> --text-file - --dry-run`；`a2orca ping` 看 orca 是否可达 |

## 这台机器上没能验证的部分

`--self-check` 与 `verify.sh` 覆盖的是无 GUI 能判定的部分：编译、签名、热键换算与 Carbon 注册、argv 拼装、坐标换算、状态项可见性判断、bot 列表（权限两项只打印、标注仅供参考，不计入通过率）。

2026-12-14 补了一条真回归：`verify.sh` 用 `env -i HOME=… PATH=/usr/bin:/bin` 复现 GUI 启动的极简环境，拿真的 `Bridge.send` 跑一次 shebang 为 `#!/usr/bin/env node` 的 stub，断言退出码不再是 127，并断言含换行/引号/前导 `-`/缩进的指令原样到达（harness 在 `app/tests/gui-env-send/main.swift`）。

引导窗口的排版是离屏渲染成 PNG 看过的（有无红色提示两版）；`--show` / `open -a` / 首启三条路径在这台机器上用一份改了 Bundle ID 的临时包跑过，靠 `NSLog` 日志确认窗口确实被叫出来（`reason=firstRun`、`reason=statusItemOffScreen`、`reason=show`），没有靠肉眼。

以下是必须有人动鼠标或看着屏幕才能确认的，仓库里没有自动化：

- 菜单栏图标长什么样、当前屏幕宽度下菜单位置是否合适（这台机器的菜单栏已经满到把项挤出去，系统符号/自绘图标都看不见）
- 新图标在 Launchpad / 系统权限列表里的实际外观（`/Applications` 那份要重跑 `install.sh` 才会换上新图标）
- 唤起快捷键在真实多 App 间触发文字面板/框选截图、激活输入并按 Esc 归还焦点的肉眼体验（离屏 UI 测试已覆盖双击修饰键检测器含 ⌥/⌘/⌃/⇧ 左右键与重叠、组合键解析格式化与冲突回退、一键通吃决策、AX 三态严格判定与慢 App 剪贴板回退、Esc 四层闭环、IME、发送中保护与编辑快捷键）
- 真实 App（Safari / 预览 / 飞书）里 AX 选中文字能不能读到，读不到时 `⌘C` 兜底后剪贴板是否原样还原
- 真实窗口 AX + OCR 质量已由 `scripts/ax-eval.sh` 在 5 类真实窗口上复验并落盘 `docs/ax-eval-report.md` / `docs/ax-eval-orca-before-after.md`（以截图 OCR 为 ground truth，新版合并召回率 0.977–1.000、噪音行占比 0、只读不抢前台）。
- 框选拖拽的手感、遮罩在浅色/深色壁纸上的可读性
- 多显示器：坐标换算的单测覆盖了副屏负坐标，但这台机器只有一块屏，`screencapture -R` 吃负坐标没有实测
- 系统权限弹窗的实际文案与授权后是否立刻生效（尤其屏幕录制要不要重启）
- 面板 Enter 发送后 Orca 里确实落到该 bot 的入口会话（桥的行为 v1 已验证，App 只是拼 argv）
