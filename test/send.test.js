"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");

const {
  isStaleSessionError,
  agentLaunchArgv,
  agentSendArgv,
  buildPrompt,
  newChatTitle,
  resolveFrom,
  extractLaunchSessionId,
} = require("../bridge/lib/send");

test("isStaleSessionError：只有明确的会话失效/关闭才算失效", () => {
  const stale = [
    "session not found",
    "session does not exist",
    "no such chat",
    "unknown session",
    "invalid chat id",
    "chat_not_found",
    "not a valid session",
    "会话不存在",
    "会话已失效",
    "无效的会话",
    "chat was closed",
    "session has ended",
    "session is not live",
    "会话已关闭",
    "会话已结束",
    { code: "chat_not_found" },
    { code: "session_not_found" },
    { code: "agent_session_not_found" },
    { code: "agent_unknown", message: "No agent on this Orca" },
    { code: "agent_invalid_id" },
    { code: "agent_not_found" },
    { code: "chat_closed", message: "whatever" },
    { code: "CHAT_NOT_FOUND" },
    "agent_unknown",
    "agent_invalid_id",
  ];
  for (const msg of stale) assert.equal(isStaleSessionError(msg), true, JSON.stringify(msg));

  // 非 stale 的泛化 code 不直接判 false，要继续看 message/text 的 stale 线索。
  assert.equal(isStaleSessionError({ code: "invalid_argument", message: "chat was closed" }), true);
  assert.equal(isStaleSessionError({ code: "runtime_error", message: "session has ended" }), true);
  assert.equal(isStaleSessionError({ code: "invalid_argument", message: "bad prompt" }), false);
  assert.equal(isStaleSessionError({ code: "bot_not_found", message: "bot missing" }), false);
  // 泛匹配收窄：单独的 has ended / not live 不再误判。
  assert.equal(isStaleSessionError("has ended"), false);
  assert.equal(isStaleSessionError("not live"), false);
  assert.equal(isStaleSessionError("runtime not live"), false);

  // 瞬时错误不能触发降级：否则每次抖动都会把入口会话分裂出一个新的。
  const transient = [
    "temporary runtime busy",
    "orca 跑不起来：ETIMEDOUT",
    "spawnSync /bin/orca ETIMEDOUT",
    "orca 没有返回可解析的 JSON",
    "找不到 orca 命令：先在终端确认 `orca status` 能用",
    "bot 不存在",
    "runtime not live",
    "",
  ];
  for (const msg of transient) assert.equal(isStaleSessionError(msg), false, msg);
});

test("agentLaunchArgv：在 bot 主目录 launch 结构化聊天，--environment local", () => {
  assert.deepEqual(
    agentLaunchArgv({ bot: "主", agent: "pi", home: "/Users/me/.orca/bots/bot", prompt: "hello" }),
    [
      "agent",
      "launch",
      "--environment",
      "local",
      "--agent",
      "pi",
      "--worktree",
      "path:/Users/me/.orca/bots/bot",
      "--surface",
      "chat",
      "--prompt",
      "hello",
      "--json",
    ]
  );
});

test("agentSendArgv：已有会话用 agent send --id 复用", () => {
  assert.deepEqual(agentSendArgv({ chatId: "chat-1", prompt: "hello" }), [
    "agent",
    "send",
    "--environment",
    "local",
    "--id",
    "chat-1",
    "--text",
    "hello",
    "--json",
  ]);
});

test("buildPrompt：A2Orca 消息头 + Subject + 正文，不含回信指令", () => {
  const body = "来源：Safari\n\n选中内容：\n> x\n\n指令：总结";
  const prompt = buildPrompt({ subject: "[入口] 标题", body });
  assert.equal(
    prompt,
    ["[来自 A2Orca]", "Subject: [入口] 标题", "", body].join("\n")
  );
  assert.equal(prompt.includes("orchestration reply"), false);
  assert.equal(prompt.includes("botRequest"), false);
  assert.equal(prompt.includes("Reply:"), false);
});

test("newChatTitle：from: subject，最多 80 字", () => {
  assert.equal(newChatTitle({ from: "app:a2orca", subject: "帮我看看" }), "app:a2orca: 帮我看看");
  assert.equal(newChatTitle({ from: "ext:orca-select", subject: "标题" }), "ext:orca-select: 标题");
  assert.equal(newChatTitle({ from: "", subject: "标题" }), "app:a2orca: 标题");
  const long = newChatTitle({ from: "app:a2orca", subject: "长".repeat(200) });
  assert.equal(long.length, 80);
});

test("extractLaunchSessionId：取 result.outcome.sessionId", () => {
  assert.equal(
    extractLaunchSessionId({ ok: true, result: { outcome: { sessionId: "sess-1", worktreeId: "wt" } } }),
    "sess-1"
  );
  assert.equal(extractLaunchSessionId({ ok: true, result: {} }), null);
});

test("resolveFrom：默认/空/旧别名统一归一化为 app:a2orca，显式句柄原样保留", () => {
  for (const input of [undefined, null, "", "   ", "a2orca", "app:a2orca"]) {
    assert.equal(resolveFrom({ from: input }), "app:a2orca", `input: ${String(input)}`);
  }

  // orca_session_id 是聊天身份，不是发件人句柄；和旧别名一样按默认句柄归一化
  for (const bad of ["orca_session_id:74802563-8c24-4339-837e-57806c2f4eb0", "  ORCA_SESSION_ID:abc  "]) {
    assert.equal(resolveFrom({ from: bad }), "app:a2orca", `bad: ${bad}`);
  }

  // Chrome 扩展及其它显式句柄原样保留，不被改写
  assert.equal(resolveFrom({ from: "ext:orca-select" }), "ext:orca-select");
  assert.equal(resolveFrom({ from: "bot:Custom" }), "bot:Custom");
  assert.equal(resolveFrom({ from: "bot:A2ORCA" }), "bot:A2ORCA");
});

test("appendSendLog：严格字段白名单，自由文本 reason / error / 正文只留安全码与哈希", () => {
  const fs = require("node:fs");
  const os = require("node:os");
  const path = require("node:path");
  const { appendSendLog, sanitizeFields } = require("../bridge/lib/send-log");
  const secret = "SECRET_BODY_LEAK_777";
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "a2orca-sendlog-"));
  const env = { A2ORCA_HOME: home };
  appendSendLog(env, {
    event: "route",
    outboxId: "20261218T000000000Z-abcdef",
    reason: `因为用户说 ${secret}`,
    error: `raw stderr ${secret}`,
    body: secret,
    prompt: secret,
    subject: secret,
    bot: "主",
    mode: "entry",
    action: "new",
    ok: true,
    status: "sent",
    chatId: "chat-1",
    attempts: 2,
    confidence: 0.9,
    degraded: false,
    totalMs: 12,
    pid: 123,
  });
  const raw = fs.readFileSync(path.join(home, "logs", "send.log"), "utf8");
  assert.equal(raw.includes(secret), false);
  assert.equal(raw.includes("因为用户说"), false);
  const line = JSON.parse(raw.trim());
  assert.equal(line.event, "route");
  assert.equal(line.outboxId, "20261218T000000000Z-abcdef");
  assert.equal(line.reason, "other");
  assert.equal(line.error, "error");
  assert.match(line.errorHash, /^[0-9a-f]{16}$/);
  assert.equal(line.bot, "主");
  assert.equal(line.mode, "entry");
  assert.equal(line.action, "new");
  assert.equal(line.ok, true);
  assert.equal(line.status, "sent");
  assert.equal(line.chatId, "chat-1");
  assert.equal(line.attempts, 2);
  assert.equal(line.confidence, 0.9);
  assert.equal(line.degraded, false);
  assert.equal(line.totalMs, 12);
  assert.equal(line.pid, 123);
  assert.equal(Object.prototype.hasOwnProperty.call(line, "body"), false);
  assert.equal(Object.prototype.hasOwnProperty.call(line, "prompt"), false);
  assert.equal(Object.prototype.hasOwnProperty.call(line, "subject"), false);
  const sanitized = sanitizeFields({ safe: "x", reason: "SECRET_BODY_LEAK_777", error: "SECRET_BODY_LEAK_777" });
  assert.equal(JSON.stringify(sanitized).includes(secret), false);
});
