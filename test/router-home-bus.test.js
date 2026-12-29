"use strict";

// 方案 B（A2Orca 路由修复 + 故障总线 + 三层入口分流）验收回归。
// 覆盖：高置信专职 Bot / 低置信与 llm_error 落 Home 普通会话 / 显式 @总管 /
// 连续 3 次 llm_error 触发一次 bot-incident / Home folder workspace 按 path 动态解析。

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawnSync, spawn } = require("node:child_process");

const { writeStubOrca, writeOsascriptStub, writeFakeBot } = require("./helpers/stub-orca");
const { writeHomeFolderWorkspace } = require("./helpers/orca-profile");
const { composeBody } = require("../bridge/lib/compose");
const router = require("../bridge/lib/router");

const CLI = path.join(__dirname, "..", "bridge", "a2orca");

function tmpRoot(prefix = "a2orca-home-bus-") {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

function setupBots(names = ["总管", "Eggbot", "投研｜研究执行", "备考｜HKSI"], { homeId } = {}) {
  const root = tmpRoot();
  const userHome = path.join(root, "user-home");
  const dirs = {};
  names.forEach((name, i) => {
    const dir = name === "总管" ? "bot" : `bot-${String(i).padStart(2, "0")}`;
    dirs[name] = writeFakeBot(userHome, { name, dir, agent: "pi" });
  });
  const home = writeHomeFolderWorkspace(
    userHome,
    homeId ? { id: homeId } : {}
  );
  const a2orcaHome = path.join(root, "home");
  fs.mkdirSync(a2orcaHome, { recursive: true });
  fs.writeFileSync(
    path.join(a2orcaHome, "config.json"),
    JSON.stringify({ targetBot: "总管", entryChats: {} }, null, 2)
  );
  const env = {
    ...process.env,
    HOME: userHome,
    A2ORCA_HOME: a2orcaHome,
    A2ORCA_PROPOSAL_SPAWN: "0",
    A2ORCA_ROUTING: "on",
    PATH: process.env.PATH || "",
  };
  delete env.A2ORCA_ROUTING;
  env.A2ORCA_ROUTING = "on";
  return { root, userHome, home, a2orcaHome, env, dirs };
}

function basePrediction(overrides = {}) {
  return {
    bot: "投研｜研究执行",
    confidence: 0.9,
    is_trade_order: false,
    topic_label: "敏芯股份研究",
    search_keywords: ["敏芯股份", "MEMS"],
    reuse_chat_id: null,
    reuse_confidence: 0,
    new_bot_signal: "none",
    proposed_bot_name: null,
    reason: "test prediction",
    ...overrides,
  };
}

function routeOnce(ctx, opts = {}) {
  const {
    instruction = "研究一下敏芯股份",
    selected = "",
    subject = "敏芯股份",
    image = "",
    bot = "总管",
    mode = "new",
    prediction = basePrediction(),
    now = Date.parse("2026-12-29T04:00:00Z"),
    search = () => ({ hits: [] }),
    ocrFn = () => "",
    env = ctx.env,
    from = "app:a2orca",
  } = opts;
  const composed = composeBody({
    title: subject,
    text: selected,
    instruction,
    images: image ? [image] : [],
  });
  const route = router.resolveRoute({
    bot,
    mode,
    subject,
    body: composed,
    from,
    env,
    now,
    deps: {
      predict: typeof prediction === "function" ? prediction : () => {
        if (prediction instanceof Error) throw prediction;
        return prediction;
      },
      search,
      ocr: ocrFn,
    },
  });
  return { route, body: composed };
}

function writeIncidentStub(dir, { sleepMs = 0, name = "bot-incident" } = {}) {
  const file = path.join(dir, name);
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(
    file,
    `#!${process.execPath}
const fs = require("fs");
${sleepMs > 0 ? `Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ${sleepMs});` : ""}
if (process.env.A2ORCA_INCIDENT_LOG) fs.appendFileSync(process.env.A2ORCA_INCIDENT_LOG, JSON.stringify(process.argv.slice(2)) + "\\n");
process.stdout.write(JSON.stringify({ ok: true, id: "inc-test" }) + "\\n");
`
  );
  fs.chmodSync(file, 0o755);
  return file;
}

// 首次调用按 firstMode 模拟超时或非零失败，第二次起快速成功；记录每次调用的 argv。
function writeFlakyIncidentStub(
  dir,
  { name = "bot-incident-flaky", firstMode = "sleep", sleepMs = 1500, exitCode = 2 } = {}
) {
  const file = path.join(dir, name);
  const counter = path.join(dir, `${name}.count`);
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(
    file,
    `#!${process.execPath}
const fs = require("fs");
const counter = ${JSON.stringify(counter)};
let n = 0;
try { n = Number(fs.readFileSync(counter, "utf8")) || 0; } catch {}
fs.writeFileSync(counter, String(n + 1));
if (process.env.A2ORCA_INCIDENT_LOG) {
  fs.appendFileSync(process.env.A2ORCA_INCIDENT_LOG, JSON.stringify({ n, argv: process.argv.slice(2) }) + "\\n");
}
if (n === 0) {
  const mode = ${JSON.stringify(firstMode)};
  if (mode === "sleep") {
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ${sleepMs});
  } else if (mode === "exit") {
    process.stderr.write("stub incident failure\\n");
    process.exit(${exitCode});
  }
}
process.stdout.write(JSON.stringify({ ok: true, id: "inc-retry" }) + "\\n");
`
  );
  fs.chmodSync(file, 0o755);
  return { file, counter };
}

const argValue = (argv, flag) => {
  const i = argv.indexOf(flag);
  return i < 0 ? undefined : argv[i + 1];
};

// ---------------------------------------------------------------------------
// 1. 模型链配置与错误分类
// ---------------------------------------------------------------------------
test("router 模型链：默认不再含已停用的 opendesign，env 覆盖 > config.json.routerModels > 默认", () => {
  const ctx = setupBots();
  assert.equal(Array.isArray(router.MODEL_CHAIN), true);
  assert.ok(router.MODEL_CHAIN.length >= 2);
  assert.equal(router.MODEL_CHAIN.some((m) => /^opendesign\//.test(m)), false, "opendesign 已在 Magpie 关闭");
  const chain = router.resolveModelChain({ A2ORCA_ROUTER_MODELS: " vendor/model-a , vendor/model-b " });
  assert.deepEqual(chain, ["vendor/model-a", "vendor/model-b"]);
  // 非法字符过滤，避免环境变量把 prompt/参数塞进 model 字段。
  assert.deepEqual(router.resolveModelChain({ A2ORCA_ROUTER_MODELS: "bad model;rm,ok/model" }), ["ok/model"]);
  assert.deepEqual(router.resolveModelChain({}), router.MODEL_CHAIN);

  // config.json 的 routerModels 入口（数组），支持字符串逗号分隔；空/无效回退默认链。
  const configPath = path.join(ctx.a2orcaHome, "config.json");
  const writeCfg = (routerModels) =>
    fs.writeFileSync(
      configPath,
      JSON.stringify({ targetBot: "总管", entryChats: {}, routerModels }, null, 2)
    );
  writeCfg(["config/model-a", "config/model-b"]);
  assert.deepEqual(router.resolveModelChain(ctx.env), ["config/model-a", "config/model-b"]);
  // env 覆盖优先级高于 config。
  assert.deepEqual(
    router.resolveModelChain({ ...ctx.env, A2ORCA_ROUTER_MODELS: "env/model" }),
    ["env/model"]
  );
  writeCfg("config/model-c, bad model");
  assert.deepEqual(router.resolveModelChain(ctx.env), ["config/model-c"]);
  writeCfg([]);
  assert.deepEqual(router.resolveModelChain(ctx.env), router.MODEL_CHAIN);
  writeCfg(["bad model", ""]);
  assert.deepEqual(router.resolveModelChain(ctx.env), router.MODEL_CHAIN);
  // loadConfig 保留 routerModels 字段。
  writeCfg(["config/model-a"]);
  const { loadConfig } = require("../bridge/lib/config");
  assert.deepEqual(loadConfig({ env: ctx.env }).routerModels, ["config/model-a"]);

  // callRouterLLM 真实读取 config.json.routerModels，并让 env 覆盖优先。
  writeCfg(["config/model-config"]);
  const seen = [];
  const curlRunner = (args, opts) => {
    seen.push(JSON.parse(opts.input).model);
    return {
      status: 0,
      stdout: JSON.stringify({ choices: [{ message: { content: JSON.stringify(basePrediction()) } }] }),
    };
  };
  const resConfig = router.callRouterLLM({ profiles: [], parsed: { instruction: "x" }, env: ctx.env, budgetMs: 1000, curlRunner });
  assert.equal(resConfig.ok, true);
  assert.deepEqual(seen, ["config/model-config"]);
  seen.length = 0;
  const resEnv = router.callRouterLLM({
    profiles: [],
    parsed: { instruction: "x" },
    env: { ...ctx.env, A2ORCA_ROUTER_MODELS: "env/model-wins" },
    budgetMs: 1000,
    curlRunner,
  });
  assert.equal(resEnv.ok, true);
  assert.deepEqual(seen, ["env/model-wins"]);
});

test("router.callRouterLLM：提供商 404 错误被识别并带脱敏详情，不吞成 empty content", () => {
  const ctx = setupBots();
  const res = router.callRouterLLM({
    profiles: [],
    parsed: { instruction: "test" },
    env: ctx.env,
    budgetMs: 1000,
    curlRunner: () => ({
      status: 0,
      stdout: JSON.stringify({
        error: {
          message: 'Open Design is switched off in Magpie, so "x" is not served; Bearer SECRET_LEAK_999',
          type: "not_found_error",
          code: null,
        },
      }),
    }),
  });
  assert.equal(res.ok, false);
  assert.equal(Array.isArray(res.attempts), true);
  assert.equal(res.attempts.length, router.MODEL_CHAIN.length);
  assert.ok(res.attempts[0].errorCode, "应有安全错误码");
  assert.ok(String(res.attempts[0].errorDetail || "").includes("Open Design is switched off"));
  assert.equal(JSON.stringify(res.attempts).includes("SECRET_LEAK_999"), false, "详情必须脱敏");
});

// ---------------------------------------------------------------------------
// 2. 三层入口分流（router 决策）
// ---------------------------------------------------------------------------
test("router：高置信 HKSI 卷六命中备考专职 Bot，直达对应 Bot", () => {
  const ctx = setupBots();
  const { route } = routeOnce(ctx, {
    instruction: "这题怎么做",
    selected: "香港证券从业考试卷六 第 12 题：以下关于持牌代表人数的说法正确的是？",
    subject: "HKSI 卷六",
    prediction: basePrediction({ bot: "备考｜HKSI", confidence: 0.94, topic_label: "HKSI卷六备考" }),
  });
  assert.equal(route.targetKind, "bot");
  assert.equal(route.bot, "备考｜HKSI");
  assert.equal(route.routeMeta.action, "new");
  assert.equal(route.routeMeta.target, "bot");
  assert.equal(route.routeMeta.degraded, false);
});

test("router：低置信 / 探索性 / 未知 Bot → Home 普通会话；folder workspace 按 path 动态解析而非写死 id", () => {
  const ctx = setupBots(undefined, { homeId: "11111111-2222-3333-4444-555555555555" });
  const low = routeOnce(ctx, {
    instruction: "随便问问这个怎么理解",
    prediction: basePrediction({ bot: "总管", confidence: 0.42, topic_label: "随便问问" }),
  }).route;
  assert.equal(low.targetKind, "home");
  assert.equal(low.bot, "Home");
  assert.equal(low.routeMeta.action, "home");
  assert.equal(low.routeMeta.deliveryAction, "home");
  assert.equal(low.routeMeta.target, "home");
  assert.equal(low.routeMeta.homeReason, "low_confidence");
  assert.equal(low.routeMeta.homeFolderId, "folder:11111111-2222-3333-4444-555555555555");
  assert.equal(low.mode, "new");
  assert.equal(low.chatId, null);
  assert.equal(low.routeMeta.degraded, true);

  const exploratory = routeOnce(ctx, {
    instruction: "我在想 AI 硬件后面会怎么走",
    prediction: basePrediction({ bot: "Home", confidence: 0.8, topic_label: "AI硬件随想" }),
  }).route;
  assert.equal(exploratory.targetKind, "home");
  assert.equal(exploratory.routeMeta.action, "home");
  assert.equal(exploratory.routeMeta.homeReason, "exploratory");
  assert.equal(exploratory.routeMeta.degraded, false);

  const unknown = routeOnce(ctx, {
    instruction: "随便聊聊",
    prediction: basePrediction({ bot: "不存在的Bot", confidence: 0.95 }),
  }).route;
  assert.equal(unknown.targetKind, "home");
  assert.equal(unknown.routeMeta.homeReason, "unknown_bot");
  assert.match(unknown.routeMeta.gateNote, /UNKNOWN_BOT/);

  // 换一个 folder id 重建 profile-state.db：解析结果跟着变，证明没有写死 id。
  writeHomeFolderWorkspace(ctx.userHome, { id: "99999999-aaaa-bbbb-cccc-dddddddddddd" });
  const changed = routeOnce(ctx, {
    instruction: "随便问问",
    prediction: basePrediction({ bot: "总管", confidence: 0.3 }),
  }).route;
  assert.equal(changed.routeMeta.homeFolderId, "folder:99999999-aaaa-bbbb-cccc-dddddddddddd");
});

test("router：llm_error 降级 → Home 普通会话，绝不落总管", () => {
  const ctx = setupBots();
  const { route } = routeOnce(ctx, {
    instruction: "研究一下敏芯股份",
    prediction: new Error("magpie down"),
  });
  assert.equal(route.targetKind, "home");
  assert.equal(route.bot, "Home");
  assert.notEqual(route.bot, "总管");
  assert.equal(route.routeMeta.action, "home");
  assert.equal(route.routeMeta.deliveryAction, "home");
  assert.equal(route.routeMeta.target, "home");
  assert.equal(route.routeMeta.homeReason, "llm_error");
  assert.equal(route.routeMeta.llmOk, false);
  assert.equal(route.routeMeta.degraded, true);
  assert.ok(route.routeMeta.homeFolderId.startsWith("folder:"));
});

test("router：显式 @总管 与跨多 Bot 统筹/个人事务才路由给总管", () => {
  const ctx = setupBots();
  const atMain = routeOnce(ctx, {
    instruction: "@总管 帮我看一下这件事",
    prediction: new Error("llm down"),
  }).route;
  assert.equal(atMain.targetKind, "bot");
  assert.equal(atMain.bot, "总管");
  assert.equal(atMain.routeMeta.target, "bot");

  const coord = routeOnce(ctx, {
    instruction: "帮我统筹研究执行和备考两个 Bot 的分工，顺便处理信用卡退款",
    prediction: basePrediction({ bot: "总管", confidence: 0.88, topic_label: "跨Bot统筹与个人事务" }),
  }).route;
  assert.equal(coord.targetKind, "bot");
  assert.equal(coord.bot, "总管");
  assert.equal(coord.routeMeta.action, "fallback_main");
  assert.equal(coord.routeMeta.target, "bot");
});

// ---------------------------------------------------------------------------
// 3. 故障总线：连续 3 次 llm_error 恰好一次 bot-incident，成功清零
// ---------------------------------------------------------------------------
test("router 故障总线：连续 3 次 llm_error 恰好触发一次 bot-incident（参数/stub/阈值），成功后清零", () => {
  const ctx = setupBots();
  const binDir = path.join(ctx.root, "incident-bin");
  const incident = writeIncidentStub(binDir);
  const logFile = path.join(ctx.root, "incident.log");
  const env = { ...ctx.env, A2ORCA_BOT_INCIDENT_CMD: incident, A2ORCA_INCIDENT_LOG: logFile };
  const calls = () => {
    try {
      return fs.readFileSync(logFile, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l));
    } catch {
      return [];
    }
  };
  const fail = () => routeOnce(ctx, {
    instruction: "研究一下敏芯股份",
    prediction: new Error("Magpie 404 Open Design is switched off; Bearer SECRET_TOKEN_ABC"),
    env,
  }).route;

  assert.equal(fail().targetKind, "home");
  assert.equal(fail().targetKind, "home");
  assert.equal(calls().length, 0, "未到阈值不得调用故障总线");
  const third = fail();
  assert.equal(third.targetKind, "home");
  assert.equal(calls().length, 1, "第 3 次连续失败应恰好触发一次");
  const argv = calls()[0];
  assert.equal(argValue(argv, "--service"), "a2orca_router");
  assert.equal(argValue(argv, "--code"), "llm_error");
  assert.equal(argValue(argv, "--caller"), "A2ORCA");
  assert.equal(argValue(argv, "--severity"), "high");
  assert.ok(String(argValue(argv, "--summary")).includes("3"));
  assert.ok(String(argValue(argv, "--evidence")).includes("Open Design is switched off"));
  assert.equal(argv.join(" ").includes("SECRET_TOKEN_ABC"), false, "上报证据必须脱敏");
  assert.equal(argv.includes("--reporter") || argv.includes("--domain"), false, "必须使用实际 CLI 参数");

  // 第 4 次仍失败：计数继续累加，但不得重复调用（只在跨越阈值时触发）。
  const fourth = fail();
  assert.equal(fourth.targetKind, "home");
  assert.equal(calls().length, 1, "阈值之后不得每次失败都调用");
  const state = JSON.parse(fs.readFileSync(path.join(ctx.a2orcaHome, "router-llm-state.json"), "utf8"));
  assert.equal(state.consecutiveLlmErrors, 4);

  // 一次成功路由后计数清零；再连续 3 次失败应再次触发一次。
  const ok = routeOnce(ctx, {
    instruction: "研究一下敏芯股份",
    prediction: basePrediction({ bot: "投研｜研究执行", confidence: 0.92 }),
    env,
  }).route;
  assert.equal(ok.targetKind, "bot");
  const stateAfterOk = JSON.parse(fs.readFileSync(path.join(ctx.a2orcaHome, "router-llm-state.json"), "utf8"));
  assert.equal(stateAfterOk.consecutiveLlmErrors, 0);
  fail();
  fail();
  assert.equal(calls().length, 1);
  fail();
  assert.equal(calls().length, 2, "清零后的新连续失败 streak 到 3 次应再次触发");
});

test("router-health：并发失败计数原子写 + 目录锁，不丢增量、不重复上报", async () => {
  const ctx = setupBots();
  const binDir = path.join(ctx.root, "concurrent-incident");
  const incident = writeIncidentStub(binDir);
  const logFile = path.join(ctx.root, "concurrent-incident.log");
  const env = {
    ...process.env,
    ...ctx.env,
    A2ORCA_BOT_INCIDENT_CMD: incident,
    A2ORCA_INCIDENT_LOG: logFile,
  };
  const healthPath = path.join(__dirname, "..", "bridge", "lib", "router-health.js");
  const script = `
const { recordLlmFailure } = require(${JSON.stringify(healthPath)});
for (let i = 0; i < 5; i++) {
  recordLlmFailure({
    env: process.env,
    attempts: [{ model: "volcengine/deepseek-v4.1-flash-1214", ok: false, errorCode: "llm_http_404", errorDetail: "boom" }],
    errorCode: "llm_http_404",
    errorDetail: "boom",
    model: "volcengine/deepseek-v4.1-flash-1214",
  });
}
`;
  const children = Array.from({ length: 4 }, () =>
    new Promise((resolve, reject) => {
      const child = spawn(process.execPath, ["-e", script], { env, stdio: "ignore" });
      child.on("error", reject);
      child.on("exit", (code) => (code === 0 ? resolve() : reject(new Error(`child exit ${code}`))));
    })
  );
  await Promise.all(children);
  const state = JSON.parse(fs.readFileSync(path.join(ctx.a2orcaHome, "router-llm-state.json"), "utf8"));
  assert.equal(state.consecutiveLlmErrors, 20, "4 进程 × 5 次并发失败不得丢计数");
  const calls = fs.readFileSync(logFile, "utf8").trim().split("\n").filter(Boolean);
  assert.equal(calls.length, 1, "并发跨过阈值只应上报一次");
  const leftovers = fs.readdirSync(ctx.a2orcaHome).filter((f) => /\.tmp$/.test(f));
  assert.deepEqual(leftovers, [], "原子写不应留下 .tmp 残留");
});

test("router 故障总线：bot-incident 超时/缺失不拖垮路由与发送", () => {
  const ctx = setupBots();
  const binDir = path.join(ctx.root, "slow-incident-bin");
  const slow = writeIncidentStub(binDir, { sleepMs: 5000 });
  const logFile = path.join(ctx.root, "slow-incident.log");
  const env = { ...ctx.env, A2ORCA_BOT_INCIDENT_CMD: slow, A2ORCA_INCIDENT_LOG: logFile, A2ORCA_BOT_INCIDENT_TIMEOUT_MS: "250" };
  const fail = () => routeOnce(ctx, {
    instruction: "研究一下敏芯股份",
    prediction: new Error("boom"),
    env,
  }).route;
  fail();
  fail();
  const t0 = Date.now();
  const third = fail();
  const elapsed = Date.now() - t0;
  assert.equal(third.targetKind, "home");
  assert.ok(elapsed < 1500, `bot-incident 超时必须被封顶，实际 ${elapsed}ms`);
  assert.equal(JSON.parse(fs.readFileSync(path.join(ctx.a2orcaHome, "router-llm-state.json"), "utf8")).consecutiveLlmErrors, 3);

  const missingCtx = setupBots();
  const missingEnv = {
    ...missingCtx.env,
    A2ORCA_BOT_INCIDENT_CMD: path.join(missingCtx.root, "no-such-bot-incident"),
  };
  const r = routeOnce(missingCtx, { prediction: new Error("boom"), env: missingEnv }).route;
  assert.equal(r.targetKind, "home");
});

// ---------------------------------------------------------------------------
// 4. CLI 集成：投递到 Home 新会话（独立、不复用），send.log 记录 action/target
// ---------------------------------------------------------------------------
function setupCli({ homeId = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" } = {}) {
  const root = tmpRoot("a2orca-home-cli-");
  const bin = path.join(root, "bin");
  const orca = writeStubOrca(bin);
  writeOsascriptStub(bin);
  const userHome = path.join(root, "user-home");
  const botSpecs = [
    { name: "总管", dir: "bot" },
    { name: "Eggbot", dir: "egg" },
    { name: "投研｜研究执行", dir: "research" },
    { name: "备考｜HKSI", dir: "hksi" },
  ];
  const botDirs = {};
  for (const spec of botSpecs) botDirs[spec.name] = writeFakeBot(userHome, { ...spec, agent: "pi" });
  const homeInfo = writeHomeFolderWorkspace(userHome, { id: homeId });
  const curlLog = path.join(root, "curl.log");
  const fakeCurl = path.join(root, "fake-curl");
  fs.writeFileSync(
    fakeCurl,
    `#!${process.execPath}
"use strict";
const fs = require("fs");
const stdin = fs.readFileSync(0, "utf8");
if (process.env.A2ORCA_CURL_LOG) fs.appendFileSync(process.env.A2ORCA_CURL_LOG, JSON.stringify({ argv: process.argv.slice(2), stdin }) + "\\n");
if (process.env.A2ORCA_FAKE_LLM_RAW) {
  process.stdout.write(process.env.A2ORCA_FAKE_LLM_RAW);
} else {
  const content = process.env.A2ORCA_FAKE_LLM_CONTENT || "{}";
  process.stdout.write(JSON.stringify({ choices: [{ message: { content } }] }));
}
`
  );
  fs.chmodSync(fakeCurl, 0o755);
  const a2orcaHome = path.join(root, "home");
  fs.mkdirSync(a2orcaHome, { recursive: true });
  fs.writeFileSync(
    path.join(a2orcaHome, "config.json"),
    JSON.stringify({ targetBot: "总管", entryChats: {} }, null, 2)
  );
  const env = {
    ...process.env,
    HOME: userHome,
    PATH: `${bin}:${process.env.PATH}`,
    A2ORCA_HOME: a2orcaHome,
    ORCA_CLI_COMMAND: orca,
    A2ORCA_ARGV_LOG: path.join(root, "argv.log"),
    A2ORCA_NOTIFY_LOG: path.join(root, "notify.log"),
    A2ORCA_CURL: fakeCurl,
    A2ORCA_CURL_LOG: curlLog,
    A2ORCA_PROPOSAL_SPAWN: "0",
    A2ORCA_STUB_SEARCH: JSON.stringify({ ok: true, result: { hits: [] } }),
    A2ORCA_ASYNC: "off",
  };
  delete env.ORCA_AGENT_SESSION_ID;
  delete env.ORCA_TERMINAL_HANDLE;
  delete env.A2ORCA_ROUTING;
  function run(args, extraEnv = {}) {
    return spawnSync(CLI, args, {
      encoding: "utf8",
      env: { ...env, ...extraEnv },
      timeout: 30000,
    });
  }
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
  function outbox() {
    try {
      return fs
        .readdirSync(path.join(a2orcaHome, "outbox"))
        .filter((f) => f.endsWith(".json"))
        .map((f) => JSON.parse(fs.readFileSync(path.join(a2orcaHome, "outbox", f), "utf8")));
    } catch {
      return [];
    }
  }
  function logLines(file = "send.log") {
    try {
      return fs
        .readFileSync(path.join(a2orcaHome, "logs", file), "utf8")
        .split("\n")
        .filter(Boolean)
        .map((l) => JSON.parse(l));
    } catch {
      return [];
    }
  }
  return { root, env, run, calls, outbox, logLines, userHome, a2orcaHome, botDirs, homeInfo };
}

test("CLI：低置信/探索性提问投递 Home 新会话（folder workspace 动态解析，每次新会话，不落总管）", () => {
  const t = setupCli();
  const exploratory = basePrediction({ bot: "Home", confidence: 0.8, topic_label: "AI硬件随想" });
  const r1 = t.run(
    ["send", "--from", "ext:orca-select", "--text", "> 看到一段话", "--instruction", "我在想 AI 硬件后面会怎么走", "--title", "AI硬件"],
    { A2ORCA_FAKE_LLM_CONTENT: JSON.stringify(exploratory), A2ORCA_STUB_CHAT_ID: "chat-home-1" }
  );
  assert.equal(r1.status, 0, r1.stderr);
  let calls = t.calls();
  let launches = calls.filter((c) => c[0] === "agent" && c[1] === "launch");
  assert.equal(launches.length, 1);
  const la = launches[0];
  assert.equal(argValue(la, "--worktree"), `folder:${t.homeInfo.id}`);
  assert.equal(argValue(la, "--surface"), "chat");
  assert.equal(argValue(la, "--agent"), "pi");
  assert.equal(argValue(la, "--environment"), "local");
  assert.equal(la.includes("--focus"), false);
  assert.equal(la.includes("--to"), false);
  assert.equal(calls.some((c) => c[0] === "agent" && c[1] === "send"), false, "Home 必须新会话，不能 agent send 复用");
  assert.equal(calls.some((c) => c[0] === "agent" && c[1] === "launch" && argValue(c, "--worktree") === `path:${t.botDirs["总管"]}`), false, "不得落总管");
  let entries = t.outbox();
  assert.equal(entries.length, 1);
  assert.equal(entries[0].status, "sent");
  assert.equal(entries[0].bot, "Home");
  assert.equal(entries[0].routeMeta.action, "home");
  assert.equal(entries[0].routeMeta.target, "home");
  assert.equal(entries[0].routeMeta.homeFolderId, `folder:${t.homeInfo.id}`);
  assert.equal(entries[0].routeMeta.homeReason, "exploratory");
  const routeLog = t.logLines().find((l) => l.event === "route" && l.action === "home");
  assert.ok(routeLog, "send.log 应有清晰 action=home 的路由记录");
  assert.equal(routeLog.target, "home");
  assert.equal(routeLog.bot, "Home");
  assert.equal(routeLog.homeReason, "exploratory");

  // 第二条同样的话题：仍必须开新会话（第二次 launch），不得复用旧 chatId。
  const r2 = t.run(
    ["send", "--from", "ext:orca-select", "--text", "> 又一段", "--instruction", "继续随便聊聊", "--title", "AI硬件2"],
    { A2ORCA_FAKE_LLM_CONTENT: JSON.stringify(exploratory), A2ORCA_STUB_CHAT_ID: "chat-home-2" }
  );
  assert.equal(r2.status, 0, r2.stderr);
  calls = t.calls();
  launches = calls.filter((c) => c[0] === "agent" && c[1] === "launch");
  assert.equal(launches.length, 2, "两次 Home 发送必须各自 launch 新会话");
  assert.equal(launches.every((c) => argValue(c, "--worktree") === `folder:${t.homeInfo.id}`), true);
  assert.equal(calls.some((c) => c[0] === "agent" && c[1] === "send"), false);
});

test("CLI：路由 llm_error 降级 → Home 普通会话（不再 fallback 总管），日志/状态可诊断", () => {
  const t = setupCli();
  // 非法预测内容 → llm_error；另测提供商 404 原始错误脱敏落 router-llm.log。
  const r = t.run(
    ["send", "--new-chat", "--text", "> 香港证券从业考试卷六 第12题", "--instruction", "这题怎么做", "--title", "HKSI卷六"],
    {
      A2ORCA_FAKE_LLM_RAW: JSON.stringify({ error: { message: "Open Design is switched off in Magpie; Bearer SECRET_ERR_TOKEN", type: "not_found_error" } }),
      A2ORCA_STUB_CHAT_ID: "chat-home-err",
    }
  );
  assert.equal(r.status, 0, r.stderr);
  const calls = t.calls();
  const launch = calls.find((c) => c[0] === "agent" && c[1] === "launch");
  assert.ok(launch);
  assert.equal(argValue(launch, "--worktree"), `folder:${t.homeInfo.id}`);
  assert.equal(argValue(launch, "--surface"), "chat");
  assert.equal(argValue(launch, "--agent"), "pi");
  assert.equal(calls.some((c) => argValue(c, "--worktree") === `path:${t.botDirs["总管"]}`), false, "llm_error 不得再 fallback 总管");
  const [entry] = t.outbox();
  assert.equal(entry.status, "sent");
  assert.equal(entry.bot, "Home");
  assert.equal(entry.routeMeta.action, "home");
  assert.equal(entry.routeMeta.target, "home");
  assert.equal(entry.routeMeta.homeReason, "llm_error");
  assert.equal(entry.routeMeta.llmOk, false);
  assert.ok(entry.routeMeta.llmErrorCode);
  const routeLog = t.logLines("send.log").find((l) => l.event === "route" && l.action === "home");
  assert.ok(routeLog);
  assert.equal(routeLog.reason, "llm_error");
  assert.equal(routeLog.target, "home");
  assert.equal(routeLog.llmOk, false);
  assert.ok(routeLog.llmErrorCode);
  assert.ok(routeLog.llmAttempts >= 1);
  const rawSendLog = fs.readFileSync(path.join(t.a2orcaHome, "logs", "send.log"), "utf8");
  assert.equal(rawSendLog.includes("SECRET_ERR_TOKEN"), false, "send.log 不得泄露 token");
  const rawRouterLog = fs.readFileSync(path.join(t.a2orcaHome, "logs", "router-llm.log"), "utf8");
  assert.ok(rawRouterLog.includes("Open Design is switched off"), "router-llm.log 应保留脱敏错误原因");
  assert.equal(rawRouterLog.includes("SECRET_ERR_TOKEN"), false, "router-llm.log 必须脱敏");
  const state = JSON.parse(fs.readFileSync(path.join(t.a2orcaHome, "router-llm-state.json"), "utf8"));
  assert.equal(state.consecutiveLlmErrors, 1);
});

test("CLI：高置信专职场景直达对应 Bot；显式 @总管 才回总管", () => {
  const t = setupCli();
  const hksi = basePrediction({ bot: "备考｜HKSI", confidence: 0.95, topic_label: "HKSI卷六备考" });
  const r1 = t.run(
    ["send", "--new-chat", "--text", "> 卷六 第12题", "--instruction", "这题怎么做", "--title", "HKSI卷六"],
    { A2ORCA_FAKE_LLM_CONTENT: JSON.stringify(hksi), A2ORCA_STUB_CHAT_ID: "chat-hksi-1" }
  );
  assert.equal(r1.status, 0, r1.stderr);
  let launches = t.calls().filter((c) => c[0] === "agent" && c[1] === "launch");
  assert.equal(launches.length, 1);
  assert.equal(argValue(launches[0], "--worktree"), `path:${t.botDirs["备考｜HKSI"]}`);
  let entries = t.outbox();
  const hksiEntry = entries.find((e) => e.bot === "备考｜HKSI");
  assert.ok(hksiEntry);
  assert.equal(hksiEntry.routeMeta.action, "new");
  assert.equal(hksiEntry.routeMeta.target, "bot");

  const r2 = t.run(
    ["send", "--new-chat", "--text", "> 杂事", "--instruction", "@总管 帮我处理一下", "--title", "杂事"],
    { A2ORCA_FAKE_LLM_CONTENT: "{}", A2ORCA_STUB_CHAT_ID: "chat-main-override" }
  );
  assert.equal(r2.status, 0, r2.stderr);
  launches = t.calls().filter((c) => c[0] === "agent" && c[1] === "launch");
  const mainLaunch = launches.find((c) => argValue(c, "--worktree") === `path:${t.botDirs["总管"]}`);
  assert.ok(mainLaunch, "显式 @总管 应投递给总管");
  entries = t.outbox();
  const mainEntry = entries.find((e) => e.bot === "总管" && e.routeMeta && e.routeMeta.override);
  assert.ok(mainEntry);
  assert.equal(mainEntry.routeMeta.action, "fallback_main");
  assert.equal(mainEntry.routeMeta.target, "bot");
});

test("send：resolveRoute 抛异常（route_exception）也降级 Home，不落总管", () => {
  const send = require("../bridge/lib/send");
  const ctx = setupCli();
  const original = router.resolveRoute;
  router.resolveRoute = () => {
    throw new Error("boom route exception");
  };
  try {
    const env = { ...ctx.env, A2ORCA_ROUTING: "on" };
    const res = send.performSend({
      bot: "总管",
      mode: "new",
      subject: "异常测试",
      body: composeBody({ title: "异常测试", text: "", instruction: "随便聊聊" }),
      from: "app:a2orca",
      env,
      bin: env.ORCA_CLI_COMMAND,
      sync: true,
      notify: false,
    });
    assert.equal(res.ok, true, res.error);
    const launches = ctx.calls().filter((c) => c[0] === "agent" && c[1] === "launch");
    const last = launches[launches.length - 1];
    assert.ok(last);
    assert.equal(argValue(last, "--worktree"), `folder:${ctx.homeInfo.id}`);
    assert.equal(last.includes("--focus"), false);
    const entries = ctx.outbox();
    const entry = entries.find((e) => e.subject === "异常测试");
    assert.ok(entry);
    assert.equal(entry.bot, "Home");
    assert.equal(entry.routeMeta.action, "home");
    assert.equal(entry.routeMeta.homeReason, "route_exception");
  } finally {
    router.resolveRoute = original;
  }
});

// ---------------------------------------------------------------------------
// 5. 盲审 should-fix 回归：隐私、故障总线超时重试、锁失败保计数
// ---------------------------------------------------------------------------
test("隐私：llm_invalid_json / llm_invalid_prediction 不把模型输出或用户正文写进 router-llm.log、routeMeta 或 incident 参数", () => {
  const t = setupCli();
  const binDir = path.join(t.root, "privacy-incident-bin");
  const incident = writeIncidentStub(binDir);
  const incidentLog = path.join(t.root, "privacy-incident.log");
  const incidentEnv = {
    A2ORCA_BOT_INCIDENT_CMD: incident,
    A2ORCA_INCIDENT_LOG: incidentLog,
  };
  const secretBody = "机密：持仓 1200 股 NVDA 成本 88.6";
  const secretOutputA = "机密：持仓 1200 股 TSLA 成本 410.2";
  const secretOutputB = "机密：持仓 1200 股 AAPL 成本 201.5";
  const sendOnce = (extra) => {
    const r = t.run(
      ["send", "--new-chat", "--from", "ext:orca-select", "--text", `> ${secretBody}`, "--instruction", "这题怎么做", "--title", "隐私测试"],
      { ...incidentEnv, ...extra }
    );
    assert.equal(r.status, 0, r.stderr);
  };
  // 1) 原始响应不是 JSON：secretOutputB 写在无效 stdout 里。
  sendOnce({ A2ORCA_FAKE_LLM_RAW: `not-json ${secretOutputB}` });
  // 2) 响应是合法 JSON 但 message.content 不是 JSON：secretOutputA 写在模型输出里。
  sendOnce({ A2ORCA_FAKE_LLM_CONTENT: `不是 JSON：${secretOutputA}` });
  // 3) 模型输出是 JSON 但缺 bot（invalid prediction）：secretOutputA 写在 topic_label/reason 里。
  sendOnce({
    A2ORCA_FAKE_LLM_CONTENT: JSON.stringify({
      topic_label: secretOutputA,
      reason: secretOutputA,
      search_keywords: [secretOutputA],
    }),
  });

  const routerLogPath = path.join(t.a2orcaHome, "logs", "router-llm.log");
  const routerLog = fs.readFileSync(routerLogPath, "utf8");
  const sendLog = fs.readFileSync(path.join(t.a2orcaHome, "logs", "send.log"), "utf8");
  const incidentText = fs.existsSync(incidentLog) ? fs.readFileSync(incidentLog, "utf8") : "";
  const routeMetas = JSON.stringify(t.outbox().map((e) => e.routeMeta || {}));
  assert.ok(incidentText.length > 0, "连续 3 次失败应触发 incident stub");
  for (const [label, text] of [
    ["router-llm.log", routerLog],
    ["send.log", sendLog],
    ["incident 参数", incidentText],
    ["routeMeta", routeMetas],
  ]) {
    for (const secret of [secretBody, secretOutputA, secretOutputB, "机密", "1200 股"]) {
      assert.equal(text.includes(secret), false, `${label} 不得包含模型输出/用户正文原文：${secret}`);
    }
  }
  assert.ok(routerLog.includes("llm_invalid_json"), "router-llm.log 应有 llm_invalid_json 安全码");
  assert.ok(routerLog.includes("llm_invalid_prediction"), "router-llm.log 应有 llm_invalid_prediction 安全码");
  assert.ok(/len=\d+/.test(routerLog), "router-llm.log 应记录内容长度摘要");
  assert.match(routerLog, /sha256=[0-9a-f]{8,}/);
  assert.match(incidentText, /llm_invalid_/);
});

test("router-health：状态锁等待失败时保留原计数+本次失败，不清空为默认状态", () => {
  const health = require("../bridge/lib/router-health");
  const ctx = setupBots();
  const attempts = [
    {
      model: "volcengine/deepseek-v4.1-flash-1214",
      ok: false,
      errorCode: "llm_http_404",
      errorDetail: "boom",
    },
  ];
  const base = Date.parse("2026-12-29T04:00:00Z");
  for (let i = 0; i < 2; i += 1) {
    health.recordLlmFailure({
      env: ctx.env,
      attempts,
      errorCode: "llm_http_404",
      errorDetail: "boom",
      model: "volcengine/deepseek-v4.1-flash-1214",
      now: new Date(base + i * 1000),
    });
  }
  assert.equal(health.readState({ env: ctx.env }).consecutiveLlmErrors, 2);
  const failingLock = () => {
    throw new Error("等锁超时：router-llm-state.lock");
  };
  const third = health.recordLlmFailure({
    env: ctx.env,
    attempts,
    errorCode: "llm_http_404",
    errorDetail: "boom",
    model: "volcengine/deepseek-v4.1-flash-1214",
    now: new Date(base + 2000),
    lock: failingLock,
  });
  assert.equal(third.state.consecutiveLlmErrors, 3, "返回值应保留原计数+本次失败");
  assert.equal(health.readState({ env: ctx.env }).consecutiveLlmErrors, 3, "失败回退也要落盘保留计数");
  const fourth = health.recordLlmFailure({
    env: ctx.env,
    attempts,
    errorCode: "llm_http_404",
    errorDetail: "boom",
    model: "volcengine/deepseek-v4.1-flash-1214",
    now: new Date(base + 3000),
    lock: failingLock,
  });
  assert.equal(fourth.state.consecutiveLlmErrors, 4);
  assert.equal(health.readState({ env: ctx.env }).consecutiveLlmErrors, 4);
  const log = fs
    .readFileSync(health.routerLogFile(ctx.env), "utf8")
    .trim()
    .split("\n")
    .filter(Boolean)
    .map((l) => JSON.parse(l));
  assert.equal(log[log.length - 1].consecutiveLlmErrors, 4);
  assert.equal(log.some((x) => x.event === "incident_report"), false, "锁失败时不在不可靠状态下上报");
  assert.deepEqual(
    fs.readdirSync(ctx.a2orcaHome).filter((f) => f.endsWith(".tmp")),
    [],
    "不得留下 .tmp 残留"
  );
});

test("router-health：故障总线默认超时 8s、上限≥8s，测试可用 env 覆盖短超时", () => {
  const health = require("../bridge/lib/router-health");
  assert.equal(health.DEFAULT_INCIDENT_TIMEOUT_MS, 8000);
  assert.ok(health.MAX_INCIDENT_TIMEOUT_MS >= 8000, "超时上限必须≥8s");
  assert.equal(health.incidentTimeoutMs({}), 8000);
  assert.equal(health.incidentTimeoutMs({ A2ORCA_BOT_INCIDENT_TIMEOUT_MS: "250" }), 250);
  assert.equal(
    health.incidentTimeoutMs({ A2ORCA_BOT_INCIDENT_TIMEOUT_MS: "999999" }),
    health.MAX_INCIDENT_TIMEOUT_MS
  );
});

test("故障总线：超时/非零失败后清 pending，10 分钟内不重报，冷却后才重试", () => {
  const health = require("../bridge/lib/router-health");
  const attempts = [
    {
      model: "volcengine/deepseek-v4.1-flash-1214",
      ok: false,
      errorCode: "llm_error",
      errorDetail: "boom",
    },
  ];
  // 场景 1：spawnSync 超时（慢 stub 被 SIGKILL）后 thresholdReportedForStreak 不得永久置 true。
  const ctx = setupBots();
  const binDir = path.join(ctx.root, "flaky-incident");
  const { file } = writeFlakyIncidentStub(binDir, { firstMode: "sleep", sleepMs: 1500 });
  const logFile = path.join(ctx.root, "flaky-incident.log");
  const env = {
    ...ctx.env,
    A2ORCA_BOT_INCIDENT_CMD: file,
    A2ORCA_INCIDENT_LOG: logFile,
    A2ORCA_BOT_INCIDENT_TIMEOUT_MS: "250",
  };
  const fail = () =>
    routeOnce(ctx, { instruction: "研究一下敏芯股份", prediction: new Error("boom"), env }).route;
  const calls = () =>
    fs
      .readFileSync(logFile, "utf8")
      .trim()
      .split("\n")
      .filter(Boolean)
      .map((l) => JSON.parse(l));
  fail();
  fail();
  assert.equal(fail().targetKind, "home");
  let state = JSON.parse(fs.readFileSync(path.join(ctx.a2orcaHome, "router-llm-state.json"), "utf8"));
  assert.equal(state.consecutiveLlmErrors, 3);
  assert.equal(state.thresholdReportedForStreak, false, "超时不得把 thresholdReportedForStreak 永久置 true");
  assert.equal(state.thresholdReportPending, false, "超时后必须清理 pending 标记");
  assert.equal(state.thresholdReportPendingAt, null);
  assert.equal(state.lastIncidentOk, false);
  assert.ok(String(state.lastIncidentError || "").length > 0);
  assert.ok(state.lastIncidentAttemptAt, "失败尝试应记录冷却起点");
  assert.equal(calls().length, 1);
  assert.equal(fs.existsSync(path.join(ctx.a2orcaHome, "locks", "router-llm-state.lock")), false);

  // 10 分钟冷却内连续失败：不重复调用故障总线，也不阻塞发送。
  const t0 = Date.now();
  fail();
  fail();
  fail();
  const cooldownElapsed = Date.now() - t0;
  assert.ok(cooldownElapsed < 1000, `冷却内失败不得再阻塞等 incident，实际 ${cooldownElapsed}ms`);
  assert.equal(calls().length, 1, "10 分钟冷却内连续失败只应尝试一次");
  state = JSON.parse(fs.readFileSync(path.join(ctx.a2orcaHome, "router-llm-state.json"), "utf8"));
  assert.equal(state.consecutiveLlmErrors, 6);
  assert.equal(state.thresholdReportedForStreak, false);
  assert.equal(state.thresholdReportPending, false);

  // 超过 10 分钟冷却后再失败：重试上报；stub 第 2 次快速成功。
  const attemptAtMs = Date.parse(state.lastIncidentAttemptAt);
  const afterCooldown = health.recordLlmFailure({
    env,
    attempts,
    errorCode: "llm_error",
    errorDetail: "boom",
    model: "volcengine/deepseek-v4.1-flash-1214",
    now: new Date(attemptAtMs + 11 * 60 * 1000),
  });
  assert.equal(afterCooldown.shouldReport, true);
  state = JSON.parse(fs.readFileSync(path.join(ctx.a2orcaHome, "router-llm-state.json"), "utf8"));
  assert.equal(calls().length, 2, "超过冷却后应重试上报");
  assert.equal(state.consecutiveLlmErrors, 7);
  assert.equal(state.thresholdReportedForStreak, true);
  assert.equal(state.thresholdReportPending, false);
  assert.equal(state.lastIncidentOk, true);
  // 上报成功后同一 streak 即使超过冷却也不重复。
  health.recordLlmFailure({
    env,
    attempts,
    errorCode: "llm_error",
    errorDetail: "boom",
    model: "volcengine/deepseek-v4.1-flash-1214",
    now: new Date(attemptAtMs + 30 * 60 * 1000),
  });
  assert.equal(calls().length, 2, "上报成功后同一 streak 不再重复调用");

  // 场景 2：非零退出同样不把本次 streak 永久标记为已上报，且受 10 分钟冷却约束。
  const ctx2 = setupBots();
  const binDir2 = path.join(ctx2.root, "exit-incident");
  const { file: file2 } = writeFlakyIncidentStub(binDir2, { firstMode: "exit", exitCode: 2 });
  const logFile2 = path.join(ctx2.root, "exit-incident.log");
  const env2 = { ...ctx2.env, A2ORCA_BOT_INCIDENT_CMD: file2, A2ORCA_INCIDENT_LOG: logFile2 };
  const fail2 = () => routeOnce(ctx2, { prediction: new Error("boom2"), env: env2 }).route;
  const lineCount = () =>
    fs
      .readFileSync(logFile2, "utf8")
      .trim()
      .split("\n")
      .filter(Boolean).length;
  fail2();
  fail2();
  fail2();
  let state2 = JSON.parse(fs.readFileSync(path.join(ctx2.a2orcaHome, "router-llm-state.json"), "utf8"));
  assert.equal(state2.consecutiveLlmErrors, 3);
  assert.equal(state2.thresholdReportedForStreak, false);
  assert.equal(state2.thresholdReportPending, false);
  assert.equal(state2.thresholdReportPendingAt, null);
  assert.equal(state2.lastIncidentOk, false);
  assert.match(state2.lastIncidentError, /exit_2/);
  assert.ok(state2.lastIncidentAttemptAt);
  assert.equal(lineCount(), 1);
  // 冷却内再次失败：不重报。
  fail2();
  state2 = JSON.parse(fs.readFileSync(path.join(ctx2.a2orcaHome, "router-llm-state.json"), "utf8"));
  assert.equal(state2.consecutiveLlmErrors, 4);
  assert.equal(state2.thresholdReportedForStreak, false);
  assert.equal(lineCount(), 1);
  // 超过冷却后重试成功。
  const attempt2Ms = Date.parse(state2.lastIncidentAttemptAt);
  const retry2 = health.recordLlmFailure({
    env: env2,
    attempts,
    errorCode: "llm_error",
    errorDetail: "boom2",
    model: "volcengine/deepseek-v4.1-flash-1214",
    now: new Date(attempt2Ms + 11 * 60 * 1000),
  });
  assert.equal(retry2.shouldReport, true);
  state2 = JSON.parse(fs.readFileSync(path.join(ctx2.a2orcaHome, "router-llm-state.json"), "utf8"));
  assert.equal(state2.consecutiveLlmErrors, 5);
  assert.equal(state2.thresholdReportedForStreak, true);
  assert.equal(state2.lastIncidentOk, true);
  assert.equal(lineCount(), 2);
});

test("故障总线：陈旧 thresholdReportPending 超过 5 分钟自动清除，后续失败仍能上报一次", () => {
  const health = require("../bridge/lib/router-health");
  const ctx = setupBots();
  const binDir = path.join(ctx.root, "stale-pending-incident");
  const stub = writeIncidentStub(binDir);
  const logFile = path.join(ctx.root, "stale-pending-incident.log");
  const env = { ...ctx.env, A2ORCA_BOT_INCIDENT_CMD: stub, A2ORCA_INCIDENT_LOG: logFile };
  const statePath = health.stateFile(ctx.env);
  const baseState = {
    version: 1,
    service: "a2orca_router",
    consecutiveLlmErrors: 3,
    threshold: 3,
    thresholdReportedForStreak: false,
    thresholdReportPending: true,
    thresholdReportPendingAt: new Date().toISOString(),
    lastIncidentAt: null,
    lastIncidentAttemptAt: null,
  };
  fs.writeFileSync(statePath, JSON.stringify(baseState, null, 2));
  assert.equal(health.readState({ env: ctx.env }).thresholdReportPending, true, "新鲜 pending 仍有效");

  // 6 分钟前的陈旧 pending（模拟发送进程在 spawn 窗口被杀）：normalize 应视为未上报并清除。
  baseState.thresholdReportPendingAt = new Date(Date.now() - 6 * 60 * 1000).toISOString();
  fs.writeFileSync(statePath, JSON.stringify(baseState, null, 2));
  const normalized = health.readState({ env: ctx.env });
  assert.equal(normalized.thresholdReportPending, false);
  assert.equal(normalized.thresholdReportPendingAt, null);

  const fail = () => routeOnce(ctx, { prediction: new Error("boom"), env }).route;
  assert.equal(fail().targetKind, "home");
  let state = JSON.parse(fs.readFileSync(statePath, "utf8"));
  assert.equal(state.consecutiveLlmErrors, 4);
  assert.equal(state.thresholdReportedForStreak, true, "陈旧 pending 清除后应能上报一次");
  assert.equal(state.thresholdReportPending, false);
  assert.equal(state.thresholdReportPendingAt, null);
  const lineCount = () =>
    fs
      .readFileSync(logFile, "utf8")
      .trim()
      .split("\n")
      .filter(Boolean).length;
  assert.equal(lineCount(), 1);
  fail();
  assert.equal(lineCount(), 1, "上报成功后同一 streak 不重复上报");
});
