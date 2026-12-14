# A2Orca Orca Native Plugin (`a2orca-control`)

A2ORCA 3.0 的 Orca 原生控制插件：在 Orca 底部状态栏展示后台 Helper 实时状态，在右侧栏提供原生组件控制台，统一管理后台 Helper 启停、辅助功能/屏幕录制权限、默认投递设置与 outbox 历史运行台账。

## 贡献与权限

- **底部状态栏项**：`a2orca-status`（绿：运行中；黄：待授权；灰：未启动），点击执行 `a2orca.openPanel`
- **右侧栏面板**：`control`（`A2Orca`，原生 `components` UI，无 DOM、无外部网络）
- **命令**：`a2orca.openPanel`、`a2orca.restartHelper`、`a2orca.triggerShot`、`a2orca.retryFailed`
- **最小权限**：`trusted-worker` + `notifications:show`

## 开发校验

```sh
orca plugin validate orca-plugin --json
orca plugin test orca-plugin --json
orca plugin check orca-plugin --json
orca plugin inspect orca-plugin --json
```
