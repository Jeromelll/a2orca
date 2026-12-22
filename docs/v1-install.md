# v1 安装

从零到可用：命令 → Chrome 原生桥 → 扩展 → 服务 → 目标 bot。每步都有可观察的结果，做完一步再下一步。

前提：Node 22+（`node -v`）、macOS 上装了 Orca（`/Applications/Orca.app`）、`orca status` 在终端里能跑。

## 1. 命令进 PATH

```sh
git clone https://github.com/Jeromelll/a2orca.git
cd a2orca
chmod +x bridge/a2orca
mkdir -p ~/.local/bin
ln -sf "$PWD/bridge/a2orca" ~/.local/bin/a2orca
```

验证：

```sh
a2orca ping
```

期望两行：`orca：/Applications/Orca.app/Contents/Resources/bin/orca` 与 `可达：是`。退出码非 0 就先解决 orca，别往下走。

```sh
a2orca target
```

期望 `目标 bot：<当前解析出的默认 Bot 名>`（例如配置的 `targetBot` 有效时显示它；否则列表里存在 `主` 时显示 `主`，无「主」时优先 `总管`，否则取列表第一个）、`入口会话：还没有（首次发送时自动建）`、以及配置文件路径。首次运行会建 `~/Library/Application Support/a2orca/config.json`（0644）。

## 2. 试一次不发送的拼装

```sh
printf '第一行\n第二行' | a2orca send --dry-run --title "测试页" --url https://example.com --source-app Chrome
```

期望打印 `{argv, body, prompt, subject, from, ...}`：`argv` 是 `agent launch`，里含 `--environment local`、`--agent <agent>`、`--worktree path:<bot 主目录>`、`--surface chat`、`--prompt <A2Orca 消息头+Subject+正文>`；`subject` 是 `[入口] 测试页`，`body` 里选中内容每行带 `> `。这一步不落盘、不调用 orca。

## 3. Chrome 原生消息宿主

```sh
./native/install.sh
```

它会写 `~/Library/Application Support/Google/Chrome/NativeMessagingHosts/com.onorca.select.json`，其中 `allowed_origins` 是 `chrome-extension://enpglegfekldjaiagkkoofkcglhmidoc/`。

验证：

```sh
cat ~/Library/Application\ Support/Google/Chrome/NativeMessagingHosts/com.onorca.select.json
```

`path` 必须指向本仓库的 `native/host.sh`（绝对路径）。仓库挪过位置就重跑这个脚本。

## 4. 加载扩展

1. Chrome 打开 `chrome://extensions`，右上开「开发者模式」。
2. 「加载已解压的扩展程序」→ 选本仓库的 `extension/` 目录。
3. 看卡片上的 ID：必须是 `enpglegfekldjaiagkkoofkcglhmidoc`。不是的话说明 `manifest.json` 的 `key` 丢了，重装仓库里的版本，不要手改 `key`。
4. 打开任意网页，选一段文字，出现 Orca 圆钮。

面板顶部「发给」下拉应当列出 bot。本机 `orca bot list` 会卡住不返回，桥在 8 秒超时后读 `~/.orca/bots/*/bot.json` 兜底，所以下拉可能要等几秒才展开；选中后写入 `chrome.storage.sync`，下次直接用。

改过扩展代码后回 `chrome://extensions` 点卡片上的刷新；改了 `native/host.js` 不用重载扩展，宿主每次请求都是新进程。

## 5. Automator 服务

```sh
node workflows/gen.mjs
workflows/install.sh
```

`gen.mjs` 生成到 `dist/`，`install.sh` 拷到 `~/Library/Services/` 并 `lsregister -f` 注册。默认不勾启用。

验证：

```sh
plutil -lint ~/Library/Services/"Orca - 提问.workflow"/Contents/document.wflow
```

期望 `OK`。

启用：系统设置 → 键盘 → 键盘快捷键 → 服务：

- 「文本」里勾「向 Orca 提问」，点右边「添加快捷键」绑一个键（例如 ⌃⌥⌘O）
- 「文件与文件夹」里勾「发送到 Orca」

也可以 `workflows/install.sh --enable` 直接写 `pbs NSServicesStatus` 的两项；它不是万能的，菜单没刷新就注销重登一次，仍然没有就回系统设置手动勾。

验证服务链路（不发送，只看脚本会不会调桥）：在任意 App 里选中一句话按你绑的键，观察 `a2orca queue` 是否出现新记录。

## 6. 换目标 bot

```sh
a2orca target 投研｜周会
a2orca target
```

`target` 只改配置，不动已有入口会话。想给某个 bot 换新入口会话，删掉 `config.json` 里 `entryChats` 的对应条目再发一次。

扩展面板的下拉优先级高于配置：面板里选谁就发谁。

## 7. 验收

```sh
./verify.sh
```

期望最后一行 `27/27 项通过`，退出码 0。它会自己起假 orca，不会往真实 Orca 发消息。

## 常见失败

| 失败点 | 原因 | 处理 |
|---|---|---|
| `a2orca ping` 说 `可达：否` | Orca 没开或 `ORCA_CLI_COMMAND` 指错 | 打开 Orca，`orca status` 复跑 |
| 扩展报 `Could not establish connection` | 原生宿主清单没写或路径过期 | 重跑 `native/install.sh`，检查 `path` |
| 扩展报 `Access to the specified native messaging host is forbidden` | 扩展 ID 变了 | 恢复 `manifest.json` 的 `key`，重新加载 |
| 服务菜单里没有条目 | 没注册或没勾 | `workflows/install.sh`，注销重登，系统设置里勾 |
| 服务运行没反应 | `~/.local/bin/a2orca` 链接丢了 | `ln -sf "$PWD/bridge/a2orca" ~/.local/bin/a2orca` |
| 发送后没到 / 后台失败 | 默认前台立即 accepted，后台路由或投递失败会把 outbox 标 failed 并弹通知（spawn 失败回退同步时才直接返回退出码 2） | `a2orca queue` 看错误，修好后 `a2orca retry`；诊断看 `<A2ORCA_HOME>/logs/send.log`（脱敏字段白名单，不记正文/原始错误文本） |
