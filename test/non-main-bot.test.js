"use strict";

// 非「主」用户回归：Bot 列表里没有名为「主」的 Bot 时，默认/兜底/自动路由仍按运行时规则工作。
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawnSync } = require("node:child_process");

const { writeStubOrca, writeOsascriptStub, writeFakeBot } = require("./helpers/stub-orca");
const { composeBody } = require("../bridge/lib/compose");
const botProfiles = require("../bridge/lib/bot-profiles");
const topics = require("../bridge/lib/topics");
const router = require("../bridge/lib/router");

const CLI = path.join(__dirname, "..", "bridge", "a2orca");

function setupBots(names = ["助理", "翻译"], { config = null } = {}) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "a2orca-nonmain-"));
  const userHome = path.join(root, "user-home");
  const dirs = {};
  names.forEach((name, i) => {
    dirs[name] = writeFakeBot(userHome, { name, dir: `bot-${String(i).padStart(2, "0")}`, agent: "pi" });
  });
  const home = path.join(root, "home");
  fs.mkdirSync(home, { recursive: true });
  if (config) fs.writeFileSync(path.join(home, "config.json"), JSON.stringify(config, null, 2));
  const env = {
    HOME: userHome,
    A2ORCA_HOME: home,
    A2ORCA_PROPOSAL_SPAWN: "0",
    A2ORCA_ROUTING: "on",
    PATH: process.env.PATH || "",
  };
  return { root, userHome, home, env, dirs };
}

function routeOnce(ctx, opts = {}) {
  const {
    instruction = "帮我看一下这份材料",
    subject = "材料",
    bot,
    mode = "new",
    prediction = { bot: "不存在的Bot", confidence: 0.9, topic_label: "杂务" },
    from = "app:a2orca",
    now = Date.parse("2026-12-18T04:00:00Z"),
    body = null,
  } = opts;
  const composed =
    body != null
      ? body
      : composeBody({ title: subject, text: "", instruction, images: [] });
  const route = router.resolveRoute({
    ...(bot === undefined ? {} : { bot }),
    mode,
    subject,
    body: composed,
    from,
    env: ctx.env,
    now,
    deps: {
      predict: () => prediction,
      search: () => ({ hits: [] }),
      ocr: () => "",
    },
  });
  return { route, body: composed };
}

function setupCli(names = ["助理", "翻译"], { config = null } = {}) {
  const ctx = setupBots(names, { config });
  const bin = path.join(ctx.root, "bin");
  const orca = writeStubOrca(bin);
  writeOsascriptStub(bin);
  const env = {
    ...ctx.env,
    PATH: `${bin}:${process.env.PATH || ""}`,
    ORCA_CLI_COMMAND: orca,
    A2ORCA_ARGV_LOG: path.join(ctx.root, "argv.log"),
    A2ORCA_NOTIFY_LOG: path.join(ctx.root, "notify.log"),
    A2ORCA_ROUTING: "off",
    A2ORCA_ASYNC: "off",
  };
  delete env.ORCA_AGENT_SESSION_ID;
  delete env.ORCA_TERMINAL_HANDLE;
  const run = (args, extraEnv = {}) =>
    spawnSync(CLI, args, {
      encoding: "utf8",
      env: { ...env, ...extraEnv },
      timeout: 60000,
    });
  const configPath = path.join(env.A2ORCA_HOME, "config.json");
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
        .readdirSync(path.join(env.A2ORCA_HOME, "outbox"))
        .filter((f) => f.endsWith(".json"))
        .map((f) => JSON.parse(fs.readFileSync(path.join(env.A2ORCA_HOME, "outbox", f), "utf8")));
    } catch {
      return [];
    }
  };
  const readConfig = () => JSON.parse(fs.readFileSync(configPath, "utf8"));
  return { ...ctx, env, run, calls, outbox, readConfig, configPath, orca };
}

const argValue = (argv, flag) => {
  const i = argv.indexOf(flag);
  return i < 0 ? undefined : argv[i + 1];
};

test("非「主」用户：LLM 失败/未知 Bot 时降级到 Home 普通会话，mainBot 仍按解析出的默认 Bot", () => {
  const ctx = setupBots();
  const { route } = routeOnce(ctx, {
    instruction: "随便聊聊",
    prediction: { bot: "不存在的Bot", confidence: 0.9, topic_label: "杂务" },
  });
  assert.equal(route.bot, "Home");
  assert.equal(route.routeMeta.action, "home");
  assert.equal(route.routeMeta.homeReason, "unknown_bot");
  assert.equal(route.routeMeta.mainBot, "助理");
  assert.match(route.routeMeta.gateNote, /UNKNOWN_BOT_FALLBACK/);
});

test("非「主」用户：App 面板发送默认 Bot「助理」仍走自动路由，不被当手动定向", () => {
  const ctx = setupBots();
  const { route } = routeOnce(ctx, {
    bot: "助理",
    instruction: "翻译这段文字",
    prediction: { bot: "翻译", confidence: 0.92, topic_label: "翻译" },
  });
  assert.equal(route.routeMeta.manualBot, false);
  assert.equal(route.routeMeta.manualBotName, null);
  assert.equal(route.bot, "翻译");
  assert.equal(route.routeMeta.predictedBot, "翻译");
});

test("非「主」用户：配置的 targetBot 有效时优先；失效时兼容「主」再否则取第一个", () => {
  const configured = setupBots(["助理", "翻译"], { config: { targetBot: "翻译", entryChats: {} } });
  const route = routeOnce(configured, {
    prediction: { bot: "不存在的Bot", confidence: 0.9, topic_label: "杂务" },
  }).route;
  assert.equal(route.routeMeta.mainBot, "翻译");
  assert.equal(route.bot, "Home");

  const stale = setupBots(["助理", "翻译"], { config: { targetBot: "主", entryChats: {} } });
  assert.equal(
    routeOnce(stale, { prediction: { bot: "不存在的Bot", confidence: 0.9, topic_label: "杂务" } }).route
      .routeMeta.mainBot,
    "助理"
  );

  const withMain = setupBots(["助理", "主", "翻译"]);
  assert.equal(
    routeOnce(withMain, { prediction: { bot: "不存在的Bot", confidence: 0.9, topic_label: "杂务" } }).route
      .routeMeta.mainBot,
    "主"
  );
});

test("非「主」用户：@助理 覆盖与 @新会话 生效，@主 不误命中默认 Bot", () => {
  const ctx = setupBots();

  let { route } = routeOnce(ctx, {
    instruction: "@助理 按这个格式整理",
    prediction: { bot: "翻译", confidence: 0.95, topic_label: "整理" },
  });
  assert.equal(route.bot, "助理");
  assert.deepEqual(route.routeMeta.override.tokens, ["@助理"]);
  assert.equal(route.routeMeta.override.bot, "助理");
  assert.equal(route.body.includes("@助理"), false);

  // @主 在没有名为「主」的 Bot 时不是任何其他 Bot 的别名，也不覆盖自动路由；未知预测落 Home。
  ({ route } = routeOnce(ctx, {
    instruction: "@主 帮我看一下",
    prediction: { bot: "不存在的Bot", confidence: 0.9, topic_label: "杂务" },
  }));
  assert.equal(route.bot, "Home");
  assert.equal(route.routeMeta.action, "home");
  assert.equal(route.routeMeta.override, null);
  assert.ok(route.body.includes("@主 帮我看一下"));

  // @新会话 对非「主」用户同样阻止复用旧话题。
  const now = Date.parse("2026-12-18T04:00:00Z");
  topics.updateTopics(
    (s) => {
      s.topics.push({
        chatId: "chat-assistant-old",
        bot: "助理",
        topicLabel: "材料整理",
        keywords: ["材料"],
        turns: 1,
        messageCount: 2,
        lastUsedAt: new Date(now - 3600 * 1000).toISOString(),
        createdAt: new Date(now - 48 * 3600 * 1000).toISOString(),
      });
    },
    { env: ctx.env }
  );
  ({ route } = routeOnce(ctx, {
    mode: "entry",
    from: "ext:orca-select",
    instruction: "@新会话 继续整理材料",
    subject: "@新会话 继续整理材料",
    prediction: {
      bot: "助理",
      confidence: 0.9,
      topic_label: "材料整理",
      reuse_chat_id: "chat-assistant-old",
      reuse_confidence: 0.95,
    },
    now,
  }));
  assert.equal(route.skipped, false);
  assert.equal(route.mode, "new");
  assert.equal(route.chatId, null);
  assert.equal(route.routeMeta.reuseChatId, null);
});

test("非「主」用户：LLM prompt 使用解析出的默认 Bot 名称且不提及不存在的专职 Bot", () => {
  const profiles = botProfiles.loadBotProfiles({ env: setupBots().env });
  const prompt = router.buildRouterPrompt({ profiles, parsed: { instruction: "帮忙整理" }, candidates: [] });
  assert.ok(prompt.system.includes("助理"));
  assert.ok(prompt.system.includes("翻译"));
  for (const forbidden of ["「主」", "投研｜交易执行", "投研｜研究执行", "投研｜周会", "Eggbot", "投研｜数据采集"]) {
    assert.equal(prompt.system.includes(forbidden), false, `prompt 不应写死 ${forbidden}`);
  }
});

test("专职 Bot 角色按名称关键词识别（不依赖固定全名），不存在时禁用对应规则", () => {
  const ctx = setupBots(["调度员", "交易执行专员", "研究执行专员", "周会专员", "Eggbot"], {
    config: { targetBot: "调度员", entryChats: {} },
  });
  let route = routeOnce(ctx, {
    bot: "调度员",
    instruction: "买 500 股 NVDA",
    prediction: {
      bot: "交易执行专员",
      confidence: 0.99,
      is_trade_order: true,
      topic_label: "NVDA",
    },
  }).route;
  assert.equal(route.bot, "交易执行专员");
  assert.equal(route.routeMeta.isTradeOrder, true);

  route = routeOnce(ctx, {
    bot: "调度员",
    instruction: "这个股票还有多大空间",
    prediction: {
      bot: "交易执行专员",
      confidence: 0.99,
      is_trade_order: true,
      topic_label: "空间",
    },
  }).route;
  assert.equal(route.bot, "研究执行专员");
  assert.equal(route.routeMeta.isTradeOrder, false);

  route = routeOnce(ctx, {
    bot: "调度员",
    instruction: "让 Eggbot 建一个 PQC 专题 bot",
    prediction: {
      bot: "调度员",
      confidence: 0.9,
      topic_label: "PQC专题",
      new_bot_signal: "explicit",
    },
  }).route;
  assert.equal(route.bot, "Eggbot");
  assert.equal(route.routeMeta.action, "egg_bot");

  assert.equal(topics.policyForBot("交易执行专员", { mainBot: "调度员" }).kind, "trade");
  assert.equal(topics.policyForBot("研究执行专员", { mainBot: "调度员" }).kind, "research");
  assert.equal(topics.policyForBot("周会专员", { mainBot: "调度员" }).kind, "weekly");
  assert.equal(topics.policyForBot("调度员", { mainBot: "调度员" }).kind, "project");
  assert.equal(topics.policyForBot("助理", { mainBot: "助理" }).kind, "project");
});

test("topics：非「主」默认 Bot 走 project 策略，未归属话题按解析出的 mainBot 记录", () => {
  assert.equal(topics.policyForBot("助理", { mainBot: "助理" }).kind, "project");
  assert.notEqual(topics.policyForBot("主", { mainBot: "助理" }).kind, "project");
  const store = topics.emptyStore();
  const meta = { action: "fallback_main", deliveryAction: "fallback_main", bot: "助理", topicLabel: "杂务话题", mainBot: "助理" };
  topics.applyRouteSuccess(store, {
    routeMeta: meta,
    bot: "助理",
    mainBot: "助理",
    chatId: "m1",
    launched: true,
    mode: "new",
    now: Date.parse("2026-12-16T00:00:00Z"),
  });
  assert.equal(store.topics[0].bot, "助理");
  assert.ok(store.unassigned[topics.topicKey("杂务话题")]);
});

test("非「主」用户 CLI：dry-run、真实发送与 target 都不写死「主」", () => {
  const t = setupCli();
  const dry = t.run(["send", "--dry-run", "--text", "hello"]);
  assert.equal(dry.status, 0, dry.stderr);
  const dryJson = JSON.parse(dry.stdout);
  assert.equal(dryJson.bot, "助理");
  assert.equal(argValue(dryJson.argv, "--worktree"), `path:${t.dirs["助理"]}`);

  const target = t.run(["target"]);
  assert.equal(target.status, 0, target.stderr);
  assert.match(target.stdout, /目标 bot：助理/);

  const real = t.run(["send", "--text", "hello"], { A2ORCA_STUB_CHAT_ID: "chat-assistant-1" });
  assert.equal(real.status, 0, real.stderr);
  const cfg = t.readConfig();
  assert.notEqual(cfg.targetBot, "主");
  assert.equal(cfg.targetBot, "");
  assert.equal(cfg.entryChats["助理"], "chat-assistant-1");
  const launch = t.calls().find((c) => c[0] === "agent" && c[1] === "launch");
  assert.equal(argValue(launch, "--worktree"), `path:${t.dirs["助理"]}`);
  assert.equal(t.outbox()[0].bot, "助理");
});

test("非「主」用户 CLI：配置 targetBot 有效/失效与空 Bot 列表的明确报错", () => {
  const t = setupCli(["助理", "翻译"], { config: { targetBot: "翻译", entryChats: {} } });
  const dry = JSON.parse(t.run(["send", "--dry-run", "--text", "x"]).stdout);
  assert.equal(dry.bot, "翻译");

  const stale = setupCli(["助理", "翻译"], { config: { targetBot: "已删除", entryChats: {} } });
  const staleDry = JSON.parse(stale.run(["send", "--dry-run", "--text", "x"]).stdout);
  assert.equal(staleDry.bot, "助理");

  const empty = setupCli([]);
  const fail = empty.run(["send", "--dry-run", "--text", "x"]);
  assert.notEqual(fail.status, 0);
  assert.notEqual(fail.stdout.trim(), "主");
  assert.match(`${fail.stderr}${fail.stdout}`, /Bot|bot/);
});

test("非「主」用户：配置目标 Bot 作为自动路由兜底，LLM 成功仍可路由到专职 Bot", () => {
  const t = setupCli(["助理", "翻译"], { config: { targetBot: "翻译", entryChats: {} } });
  const fakeCurl = path.join(t.root, "fake-curl");
  const payload = {
    bot: "助理",
    confidence: 0.9,
    topic_label: "杂务",
    is_trade_order: false,
  };
  fs.writeFileSync(
    fakeCurl,
    `#!${process.execPath}\nprocess.stdout.write(JSON.stringify({choices:[{message:{content:${JSON.stringify(
      JSON.stringify(payload)
    )}}}]}));\n`
  );
  fs.chmodSync(fakeCurl, 0o755);
  const r = t.run(
    ["send", "--new-chat", "--from", "app:a2orca", "--text", "> 内容", "--instruction", "随便聊聊", "--title", "聊聊"],
    {
      A2ORCA_ROUTING: "on",
      A2ORCA_CURL: fakeCurl,
      A2ORCA_STUB_SEARCH: JSON.stringify({ ok: true, result: { hits: [] } }),
      A2ORCA_STUB_CHAT_ID: "chat-translate-fallback",
    }
  );
  assert.equal(r.status, 0, r.stderr);
  const launch = t.calls().find((c) => c[0] === "agent" && c[1] === "launch");
  assert.equal(argValue(launch, "--worktree"), `path:${t.dirs["助理"]}`);
  assert.equal(t.outbox()[0].bot, "助理");
});
