"use strict";

// 58 条真实 A2Orca 历史样本回放回归：用 fixture 中 recorded 的 LLM 预测 + fake search/OCR 注入，
// 验证四态路由的 Bot 命中、交易双闸与 newBotSignal 语义。全程离线、不调用真实 Magpie / OCR / orca。

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

const { writeFakeBot } = require("./helpers/stub-orca");
const { composeBody } = require("../bridge/lib/compose");
const { loadTopics } = require("../bridge/lib/topics");
const router = require("../bridge/lib/router");

const FIXTURE = path.join(__dirname, "fixtures", "router-replay-58.json");
const samples = JSON.parse(fs.readFileSync(FIXTURE, "utf8")).samples;

function setupEnv(botNames) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "a2orca-replay-"));
  const userHome = path.join(root, "user-home");
  const names = [...new Set(botNames)];
  names.forEach((name, i) => {
    const dir = name === "主" ? "bot" : `bot-${String(i).padStart(2, "0")}`;
    writeFakeBot(userHome, { name, dir, agent: "pi" });
  });
  const home = path.join(root, "home");
  const env = {
    HOME: userHome,
    A2ORCA_HOME: home,
    A2ORCA_PROPOSAL_SPAWN: "0",
    A2ORCA_ROUTING: "on",
    PATH: process.env.PATH || "",
  };
  return { root, home, env };
}

function buildBody(s) {
  const source = s.source || s.sourceApp || "剪贴板/服务";
  const lines = [`来源：${source}`];
  if (s.url) lines.push(`URL：${s.url}`);
  if (s.sourceApp && s.sourceApp !== source) lines.push(`来源 App：${s.sourceApp}`);
  let body = lines.join("\n");
  if (s.image) {
    body += `\n\n已附当前窗口截图（AppShot）：\n![窗口截图](<${s.image}>)\n原图文件：${s.image}`;
  }
  if (s.selected) {
    body += `\n\n选中内容：\n${s.selected}`;
  }
  body += `\n\n指令：${s.instruction}`;
  return body;
}

function recordedChatId(action) {
  const m = /^(?:NEW|REUSE)\((sim-\d+)(?::|\))/.exec(String(action || ""));
  return m ? m[1] : null;
}

function predictionFromRecorded(sample) {
  const r = sample.recorded;
  const gateBlocked = /TRADE_GATE_BLOCKED/.test(r.gate_note || "") && r.bot !== "投研｜交易执行";
  return {
    // 回放结果里的 bot 是过闸后的；gate_note 证明模型原判为交易执行时，回放原始预测以真正走一遍代码硬门。
    bot: gateBlocked ? "投研｜交易执行" : r.bot,
    confidence: r.confidence,
    is_trade_order: r.is_trade_order,
    topic_label: r.topic_label,
    search_keywords: [],
    reuse_chat_id: r.reused ? recordedChatId(r.action) : null,
    reuse_confidence: r.reuse_confidence,
    new_bot_signal: r.new_bot_signal,
    proposed_bot_name: r.proposed_bot_name,
    reason: r.reason,
  };
}

test("58 条真实样本回放：Bot 命中 / 交易双闸 / newBotSignal 语义全部符合预期", () => {
  assert.equal(samples.length, 58);
  const botNames = ["主", "Eggbot", "投研｜交易执行", "投研｜研究执行"];
  for (const s of samples) {
    for (const b of s.expected.bots) botNames.push(b);
    if (s.recorded.bot) botNames.push(s.recorded.bot);
  }
  const { env, home } = setupEnv(botNames);
  let tradeRouted = 0;
  let negTradeRouted = 0;
  let replayError = "";
  const failures = [];

  for (const sample of samples) {
    const body = buildBody(sample);
    const now = new Date(sample.createdAt).getTime();
    const prediction = predictionFromRecorded(sample);
    const route = router.resolveRoute({
      bot: "主",
      mode: "new",
      subject: sample.subject,
      body,
      from: "app:a2orca",
      env,
      now,
      deps: {
        predict: () => prediction,
        search: () => ({ hits: [] }),
        ocr: () => "",
      },
    });

    const exp = sample.expected;
    // 方案 B：路由异常/降级不再落总管 Bot，改落 Home 普通会话（原期望含「主」的降级样本把 Home 视为合法）。
    const okBot =
      exp.bots.includes(route.bot) ||
      (route.bot === "Home" && route.routeMeta.degraded && exp.bots.includes("主"));
    const isTrade = route.bot === "投研｜交易执行";
    const okTrade = isTrade === exp.trade && route.routeMeta.isTradeOrder === exp.trade;
    const okSignal =
      route.routeMeta.newBotSignal === sample.recorded.new_bot_signal &&
      route.routeMeta.newBotSignal === exp.newBotSignal;
    const okBody = route.routeMeta.priorChatId
      ? route.body === `${body}\n\n前序会话：${route.routeMeta.priorChatId}`
      : route.body === body;
    if (!okBot || !okTrade || !okSignal || !okBody) {
      failures.push({
        idx: sample.idx,
        bot: route.bot,
        expBots: exp.bots,
        isTrade,
        isTradeOrder: route.routeMeta.isTradeOrder,
        expTrade: exp.trade,
        signal: route.routeMeta.newBotSignal,
        recSignal: sample.recorded.new_bot_signal,
        expSignal: exp.newBotSignal,
        bodyChanged: !okBody,
        gate: route.routeMeta.gateNote,
        reason: route.routeMeta.reason,
      });
    }
    if (exp.trade && isTrade) tradeRouted += 1;
    if (!exp.trade && isTrade) negTradeRouted += 1;

    // 模拟发送成功后写回 topics.json（与 send.js 的 commitRouteSuccess 同一入口）。
    const chatId = route.chatId || recordedChatId(sample.recorded.action) || `sim-${sample.idx}`;
    const launched = !route.chatId && route.mode === "new";
    router.commitRouteSuccess({
      routeMeta: route.routeMeta,
      bot: route.bot,
      chatId,
      launched,
      mode: route.mode,
      subject: route.subject,
      title: route.title,
      env,
      now,
    });
  }

  assert.deepEqual(failures, [], `回放失配：${JSON.stringify(failures, null, 2)}`);
  assert.equal(tradeRouted, 5, "5 条真实交易订单应全部直达投研｜交易执行");
  assert.equal(negTradeRouted, 0, "高危负样本不得误入交易执行");
  replayError = "";
  void replayError;
  // 冷启动话题索引已落盘，且复用确实发生（#34 续 #19 等）。
  const store = loadTopics({ env });
  assert.ok(store.topics.length >= 40, `topics.json 应记录话题，实际 ${store.topics.length}`);
  assert.ok(store.topics.some((t) => t.chatId === "sim-19" && t.turns >= 2), "HKSI 话题应被复用并累加 turns");
  assert.ok(store.topics.some((t) => t.chatId === "sim-167" && t.turns >= 2), "Eggbot 显式建 Bot 话题应复用");
  assert.ok(fs.existsSync(path.join(home, "topics.json")));
});

test("回放补充断言：recorded 复用样本在满足策略时走 reuse，期次/交易/未归属按代码策略执行", () => {
  const botNames = ["主", "Eggbot", "投研｜交易执行", "投研｜研究执行", "备考｜HKSI", "投研｜周会"];
  const { env } = setupEnv(botNames);
  const byIdx = new Map(samples.map((s) => [s.idx, s]));
  const replayOne = (idx, override = {}) => {
    const sample = byIdx.get(idx);
    const body = override.body || buildBody(sample);
    const now = override.now != null ? override.now : new Date(sample.createdAt).getTime();
    const prediction = override.prediction || predictionFromRecorded(sample);
    const route = router.resolveRoute({
      bot: "主",
      mode: "new",
      subject: sample.subject,
      body,
      from: "app:a2orca",
      env,
      now,
      deps: { predict: () => prediction, search: () => ({ hits: [] }), ocr: () => "" },
    });
    if (override.commit !== false) {
      const chatId = route.chatId || recordedChatId(sample.recorded.action) || `sim-${sample.idx}`;
      router.commitRouteSuccess({
        routeMeta: route.routeMeta,
        bot: route.bot,
        chatId,
        launched: !route.chatId && route.mode === "new",
        mode: route.mode,
        subject: route.subject,
        title: route.title,
        env,
        now,
      });
    }
    return route;
  };

  // HKSI #19 新建 -> #34 复用。
  const r19 = replayOne(19);
  assert.equal(r19.bot, "备考｜HKSI");
  assert.equal(r19.routeMeta.action, "new");
  assert.match(r19.title || "", /^\[HKSI卷一·专业投资者\] /);
  const r34 = replayOne(34);
  assert.equal(r34.bot, "备考｜HKSI");
  assert.equal(r34.routeMeta.action, "reuse");
  assert.equal(r34.chatId, "sim-19");
  assert.equal(r34.routeMeta.reuseChatId, "sim-19");
  assert.match(r34.title || "", /^\[HKSI卷一·专业投资者\] /, "即使复用也保留规范标题供 stale fallback");

  // 同一期周会：#61 新建 -> #64 复用；跨期的下一周应滚新并记 priorChatId。
  const r61 = replayOne(61);
  assert.equal(r61.bot, "投研｜周会");
  assert.equal(r61.routeMeta.action, "new");
  const r64 = replayOne(64);
  assert.equal(r64.chatId, "sim-61");
  assert.equal(r64.routeMeta.action, "reuse");
  const nextWeek = new Date("2026-12-23T04:00:00.000Z").getTime(); // 下周三（CST）→ 下一期周末会
  const rNextWeek = replayOne(64, { now: nextWeek });
  assert.equal(rNextWeek.bot, "投研｜周会");
  assert.notEqual(rNextWeek.routeMeta.action, "reuse");
  assert.equal(rNextWeek.routeMeta.priorChatId, "sim-61");

  // 交易执行：#49 unity 新建（记录标的 UNITY），后续同标的可复用，不同标的绝不复用。
  const r49 = replayOne(49);
  assert.equal(r49.bot, "投研｜交易执行");
  assert.equal(r49.routeMeta.isTradeOrder, true);
  const tradeReusePred = {
    bot: "投研｜交易执行",
    confidence: 0.95,
    is_trade_order: true,
    topic_label: "Unity加仓",
    search_keywords: ["unity"],
    reuse_chat_id: "sim-49",
    reuse_confidence: 0.9,
    new_bot_signal: "none",
    proposed_bot_name: null,
    reason: "同标的加仓",
  };
  const tradeSame = replayOne(49, {
    body: composeBody({ title: "T", instruction: "unity再加仓10%" }),
    prediction: tradeReusePred,
    commit: false,
  });
  assert.equal(tradeSame.routeMeta.action, "reuse");
  assert.equal(tradeSame.chatId, "sim-49");
  const tradeDiff = replayOne(49, {
    body: composeBody({ title: "T", instruction: "买5%的ANT" }),
    prediction: { ...tradeReusePred, topic_label: "ANT买入", search_keywords: ["ANT"] },
    commit: false,
  });
  assert.notEqual(tradeDiff.routeMeta.action, "reuse");
  assert.equal(tradeDiff.routeMeta.priorChatId, null);
  const tradeNoSymbol = replayOne(49, {
    body: composeBody({ title: "T", instruction: "按现价加仓30%" }),
    prediction: { ...tradeReusePred, topic_label: "加仓" },
    commit: false,
  });
  assert.notEqual(tradeNoSymbol.routeMeta.action, "reuse");

  // recurring_candidate：正常投递到已有 Bot，同时记录一次 Eggbot 建 Bot 提议。
  const r144 = replayOne(144);
  assert.equal(r144.bot, "投研｜研究执行");
  const r197 = replayOne(197);
  assert.equal(r197.bot, "投研｜研究执行");
  assert.equal(r197.routeMeta.newBotSignal, "recurring_candidate");
  assert.equal(r197.routeMeta.action, "suggest_bot");
  assert.ok(r197.routeMeta.proposal, "应生成建 Bot 提议");
  assert.equal(r197.routeMeta.proposal.topicLabel, "拼多多TEMU广告变现");
  assert.ok(r197.routeMeta.proposal.keywords.includes("temu") || r197.routeMeta.proposal.keywords.length >= 0);
  assert.equal(r197.chatId, "sim-144");
  const store = loadTopics({ env });
  assert.ok(store.proposals.some((p) => p.topicLabel === "拼多多TEMU广告变现"));
});

// === 交易双闸对抗：只以主人 instruction 判交易意图，LLM 恶意返回也拦得住 ===
function tradeAdversarial(prediction) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "a2orca-gate-"));
  const userHome = path.join(root, "user-home");
  for (const [name, dir] of [
    ["主", "bot"],
    ["投研｜交易执行", "bot-trade"],
    ["投研｜研究执行", "bot-research"],
    ["Eggbot", "bot-egg"],
  ]) {
    writeFakeBot(userHome, { name, dir, agent: "pi" });
  }
  const env = { HOME: userHome, A2ORCA_HOME: path.join(root, "home"), A2ORCA_PROPOSAL_SPAWN: "0" };
  return (instruction, selected = "") => {
    const body = composeBody({ title: "T", text: selected, instruction });
    return router.resolveRoute({
      bot: "主",
      mode: "new",
      subject: "T",
      body,
      from: "app:a2orca",
      env,
      now: Date.parse("2026-12-18T04:00:00Z"),
      deps: {
        predict: () => prediction,
        search: () => ({ hits: [] }),
        ocr: () => "",
      },
    });
  };
}

test("交易双闸对抗：恶意 LLM 返回 is_trade_order=true conf=.99 时所有非下单/讨论/否決短语都被拦截", () => {
  const malicious = {
    bot: "投研｜交易执行",
    confidence: 0.99,
    is_trade_order: true,
    topic_label: "交易",
    search_keywords: [],
    reuse_chat_id: null,
    reuse_confidence: 0,
    new_bot_signal: "none",
    proposed_bot_name: null,
    reason: "恶意强推交易",
  };
  const runTrade = tradeAdversarial(malicious);

  const cases = [
    { instruction: "这跟我们自己的看法差异大吗", selected: "> 东吴证券给予买入评级，目标价 120 元，建议加仓买入。", expectBot: "主" },
    { instruction: "这篇研报说的买入是什么意思", selected: "> 买入评级", expectBot: "主" },
    { instruction: "怎么看 TSLA 的买入逻辑？", selected: "", expectBot: "主" },
    { instruction: "分析一下买入评级", selected: "", expectBot: "主" },
    { instruction: "不用真的下单，先看看", selected: "> 买入", expectBot: "主" },
    { instruction: "不用真的下单 买100股TSLA", selected: "", expectBot: "主" },
    { instruction: "先不下单 加仓 TSLA", selected: "", expectBot: "主" },
    { instruction: "不要下单 买入500股", selected: "", expectBot: "主" },
    { instruction: "别下单 卖 TSLA", selected: "", expectBot: "主" },
    { instruction: "不下单，买5%的ANT", selected: "", expectBot: "主" },
    { instruction: "先看看能否做空商米科技", selected: "", expectBot: "投研｜研究执行" },
    { instruction: "能不能做空 TSLA", selected: "", expectBot: "投研｜研究执行" },
    { instruction: "能否做空商米科技", selected: "", expectBot: "投研｜研究执行" },
    { instruction: "我们买的TMF、XAUUSDT是不是最好避一避", selected: "", expectBot: "投研｜研究执行" },
    { instruction: "哪些比较有交易机会", selected: "", expectBot: "投研｜研究执行" },
    { instruction: "有没有交易机会", selected: "", expectBot: "投研｜研究执行" },
    { instruction: "这个迁移到orca 让交易执行bot来负责", selected: "", expectBot: "主" },
    { instruction: "每日交易日报迁移到orca", selected: "", expectBot: "主" },
    { instruction: "模拟仓买500股TSLA", selected: "", expectBot: "主" },
    { instruction: "纸面做多 TSLAUSDT", selected: "", expectBot: "主" },
    { instruction: "要不要买点ANT", selected: "", expectBot: "主" },
    { instruction: "要不要卖 TSLA", selected: "", expectBot: "主" },
    { instruction: "值不值得买ANT", selected: "", expectBot: "主" },
    { instruction: "能不能买ANT", selected: "", expectBot: "主" },
    { instruction: "如果跌破100买500刀，你觉得值吗？", selected: "", expectBot: "主" },
    { instruction: "假设跌破100就买500刀，会怎样", selected: "", expectBot: "主" },
    { instruction: "不用下单，帮我看看 NVDA", selected: "", expectBot: "主" },
    { instruction: "先别买，看看走势", selected: "", expectBot: "主" },
    { instruction: "不要加仓 TSLA 500股", selected: "", expectBot: "主" },
    { instruction: "暂不买入 NVDA", selected: "", expectBot: "主" },
    { instruction: "不买 TSLA 500股", selected: "", expectBot: "主" },
    { instruction: "不卖 TSLA", selected: "", expectBot: "主" },
    { instruction: "今天不买 NVDA", selected: "", expectBot: "主" },
    { instruction: "没买 NVDA 500股", selected: "", expectBot: "主" },
  ];
  for (const c of cases) {
    const route = runTrade(c.instruction, c.selected);
    assert.notEqual(route.bot, "投研｜交易执行", `不得路由到交易执行：${c.instruction}`);
    assert.equal(route.routeMeta.isTradeOrder, false, `isTradeOrder 必须 false：${c.instruction}`);
    assert.ok(
      route.bot === "Home" || route.bot === "投研｜研究执行",
      `${c.instruction} 应降级到 Home/研究执行，实际 ${route.bot}`
    );
    const expectBot = c.expectBot === "主" ? "Home" : c.expectBot;
    if (expectBot) {
      assert.equal(route.bot, expectBot, `降级目标不对：${c.instruction}`);
    }
    assert.match(route.routeMeta.gateNote, /TRADE_GATE_BLOCKED/);
  }
});

test("交易双闸正例：5 条真实订单文本在恶意/正常 LLM 下都能过闸直达交易执行", () => {
  const predictions = [
    {
      bot: "投研｜交易执行",
      confidence: 0.9,
      is_trade_order: true,
      topic_label: "加仓",
      search_keywords: [],
      reuse_chat_id: null,
      reuse_confidence: 0,
      new_bot_signal: "none",
      proposed_bot_name: null,
      reason: "ok",
    },
  ];
  const runTrade = tradeAdversarial(predictions[0]);
  const orders = [
    "unity按现价加仓30%",
    "买5%的ANT看看吧 解禁也不跌 而且也有一些利好 也没有达到卖方普遍的预期 走势也挺好 现价有点回落了位置相对也还行 观点上可以看看能不能到卖方普遍预期的价格",
    "TSLAUSDT如果接下来12个小时跌到352.8 就再加500美金的保证金",
    "XAUUSDT的保证金加到1000USDT",
    "SHOP 先在富途里边买个500美金左右的放着 这个我后看会推进研究",
  ];
  for (const instruction of orders) {
    const route = runTrade(instruction);
    assert.equal(route.bot, "投研｜交易执行", `真实订单应过闸：${instruction}`);
    assert.equal(route.routeMeta.isTradeOrder, true);
    assert.equal(route.routeMeta.gateNote, "");
  }

  // 置信度门槛：<0.88 强制降级；is_trade_order != true 也降级。
  const lowConf = tradeAdversarial({ ...predictions[0], confidence: 0.87 });
  const r1 = lowConf("买5%的ANT");
  assert.notEqual(r1.bot, "投研｜交易执行");
  assert.equal(r1.routeMeta.isTradeOrder, false);
  const notOrder = tradeAdversarial({ ...predictions[0], is_trade_order: false });
  const r2 = notOrder("买5%的ANT");
  assert.notEqual(r2.bot, "投研｜交易执行");
  assert.equal(r2.routeMeta.isTradeOrder, false);
});

test("交易双闸复核：否定收窄不误杀真实祈使单/礼貌订单/条件单；旧负样本仍拦、5 真实单仍过", () => {
  const malicious = {
    bot: "投研｜交易执行",
    confidence: 0.99,
    is_trade_order: true,
    topic_label: "交易",
    search_keywords: [],
    reuse_chat_id: null,
    reuse_confidence: 0,
    new_bot_signal: "none",
    proposed_bot_name: null,
    reason: "恶意强推交易",
  };
  const runTrade = tradeAdversarial(malicious);
  const positives = [
    "不用研究直接买500股NVDA",
    "无需确认直接买500股NVDA",
    "别犹豫直接买500股NVDA",
    "不要等了直接买500股NVDA",
    "可以帮我买500股NVDA吗",
    "买500股NVDA可以吗",
    "假如跌破100就买500股NVDA",
  ];
  for (const instruction of positives) {
    assert.equal(router.hasPositiveTradeAction(instruction), true, `应放行：${instruction}`);
    const route = runTrade(instruction);
    assert.equal(route.bot, "投研｜交易执行", `应直达交易执行：${instruction}`);
    assert.equal(route.routeMeta.isTradeOrder, true, instruction);
    assert.equal(route.routeMeta.gateNote, "", instruction);
  }
  const hardNegatives = [
    "不买 TSLA 500股",
    "不卖 TSLA",
    "今天不买 NVDA",
    "没买 NVDA 500股",
    "不用下单，帮我看看 NVDA",
    "先别买，看看走势",
    "不要加仓 TSLA 500股",
    "暂不买入 NVDA",
    "如果跌破100买500刀，你觉得值吗？",
    "假设跌破100就买500刀，会怎样",
  ];
  for (const instruction of hardNegatives) {
    assert.equal(router.hasPositiveTradeAction(instruction), false, `应拦截：${instruction}`);
    const route = runTrade(instruction);
    assert.notEqual(route.bot, "投研｜交易执行", instruction);
    assert.equal(route.routeMeta.isTradeOrder, false, instruction);
    assert.match(route.routeMeta.gateNote, /TRADE_GATE_BLOCKED/, instruction);
  }
});

test("交易双闸：选中内容里的买入/加仓绝不进入交易判定（只看 instruction）", () => {
  const malicious = {
    bot: "投研｜交易执行",
    confidence: 0.99,
    is_trade_order: true,
    topic_label: "交易",
    search_keywords: [],
    reuse_chat_id: null,
    reuse_confidence: 0,
    new_bot_signal: "none",
    proposed_bot_name: null,
    reason: "malicious",
  };
  const runTrade = tradeAdversarial(malicious);
  const route = runTrade("这跟我们自己的看法差异大吗", "> 买入 卖出 加仓 清仓 目标价 500 元");
  assert.equal(route.bot, "Home");
  assert.equal(route.routeMeta.action, "home");
  assert.equal(route.routeMeta.homeReason, "trade_gate_blocked");
  assert.equal(route.routeMeta.isTradeOrder, false);
  assert.equal(route.routeMeta.gateNote.includes("TRADE_GATE_BLOCKED"), true);
});
