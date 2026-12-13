"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");

const { handleRequest } = require("../native/host");

function deps(overrides = {}) {
  const calls = [];
  return {
    calls,
    performSend(opts) {
      calls.push(opts);
      return overrides.result || { ok: true, chatId: "c1", messageId: "m1" };
    },
    getBotNames: overrides.getBotNames || (() => ({ ok: true, bots: ["主", "Eggbot"], source: "cache" })),
    composeBody: require("../bridge/lib/compose").composeBody,
    buildSubject: require("../bridge/lib/compose").buildSubject,
  };
}

test("host：bots 请求回 bot 名列表", () => {
  const r = handleRequest({ type: "bots" }, deps());
  assert.deepEqual(r, { ok: true, bots: ["主", "Eggbot"], cached: true, stale: false });
});

test("host：bots 取不到时回错误", () => {
  const d = deps({ getBotNames: () => ({ ok: false, error: "找不到 orca 命令" }) });
  const r = handleRequest({ type: "bots" }, d);
  assert.equal(r.ok, false);
  assert.match(r.error, /orca/);
});

test("host：ask 收到原始字段时自己拼正文与标题", () => {
  const d = deps();
  const r = handleRequest(
    { type: "ask", bot: "投研｜周会", mode: "new", text: "内容", title: "标题", url: "https://e.test" },
    d
  );
  assert.equal(r.ok, true);
  assert.equal(r.queued, false);
  assert.equal(d.calls.length, 1);
  const opts = d.calls[0];
  assert.equal(opts.bot, "投研｜周会");
  assert.equal(opts.mode, "new");
  assert.equal(opts.subject, "[新会话] 标题");
  assert.ok(opts.body.includes("> 内容"));
  assert.equal(opts.from, "ext:orca-select");
  assert.equal(opts.notify, false);
});

test("host：ask 直接用扩展拼好的正文（v0.1.2 客户端也能用）", () => {
  const d = deps();
  handleRequest({ type: "ask", subject: "[划词] T", body: "预拼好的正文", bot: "主" }, d);
  assert.equal(d.calls[0].subject, "[划词] T");
  assert.equal(d.calls[0].body, "预拼好的正文");
  assert.equal(d.calls[0].mode, "entry");
});

test("host：默认 bot 是主，默认模式是入口会话", () => {
  const d = deps();
  handleRequest({ type: "ask", text: "x" }, d);
  assert.equal(d.calls[0].bot, "主");
  assert.equal(d.calls[0].mode, "entry");
});

test("host：失败时把入队标记带回去", () => {
  const d = deps({ result: { ok: false, queued: true, error: "超时", outboxId: "o1" } });
  const r = handleRequest({ type: "ask", text: "x" }, d);
  assert.deepEqual(r, { ok: false, queued: true, error: "超时", outboxId: "o1" });
});

test("host：未知请求类型明确报错", () => {
  const r = handleRequest({ type: "nope" }, deps());
  assert.equal(r.ok, false);
  assert.match(r.error, /未知请求类型/);
});
