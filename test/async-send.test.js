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
const { performSend } = require("../bridge/lib/send");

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
  const failedLog = t.logLines().find((l) => l.event === "delivery" && l.outboxId === failed.id);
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
    assert.equal(busyRetry.status, 0, busyRetry.stderr);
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
  const offRename = renames(t.calls()).find((c) => argValue(c, "--session") === "chat-routing-off");
  assert.ok(offRename);
  assert.equal(argValue(offRename, "--name"), "app:a2orca: 研究一下");
  assert.equal(t.calls().filter((c) => c[0] === "search").length, searchBefore);
});
