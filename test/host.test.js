"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");

// 既有 host 回归只验证旧通道行为（performSend 由测试注入）；自动路由有专门用例。
process.env.A2ORCA_ROUTING = "off";

const { handleRequest } = require("../native/host");
const { agentLaunchArgv } = require("../bridge/lib/send");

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

test("host：未指定 bot 时交给桥动态解析（宿主不再硬编码「主」），默认模式是入口会话", () => {
  const d = deps();
  handleRequest({ type: "ask", text: "x" }, d);
  assert.equal(d.calls[0].bot, "");
  assert.equal(d.calls[0].mode, "entry");
});

test("host：失败时把入队标记带回去", () => {
  const d = deps({ result: { ok: false, queued: true, error: "超时", outboxId: "o1" } });
  const r = handleRequest({ type: "ask", text: "x" }, d);
  assert.deepEqual(r, { ok: false, queued: true, error: "超时", outboxId: "o1" });
});

test("host：v0.1.2 旧请求没有 type 时按 ask 原样转发，argv 与旧行为一致", () => {
  const d = deps();
  const r = handleRequest({ subject: "[划词] 兼容测试", body: "旧扩展形状 body", bot: "主" }, d);
  assert.equal(r.ok, true);
  assert.equal(d.calls.length, 1);

  const opts = d.calls[0];
  assert.equal(opts.subject, "[划词] 兼容测试");
  assert.equal(opts.body, "旧扩展形状 body");
  assert.equal(opts.bot, "主");
  assert.equal(opts.mode, "entry");
  assert.equal(opts.from, "ext:orca-select");
  assert.equal(opts.notify, false);

  // 宿主只拼请求交给 performSend；新通道的 argv 由 bridge/lib/send 生成。
  assert.deepEqual(
    agentLaunchArgv({ bot: opts.bot, agent: "pi", home: "/tmp/.orca/bots/bot", prompt: "旧扩展形状 body" }),
    [
      "agent",
      "launch",
      "--environment",
      "local",
      "--agent",
      "pi",
      "--worktree",
      "path:/tmp/.orca/bots/bot",
      "--surface",
      "chat",
      "--prompt",
      "旧扩展形状 body",
      "--json",
    ]
  );
});

test("host：旧形状即使混进 text 也不套新模板，仍用它的 subject/body", () => {
  const d = deps();
  handleRequest({ subject: "[划词] 原样", body: "原样正文", bot: "主", text: "混进来的选中" }, d);
  assert.equal(d.calls[0].subject, "[划词] 原样");
  assert.equal(d.calls[0].body, "原样正文");
});

test("host：缺 type 且没有 subject 的请求仍拒绝", () => {
  const r = handleRequest({ body: "只有 body" }, deps());
  assert.equal(r.ok, false);
  assert.match(r.error, /未知请求类型/);
});

test("host：未知请求类型明确报错", () => {
  const r = handleRequest({ type: "nope" }, deps());
  assert.equal(r.ok, false);
  assert.match(r.error, /未知请求类型/);
});

test("host：扩展 0.2 请求端到端保留页面标题（buildSendRequest → handleRequest）", () => {
  const core = require("../extension/core.js");
  const d = deps();
  const req = core.buildSendRequest({
    bot: "主",
    mode: "entry",
    text: "选中一段文字",
    title: "重要财报标题",
    url: "https://example.com/q3",
    sourceApp: "Chrome",
    instruction: "总结",
  });
  assert.equal(req.title, "重要财报标题");

  const r = handleRequest(req, d);
  assert.equal(r.ok, true);
  assert.equal(d.calls.length, 1);
  assert.equal(d.calls[0].subject, "[入口] 重要财报标题");
  assert.ok(d.calls[0].body.startsWith("来源：重要财报标题"));
  assert.ok(d.calls[0].body.includes("URL：https://example.com/q3"));
  assert.ok(d.calls[0].body.includes("> 选中一段文字"));
});


test("host：没有 appshot 字段时旧请求正文不含窗口文字块（兼容不变）", () => {
  const d = deps();
  handleRequest({ type: "ask", bot: "主", mode: "new", text: "内容", title: "标题", sourceApp: "Safari" }, d);
  const body = d.calls[0].body;
  assert.ok(body.includes("来源：标题"));
  assert.ok(body.includes("> 内容"));
  assert.equal(body.includes("窗口文字（AX）"), false);
  assert.equal(body.includes("\nApp："), false);
});

test("host：后台 accepted 结果归一化保留 accepted/background/status/outboxId（旧扩展仍兼容）", () => {
  const d = deps({
    result: {
      ok: true,
      accepted: true,
      queued: true,
      background: true,
      status: "pending",
      outboxId: "o-9",
      messageId: null,
    },
  });
  const r = handleRequest({ type: "ask", text: "x" }, d);
  assert.equal(r.ok, true);
  assert.equal(r.queued, true);
  assert.equal(r.accepted, true);
  assert.equal(r.background, true);
  assert.equal(r.status, "pending");
  assert.equal(r.outboxId, "o-9");
  assert.equal(r.messageId, null);

  const sync = handleRequest({ type: "ask", text: "x" }, deps());
  assert.equal(sync.ok, true);
  assert.equal(sync.queued, false);
  assert.equal(sync.accepted, false);
  assert.equal(sync.background, false);
  assert.equal(sync.status, "sent");
  assert.equal(sync.outboxId, null);
});
