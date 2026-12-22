"use strict";

// 工单 352 回归：旧扩展/旧配置仍传不存在的 Bot 名（例如「主」）时，桥必须校验当前可用名录，
// 回退到解析出的默认 Bot 并在 routeMeta / send.log 留痕，绝不投递到不存在的 Bot。
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawnSync } = require("node:child_process");

const { writeStubOrca, writeOsascriptStub, writeFakeBot } = require("./helpers/stub-orca");
const { composeBody } = require("../bridge/lib/compose");
const botProfiles = require("../bridge/lib/bot-profiles");
const router = require("../bridge/lib/router");
const outboxMod = require("../bridge/lib/outbox");
const core = require("../extension/core.js");

const CLI = path.join(__dirname, "..", "bridge", "a2orca");
const HOST = path.join(__dirname, "..", "native", "host.js");

function setup({
  bots = ["A2ORCA", "Eggbot", "投研｜研究执行"],
  config = { targetBot: "主", entryChats: { 主: "chat-stale-entry" } },
  routing = "on",
} = {}) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "a2orca-bot-fallback-"));
  const bin = path.join(root, "bin");
  const orca = writeStubOrca(bin);
  writeOsascriptStub(bin);
  const userHome = path.join(root, "user-home");
  const botDirs = {};
  bots.forEach((name, i) => {
    botDirs[name] = writeFakeBot(userHome, {
      name,
      dir: `bot-${String(i).padStart(2, "0")}`,
      agent: "pi",
    });
  });
  const home = path.join(root, "home");
  fs.mkdirSync(home, { recursive: true });
  if (config) fs.writeFileSync(path.join(home, "config.json"), JSON.stringify(config, null, 2));

  const fakeCurl = path.join(root, "fake-curl");
  fs.writeFileSync(
    fakeCurl,
    `#!${process.execPath}
"use strict";
const fs = require("fs");
fs.readFileSync(0, "utf8");
const content = process.env.A2ORCA_FAKE_LLM_CONTENT || "{}";
process.stdout.write(JSON.stringify({ choices: [{ message: { content } }] }));
`
  );
  fs.chmodSync(fakeCurl, 0o755);

  const env = {
    ...process.env,
    HOME: userHome,
    PATH: `${bin}:${process.env.PATH || ""}`,
    A2ORCA_HOME: home,
    ORCA_CLI_COMMAND: orca,
    A2ORCA_ARGV_LOG: path.join(root, "argv.log"),
    A2ORCA_NOTIFY_LOG: path.join(root, "notify.log"),
    A2ORCA_CURL: fakeCurl,
    A2ORCA_ASYNC: "off",
    A2ORCA_PROPOSAL_SPAWN: "0",
    A2ORCA_STUB_SEARCH: JSON.stringify({ ok: true, result: { hits: [] } }),
  };
  delete env.A2ORCA_ROUTING;
  delete env.ORCA_AGENT_SESSION_ID;
  delete env.ORCA_TERMINAL_HANDLE;
  if (routing === "on") env.A2ORCA_ROUTING = "on";
  if (routing === "off") env.A2ORCA_ROUTING = "off";

  const outboxDir = path.join(home, "outbox");
  const run = (args, extraEnv = {}) =>
    spawnSync(CLI, args, {
      encoding: "utf8",
      env: { ...env, ...extraEnv },
      timeout: 30000,
    });
  const calls = () => {
    try {
      return fs
        .readFileSync(env.A2ORCA_ARGV_LOG, "utf8")
        .split("\n")
        .filter(Boolean)
        .map((l) => JSON.parse(l));
    } catch {
      return [];
    }
  };
  const outbox = () => {
    try {
      return fs
        .readdirSync(outboxDir)
        .filter((f) => f.endsWith(".json"))
        .map((f) => JSON.parse(fs.readFileSync(path.join(outboxDir, f), "utf8")));
    } catch {
      return [];
    }
  };
  const logLines = () => {
    try {
      return fs
        .readFileSync(path.join(home, "logs", "send.log"), "utf8")
        .split("\n")
        .filter(Boolean)
        .map((l) => JSON.parse(l));
    } catch {
      return [];
    }
  };
  return { root, bin, env, home, userHome, outboxDir, botDirs, orca, run, calls, outbox, logLines };
}

function argValue(argv, flag) {
  const i = argv.indexOf(flag);
  return i < 0 ? undefined : argv[i + 1];
}

function launches(calls) {
  return calls.filter((c) => c[0] === "agent" && c[1] === "launch");
}

function runHost(payload, env) {
  const body = Buffer.from(JSON.stringify(payload), "utf8");
  const frame = Buffer.alloc(4);
  frame.writeUInt32LE(body.length, 0);
  const result = spawnSync(process.execPath, [HOST], {
    input: Buffer.concat([frame, body]),
    env,
    timeout: 30000,
  });
  const len = result.stdout.length >= 4 ? result.stdout.readUInt32LE(0) : 0;
  const response = len ? JSON.parse(result.stdout.subarray(4, 4 + len).toString("utf8")) : null;
  return { ...result, response };
}

const basePrediction = (overrides = {}) => ({
  bot: "A2ORCA",
  confidence: 0.9,
  is_trade_order: false,
  topic_label: "Artificial Analysis供应商追踪",
  search_keywords: ["Artificial Analysis", "FireworksAI"],
  reuse_chat_id: null,
  reuse_confidence: 0,
  new_bot_signal: "none",
  proposed_bot_name: null,
  reason: "test prediction",
  ...overrides,
});

test("router：不存在的 Bot 名回退到默认 Bot 并写 routeMeta.botFallback（含 routing off）", () => {
  const t = setup();
  const profiles = botProfiles.loadBotProfiles({ env: t.env });
  assert.deepEqual(profiles.map((p) => p.name).sort(), ["A2ORCA", "Eggbot", "投研｜研究执行"].sort());

  const body = composeBody({ title: "杂务", text: "> 选中", instruction: "随便聊聊" });
  const route = router.resolveRoute({
    bot: "主",
    mode: "entry",
    subject: "杂务",
    body,
    from: "ext:orca-select",
    env: t.env,
    now: Date.parse("2026-12-22T02:29:01Z"),
    deps: {
      predict: () => basePrediction(),
      search: () => ({ hits: [] }),
      ocr: () => "",
    },
  });
  assert.equal(route.skipped, false);
  assert.equal(route.bot, "A2ORCA");
  assert.equal(route.routeMeta.bot, "A2ORCA");
  assert.equal(route.routeMeta.mainBot, "A2ORCA");
  assert.equal(route.routeMeta.manualBot, false);
  assert.deepEqual(route.routeMeta.botFallback, {
    requested: "主",
    resolved: "A2ORCA",
    reason: "unknown_bot_fallback",
  });

  // 未知手动 Bot 与 routing off 同样回退，不保留不存在的目标。
  const off = router.resolveRoute({
    bot: "已删除Bot",
    mode: "entry",
    subject: "旧标题",
    body,
    from: "ext:orca-select",
    env: { ...t.env, A2ORCA_ROUTING: "off" },
  });
  assert.equal(off.bot, "A2ORCA");
  assert.equal(off.routeMeta.action, "off");
  assert.deepEqual(off.routeMeta.botFallback, {
    requested: "已删除Bot",
    resolved: "A2ORCA",
    reason: "unknown_bot_fallback",
  });
});

test("router：指令开头 @未知用户名、引用选中内容含 @username 都不报错且按默认 Bot 路由", () => {
  const t = setup();
  const profiles = botProfiles.loadBotProfiles({ env: t.env });
  assert.deepEqual(router.parseOverrides("@未知用户名 帮我看一下", profiles), {
    instruction: "@未知用户名 帮我看一下",
    bot: null,
    newChat: false,
    tokens: [],
  });

  const selected =
    "> The best provider for DeepSeek v4.1 Flash 1214 is easily @FireworksAI_HQ\n" +
    "> Number 1 on pretty much every single Artificial Analysis metric";
  const instruction = "@未知用户名 这也是在 artificial analysis 上面可以追踪供应商的质量吗";
  const body = composeBody({ title: "X 策展回流", text: selected, instruction });
  const route = router.resolveRoute({
    bot: "主",
    mode: "entry",
    subject: "X 策展回流",
    body,
    from: "ext:orca-select",
    env: t.env,
    now: Date.parse("2026-12-22T02:29:01Z"),
    deps: {
      predict: () => basePrediction(),
      search: () => ({ hits: [] }),
      ocr: () => "",
    },
  });
  assert.equal(route.routeMeta.override, null);
  assert.equal(route.bot, "A2ORCA");
  assert.equal(route.routeMeta.predictedBot, "A2ORCA");
  assert.ok(route.body.includes("@FireworksAI_HQ"));
  assert.ok(route.body.includes("@未知用户名"));
});

test("CLI 集成：旧扩展形状 bot=主 + 文本含 @FireworksAI_HQ 成功发到默认 Bot 并留痕", () => {
  const t = setup();
  const selected =
    "> The best provider for DeepSeek v4.1 Flash 1214 is easily @FireworksAI_HQ\n" +
    "> 对于 DeepSeek v4.1 Flash 1214 来说，最出色的服务提供商当属@FireworksAI_HQ。";
  const r = t.run(
    [
      "send",
      "--from",
      "ext:orca-select",
      "--text",
      selected,
      "--instruction",
      "@未知用户名 这也是在artificial analysis上面可以追踪供应商的质量吗",
      "--title",
      "X 策展回流",
    ],
    { A2ORCA_FAKE_LLM_CONTENT: JSON.stringify(basePrediction()) }
  );
  assert.equal(r.status, 0, r.stderr);
  assert.equal(r.stderr, "");
  const launch = launches(t.calls())[0];
  assert.ok(launch);
  assert.equal(argValue(launch, "--worktree"), `path:${t.botDirs.A2ORCA}`);
  const prompt = argValue(launch, "--prompt");
  assert.ok(prompt.includes("@FireworksAI_HQ"));
  assert.ok(prompt.includes("@未知用户名"));

  const [entry] = t.outbox();
  assert.equal(entry.status, "sent");
  assert.equal(entry.bot, "A2ORCA");
  assert.equal(entry.requestedBot, "主");
  assert.deepEqual(entry.botFallback, {
    requested: "主",
    resolved: "A2ORCA",
    reason: "unknown_bot_fallback",
  });
  assert.equal(entry.routeMeta.bot, "A2ORCA");
  assert.equal(entry.routeMeta.manualBot, false);
  assert.equal(entry.routeMeta.override, null);
  assert.deepEqual(entry.routeMeta.botFallback, {
    requested: "主",
    resolved: "A2ORCA",
    reason: "unknown_bot_fallback",
  });

  const lines = t.logLines();
  const routeLine = lines.find((l) => l.event === "route" && l.outboxId === entry.id);
  assert.ok(routeLine);
  assert.equal(routeLine.bot, "A2ORCA");
  assert.equal(routeLine.requestedBot, "主");
  assert.equal(routeLine.botFallback, true);
  const deliveryLine = lines.find((l) => l.event === "delivery" && l.outboxId === entry.id);
  assert.ok(deliveryLine);
  assert.equal(deliveryLine.ok, true);
  assert.equal(deliveryLine.bot, "A2ORCA");
  assert.equal(deliveryLine.requestedBot, "主");
  assert.equal(deliveryLine.botFallback, true);
});

test("native host：v0.1.2 旧请求（无 type、bot=主）在 routing off 下也回退默认 Bot 成功投递", () => {
  const t = setup({ routing: "off" });
  const legacyBody = composeBody({
    title: "旧扩展",
    text: "> 选中内容 @FireworksAI_HQ",
    instruction: "总结一下",
  });
  const hostEnv = { ...t.env, A2ORCA_ASYNC: "off" };
  const res = runHost(
    { subject: "[入口] 旧扩展", body: legacyBody, bot: "主" },
    hostEnv
  );
  assert.equal(res.status, 0, String(res.stderr || ""));
  assert.equal(res.response && res.response.ok, true);

  const launch = launches(t.calls())[0];
  assert.ok(launch);
  assert.equal(argValue(launch, "--worktree"), `path:${t.botDirs.A2ORCA}`);
  const [entry] = t.outbox();
  assert.equal(entry.status, "sent");
  assert.equal(entry.bot, "A2ORCA");
  assert.equal(entry.requestedBot, "主");
  assert.equal(entry.routeMeta, undefined);
  const routeLine = t.logLines().find((l) => l.event === "route" && l.outboxId === entry.id);
  assert.ok(routeLine);
  assert.equal(routeLine.bot, "A2ORCA");
  assert.equal(routeLine.requestedBot, "主");
  assert.equal(routeLine.botFallback, true);
});

test("新扩展 0.2：reconcile 清掉旧 Bot 后以空 bot 请求，新桥按默认 Bot 正常发送", () => {
  const reconciled = core.reconcileBotSelection({
    bots: ["A2ORCA", "Eggbot"],
    currentBot: "主",
  });
  assert.equal(reconciled.currentBot, "");
  assert.equal(reconciled.clearStoredBot, true);
  const req = core.buildSendRequest({
    bot: reconciled.currentBot,
    mode: "entry",
    text: "选中内容 @FireworksAI_HQ",
    title: "新扩展",
    sourceApp: "Chrome",
    instruction: "看看",
  });
  assert.equal(req.type, "ask");
  assert.equal(req.bot, "");

  const t = setup({ config: { targetBot: "", entryChats: {} }, routing: "off" });
  const res = runHost(req, t.env);
  assert.equal(res.status, 0, String(res.stderr || ""));
  assert.equal(res.response && res.response.ok, true);

  const launch = launches(t.calls())[0];
  assert.ok(launch);
  assert.equal(argValue(launch, "--worktree"), `path:${t.botDirs.A2ORCA}`);
  const [entry] = t.outbox();
  assert.equal(entry.status, "sent");
  assert.equal(entry.bot, "A2ORCA");
  assert.equal(entry.requestedBot, undefined);
  assert.equal(entry.botFallback, undefined);
});

test("retry：旧失败条目 bot=主 经新桥回退默认 Bot 并更新 routeMeta / 日志", () => {
  const t = setup({ routing: "off", config: { targetBot: "主", entryChats: {} } });
  const seeded = outboxMod.createEntry(t.outboxDir, {
    bot: "主",
    subject: "[入口] 旧失败条目",
    body: "来源：旧失败条目\n\n> 选中内容\n\n指令：看看",
    from: "ext:orca-select",
    chatMode: "entry",
    chatId: null,
    routeMeta: {
      mode: "auto",
      action: "new",
      deliveryAction: "new",
      bot: "主",
      mainBot: "A2ORCA",
      predictedBot: "A2ORCA",
      manualBot: true,
      manualBotName: "主",
      override: null,
    },
  });
  outboxMod.updateEntry(t.outboxDir, seeded.id, {
    status: "failed",
    error: "找不到 bot：主（/Users/example/.orca/bots 下没有 name 匹配的 bot.json）",
    attempts: 1,
  });

  const r = t.run(["retry", seeded.id]);
  assert.equal(r.status, 0, r.stderr);
  const latest = outboxMod.readEntry(t.outboxDir, seeded.id);
  assert.equal(latest.status, "sent");
  assert.equal(latest.bot, "A2ORCA");
  assert.equal(latest.requestedBot, "主");
  assert.deepEqual(latest.botFallback, {
    requested: "主",
    resolved: "A2ORCA",
    reason: "unknown_bot_fallback",
  });
  assert.equal(latest.routeMeta.bot, "A2ORCA");
  assert.deepEqual(latest.routeMeta.botFallback, {
    requested: "主",
    resolved: "A2ORCA",
    reason: "unknown_bot_fallback",
  });
  const launch = launches(t.calls())[0];
  assert.ok(launch);
  assert.equal(argValue(launch, "--worktree"), `path:${t.botDirs.A2ORCA}`);
  const retryLine = t.logLines().find((l) => l.event === "retry_delivery" && l.outboxId === seeded.id);
  assert.ok(retryLine);
  assert.equal(retryLine.bot, "A2ORCA");
  assert.equal(retryLine.requestedBot, "主");
  assert.equal(retryLine.botFallback, true);
});

test("零 Bot 发送失败日志记 no_bot 且带 requestedBot/botFallback；补建 A2ORCA 后 retry 同步更新顶层 botFallback", () => {
  const t = setup({
    bots: [],
    routing: "off",
    config: { targetBot: "主", entryChats: {} },
  });
  const r = t.run(["send", "--bot", "主", "--text", "hi"]);
  assert.equal(r.status, 2);
  const [failed] = t.outbox();
  assert.equal(failed.status, "failed");
  assert.equal(failed.bot, "");
  assert.equal(failed.requestedBot, "主");
  assert.deepEqual(failed.botFallback, {
    requested: "主",
    resolved: "",
    reason: "no_available_bot",
  });
  const deliveryLine = t.logLines().find(
    (l) => l.event === "delivery" && l.outboxId === failed.id
  );
  assert.ok(deliveryLine);
  assert.equal(deliveryLine.error, "no_bot");
  assert.equal(deliveryLine.requestedBot, "主");
  assert.equal(deliveryLine.botFallback, true);

  const a2orcaDir = writeFakeBot(t.userHome, { name: "A2ORCA", dir: "bot-a2orca", agent: "pi" });
  const retry = t.run(["retry", failed.id]);
  assert.equal(retry.status, 0, retry.stderr);
  const latest = outboxMod.readEntry(t.outboxDir, failed.id);
  assert.equal(latest.status, "sent");
  assert.equal(latest.bot, "A2ORCA");
  assert.equal(latest.requestedBot, "主");
  assert.deepEqual(latest.botFallback, {
    requested: "主",
    resolved: "A2ORCA",
    reason: "unknown_bot_fallback",
  });
  const launch = launches(t.calls())[0];
  assert.ok(launch);
  assert.equal(argValue(launch, "--worktree"), `path:${a2orcaDir}`);
  const retryLine = t.logLines().find(
    (l) => l.event === "retry_delivery" && l.outboxId === failed.id
  );
  assert.ok(retryLine);
  assert.equal(retryLine.ok, true);
  assert.equal(retryLine.bot, "A2ORCA");
  assert.equal(retryLine.requestedBot, "主");
  assert.equal(retryLine.botFallback, true);
});
