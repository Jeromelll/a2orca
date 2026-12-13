# v1 交付报告

## 状态

代码、测试、验收脚本、安装文档都已就绪，`./verify.sh` 27/27 通过。**没有往真实 Orca 发过任何消息，也没有安装到 `~/Library/Services` 或改动 Chrome**：这两件留给你按 `docs/v1-install.md` 执行。真实 Chrome 加载、服务出现在菜单、真机投递属于未验证项，见文末。

## 改了什么

### 新增

| 文件 | 用途 |
|---|---|
| `bridge/a2orca` | 发送桥命令行：`send` / `target` / `queue` / `retry` / `ping`。先落 outbox 再发，失败 1.5s 后重试一次，仍失败弹通知并退出 2 |
| `bridge/lib/compose.js` | 正文与 subject 拼装（`来源 / URL / 来源 App / 选中内容 / 文件 / 指令`），12000 字截断 |
| `bridge/lib/config.js` | `~/Library/Application Support/a2orca/config.json`，自动创建 0644，原子写 |
| `bridge/lib/entry.js` | 入口会话解析：配置有 id 就用，没有就 `--chat new` 一次并记下来；`to_handle` → 会话 id |
| `bridge/lib/outbox.js` | `outbox/<时间戳>-<随机>.json`，`pending → sent / failed`，0600 |
| `bridge/lib/bots.js` | `orca bot list` + 6 小时缓存 + 8 秒硬超时；拉不到退回缓存或 `~/.orca/bots/*/bot.json` |
| `bridge/lib/orca.js` | 找 orca、带超时跑子进程、宽松解析 JSON；显式 `ORCA_CLI_COMMAND` 时只用它 |
| `bridge/lib/send.js` | 发送主流程：入口解析、重试、把新会话 id 写回配置并 `orca chat rename` |
| `bridge/lib/notify.js` | 失败时 `osascript -e 'display notification …'`，不放选中文字 |
| `extension/core.js` | 纯逻辑：正文拼装、subject、Enter/⌘Enter 判定、发送状态机、结果解析。可被 `node --test` require |
| `workflows/gen.mjs` | 生成 `dist/Orca - 提问.workflow` 与 `dist/Orca - 送文件.workflow`，结构照抄 `~/Library/Services/Claude - ask/send.workflow` |
| `workflows/install.sh` | 拷进 `~/Library/Services`、`lsregister -f` 注册、建 `~/.local/bin/a2orca` 链接；默认只打印勾选步骤，`--enable` 才写 pbs 两项 |
| `verify.sh` | 四步验收（见下），全绿才退出 0 |
| `README.md`、`docs/v1-install.md` | 用法、安装、排障、回滚 |

### 修改

| 文件 | 改动 |
|---|---|
| `native/host.js` | 重构成可注入依赖的 `handleRequest`；新增 `bots` 请求；`ask` 优先用原始字段在本地拼正文（配置里的 `defaultInstruction` 才能生效）；缺 `type` 的 v0.1.2 旧请求（`subject/body/bot`）按 `ask` 兼容并原样转发，不套新正文模板；发送走 `bridge/lib/send.js` 同一套逻辑 |
| `extension/content.js` | 面板顶部加「发给」下拉（`chrome.storage.sync` 持久化）；Enter 发入口会话、⌘/Ctrl+Enter 新会话，底部标出两种键；失败保留草稿、面板不关、红字显示桥的错误；入队时提示「已入队，稍后自动重试」并收起；业务逻辑全部调用 `core.js` |
| `extension/background.js` | 转发 `ask` / `bots` 两类请求到原生宿主；不再自己读 storage 决定 bot |
| `extension/manifest.json` | 版本 0.2.0，`content_scripts` 先加载 `core.js`；`key` 字段原样保留（实测 392 字符，扩展 ID 仍是 `enpglegfekldjaiagkkoofkcglhmidoc`） |
| `package.json` | `test` 改为 `node --test --test-force-exit`，加 `gen` |
| `.gitignore` | 忽略生成物 `dist/` |
| `test/bots.test.js` | 修一处骨架自相矛盾：该用例先写入 3 个 bot 的缓存，却断言旧缓存只返回 2 个。按用例标题「用旧缓存」改为断言那 3 个 |

## 验收

`./verify.sh` 原件输出：

```
== 1/4 node --test --test-force-exit（必须跑完自己退出） ==
  ✓ 测试套件退出码 0，通过 78 项

== 2/4 Automator 工作流：生成 + plutil -lint + 关键键 ==
  ✓ gen.mjs 生成成功
  ✓ 存在 Orca - 提问.workflow
  ✓ Orca - 提问/Contents/Info.plist 通过 plutil -lint
  ✓ Orca - 提问/Contents/document.wflow 通过 plutil -lint
  ✓ 存在 Orca - 送文件.workflow
  ✓ Orca - 送文件/Contents/Info.plist 通过 plutil -lint
  ✓ Orca - 送文件/Contents/document.wflow 通过 plutil -lint
  ✓ 提问服务接收纯文本
  ✓ 提问服务走 runWorkflowAsService
  ✓ 提问服务菜单名
  ✓ 提问服务从 stdin 读（inputMethod=0）
  ✓ 送文件服务接收 public.item
  ✓ 送文件服务菜单名
  ✓ 送文件服务按参数读（inputMethod=1）
  ✓ 提问服务类型
  ✓ 提问脚本调用 a2orca send
  ✓ 提问脚本用 send 子命令
  ✓ 送文件脚本逐个 --file

== 3/4 假 orca 下：dry-run 与真实发送都落到固定入口会话 ==
  ✓ dry-run 退出码 0
  ✓ dry-run 首次用 --chat new
  ✓ dry-run 目标是 bot:主
  ✓ dry-run subject 带入口前缀
  ✓ dry-run 正文引用选中内容
  ✓ dry-run 不落盘
  ✓ 真实 send 退出码 0
  ✓ 真实 send 成功时静默
  ✓ outbox 里一条记录
  ✓ outbox 状态是 sent
  ✓ outbox 记下固定会话 id
  ✓ 配置记住入口会话
  ✓ 第二次 dry-run 用固定 id 而不是 new
  ✓ 第二次真实 send 退出码 0
  ✓ 两次发送都标 sent
  ✓ dry-run 不调 orca：只有两次真实投递
  ✓ 首次投递建会话（--chat new）
  ✓ 第二次投递落固定入口会话，不是 new
  ✓ 除建会话那次外不再出现 new
  ✓ 只改一次会话名
  ✓ 改名用的是入口标题
  ✓ 发送探针全部断言通过

== 4/4 扩展里没有硬编码的默认新建会话 ==
  ✓ core.js 不出现 --chat
  ✓ content.js 不出现 --chat
  ✓ core.js 不出现 chat new
  ✓ content.js 不出现 chat new
  ✓ manifest 版本 0.2.0
  ✓ manifest 保留 key（扩展 ID 不变）
  ✓ manifest 先加载 core.js

== 汇总 ==
27/27 项通过
```

`./verify.sh` 退出码 0。第 1 步带 240 秒看门狗：`node --test` 不自己退出会被判失败，不是无限挂住。

`node --test` 本体：78 tests / 78 pass / 0 fail，约 9 秒跑完。三个失败路径用例各含一次真实的 1.5 秒重试等待。

## dry-run 样例（真机，不发送）

```sh
$ printf '这是选中文字的第一行\n第二行' | a2orca send --dry-run \
    --title "示例页面标题" --url "https://example.com/a" --source-app Chrome --instruction "总结成三点"
```

```json
{
  "argv": [
    "orchestration", "send",
    "--to", "bot:主",
    "--chat", "new",
    "--type", "question",
    "--subject", "[入口] 示例页面标题",
    "--body-file", "-",
    "--from", "a2orca",
    "--json", "--full"
  ],
  "body": "来源：示例页面标题\nURL：https://example.com/a\n来源 App：Chrome\n\n选中内容：\n> 这是选中文字的第一行\n> 第二行\n\n指令：总结成三点",
  "subject": "[入口] 示例页面标题",
  "bot": "主",
  "chatMode": "new"
}
```

`a2orca ping` 真机结果：`orca：/Applications/Orca.app/Contents/Resources/bin/orca`、`可达：是`。

## 另外跑过的一项（不在 verify.sh 里）

用原生长连接帧协议（4 字节小端长度 + JSON）直接喂 `native/host.js`，orca 用 stub：

- `ask` → 回复 `{"ok":true,"queued":false,"messageId":"msg-1"}`；argv 是 `--to bot:Eggbot --chat new … --from ext:orca-select`；随后 `chat rename --session chat-from-host --name "[入口] Eggbot"`；outbox 记录 `status: sent`、`chatId: chat-from-host`、正文含 `来源 / URL / 来源 App / 选中内容 / 指令`。
- `bots` → `{"ok":true,"bots":["主","Eggbot","投研｜周会"],"cached":true,"stale":false}`（第二次请求命中缓存）。

这条链路证明扩展侧协议、宿主、outbox、入口会话记忆是通的，但用的是 stub，不是真 Orca。

## 未能验证

1. **真实 Chrome 加载扩展 0.2**：没有动 Chrome 配置。下拉取 bot、Enter / ⌘Enter 两条分支、失败保留草稿，只在状态机测试与代码层面验证。
2. **服务真的出现在菜单**：没有往 `~/Library/Services` 写入，`workflows/install.sh` 未执行；只验证了生成的 plist 语法、关键键与脚本逻辑（把 COMMAND_STRING 抽出来用假 `~/.local/bin/a2orca` 实跑过，带空格路径与不存在的文件都按预期处理）。
3. **`--enable` 的 pbs 键名**：本机 `defaults read pbs NSServicesStatus` 当前是空字典，没有现成条目可对照。键名按 `(null) - <菜单名> - runWorkflowAsService` 惯例写，未实测是否立即在系统设置里生效。
4. **真往 Orca 投递**：任务禁止，未做。因此 `--from a2orca` 这个 handle 真实 Orca 是否接受、`--type question` 落到固定 `--chat <id>` 的实际表现、`chat rename` 对入口会话的改名效果，全部未验证。现役脚本用的是已验证的 `--from ext:orca-select`；扩展走的就是它，CLI 走 `a2orca`（测试骨架规定的值）。若真机报 handle 非法，把 `bridge/lib/send.js` 里的默认 `from` 改成 `ext:orca-select` 即可。
5. **失败通知真弹**：`osascript display notification` 只在 stub 下验证了调用与文案，没在你屏幕上弹。
6. **`orca bot list --json` 本机不返回**：两次实测分别 15 秒、40 秒超时。所以扩展下拉在本机走 8 秒超时 + `~/.orca/bots/*/bot.json` 兜底，列出全部 bot（30 个左右），不是 Orca 官方顺序；`a2orca target` 仍可精确定死目标。

## 已知限制

- v1 的文件只把绝对路径写进正文：`orca orchestration send` 的 `--file` 必须配 `--item <n>`，没有 item 不能带附件。
- CLI 与扩展的发送方身份不同（`a2orca` / `ext:orca-select`），见「未能验证」第 4 条。
- 入口会话 id 存在本机配置里；换机器要重新建一次。
- `orca bot list` 卡住时，扩展每次页面加载第一次打开面板会等最多 8 秒。

## 装与回滚

装：按 `docs/v1-install.md` 六步走，最后 `./verify.sh` 应为 27/27。

回滚：

```sh
rm -f ~/.local/bin/a2orca
rm -rf ~/Library/Services/"Orca - 提问.workflow" ~/Library/Services/"Orca - 送文件.workflow"
rm -f ~/Library/Application\ Support/Google/Chrome/NativeMessagingHosts/com.onorca.select.json
# Chrome 移除扩展；配置与队列按需 rm -rf ~/Library/Application\ Support/a2orca
```

`~/orca-select` 全程只读，未改动。
