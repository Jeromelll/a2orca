# v2：菜单栏 App（A2Orca）

*最后更新：2026-12-14*

v1 的四个入口（Chrome 划词、Automator 服务、终端、管道）继续照旧可用。v2 是同一套发送桥上的另一个入口：一个住在菜单栏的小 App，选中文字或框选一块屏幕，按键 → 在鼠标边弹出浮动面板（立即获得键盘焦点，关闭或发送后自动把焦点还给来源 App）→ Enter 派活。

两者共用一个发送桥 `~/.local/bin/a2orca`，所以 outbox、入口会话、失败重试、bot 列表全部一致，不存在第二套发送逻辑。v2 也不装服务、不写 `~/Library/Services`、不改 Chrome 扩展。

- Bundle ID：`com.onorca.entry`，显示名 `A2Orca`，`LSUIElement=1`（只在菜单栏，没有 Dock 图标）
- 自带图标：`app/make-icon.sh` 用一段内置的 CoreGraphics 画图代码出 1024 PNG，再 `sips` + `iconutil` 打包成 `.icns`，`build.sh` 自动调用（没有第三方依赖）
- 默认热键：选中文字派活 `⌥⌘O`，框选截图派活 `⌥⇧⌘S`（菜单里按 ⌃⌥⇧⌘ 的固定顺序显示，修饰键顺序不影响）
- 源码：`app/Sources/*.swift`（AppKit + Carbon，无第三方依赖）

## 装

需要 Command Line Tools 里的 `swiftc`（`swiftc --version` 有输出就行，不需要完整 Xcode）。

```sh
cd ~/Projects/a2orca          # 或你的 worktree
./app/install.sh
```

只想要图标可以单独跑：

```sh
./app/make-icon.sh                    # 出 app/.build/A2Orca.icns 与 1024 PNG
```

`install.sh` 会做四件事：编译 → 清掉旧流程留在 `dist/` 的副本 → 装到 `/Applications/A2Orca.app`（旧实例先退出再替换）→ 注销并删除构建副本，然后启动。装完菜单栏出现一个方框加箭头的图标。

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

`--self-check` 会打印热键换算、发送 argv（含 `--from app:a2orca`、`--new-chat` 与 `ORCA_*` 环境变量清理）、截图坐标与刘海屏裁剪、空选区拦截与 Esc 判定、状态项可见性、bot 数量（39 项，全过退出 0）；它不弹窗、不申请权限、不发送任何东西。最后两项权限只打印原始值、标注「仅供参考」，**不计入通过率**——从终端或 CLI 跑时这两个值可能继承调用方的授权（比如终端本身已授权），并不代表 app 本体被授权。`verify.sh` 还会以 `.prohibited` 离屏方式编译并运行 `app/tests/offscreen-ui/main.swift`（覆盖面板 Esc 闭环、IME 组字保护、发送中防误关、标准编辑快捷键、Enter/⌘Enter 发送模式、空选区拦截、并发取消剪贴板与多屏坐标，全程零弹窗）。

## 菜单栏图标看不见怎么办

菜单栏塞满时（Stats 的 CPU/GPU/RAM/SSD/传感器、网络、输入法、几个播放器……），macOS 会把状态项摆到屏幕外，图标就直接不见了——热键还是好的，只是没有可点的入口。所以图标不是唯一入口：

- **第一次启动**会自动弹一个普通窗口（`NSUserDefaults` 里的 `didOnboard` 记住，之后不再自动弹）：一句话说明两个热键、两项权限状态 + 「去授权」、「试着派活」、「设置…」「退出」。
- **启动 3 秒后**会检查状态项到底在不在屏幕上。不在，**只自动开这一次窗**（`didWarnOffScreen` 记住，之后不再弹——主人已经知道菜单栏满了，每次启动都弹窗是骚扰），窗口里点亮红色的「菜单栏图标被挤到屏幕外了」横幅，附带「精简 Stats 之类占位项」或「直接按热键」的说明。之后离屏只有横幅，开窗靠 `--show` / `open -a A2Orca`。
- **随时把窗口叫回来**：
  - 终端：`/Applications/A2Orca.app/Contents/MacOS/A2Orca --show`；已经在跑的话它会通知那个实例把窗口叫出来，然后自己退出 0
  - `open -a A2Orca`（走 `applicationShouldHandleReopen`，已经开着的 App 也会把窗口显示出来）
  - 菜单栏图标还在的话，点图标 →「设置…」/「权限…」

判断「在不在屏幕上」用的是整块屏幕的 `frame`，不是 `visibleFrame`：菜单栏本身就在 `visibleFrame` 之外（visibleFrame 从菜单栏下沿开始），拿它判断会把正常显示的项也判成看不见。要求九成宽高都落在屏幕内才算可见——被挤出去的项实测 frame 是 `{0, -22, 24, 22}`，只与屏幕上沿重叠 0～十几个点。

窗口里的权限状态是实时查的：窗口获得焦点、App 重新激活时都会重查，不需要重启。

## 两项授权

App 不会跑 `tccutil`、不会改系统库文件，只在第一次真正用到时弹系统提示。

**辅助功能**（读当前选中文字、模拟 ⌘C）：第一次按 `⌥⌘O` 时自动弹提示。也可以点菜单栏图标 →「权限…」→「去授权（辅助功能）」。

1. 系统设置 → 隐私与安全性 → 辅助功能
2. 打开 `A2Orca`

辅助功能加完即时生效，直接重按热键即可（屏幕录制不同，见下面第 3 条）。

如果系统设置里还留着旧的 `A2Orca` 条目（换过包、签名变了留下的），那条勾上也不生效：先点 `−` 删掉，再用「权限…」或引导窗口里的「去授权」重新添加。换到固定签名身份之后，这一步只需要做一次。

**屏幕录制**（`screencapture` 抓选区）：第一次按 `⌥⇧⌘S` 时自动弹提示，或在「权限…」里点「请求屏幕录制权限」。

1. 系统设置 → 隐私与安全性 → 屏幕录制
2. 打开 `A2Orca`
3. 系统会要求「退出并重新打开」App —— 这是 macOS 对屏幕录制的固定要求，不是 App 的行为

权限页每 1.5 秒自己刷新一次状态，切回 App 就能看到是否已生效。

## 两个热键怎么用

**选中文字派活 `⌥⌘O`**

1. 在任意 App（浏览器、预览、飞书、终端……）选中非空文字
2. 按 `⌥⌘O`（只有已授权且真正读到非空选中文字时才弹出面板；未授权或选区为空/全空白时绝不弹空白面板，仅发轻量非阻塞系统通知；从引导窗口「试着派活」或菜单栏主动点入仍允许打开手输面板）
3. 鼠标边弹出浮动面板并立即获得键盘焦点（关闭或发送后自动把焦点还给来源 App）：顶部是来源 App 的图标和名字，中间是选中文字（最多 8 行，超出可滚，**也可以直接改**），下面选「发给」哪个 bot，再下面是给这次任务的指令；输入框支持标准编辑快捷键（`⌘V` / `⌘C` / `⌘X` / `⌘A` / `⌘Z` / `⇧⌘Z`）
4. **`Enter`（或点「发送」按钮）新建独立会话**（传 `--new-chat`，发完立刻出现在目标 bot 会话列表顶部，标题优先取指令摘要，不带 `[入口]` 前缀，多任务互不阻塞）、**`⌘Enter` 复用目标 bot 的固定入口会话**（不传 `--new-chat`，落进 `[入口] <bot>`）、`⇧Enter` 换行、`Esc` 取消（由 local key monitor + `performKeyEquivalent` + `NSTextViewDelegate` + 窗口层组成闭环，焦点在下拉、按钮或输入框均可靠生效；中文输入法组字态 `hasMarkedText()` 按 `Esc` 仅交给输入法取消候选不关面板；`F5` / `⌥Esc` 不会误关面板）

发送走 `a2orca send --bot <下拉值> --source-app <App 名> --text-file - --from app:a2orca [--new-chat] [--file <截图>] [--instruction <输入>]`，选中文字经 stdin 送进去。指令原样传：含换行、含引号、以 `-` 开头、带缩进都不裁不改。子进程环境会按前缀剔除全部非白名单 `ORCA_*` 变量（含 `ORCA_TERMINAL_HANDLE`、`ORCA_PANE_KEY`、`ORCA_ENVIRONMENT`、`ORCA_PAIRING_CODE`、`ORCA_*_TOKEN` 及任意未知键，仅白名单保留 `ORCA_CLI_COMMAND` 与 `ORCA_BIN`），`app/install.sh` 拉起 App 时同样先全量清理，且发送桥调用 `orca orchestration send` 与 `orca chat rename` 均显式传 `--environment local`，确保始终投递到本机 Orca 且发件人为 `app:a2orca`。发送成功面板收起并归还焦点，不弹通知，1.6 秒内不再响应热键（防止连按开出两个面板）。失败时**面板留着、草稿留着**，底部状态行显示桥返回的原因：

- 一般失败：红字，可以原地按 `Enter` 重发
- 退出码 2（已经写进 outbox）：橙字提示「要重发运行 `a2orca retry`」，并把发送按钮禁用（标成「已入队」），避免再按 `Enter` 多出一条重复条目

发送中受保护：正在调用发送桥期间禁用「取消」并拦截 `Esc`（状态行提示发送中暂不关闭），防止误关丢草稿；发送失败或入队后立即恢复可关闭。

**框选截图派活 `⌥⇧⌘S`**

1. 按热键，屏幕变暗（可选的 AX 选中文字在后台短超时异步读取，不阻塞遮罩弹出）
2. 拖拽出选区（`Esc` 取消，松手确定）
3. 遮罩关掉后等约 60ms 再抓图（`screencapture` 在后台队列跑，完成后回主线程开面板）：WindowServer 把遮罩窗口移出合成约需一帧，立刻截会把 28% 黑遮罩和蓝框截进 PNG
4. 自动抓图，走同一个面板：截图作为附件，选中文字可以空着（这时手输内容也行）

选区会在拖拽的那块屏幕内裁掉越界部分；两个屏幕各拖各的，不跨屏框选。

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
| 没给辅助功能 | 首次弹一次系统提示；按 `⌥⌘O` 绝不弹空面板、不弹阻塞弹窗，仅发轻量非阻塞系统通知指引授权。引导窗口「试着派活」/ 菜单主动进入仍可开手输面板 |
| 给了辅助功能但没选中文字或目标 App 不暴露选区 | AX（0.4s 短超时，含前台 App 与范围回退）读不到 → 等物理修饰键释放（最多 1.0s）后用独立事件源模拟 `⌘C` → 串行临界区内轮询剪贴板并**原样还原原剪贴板内容**（打上 `org.nspasteboard.TransientType`，超时带取消令牌防并发污染）；若仍为空或全空白，按 `⌥⌘O` 绝不弹空面板，仅发轻量通知；手动入口才开手输面板 |
| 没给屏幕录制 | 首次弹一次系统提示；按 `⌥⇧⌘S` 发轻量非阻塞系统通知指引授权，不弹空白面板 |
| 菜单栏图标看不到（被挤出去） | 3 秒自检发现后只自动开一次引导窗口并点亮红色提示；之后随时用 `--show` / `open -a A2Orca` 叫回；热键注册失败也会在引导窗口显示横幅 |
| 面板打开时桥失败 | 面板和草稿都留着，状态行红字给出原因，可原地重试；发送中拦截 Esc 防误关丢草稿 |
| 找不到 `~/.orca/bots` 下的任何 bot | 热键触发发轻量通知指出检查目录（不弹阻塞弹窗），不发送 |
| `~/.local/bin/a2orca` 不存在 | 状态行红字提示先按 v1 文档建软链，不静默失败 |
| GUI 启动后每次发送都失败（退出码 127 / `env: node: No such file or directory`） | 已修：`SendRequest.swift` 给子进程显式设 `PATH`，前缀 `/opt/homebrew/bin:~/.local/bin:/usr/local/bin`。从 Finder / Launchpad / 登录项起的 App 只继承 `/usr/bin:/bin:/usr/sbin:/sbin`，而发送桥的 shebang 是 `#!/usr/bin/env node` |

## 设置

菜单栏图标 →「设置…」：

- 选中文字派活：`⌥⌘O` / `⌥⌘K` / `⌃⌥O` / `F6`
- 框选截图派活：`⌥⇧⌘S` / `⌥⇧⌘K` / `⌃⇧O` / `F7`
- 默认发给：从 `~/.orca/bots/*/bot.json` 读到的 bot 名

改完立即生效（热键重新注册，不需要重启）。设置存 `NSUserDefaults`（`~/Library/Preferences/com.onorca.entry.plist`），不改发送桥的 `config.json`。面板第一次打开时按「设置里的默认 bot → 桥 config.json 的 targetBot → 列表第一个」选默认值。

热键走 Carbon `RegisterEventHotKey`，**不需要辅助功能权限**，和应用是否在前台无关；如果某个组合已被别的程序占用，菜单里会出现「热键注册失败：…」的灰条，换个组合即可。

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
| 按热键没反应 | 菜单里有没有「热键注册失败」灰条；另外确认没被系统输入法或其他 App 抢走同一个组合 |
| 面板不出现 | 面板出现在鼠标附近；如果鼠标所在屏幕是「显示器镜像」或某些远程桌面，先看 `--self-check` 的坐标输出 |
| 截图全黑或空白 | 屏幕录制授权后没重启 App；macOS 要求退出重开 |
| 发送一直失败 | 终端手动跑一次同一套 argv：`printf 'x' \| a2orca send --bot 主 --text-file - --dry-run`；`a2orca ping` 看 orca 是否可达 |

## 这台机器上没能验证的部分

`--self-check` 与 `verify.sh` 覆盖的是无 GUI 能判定的部分：编译、签名、热键换算与 Carbon 注册、argv 拼装、坐标换算、状态项可见性判断、bot 列表（权限两项只打印、标注仅供参考，不计入通过率）。

2026-12-14 补了一条真回归：`verify.sh` 用 `env -i HOME=… PATH=/usr/bin:/bin` 复现 GUI 启动的极简环境，拿真的 `Bridge.send` 跑一次 shebang 为 `#!/usr/bin/env node` 的 stub，断言退出码不再是 127，并断言含换行/引号/前导 `-`/缩进的指令原样到达（harness 在 `app/tests/gui-env-send/main.swift`）。

引导窗口的排版是离屏渲染成 PNG 看过的（有无红色提示两版）；`--show` / `open -a` / 首启三条路径在这台机器上用一份改了 Bundle ID 的临时包跑过，靠 `NSLog` 日志确认窗口确实被叫出来（`reason=firstRun`、`reason=statusItemOffScreen`、`reason=show`），没有靠肉眼。

以下是必须有人动鼠标或看着屏幕才能确认的，仓库里没有自动化：

- 菜单栏图标长什么样、当前屏幕宽度下菜单位置是否合适（这台机器的菜单栏已经满到把项挤出去，系统符号/自绘图标都看不见）
- 新图标在 Launchpad / 系统权限列表里的实际外观（`/Applications` 那份要重跑 `install.sh` 才会换上新图标）
- `⌥⌘O` 在真实多 App 间触发面板、激活输入并按 Esc 归还焦点的肉眼体验（离屏 UI 测试已覆盖 Esc 四层闭环、IME、发送中保护、编辑快捷键与空选区拦截）
- 真实 App（Safari / 预览 / 飞书）里 AX 选中文字能不能读到，读不到时 `⌘C` 兜底后剪贴板是否原样还原
- 框选拖拽的手感、遮罩在浅色/深色壁纸上的可读性
- 多显示器：坐标换算的单测覆盖了副屏负坐标，但这台机器只有一块屏，`screencapture -R` 吃负坐标没有实测
- 系统权限弹窗的实际文案与授权后是否立刻生效（尤其屏幕录制要不要重启）
- 面板 Enter 发送后 Orca 里确实落到该 bot 的入口会话（桥的行为 v1 已验证，App 只是拼 argv）
