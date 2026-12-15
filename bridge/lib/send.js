"use strict";

const crypto = require("node:crypto");
const path = require("node:path");

const { loadConfig, updateConfig, acquireDirLock, paths } = require("./config");
const { resolveChat, withEntry, entryName } = require("./entry");
const { resolveBot } = require("./bots");
const { truncate } = require("./compose");
const outbox = require("./outbox");
const { findOrca, runOrca, runOrcaJson } = require("./orca");
const { notifyFailure } = require("./notify");

const RETRY_DELAY_MS = 1500;
const AGENT_CALL_TIMEOUT_MS = 30000;
const RENAME_TIMEOUT_MS = 15000;
const ENTRY_LOCK_WAIT_MS = 150000;
const ENTRY_LOCK_STALE_MS = 300000;
const NEW_CHAT_TITLE_MAX = 80;
const PROMPT_HEADER = "[来自 A2Orca（单向派活，无需回信）]";

const SLEEP_BUFFER = new Int32Array(new SharedArrayBuffer(4));
function sleepSync(ms) {
  Atomics.wait(SLEEP_BUFFER, 0, 0, ms);
}

function compactError(error) {
  return String(error == null ? "" : error)
    .replace(/\s+/g, " ")
    .trim()
    .slice(0, 400);
}

const DEFAULT_FROM = "app:a2orca";
const A2ORCA_DEFAULT_HANDLES = new Set(["a2orca", DEFAULT_FROM]);
// orca_session_id:<id> 是聊天身份，不是发件人句柄；旧 outbox 条目可能存过。
const INVALID_FROM_HANDLE = /^orca_session_id:/i;

// a2orca CLI / App 的默认句柄统一为 app:a2orca（含旧别名 a2orca 与空值）；
// 显式传进来的其它句柄（Chrome 的 ext:orca-select 等）原样保留。
// 现在只用于会话标题与 outbox 记录，不再拼进 orca 命令行参数。
function resolveFrom({ from } = {}) {
  const raw = from == null ? "" : String(from).trim();
  if (!raw || INVALID_FROM_HANDLE.test(raw) || A2ORCA_DEFAULT_HANDLES.has(raw)) return DEFAULT_FROM;
  return raw;
}

// 新通道：直接调 orca agent launch/send，在目标 bot 的主目录里开普通结构化聊天会话。
// 不再走 orchestration send --to bot:...，因为服务端会自动注入回信通道指令，
// Bot 一调用就报 terminal_not_found。
function agentLaunchArgv({ bot, agent, home, prompt }) {
  return [
    "agent",
    "launch",
    "--environment",
    "local",
    "--agent",
    String(agent),
    "--worktree",
    `path:${home}`,
    "--surface",
    "chat",
    "--prompt",
    String(prompt),
    "--json",
  ];
}

function agentSendArgv({ chatId, prompt }) {
  return [
    "agent",
    "send",
    "--environment",
    "local",
    "--id",
    String(chatId),
    "--text",
    String(prompt),
    "--json",
  ];
}

// 发出去的完整消息：正文前加单向派活头，明确无回信通道。不得出现 Reply:/botRequest 等指令。
function buildPrompt({ subject, body }) {
  const subjectText = String(subject == null ? "" : subject).trim() || "未命名";
  const bodyText = String(body == null ? "" : body);
  return [PROMPT_HEADER, `Subject: ${subjectText}`, "", bodyText].join("\n");
}

function newChatTitle({ from, subject }) {
  const prefix = String(from || DEFAULT_FROM).trim() || DEFAULT_FROM;
  const subjectText = String(subject == null ? "" : subject).trim() || "未命名";
  return truncate(`${prefix}: ${subjectText}`, NEW_CHAT_TITLE_MAX).text;
}

function extractLaunchSessionId(json) {
  const result = (json && json.result) || {};
  const outcome = (result && result.outcome) || {};
  const id = outcome.sessionId || result.sessionId || (json && json.sessionId);
  return id == null ? null : String(id).trim() || null;
}

function normalizeErrorCode(code) {
  return String(code == null ? "" : code).trim().toLowerCase();
}

function callTimeoutMs(timeoutMs) {
  const n = Number(timeoutMs);
  if (!Number.isFinite(n) || n <= 0) return AGENT_CALL_TIMEOUT_MS;
  return Math.min(n, AGENT_CALL_TIMEOUT_MS);
}

function structuredError(json) {
  const err = json && json.error;
  if (!err) return { code: "", message: "", data: null };
  if (typeof err === "string") return { code: "", message: err, data: null };
  if (typeof err === "object") {
    const data = err.data && typeof err.data === "object" ? err.data : null;
    return {
      code: normalizeErrorCode(err.code),
      message: String(err.message == null ? "" : err.message),
      data,
    };
  }
  return { code: "", message: String(err), data: null };
}

function extractRetryLaunchId(data) {
  const id = data && (data.operationId || data.operation_id);
  return id == null ? "" : String(id).trim();
}

function extractRetryRequestId(data) {
  const id = data && (data.orchestrationRequestId || data.orchestration_request_id);
  return id == null ? "" : String(id).trim();
}

const UNKNOWN_RESULT_CODES = new Set([
  "agent_session_operation_unknown",
  "operation_unknown",
  "runtime_timeout",
  "runtime_unavailable",
]);

function isUnknownResultCode(code) {
  const c = normalizeErrorCode(code);
  if (!c) return true;
  if (UNKNOWN_RESULT_CODES.has(c)) return true;
  return c.includes("operation_unknown") || c.includes("runtime_timeout") || c.includes("runtime_unavailable");
}

// 失败分三类：
// - replay：结果未知但 CLI 给了可原样重放的 id（launch 的 operationId / send 的 orchestrationRequestId）
// - unknown：结果未知且拿不到 id（含 spawn 超时、无 JSON、无结构化 code）——绝不自动 fresh 重试
// - explicit：有明确结构化失败码（invalid_argument / chat_not_found / runtime_busy 等）
function classifyFailure(run, mode) {
  const json = run && run.json ? run.json : null;
  const info = structuredError(json);
  const code = info.code;
  const error = (run && run.error) || info.message || "没送出去";
  const retryId = mode === "launch" ? extractRetryLaunchId(info.data) : extractRetryRequestId(info.data);
  if (retryId) return { kind: "replay", retryId, code, error, json };
  if (!json || !code || isUnknownResultCode(code)) return { kind: "unknown", code, error, json };
  return { kind: "explicit", code, error, json };
}

function unknownResultError(error) {
  const base = compactError(error) || "没送出去";
  if (base.includes("结果未知，未自动重试，请先核对会话")) return base;
  return compactError(`结果未知，未自动重试，请先核对会话：${base}`);
}

function launchOutcomeError(outcome, result) {
  const kind = String(outcome.kind).trim();
  const worktreeId = outcome.worktreeId || (result && result.worktreeId) || "未知";
  const handle = outcome.handle || outcome.terminalId || outcome.paneId || outcome.targetHandle || "";
  const detail = [`outcome.kind=${kind}`, `worktreeId=${worktreeId}`];
  if (handle) detail.push(`handle=${handle}`);
  return `该 bot/agent 无法以 chat 模式启动（${detail.join("，")}），未记为已派活；请在 Orca 里确认是否开了终端会话`;
}

function launchOnce({ bin, bot, agent, home, prompt, env, timeoutMs, retryLaunchId }) {
  const baseArgv = agentLaunchArgv({ bot, agent, home, prompt });
  const argv = retryLaunchId ? [...baseArgv, "--retry-launch", String(retryLaunchId)] : baseArgv;
  const run = runOrcaJson(bin, argv, { timeoutMs: callTimeoutMs(timeoutMs), env });
  if (!run.ok) {
    const failure = classifyFailure(run, "launch");
    if (failure.kind === "replay") {
      return {
        ok: false,
        argv,
        failureKind: "replay",
        retryLaunchId: failure.retryId,
        code: failure.code,
        error: failure.error,
        json: failure.json,
      };
    }
    return {
      ok: false,
      argv,
      failureKind: failure.kind,
      code: failure.code,
      error: failure.error,
      json: failure.json,
    };
  }
  const json = run.json || {};
  const result = json.result || {};
  const outcome = result.outcome || {};
  const kindRaw = outcome.kind;
  const kind = kindRaw == null ? "" : String(kindRaw).trim();
  // --surface chat 若回退成 terminal（kind 存在且不是 structured），不能当成功，也不能重试再开一个终端。
  if (kind && kind !== "structured") {
    return {
      ok: false,
      nonRetryable: true,
      failureKind: "nonRetryable",
      error: launchOutcomeError(outcome, result),
      argv,
      json,
      outcome,
    };
  }
  const sessionId = extractLaunchSessionId(json);
  if (!sessionId) {
    return {
      ok: false,
      nonRetryable: true,
      failureKind: "unknown",
      error: "orca agent launch 没有返回 result.outcome.sessionId",
      argv,
      json,
    };
  }
  const receipt = result.receipt || outcome.receipt || {};
  return {
    ok: true,
    argv,
    launched: true,
    chatUsed: null,
    sessionId,
    messageId: result.messageId || outcome.messageId || receipt.requestId || null,
  };
}

function sendOnce({ bin, chatId, prompt, env, timeoutMs, retryRequestId }) {
  const baseArgv = agentSendArgv({ chatId, prompt });
  const argv = retryRequestId ? [...baseArgv, "--retry-request", String(retryRequestId)] : baseArgv;
  const run = runOrcaJson(bin, argv, { timeoutMs: callTimeoutMs(timeoutMs), env });
  if (!run.ok) {
    const failure = classifyFailure(run, "send");
    const stale =
      failure.kind === "explicit"
        ? failure.code
          ? isStaleSessionError({ code: failure.code, message: failure.error })
          : isStaleSessionError(failure.error)
        : false;
    const base = {
      ok: false,
      argv,
      chatUsed: chatId,
      failureKind: failure.kind,
      code: failure.code,
      error: failure.error,
      json: failure.json,
    };
    if (failure.kind === "replay") base.retryRequestId = failure.retryId;
    if (failure.kind === "explicit") base.stale = stale;
    return base;
  }
  const result = (run.json && run.json.result) || {};
  if (result.status && result.status !== "accepted") {
    return {
      ok: false,
      argv,
      chatUsed: chatId,
      failureKind: "unknown",
      error: `orca agent send 返回状态：${result.status}`,
      json: run.json,
    };
  }
  const receipt = result.receipt || {};
  return {
    ok: true,
    argv,
    launched: false,
    chatUsed: chatId,
    sessionId: chatId,
    messageId:
      result.messageId || (result.message && result.message.id) || receipt.requestId || null,
  };
}

// 只有明确的「会话不存在 / 已失效 / 已关闭」才值得抛弃已建立的会话。
// 优先看结构化 error.code，避免泛化字符串把瞬时错误误判成会话失效。
const STALE_ERROR_CODES = new Set([
  "chat_not_found",
  "session_not_found",
  "agent_session_not_found",
  "chat_closed",
  "session_closed",
  "chat_ended",
  "session_ended",
  "chat_expired",
  "session_expired",
]);

function isStaleCode(code) {
  const c = normalizeErrorCode(code);
  if (!c) return false;
  if (STALE_ERROR_CODES.has(c)) return true;
  return /(?:chat|session)[_-]?(?:not[_-]?found|closed|ended|expired|invalid|missing|not[_-]?live)/.test(
    c
  );
}

const STALE_SESSION_PATTERNS = [
  /\b(?:session|chat)\b[^\n]{0,40}?\b(?:not\s*found|not\s*exist|does\s+not\s+exist|no\s+longer|expired|revoked|invalid|unknown|closed|ended|deleted|archived|gone|not\s+live)\b/i,
  /\b(?:invalid|unknown|missing|closed|ended|dead)\s+(?:session|chat)\b/i,
  /\bnot\s+a\s+valid\s+(?:session|chat)\b/i,
  /(?:session|chat)[_\s-]*(?:not[_\s-]*found|invalid|unknown|expired|closed|ended)/i,
  /no\s+such\s+(?:session|chat)/i,
  /\b(?:chat|session|conversation)\s+(?:was|is|has\s+been)\s+(?:closed|ended|deleted|archived)\b/i,
  /\b(?:chat|session|conversation)\b[^\n]{0,40}?\bhas\s+ended\b/i,
  /\b(?:chat|session|conversation)\b[^\n]{0,40}?\bnot\s+live\b/i,
  /(?:会话|聊天)[^\n，。]{0,12}(?:不存在|无效|已失效|失效|找不到|已删除|已关闭|已结束|已过期|已归档)/,
  /(?:不存在|无效|已关闭|已结束)的会话/,
];

function isStaleText(text) {
  return STALE_SESSION_PATTERNS.some((re) => re.test(text));
}

function isStaleSessionError(error) {
  if (error && typeof error === "object") {
    const code = normalizeErrorCode(error.code);
    if (code) return isStaleCode(code);
    return isStaleText(String(error.message || error.error || ""));
  }
  const text = String(error == null ? "" : error);
  if (!text) return false;
  if (!/\s/.test(text) && isStaleCode(text)) return true;
  return isStaleText(text);
}

function finalFailure(run, attempts, fallbackError) {
  const base = run.error || fallbackError || "没送出去";
  const unknownish = run.failureKind === "unknown" || run.failureKind === "replay";
  return {
    ok: false,
    error: unknownish ? unknownResultError(base) : compactError(base) || "没送出去",
    attempts,
    failureKind: run.failureKind || "unknown",
  };
}

// 失败重试一次：结果未知且有 replay id 时原样带 --retry-launch / --retry-request 重放；
// 结果未知但无 id 绝不 fresh 重试；明确失败才允许一次普通重试或 stale fallback。
function attemptDelivery(opts) {
  const { bin, bot, chat, subject, body, env, timeoutMs } = opts;
  const prompt = buildPrompt({ subject, body });

  const launch = (retryLaunchId) => {
    const info = resolveBot({ bot, env });
    if (!info.ok) {
      return { ok: false, error: info.error, nonRetryable: true, failureKind: "nonRetryable" };
    }
    return launchOnce({
      bin,
      bot,
      agent: info.agent,
      home: info.home,
      prompt,
      env,
      timeoutMs,
      retryLaunchId,
    });
  };

  if (chat) {
    let attempts = 1;
    let run = sendOnce({ bin, chatId: chat, prompt, env, timeoutMs });
    if (run.ok) return { ...run, attempts };
    if (run.failureKind === "replay" && run.retryRequestId) {
      sleepSync(RETRY_DELAY_MS);
      attempts += 1;
      const retried = sendOnce({
        bin,
        chatId: chat,
        prompt,
        env,
        timeoutMs,
        retryRequestId: run.retryRequestId,
      });
      if (retried.ok) return { ...retried, attempts };
      return finalFailure(retried, attempts, run.error);
    }
    if (run.failureKind === "unknown" || run.failureKind === "nonRetryable" || run.nonRetryable) {
      return finalFailure(run, attempts);
    }
    const staleEntry = run.stale === true;
    sleepSync(RETRY_DELAY_MS);
    attempts += 1;
    run = staleEntry ? launch(null) : sendOnce({ bin, chatId: chat, prompt, env, timeoutMs });
    if (run.ok) return { ...run, attempts };
    return finalFailure(run, attempts);
  }

  const first = launch(null);
  if (first.ok) return { ...first, attempts: 1 };
  if (first.failureKind === "replay" && first.retryLaunchId) {
    sleepSync(RETRY_DELAY_MS);
    const retried = launch(first.retryLaunchId);
    if (retried.ok) return { ...retried, attempts: 2 };
    return finalFailure(retried, 2, first.error);
  }
  if (
    first.failureKind === "unknown" ||
    first.failureKind === "nonRetryable" ||
    first.nonRetryable
  ) {
    return finalFailure(first, 1);
  }
  sleepSync(RETRY_DELAY_MS);
  const second = launch(null);
  if (second.ok) return { ...second, attempts: 2 };
  return finalFailure(second, 2, first.error);
}

function renameChat({ bin, sessionId, name, env }) {
  const rename = runOrca(
    bin,
    ["chat", "rename", "--environment", "local", "--session", sessionId, "--name", name, "--json"],
    {
      timeoutMs: RENAME_TIMEOUT_MS,
      env,
    }
  );
  return { ok: !rename.error && rename.status === 0, error: compactError(rename.stderr) };
}

function rememberEntry({ bin, bot, sessionId, env }) {
  // 整段读-改-写持锁：并发给不同 bot 建入口会话时不会互相覆盖 entryChats。
  updateConfig((cfg) => withEntry(cfg, bot, sessionId), { env });
  return renameChat({ bin, sessionId, name: entryName(bot), env });
}

function renameNewChat({ bin, sessionId, from, subject, env }) {
  return renameChat({ bin, sessionId, name: newChatTitle({ from, subject }), env });
}

function deliveryContext(opts = {}) {
  const env = opts.env || process.env;
  return {
    env,
    paths: paths(env),
    bin: opts.bin || findOrca(env),
    from: resolveFrom({ from: opts.from, env }),
    timeoutMs: opts.timeoutMs,
  };
}

// 同一 bot 的「首次建入口会话」串行化：并发首发时后到的进程等锁、读配置、直接复用。
// 拿不到锁也照常发送，不拿用户的内容陪葬。
function lockEntrySession({ ctx, bot, mode }) {
  if (mode !== "entry") return null;
  const key = crypto.createHash("sha1").update(String(bot)).digest("hex").slice(0, 12);
  try {
    return acquireDirLock(path.join(ctx.paths.home, "locks", `entry-${key}.lock`), {
      waitMs: ENTRY_LOCK_WAIT_MS,
      // 入口锁可能持到一次发送重试结束；刚陈旧阈值必须大于最长持锁时间，
      // 否则会把还在进行的首发当成死锁抢走。
      staleMs: ENTRY_LOCK_STALE_MS,
    });
  } catch {
    return null;
  }
}

function finalizeDelivery({ ctx, bot, mode, subject, run, resolved }) {
  let chatId = run.chatUsed || run.sessionId || resolved.chat || null;
  if (run.launched && run.sessionId) {
    // 改名/存配置失败不能把已发出去的消息抹成失败：outbox 仍记 sent。
    try {
      if (mode === "entry") {
        rememberEntry({ bin: ctx.bin, bot, sessionId: run.sessionId, env: ctx.env });
      } else {
        renameNewChat({ bin: ctx.bin, sessionId: run.sessionId, from: ctx.from, subject, env: ctx.env });
      }
    } catch {
      /* 下次发送会再处理 */
    }
    chatId = run.sessionId;
  }
  return chatId;
}

function deliver({ ctx, bot, mode, subject, body, resolved, notify }) {
  const entry = outbox.createEntry(ctx.paths.outbox, {
    bot,
    subject,
    body,
    from: ctx.from,
    chatMode: mode,
    chatId: resolved.chat || null,
  });

  if (!ctx.bin) {
    // 没有 orca 可执行也是「内容已经安全落地」：先写 failed，retry 才有东西可发，
    // 不能只回一句「已入队」而 outbox 是空的。
    const error = "找不到 orca 命令：先在终端确认 `orca status` 能用，或用 ORCA_CLI_COMMAND 指定路径";
    outbox.updateEntry(ctx.paths.outbox, entry.id, { status: "failed", error, attempts: 0 });
    if (notify) notifyFailure(error, { env: ctx.env });
    return { ok: false, queued: true, error, outboxId: entry.id, attempts: 0 };
  }

  let run;
  try {
    run = attemptDelivery({
      bin: ctx.bin,
      bot,
      chat: resolved.chat,
      chatMode: mode,
      subject,
      body,
      from: ctx.from,
      env: ctx.env,
      timeoutMs: ctx.timeoutMs,
    });
  } catch (e) {
    run = { ok: false, error: compactError(e && e.message), attempts: 1 };
  }

  if (!run.ok) {
    const error = compactError(run.error) || "没送出去";
    outbox.updateEntry(ctx.paths.outbox, entry.id, { status: "failed", error, attempts: run.attempts });
    if (notify) notifyFailure(error, { env: ctx.env });
    return { ok: false, queued: true, error, outboxId: entry.id, attempts: run.attempts };
  }

  // chatId 记实际投递用的会话：复用的会话优先，其次才是新 launch 的 sessionId。
  const chatId = finalizeDelivery({ ctx, bot, mode, subject, run, resolved });

  outbox.updateEntry(ctx.paths.outbox, entry.id, {
    status: "sent",
    messageId: run.messageId || null,
    chatId,
    attempts: run.attempts,
  });

  return {
    ok: true,
    queued: false,
    messageId: run.messageId || null,
    chatId,
    outboxId: entry.id,
    attempts: run.attempts,
  };
}

/**
 * 先落盘（pending）再发；成功就地改 sent，失败改 failed 并返回 queued=true。
 * opts: { bot, mode, subject, body, from, notify, env, bin, timeoutMs }
 */
function performSend(opts = {}) {
  const ctx = deliveryContext(opts);
  const config = loadConfig({ env: ctx.env });
  const bot = String(opts.bot || config.targetBot || "主").trim() || "主";
  const mode = opts.mode === "new" ? "new" : "entry";
  const subject = String(opts.subject || "").trim() || "未命名";
  const body = String(opts.body == null ? "" : opts.body);
  const notify = opts.notify !== false;

  let resolved = resolveChat({ config, bot, mode });
  const release = resolved.chat ? null : lockEntrySession({ ctx, bot, mode });
  if (release) {
    // 等锁期间别的进程可能已把入口会话写进配置：先读最新，再决定建不建。
    try {
      resolved = resolveChat({ config: loadConfig({ env: ctx.env }), bot, mode });
    } catch {
      /* 读不到就按当前判断走 */
    }
  }

  try {
    return deliver({ ctx, bot, mode, subject, body, resolved, notify });
  } finally {
    if (release) release();
  }
}

/** 重发一条 outbox 里的 failed 记录，成功与否都写回同一条。 */
function resendEntry(entry, opts = {}) {
  const ctx = deliveryContext(opts);
  const config = loadConfig({ env: ctx.env });
  const bot = entry.bot || config.targetBot || "主";
  const intent = entry.chatMode === "new" ? "new" : "entry";
  if (!ctx.bin) return { ok: false, error: "找不到 orca 命令", outboxId: entry.id };
  const from = resolveFrom({ from: entry.from || DEFAULT_FROM, env: ctx.env });

  // entry 模式用配置里最新的 entryChats[bot]；
  // new 模式若 outbox 已有非空 chatId 则优先复用它，避免重发时重复建出多余的空会话。
  const existingNewChat = intent === "new" ? String(entry.chatId || "").trim() : "";
  let resolved = existingNewChat
    ? { chat: existingNewChat, mode: "new" }
    : resolveChat({ config, bot, mode: intent });
  const release = resolved.chat ? null : lockEntrySession({ ctx, bot, mode: intent });
  if (release) {
    try {
      resolved = resolveChat({ config: loadConfig({ env: ctx.env }), bot, mode: intent });
    } catch {
      /* 同上 */
    }
  }

  let run;
  try {
    run = attemptDelivery({
      bin: ctx.bin,
      bot,
      chat: resolved.chat,
      chatMode: intent,
      subject: entry.subject,
      body: entry.body,
      // 旧条目里的 from 可能是 a2orca / app:a2orca 或空值；重发时统一归一化。
      from,
      env: ctx.env,
      timeoutMs: ctx.timeoutMs,
    });
  } catch (e) {
    run = { ok: false, error: compactError(e && e.message), attempts: 1 };
  } finally {
    if (release) release();
  }

  if (!run.ok) {
    const error = compactError(run.error) || "没送出去";
    outbox.updateEntry(ctx.paths.outbox, entry.id, {
      status: "failed",
      error,
      attempts: Number(entry.attempts || 0) + run.attempts,
    });
    return { ok: false, error, outboxId: entry.id };
  }

  const deliveryCtx = { ...ctx, from };
  const chatId =
    finalizeDelivery({ ctx: deliveryCtx, bot, mode: intent, subject: entry.subject, run, resolved }) ||
    entry.chatId ||
    null;
  outbox.updateEntry(ctx.paths.outbox, entry.id, {
    status: "sent",
    messageId: run.messageId || null,
    chatId,
    attempts: Number(entry.attempts || 0) + run.attempts,
  });
  return { ok: true, messageId: run.messageId || null, chatId, outboxId: entry.id };
}

module.exports = {
  performSend,
  resendEntry,
  agentLaunchArgv,
  agentSendArgv,
  buildPrompt,
  newChatTitle,
  attemptDelivery,
  resolveFrom,
  extractLaunchSessionId,
  isStaleSessionError,
  DEFAULT_FROM,
  PROMPT_HEADER,
  NEW_CHAT_TITLE_MAX,
  RETRY_DELAY_MS,
  AGENT_CALL_TIMEOUT_MS,
};
