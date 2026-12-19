"use strict";

// 话题索引与复用策略（纯本地、可注入 now）：
// - `<A2ORCA_HOME>/topics.json` 持久化本地话题、未归属话题事件与建 Bot 提议；
// - 读/写用原子写 + 目录锁；
// - 按 Bot 类型五类粒度校验复用与滚新；
// - 未归属话题 14 天 ≥3 次且跨 ≥2 天触发建 Bot 提议，提议后冷却 30 天。

const fs = require("node:fs");
const path = require("node:path");

const { paths, withDirLock, writeFileAtomic } = require("./config");

const HOUR_MS = 3600 * 1000;
const DAY_MS = 24 * HOUR_MS;
const PROPOSAL_WINDOW_MS = 14 * DAY_MS;
const PROPOSAL_COOLDOWN_MS = 30 * DAY_MS;
const ACTIVE_TOPIC_WINDOW_MS = 30 * DAY_MS;

const RESEARCH_WINDOW_MS = 14 * DAY_MS;
const PROJECT_WINDOW_MS = 7 * DAY_MS;
const EXAM_WINDOW_MS = 30 * DAY_MS;
const TRADE_WINDOW_MS = 48 * HOUR_MS;
const TRADE_MAX_TURNS = 8;
const WEEKLY_MAX_TURNS = 12;
const WEEKLY_MAX_MESSAGES = 60;
const RESEARCH_MAX_TURNS = 12;
const RESEARCH_MAX_MESSAGES = 60;
const PROJECT_MAX_TURNS = 12;
const EXAM_MAX_TURNS = 15;
const DEFAULT_WINDOW_MS = 7 * DAY_MS;
const DEFAULT_MAX_TURNS = 12;
const DEFAULT_MAX_MESSAGES = 60;

function emptyStore() {
  return { version: 1, topics: [], unassigned: {}, proposals: [], updatedAt: null };
}

function toMs(value) {
  if (value == null || value === "") return null;
  if (typeof value === "number") return Number.isFinite(value) ? value : null;
  if (value instanceof Date) {
    const n = value.getTime();
    return Number.isFinite(n) ? n : null;
  }
  const parsed = Date.parse(String(value));
  return Number.isFinite(parsed) ? parsed : null;
}

function isoOf(now) {
  const ms = toMs(now);
  return new Date(ms == null ? Date.now() : ms).toISOString();
}

function normalizeOptions(opts) {
  if (opts && typeof opts === "object" && ("env" in opts || "path" in opts)) {
    return { env: opts.env || process.env, path: opts.path || null };
  }
  if (opts && typeof opts === "object") return { env: opts, path: null };
  return { env: process.env, path: null };
}

function topicsFile(opts = {}) {
  const { env, path: overridePath } = normalizeOptions(opts);
  if (overridePath) return path.resolve(String(overridePath));
  if (env && env.A2ORCA_TOPICS_PATH) return path.resolve(String(env.A2ORCA_TOPICS_PATH));
  return paths(env).topics;
}

function num(value, fallback = 0) {
  const n = Number(value);
  return Number.isFinite(n) ? n : fallback;
}

function normalizeKeywords(value) {
  const list = Array.isArray(value) ? value : value == null ? [] : [value];
  const out = [];
  for (const item of list) {
    const s = String(item == null ? "" : item).trim();
    if (s && !out.includes(s)) out.push(s);
  }
  return out;
}

function normalizeTopicEntry(entry) {
  const e = entry && typeof entry === "object" ? entry : {};
  return {
    ...e,
    chatId: String(e.chatId == null ? "" : e.chatId).trim(),
    bot: String(e.bot == null ? "" : e.bot).trim(),
    topicLabel: String(e.topicLabel == null ? (e.topic == null ? "" : e.topic) : e.topicLabel).trim(),
    keywords: normalizeKeywords(e.keywords),
    turns: num(e.turns, 0),
    messageCount: num(e.messageCount != null ? e.messageCount : e.messages, 0),
    createdAt: e.createdAt || null,
    lastUsedAt: e.lastUsedAt || e.createdAt || null,
    periodKey: e.periodKey == null ? null : String(e.periodKey),
    lastSnippet: String(e.lastSnippet == null ? "" : e.lastSnippet),
    symbol: e.symbol == null ? null : String(e.symbol).toUpperCase(),
    title: String(e.title == null ? "" : e.title),
    priorChatId: e.priorChatId == null ? null : String(e.priorChatId),
  };
}

function normalizeStore(raw) {
  const base = emptyStore();
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return base;
  if (Array.isArray(raw.topics)) {
    base.topics = raw.topics
      .filter((t) => t && typeof t === "object" && !Array.isArray(t) && String(t.chatId || "").trim())
      .map(normalizeTopicEntry);
  }
  if (raw.unassigned && typeof raw.unassigned === "object" && !Array.isArray(raw.unassigned)) {
    base.unassigned = raw.unassigned;
  }
  if (Array.isArray(raw.proposals)) {
    base.proposals = raw.proposals.filter((p) => p && typeof p === "object");
  }
  base.updatedAt = raw.updatedAt || null;
  if (raw.lastProposalAt) base.lastProposalAt = raw.lastProposalAt;
  return base;
}

function loadTopics(opts = {}) {
  const { env, path: overridePath } = normalizeOptions(opts);
  const file = topicsFile({ env, path: overridePath });
  try {
    const raw = JSON.parse(fs.readFileSync(file, "utf8"));
    return normalizeStore(raw);
  } catch {
    return emptyStore();
  }
}

function saveTopics(store, opts = {}) {
  const { env, path: overridePath } = normalizeOptions(opts);
  const file = topicsFile({ env, path: overridePath });
  const next = normalizeStore(store);
  writeFileAtomic(file, `${JSON.stringify(next, null, 2)}\n`, 0o644);
  return next;
}

// 读-改-写整段持锁：并发发送时不会互相覆盖。mutator 直接修改传入的 store。
function updateTopics(mutator, opts = {}) {
  const normalized = normalizeOptions(opts);
  const env = normalized.env;
  const now = opts && typeof opts === "object" && "now" in opts ? opts.now : null;
  const file = topicsFile({ env, path: normalized.path });
  const lockPath = `${file}.lock`;
  return withDirLock(
    lockPath,
    () => {
      const store = loadTopics({ env, path: file });
      const ret = mutator(store);
      const candidate =
        ret && typeof ret === "object" && Array.isArray(ret.topics) ? ret : store;
      candidate.updatedAt = isoOf(now != null ? now : Date.now());
      saveTopics(candidate, { env, path: file });
      return ret === undefined ? candidate : ret;
    },
    { waitMs: 15000, staleMs: 120000 }
  );
}

// ---------------------------------------------------------------------------
// 会话排除
// ---------------------------------------------------------------------------
const EXCLUDED_TITLE_RES = [
  /^Home(?![A-Za-z0-9_])/i,
  /^\[入口\]/,
  /^bot-group-member-/i,
  /\brun[\s_-]*\d+\b/i,
  /工作台巡检/,
  /定时任务台账/,
];

function isExcludedTitle(title) {
  const s = String(title == null ? "" : title).trim();
  if (!s) return false;
  return EXCLUDED_TITLE_RES.some((re) => re.test(s));
}

function isExcludedSession(session = {}) {
  if (!session || typeof session !== "object") return false;
  const title = session.title != null ? session.title : session.topic;
  const chatId = session.chatId != null ? session.chatId : session.sessionId;
  return isExcludedTitle(title) || isExcludedTitle(chatId);
}

// ---------------------------------------------------------------------------
// 周会期次 / 标的提取 / 策略
// ---------------------------------------------------------------------------
function pad2(n) {
  return String(n).padStart(2, "0");
}

function localDateParts(ms) {
  const d = new Date(ms);
  return { y: d.getFullYear(), m: d.getMonth(), d: d.getDate(), day: d.getDay() };
}

function localDayString(ms) {
  const { y, m, d } = localDateParts(ms);
  return `${y}-${pad2(m + 1)}-${pad2(d)}`;
}

function dateKeyFromParts(y, m, d) {
  const date = new Date(y, m, d, 12, 0, 0);
  return `${date.getFullYear()}-${pad2(date.getMonth() + 1)}-${pad2(date.getDate())}`;
}

// 周一/二/三 → 本周三会（周三全天归周三会，避免周二晚与周三上午同场素材拆两个会话）；
// 周四–周日 → 本周末会（锚定同一周周六）。
function meetingPeriodKey(now = Date.now()) {
  const ms = toMs(now);
  const base = ms == null ? Date.now() : ms;
  const { y, m, d, day } = localDateParts(base);
  if (day === 1 || day === 2 || day === 3) {
    const offset = 3 - day;
    const date = new Date(y, m, d + offset, 12, 0, 0);
    return `${localDayString(date.getTime())}|周三会`;
  }
  let offset;
  if (day === 0) offset = -1;
  else offset = 6 - day;
  const date = new Date(y, m, d + offset, 12, 0, 0);
  return `${localDayString(date.getTime())}|周末会`;
}

function policyForBot(bot, opts = {}) {
  const name = String(bot == null ? "" : bot).trim();
  const mainBot = String(
    typeof opts === "string"
      ? opts
      : opts && typeof opts === "object" && opts.mainBot != null
        ? opts.mainBot
        : ""
  ).trim();
  if (mainBot && name === mainBot) {
    return {
      kind: "project",
      windowMs: PROJECT_WINDOW_MS,
      maxTurns: PROJECT_MAX_TURNS,
      maxMessages: Infinity,
    };
  }
  if (name.includes("交易执行")) {
    return {
      kind: "trade",
      windowMs: TRADE_WINDOW_MS,
      maxTurns: TRADE_MAX_TURNS,
      maxMessages: Infinity,
    };
  }
  if (name.includes("备考")) {
    return {
      kind: "exam",
      windowMs: EXAM_WINDOW_MS,
      maxTurns: EXAM_MAX_TURNS,
      maxMessages: Infinity,
    };
  }
  if (name.includes("周会")) {
    return {
      kind: "weekly",
      windowMs: Infinity,
      maxTurns: WEEKLY_MAX_TURNS,
      maxMessages: WEEKLY_MAX_MESSAGES,
    };
  }
  if (name.includes("研究执行")) {
    return {
      kind: "research",
      windowMs: RESEARCH_WINDOW_MS,
      maxTurns: RESEARCH_MAX_TURNS,
      maxMessages: RESEARCH_MAX_MESSAGES,
    };
  }
  if (/thesismethod|a2orca|opendesign/i.test(name)) {
    return {
      kind: "project",
      windowMs: PROJECT_WINDOW_MS,
      maxTurns: PROJECT_MAX_TURNS,
      maxMessages: Infinity,
    };
  }
  return {
    kind: "default",
    windowMs: DEFAULT_WINDOW_MS,
    maxTurns: DEFAULT_MAX_TURNS,
    maxMessages: DEFAULT_MAX_MESSAGES,
  };
}

const SYMBOL_STOPWORDS = new Set([
  "BOT", "ORCA", "APP", "API", "AI", "US", "USA", "USD", "USDT", "USDC", "CNY", "RMB", "HKD",
  "EUR", "ETF", "IPO", "CEO", "CFO", "CAGR", "PE", "PS", "PB", "ROE", "ROIC", "GM", "EBITDA",
  "DCF", "NAV", "TP", "SL", "LLM", "GPT", "GPU", "CPU", "HTTP", "HTTPS", "URL", "OK", "YES",
  "NO", "THE", "AND", "FOR", "WITH", "NOT", "BUT", "THIS", "THAT", "FROM", "INTO", "ONTO",
  "OVER", "UNDER", "ABOUT", "ALL", "NEW", "OLD", "BUY", "SELL", "LONG", "SHORT", "CALL", "PUT",
  "STOP", "LIMIT", "MA", "EMA", "RSI", "MACD", "KDJ", "FINMODEL", "SKILL", "JSON", "CSV", "LOG",
  // 券商 / 交易所 / 市场词（避免「在 IBKR 买 500 刀 NVDA」把 IBKR 当标的）
  "IBKR", "FUTU", "MOOMOO", "BINANCE", "OKX", "HYPERLIQUID", "POLYMARKET", "BYBIT", "DERIBIT",
  "HL", "PM", "HK", "CN", "SH", "SZ", "BJ", "NYSE", "NASDAQ", "AMEX", "CBOE", "CME", "COMEX",
  "LSE", "TSE", "SGX", "BROKER",
]);

function collectSymbolCandidates(text) {
  const s = String(text == null ? "" : text);
  if (!s.trim()) return [];
  const out = [];
  const add = (value) => {
    const up = String(value == null ? "" : value).trim().toUpperCase();
    if (up && !out.includes(up)) out.push(up);
  };
  const explicitRe = /(?<![A-Za-z0-9])(?:\d{6}\.(?:SH|SZ|BJ)|\d{4,5}\.HK)(?![A-Za-z0-9])/ig;
  let m;
  while ((m = explicitRe.exec(s))) add(m[0]);
  if (out.length) return out;
  const upper = s.match(/(?<![A-Za-z0-9])[A-Z][A-Z0-9]{1,14}(?![A-Za-z0-9])/g) || [];
  const upperValid = upper.filter((token) => !SYMBOL_STOPWORDS.has(token.toUpperCase()));
  if (upperValid.length) {
    for (const token of upperValid) add(token);
    return out;
  }
  const any = s.match(/(?<![A-Za-z0-9])[A-Za-z][A-Za-z0-9]{1,14}(?![A-Za-z0-9])/g) || [];
  for (const token of any) {
    const up = token.toUpperCase();
    if (!SYMBOL_STOPWORDS.has(up)) add(up);
  }
  return out;
}

// 命中多个不同 ticker 候选时拒绝（返回 null），除非 opts.topicLabel/preferred 能唯一规整到其中一个。
function extractSymbol(text, opts = {}) {
  const candidates = collectSymbolCandidates(text);
  if (!candidates.length) return null;
  if (candidates.length === 1) return candidates[0];
  const preferredText = opts && typeof opts === "object" ? opts.preferred || opts.topicLabel || null : null;
  if (preferredText) {
    const preferred = collectSymbolCandidates(preferredText);
    if (preferred.length === 1 && candidates.includes(preferred[0])) return preferred[0];
  }
  return null;
}

function validateReuse(candidate, opts = {}) {
  const { bot, now = Date.now(), instruction = "", topicLabel = "", symbol = null, forceNew = false } = opts;
  const nowMs = toMs(now) == null ? Date.now() : toMs(now);
  if (!candidate || typeof candidate !== "object") return { ok: false, reason: "missing_candidate" };
  if (isExcludedSession(candidate)) return { ok: false, reason: "excluded_session" };
  if (forceNew) return { ok: false, reason: "force_new" };
  const targetBot = String(bot == null ? "" : bot).trim();
  const candBot = String(candidate.bot == null ? "" : candidate.bot).trim();
  if (candBot !== targetBot) return { ok: false, reason: "bot_mismatch" };

  const policy = policyForBot(targetBot, { mainBot: opts.mainBot });
  const priorChatId = candidate.chatId ? String(candidate.chatId) : undefined;
  const rollover = (reason) => ({ ok: false, reason, rollover: true, priorChatId });
  const reject = (reason) => ({ ok: false, reason, rollover: false });

  const lastMs =
    toMs(candidate.lastUsedAt) != null
      ? toMs(candidate.lastUsedAt)
      : toMs(candidate.createdAt) != null
        ? toMs(candidate.createdAt)
        : nowMs;
  const turns = num(candidate.turns, 0);
  const messageCount = num(candidate.messageCount != null ? candidate.messageCount : candidate.messages, 0);

  if (policy.kind === "weekly") {
    const currentPeriod = meetingPeriodKey(nowMs);
    let candPeriod = candidate.periodKey || null;
    if (!candPeriod) {
      const ts = toMs(candidate.lastUsedAt) != null ? toMs(candidate.lastUsedAt) : toMs(candidate.createdAt);
      if (ts != null) candPeriod = meetingPeriodKey(ts);
    }
    if (!candPeriod || candPeriod !== currentPeriod) return rollover("period_mismatch");
    if (turns >= policy.maxTurns) return rollover("turns_exceeded");
    if (messageCount >= policy.maxMessages) return rollover("messages_exceeded");
    return { ok: true, reason: "ok", policy: policy.kind };
  }

  if (policy.kind === "trade") {
    const curSymbol =
      (symbol ? String(symbol).trim().toUpperCase() : "") ||
      extractSymbol(instruction, { topicLabel }) ||
      extractSymbol(topicLabel, { topicLabel });
    const candTopic = candidate.topicLabel || candidate.topic || candidate.title || "";
    const candSymbol =
      (candidate.symbol ? String(candidate.symbol).trim().toUpperCase() : "") ||
      extractSymbol(candTopic, { topicLabel: candTopic });
    if (!curSymbol) return reject("no_symbol");
    if (!candSymbol || candSymbol !== curSymbol) return reject("symbol_mismatch");
    if (nowMs - lastMs > policy.windowMs) return rollover("window_exceeded");
    if (turns >= policy.maxTurns) return rollover("turns_exceeded");
    return { ok: true, reason: "ok", policy: policy.kind, symbol: curSymbol };
  }

  if (nowMs - lastMs > policy.windowMs) return rollover("window_exceeded");
  if (turns >= policy.maxTurns) return rollover("turns_exceeded");
  if (Number.isFinite(policy.maxMessages) && messageCount >= policy.maxMessages) return rollover("messages_exceeded");
  return { ok: true, reason: "ok", policy: policy.kind };
}

// ---------------------------------------------------------------------------
// 未归属话题与建 Bot 提议
// ---------------------------------------------------------------------------
function topicKey(topicLabel) {
  return String(topicLabel == null ? "" : topicLabel).trim().toLowerCase().replace(/\s+/g, " ");
}

function pruneEvents(events, nowMs) {
  const out = [];
  for (const ev of Array.isArray(events) ? events : []) {
    const ts = toMs(ev);
    if (ts == null) continue;
    if (nowMs - ts > PROPOSAL_WINDOW_MS) continue;
    if (ts > nowMs) continue;
    out.push(ts);
  }
  return out;
}

function evaluateProposal(store, { topicLabel, keywords = [], now = Date.now(), recurring = false } = {}) {
  const label = String(topicLabel == null ? "" : topicLabel).trim();
  const key = topicKey(label);
  const nowMs = toMs(now) == null ? Date.now() : toMs(now);
  if (!key) {
    return {
      key,
      topicLabel: label,
      keywords: normalizeKeywords(keywords),
      due: false,
      qualifies: false,
      cooldown: false,
      count: 0,
      days: [],
      events: [],
      lastProposalAt: null,
    };
  }
  const rec = (store && store.unassigned && store.unassigned[key]) || {};
  const events = pruneEvents(rec.events, nowMs).concat([nowMs]);
  const count = events.length;
  const days = [...new Set(events.map((ts) => localDayString(ts)))].sort();
  const lastProposalAt = rec.lastProposalAt || null;
  const lastMs = toMs(lastProposalAt);
  const cooldown = lastMs != null && nowMs - lastMs < PROPOSAL_COOLDOWN_MS;
  const qualifies = recurring ? true : count >= 3 && days.length >= 2;
  const due = qualifies && !cooldown;
  const kw = normalizeKeywords([...(Array.isArray(rec.keywords) ? rec.keywords : []), ...normalizeKeywords(keywords)]);
  return {
    key,
    topicLabel: label,
    keywords: kw,
    due,
    qualifies,
    cooldown,
    count,
    days,
    events,
    lastProposalAt,
  };
}

function recordUnassigned(store, { topicLabel, keywords = [], now = Date.now(), recurring = false, proposedBotName = null } = {}) {
  if (!store || typeof store !== "object") throw new Error("store 不能为空");
  if (!store.unassigned || typeof store.unassigned !== "object" || Array.isArray(store.unassigned)) store.unassigned = {};
  if (!Array.isArray(store.proposals)) store.proposals = [];
  const evaluation = evaluateProposal(store, { topicLabel, keywords, now, recurring });
  if (!evaluation.key) return { proposal: null, evaluation };
  const nowMs = toMs(now) == null ? Date.now() : toMs(now);
  const nowIso = new Date(nowMs).toISOString();
  const prev = store.unassigned[evaluation.key] || {};
  const rec = {
    topicLabel: evaluation.topicLabel,
    keywords: evaluation.keywords,
    events: evaluation.events.map((ts) => new Date(ts).toISOString()),
    firstSeenAt: prev.firstSeenAt || nowIso,
    lastSeenAt: nowIso,
    lastProposalAt: prev.lastProposalAt || null,
    proposalCount: num(prev.proposalCount, 0),
    proposedBotName: prev.proposedBotName || null,
  };
  let proposal = null;
  if (evaluation.due) {
    const suggested = String(proposedBotName || prev.proposedBotName || "").trim() || `${evaluation.topicLabel}专题`;
    proposal = {
      topicLabel: evaluation.topicLabel,
      keywords: evaluation.keywords,
      count: evaluation.count,
      days: evaluation.days,
      proposedBotName: suggested,
      recurring: Boolean(recurring),
      createdAt: nowIso,
      lastProposalAt: nowIso,
    };
    rec.lastProposalAt = nowIso;
    rec.proposalCount += 1;
    rec.proposedBotName = suggested;
    store.unassigned[evaluation.key] = rec;
    store.proposals.push(proposal);
    store.lastProposalAt = nowIso;
  } else {
    store.unassigned[evaluation.key] = rec;
  }
  return { proposal, evaluation };
}

// 成功投递后更新 topics：reuse 累加 turns/messageCount，new 添加话题，未归属/提议落盘。
function applyRouteSuccess(store, { routeMeta = {}, chatId = null, bot = null, mainBot = "", launched = false, mode = null, title = null, subject = "", now = Date.now() } = {}) {
  if (!store || typeof store !== "object") throw new Error("store 不能为空");
  if (!Array.isArray(store.topics)) store.topics = [];
  if (!store.unassigned || typeof store.unassigned !== "object") store.unassigned = {};
  if (!Array.isArray(store.proposals)) store.proposals = [];

  const nowMs = toMs(now) == null ? Date.now() : toMs(now);
  const nowIso = new Date(nowMs).toISOString();
  const meta = routeMeta || {};
  const deliveryAction = String(meta.deliveryAction || meta.action || "").trim();
  const resolvedMainBot = String(mainBot || meta.mainBot || "").trim();
  const finalBot = String(bot || meta.bot || "").trim() || resolvedMainBot;
  const policy = policyForBot(finalBot, { mainBot: resolvedMainBot });
  const label = String(meta.topicLabel == null ? "" : meta.topicLabel).trim();
  const keywords = normalizeKeywords(meta.keywords);
  const snippet = String(meta.lastSnippet != null ? meta.lastSnippet : subject || "").slice(0, 200);
  const chatKey = chatId == null ? "" : String(chatId).trim();
  const reuseChatId = meta.reuseChatId == null ? "" : String(meta.reuseChatId).trim();
  const staleFallback = Boolean(
    deliveryAction === "reuse" && launched && reuseChatId && chatKey && chatKey !== reuseChatId
  );
  let proposal = null;

  if (deliveryAction === "reuse" && chatKey && !staleFallback) {
    let entry = store.topics.find((t) => String(t.chatId) === chatKey && String(t.bot || "") === finalBot);
    if (!entry) entry = store.topics.find((t) => String(t.chatId) === chatKey);
    if (entry) {
      entry.turns = num(entry.turns, 0) + 1;
      entry.messageCount = num(entry.messageCount, 0) + 2;
      entry.lastUsedAt = nowIso;
      entry.updatedAt = nowIso;
      if (snippet) entry.lastSnippet = snippet;
      if (keywords.length) entry.keywords = normalizeKeywords([...(entry.keywords || []), ...keywords]);
      if (label && !entry.topicLabel) entry.topicLabel = label;
      if (policy.kind === "weekly") entry.periodKey = meetingPeriodKey(nowMs);
      if (meta.symbol || (policy.kind === "trade" && !entry.symbol)) {
        entry.symbol =
          String(
            meta.symbol ||
              extractSymbol(label || subject || "", { topicLabel: label }) ||
              ""
          ).toUpperCase() || null;
      }
      // 正常 reuse 不改写本地 title（search 来源旧会话的实际标题可能不同）；只有 stale fallback 或 launched 才写。
      if ((launched || staleFallback) && title) entry.title = String(title);
    } else {
      entry = normalizeTopicEntry({
        chatId: chatKey,
        bot: finalBot,
        topicLabel: label,
        keywords,
        turns: 1,
        messageCount: 2,
        createdAt: nowIso,
        lastUsedAt: nowIso,
        periodKey: policy.kind === "weekly" ? meetingPeriodKey(nowMs) : null,
        lastSnippet: snippet,
        symbol:
          policy.kind === "trade"
            ? meta.symbol || extractSymbol(label || subject || "", { topicLabel: label }) || null
            : null,
        title: title ? String(title) : "",
      });
      store.topics.push(entry);
    }
  } else if (launched && chatKey && mode !== "entry") {
    // 复用会话已 stale → 新 launch 成功：清掉死 reuseChatId，避免下次还命中死会话。
    if (staleFallback) {
      store.topics = store.topics.filter((t) => String(t.chatId || "") !== reuseChatId);
    }
    // entry 通道是固定入口会话，不进话题索引；只记录真正的新话题会话。
    const shouldRecord =
      staleFallback || Boolean(label) || deliveryAction === "new" || deliveryAction === "egg_bot";
    if (shouldRecord) {
      let entry = store.topics.find((t) => String(t.chatId) === chatKey);
      if (entry) {
        entry.bot = finalBot;
        entry.topicLabel = label || entry.topicLabel;
        entry.keywords = normalizeKeywords([...(entry.keywords || []), ...keywords]);
        entry.lastUsedAt = nowIso;
        entry.updatedAt = nowIso;
        entry.messageCount = num(entry.messageCount, 0) + 2;
        if (snippet) entry.lastSnippet = snippet;
        if (policy.kind === "weekly") entry.periodKey = meetingPeriodKey(nowMs);
        if (title) entry.title = String(title);
      } else {
        entry = normalizeTopicEntry({
          chatId: chatKey,
          bot: finalBot,
          topicLabel: label,
          keywords,
          turns: 1,
          messageCount: 2,
          createdAt: nowIso,
          lastUsedAt: nowIso,
          periodKey: policy.kind === "weekly" ? meetingPeriodKey(nowMs) : null,
          lastSnippet: snippet,
          symbol:
          policy.kind === "trade"
            ? meta.symbol || extractSymbol(label || subject || "", { topicLabel: label }) || null
            : null,
          title: title ? String(title) : "",
          priorChatId: meta.priorChatId || (staleFallback ? reuseChatId : null),
        });
        store.topics.push(entry);
      }
    }
  }

  if (label) {
    const isMain = Boolean(resolvedMainBot) && finalBot === resolvedMainBot;
    const recurring = meta.newBotSignal === "recurring_candidate";
    const planned = Boolean(meta.proposal);
    if (isMain || recurring || planned) {
      const rec = recordUnassigned(store, {
        topicLabel: label,
        keywords,
        now: nowMs,
        recurring,
        proposedBotName: meta.proposedBotName || (meta.proposal && meta.proposal.proposedBotName) || null,
      });
      if (rec.proposal) proposal = rec.proposal;
    }
  }
  return { proposal, store };
}

// 回滚一次 spawn 失败/未确认的提议：清掉 lastProposalAt、proposalCount 与 proposals 记录。
// send.js/router.js 与 detached proposal-runner 共用，保证异步失败与同步失败同逻辑。
function rollbackProposalInStore(store, proposal) {
  if (!store || !proposal) return;
  const key = topicKey(proposal.topicLabel);
  const rec = store.unassigned && store.unassigned[key];
  if (rec && String(rec.lastProposalAt || "") === String(proposal.createdAt || proposal.lastProposalAt || "")) {
    rec.lastProposalAt = null;
    rec.proposalCount = Math.max(0, (Number(rec.proposalCount) || 0) - 1);
  }
  if (Array.isArray(store.proposals)) {
    let idx = store.proposals.findIndex(
      (p) => p && p.topicLabel === proposal.topicLabel && p.createdAt === proposal.createdAt
    );
    if (idx < 0) {
      for (let i = store.proposals.length - 1; i >= 0; i -= 1) {
        if (store.proposals[i] && store.proposals[i].topicLabel === proposal.topicLabel) {
          idx = i;
          break;
        }
      }
    }
    if (idx >= 0) store.proposals.splice(idx, 1);
  }
  if (store.lastProposalAt && store.lastProposalAt === proposal.createdAt) {
    store.lastProposalAt = null;
  }
}

function rollbackProposalSpawn(proposal, { env = process.env, now = Date.now() } = {}) {
  if (!proposal) return;
  try {
    updateTopics(
      (store) => {
        rollbackProposalInStore(store, proposal);
      },
      { env, now }
    );
  } catch {
    /* 回滚失败不阻塞已完成的投递 */
  }
}

module.exports = {
  rollbackProposalInStore,
  rollbackProposalSpawn,
  emptyStore,
  normalizeStore,
  normalizeTopicEntry,
  loadTopics,
  saveTopics,
  updateTopics,
  topicsFile,
  isExcludedTitle,
  isExcludedSession,
  meetingPeriodKey,
  localDayString,
  policyForBot,
  extractSymbol,
  collectSymbolCandidates,
  validateReuse,
  topicKey,
  evaluateProposal,
  recordUnassigned,
  applyRouteSuccess,
  normalizeKeywords,
  toMs,
  PROPOSAL_WINDOW_MS,
  PROPOSAL_COOLDOWN_MS,
  ACTIVE_TOPIC_WINDOW_MS,
  RESEARCH_WINDOW_MS,
  PROJECT_WINDOW_MS,
  EXAM_WINDOW_MS,
  TRADE_WINDOW_MS,
  TRADE_MAX_TURNS,
  WEEKLY_MAX_TURNS,
  WEEKLY_MAX_MESSAGES,
  RESEARCH_MAX_TURNS,
  RESEARCH_MAX_MESSAGES,
  PROJECT_MAX_TURNS,
  EXAM_MAX_TURNS,
};
