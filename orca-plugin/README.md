# A2Orca Orca Native Plugin (`a2orca-control`)

A2ORCA 3.5.0 的 Orca 原生控制插件（插件 3.2.0）：在 Orca 底部状态栏展示后台 Helper 实时状态，在右侧栏提供原生组件控制台，统一管理后台 Helper 启停、辅助功能/屏幕录制真实权限、唤起快捷键（双击修饰键或组合键，支持预设、直接按下录制与冲突回退提示）、默认投递设置、视觉模型补充窗口文字开关与 outbox 历史运行台账（按本机本地时区展示时间，点击记录直接跳转到 Orca 对应会话，失败记录支持行内一键重发）。

## 贡献与权限

- **底部状态栏项**：`a2orca-status`（绿：运行中且双权限就绪；黄：运行中待授权；灰：未启动或待 Helper 上报真实权限），点击执行 `a2orca.openPanel` 查看状态摘要并引导打开右侧栏面板
- **右侧栏面板**：`control`（`A2Orca`，原生 `components` UI，无 DOM、无外部网络）
- **命令**：
  - `a2orca.openPanel`（A2Orca: 查看运行状态摘要）
  - `a2orca.restartHelper`（A2Orca: 重启后台 Helper）
  - `a2orca.triggerShot`（A2Orca: 框选截图）
  - `a2orca.retryFailed`（A2Orca: 重发全部失败记录）
- **唤起快捷键**：面板「常规设置 → 唤起快捷键」二选一——双击修饰键（`⌥`/`⌘`/`⌃`/`⇧`，左右键都识别）或组合键（预设如 `⌥⌘Space`、`⌥⌘O`、`⌃⌥O`、`F6`、`F7`、`⌥⇧⌘S`，或点「直接按下录制」在原生浮窗里按下组合键）。保存后通过 `a2orca.setTriggerShortcut` 调用 Helper 立即切换监听，无需重启；状态栏与面板显示当前快捷键及 `active`/`conflict`/`error`/`inactive` 状态，冲突或失败时显示中文原因并保留上一个可用快捷键。`a2orca.recordTriggerShortcut` 打开 Helper 的原生录制浮窗。
- **最小权限**：`trusted-worker` + `notifications:show`

## 开发校验（只读，不安装也不审批）

```sh
orca plugin validate orca-plugin --json
orca plugin test orca-plugin --json
orca plugin check orca-plugin --json
orca plugin inspect orca-plugin --json
```

## 安装与审批（需由主人亲自确认权限与指纹）

1. 先核对权限与摘要：
   ```sh
   orca plugin inspect ./orca-plugin --json
   ```
2. 首次执行安装会以退出码 `3`（`approval_required`）列出授权清单与本次审批指纹 `<fingerprint>`：
   ```sh
   orca plugin install ./orca-plugin --json
   ```
3. 核对无误后，使用 Orca 输出的真实 `<fingerprint>` 显式批准安装（切勿使用未经校验的指纹）：
   ```sh
   orca plugin install ./orca-plugin --approve <fingerprint> --json
   ```
4. 如尚未开启 Orca 插件系统，请在 Orca 的 `Settings → Plugins` 打开开关后点击右侧栏 `A2Orca` 图标即可使用。
