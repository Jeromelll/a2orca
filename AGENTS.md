# AGENTS.md

本仓库唯一真源是 `~/Projects/a2orca` 的 `main`。以下四条必须遵守：

1. **唯一真源与分支**：任何改动开独立 worktree/分支；完成后必须合回 `main` 并删除 worktree，不许把功能只留在分支或副本里。
2. **安装来源**：装机只能从 `main` 构建，四个落点保持一致：ego lite 加载的 extension（写 `~/Projects/a2orca/extension`，不写 `~/.init/…`）、native host（`~/Projects/a2orca/native/host.sh` 及 `NativeMessagingHosts` 清单）、Orca 插件 `local.a2orca-control`、`/Applications/A2Orca.app`。只改仓库和安装脚本，不直接改已安装副本。
3. **测试**：改动前后跑 `npm test` 与 `./verify.sh`；固定回归清单至少覆盖：划词→发消息、截图内联、发送失败 retry/重发、历史台账跳转、权限授权状态、目标 Bot 选择。
4. **版本与签名**：只有真改功能才升 `app/VERSION` 并跑 `install.sh`；ad-hoc 签名每次重编 CDHash 变、辅助功能授权会失效，装完提醒主人重新授权一次，不要零散重编覆盖稳定版。
5. **Shift Left 纠错**：被纠正或自己发现错误时，不要只修当前问题。先查根因，把防错机制前置到流程：优先用架构设计、数据结构、类型约束从源头消除；其次用自动化测试、静态检查、前置校验拦截；最后才把经验沉淀到 AGENTS.md 或 Skill。避免过度工程化，目标是建立可重复执行、可验证的长期防错机制。
