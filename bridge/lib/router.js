"use strict";

// A2Orca 按话题自动路由 Phase 1。
// 同步实现（保持 send.js 同步 API）：按需 OCR（本机 Vision）→ 双源召回（本地 topics + orca search）
// → Magpie 轻量分类 → 代码硬门（交易双闸 + 五类话题复用策略 + 置信度门槛）→ 四态决策。
// 任何阶段失败/超时/低置信都静默退回原有通道，不阻塞、不丢单；正文不追加任何路由提示。

const crypto = require("node:crypto");
const fs = require("node:fs");
const path = require("node:path");
const { spawnSync, spawn } = require("node:child_process");

const { loadBotProfiles, resolveDefaultBotName, resolveAvailableBot } = require("./bot-profiles");
const { resolveDefaultBot, trimBotName } = require("./default-bot");
const { readConfig } = require("./config");
const { findOrca, runOrcaJson } = require("./orca");
const topics = require("./topics");
const { shouldUseOCR, recognizeImage, DEICTIC_RE } = require("./ocr");
const { resolveHomeTarget } = require("./home-workspace");
const routerHealth = require("./router-health");

// 专职 Bot 只按名称关键词/模式识别，不依赖固定全名；不存在对应 Bot 时角色为 null。
// 兼容 Jerome 现有命名（投研｜交易执行 / 研究执行 / 周会 / Eggbot 等）。
const BOT_ROLE_PATTERNS = {
  trade: /交易执行|交易助手|交易员/i,
  research: /研究执行|研究助手|研究员/i,
  weekly: /周会/,
  assistant: /egg\s*bot|建\s*bot/i,
  dataCapture: /数据采集/,
  dataSentinel: /数据哨兵/,
  sessionSentinel: /会话哨兵/,
  autoSentinel: /自动化哨兵/,
  exam: /备考|HKSI/i,
  contest: /参赛/,
  a2orca: /a2orca/i,
  quant: /量化/,
};

function resolveBotRoles(profiles = [], mainBot = "") {
  const main = String(mainBot == null ? "" : mainBot).trim();
  const names = (Array.isArray(profiles) ? profiles : [])
    .map((p) => (typeof p === "string" ? p : p && p.name))
    .map((name) => String(name == null ? "" : name).trim())
    .filter((name) => name && name !== main);
  const pick = (pattern) => names.find((name) => pattern.test(name)) || null;
  const roles = {};
  for (const [role, pattern] of Object.entries(BOT_ROLE_PATTERNS)) {
    roles[role] = pick(pattern);
  }
  return roles;
}

const ROUTE_TOTAL_BUDGET_MS = 6000;
const OCR_BUDGET_MS = 1200;
const SEARCH_BUDGET_MS = 800;
const LLM_BUDGET_MS = 4000;
const ROUTE_BUDGET_MARGIN_MS = 100;
const ROUTED_TITLE_MAX = 80;
const SEARCH_LIMIT = 20;
const MAX_LLM_CANDIDATES = 15;
const REUSE_CONFIDENCE_MIN = 0.72;
const LOW_CONFIDENCE_MIN = 0.60;
const TRADE_CONFIDENCE_MIN = 0.88;

const MAGPIE_DEFAULT_URL = "http://127.0.0.1:3425/v1/chat/completions";
// 2026-12-24 切到 opendesign/* 后 Magpie 把 Open Design 关掉了（off:true），每次 404 约 2ms 速败。
// 现改为实测可用的三家模型；失败自动降级下一家。
// 模型链优先级：A2ORCA_ROUTER_MODELS（逗号分隔） > config.json.routerModels > 默认三家。
const MODEL_CHAIN = [
  "volcengine/deepseek-v4.1-flash-1214",
  "omp-pass/deepseek/deepseek-v4.1-flash",
  "fireworks-nexus/accounts/fireworks/routers/deepseek-v4p1-flash-1214-ultrafast",
];
const MODEL_ID_RE = /^[A-Za-z0-9._/-]{1,160}$/;
const HOME_TARGET_NAME = "Home";
const HOME_PREDICTION_NAMES = new Set([
  "home",
  "__home__",
  "Home 普通会话",
  "普通会话",
  "原生普通会话",
]);

function parseModelList(value) {
  let raw = value;
  if (typeof raw === "string") raw = raw.split(",");
  if (!Array.isArray(raw)) return [];
  const out = [];
  for (const item of raw) {
    const model = String(item == null ? "" : item).trim();
    if (!model || !MODEL_ID_RE.test(model)) continue;
    if (!out.includes(model)) out.push(model);
  }
  return out;
}

function resolveModelChain(env = process.env, config = undefined) {
  const envList = parseModelList(env && env.A2ORCA_ROUTER_MODELS);
  if (envList.length) return envList;
  let cfg = config;
  if (cfg === undefined) {
    // 兼容外部直接调用：只有带显式 HOME/A2ORCA_HOME 的环境才读配置，避免空对象读到真实用户配置。
    if (env && (env.A2ORCA_HOME || env.HOME)) {
      try {
        cfg = readConfig({ env });
      } catch {
        cfg = null;
      }
    } else {
      cfg = null;
    }
  }
  const configList = parseModelList(cfg && cfg.routerModels);
  if (configList.length) return configList;
  return MODEL_CHAIN.slice();
}

// 只记录长度与不可逆哈希摘要，绝不把模型输出/用户正文写进路由日志或故障总线。
function contentDigestSummary(text) {
  const s = String(text == null ? "" : text);
  const digest = crypto.createHash("sha256").update(s).digest("hex").slice(0, 16);
  return `len=${s.length} sha256=${digest}`;
}

function isHomePredictionName(name) {
  const text = String(name == null ? "" : name).trim();
  if (!text) return false;
  return HOME_PREDICTION_NAMES.has(text) || HOME_PREDICTION_NAMES.has(text.toLowerCase());
}

const TRADE_ACTION_WORDS =
  "买|卖|加仓|减仓|平仓|清仓|建仓|开仓|做多|做空|下单|撤单|挂单|补仓|保证金|条件单|成交|止损|止盈|开空|开多";
// 否定祈使句（如「不用下单，帮我看看 NVDA」「先别买」「不要加仓 TSLA 500股」「暂不买入」）不得当成下单。
// 否定与动作之间只允许明确否定副词（如「别再买」「不要盲目买」）；
// 不能跨「不用研究直接买」「无需确认直接买」「别犹豫直接买」「不要等了直接买」这类真实祈使单。
const TRADE_ORDER_NEGATION_RE = new RegExp(
  `(?:(?:不用|不需要|不要|无需|不必|没必要|(?:先|暂|暂时)不(?:要)?|(?<![特区类级识])别)(?:再|急着|着急|盲目|轻易|随便|冲动|多|太)*(?:${TRADE_ACTION_WORDS}))`
);
// 光杆否定（不买/不卖/没买…）；排除「要不要买/能不能买/值不值买/是不是」里的「不」。
const TRADE_BARE_NEGATION_RE = new RegExp(
  `(?<![要能值是])不(?:再)?(?:急着|盲目|轻易|随便)?(?:${TRADE_ACTION_WORDS})|没(?:有)?(?:买|卖|下单)`
);
// 与 Eggbot replay_router_exp.py 的 TRADE_NEGATION_RE 对齐，并纳入通用否定祈使形态与光杆否定。
const TRADE_NEGATION_RE = new RegExp(
  `(?:不用真的下单|不真的下单|先不下单|不要下单|别下单|不下单|先看看能否做空|能不能做空|能否做空|是不是最好避一避|要不要买|要不要卖|值不值得买|能不能买|有没有交易机会|比较有交易机会|模拟仓|纸面|迁移到orca|每日交易日报|${TRADE_ORDER_NEGATION_RE.source}|${TRADE_BARE_NEGATION_RE.source})`
);
const TRADE_ACTION_RE = new RegExp(`(?:${TRADE_ACTION_WORDS})`);
// 明确带数量/价格/保证金的祈使表达（用于区分真实订单与纯讨论；5 条真实订单全部命中）。
const STRONG_ORDER_RE = new RegExp(
  `(?:(?:${TRADE_ACTION_WORDS})[^。；;\\n]{0,12}\\d|\\d[^。；;\\n]{0,10}(?:${TRADE_ACTION_WORDS}))`
);
// 仅在「没有强订单形态」时拦截问句/讨论/评级讨论，避免误杀「买5%的ANT 后续再研究」。
const TRADE_DISCUSSION_RE =
  /怎么看|怎么看待|如何看|看下|分析|讨论|研究|观点|看法|差异|评级|逻辑|是否|该不该|用不用|买不买|卖不卖|值不值|什么|意思|[?？]|吗/;
// 问句即使命中强订单形态（如「如果跌破100买500刀，你觉得值吗？」）也不能放行。
// 条件单（「假如跌破100就买500股NVDA」）不再被假设词一票否决，交由 LLM is_trade_order 判断。
// 礼貌祈使订单（帮我/请/麻烦 + 数量动作，或「买500股NVDA可以吗」）放行；真问句仍拦。
const TRADE_QUESTION_RE =
  /[?？]|吗|该不该|要不要|值不值|是否值得|怎么看|怎么看待|如何看|怎么样|怎样|你觉得/;
const TRADE_HARD_QUESTION_RE =
  /该不该|要不要|值不值|是否值得|怎么看|怎么看待|如何看|怎么样|怎样|你觉得/;
const TRADE_POLITE_ORDER_RE = new RegExp(
  `(?:(?:帮我|帮忙|请|麻烦)[^。！？\\n]{0,12}(?:${TRADE_ACTION_WORDS})[^。！？\\n]{0,12}\\d|(?:${TRADE_ACTION_WORDS})[^。！？\\n]{0,12}\\d[^。！？\\n]{0,12}(?:可以吗|行吗|好吗)[?？]?$)`
);

function clamp01(value) {
  const n = Number(value);
  if (!Number.isFinite(n)) return 0;
  return Math.max(0, Math.min(1, n));
}

function safeIso(value, fallbackMs) {
  const ms = topics.toMs(value);
  if (ms != null) return new Date(ms).toISOString();
  return new Date(fallbackMs != null ? fallbackMs : Date.now()).toISOString();
}

function normalizeNow(now) {
  if (typeof now === "function") {
    const v = now();
    const ms = topics.toMs(v);
    return ms == null ? Date.now() : ms;
  }
  const ms = topics.toMs(now);
  return ms == null ? Date.now() : ms;
}

function hasPositiveTradeAction(instruction) {
  const text = String(instruction == null ? "" : instruction);
  // 研报里的「买入评级/买入逻辑」等名词不算下单动作词。
  const stripped = text.replace(
    /买入评级|卖出评级|增持评级|减持评级|评级|买入逻辑|卖出逻辑|买入理由|卖出理由|买入建议|卖出建议|增持建议|减持建议|研报原文|研报/g,
    " "
  );
  if (!TRADE_ACTION_RE.test(stripped)) return false;
  if (TRADE_NEGATION_RE.test(text)) return false;
  if (TRADE_QUESTION_RE.test(text)) {
    const polite = TRADE_POLITE_ORDER_RE.test(text) && !TRADE_HARD_QUESTION_RE.test(text);
    if (!polite) return false;
  }
  if (STRONG_ORDER_RE.test(text)) return true;
  if (TRADE_DISCUSSION_RE.test(text)) return false;
  return true;
}

const NEGATED_EXPLICIT_RE =
  /(?:不用|不需要|不要|别|无需|不必|没必要|先不|暂不)[^。！？，,;；\n]{0,20}(?:建|创建|搭建|新建|安排)/i;

// 单独「长期/持续/每次/每天」不算 recurring 证据，必须是周期词 + 跟踪/盯/自动化/bot 意图组合。
const RECURRING_INTENT_RE =
  /(?:每周|每天|每日|每月|定期|长期|持续|每次|周度|按周)[^。！？\n]{0,24}(?:盯|跟踪|追踪|关注|更新|检查|巡检|自动化|建\s*bot|bot)|(?:盯|跟踪|追踪|关注|更新|检查|巡检|自动化|建\s*bot|bot)[^。！？\n]{0,24}(?:每周|每天|每日|每月|定期|长期|持续|每次|周度|按周)/;

// 询问/介绍「怎么建 bot」「搭建流程」「需要什么权限」不是显式建 Bot 请求。
// 不排除单字「吗」：#170「安排专门的bot来盯吗」仍是 explicit 指令。
const EXPLICIT_INFO_QUESTION_RE =
  /怎么|如何|为什么|为何|介绍|流程|步骤|需要什么|有什么|什么|多少|哪些/;

function escapeRegExp(value) {
  return String(value).replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

function detectExplicitBotRequest(instruction, opts = {}) {
  const s = String(instruction == null ? "" : instruction);
  if (!s.trim()) return false;
  if (NEGATED_EXPLICIT_RE.test(s)) return false;
  if (EXPLICIT_INFO_QUESTION_RE.test(s)) return false;
  const assistantName = String((opts && opts.assistantName) || "").trim();
  const namedAssistant = assistantName
    ? new RegExp(
        `(?:让|叫|找|给)\\s*${escapeRegExp(assistantName)}(?:来)?[^。！？\\n]{0,40}(?:建|创建|搭建|开|安排)`,
        "i"
      ).test(s)
    : false;
  return (
    namedAssistant ||
    /(?:建|创建|搭建|新建)[^。！？\n]{0,20}bot/i.test(s) ||
    /安排(?:一个)?专门的?[^。！？\n]{0,20}bot/i.test(s) ||
    /专门的?[^。！？\n]{0,20}(?:研究|盯|跟踪)[^。！？\n]{0,15}bot/i.test(s) ||
    /给专门的?[^。！？\n]{0,20}bot/i.test(s) ||
    /(?:让|给)\s*专门的?[^。！？\n]{0,20}bot/i.test(s)
  );
}

// ---------------------------------------------------------------------------
// 正文解析 / 显式覆盖
// ---------------------------------------------------------------------------
function parseComposedBody(body, subject) {
  const text = String(body == null ? "" : body);
  const subjectText = String(subject == null ? "" : subject).trim();
  const pick = (re) => {
    const m = text.match(re);
    return m ? String(m[1] || "").trim() : "";
  };
  const source = pick(/^来源：([^\n]+)/m);
  const sourceApp = pick(/^来源 App：([^\n]+)/m);
  const url = pick(/^URL：([^\n]+)/m);
  const images = [];
  const imgRe = /原图文件：([^\n]+)/g;
  let m;
  while ((m = imgRe.exec(text))) {
    const p = String(m[1] || "").trim();
    if (p) images.push(p);
  }
  const image = images[0] || "";
  let instruction = subjectText;
  const idx = text.lastIndexOf("指令：");
  if (idx >= 0) {
    const tail = text.slice(idx + "指令：".length).trim();
    if (tail) instruction = tail;
  }

  // 按 composeBody 的固定区块顺序从后往前剥离真实尾部区块，避免窗口文字里的
  // `\n\n指令：/文件：/选中内容…：` 同形标题把正文截断或误当成真实选中内容。
  const instrBlockIdx = text.lastIndexOf("\n\n指令：");
  let block = instrBlockIdx >= 0 ? text.slice(0, instrBlockIdx) : text;
  // 真实文件块由 CLI 归一化成绝对路径（- /... 或 - ~/...）；窗口文字末尾的伪 `- x` 不能当成真实文件块。
  const filesSuffix = block.match(/\n\n文件：\n(?:- (?:\/|~\/|\.{1,2}\/)[^\n]*(?:\n|$))+$/);
  if (filesSuffix) block = block.slice(0, filesSuffix.index);
  // 带截图时 composeBody 的真实选中块标题固定为 `选中内容（重点强调）：`；不带截图才是 `选中内容：`。
  // 超长选中（>MAX_SELECTION）会在引用行后附 `\n\n（原文共 N 字，只送前 M 字）`，解析时必须把附注一起匹配并保留。
  const selectedHeading = images.length ? "选中内容（重点强调）：" : "选中内容：";
  const selectedSuffix = block.match(
    new RegExp(
      "\\n\\n(" +
        escapeRegExp(selectedHeading) +
        "\\n(?:> [^\\n]*(?:\\n|$))+(?:\\n（原文共 \\d+ 字，只送前 \\d+ 字）)?)$"
    )
  );
  let selected = "";
  if (selectedSuffix) {
    selected = selectedSuffix[1].split("\n").slice(1).join("\n").trim();
    block = block.slice(0, selectedSuffix.index);
  }

  // AppShot 已附带的窗口文字（AX / AX+OCR / OCR / 视觉模型）；用于路由时复用，避免重复跑 Python Vision OCR。
  // 只在真实 AppShot 块内取第一个行首锚定的 `窗口文字（…）：\n` 到该块末尾；没有 AppShot 块时绝不误匹配普通正文。
  const windowText = (() => {
    const appshotMatch = block.match(/(?:^|\n\n)已附当前窗口截图（AppShot）：/);
    if (!appshotMatch) return "";
    const afterAppshot = block.slice(appshotMatch.index);
    const heading = afterAppshot.match(/(?:^|\n)窗口文字（[^）\n]*）：\n/);
    if (!heading) return "";
    const contentStart = heading.index + heading[0].length;
    return String(afterAppshot.slice(contentStart) || "").trim();
  })();
  return { source, sourceApp, url, selected, image, images, windowText, instruction };
}

function parseOverrides(instruction, profiles = []) {
  const original = String(instruction == null ? "" : instruction);
  let working = original.replace(/^\s+/, "");
  const tokens = [];
  let bot = null;
  let newChat = false;
  for (;;) {
    const m = working.match(/^@([^\s@]+)(?:\s+|$)/);
    if (!m) break;
    const word = m[1];
    let consumed = false;
    if (word === "新会话") {
      newChat = true;
      consumed = true;
    } else {
      const lower = word.toLowerCase();
      const found =
        profiles.find((p) => p && p.name === word) ||
        profiles.find((p) => p && String(p.name || "").toLowerCase() === lower);
      if (found) {
        bot = found.name;
        consumed = true;
      }
    }
    if (!consumed) break;
    tokens.push(`@${word}`);
    working = working.slice(m[0].length);
  }
  if (!tokens.length) {
    return { instruction: original, bot: null, newChat: false, tokens: [] };
  }
  return { instruction: working.replace(/^\s+/, ""), bot, newChat, tokens };
}

function stripOverridesFromSubject(subject, profiles = []) {
  const raw = String(subject == null ? "" : subject);
  const m = raw.match(/^((?:\[[^\]]+\]\s*)*)([\s\S]*)$/);
  const prefix = m ? m[1] || "" : "";
  const rest = m ? m[2] || "" : raw;
  const over = parseOverrides(rest, profiles);
  if (!over.tokens.length) return raw;
  return `${prefix}${over.instruction}`.trim();
}

function replaceInstructionTail(body, originalInstruction, newInstruction) {
  const text = String(body == null ? "" : body);
  const idx = text.lastIndexOf("指令：");
  if (idx < 0) return null;
  const tail = text.slice(idx + "指令：".length);
  const orig = String(originalInstruction == null ? "" : originalInstruction).trim();
  if (!orig || tail.trim() !== orig) return null;
  return `${text.slice(0, idx + "指令：".length)}${newInstruction}`;
}

function summarizeCore({ subject, instruction }) {
  let s = String(subject == null ? "" : subject).trim();
  s = s.replace(/^\[(?:入口|新会话)\]\s*/i, "").trim();
  if (!s || s === "未命名") {
    s = String(instruction == null ? "" : instruction).replace(/\s+/g, " ").trim();
  }
  return s || "未命名";
}

function buildRoutedTitle({ topicLabel, subject, instruction }) {
  const label = String(topicLabel == null ? "" : topicLabel).trim();
  if (!label) return null;
  const prefix = `[${label}] `;
  const core = summarizeCore({ subject, instruction });
  const chars = Array.from(`${prefix}${core}`);
  if (chars.length <= ROUTED_TITLE_MAX) return chars.join("");
  return chars.slice(0, ROUTED_TITLE_MAX).join("");
}

// ---------------------------------------------------------------------------
// LLM prompt / payload / response
// ---------------------------------------------------------------------------
function normalizeKeywords(value) {
  const list = Array.isArray(value) ? value : value == null ? [] : [value];
  const out = [];
  for (const item of list) {
    const s = String(item == null ? "" : item).trim();
    if (s && !out.includes(s)) out.push(s);
  }
  return out;
}

function buildRouterPrompt({
  profiles = [],
  parsed = {},
  ocrText = "",
  candidates = [],
  mainBot = undefined,
  roles = null,
  env = null,
} = {}) {
  const profileList = Array.isArray(profiles) ? profiles.filter((p) => p && p.name) : [];
  let resolvedMain = String(mainBot == null ? "" : mainBot).trim();
  if (!resolvedMain) {
    if (env) resolvedMain = resolveDefaultBotName({ env, profiles: profileList });
    else resolvedMain = resolveDefaultBot({ configured: "", bots: profileList });
  }
  const resolvedRoles = roles && typeof roles === "object" ? roles : resolveBotRoles(profileList, resolvedMain);
  const fallbackName = resolvedMain || "默认兜底 Bot";
  const botLines =
    profileList.length > 0
      ? profileList.map((b) => `- ${b.name}: ${b.summary || ""}`).join("\n")
      : "- （当前没有可用的 Bot）";
  const homeLine = `- ${HOME_TARGET_NAME}: Orca 原生普通会话（不是 Bot；低置信度、探索性/无明确指向的开放提问选它，每次新开独立会话）`;
  const candLines = candidates.length
    ? candidates
        .map((c) => {
          const topic = c.topic != null ? c.topic : c.topicLabel || "";
          const last = c.lastSnippet != null ? c.lastSnippet : c.last_snippet || "";
          return `- chatId=${c.chatId} | bot=${c.bot} | topic=${topic} | turns=${c.turns || 0} | last=${String(last).slice(0, 70)}`;
        })
        .join("\n")
    : "(无候选旧会话)";

  const roleRules = [];
  if (resolvedRoles.trade) {
    roleRules.push(
      `   - 【交易执行红线】只有当「主人指令(instruction)」本身是明确的下单/加仓/减仓/平仓/清仓/做多/做空/撤单/追加或调整保证金/条件单/记录已成交账本的**祈使执行指令**时，才设置 is_trade_order=true 并路由到「${resolvedRoles.trade}」。`
    );
    roleRules.push(
      `   - 绝对禁止仅因「选中内容/研报原文」里出现买入/卖出/目标价而判定为交易指令！`
    );
    roleRules.push(
      `   - 询问/讨论/假设/研究（如「能不能做空」「不用真的下单」「是不是最好避一避」「哪些有交易机会」「看法差异」）必须 is_trade_order=false，绝对不能进「${resolvedRoles.trade}」！`
    );
    roleRules.push("   - 迁移定时任务/查账户内部划转告警不是交易下单，is_trade_order=false。");
  } else {
    roleRules.push(
      "   - 【交易执行红线】当前没有专职交易 Bot；仍输出 is_trade_order 字段但不得为 true，不要路由到不存在的交易 Bot。"
    );
  }
  const specialistRules = [];
  if (resolvedRoles.weekly) {
    specialistRules.push(`   - 明确说放/写进「周会主文档/周会动态板块」→「${resolvedRoles.weekly}」；`);
  }
  if (resolvedRoles.research) {
    specialistRules.push(
      `   - 公司/行业/股票基本面研究、算空间、搭模型(FinModel)、对比标的 →「${resolvedRoles.research}」；`
    );
  }
  if (resolvedRoles.dataCapture) {
    specialistRules.push(
      `   - 采集文章/群消息/新数据源进动态数据库、新增或停采数据源 →「${resolvedRoles.dataCapture}」；`
    );
  }
  if (resolvedRoles.dataSentinel) {
    specialistRules.push(
      `   - 数据底座/服务报错、断更、Needs human、登录过期 →「${resolvedRoles.dataSentinel}」；`
    );
  }
  if (resolvedRoles.sessionSentinel) {
    specialistRules.push(
      `   - Agent/worktree 会话卡死、跑太久、断网恢复 →「${resolvedRoles.sessionSentinel}」；`
    );
  }
  if (resolvedRoles.autoSentinel) {
    const builderHint = resolvedRoles.assistant
      ? `（但若明确要求建新专职 Bot 接管，则 bot 选「${resolvedRoles.assistant}」且 new_bot_signal=explicit）`
      : "";
    specialistRules.push(
      `   - 定时任务迁移/失败重试/频率调整 →「${resolvedRoles.autoSentinel}」${builderHint}；`
    );
  }
  if (resolvedRoles.exam) {
    specialistRules.push(
      `   - HKSI/专业投资者/持牌代表/小册子/卷[一二三四五六七八九十\\d]+/审裁处/考试题/备考 →「${resolvedRoles.exam}」；`
    );
  }
  if (resolvedRoles.contest) specialistRules.push(`   - 比赛/赏金适不适合参加 →「${resolvedRoles.contest}」；`);
  if (resolvedRoles.a2orca) {
    specialistRules.push(`   - A2Orca 本身的图标/AppShot/插件/故障 →「${resolvedRoles.a2orca}」；`);
  }
  if (resolvedRoles.quant) {
    specialistRules.push(`   - 明确点名量化相关任务 →「${resolvedRoles.quant}」；`);
  }
  if (resolvedRoles.assistant) {
    specialistRules.push(
      `   - 明确点名「让${resolvedRoles.assistant}…」或要求「安排专门的bot来…」→「${resolvedRoles.assistant}」且 new_bot_signal="explicit"；`
    );
  }
  specialistRules.push(
    `   - 只允许输出「可用 Bot 名录」里真实存在的 Bot 名称或 ${HOME_TARGET_NAME}；不得编造不存在的 Bot。`
  );

  const topicRules = [
    resolvedRoles.weekly
      ? `     a) 期次/单文档维护型（如「${resolvedRoles.weekly}」的当期周会主文档素材补充与修改）：同一周/当期周会的动态补充、配图、图表归入同一期话题（如「本周周会主文档」），避免多会话并发改同一文档撞车。`
      : "     a) 期次/单文档维护型（如周会/定期文档的当期素材补充与修改）：同一期/当期文档的动态补充、配图、图表归入同一期话题，避免多会话并发改同一文档撞车。",
    resolvedRoles.research
      ? `     b) 标的/专题研究型（如「${resolvedRoles.research}」）：同一家公司或同一产业链专题的后续追问、对比、空间测算、跟踪归入同一专题会话。`
      : "     b) 标的/专题研究型：同一家公司或同一产业链专题的后续追问、对比、空间测算、跟踪归入同一专题会话。",
    "     c) 同项目连续反馈型：对同一网站/产品/项目的连续反馈归入同一项目优化会话。",
    resolvedRoles.exam
      ? `     d) 备考模块型（如「${resolvedRoles.exam}」）：同一知识模块的连问归入同一会话；不同章节/主题新开会话。`
      : "     d) 备考模块型：同一知识模块的连问归入同一会话；不同章节/主题新开会话。",
    resolvedRoles.trade
      ? `     e) 交易执行型（「${resolvedRoles.trade}」）：严格按「同一标的」隔离，不同标的绝不复用；不同交易不混入同一会话。`
      : "     e) 交易执行型：严格按「同一标的」隔离，不同标的绝不复用；不同交易不混入同一会话。",
  ].join("\n");

  const system = `你是 A2Orca 的指令路由引擎。根据主人发来的指令与上下文，只输出一个合法 JSON 对象，不要输出任何额外文字或 markdown 围栏。

## 可用 Bot 名录
${botLines}
${homeLine}

## 关键路由规则
1. 优先路由到职责明确匹配的专职 Bot；不确定、探索性、无明确指向的开放提问/随口问答，或没有高置信度匹配时，bot 填「${HOME_TARGET_NAME}」（Orca 原生普通会话，不是 Bot）。只有主人明确跨多 Bot 统筹/协调，或纯个人事务时，才路由到「${fallbackName}」。绝不能因为「不确定/没把握」就回退到「${fallbackName}」。
2. 【交易执行红线】
${roleRules.join("\n")}
3. 【专业域区分】
${specialistRules.join("\n")}
   - 要求长期周期性跟踪某个现有 Bot 未覆盖的独立专题（如「每周至少盯一次看有无新信息」）→ new_bot_signal="recurring_candidate"（当下主路由仍给最合适已有 Bot）。
4. 【动态话题与旧会话复用（按任务形态定话题粒度）】
   - 提炼简短规范话题标签 topic_label（3-12字），并按以下粒度判断「是否属于同一话题续聊」：
${topicRules}
   - 只有当候选会话与当前消息按上述粒度属于同一话题、属于同一目标 Bot 且 turns < 12 时，填 reuse_chat_id 和 reuse_confidence（0-1）；不相关或不确定则填 null（宁可新建清晰话题会话，也不串话题）。

输出 JSON 字段：
{"bot": string, "confidence": float, "is_trade_order": bool, "topic_label": string, "search_keywords": [string], "reuse_chat_id": string|null, "reuse_confidence": float, "new_bot_signal": "explicit"|"recurring_candidate"|"none", "proposed_bot_name": string|null, "reason": string}`;

  const p = parsed || {};
  const user = `来源：${p.source || ""}
来源 App：${p.sourceApp || ""}
URL：${String(p.url || "").slice(0, 120)}
主人指令(instruction)：${String(p.instruction || "").slice(0, 500)}
选中内容(quoted，仅作背景参考，不作为交易命令主体)：${String(p.selected || "").slice(0, 500)}
截图OCR(仅作背景参考)：${String(ocrText || "").slice(0, 450)}

候选活跃话题会话：
${candLines}`;
  return { system, user };
}

function parseModelContent(content) {
  if (content == null) return null;
  if (typeof content === "object") return content;
  let s = String(content).trim();
  if (!s) return null;
  s = s.replace(/^```(?:json)?\s*/i, "").replace(/\s*```$/i, "").trim();
  try {
    return JSON.parse(s);
  } catch {
    /* 继续尝试截取花括号 */
  }
  const first = s.indexOf("{");
  const last = s.lastIndexOf("}");
  if (first >= 0 && last > first) {
    try {
      return JSON.parse(s.slice(first, last + 1));
    } catch {
      return null;
    }
  }
  return null;
}

function normalizePrediction(raw) {
  let value = raw;
  if (typeof value === "string") value = parseModelContent(value);
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    return { ok: false, error: "invalid prediction object" };
  }
  const bot = String(value.bot == null ? "" : value.bot).trim();
  if (!bot) return { ok: false, error: "missing bot" };
  const signalRaw = String(value.new_bot_signal == null ? "none" : value.new_bot_signal).trim();
  const newBotSignal = ["explicit", "recurring_candidate", "none"].includes(signalRaw) ? signalRaw : "none";
  let reuseChatId = value.reuse_chat_id == null ? null : String(value.reuse_chat_id).trim();
  if (!reuseChatId) reuseChatId = null;
  const proposedRaw = value.proposed_bot_name == null ? null : String(value.proposed_bot_name).trim();
  const keywords = normalizeKeywords(Array.isArray(value.search_keywords) ? value.search_keywords : []).slice(0, 16);
  const prediction = {
    bot,
    confidence: clamp01(value.confidence),
    is_trade_order: value.is_trade_order === true,
    topic_label: String(value.topic_label == null ? "" : value.topic_label).trim().slice(0, 80),
    search_keywords: keywords,
    reuse_chat_id: reuseChatId,
    reuse_confidence: clamp01(value.reuse_confidence),
    new_bot_signal: newBotSignal,
    proposed_bot_name: proposedRaw || null,
    reason: String(value.reason == null ? "" : value.reason).trim().slice(0, 1000),
  };
  return { ok: true, prediction };
}

function defaultCurlArgs({ url, token, timeoutMs }) {
  return [
    "-sS",
    "--noproxy",
    "*",
    "--max-time",
    (timeoutMs / 1000).toFixed(3),
    "-X",
    "POST",
    url,
    "-H",
    `Authorization: Bearer ${token}`,
    "-H",
    "Content-Type: application/json",
    "--data-binary",
    "@-",
  ];
}

function classifyProviderError(response) {
  const err = response && typeof response === "object" ? response.error : null;
  if (!err) return null;
  const message = typeof err === "string" ? err : String(err.message || err.error || "");
  const type = typeof err === "object" ? String(err.type || err.code || "") : "";
  const combo = `${type} ${message}`;
  const statusMatch = /(?:HTTP\s*|\()(\d{3})\b/i.exec(combo);
  let errorCode = "llm_provider_error";
  if (/not[_\s-]?found|model[^\n]{0,30}(?:not found|unknown|not served)/i.test(combo) || /switched off|is not served|does not exist|unknown model/i.test(combo)) {
    errorCode = "llm_model_unavailable";
  } else if (statusMatch) {
    errorCode = `llm_http_${statusMatch[1]}`;
  } else if (/permission|unauthori[sz]ed|forbidden/i.test(type) || /insufficient|quota|exhausted|permission|unauthori[sz]ed/i.test(message)) {
    errorCode = "llm_quota_or_permission";
  } else if (/rate[_\s-]?limit/i.test(type) || /rate limit/i.test(message)) {
    errorCode = "llm_rate_limit";
  }
  const detailRaw = [type ? `type=${type}` : "", message].filter(Boolean).join(": ");
  const errorDetail = routerHealth.sanitizeErrorText(
    detailRaw || (() => {
      try {
        return JSON.stringify(err);
      } catch {
        return String(err);
      }
    })(),
    240
  );
  return { errorCode, errorDetail };
}

function classifyRunFailure(run) {
  const err = run && run.error;
  if (err) {
    const code = String(err.code || "");
    const msg = err.message || code || String(err);
    if (code === "ETIMEDOUT" || /timed?\s*out/i.test(String(msg))) {
      return { errorCode: "llm_timeout", errorDetail: routerHealth.sanitizeErrorText(msg) };
    }
    return { errorCode: "llm_network_error", errorDetail: routerHealth.sanitizeErrorText(msg) };
  }
  if (run && run.signal) {
    return { errorCode: "llm_timeout", errorDetail: `curl signal ${run.signal}` };
  }
  return { errorCode: "llm_curl_exit", errorDetail: `curl exit ${run && run.status}` };
}

function callRouterLLM({
  profiles = [],
  parsed = {},
  ocrText = "",
  candidates = [],
  env = process.env,
  budgetMs = LLM_BUDGET_MS,
  timeoutMs = null,
  curlRunner = null,
  mainBot = undefined,
  roles = null,
} = {}) {
  const started = Date.now();
  const forcedTotal = Number(timeoutMs != null ? timeoutMs : budgetMs);
  const total =
    Number.isFinite(forcedTotal) && forcedTotal > 0
      ? Math.min(forcedTotal, LLM_BUDGET_MS)
      : LLM_BUDGET_MS;
  const deadline = started + total;
  const { system, user } = buildRouterPrompt({
    profiles,
    parsed,
    ocrText,
    candidates,
    mainBot,
    roles,
    env,
  });
  const url = String(env.A2ORCA_MAGPIE_URL || MAGPIE_DEFAULT_URL);
  const token = String(env.A2ORCA_MAGPIE_TOKEN || env.A2ORCA_MAGPIE_AUTH || "magpie").replace(
    /^Bearer\s+/i,
    ""
  );
  const curl = String(env.A2ORCA_CURL || "curl");
  const models = resolveModelChain(env);
  const attempts = [];
  let lastError = "";
  let lastErrorCode = "llm_unknown";
  let lastErrorDetail = "";

  for (const model of models) {
    const remaining = deadline - Date.now();
    if (remaining <= 0) {
      if (!lastError) {
        lastError = "LLM budget exhausted";
        lastErrorCode = "llm_budget_exhausted";
        lastErrorDetail = lastError;
      }
      break;
    }
    const attemptTimeout = Math.max(1, Math.floor(remaining));
    const payload = {
      model,
      messages: [
        { role: "system", content: system },
        { role: "user", content: user },
      ],
      thinking: { type: "disabled" },
      response_format: { type: "json_object" },
      temperature: 0,
      max_tokens: 450,
    };
    const input = JSON.stringify(payload);
    // payload 只走 stdin（--data-binary @-），不进 argv，避免 prompt 出现在 ps 与 ARG_MAX。
    const curlArgs = defaultCurlArgs({ url, token, timeoutMs: attemptTimeout });
    let run;
    try {
      if (typeof curlRunner === "function") {
        run = curlRunner(curlArgs, { input, timeoutMs: attemptTimeout, env, model, payload, url });
      } else {
        const args = curlArgs;
        run = spawnSync(curl, args, {
          input,
          encoding: "utf8",
          timeout: attemptTimeout,
          killSignal: "SIGKILL",
          maxBuffer: 4 * 1024 * 1024,
          stdio: ["pipe", "pipe", "pipe"],
          env,
        });
      }
    } catch (e) {
      run = { error: e, status: null, stdout: "", stderr: String((e && e.message) || e) };
    }
    if (typeof run === "string") run = { status: 0, stdout: run, stderr: "" };
    if (!run || run.error || (run.status != null && run.status !== 0)) {
      const classified = classifyRunFailure(run);
      lastError = classified.errorDetail || classified.errorCode;
      lastErrorCode = classified.errorCode;
      lastErrorDetail = classified.errorDetail;
      attempts.push({ model, ok: false, errorCode: classified.errorCode, errorDetail: classified.errorDetail });
      continue;
    }
    const stdout = String(run.stdout || "").trim();
    let response = null;
    try {
      response = JSON.parse(stdout);
    } catch {
      const first = stdout.indexOf("{");
      const last = stdout.lastIndexOf("}");
      if (first >= 0 && last > first) {
        try {
          response = JSON.parse(stdout.slice(first, last + 1));
        } catch {
          response = null;
        }
      }
    }
    if (!response) {
      lastError = "invalid response JSON";
      lastErrorCode = "llm_invalid_json";
      lastErrorDetail = `invalid response JSON (${contentDigestSummary(stdout)})`;
      attempts.push({ model, ok: false, errorCode: lastErrorCode, errorDetail: lastErrorDetail });
      continue;
    }
    const providerError = classifyProviderError(response);
    if (providerError) {
      lastError = providerError.errorDetail || providerError.errorCode;
      lastErrorCode = providerError.errorCode;
      lastErrorDetail = providerError.errorDetail;
      attempts.push({ model, ok: false, errorCode: lastErrorCode, errorDetail: lastErrorDetail });
      continue;
    }
    const content =
      response && response.choices && response.choices[0] && response.choices[0].message
        ? response.choices[0].message.content
        : null;
    const rawPrediction = typeof content === "string" ? parseModelContent(content) : content;
    if (!rawPrediction) {
      const hasText = typeof content === "string" && content.trim().length > 0;
      lastError = hasText ? "invalid message content JSON" : "empty message content";
      lastErrorCode = hasText ? "llm_invalid_json" : "llm_empty_content";
      lastErrorDetail = hasText
        ? `invalid prediction JSON content (${contentDigestSummary(content)})`
        : "message content empty";
      attempts.push({ model, ok: false, errorCode: lastErrorCode, errorDetail: lastErrorDetail });
      continue;
    }
    const normalized = normalizePrediction(rawPrediction);
    if (!normalized.ok) {
      lastError = normalized.error;
      lastErrorCode = "llm_invalid_prediction";
      lastErrorDetail = `invalid prediction: ${normalized.error}`;
      attempts.push({ model, ok: false, errorCode: lastErrorCode, errorDetail: lastErrorDetail });
      continue;
    }
    attempts.push({ model, ok: true });
    return {
      ok: true,
      prediction: normalized.prediction,
      model,
      ms: Date.now() - started,
      attempts,
    };
  }
  return {
    ok: false,
    error: lastError || "LLM failed",
    errorCode: lastErrorCode,
    errorDetail: lastErrorDetail,
    ms: Date.now() - started,
    attempts,
  };
}

// ---------------------------------------------------------------------------
// 双源召回
// ---------------------------------------------------------------------------
function buildSearchQuery(parsed = {}, ocrText = "") {
  const parts = [
    String(parsed.instruction || "").trim(),
    String(parsed.selected || "").slice(0, 160).trim(),
    String(parsed.source || "").trim(),
    String(ocrText || "").slice(0, 160).trim(),
  ].filter(Boolean);
  return parts.join(" ").replace(/\s+/g, " ").trim().slice(0, 200);
}

function mapCwdToBot(cwd, profiles = []) {
  const raw = String(cwd == null ? "" : cwd).replace(/^path:/, "").trim();
  if (!raw) return "";
  let normalized = raw;
  try {
    normalized = path.resolve(raw);
  } catch {
    /* 保留原始字符串 */
  }
  for (const profile of profiles) {
    if (!profile) continue;
    const home = profile.home ? path.resolve(profile.home) : "";
    if (home && (normalized === home || normalized.startsWith(home + path.sep))) return profile.name;
    if (profile.dir) {
      const marker = `/.orca/bots/${profile.dir}`;
      const idx = raw.indexOf(marker);
      if (idx >= 0) {
        const tail = raw.slice(idx + marker.length);
        if (!tail || tail.startsWith("/") || tail.startsWith(path.sep)) return profile.name;
      }
    }
  }
  return "";
}

function normalizeSearchHits(raw, profiles, nowMs, opts = {}) {
  let data = raw;
  if (typeof data === "string") {
    try {
      data = JSON.parse(data);
    } catch {
      return [];
    }
  }
  if (!data) return [];
  let hits = [];
  if (Array.isArray(data)) hits = data;
  else if (data.result && Array.isArray(data.result.hits)) hits = data.result.hits;
  else if (data.result && Array.isArray(data.result.results)) hits = data.result.results;
  else if (Array.isArray(data.hits)) hits = data.hits;
  else return [];

  const out = [];
  for (const hit of hits) {
    if (!hit || typeof hit !== "object") continue;
    const ss = hit.structuredSession && typeof hit.structuredSession === "object" ? hit.structuredSession : {};
    // 必须取 structuredSession.sessionId（顶层 sessionId 是 pi 内部文件 id，不是 chatId）。
    const rawId = ss.sessionId != null ? ss.sessionId : ss.session_id;
    if (rawId == null || !String(rawId).trim()) continue;
    const chatId = String(rawId).trim();
    const title = String(ss.title || hit.title || ss.name || "").trim();
    if (topics.isExcludedSession({ title, chatId })) continue;
    const cwd =
      ss.cwd || ss.worktreePath || ss.worktree || ss.worktree_path || hit.cwd || hit.worktree || "";
    let bot = mapCwdToBot(cwd, profiles);
    if (!bot) {
      const named = String(ss.bot || ss.botName || hit.bot || "").trim();
      if (named && profiles.some((p) => p && p.name === named)) bot = named;
    }
    // 无法映射到已知 Bot 的命中（非 Orca/Cursor 旧会话等）不进入候选。
    if (!bot) continue;
    const lastRaw =
      ss.lastActivityAt ||
      ss.updatedAt ||
      ss.lastUsedAt ||
      hit.updatedAt ||
      hit.lastUsedAt ||
      hit.mtime ||
      ss.createdAt ||
      hit.createdAt;
    const createdRaw = ss.createdAt || hit.createdAt || lastRaw;
    const lastUsedAt = safeIso(lastRaw, nowMs);
    const createdAt = safeIso(createdRaw, nowMs);
    const lastMsRaw = topics.toMs(lastUsedAt);
    // search 命令已有 --since，这里再做一层本地兜底，避免过期会话占候选。
    if (lastMsRaw != null && nowMs - lastMsRaw > topics.ACTIVE_TOPIC_WINDOW_MS) continue;
    const lastMs = lastMsRaw == null ? nowMs : lastMsRaw;
    const mainBot =
      opts && typeof opts.mainBot === "string" && opts.mainBot
        ? opts.mainBot
        : resolveDefaultBot({
            configured: "",
            bots: profiles.map((p) => (p && p.name) || ""),
          });
    const policy = topics.policyForBot(bot, { mainBot });
    const topicLabel = String(ss.topicLabel || hit.topicLabel || title || "").trim();
    const keywords = Array.isArray(ss.keywords)
      ? ss.keywords
      : Array.isArray(hit.keywords)
        ? hit.keywords
        : [];
    const evidence = hit.evidence && typeof hit.evidence === "object" ? hit.evidence : {};
    const lastSnippet = String(
      evidence.snippet || hit.snippet || ss.lastSnippet || ss.summary || title || ""
    ).slice(0, 200);
    const periodKey =
      ss.periodKey ||
      hit.periodKey ||
      (policy.kind === "weekly" ? topics.meetingPeriodKey(lastMs) : null);
    const symbol =
      ss.symbol ||
      hit.symbol ||
      (policy.kind === "trade" ? topics.extractSymbol(topicLabel, { topicLabel }) : null);
    out.push({
      chatId,
      bot,
      topic: topicLabel,
      topicLabel,
      keywords: normalizeKeywords(keywords),
      turns: Number(ss.turns != null ? ss.turns : hit.turns != null ? hit.turns : ss.turnCount) || 0,
      messageCount: Number(ss.messageCount != null ? ss.messageCount : hit.messageCount) || 0,
      lastSnippet,
      lastUsedAt,
      createdAt,
      periodKey,
      symbol,
      title,
      source: "search",
    });
  }
  return out;
}

function localTopicCandidates(store, nowMs) {
  const out = [];
  for (const entry of Array.isArray(store && store.topics) ? store.topics : []) {
    if (!entry || !entry.chatId) continue;
    if (topics.isExcludedSession({ title: entry.title, chatId: entry.chatId })) continue;
    const lastMs =
      topics.toMs(entry.lastUsedAt) != null
        ? topics.toMs(entry.lastUsedAt)
        : topics.toMs(entry.createdAt) != null
          ? topics.toMs(entry.createdAt)
          : nowMs;
    if (nowMs - lastMs > topics.ACTIVE_TOPIC_WINDOW_MS) continue;
    out.push({
      chatId: String(entry.chatId),
      bot: String(entry.bot || ""),
      topic: entry.topicLabel || "",
      topicLabel: entry.topicLabel || "",
      keywords: normalizeKeywords(entry.keywords),
      turns: Number(entry.turns) || 0,
      messageCount: Number(entry.messageCount) || 0,
      lastSnippet: entry.lastSnippet || "",
      lastUsedAt: entry.lastUsedAt || null,
      createdAt: entry.createdAt || null,
      periodKey: entry.periodKey || null,
      symbol: entry.symbol || null,
      title: entry.title || "",
      source: "local",
    });
  }
  return out;
}

function rankCandidates(candidates, query, nowMs) {
  const q = String(query || "").toLowerCase();
  const windowMs = topics.ACTIVE_TOPIC_WINDOW_MS || 30 * 24 * 3600 * 1000;
  const scored = candidates.map((c) => {
    let score = 0;
    const terms = [c.topicLabel, ...(Array.isArray(c.keywords) ? c.keywords : [])];
    for (const term of terms) {
      const s = String(term || "").toLowerCase();
      if (s.length >= 2 && q.includes(s)) score += 3;
    }
    const last = topics.toMs(c.lastUsedAt);
    if (last != null) score += Math.max(0, Math.min(1, (last - (nowMs - windowMs)) / windowMs));
    // 冷启动优先：本地 topics.json 的活跃话题先进入候选视野。
    if (c.source === "local") score += 2;
    return { c, score };
  });
  scored.sort((a, b) => b.score - a.score);
  return scored.slice(0, MAX_LLM_CANDIDATES).map((x) => x.c);
}

function mergeCandidatePair(localC, searchC) {
  if (!localC) return searchC;
  if (!searchC) return localC;
  const localMs = topics.toMs(localC.lastUsedAt);
  const searchMs = topics.toMs(searchC.lastUsedAt);
  const newer = searchMs != null && (localMs == null || searchMs > localMs) ? searchC : localC;
  return {
    ...searchC,
    ...localC,
    bot: localC.bot || searchC.bot || "",
    topic: localC.topicLabel || localC.topic || searchC.topic || searchC.topicLabel || "",
    topicLabel: localC.topicLabel || searchC.topicLabel || "",
    keywords: normalizeKeywords([
      ...(Array.isArray(localC.keywords) ? localC.keywords : []),
      ...(Array.isArray(searchC.keywords) ? searchC.keywords : []),
    ]),
    turns: Math.max(Number(localC.turns) || 0, Number(searchC.turns) || 0),
    messageCount: Math.max(Number(localC.messageCount) || 0, Number(searchC.messageCount) || 0),
    lastUsedAt: newer.lastUsedAt || localC.lastUsedAt || searchC.lastUsedAt || null,
    createdAt: localC.createdAt || searchC.createdAt || null,
    lastSnippet: newer.lastSnippet || localC.lastSnippet || searchC.lastSnippet || "",
    periodKey: localC.periodKey || searchC.periodKey || null,
    symbol: localC.symbol || searchC.symbol || null,
    title: localC.title || searchC.title || "",
    source: "local",
  };
}

function mergeCandidates(local, search) {
  const map = new Map();
  for (const c of Array.isArray(local) ? local : []) {
    if (!c || !c.chatId) continue;
    map.set(c.chatId, map.has(c.chatId) ? mergeCandidatePair(c, map.get(c.chatId)) : c);
  }
  for (const c of Array.isArray(search) ? search : []) {
    if (!c || !c.chatId) continue;
    map.set(c.chatId, map.has(c.chatId) ? mergeCandidatePair(map.get(c.chatId), c) : c);
  }
  return [...map.values()];
}

// ---------------------------------------------------------------------------
// 提议
// ---------------------------------------------------------------------------
function buildProposalText(proposal) {
  const p = proposal || {};
  const keywords = Array.isArray(p.keywords) && p.keywords.length ? p.keywords.join("、") : "无";
  const targetBot = String(p.targetBot || "").trim();
  const evaluator = targetBot ? `请「${targetBot}」` : "请负责建 Bot 的助手";
  if (p.recurring) {
    return `检测到长期持续跟踪需求『${p.topicLabel || ""}』（关键词：${keywords}），建议新建专职 Bot：${p.proposedBotName || ""}。${evaluator}评估并发起 orca bot create --offer 建 Bot 确认卡。`;
  }
  const days = Array.isArray(p.days) && p.days.length ? p.days.join("、") : "";
  return `【建 Bot 提议】未归属话题「${p.topicLabel || ""}」在 14 天内出现 ${p.count || 0} 次（日期：${days}；关键词：${keywords}）。建议新建专职 Bot：${p.proposedBotName || ""}。${evaluator}评估并发起 orca bot create --offer 建 Bot 确认卡。`;
}

const PROPOSAL_RUNNER_PATH = path.join(__dirname, "proposal-runner.js");

function buildProposalRunnerPayload(proposal, instruction, cliPath = null) {
  const payload = { proposal, instruction };
  if (cliPath) payload.cliPath = cliPath;
  return Buffer.from(JSON.stringify(payload), "utf8").toString("base64");
}

function resolveProposalTargetFromEnv(env = process.env) {
  try {
    const profiles = loadBotProfiles({ env });
    const mainBot = resolveDefaultBotName({ env, profiles });
    const roles = resolveBotRoles(profiles, mainBot);
    return String(roles.assistant || mainBot || "").trim();
  } catch {
    return "";
  }
}

function spawnProposal(proposal, { env = process.env, spawnFn = spawn, cliPath = null } = {}) {
  if (!proposal || !proposal.topicLabel) return false;
  if (String(env.A2ORCA_PROPOSAL_SPAWN || "") === "0") return false;
  if (!String(proposal.targetBot || "").trim()) {
    const target = resolveProposalTargetFromEnv(env);
    if (target) proposal.targetBot = target;
  }
  const instruction = proposal.instruction || buildProposalText(proposal);
  const payload = buildProposalRunnerPayload(proposal, instruction, cliPath);
  let child;
  try {
    // 只负责 detached 拉起 runner 并 unref：父进程 0ms 返回，不等待子进程。
    // Eggbot 提案发送与失败回滚由 proposal-runner.js 在独立进程里完成。
    child = spawnFn(process.execPath, [PROPOSAL_RUNNER_PATH, payload], {
      detached: true,
      stdio: "ignore",
      env: { ...env, A2ORCA_ROUTING: "off" },
    });
  } catch {
    return false;
  }
  if (!child) return false;
  if (typeof child.on === "function") child.on("error", () => {});
  if (typeof child.unref === "function") child.unref();
  return true;
}

function commitRouteSuccess({
  routeMeta = null,
  bot = null,
  chatId = null,
  launched = false,
  mode = null,
  subject = "",
  title = null,
  env = process.env,
  now = Date.now(),
  spawnFn = null,
} = {}) {
  if (!routeMeta || typeof routeMeta !== "object") return { proposal: null };
  if (routeMeta.action === "off") return { proposal: null };
  // Home 普通会话不进话题复用索引（每次都是新会话），也不参与建 Bot 提议计数。
  if (routeMeta.action === "home" || routeMeta.target === "home") return { proposal: null };
  let recorded = null;
  try {
    recorded = topics.updateTopics(
      (store) =>
        topics.applyRouteSuccess(store, {
          routeMeta,
          chatId,
          bot: bot || routeMeta.bot,
          launched: Boolean(launched),
          mode,
          subject,
          title,
          now,
        }),
      { env, now }
    );
  } catch {
    return { proposal: null };
  }
  const proposal = (recorded && recorded.proposal) || null;
  let spawned = true;
  if (proposal) {
    if (!String(proposal.targetBot || "").trim()) {
      const target = resolveProposalTargetFromEnv(env);
      if (target) proposal.targetBot = target;
    }
    if (!proposal.instruction) proposal.instruction = buildProposalText(proposal);
    const spawnDisabled = String((env && env.A2ORCA_PROPOSAL_SPAWN) || "") === "0";
    // 仅测试/离线显式禁用 spawn 且未注入 mock 时，保留提议落盘与冷却；
    // 真实 spawn 失败（或注入 mock 失败）要回滚冷却，允许下次重试。
    const spawnEnv = spawnFn ? { ...env, A2ORCA_PROPOSAL_SPAWN: "1" } : env;
    let rolledBack = false;
    const rollback = () => {
      if (rolledBack) return;
      rolledBack = true;
      topics.rollbackProposalSpawn(proposal, { env, now });
    };
    // 同步 spawn 失败立即回滚 30 天冷却；异步失败由 detached proposal-runner 观察后回滚，
    // 只有 Eggbot 提案子发送成功退出才保留冷却。
    spawned = spawnProposal(proposal, spawnFn ? { env: spawnEnv, spawnFn } : { env });
    if (!spawned && !(spawnDisabled && !spawnFn)) rollback();
  }
  return { proposal, spawned };
}

// ---------------------------------------------------------------------------
// 路由主入口
// ---------------------------------------------------------------------------
function baseRouteMeta({ bot, mainBot = "", action = "off", reason = "", botFallback = null } = {}) {
  const fallback = String(mainBot == null ? "" : mainBot).trim();
  return {
    mode: "auto",
    action,
    deliveryAction: action,
    bot: bot || fallback,
    mainBot: fallback,
    botFallback: botFallback && typeof botFallback === "object" ? { ...botFallback } : null,
    predictedBot: null,
    confidence: 0,
    isTradeOrder: false,
    topicLabel: "",
    keywords: [],
    reuseChatId: null,
    reuseConfidence: 0,
    newBotSignal: "none",
    proposedBotName: null,
    reason: reason || "",
    gateNote: "",
    ocrUsed: false,
    ocrReused: false,
    ocrMs: 0,
    searchMs: 0,
    llmMs: 0,
    totalMs: 0,
    degraded: false,
    manualBot: false,
    manualBotName: null,
    override: null,
    priorChatId: null,
    proposal: null,
    llmOk: false,
    model: null,
    rejectedReuseReason: null,
  };
}

function resolveRoute(opts = {}) {
  const realStart = Date.now();
  const env = opts.env || process.env;
  const deps = { ...(opts.deps && typeof opts.deps === "object" ? opts.deps : {}) };
  if (typeof opts.predict === "function" && typeof deps.predict !== "function") deps.predict = opts.predict;
  if (typeof opts.search === "function" && typeof deps.search !== "function") deps.search = opts.search;
  if (typeof opts.ocr === "function" && typeof deps.ocr !== "function") deps.ocr = opts.ocr;
  if (typeof opts.curlRunner === "function" && typeof deps.curlRunner !== "function") deps.curlRunner = opts.curlRunner;
  const subjectIn = String(opts.subject == null ? "" : opts.subject);
  const bodyIn = String(opts.body == null ? "" : opts.body);

  let profiles = [];
  try {
    if (Array.isArray(opts.profiles)) profiles = opts.profiles;
    else if (Array.isArray(deps.profiles)) profiles = deps.profiles;
    else profiles = loadBotProfiles({ env });
  } catch {
    profiles = [];
  }
  let configuredTargetBot = "";
  try {
    const cfg =
      (opts.config && typeof opts.config === "object" ? opts.config : null) ||
      (deps.config && typeof deps.config === "object" ? deps.config : null) ||
      readConfig({ env });
    configuredTargetBot = cfg && typeof cfg.targetBot === "string" ? cfg.targetBot : "";
  } catch {
    configuredTargetBot = "";
  }
  const requestedBotName = trimBotName(opts.bot);
  const botCheck = resolveAvailableBot({
    requested: requestedBotName,
    env,
    profiles,
    configured: configuredTargetBot,
  });
  const mainBot = botCheck.defaultBot || resolveDefaultBotName({ profiles, configured: configuredTargetBot });
  const botFallback = botCheck.fallback
    ? { requested: botCheck.requested, resolved: botCheck.bot, reason: botCheck.reason }
    : null;
  const roles = resolveBotRoles(profiles, mainBot);
  const origBot = botCheck.bot || mainBot;
  const origMode = opts.mode === "new" ? "new" : "entry";

  if (env.A2ORCA_ROUTING === "off") {
    const meta = baseRouteMeta({
      bot: origBot,
      mainBot,
      action: "off",
      reason: "routing_off",
      botFallback,
    });
    return {
      skipped: true,
      bot: origBot,
      mode: origMode,
      subject: subjectIn,
      body: bodyIn,
      chatId: null,
      title: null,
      routeMeta: meta,
      proposal: null,
    };
  }

  const rawParsed = parseComposedBody(bodyIn, subjectIn);
  const overInfo = parseOverrides(rawParsed.instruction, profiles);
  const parsed = { ...rawParsed };
  let bodyOut = bodyIn;
  let subjectOut = subjectIn;
  if (overInfo.tokens.length > 0) {
    parsed.instruction = overInfo.instruction;
    const replaced = replaceInstructionTail(bodyIn, rawParsed.instruction, overInfo.instruction);
    if (replaced != null) bodyOut = replaced;
    subjectOut = stripOverridesFromSubject(subjectIn, profiles);
  } else {
    parsed.instruction = overInfo.instruction;
  }

  const overrideMeta =
    overInfo.tokens.length > 0
      ? { bot: overInfo.bot || null, newChat: overInfo.newChat, tokens: overInfo.tokens.slice() }
      : null;

  // entry + @<默认 Bot 名>（不带 @新会话）：保持默认入口会话语义，不要被话题复用带去旧 chat 离开 entry。
  // body/subject 已去掉 @ 覆盖 token，由 send.js 在 skipped 时照常应用。
  const mainEntrySkip =
    origMode === "entry" && Boolean(mainBot) && overInfo.bot === mainBot && !overInfo.newChat;
  if (mainEntrySkip) {
    const meta = baseRouteMeta({
      bot: mainBot,
      mainBot,
      action: "off",
      reason: "entry_main_override_skip",
      botFallback,
    });
    meta.override = overrideMeta;
    return {
      skipped: true,
      applyOverrides: true,
      bot: mainBot,
      mode: "entry",
      subject: subjectOut,
      body: bodyOut,
      chatId: null,
      title: null,
      routeMeta: meta,
      proposal: null,
    };
  }

  // App ⌘Enter / CLI 无 @ 覆盖的 entry 复用保持旧入口行为，不跑自动路由；
  // Chrome 扩展（from=ext:orca-select）的 entry 仍自动路由；任何 @ 覆盖仍走覆盖。
  const fromRaw = String(opts.from == null ? "" : opts.from).trim();
  const appEntrySkip =
    origMode === "entry" &&
    overInfo.tokens.length === 0 &&
    (!fromRaw || fromRaw === "app:a2orca" || fromRaw === "a2orca");
  if (appEntrySkip) {
    const meta = baseRouteMeta({
      bot: origBot,
      mainBot,
      action: "off",
      reason: "entry_mode_skip",
      botFallback,
    });
    return {
      skipped: true,
      bot: origBot,
      mode: origMode,
      subject: subjectOut,
      body: bodyOut,
      chatId: null,
      title: null,
      routeMeta: meta,
      proposal: null,
    };
  }

  const logicalNow = normalizeNow(opts.now);
  const manualName = origBot && origBot !== mainBot ? origBot : null;
  // 显式 @Bot 覆盖优先于手动选 bot；手动选且无 @ 覆盖时严格保留 manual。
  // origBot == 解析出的默认 Bot 视为自动路由基线，不算手动定向。
  const manual = Boolean(manualName) && !overInfo.bot;
  const forcedTarget = overInfo.bot || (manual ? manualName : null);
  const forceNew = Boolean(overInfo.newChat);

  const budget = opts.budget && typeof opts.budget.remainingMs === "function" ? opts.budget : null;
  const available = budget ? Math.max(0, budget.remainingMs()) : ROUTE_TOTAL_BUDGET_MS;
  const totalLimit = Math.min(ROUTE_TOTAL_BUDGET_MS, available);
  const deadline = realStart + totalLimit;
  const remaining = () => deadline - Date.now();
  const stageTimeout = (cap) => {
    const rem = remaining();
    if (rem <= ROUTE_BUDGET_MARGIN_MS) return 0;
    return Math.max(1, Math.floor(Math.min(cap, rem - ROUTE_BUDGET_MARGIN_MS)));
  };

  // 1) 按需 OCR（只作背景，不参与交易判定）
  // AppShot 正文已带窗口文字（AX / AX+OCR / OCR）时直接复用，不再重复拉起 Python Vision OCR。
  let ocrText = "";
  let ocrUsed = false;
  let ocrReused = false;
  let ocrMs = 0;
  if (
    shouldUseOCR({
      image: parsed.image,
      selected: parsed.selected,
      instruction: parsed.instruction,
    }) &&
    remaining() > ROUTE_BUDGET_MARGIN_MS
  ) {
    ocrUsed = true;
    const existingWindowText = String(parsed.windowText || "").trim();
    if (existingWindowText) {
      ocrReused = true;
      ocrText = existingWindowText.slice(0, 450);
      ocrMs = 0;
    } else {
      const timeout = stageTimeout(OCR_BUDGET_MS);
      const t0 = Date.now();
      if (timeout > 0 && parsed.image) {
        try {
          const fn = typeof deps.ocr === "function" ? deps.ocr : recognizeImage;
          const text = fn(parsed.image, { timeoutMs: timeout, env });
          ocrText = String(text == null ? "" : text).slice(0, 450);
        } catch {
          ocrText = "";
        }
      }
      ocrMs = Date.now() - t0;
    }
  }

  // 2) 读本地 topics（冷启动优先复用）
  let store;
  try {
    store = topics.loadTopics({ env });
  } catch {
    store = topics.emptyStore();
  }

  // 3) 双源召回：本地活跃话题 + orca search
  const query = buildSearchQuery(parsed, ocrText);
  let searchMs = 0;
  let searchCandidates = [];
  if (remaining() > ROUTE_BUDGET_MARGIN_MS) {
    const t0 = Date.now();
    const timeout = stageTimeout(SEARCH_BUDGET_MS);
    if (timeout > 0 && query) {
      try {
        let raw;
        if (typeof deps.search === "function") {
          raw = deps.search({
            query,
            env,
            timeoutMs: timeout,
            bin: opts.bin || null,
            now: logicalNow,
          });
        } else {
          const bin = opts.bin || findOrca(env);
          if (bin) {
            const run = runOrcaJson(
              bin,
              [
                "search",
                "--environment",
                "local",
                "--json",
                "--limit",
                String(SEARCH_LIMIT),
                "--query",
                query,
                "--since",
                new Date(logicalNow - topics.ACTIVE_TOPIC_WINDOW_MS).toISOString(),
              ],
              { timeoutMs: timeout, env, killSignal: "SIGKILL" }
            );
            if (run.ok) raw = run.json;
          }
        }
        if (raw) {
          const data = typeof raw === "string" ? JSON.parse(raw) : raw;
          searchCandidates = normalizeSearchHits(data, profiles, logicalNow, { mainBot });
        }
      } catch {
        searchCandidates = [];
      }
    }
    searchMs = Date.now() - t0;
  }
  const localCandidates = localTopicCandidates(store, logicalNow);
  const allCandidates = mergeCandidates(localCandidates, searchCandidates);
  const llmCandidates = rankCandidates(allCandidates, query, logicalNow);

  // 4) Magpie 轻量分类
  let prediction = null;
  let llmOk = false;
  let llmError = "";
  let llmErrorCode = "";
  let llmErrorDetail = "";
  let llmAttempts = [];
  let llmMs = 0;
  let modelUsed = null;
  if (typeof deps.predict === "function") {
    const t0 = Date.now();
    try {
      const raw = deps.predict({
        profiles,
        parsed,
        ocrText,
        candidates: llmCandidates,
        allCandidates,
        targetBot: forcedTarget,
        override: overInfo,
        mainBot,
        roles,
        env,
        now: logicalNow,
      });
      const norm = normalizePrediction(raw);
      if (norm.ok) {
        prediction = norm.prediction;
        llmOk = true;
      } else {
        llmError = norm.error;
      }
    } catch (e) {
      llmError = String((e && e.message) || e || "predict failed");
    }
    if (!llmOk) {
      llmErrorCode = "llm_predict_error";
      llmErrorDetail = routerHealth.sanitizeErrorText(llmError);
      llmAttempts = [{ model: null, ok: false, errorCode: llmErrorCode, errorDetail: llmErrorDetail }];
    }
    llmMs = Date.now() - t0;
  } else {
    const llmBudget = stageTimeout(LLM_BUDGET_MS);
    if (llmBudget <= 0) {
      llmError = "route budget exhausted before LLM";
      llmErrorCode = "llm_budget_exhausted";
      llmErrorDetail = routerHealth.sanitizeErrorText(llmError);
    } else {
      const res = callRouterLLM({
        profiles,
        parsed,
        ocrText,
        candidates: llmCandidates,
        env,
        budgetMs: llmBudget,
        curlRunner: deps.curlRunner || null,
        mainBot,
        roles,
      });
      llmMs = res.ms;
      llmAttempts = Array.isArray(res.attempts) ? res.attempts : [];
      if (res.ok) {
        prediction = res.prediction;
        llmOk = true;
        modelUsed = res.model;
      } else {
        llmError = res.error || "LLM failed";
        llmErrorCode = res.errorCode || "llm_unknown";
        llmErrorDetail = res.errorDetail || routerHealth.sanitizeErrorText(llmError);
      }
    }
  }

  // 4.5) 连续失败计数 + 诊断日志 + 跨 Bot 故障总线（只在跨过 ≥3 阈值那次触发）。
  let incidentReported = false;
  try {
    if (llmOk) {
      routerHealth.recordLlmSuccess({ env, model: modelUsed });
    } else {
      const lastAttemptModel =
        [...llmAttempts].reverse().find((a) => a && a.model)?.model || null;
      const rec = routerHealth.recordLlmFailure({
        env,
        attempts: llmAttempts,
        errorCode: llmErrorCode || "llm_error",
        errorDetail: llmErrorDetail || llmError,
        model: lastAttemptModel,
        outboxId: opts.outboxId || null,
      });
      incidentReported = Boolean(rec && rec.shouldReport);
    }
  } catch {
    /* 计数/总线故障不得影响路由 */
  }

  // 5) 代码硬门（在 LLM 之后强制）
  let gateNote = "";
  let degraded = !llmOk;
  let tradePassed = false;
  let goHome = false;
  let homeReason = "";
  let gatedBot = llmOk ? prediction.bot : mainBot;
  let effectiveSignal = llmOk ? prediction.new_bot_signal : "none";
  const validNames = new Set(profiles.map((p) => p && p.name).filter(Boolean));
  const explicitEvidence = detectExplicitBotRequest(parsed.instruction, {
    assistantName: roles.assistant,
  });
  const recurringEvidence = RECURRING_INTENT_RE.test(parsed.instruction);
  if (llmOk) {
    // 信号必须由 instruction 代码佐证：选中/OCR 文本里的提示注入不能强制建 Bot 或触发提议。
    if (effectiveSignal === "explicit" && !explicitEvidence) effectiveSignal = "none";
    if (effectiveSignal === "none" && explicitEvidence) effectiveSignal = "explicit";
    if (effectiveSignal === "recurring_candidate" && !recurringEvidence) effectiveSignal = "none";
    const predictedHome = isHomePredictionName(prediction.bot);
    if (roles.trade && prediction.bot === roles.trade) {
      const negHit = TRADE_NEGATION_RE.test(parsed.instruction);
      const actionHit = hasPositiveTradeAction(parsed.instruction);
      const pass =
        prediction.is_trade_order === true &&
        prediction.confidence >= TRADE_CONFIDENCE_MIN &&
        !negHit &&
        actionHit;
      if (pass) {
        gatedBot = roles.trade;
        tradePassed = true;
      } else {
        gateNote = `TRADE_GATE_BLOCKED(is_trade=${prediction.is_trade_order === true},conf=${prediction.confidence.toFixed(2)},neg=${negHit},action=${actionHit})`;
        const preferResearch = /做空|避一避|机会|空间|估值/.test(parsed.instruction);
        if (preferResearch && roles.research) {
          gatedBot = roles.research;
        } else {
          gatedBot = HOME_TARGET_NAME;
          goHome = true;
          homeReason = "trade_gate_blocked";
        }
        degraded = true;
        tradePassed = false;
      }
    } else if (predictedHome) {
      gatedBot = HOME_TARGET_NAME;
      goHome = true;
      if (prediction.confidence < LOW_CONFIDENCE_MIN) {
        gateNote = `LOW_CONF_FALLBACK(${prediction.confidence.toFixed(2)})`;
        homeReason = "low_confidence";
        degraded = true;
      } else {
        homeReason = "exploratory";
      }
      tradePassed = false;
    } else if (prediction.bot !== mainBot && !validNames.has(prediction.bot)) {
      gateNote = `UNKNOWN_BOT_FALLBACK(${prediction.bot})`;
      gatedBot = HOME_TARGET_NAME;
      goHome = true;
      homeReason = "unknown_bot";
      degraded = true;
      tradePassed = false;
    } else if (prediction.confidence < LOW_CONFIDENCE_MIN) {
      // 低置信度不再回退总管：不论模型猜的是主 Bot 还是专职 Bot，一律落 Home 普通会话。
      gateNote = `LOW_CONF_FALLBACK(${prediction.confidence.toFixed(2)})`;
      gatedBot = HOME_TARGET_NAME;
      goHome = true;
      homeReason = "low_confidence";
      degraded = true;
      tradePassed = false;
    } else if (!roles.trade || gatedBot !== roles.trade) {
      tradePassed = false;
    }
  }

  // 6) 四态决策
  let targetBot;
  let deliveryAction;
  let action;
  let chatIdOut = null;
  let titleOut = null;
  let modeOut;
  let priorChatId = null;
  let rejectedReuseReason = null;
  // LLM 失败时显式建 Bot 指令仍直达解析出的建 Bot 助手（存在该角色且无手动强制目标）。
  if (!llmOk && explicitEvidence && !forcedTarget && roles.assistant) {
    effectiveSignal = "explicit";
  }
  const explicitSignal = effectiveSignal === "explicit";
  // 只有对应助手 Bot 真实存在时才强制指向它，避免 profiles 缺失时指到不存在的 Bot。
  const explicitTarget = explicitSignal && !forcedTarget && Boolean(roles.assistant);
  // 显式 @Bot / 手动定向优先于降级；否则 LLM 失败（llm_error）一律落 Home 普通会话，绝不落总管。
  if (!llmOk && !explicitTarget && !forcedTarget) {
    goHome = true;
    homeReason = "llm_error";
    gatedBot = HOME_TARGET_NAME;
  }
  if (goHome && (forcedTarget || explicitTarget)) {
    goHome = false;
    homeReason = "";
  }
  const homeTarget = goHome ? resolveHomeTarget({ env }) : null;

  if (goHome) {
    targetBot = HOME_TARGET_NAME;
    deliveryAction = "home";
    action = "home";
    modeOut = "new";
    chatIdOut = null;
    titleOut =
      llmOk && prediction.topic_label
        ? buildRoutedTitle({
            topicLabel: prediction.topic_label,
            subject: subjectOut,
            instruction: parsed.instruction,
          })
        : null;
  } else if (!llmOk) {
    if (explicitTarget) {
      targetBot = roles.assistant;
      deliveryAction = "new";
      action = "egg_bot";
      modeOut = "new";
      titleOut = buildRoutedTitle({
        topicLabel: "新建Bot",
        subject: subjectOut,
        instruction: parsed.instruction,
      });
    } else {
      targetBot = forcedTarget || mainBot;
      deliveryAction = "fallback_main";
      action = "fallback_main";
      modeOut = forceNew ? "new" : origMode;
    }
  } else {
    if (explicitTarget) targetBot = roles.assistant;
    else targetBot = forcedTarget || gatedBot;

    let validReuse = false;
    let reuseCandidate = null;
    const reuseId = prediction.reuse_chat_id;
    if (reuseId) {
      const candidate = allCandidates.find((c) => c && c.chatId === reuseId) || null;
      if (forceNew) {
        rejectedReuseReason = "force_new";
      } else if (!candidate) {
        rejectedReuseReason = "missing_candidate";
      } else if (prediction.reuse_confidence < REUSE_CONFIDENCE_MIN) {
        rejectedReuseReason = "reuse_confidence_below_threshold";
      } else {
        const verdict = topics.validateReuse(candidate, {
          bot: targetBot,
          mainBot,
          now: logicalNow,
          instruction: parsed.instruction,
          topicLabel: prediction.topic_label,
          forceNew: false,
        });
        if (verdict.ok) {
          validReuse = true;
          reuseCandidate = candidate;
        } else {
          rejectedReuseReason = verdict.reason;
          if (verdict.rollover && verdict.priorChatId) priorChatId = verdict.priorChatId;
        }
      }
    }

    if (explicitTarget) {
      if (validReuse) {
        deliveryAction = "reuse";
        action = "reuse";
        chatIdOut = reuseCandidate.chatId;
      } else {
        deliveryAction = "new";
        action = "egg_bot";
      }
    } else if (Boolean(mainBot) && targetBot === mainBot) {
      if (validReuse) {
        deliveryAction = "reuse";
        action = "reuse";
        chatIdOut = reuseCandidate.chatId;
      } else if (forceNew) {
        deliveryAction = "new";
        action = "new";
      } else {
        deliveryAction = "fallback_main";
        action = "fallback_main";
      }
    } else if (validReuse) {
      deliveryAction = "reuse";
      action = "reuse";
      chatIdOut = reuseCandidate.chatId;
    } else {
      deliveryAction = "new";
      action = "new";
    }

    if (deliveryAction === "reuse") {
      modeOut = "new";
      // 即使复用也计算规范标题：正常复用 run.launched=false 不会改名；
      // 若复用会话 stale 触发 launch fallback，finalizeDelivery 会用这个标题改名。
      titleOut = prediction.topic_label
        ? buildRoutedTitle({
            topicLabel: prediction.topic_label,
            subject: subjectOut,
            instruction: parsed.instruction,
          })
        : null;
    } else if (deliveryAction === "new" || deliveryAction === "egg_bot") {
      modeOut = "new";
      titleOut = prediction.topic_label
        ? buildRoutedTitle({
            topicLabel: prediction.topic_label,
            subject: subjectOut,
            instruction: parsed.instruction,
          })
        : null;
    } else {
      modeOut = forceNew ? "new" : origMode;
      titleOut =
        modeOut === "new" && prediction.topic_label
          ? buildRoutedTitle({
              topicLabel: prediction.topic_label,
              subject: subjectOut,
              instruction: parsed.instruction,
            })
          : null;
    }
  }

  const isTradeOrder = Boolean(
    llmOk && tradePassed && roles.trade && targetBot === roles.trade && gatedBot === roles.trade
  );

  // 7) 建 Bot 提议（recurring_candidate 或主兜底未归属话题满足阈值，且不在 30 天冷却）
  let proposal = null;
  if (!goHome && llmOk && !explicitTarget && prediction.topic_label) {
    const recurring = effectiveSignal === "recurring_candidate";
    const isMain = Boolean(mainBot) && targetBot === mainBot;
    if (recurring || isMain) {
      let evaluation = null;
      try {
        evaluation = topics.evaluateProposal(store, {
          topicLabel: prediction.topic_label,
          keywords: prediction.search_keywords,
          now: logicalNow,
          recurring,
        });
      } catch {
        evaluation = null;
      }
      if (evaluation && evaluation.due) {
        const suggested =
          String(prediction.proposed_bot_name || "").trim() || `${evaluation.topicLabel}专题`;
        const proposalAt = new Date(logicalNow).toISOString();
        proposal = {
          topicLabel: evaluation.topicLabel,
          keywords: evaluation.keywords,
          count: evaluation.count,
          days: evaluation.days,
          proposedBotName: suggested,
          targetBot: roles.assistant || mainBot || null,
          recurring: Boolean(recurring),
          createdAt: proposalAt,
          lastProposalAt: proposalAt,
        };
        proposal.instruction = buildProposalText(proposal);
        action = "suggest_bot";
      }
    }
  }

  const confidence = llmOk ? prediction.confidence : 0;
  const topicLabel = llmOk ? prediction.topic_label : "";
  const keywordsOut = llmOk ? prediction.search_keywords : [];
  const proposedBotName =
    (llmOk && prediction.proposed_bot_name) || (proposal && proposal.proposedBotName) || null;
  const meta = baseRouteMeta({
    bot: targetBot,
    mainBot,
    action,
    reason: llmOk ? prediction.reason : `LLM_ERR: ${llmError}`,
    botFallback,
  });
  meta.deliveryAction = deliveryAction;
  meta.predictedBot = llmOk ? prediction.bot : null;
  meta.confidence = confidence;
  meta.isTradeOrder = isTradeOrder;
  meta.topicLabel = topicLabel;
  meta.keywords = keywordsOut;
  meta.reuseChatId = deliveryAction === "reuse" ? chatIdOut : null;
  meta.reuseConfidence = llmOk ? prediction.reuse_confidence : 0;
  meta.newBotSignal = effectiveSignal;
  meta.proposedBotName = proposedBotName;
  meta.gateNote = gateNote;
  meta.ocrUsed = ocrUsed;
  meta.ocrReused = ocrReused;
  meta.ocrMs = ocrMs;
  meta.searchMs = searchMs;
  meta.llmMs = llmMs;
  meta.degraded = Boolean(degraded);
  meta.manualBot = manual;
  meta.manualBotName = manual ? manualName : null;
  meta.override = overrideMeta;
  meta.priorChatId = priorChatId;
  meta.proposal = proposal;
  const targetPolicy = topics.policyForBot(targetBot, { mainBot });
  meta.symbol =
    targetPolicy.kind === "trade"
      ? topics.extractSymbol(parsed.instruction, { topicLabel }) ||
        topics.extractSymbol(topicLabel, { topicLabel }) ||
        null
      : null;
  meta.title = titleOut || null;
  meta.llmOk = llmOk;
  meta.model = modelUsed;
  meta.llmModel = modelUsed;
  meta.llmAttempts = llmAttempts.length;
  meta.llmErrorCode = llmOk ? null : llmErrorCode || "llm_unknown";
  meta.llmErrorDetail = llmOk ? null : llmErrorDetail || routerHealth.sanitizeErrorText(llmError);
  meta.incidentReported = incidentReported;
  meta.target = goHome ? "home" : "bot";
  meta.targetLabel = targetBot;
  meta.homeReason = goHome ? homeReason : null;
  meta.homeFolderId = homeTarget ? homeTarget.folderId : null;
  meta.homeWorktree = homeTarget ? homeTarget.worktree : null;
  meta.homePath = homeTarget ? homeTarget.path : null;
  meta.homeAgent = homeTarget ? homeTarget.agent : null;
  meta.homeResolution = homeTarget ? homeTarget.source : null;
  meta.home = homeTarget ? { ...homeTarget } : null;
  meta.rejectedReuseReason = rejectedReuseReason;
  meta.totalMs = Date.now() - realStart;
  if (llmOk && !llmError) meta.llmError = null;
  else if (!llmOk) meta.llmError = llmError;

  // 滚新（旧会话达到轮次/消息上限或跨期）新建/新建 Bot/主话题滚新时，首条附前序 chatId 引用。
  const mainRollover =
    !goHome &&
    Boolean(mainBot) && targetBot === mainBot && deliveryAction === "fallback_main" && modeOut === "new";
  if (!goHome && priorChatId && (deliveryAction === "new" || deliveryAction === "egg_bot" || mainRollover)) {
    const priorLine = `前序会话：${ priorChatId }`;
    if (!String(bodyOut).includes(priorLine)) {
      bodyOut = bodyOut ? `${bodyOut}\n\n${priorLine}` : priorLine;
    }
  }

  return {
    skipped: false,
    targetKind: goHome ? "home" : "bot",
    bot: targetBot,
    mode: modeOut,
    subject: subjectOut,
    body: bodyOut,
    chatId: chatIdOut,
    title: titleOut,
    routeMeta: meta,
    home: homeTarget,
    proposal,
  };
}

// route 抛出异常时的兜底：仍然落 Orca 原生 Home 普通会话，绝不落回总管 Bot。
function buildHomeFallbackRoute({
  env = process.env,
  subject = "",
  body = "",
  mainBot = "",
  reason = "route_exception",
} = {}) {
  const homeTarget = resolveHomeTarget({ env });
  const meta = baseRouteMeta({
    bot: HOME_TARGET_NAME,
    mainBot,
    action: "home",
    reason: "ROUTE_EXCEPTION",
  });
  meta.deliveryAction = "home";
  meta.target = "home";
  meta.targetLabel = HOME_TARGET_NAME;
  meta.homeReason = reason;
  meta.homeFolderId = homeTarget.folderId;
  meta.homeWorktree = homeTarget.worktree;
  meta.homePath = homeTarget.path;
  meta.homeAgent = homeTarget.agent;
  meta.homeResolution = homeTarget.source;
  meta.home = { ...homeTarget };
  meta.degraded = true;
  meta.llmOk = false;
  meta.model = null;
  meta.llmModel = null;
  meta.llmAttempts = 0;
  meta.llmErrorCode = null;
  meta.rejectedReuseReason = null;
  meta.totalMs = 0;
  return {
    skipped: false,
    targetKind: "home",
    bot: HOME_TARGET_NAME,
    mode: "new",
    subject,
    body,
    chatId: null,
    title: null,
    routeMeta: meta,
    home: homeTarget,
    proposal: null,
  };
}

module.exports = {
  resolveRoute,
  buildHomeFallbackRoute,
  resolveModelChain,
  HOME_TARGET_NAME,
  parseComposedBody,
  parseOverrides,
  stripOverridesFromSubject,
  replaceInstructionTail,
  buildRoutedTitle,
  summarizeCore,
  buildRouterPrompt,
  callRouterLLM,
  normalizePrediction,
  parseModelContent,
  buildSearchQuery,
  mapCwdToBot,
  normalizeSearchHits,
  buildProposalText,
  buildProposalRunnerPayload,
  spawnProposal,
  commitRouteSuccess,
  rollbackProposalSpawn: topics.rollbackProposalSpawn,
  hasPositiveTradeAction,
  detectExplicitBotRequest,
  TRADE_NEGATION_RE,
  TRADE_ORDER_NEGATION_RE,
  TRADE_ACTION_RE,
  STRONG_ORDER_RE,
  TRADE_DISCUSSION_RE,
  TRADE_QUESTION_RE,
  TRADE_BARE_NEGATION_RE,
  NEGATED_EXPLICIT_RE,
  RECURRING_INTENT_RE,
  DEICTIC_RE,
  MODEL_CHAIN,
  MAGPIE_DEFAULT_URL,
  ROUTE_TOTAL_BUDGET_MS,
  OCR_BUDGET_MS,
  SEARCH_BUDGET_MS,
  LLM_BUDGET_MS,
  REUSE_CONFIDENCE_MIN,
  LOW_CONFIDENCE_MIN,
  TRADE_CONFIDENCE_MIN,
  ROUTED_TITLE_MAX,
  resolveBotRoles,
  BOT_ROLE_PATTERNS,
};
