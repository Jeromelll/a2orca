"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");

const { isStaleSessionError, sendArgv, resolveFrom } = require("../bridge/lib/send");

test("isStaleSessionError：只有明确的会话失效才算失效", () => {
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
  ];
  for (const msg of stale) assert.equal(isStaleSessionError(msg), true, msg);

  // 瞬时错误不能触发降级：否则每次抖动都会把入口会话分裂出一个新的。
  const transient = [
    "temporary runtime busy",
    "orca 跑不起来：ETIMEDOUT",
    "spawnSync /bin/orca ETIMEDOUT",
    "orca 没有返回可解析的 JSON",
    "找不到 orca 命令：先在终端确认 `orca status` 能用",
    "bot 不存在",
    "",
  ];
  for (const msg of transient) assert.equal(isStaleSessionError(msg), false, msg);
});

test("sendArgv：入口会话固定 id 与 new 的 argv 形状含 --environment local 与 --type handoff", () => {
  assert.deepEqual(sendArgv({ bot: "主", chat: "chat-1", subject: "s", from: "app:a2orca" }), [
    "orchestration",
    "send",
    "--environment",
    "local",
    "--to",
    "bot:主",
    "--chat",
    "chat-1",
    "--type",
    "handoff",
    "--subject",
    "s",
    "--body-file",
    "-",
    "--from",
    "app:a2orca",
    "--json",
    "--full",
  ]);
  assert.equal(sendArgv({ bot: "主", chat: null, subject: "s", from: "" }).includes("new"), true);
});

test("resolveFrom：默认/空/旧别名统一归一化为 app:a2orca，Orca 会话内省略，其它显式句柄原样保留", () => {
  const outsideEnv = {};
  const orcaAgentEnv = { ORCA_AGENT_SESSION_ID: "sess-1" };
  const orcaTermEnv = { ORCA_TERMINAL_HANDLE: "term-1" };

  for (const input of [undefined, null, "", "   ", "a2orca", "app:a2orca"]) {
    assert.equal(resolveFrom({ from: input, env: outsideEnv }), "app:a2orca", `outside: ${String(input)}`);
    assert.equal(resolveFrom({ from: input, env: orcaAgentEnv }), "", `orcaAgent: ${String(input)}`);
    assert.equal(resolveFrom({ from: input, env: orcaTermEnv }), "", `orcaTerm: ${String(input)}`);
  }

  // orca_session_id 是聊天身份，不能从 --from 指名；和旧别名一样按默认句柄归一化
  for (const bad of ["orca_session_id:74802563-8c24-4339-837e-57806c2f4eb0", "  ORCA_SESSION_ID:abc  "]) {
    assert.equal(resolveFrom({ from: bad, env: outsideEnv }), "app:a2orca", `outside: ${bad}`);
    assert.equal(resolveFrom({ from: bad, env: orcaAgentEnv }), "", `orcaAgent: ${bad}`);
    assert.equal(resolveFrom({ from: bad, env: orcaTermEnv }), "", `orcaTerm: ${bad}`);
  }

  // Chrome 扩展及其它显式句柄原样保留，不被改写
  assert.equal(resolveFrom({ from: "ext:orca-select", env: outsideEnv }), "ext:orca-select");
  assert.equal(resolveFrom({ from: "ext:orca-select", env: orcaAgentEnv }), "ext:orca-select");
  assert.equal(resolveFrom({ from: "bot:Custom", env: outsideEnv }), "bot:Custom");
  assert.equal(resolveFrom({ from: "bot:A2ORCA", env: outsideEnv }), "bot:A2ORCA");
  assert.equal(resolveFrom({ from: "bot:A2ORCA", env: orcaAgentEnv }), "bot:A2ORCA");
});
