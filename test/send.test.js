"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");

const { isStaleSessionError, sendArgv } = require("../bridge/lib/send");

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

test("sendArgv：入口会话固定 id 与 new 的 argv 形状含 --environment local", () => {
  assert.deepEqual(sendArgv({ bot: "主", chat: "chat-1", subject: "s", from: "a2orca" }), [
    "orchestration",
    "send",
    "--environment",
    "local",
    "--to",
    "bot:主",
    "--chat",
    "chat-1",
    "--type",
    "question",
    "--subject",
    "s",
    "--body-file",
    "-",
    "--from",
    "a2orca",
    "--json",
    "--full",
  ]);
  assert.equal(sendArgv({ bot: "主", chat: null, subject: "s", from: "" }).includes("new"), true);
});
