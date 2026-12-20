"use strict";

// 异步发送回归：前台立即接受（落 pending outbox + detached 后台 worker），
// 后台沿用既有路由/投递/outbox 收口；并发/重试用原子 claim 锁防重复。
// 既有 cli/router 回归显式用 A2ORCA_ASYNC=off 跑同步核心语义，这里跑默认异步路径。

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawn, spawnSync } = require("node:child_process");

const { writeStubOrca, writeOsascriptStub, writeFakeBot } = require("./helpers/stub-orca");
const outboxMod = require("../bridge/lib/outbox");
const { performSend, runWorkerEntry, appendSendLog } = require("../bridge/lib/send");

const ROOT = path.join(__dirname, "..");
const CLI = path.join(ROOT, "bridge", "a2orca");
const WORKER = path.join(ROOT, "bridge", "lib", "send-worker.js");
const HOST = path.join(ROOT, "native", "host.js");

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

async function waitUntil(fn, { timeout = 12000, interval = 20, label = "condition" } = {}) {
  const deadline = Date.now() + timeout;
  let last;
  while (Date.now() < deadline) {
    last = fn();
    if (last) return last;
    await sleep(interval);
  }
  throw new Error(`waitUntil 超时：${label}`);
}

function setup({ routing = "on" } = {}) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "a2orca-async-"));
  const bin = path.join(root, "bin");
  const orca = writeStubOrca(bin);
  writeOsascriptStub(bin);
  const userHome = path.join(root, "user-home");
  const botSpecs = [
    { name: "主", dir: "bot" },
    { name: "Eggbot", dir: "egg" },
    { name: "投研｜研究执行", dir: "research" },
    { name: "投研｜周会", dir: "weekly" },
  ];
  const botDirs = {};
  for (const spec of botSpecs) botDirs[spec.name] = writeFakeBot(userHome, { ...spec, agent: "pi" });

  const curlLog = path.join(root, "curl.log");
  const fakeCurl = path.join(root, "fake-curl");
  fs.writeFileSync(
    fakeCurl,
    `#!${process.execPath}
"use strict";
const fs = require("fs");
const delay = Number(process.env.A2ORCA_FAKE_LLM_DELAY_MS || 0);
if (delay > 0) Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, delay);
const stdin = fs.readFileSync(0, "utf8");
if (process.env.A2ORCA_CURL_LOG) fs.appendFileSync(process.env.A2ORCA_CURL_LOG, JSON.stringify({ argv: process.argv.slice(2), stdin }) + "\\n");
const content = process.env.A2ORCA_FAKE_LLM_CONTENT || "{}";
process.stdout.write(JSON.stringify({ choices: [{ message: { content } }] }));
`
  );
  fs.chmodSync(fakeCurl, 0o755);

  const home = path.join(root, "home");
  const outboxDir = path.join(home, "outbox");
  const env = {
    ...process.env,
    HOME: userHome,
    PATH: `${bin}:${process.env.PATH || ""}`,
    A2ORCA_HOME: home,
    ORCA_CLI_COMMAND: orca,
    A2ORCA_ARGV_LOG: path.join(root, "argv.log"),
    A2ORCA_NOTIFY_LOG: path.join(root, "notify.log"),
    A2ORCA_CURL: fakeCurl,
    A2ORCA_CURL_LOG: curlLog,
    A2ORCA_PROPOSAL_SPAWN: "0",
    A2ORCA_STUB_SEARCH: JSON.stringify({ ok: true, result: { hits: [] } }),
  };
  delete env.A2ORCA_ROUTING;
  delete env.A2ORCA_ASYNC;
  delete env.ORCA_AGENT_SESSION_ID;
  delete env.ORCA_TERMINAL_HANDLE;
  if (routing === "on") env.A2ORCA_ROUTING = "on";
  if (routing === "off") env.A2ORCA_ROUTING = "off";

  function calls() {
    try {
      return fs
        .readFileSync(env.A2ORCA_ARGV_LOG, "utf8")
        .split("\n")
        .filter(Boolean)
        .map((l) => JSON.parse(l));
    } catch {
      return [];
    }
  }
  function notifications() {
    try {
      return fs.readFileSync(env.A2ORCA_NOTIFY_LOG, "utf8").split("\n").filter(Boolean);
    } catch {
      return [];
    }
  }
  function outbox() {
    try {
      return fs
        .readdirSync(outboxDir)
        .filter((f) => f.endsWith(".json"))
        .map((f) => JSON.parse(fs.readFileSync(path.join(outboxDir, f), "utf8")));
    } catch {
      return [];
    }
  }
  function logText() {
    try {
      return fs.readFileSync(path.join(home, "logs", "send.log"), "utf8");
    } catch {
      return "";
    }
  }
  function logLines() {
    return logText()
      .split("\n")
      .filter(Boolean)
      .map((l) => {
        try {
          return JSON.parse(l);
        } catch {
          return { raw: l };
        }
      });
  }
  function curlCalls() {
    try {
      return fs
        .readFileSync(curlLog, "utf8")
        .split("\n")
        .filter(Boolean)
        .map((l) => JSON.parse(l));
    } catch {
      return [];
    }
  }
  async function run(args, extraEnv = {}, input) {
    const started = process.hrtime.bigint();
    const child = spawn(CLI, args, {
      env: { ...env, ...extraEnv },
      stdio: [input === undefined ? "ignore" : "pipe", "pipe", "pipe"],
    });
    let stdout = "";
    let stderr = "";
    child.stdout.setEncoding("utf8").on("data", (d) => (stdout += d));
    child.stderr.setEncoding("utf8").on("data", (d) => (stderr += d));
    if (input !== undefined) {
      child.stdin.end(input);
    }
    const status = await new Promise((resolve, reject) => {
      child.on("error", reject);
      child.on("close", resolve);
    });
    const elapsedMs = Number(process.hrtime.bigint() - started) / 1e6;
    return { status, stdout, stderr, elapsedMs };
  }
  async function waitOutbox(fn, label = "outbox") {
    return waitUntil(() => {
      const entries = outbox();
      const found = fn(entries);
      return found || false;
    }, { label });
  }
  return {
    root,
    bin,
    env,
    home,
    outboxDir,
    userHome,
    botDirs,
    orca,
    calls,
    notifications,
    outbox,
    logText,
    logLines,
    curlCalls,
    run,
    waitOutbox,
  };
}

function argValue(argv, flag) {
  const i = argv.indexOf(flag);
  return i < 0 ? undefined : argv[i + 1];
}
function launches(calls) {
  return calls.filter((c) => c[0] === "agent" && c[1] === "launch");
}
function agentSends(calls) {
  return calls.filter((c) => c[0] === "agent" && c[1] === "send");
}
function renames(calls) {
  return calls.filter((c) => c[0] === "chat" && c[1] === "rename");
}
function promptOf(call) {
  return argValue(call, call[1] === "launch" ? "--prompt" : "--text");
}

const basePrediction = (overrides = {}) => ({
  bot: "投研｜研究执行",
  confidence: 0.92,
  is_trade_order: false,
  topic_label: "敏芯股份研究",
  search_keywords: ["敏芯股份", "MEMS"],
  reuse_chat_id: null,
  reuse_confidence: 0,
  new_bot_signal: "none",
  proposed_bot_name: null,
  reason: "test prediction",
  ...overrides,
});

test("异步 send：慢路由/慢投递下前台立即接受，后台完成一次且日志可诊断不泄密", async () => {
  const t = setup({ routing: "on" });
  const prediction = basePrediction({ bot: "投研｜研究执行", topic_label: "敏芯股份研究" });
  const result = await t.run(
    [
      "send",
      "--new-chat",
      "--from",
      "ext:orca-select",
      "--text",
      "> 一段选中 SECRET_BODY_XYZ",
      "--instruction",
      "研究一下敏芯股份",
      "--title",
      "敏芯股份",
    ],
    {
      A2ORCA_FAKE_LLM_CONTENT: JSON.stringify(prediction),
      A2ORCA_FAKE_LLM_DELAY_MS: "800",
      A2ORCA_STUB_SLEEP_MS: "600",
      A2ORCA_STUB_CHAT_ID: "chat-async-routed",
      A2ORCA_MAGPIE_TOKEN: "SUPER_SECRET_TOKEN_XYZ",
    }
  );
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.stdout, "");
  assert.ok(result.elapsedMs < 900, `前台应立即返回，实际 ${result.elapsedMs.toFixed(1)}ms`);

  // 返回时 outbox 已落 pending，且尚未被路由/投递改写（后台仍在慢路由）。
  const early = t.outbox();
  assert.equal(early.length, 1, "返回前应已持久化 pending outbox");
  assert.equal(early[0].status, "pending");
  assert.equal(early[0].bot, "主");
  assert.ok(early[0].body.includes("SECRET_BODY_XYZ"));
  assert.equal(t.calls().length, 0, "前台不应等待任何 orca 调用");

  const sent = await t.waitOutbox(
    (entries) => entries.find((e) => e.status === "sent" && e.id === early[0].id),
    "后台路由投递完成"
  );
  assert.equal(sent.bot, "投研｜研究执行");
  assert.equal(sent.chatId, "chat-async-routed");
  assert.equal(sent.routeMeta.action, "new");
  assert.equal(sent.routeMeta.bot, "投研｜研究执行");
  assert.equal(sent.routeMeta.topicLabel, "敏芯股份研究");
  assert.equal(sent.routeMeta.overridden || sent.routeMeta.override, null);
  assert.equal(/routeMeta|路由|免责声明/.test(sent.body), false, "正文不追加路由提示");
  assert.equal(sent.body.includes("SECRET_BODY_XYZ"), true);

  // sent 先落盘，改名与话题提交是 best-effort 收尾：等 rename 调用完成后再核对全过程。
  await waitUntil(() => renames(t.calls()).length === 1, { label: "后台改名完成" });
  await waitUntil(
    () => t.logLines().some((l) => l.event === "delivery" && l.outboxId === early[0].id),
    { label: "后台投递日志" }
  );
  const calls = t.calls();
  assert.equal(launches(calls).length, 1, "后台只投递一次");
  assert.equal(renames(calls).length, 1);
  const launch = launches(calls)[0];
  assert.equal(argValue(launch, "--worktree"), `path:${t.botDirs["投研｜研究执行"]}`);
  assert.equal(/routeMeta|路由|免责声明/.test(promptOf(launch)), false);
  assert.equal(t.outbox().length, 1, "不应产生第二条 outbox");

  // 日志：在 A2ORCA_HOME 下，含时间戳/outboxId/路由结果/投递结果，不泄露正文/token。
  const rawLog = t.logText();
  assert.ok(rawLog.length > 0, "应写入后台日志");
  const lines = t.logLines();
  const events = lines.map((l) => l.event);
  assert.ok(events.includes("spawn"));
  assert.ok(events.includes("route"));
  assert.ok(events.includes("delivery"));
  const routeLine = lines.find((l) => l.event === "route" && l.outboxId === early[0].id);
  assert.ok(routeLine && routeLine.action === "new" && routeLine.bot === "投研｜研究执行");
  const deliveryLine = lines.find((l) => l.event === "delivery" && l.outboxId === early[0].id);
  assert.ok(deliveryLine && deliveryLine.ok === true && deliveryLine.status === "sent");
  for (const line of lines.filter((l) => l.event)) {
    assert.ok(line.ts && !Number.isNaN(Date.parse(line.ts)), "日志应带时间戳");
    assert.equal(line.outboxId, early[0].id);
  }
  assert.equal(rawLog.includes("SECRET_BODY_XYZ"), false, "日志不得泄露正文");
  assert.equal(rawLog.includes("SUPER_SECRET_TOKEN_XYZ"), false, "日志不得泄露 token");
});

test("异步 send：performSend 直接调用 <200ms 返回 accepted，后台完成一次", async () => {
  const t = setup({ routing: "off" });
  const env = { ...t.env, A2ORCA_STUB_SLEEP_MS: "500", A2ORCA_STUB_CHAT_ID: "chat-direct" };
  const started = Date.now();
  const res = performSend({
    bot: "主",
    mode: "new",
    subject: "直接调用",
    body: "来源：直接调用\n\n> 正文\n\n指令：处理",
    from: "app:a2orca",
    notify: false,
    env,
  });
  const elapsed = Date.now() - started;
  assert.equal(res.ok, true, res.error);
  assert.equal(res.accepted, true);
  assert.equal(res.background, true);
  assert.equal(res.outboxId != null, true);
  assert.equal(res.status, "pending");
  assert.ok(elapsed < 200, `前台调用应立即返回，实际 ${elapsed}ms`);
  const early = t.outbox();
  assert.equal(early.length, 1);
  assert.equal(early[0].status, "pending");

  const sent = await t.waitOutbox((entries) => entries.find((e) => e.status === "sent"), "直接调用后台完成");
  assert.equal(sent.id, res.outboxId);
  assert.equal(sent.chatId, "chat-direct");
  assert.equal(launches(t.calls()).length, 1);
  assert.equal(t.notifications().length, 0, "notify:false 不应弹通知");
});

test("异步 send：Chrome native host 立即回复 accepted，后台继续完成", async () => {
  const t = setup({ routing: "off" });
  const env = { ...t.env, A2ORCA_STUB_SLEEP_MS: "500", A2ORCA_STUB_CHAT_ID: "chat-host-async" };
  const payload = Buffer.from(
    JSON.stringify({
      type: "ask",
      bot: "主",
      mode: "new",
      text: "host 异步",
      title: "host 标题",
      sourceApp: "Chrome",
    }),
    "utf8"
  );
  const head = Buffer.alloc(4);
  head.writeUInt32LE(payload.length, 0);
  const started = Date.now();
  const child = spawn(process.execPath, [HOST], {
    env,
    stdio: ["pipe", "pipe", "pipe"],
  });
  child.stdin.end(Buffer.concat([head, payload]));
  let out = Buffer.alloc(0);
  child.stdout.on("data", (d) => (out = Buffer.concat([out, d])));
  const status = await new Promise((resolve, reject) => {
    child.on("error", reject);
    child.on("close", resolve);
  });
  const elapsed = Date.now() - started;
  assert.equal(status, 0);
  assert.ok(elapsed < 800, `native host 应立即回复，实际 ${elapsed}ms`);
  const len = out.readUInt32LE(0);
  const res = JSON.parse(out.subarray(4, 4 + len).toString("utf8"));
  assert.equal(res.ok, true);

  const sent = await t.waitOutbox((entries) => entries.find((e) => e.status === "sent"), "host 后台完成");
  assert.equal(sent.chatId, "chat-host-async");
  assert.equal(launches(t.calls()).length, 1);
});

function hostFrameFor(payload) {
  const body = Buffer.from(JSON.stringify(payload), "utf8");
  const head = Buffer.alloc(4);
  head.writeUInt32LE(body.length, 0);
  return Buffer.concat([head, body]);
}

async function runHostFrame(env, payload) {
  const child = spawn(process.execPath, [HOST], {
    env,
    stdio: ["pipe", "pipe", "pipe"],
  });
  child.stdin.end(hostFrameFor(payload));
  let out = Buffer.alloc(0);
  let stderr = "";
  child.stdout.on("data", (d) => (out = Buffer.concat([out, d])));
  child.stderr.setEncoding("utf8").on("data", (d) => (stderr += d));
  const status = await new Promise((resolve, reject) => {
    child.on("error", reject);
    child.on("close", resolve);
  });
  const len = out.length >= 4 ? out.readUInt32LE(0) : 0;
  const res = len > 0 ? JSON.parse(out.subarray(4, 4 + len).toString("utf8")) : null;
  return { status, stderr, res };
}

test("异步 send：Chrome native host 后台投递失败会弹失败通知", async () => {
  const t = setup({ routing: "off" });
  const env = {
    ...t.env,
    A2ORCA_STUB_FAIL: "agent launch",
    A2ORCA_STUB_FAIL_JSON: JSON.stringify({
      ok: false,
      error: { code: "invalid_argument", message: "stub failure: host background" },
    }),
  };
  const { status, stderr, res } = await runHostFrame(env, {
    type: "ask",
    bot: "主",
    mode: "new",
    text: "host 后台失败",
    title: "host 失败",
    sourceApp: "Chrome",
  });
  assert.equal(status, 0, stderr);
  assert.equal(res.ok, true, "宿主已把请求落 pending，仍应回复 accepted");

  const failed = await t.waitOutbox((entries) => entries.find((e) => e.status === "failed"), "host 后台失败落盘");
  assert.match(failed.error, /stub failure: host background/);
  assert.equal(failed.notify, undefined, "notify:false 仅用于同步回退，不应持久化到 outbox");
  await waitUntil(() => t.notifications().length === 1, { label: "host 后台失败通知" });
  assert.equal(t.notifications().length, 1, "后台失败必须弹一次通知");
});

test("异步 send：Chrome native host 同步回退失败只返回错误给扩展，不重复弹通知", async () => {
  const t = setup({ routing: "off" });
  const env = {
    ...t.env,
    A2ORCA_SEND_WORKER: path.join(t.root, "no-such-worker.js"),
    A2ORCA_STUB_FAIL: "agent launch",
    A2ORCA_STUB_FAIL_JSON: JSON.stringify({
      ok: false,
      error: { code: "invalid_argument", message: "stub failure: host sync fallback" },
    }),
  };
  const { status, stderr, res } = await runHostFrame(env, {
    type: "ask",
    bot: "主",
    mode: "new",
    text: "host 同步回退失败",
    title: "host 回退失败",
    sourceApp: "Chrome",
  });
  assert.equal(status, 0, stderr);
  assert.equal(res.ok, false, "同步回退的失败应直接返回扩展");
  assert.match(res.error, /stub failure: host sync fallback/);
  const [entry] = t.outbox();
  assert.equal(entry.status, "failed");
  assert.equal(t.notifications().length, 0, "错误已返回扩展，不应再弹系统通知");
});

test("异步 send：detached spawn 失败时同步回退并返回实际结果（成功/失败）", async () => {
  {
    const t = setup({ routing: "off" });
    const res = await t.run(["send", "--new-chat", "--text", "sync fallback ok", "--title", "回退成功"], {
      A2ORCA_SEND_WORKER: path.join(t.root, "no-such-worker.js"),
      A2ORCA_STUB_CHAT_ID: "chat-fallback-sync",
    });
    assert.equal(res.status, 0, res.stderr);
    const [entry] = t.outbox();
    assert.equal(entry.status, "sent");
    assert.equal(entry.chatId, "chat-fallback-sync");
    assert.equal(launches(t.calls()).length, 1);
    const events = t.logLines().map((l) => l.event);
    assert.ok(events.includes("spawn_failed"));
    assert.ok(events.includes("fallback_sync"));
  }
  {
    const t = setup({ routing: "off" });
    const res = await t.run(["send", "--text", "sync fallback fail"], {
      A2ORCA_SEND_WORKER: path.join(t.root, "no-such-worker.js"),
      A2ORCA_STUB_FAIL: "agent launch",
      A2ORCA_STUB_FAIL_JSON: JSON.stringify({
        ok: false,
        error: { code: "invalid_argument", message: "stub failure: agent launch" },
      }),
    });
    assert.equal(res.status, 2);
    assert.match(res.stderr, /没送出去/);
    const [entry] = t.outbox();
    assert.equal(entry.status, "failed");
    assert.equal(entry.attempts, 2);
    assert.match(entry.error, /stub failure/);
    assert.equal(launches(t.calls()).length, 2);
    assert.equal(t.notifications().length, 1);
  }
  {
    // Node spawn ENOENT/EACCES 不抛同步异常，而是返回 pid undefined 并在 nextTick 发 'error'：
    // 必须在 !pid 提前返回前挂上 error 监听，同步回退成功后进程也不能被未捕获异常打崩。
    const t = setup({ routing: "off" });
    const { EventEmitter } = require("node:events");
    const env = { ...t.env, A2ORCA_STUB_CHAT_ID: "chat-pid-undefined" };
    const fakeChild = new EventEmitter();
    fakeChild.pid = undefined;
    fakeChild.unref = () => {};
    const res = performSend({
      bot: "主",
      mode: "new",
      subject: "pid undefined",
      body: "正文",
      notify: false,
      env,
      spawnFn: () => {
        process.nextTick(() => fakeChild.emit("error", new Error("spawn ENOENT")));
        return fakeChild;
      },
    });
    assert.equal(fakeChild.listenerCount("error"), 1, "应在 !pid 返回前挂好 error 监听");
    assert.equal(res.ok, true, res.error);
    assert.equal(res.queued, false);
    assert.equal(launches(t.calls()).length, 1);
    const [entry] = t.outbox();
    assert.equal(entry.status, "sent");
    assert.equal(entry.chatId, "chat-pid-undefined");
    await sleep(30);
  }
  {
    // 直接注入 spawn 抛错：也必须同步回退，且只投递一次。
    const t = setup({ routing: "off" });
    const env = { ...t.env, A2ORCA_STUB_CHAT_ID: "chat-spawn-throw" };
    let spawnCalled = 0;
    const res = performSend({
      bot: "主",
      mode: "new",
      subject: "spawn throw",
      body: "正文",
      notify: false,
      env,
      spawnFn: () => {
        spawnCalled += 1;
        throw new Error("spawn boom");
      },
    });
    assert.equal(spawnCalled, 1);
    assert.equal(res.ok, true, res.error);
    assert.equal(res.queued, false);
    assert.equal(launches(t.calls()).length, 1);
    const [entry] = t.outbox();
    assert.equal(entry.status, "sent");
    assert.equal(entry.chatId, "chat-spawn-throw");
  }
});

test("异步 send：后台失败保留 failed outbox 与通知，retry 可重发成功且不重复", async () => {
  const t = setup({ routing: "off" });
  const sent = await t.run(["send", "--text", "后台会失败", "--title", "失败重试"], {
    A2ORCA_STUB_FAIL: "agent launch",
    A2ORCA_STUB_FAIL_JSON: JSON.stringify({
      ok: false,
      error: { code: "invalid_argument", message: "stub failure: agent launch" },
    }),
  });
  assert.equal(sent.status, 0, sent.stderr);
  assert.ok(sent.elapsedMs < 900);

  const failed = await t.waitOutbox((entries) => entries.find((e) => e.status === "failed"), "后台失败落盘");
  assert.match(failed.error, /stub failure/);
  assert.equal(failed.attempts, 2);
  assert.equal(launches(t.calls()).length, 2);
  await waitUntil(() => t.notifications().length === 1, { label: "后台失败通知" });
  // 通知先于 delivery 日志落盘（deliver 内 notify 后返回 processEntry 才 appendSendLog），
  // 等日志出现再断言，避免偶发读到通知已写但日志尚未追加的中间态。
  const failedLog = await waitUntil(
    () => t.logLines().find((l) => l.event === "delivery" && l.outboxId === failed.id),
    { label: "后台失败 delivery 日志" }
  );
  assert.ok(failedLog && failedLog.ok === false && failedLog.status === "failed");

  const retry = await t.run(["retry", failed.id]);
  assert.equal(retry.status, 0, retry.stderr);
  const [after] = t.outbox();
  assert.equal(after.id, failed.id);
  assert.equal(after.status, "sent");
  assert.equal(launches(t.calls()).length, 3, "retry 只应多一次成功 launch");
  assert.equal(agentSends(t.calls()).length, 0);
});

test("异步 send：并发 worker / 并发 retry / 陈旧锁接管都只投递一次", async () => {
  {
    const t = setup({ routing: "off" });
    const env = { ...t.env, A2ORCA_STUB_SLEEP_MS: "300", A2ORCA_STUB_CHAT_ID: "chat-dup-worker" };
    const entry = outboxMod.createEntry(t.outboxDir, {
      bot: "主",
      subject: "重复 worker",
      body: "来源：重复 worker\n\n> 内容",
      from: "app:a2orca",
      chatMode: "entry",
      chatId: null,
      notify: false,
    });
    const spawnWorkers = Array.from({ length: 2 }, () => {
      const child = spawn(process.execPath, [WORKER, entry.id], { env, stdio: "ignore" });
      return new Promise((resolve, reject) => {
        child.on("error", reject);
        child.on("close", resolve);
      });
    });
    const codes = await Promise.all(spawnWorkers);
    assert.ok(codes.some((c) => c === 0));
    const latest = outboxMod.readEntry(t.outboxDir, entry.id);
    assert.equal(latest.status, "sent");
    assert.equal(launches(t.calls()).length, 1, "两个 worker 只能投递一次");
    assert.equal(renames(t.calls()).length, 1);
    const logEvents = t.logLines().filter((l) => l.outboxId === entry.id);
    assert.ok(logEvents.some((l) => l.event === "worker_skip" || l.event === "worker_start" || l.event === "delivery"));
  }
  {
    const t = setup({ routing: "off" });
    const env = { ...t.env, A2ORCA_STUB_SLEEP_MS: "300", A2ORCA_STUB_CHAT_ID: "chat-dup-retry" };
    const entry = outboxMod.createEntry(t.outboxDir, {
      bot: "主",
      subject: "并发 retry",
      body: "来源：并发 retry\n\n> 内容",
      from: "app:a2orca",
      chatMode: "entry",
      chatId: null,
    });
    outboxMod.updateEntry(t.outboxDir, entry.id, { status: "failed", error: "boom", attempts: 1 });
    const runs = await Promise.all(Array.from({ length: 3 }, () => t.run(["retry"])));
    for (const r of runs) assert.equal(r.status, 0, r.stderr);
    const latest = outboxMod.readEntry(t.outboxDir, entry.id);
    assert.equal(latest.status, "sent");
    assert.equal(launches(t.calls()).length, 1, "并发 retry 只能投递一次");
  }
  {
    // 新 pending 不被 retry 抢跑；陈旧 pending 的锁还在（进程崩了）也不能抢跑；
    // 锁过期后才允许接管并只发送一次。
    const t = setup({ routing: "off" });
    const env = { ...t.env, A2ORCA_STUB_SLEEP_MS: "300", A2ORCA_STUB_CHAT_ID: "chat-stale-claim" };
    const old = Date.now() - outboxMod.STALE_PENDING_MS - 5000;
    const stale = outboxMod.createEntry(
      t.outboxDir,
      {
        bot: "主",
        subject: "陈旧 pending 有锁",
        body: "来源：陈旧\n\n> 内容",
        from: "app:a2orca",
        chatMode: "entry",
        chatId: null,
      },
      { now: old }
    );
    const lockDir = path.join(t.env.A2ORCA_HOME, "locks", `outbox-${stale.id}.lock`);
    fs.mkdirSync(lockDir, { recursive: true });
    const busyRetry = await t.run(["retry", stale.id], env);
    // 陈旧未处理 pending 被别的进程占着锁：不能谎报成功（exit 1）。
    assert.equal(busyRetry.status, 1, busyRetry.stderr);
    assert.match(busyRetry.stdout, /正在处理中/);
    assert.equal(launches(t.calls()).length, 0, "锁未过期时 retry 不得重复发送");
    assert.equal(outboxMod.readEntry(t.outboxDir, stale.id).status, "pending");

    // 过了锁陈旧阈值，retry 接管并发送。
    const oldTime = new Date(Date.now() - outboxMod.STALE_PENDING_MS - 5000);
    fs.utimesSync(lockDir, oldTime, oldTime);
    const taken = await t.run(["retry", stale.id], env);
    assert.equal(taken.status, 0, taken.stderr);
    const after = outboxMod.readEntry(t.outboxDir, stale.id);
    assert.equal(after.status, "sent");
    assert.equal(launches(t.calls()).length, 1);
    assert.equal(fs.existsSync(lockDir), false, "发送完成后锁应释放");

    // 新 pending：retry <id> 仍拒绝抢跑。
    const fresh = outboxMod.createEntry(t.outboxDir, {
      bot: "主",
      subject: "新 pending",
      body: "新内容",
      from: "app:a2orca",
      chatMode: "entry",
      chatId: null,
    });
    const freshRetry = await t.run(["retry", fresh.id], env);
    assert.equal(freshRetry.status, 1);
    assert.equal(launches(t.calls()).length, 1);
  }
});

test("异步 send：陈旧 pending 在路由前被 retry 接管时补跑路由与 @ 覆盖，已路由 failed 不重路由", async () => {
  const t = setup({ routing: "on" });
  const old = Date.now() - outboxMod.STALE_PENDING_MS - 5000;
  const stale = outboxMod.createEntry(
    t.outboxDir,
    {
      bot: "主",
      subject: "[入口] 覆盖",
      body: "来源：覆盖\n\n> 内容\n\n指令：@投研｜研究执行 @新会话 看看这个",
      from: "ext:orca-select",
      chatMode: "entry",
      chatId: null,
    },
    { now: old }
  );
  const mainPred = basePrediction({ bot: "主", confidence: 0.85, topic_label: "本周周会" });
  const retry = await t.run(["retry", stale.id], {
    A2ORCA_FAKE_LLM_CONTENT: JSON.stringify(mainPred),
    A2ORCA_STUB_CHAT_ID: "chat-stale-routed",
  });
  assert.equal(retry.status, 0, retry.stderr);
  const after = outboxMod.readEntry(t.outboxDir, stale.id);
  assert.equal(after.status, "sent");
  assert.equal(after.bot, "投研｜研究执行");
  assert.equal(after.chatMode, "new");
  assert.equal(after.routeMeta.override.bot, "投研｜研究执行");
  assert.equal(after.routeMeta.override.newChat, true);
  assert.equal(after.body.includes("@投研｜研究执行"), false);
  assert.equal(after.body.includes("@新会话"), false);
  const routedLaunch = launches(t.calls()).find(
    (c) => argValue(c, "--worktree") === `path:${t.botDirs["投研｜研究执行"]}`
  );
  assert.ok(routedLaunch, "应投递到 @ 覆盖后的研究执行 bot");
  assert.equal(promptOf(routedLaunch).includes("@投研｜研究执行"), false);

  // 已路由的 failed 条目：retry 不重跑路由（不调 LLM），沿用原 routeMeta/bot/chatId。
  const curlBefore = t.curlCalls().length;
  const callsBefore = t.calls().length;
  const failedRouted = outboxMod.createEntry(t.outboxDir, {
    bot: "投研｜研究执行",
    subject: "[路由] 已路由",
    body: "来源：已路由\n\n> 内容\n\n指令：@投研｜周会 @新会话 不应再被解析",
    from: "ext:orca-select",
    chatMode: "new",
    chatId: "chat-routed-keep",
    routeMeta: { action: "new", bot: "投研｜研究执行", deliveryAction: "new", title: "[路由] 已路由" },
    routeTitle: "[路由] 已路由",
    title: "[路由] 已路由",
    attempts: 2,
  });
  outboxMod.updateEntry(t.outboxDir, failedRouted.id, { status: "failed", error: "boom" });
  const retryAgain = await t.run(["retry", failedRouted.id], {
    A2ORCA_FAKE_LLM_CONTENT: JSON.stringify(mainPred),
    A2ORCA_STUB_CHAT_ID: "chat-should-not-launch",
  });
  assert.equal(retryAgain.status, 0, retryAgain.stderr);
  const kept = outboxMod.readEntry(t.outboxDir, failedRouted.id);
  assert.equal(kept.status, "sent");
  assert.equal(kept.bot, "投研｜研究执行");
  assert.equal(kept.chatId, "chat-routed-keep");
  assert.equal(t.curlCalls().length, curlBefore, "已路由 failed 条目 retry 不应重跑路由 LLM");
  const newCalls = t.calls().slice(callsBefore);
  assert.equal(launches(newCalls).length, 0, "应复用原会话而不是重新 launch");
  const retrySend = agentSends(newCalls)[0];
  assert.ok(retrySend);
  assert.equal(argValue(retrySend, "--id"), "chat-routed-keep");
  assert.equal(promptOf(retrySend).includes("@投研｜周会"), true, "重试保留原正文，不应再解析 @ 覆盖");
});

test("异步 send：通过 symlink 调用 bridge/a2orca 仍解析到真实 bridge/lib 并拉起后台 worker", async () => {
  const t = setup({ routing: "off" });
  const linkDir = path.join(t.root, "symlink-bin");
  fs.mkdirSync(linkDir, { recursive: true });
  const link = path.join(linkDir, "a2orca");
  fs.symlinkSync(CLI, link);
  const child = spawn(link, ["send", "--new-chat", "--text", "symlink 内容", "--title", "symlink 标题"], {
    env: { ...t.env, A2ORCA_STUB_CHAT_ID: "chat-symlink" },
    stdio: ["ignore", "pipe", "pipe"],
  });
  let stderr = "";
  child.stderr.setEncoding("utf8").on("data", (d) => (stderr += d));
  const status = await new Promise((resolve, reject) => {
    child.on("error", reject);
    child.on("close", resolve);
  });
  assert.equal(status, 0, stderr);
  const sent = await t.waitOutbox((entries) => entries.find((e) => e.status === "sent"), "symlink 后台完成");
  assert.equal(sent.chatId, "chat-symlink");
  const events = t.logLines().map((l) => l.event);
  assert.ok(events.includes("spawn"), "应通过真实 bridge/lib 拉起后台 worker，而不是 fallback_sync");
  assert.ok(events.includes("worker_start"), "后台 worker 应真正启动");
  assert.equal(events.includes("fallback_sync"), false);
  assert.equal(launches(t.calls()).length, 1);
});

test("后台日志：send.log 超过 5MB 自动轮转到 .1", () => {
  const t = setup({ routing: "off" });
  const logsDir = path.join(t.env.A2ORCA_HOME, "logs");
  fs.mkdirSync(logsDir, { recursive: true });
  const logFile = path.join(logsDir, "send.log");
  fs.writeFileSync(logFile, "");
  const bigSize = 5 * 1024 * 1024 + 4096;
  fs.truncateSync(logFile, bigSize);
  appendSendLog(t.env, { event: "after_rotate", outboxId: "rotate-1" });
  const rotated = fs.statSync(`${logFile}.1`);
  assert.equal(rotated.size, bigSize);
  const fresh = fs.readFileSync(logFile, "utf8");
  assert.equal(fresh.split("\n").filter(Boolean).length, 1);
  const record = JSON.parse(fresh.trim());
  assert.equal(record.event, "after_rotate");
  assert.equal(record.outboxId, "rotate-1");
  assert.ok(fs.statSync(logFile).size < 1024);
});

test("异步 send：override / App entry 跳过路由 / 显式 bot / A2ORCA_ROUTING=off 行为保持", async () => {
  const t = setup({ routing: "on" });
  const researchPred = basePrediction({ bot: "投研｜研究执行", topic_label: "敏芯股份研究" });
  const mainPred = basePrediction({ bot: "主", confidence: 0.85, topic_label: "本周周会" });

  // 1) App entry 无 @：跳过自动路由，标题归一化 [入口] 主
  const appEntry = await t.run(
    ["send", "--from", "app:a2orca", "--text", "> 选中", "--instruction", "研究一下敏芯股份", "--title", "敏芯股份"],
    { A2ORCA_FAKE_LLM_CONTENT: JSON.stringify(researchPred), A2ORCA_STUB_CHAT_ID: "chat-app-entry" }
  );
  assert.equal(appEntry.status, 0, appEntry.stderr);
  let count = t.curlCalls().length;
  assert.equal(count, 0, "App entry 不应调用路由 LLM");
  let entry = await t.waitOutbox((es) => es.find((e) => e.chatId === "chat-app-entry" && e.status === "sent"), "app entry");
  assert.equal(entry.bot, "主");
  assert.equal(entry.routeMeta, undefined);
  await waitUntil(
    () => renames(t.calls()).some((c) => argValue(c, "--session") === "chat-app-entry"),
    { label: "app entry 改名完成" }
  );
  const appEntryRename = renames(t.calls()).find((c) => argValue(c, "--session") === "chat-app-entry");
  assert.ok(appEntryRename);
  assert.equal(argValue(appEntryRename, "--name"), "[入口] 主");
  assert.equal(t.calls().some((c) => c[0] === "search"), false);

  // 2) 显式 bot 覆盖：路由不得改 bot
  const manual = await t.run(
    ["send", "--bot", "投研｜周会", "--new-chat", "--text", "> 内容", "--instruction", "写周会", "--title", "周会"],
    { A2ORCA_FAKE_LLM_CONTENT: JSON.stringify(researchPred), A2ORCA_STUB_CHAT_ID: "chat-manual" }
  );
  assert.equal(manual.status, 0, manual.stderr);
  entry = await t.waitOutbox((es) => es.find((e) => e.chatId === "chat-manual" && e.status === "sent"), "manual bot");
  assert.equal(entry.bot, "投研｜周会");
  assert.equal(entry.routeMeta.manualBot, true);
  assert.equal(entry.routeMeta.bot, "投研｜周会");
  const launch = launches(t.calls()).find((c) => argValue(c, "--worktree") === `path:${t.botDirs["投研｜周会"]}`);
  assert.ok(launch);

  // 3) @Bot @新会话 覆盖：token 从正文/标题去掉，routeMeta.override 保留
  const override = await t.run(
    ["send", "--text", "> 内容", "--instruction", "@投研｜研究执行 @新会话 看看这个", "--title", "覆盖"],
    { A2ORCA_FAKE_LLM_CONTENT: JSON.stringify(mainPred), A2ORCA_STUB_CHAT_ID: "chat-override" }
  );
  assert.equal(override.status, 0, override.stderr);
  entry = await t.waitOutbox((es) => es.find((e) => e.chatId === "chat-override" && e.status === "sent"), "override");
  assert.equal(entry.bot, "投研｜研究执行");
  assert.equal(entry.routeMeta.override.bot, "投研｜研究执行");
  assert.equal(entry.routeMeta.override.newChat, true);
  assert.equal(entry.body.includes("@投研｜研究执行"), false);
  assert.equal(entry.body.includes("@新会话"), false);
  const overrideLaunch = launches(t.calls()).find((c) => argValue(c, "--worktree") === `path:${t.botDirs["投研｜研究执行"]}`);
  assert.ok(overrideLaunch);
  assert.ok(promptOf(overrideLaunch).includes("指令：看看这个"));
  assert.equal(promptOf(overrideLaunch).includes("@"), false);

  // 4) A2ORCA_ROUTING=off：后台也完全跳过路由，标题按 from: subject
  const curlBefore = t.curlCalls().length;
  const searchBefore = t.calls().filter((c) => c[0] === "search").length;
  const off = await t.run(
    ["send", "--new-chat", "--from", "app:a2orca", "--text", "> 选中", "--instruction", "研究一下", "--title", "旧标题"],
    {
      A2ORCA_ROUTING: "off",
      A2ORCA_FAKE_LLM_CONTENT: JSON.stringify(researchPred),
      A2ORCA_STUB_CHAT_ID: "chat-routing-off",
    }
  );
  assert.equal(off.status, 0, off.stderr);
  assert.equal(t.curlCalls().length, curlBefore, "routing off 不应调用 LLM");
  entry = await t.waitOutbox((es) => es.find((e) => e.chatId === "chat-routing-off" && e.status === "sent"), "routing off");
  assert.equal(entry.bot, "主");
  assert.equal(entry.routeMeta, undefined);
  await waitUntil(
    () => renames(t.calls()).some((c) => argValue(c, "--session") === "chat-routing-off"),
    { label: "routing off 改名完成" }
  );
  const offRename = renames(t.calls()).find((c) => argValue(c, "--session") === "chat-routing-off");
  assert.ok(offRename);
  assert.equal(argValue(offRename, "--name"), "app:a2orca: 研究一下");
  assert.equal(t.calls().filter((c) => c[0] === "search").length, searchBefore);
});

test("看门狗：A2ORCA_SEND_WORKER 异常退出 3 时前台仍 accepted，后台标 failed + 通知一次 + 可 retry", async () => {
  const t = setup({ routing: "off" });
  const worker = path.join(t.root, "exit3-worker.js");
  fs.writeFileSync(
    worker,
    `"use strict";\nprocess.stderr.write("raw stderr SECRET_BODY_LEAK_777\\n");\nprocess.exit(3);\n`
  );
  const result = await t.run(["send", "--text", "看门狗退出三分支 SECRET_BODY_LEAK_777", "--title", "退出3"], {
    A2ORCA_SEND_WORKER: worker,
    A2ORCA_STUB_CHAT_ID: "chat-after-exit3",
  });
  assert.equal(result.status, 0, result.stderr);
  assert.ok(result.elapsedMs < 900, `前台应立即返回 accepted，实际 ${result.elapsedMs.toFixed(1)}ms`);

  const failed = await t.waitOutbox((entries) => entries.find((e) => e.status === "failed"), "看门狗标 failed");
  assert.match(failed.error, /exit 3|异常退出/);
  assert.equal(failed.interrupted, true);
  await waitUntil(() => t.notifications().length === 1, { label: "看门狗失败通知" });
  assert.equal(t.notifications().length, 1);
  const marked = await waitUntil(
    () => t.logLines().find((l) => l.event === "watchdog_failed_pending" && l.outboxId === failed.id),
    { label: "看门狗标 failed 日志" }
  );
  assert.ok(marked && marked.ok === false && marked.status === "failed" && marked.exitCode === 3);
  const lines = t.logLines();
  assert.ok(lines.some((l) => l.event === "watchdog_start" && l.outboxId === failed.id));
  assert.ok(lines.some((l) => l.event === "watchdog_child_exit" && l.outboxId === failed.id && l.exitCode === 3));
  assert.equal(t.logText().includes("SECRET_BODY_LEAK_777"), false, "worker stderr/正文不得进 send.log");
  await sleep(120);
  assert.equal(t.notifications().length, 1, "看门狗不得重复通知");

  const retry = await t.run(["retry", failed.id], { A2ORCA_STUB_CHAT_ID: "chat-retry-exit3" });
  assert.equal(retry.status, 0, retry.stderr);
  const sent = outboxMod.readEntry(t.outboxDir, failed.id);
  assert.equal(sent.status, "sent");
  assert.equal(sent.chatId, "chat-retry-exit3");
  assert.equal(launches(t.calls()).length, 1);
});

test("看门狗：worker 超时/被信号杀时标 failed + 通知一次，不重复", async () => {
  {
    const t = setup({ routing: "off" });
    const pidFile = path.join(t.root, "slow.pid");
    const worker = path.join(t.root, "slow-worker.js");
    fs.writeFileSync(
      worker,
      `"use strict";\nconst fs=require("fs");\nif(process.env.A2ORCA_TEST_PID_FILE) fs.writeFileSync(process.env.A2ORCA_TEST_PID_FILE,String(process.pid));\nAtomics.wait(new Int32Array(new SharedArrayBuffer(4)),0,0,10000);\n`
    );
    const result = await t.run(["send", "--text", "超时任务", "--title", "超时"], {
      A2ORCA_SEND_WORKER: worker,
      A2ORCA_WATCHDOG_TIMEOUT_MS: "300",
      A2ORCA_TEST_PID_FILE: pidFile,
    });
    assert.equal(result.status, 0, result.stderr);
    assert.ok(result.elapsedMs < 900, `前台应立即 accepted，实际 ${result.elapsedMs.toFixed(1)}ms`);
    const failed = await t.waitOutbox((entries) => entries.find((e) => e.status === "failed"), "看门狗超时标 failed");
    assert.match(failed.error, /超时/);
    await waitUntil(() => t.notifications().length === 1, { label: "超时通知" });
    await waitUntil(
      () => t.logLines().some((l) => l.event === "watchdog_timeout" && l.outboxId === failed.id && l.timedOut === true),
      { label: "超时日志" }
    );
    const marked = await waitUntil(
      () => t.logLines().find((l) => l.event === "watchdog_failed_pending" && l.outboxId === failed.id),
      { label: "超时标 failed 日志" }
    );
    assert.ok(marked && marked.timedOut === true && marked.error === "watchdog_timeout");
    await waitUntil(() => {
      try {
        const pid = Number(fs.readFileSync(pidFile, "utf8"));
        if (!pid) return false;
        process.kill(pid, 0);
        return false;
      } catch {
        return true;
      }
    }, { label: "超时 worker 被杀" });
    await sleep(120);
    assert.equal(t.notifications().length, 1);
  }
  {
    const t = setup({ routing: "off" });
    const worker = path.join(t.root, "sigkill-worker.js");
    fs.writeFileSync(worker, `"use strict";\nprocess.kill(process.pid, "SIGKILL");\n`);
    const result = await t.run(["send", "--text", "信号任务", "--title", "信号"], {
      A2ORCA_SEND_WORKER: worker,
    });
    assert.equal(result.status, 0, result.stderr);
    const failed = await t.waitOutbox((entries) => entries.find((e) => e.status === "failed"), "信号标 failed");
    assert.match(failed.error, /SIGKILL|信号/);
    await waitUntil(() => t.notifications().length === 1, { label: "信号通知" });
    await waitUntil(
      () => t.logLines().some((l) => l.event === "watchdog_failed_pending" && l.outboxId === failed.id && l.signal === "SIGKILL"),
      { label: "信号日志" }
    );
    await sleep(120);
    assert.equal(t.notifications().length, 1);
  }
});

test("看门狗：worker 已标 failed 不二次通知；claim_busy exit 0 不误标 failed", async () => {
  {
    const t = setup({ routing: "off" });
    const sent = await t.run(["send", "--text", "后台会失败", "--title", "失败一次"], {
      A2ORCA_STUB_FAIL: "agent launch",
      A2ORCA_STUB_FAIL_JSON: JSON.stringify({
        ok: false,
        error: { code: "invalid_argument", message: "stub failure: once" },
      }),
    });
    assert.equal(sent.status, 0, sent.stderr);
    const failed = await t.waitOutbox((entries) => entries.find((e) => e.status === "failed"), "worker 先标 failed");
    await waitUntil(() => t.notifications().length === 1, { label: "worker 失败通知" });
    await waitUntil(
      () => t.logLines().some((l) => l.event === "watchdog_child_exit" && l.outboxId === failed.id),
      { label: "看门狗观察退出" }
    );
    await sleep(150);
    assert.equal(t.notifications().length, 1, "worker 已通知，看门狗不得重复通知");
    assert.equal(outboxMod.readEntry(t.outboxDir, failed.id).status, "failed");
    assert.equal(
      t.logLines().filter((l) => l.event === "watchdog_failed_pending" && l.outboxId === failed.id).length,
      0,
      "entry 已 failed 时看门狗不应再标一次"
    );
  }
  {
    const t = setup({ routing: "off" });
    const entry = outboxMod.createEntry(t.outboxDir, {
      bot: "主",
      subject: "被占锁的 pending",
      body: "正文",
      from: "app:a2orca",
      chatMode: "entry",
      chatId: null,
    });
    const lockDir = path.join(t.env.A2ORCA_HOME, "locks", `outbox-${entry.id}.lock`);
    const { acquireDirLock } = require("../bridge/lib/config");
    const release = acquireDirLock(lockDir, { waitMs: 0, staleMs: 60000 });
    const watchdog = path.join(ROOT, "bridge", "lib", "send-watchdog.js");
    const child = spawn(process.execPath, [watchdog, entry.id, WORKER, "5000"], {
      env: t.env,
      stdio: "ignore",
    });
    const code = await new Promise((resolve, reject) => {
      child.on("error", reject);
      child.on("close", resolve);
    });
    assert.equal(code, 0);
    assert.equal(outboxMod.readEntry(t.outboxDir, entry.id).status, "pending", "claim_busy exit 0 不得误标 failed");
    assert.equal(t.notifications().length, 0);
    const lines = t.logLines();
    assert.ok(lines.some((l) => l.event === "watchdog_child_exit" && l.outboxId === entry.id && l.exitCode === 0));
    assert.equal(lines.some((l) => l.event === "watchdog_failed_pending" && l.outboxId === entry.id), false);
    assert.ok(lines.some((l) => l.event === "worker_skip" && l.outboxId === entry.id && l.reason === "claim_busy"));
    release();
  }
});

test("send-worker 顶层 fatal：require 失败也把 pending 标 failed + 通知一次 + 日志脱敏", async () => {
  const t = setup({ routing: "off" });
  const soloDir = path.join(t.root, "solo-worker");
  fs.mkdirSync(soloDir, { recursive: true });
  const worker = path.join(soloDir, "send-worker.js");
  fs.writeFileSync(worker, fs.readFileSync(WORKER, "utf8"));
  const entry = outboxMod.createEntry(t.outboxDir, {
    bot: "主",
    subject: "顶层 fatal",
    body: "SECRET_BODY_LEAK_777",
    from: "app:a2orca",
    chatMode: "entry",
    chatId: null,
  });
  const run = spawnSync(process.execPath, [worker, entry.id], { encoding: "utf8", env: t.env, timeout: 10000 });
  assert.equal(run.status, 1);
  const failed = outboxMod.readEntry(t.outboxDir, entry.id);
  assert.equal(failed.status, "failed");
  assert.match(failed.error, /启动失败/);
  assert.equal(failed.interrupted, true);
  assert.equal(t.notifications().length, 1);
  const log = t.logText();
  assert.equal(log.includes("SECRET_BODY_LEAK_777"), false);
  assert.equal(log.includes("Cannot find module"), false, "原始异常文本只应记 hash");
  const line = t.logLines().find((l) => l.event === "worker_fatal" && l.outboxId === entry.id);
  assert.ok(line && line.error === "worker_fatal" && /^[0-9a-f]{8,}$/.test(line.errorHash || ""));

  // 集成：A2ORCA_SEND_WORKER 指向会顶层失败的 worker，看门狗看到已 failed 不再二次通知。
  const t2 = setup({ routing: "off" });
  const sent = await t2.run(["send", "--text", "集成 fatal", "--title", "集成 fatal"], {
    A2ORCA_SEND_WORKER: worker,
  });
  assert.equal(sent.status, 0, sent.stderr);
  const failed2 = await t2.waitOutbox((entries) => entries.find((e) => e.status === "failed"), "集成 fatal failed");
  await waitUntil(() => t2.notifications().length === 1, { label: "集成 fatal 通知" });
  await waitUntil(
    () => t2.logLines().some((l) => l.event === "watchdog_child_exit" && l.outboxId === failed2.id),
    { label: "集成看门狗退出" }
  );
  await sleep(150);
  assert.equal(t2.notifications().length, 1, "worker fatal 已通知，看门狗不得重复");
  assert.equal(t2.outbox().length, 1);
});

test("异步 send：前台 performSend 不同步清扫陈旧 pending 或弹通知，后台 worker 照常回收", async () => {
  const t = setup({ routing: "off" });
  const old = Date.now() - outboxMod.STALE_PENDING_MS - 5000;
  const stale = outboxMod.createEntry(
    t.outboxDir,
    {
      bot: "主",
      subject: "陈旧待后台回收",
      body: "SECRET_STALE_BODY",
      from: "app:a2orca",
      chatMode: "entry",
      chatId: null,
    },
    { now: old }
  );
  // 再铺一批普通在途条目，放大「同步扫全 outbox」本会产生的成本；前台不得触碰它们。
  for (let i = 0; i < 150; i += 1) {
    outboxMod.createEntry(t.outboxDir, {
      bot: "主",
      subject: `在途 ${i}`,
      body: "在途正文",
      from: "app:a2orca",
      chatMode: "entry",
      chatId: null,
    });
  }

  const res = performSend({
    bot: "主",
    mode: "entry",
    subject: "前台立即接受",
    body: "来源：测试\n\n> 新正文",
    from: "app:a2orca",
    notify: false,
    env: { ...t.env, A2ORCA_STUB_CHAT_ID: "chat-fg-fast" },
    // 只验证前台路径：不真的拉起后台 worker，便于立刻检查陈旧条目未被同步清扫。
    spawnFn: () => ({ pid: 424242, on() {}, unref() {} }),
  });
  assert.equal(res.ok, true, res.error);
  assert.equal(res.accepted, true);
  assert.equal(res.background, true);
  assert.equal(res.status, "pending");
  assert.equal(
    outboxMod.readEntry(t.outboxDir, stale.id).status,
    "pending",
    "前台 performSend 不得同步清扫陈旧 pending"
  );
  assert.equal(t.notifications().length, 0, "前台 performSend 不得同步弹陈旧 pending 通知");
  assert.equal(
    t.logLines().some((l) => l.event === "stale_pending_failed"),
    false,
    "前台 performSend 不得写陈旧 pending 清扫日志"
  );

  // 后台 worker 启动后仍负责清扫陈旧 pending，且正常投递当前条目。
  const workerResult = runWorkerEntry(res.outboxId, {
    env: { ...t.env, A2ORCA_STUB_CHAT_ID: "chat-fg-fast" },
  });
  assert.equal(workerResult.ok, true, workerResult.error);
  const staleAfter = outboxMod.readEntry(t.outboxDir, stale.id);
  assert.equal(staleAfter.status, "failed");
  assert.match(staleAfter.error, /陈旧 pending/);
  assert.equal(t.notifications().length, 1, "后台清扫陈旧 pending 应通知一次");
  assert.equal(
    t.logLines().some((l) => l.event === "stale_pending_failed" && l.outboxId === stale.id),
    true
  );
  assert.equal(outboxMod.readEntry(t.outboxDir, res.outboxId).status, "sent");
});

test("陈旧 pending：queue/send/retry 清扫为 failed 可见可恢复，通知与日志脱敏", async () => {
  {
    const t = setup({ routing: "off" });
    const old = Date.now() - outboxMod.STALE_PENDING_MS - 5000;
    const stale = outboxMod.createEntry(
      t.outboxDir,
      {
        bot: "主",
        subject: "陈旧可见",
        body: "SECRET_BODY_LEAK_777",
        from: "app:a2orca",
        chatMode: "entry",
        chatId: null,
      },
      { now: old }
    );
    const q = await t.run(["queue"]);
    assert.equal(q.status, 0, q.stderr);
    assert.match(q.stdout, /failed/);
    const after = outboxMod.readEntry(t.outboxDir, stale.id);
    assert.equal(after.status, "failed");
    assert.match(after.error, /陈旧 pending/);
    assert.equal(after.interrupted, true);
    assert.equal(t.notifications().length, 1, "清扫陈旧 pending 应通知一次");
    const line = t.logLines().find((l) => l.event === "stale_pending_failed" && l.outboxId === stale.id);
    assert.ok(line && line.status === "failed" && line.error === "stale_pending");
    assert.equal(t.logText().includes("SECRET_BODY_LEAK_777"), false);

    const retry = await t.run(["retry", stale.id], { A2ORCA_STUB_CHAT_ID: "chat-stale-recovered" });
    assert.equal(retry.status, 0, retry.stderr);
    assert.equal(outboxMod.readEntry(t.outboxDir, stale.id).status, "sent");
    assert.equal(launches(t.calls()).length, 1);
  }
  {
    const t = setup({ routing: "off" });
    const old = Date.now() - outboxMod.STALE_PENDING_MS - 5000;
    const stale = outboxMod.createEntry(
      t.outboxDir,
      {
        bot: "主",
        subject: "陈旧被新发送清扫",
        body: "旧内容",
        from: "app:a2orca",
        chatMode: "entry",
        chatId: null,
      },
      { now: old }
    );
    // 陈旧 pending 直接用 retry <id> 接管：先清成 failed，再补跑路由/投递。
    const r = await t.run(["retry", stale.id], { A2ORCA_STUB_CHAT_ID: "chat-stale-direct" });
    assert.equal(r.status, 0, r.stderr);
    assert.equal(outboxMod.readEntry(t.outboxDir, stale.id).status, "sent");
    assert.equal(launches(t.calls()).length, 1);

    // 新 pending 不受 queue 清扫影响。
    const fresh = outboxMod.createEntry(t.outboxDir, {
      bot: "主",
      subject: "新 pending",
      body: "新内容",
      from: "app:a2orca",
      chatMode: "entry",
      chatId: null,
    });
    const q = await t.run(["queue"]);
    assert.equal(q.status, 0, q.stderr);
    assert.equal(outboxMod.readEntry(t.outboxDir, fresh.id).status, "pending");
    assert.equal(outboxMod.readEntry(t.outboxDir, fresh.id).updatedAt, fresh.updatedAt);
  }
  {
    // 新的 send 由后台 worker 触发陈旧 pending 清扫；旧条目失败通知，新条目正常送达。
    const t = setup({ routing: "off" });
    const old = Date.now() - outboxMod.STALE_PENDING_MS - 5000;
    const stale = outboxMod.createEntry(
      t.outboxDir,
      {
        bot: "主",
        subject: "旧的对列项",
        body: "旧内容",
        from: "app:a2orca",
        chatMode: "entry",
        chatId: null,
      },
      { now: old }
    );
    const sent = await t.run(["send", "--text", "新内容", "--title", "新发送"], {
      A2ORCA_STUB_CHAT_ID: "chat-new-after-stale",
    });
    assert.equal(sent.status, 0, sent.stderr);
    const newSent = await t.waitOutbox(
      (entries) => entries.find((e) => e.subject === "[入口] 新发送" && e.status === "sent"),
      "新发送完成"
    );
    assert.equal(newSent.chatId, "chat-new-after-stale");
    const staleAfter = outboxMod.readEntry(t.outboxDir, stale.id);
    assert.equal(staleAfter.status, "failed");
    assert.match(staleAfter.error, /陈旧 pending/);
    await waitUntil(() => t.notifications().length === 1, { label: "send 触发清扫通知" });
  }
});

test("后台日志脱敏：LLM reason / 正文 / 投递错误含 secret 时 send.log 不泄密且保留诊断字段", async () => {
  const t = setup({ routing: "on" });
  const secret = "SECRET_BODY_LEAK_777";
  const prediction = basePrediction({
    bot: "投研｜研究执行",
    confidence: 0.92,
    topic_label: "敏芯股份研究",
    reason: `因为用户说 ${secret}`,
  });
  const result = await t.run(
    [
      "send",
      "--new-chat",
      "--from",
      "ext:orca-select",
      "--text",
      `> 一段选中 ${secret}`,
      "--instruction",
      "研究一下敏芯股份",
      "--title",
      "敏芯股份",
    ],
    {
      A2ORCA_FAKE_LLM_CONTENT: JSON.stringify(prediction),
      A2ORCA_STUB_FAIL: "agent launch",
      A2ORCA_STUB_FAIL_MSG: `stub failure echoed ${secret}`,
    }
  );
  assert.equal(result.status, 0, result.stderr);
  const failed = await t.waitOutbox((entries) => entries.find((e) => e.status === "failed"), "后台失败落盘");
  assert.ok(failed.error.includes(secret), "模拟投递错误本身确实带 secret（outbox 诊断仍保留）");
  await waitUntil(
    () => t.logLines().some((l) => l.event === "delivery" && l.outboxId === failed.id),
    { label: "投递日志落盘" }
  );
  const rawLog = t.logText();
  assert.ok(rawLog.length > 0);
  assert.equal(rawLog.includes(secret), false, "send.log 不得包含正文/LLM reason/投递错误原文");
  assert.equal(rawLog.includes("因为用户说"), false);
  const lines = t.logLines();
  const routeLine = lines.find((l) => l.event === "route" && l.outboxId === failed.id);
  assert.ok(routeLine, "应有路由日志");
  assert.equal(routeLine.action, "new");
  assert.equal(routeLine.bot, "投研｜研究执行");
  assert.equal(routeLine.mode, "new");
  assert.equal(routeLine.reason, "llm_prediction");
  assert.equal(routeLine.confidence, 0.92);
  assert.equal(typeof routeLine.degraded, "boolean");
  assert.equal(typeof routeLine.totalMs, "number");
  const deliveryLine = lines.find((l) => l.event === "delivery" && l.outboxId === failed.id);
  assert.ok(deliveryLine, "应有投递日志");
  assert.equal(deliveryLine.ok, false);
  assert.equal(deliveryLine.status, "failed");
  assert.equal(deliveryLine.bot, "投研｜研究执行");
  assert.equal(deliveryLine.mode, "new");
  assert.equal(deliveryLine.attempts, 1);
  assert.equal(typeof deliveryLine.error, "string");
  assert.equal(/^[a-z0-9_]+$/.test(deliveryLine.error), true);
  assert.equal(/^[0-9a-f]{8,}$/.test(deliveryLine.errorHash || ""), true);
  assert.equal(Number.isInteger(deliveryLine.pid), true);
  assert.equal(routeLine.pid != null, true);
});

test("orca 缺失：processEntry 在路由前快速失败，不调用路由 LLM/检索", async () => {
  const t = setup({ routing: "on" });
  const result = await t.run(
    [
      "send",
      "--new-chat",
      "--from",
      "ext:orca-select",
      "--text",
      "> 内容",
      "--instruction",
      "研究一下敏芯股份",
      "--title",
      "敏芯股份",
    ],
    {
      A2ORCA_ASYNC: "off",
      ORCA_CLI_COMMAND: "/nonexistent/orca",
      A2ORCA_FAKE_LLM_CONTENT: JSON.stringify(basePrediction()),
      A2ORCA_FAKE_LLM_DELAY_MS: "3000",
    }
  );
  assert.equal(result.status, 2);
  assert.match(result.stderr, /orca/);
  assert.ok(result.elapsedMs < 1200, `缺失 orca 不应先等路由，实际 ${result.elapsedMs.toFixed(1)}ms`);
  assert.equal(t.curlCalls().length, 0, "缺失 orca 时不应调用路由 LLM");
  assert.equal(t.calls().length, 0);
  const [entry] = t.outbox();
  assert.equal(entry.status, "failed");
  assert.match(entry.error, /orca/);
  assert.equal(t.logLines().some((l) => l.event === "delivery" && l.outboxId === entry.id && l.error === "orca_missing"), true);
});

test("worker cwd/env：相对路径的 ORCA_CLI_COMMAND / A2ORCA_CURL 在父进程 cwd 下解析后仍可用", async () => {
  const t = setup({ routing: "off" });
  const env = {
    ...t.env,
    ORCA_CLI_COMMAND: "bin/orca",
    A2ORCA_CURL: "./fake-curl",
    A2ORCA_TOPICS_PATH: "./topics.json",
    A2ORCA_STUB_CHAT_ID: "chat-relative-env",
  };
  const child = spawn(CLI, ["send", "--text", "相对路径 env", "--title", "相对 env"], {
    cwd: t.root,
    env,
    stdio: ["ignore", "pipe", "pipe"],
  });
  let stderr = "";
  child.stderr.setEncoding("utf8").on("data", (d) => (stderr += d));
  const status = await new Promise((resolve, reject) => {
    child.on("error", reject);
    child.on("close", resolve);
  });
  assert.equal(status, 0, stderr);
  const sent = await t.waitOutbox((entries) => entries.find((e) => e.status === "sent"), "相对 env 后台完成");
  assert.equal(sent.chatId, "chat-relative-env");
  assert.equal(launches(t.calls()).length, 1);
});

function pidAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (e) {
    return Boolean(e && e.code === "EPERM");
  }
}

test("看门狗：超时按进程组清理 worker 与长寿子进程，failed 后不再写标记", async () => {
  const t = setup({ routing: "off" });
  const worker = path.join(t.root, "child-worker.js");
  const workerPidFile = path.join(t.root, "worker.pid");
  const childPidFile = path.join(t.root, "child.pid");
  const marker = path.join(t.root, "marker.txt");
  const childSource = [
    '"use strict";',
    'const fs = require("fs");',
    'process.on("SIGTERM", () => {});',
    'fs.writeFileSync(process.env.A2ORCA_TEST_CHILD_PID_FILE, String(process.pid));',
    'Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 3000);',
    'fs.writeFileSync(process.env.A2ORCA_TEST_MARKER, "marker-written");',
  ].join("\n");
  const workerSource = [
    '"use strict";',
    'const fs = require("fs");',
    'const { spawn } = require("child_process");',
    'fs.writeFileSync(process.env.A2ORCA_TEST_WORKER_PID_FILE, String(process.pid));',
    'process.on("SIGTERM", () => {});',
    `spawn(process.execPath, ["-e", ${JSON.stringify(childSource)}], { stdio: "ignore", env: process.env });`,
    'Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 12000);',
  ].join("\n");
  fs.writeFileSync(worker, workerSource);

  const started = Date.now();
  const result = await t.run(["send", "--text", "子进程超时", "--title", "子进程超时"], {
    A2ORCA_SEND_WORKER: worker,
    A2ORCA_WATCHDOG_TIMEOUT_MS: "400",
    A2ORCA_TEST_WORKER_PID_FILE: workerPidFile,
    A2ORCA_TEST_CHILD_PID_FILE: childPidFile,
    A2ORCA_TEST_MARKER: marker,
  });
  assert.equal(result.status, 0, result.stderr);
  assert.ok(result.elapsedMs < 900, `前台应立即 accepted，实际 ${result.elapsedMs.toFixed(1)}ms`);
  const failed = await t.waitOutbox((entries) => entries.find((e) => e.status === "failed"), "看门狗进程组超时标 failed");
  assert.match(failed.error, /超时/);
  const workerPid = Number(fs.readFileSync(workerPidFile, "utf8"));
  const childPid = Number(fs.readFileSync(childPidFile, "utf8"));
  assert.ok(workerPid > 0 && childPid > 0);
  assert.equal(pidAlive(workerPid), false, `worker ${workerPid} 应已被清理`);
  assert.equal(pidAlive(childPid), false, `子进程 ${childPid} 应已随进程组被清理`);
  const waitLeft = 4200 - (Date.now() - started);
  if (waitLeft > 0) await sleep(waitLeft);
  assert.equal(fs.existsSync(marker), false, "子进程若存活会在 failed 之后写标记文件，说明孤儿进程仍在投递");
  await waitUntil(() => t.logLines().some((l) => l.event === "watchdog_done" && l.outboxId === failed.id), {
    label: "看门狗完成日志",
  });
  await waitUntil(() => t.notifications().length === 1, { label: "超时通知" });
  await sleep(120);
  assert.equal(t.notifications().length, 1);
});

test("投递成功后慢/失败改名不标 failed、不通知、不触发二次重试", async () => {
  {
    const t = setup({ routing: "off" });
    const result = await t.run(["send", "--new-chat", "--text", "慢改名", "--title", "慢改名"], {
      A2ORCA_STUB_CHAT_ID: "chat-slow-rename",
      A2ORCA_STUB_RENAME_SLEEP_MS: "6000",
      A2ORCA_WATCHDOG_TIMEOUT_MS: "2000",
    });
    assert.equal(result.status, 0, result.stderr);
    const sent = await t.waitOutbox(
      (entries) => entries.find((e) => e.chatId === "chat-slow-rename" && e.status === "sent"),
      "慢改名先落 sent"
    );
    assert.equal(sent.status, "sent");
    assert.equal(sent.error, undefined);
    await waitUntil(
      () => t.logLines().some((l) => l.event === "watchdog_done" && l.outboxId === sent.id),
      { label: "看门狗处理慢改名", timeout: 8000 }
    );
    const after = outboxMod.readEntry(t.outboxDir, sent.id);
    assert.equal(after.status, "sent", "慢改名超时后仍必须是 sent");
    assert.equal(after.error, undefined);
    assert.equal(t.notifications().length, 0, "已 sent 不得发失败通知");
    assert.equal(t.logLines().some((l) => l.event === "watchdog_failed_pending" && l.outboxId === sent.id), false);
    assert.equal(launches(t.calls()).length, 1);
    const retry = await t.run(["retry"], { A2ORCA_STUB_CHAT_ID: "chat-should-not-send" });
    assert.equal(retry.status, 0, retry.stderr);
    assert.equal(launches(t.calls()).length, 1, "sent 条目不得被 retry 重发");
    assert.equal(t.outbox().length, 1);
  }
  {
    const t = setup({ routing: "off" });
    const result = await t.run(["send", "--new-chat", "--text", "改名失败", "--title", "改名失败"], {
      A2ORCA_STUB_CHAT_ID: "chat-failed-rename",
      A2ORCA_STUB_RENAME_FAIL: "1",
    });
    assert.equal(result.status, 0, result.stderr);
    const sent = await t.waitOutbox(
      (entries) => entries.find((e) => e.chatId === "chat-failed-rename" && e.status === "sent"),
      "失败改名仍落 sent"
    );
    await sleep(150);
    const after = outboxMod.readEntry(t.outboxDir, sent.id);
    assert.equal(after.status, "sent");
    assert.equal(after.error, undefined);
    assert.equal(t.notifications().length, 0);
    assert.equal(t.logLines().some((l) => l.event === "watchdog_failed_pending" && l.outboxId === sent.id), false);
    assert.equal(launches(t.calls()).length, 1);
    assert.equal(renames(t.calls()).length, 1);
  }
});

test("sweep 子命令：只清扫陈旧 pending 为 failed，新 pending 不动，不调用 orca", async () => {
  const t = setup({ routing: "off" });
  const old = Date.now() - outboxMod.STALE_PENDING_MS - 5000;
  const stale = outboxMod.createEntry(
    t.outboxDir,
    {
      bot: "主",
      subject: "陈旧 sweep",
      body: "SECRET_BODY_LEAK_777",
      from: "app:a2orca",
      chatMode: "entry",
      chatId: null,
    },
    { now: old }
  );
  const fresh = outboxMod.createEntry(t.outboxDir, {
    bot: "主",
    subject: "新 pending",
    body: "新内容",
    from: "app:a2orca",
    chatMode: "entry",
    chatId: null,
  });
  const callsBefore = t.calls().length;
  const res = await t.run(["sweep"]);
  assert.equal(res.status, 0, res.stderr);
  assert.match(res.stdout, /已清扫 1 条/);
  const staleAfter = outboxMod.readEntry(t.outboxDir, stale.id);
  assert.equal(staleAfter.status, "failed");
  assert.match(staleAfter.error, /陈旧 pending/);
  assert.equal(staleAfter.interrupted, true);
  const freshAfter = outboxMod.readEntry(t.outboxDir, fresh.id);
  assert.equal(freshAfter.status, "pending");
  assert.equal(freshAfter.updatedAt, fresh.updatedAt);
  assert.equal(t.calls().length, callsBefore, "sweep 不应调用 orca");
  assert.equal(t.notifications().length, 1, "陈旧 pending 应通知一次");
  assert.equal(t.logText().includes("SECRET_BODY_LEAK_777"), false);
  const again = await t.run(["sweep"]);
  assert.equal(again.status, 0, again.stderr);
  assert.match(again.stdout, /已清扫 0 条/);
  assert.equal(t.notifications().length, 1);
});

test("retry：failed 条目被 claim 锁占住时返回非 0，不谎报已重发", async () => {
  const t = setup({ routing: "off" });
  const entry = outboxMod.createEntry(t.outboxDir, {
    bot: "主",
    subject: "被占锁的 failed",
    body: "正文",
    from: "app:a2orca",
    chatMode: "entry",
    chatId: null,
  });
  outboxMod.updateEntry(t.outboxDir, entry.id, { status: "failed", error: "boom", attempts: 1 });
  const { acquireDirLock } = require("../bridge/lib/config");
  const lockDir = path.join(t.env.A2ORCA_HOME, "locks", `outbox-${entry.id}.lock`);
  const release = acquireDirLock(lockDir, { waitMs: 0, staleMs: 60000 });
  const res = await t.run(["retry", entry.id]);
  assert.equal(res.status, 1, res.stderr);
  assert.match(res.stdout, /正在处理中/);
  assert.equal(launches(t.calls()).length, 0);
  assert.equal(outboxMod.readEntry(t.outboxDir, entry.id).status, "failed");
  assert.equal(t.notifications().length, 0);
  release();
});

test("恢复层：缺失 owner 文件的 claim 锁仅在超过 worker 最长处理时长后可回收", () => {
  const t = setup({ routing: "off" });
  const { failPendingEntry, outboxClaimLockPath, WORKER_MAX_PROCESSING_MS } = require("../bridge/lib/send-recovery");
  const oldEntry = outboxMod.createEntry(t.outboxDir, {
    bot: "主",
    subject: "无 owner 旧锁",
    body: "正文",
    from: "app:a2orca",
    chatMode: "entry",
    chatId: null,
  });
  const oldLock = outboxClaimLockPath(t.env, oldEntry.id);
  fs.mkdirSync(oldLock, { recursive: true });
  const oldTime = new Date(Date.now() - WORKER_MAX_PROCESSING_MS - 5000);
  fs.utimesSync(oldLock, oldTime, oldTime);
  const res = failPendingEntry({
    env: t.env,
    entryId: oldEntry.id,
    deadOwnerPid: 999999,
    notify: false,
    errorCode: "watchdog_timeout",
    event: "watchdog_failed_pending",
  });
  assert.equal(res.ok, true);
  assert.equal(res.changed, true);
  assert.equal(outboxMod.readEntry(t.outboxDir, oldEntry.id).status, "failed");
  assert.equal(fs.existsSync(oldLock), false);

  const freshEntry = outboxMod.createEntry(t.outboxDir, {
    bot: "主",
    subject: "无 owner 新锁",
    body: "正文",
    from: "app:a2orca",
    chatMode: "entry",
    chatId: null,
  });
  const freshLock = outboxClaimLockPath(t.env, freshEntry.id);
  fs.mkdirSync(freshLock, { recursive: true });
  const res2 = failPendingEntry({
    env: t.env,
    entryId: freshEntry.id,
    deadOwnerPid: 999999,
    notify: false,
    errorCode: "watchdog_timeout",
    event: "watchdog_failed_pending",
  });
  assert.equal(res2.ok, true);
  assert.equal(res2.changed, false);
  assert.equal(res2.reason, "claim_busy");
  assert.equal(outboxMod.readEntry(t.outboxDir, freshEntry.id).status, "pending");
  assert.equal(fs.existsSync(freshLock), true);
  fs.rmSync(freshLock, { recursive: true, force: true });
});

test("看门狗：自定义 worker exit 0 却仍留 pending 时兜底标 failed + 通知一次", async () => {
  const t = setup({ routing: "off" });
  const worker = path.join(t.root, "exit0-pending-worker.js");
  fs.writeFileSync(worker, "\"use strict\";\nprocess.exit(0);\n");
  const result = await t.run(["send", "--text", "exit0 但未处理", "--title", "exit0 pending"], {
    A2ORCA_SEND_WORKER: worker,
  });
  assert.equal(result.status, 0, result.stderr);
  const failed = await t.waitOutbox((entries) => entries.find((e) => e.status === "failed"), "exit0 pending 兜底 failed");
  assert.match(failed.error, /仍是 pending/);
  await waitUntil(() => t.notifications().length === 1, { label: "exit0 pending 通知" });
  const retry = await t.run(["retry", failed.id], { A2ORCA_STUB_CHAT_ID: "chat-retry-after-exit0" });
  assert.equal(retry.status, 0, retry.stderr);
  assert.equal(outboxMod.readEntry(t.outboxDir, failed.id).status, "sent");
  assert.equal(launches(t.calls()).length, 1);
});
