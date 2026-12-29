"use strict";

const crypto = require("node:crypto");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawn } = require("node:child_process");

const { loadConfig, updateConfig, acquireDirLock, paths } = require("./config");
const { resolveChat, withEntry, entryName } = require("./entry");
const { resolveBot } = require("./bots");
const { resolveAvailableBot, loadBotProfiles } = require("./bot-profiles");
const { truncate } = require("./compose");
const outbox = require("./outbox");
const { findOrca, runOrca, runOrcaJson } = require("./orca");
const { notifyFailure } = require("./notify");
const { appendSendLog } = require("./send-log");
const {
  CLAIM_LOCK_STALE_MS,
  outboxClaimLockPath,
  claimOutboxEntry,
  sweepStalePending,
} = require("./send-recovery");
const router = require("./router");

const RETRY_DELAY_MS = 1500;
const AGENT_CALL_TIMEOUT_MS = 30000;
const AGENT_TOTAL_BUDGET_MS = 32000;
const RENAME_TIMEOUT_MS = 8000;
const ENTRY_LOCK_WAIT_MS = 150000;
const ENTRY_LOCK_STALE_MS = 300000;
const NEW_CHAT_TITLE_MAX = 80;
const PROMPT_HEADER = "[来自 A2Orca]";
const SEND_WORKER_SCRIPT = path.join(__dirname, "send-worker.js");
const SEND_WATCHDOG_SCRIPT = path.join(__dirname, "send-watchdog.js");
const WORKER_WATCHDOG_TIMEOUT_MS = 90 * 1000;
const RETRY_CLAIM_WAIT_MS = 1000;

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

// 路由 reason 可能是 LLM 自由文本或错误详情：日志只记固定安全码，正文/理由原文不进 send.log。
function safeRouteReason(raw, meta = null) {
  const text = String(raw == null ? "" : raw).trim();
  if (!text) return "";
  if (text === "routing_off" || text === "entry_main_override_skip" || text === "entry_mode_skip") {
    return text;
  }
  if (/^LLM_ERR:/i.test(text)) return "llm_error";
  if (meta && meta.llmOk) return "llm_prediction";
  return "other";
}

function fallbackRecord(check) {
  if (!check || !check.fallback) return null;
  return { requested: check.requested, resolved: check.bot, reason: check.reason };
}

function withBotFallback(meta, fallback) {
  if (!meta || typeof meta !== "object") return meta;
  if (fallback && !meta.botFallback) meta.botFallback = { ...fallback };
  return meta;
}

function logBotFields(fallback, requestedBot = "") {
  const fields = {};
  const requested = fallback ? fallback.requested : requestedBot;
  if (requested) fields.requestedBot = requested;
  if (fallback) fields.botFallback = true;
  return fields;
}

// worker 的 cwd 会切到 A2ORCA_HOME；相对路径的已知 env 必须在父进程 cwd 下先解析成绝对路径。
function resolveRelativePathEnv(value, { commandLike = false } = {}) {
  if (value == null) return value;
  const raw = String(value);
  if (!raw || path.isAbsolute(raw)) return raw;
  if (
    commandLike &&
    !raw.includes("/") &&
    !raw.includes(path.sep) &&
    !fs.existsSync(path.resolve(process.cwd(), raw))
  ) {
    return raw;
  }
  return path.resolve(process.cwd(), raw);
}

function buildWorkerEnv(env) {
  const p = paths(env);
  const workerEnv = { ...env, A2ORCA_HOME: p.home };
  for (const key of [
    "ORCA_CLI_COMMAND",
    "A2ORCA_TOPICS_PATH",
    "A2ORCA_SEND_WORKER",
    "A2ORCA_BIN",
    "A2ORCA_BOTS_DIR",
    "A2ORCA_CONFIG_PATH",
  ]) {
    if (workerEnv[key] != null && workerEnv[key] !== "") {
      workerEnv[key] = resolveRelativePathEnv(workerEnv[key]);
    }
  }
  for (const key of ["A2ORCA_CURL", "A2ORCA_PYTHON"]) {
    if (workerEnv[key] != null && workerEnv[key] !== "") {
      workerEnv[key] = resolveRelativePathEnv(workerEnv[key], { commandLike: true });
    }
  }
  const home = workerEnv.HOME || os.homedir();
  const dirs = String(workerEnv.PATH || "")
    .split(":")
    .filter(Boolean);
  const fallbacks = [
    "/opt/homebrew/bin",
    path.join(home, ".local", "bin"),
    "/usr/local/bin",
    "/usr/bin",
    "/bin",
    "/usr/sbin",
    "/sbin",
  ];
  for (const dir of fallbacks) {
    if (dir && !dirs.includes(dir)) dirs.push(dir);
  }
  workerEnv.PATH = dirs.join(":");
  return workerEnv;
}

function resolveWorkerScript(env) {
  const override = String(env.A2ORCA_SEND_WORKER || "").trim();
  if (override) return path.resolve(override);
  return SEND_WORKER_SCRIPT;
}

function spawnBackgroundWorker({ env, entryId, spawnFn = spawn, workerScript = null }) {
  const script = workerScript ? path.resolve(workerScript) : resolveWorkerScript(env);
  try {
    fs.accessSync(script, fs.constants.R_OK);
  } catch (e) {
    return { ok: false, error: `后台 worker 不可读：${(e && (e.code || e.message)) || e}` };
  }
  try {
    fs.accessSync(SEND_WATCHDOG_SCRIPT, fs.constants.R_OK);
  } catch (e) {
    return { ok: false, error: `后台 watchdog 不可读：${(e && (e.code || e.message)) || e}` };
  }
  const p = paths(env);
  const logFile = path.join(p.logs, "send.log");
  try {
    fs.mkdirSync(p.logs, { recursive: true });
    const fd = fs.openSync(logFile, "a", 0o600);
    fs.closeSync(fd);
  } catch (e) {
    return { ok: false, error: `后台日志打不开：${(e && (e.code || e.message)) || e}` };
  }
  // 陈旧 pending 清扫留给后台 worker（runWorkerEntry），前台拉起 worker 前不做扫描/通知。
  try {
    const rawTimeout = Number(env && env.A2ORCA_WATCHDOG_TIMEOUT_MS);
    const timeoutMs =
      Number.isFinite(rawTimeout) && rawTimeout > 0
        ? Math.floor(rawTimeout)
        : WORKER_WATCHDOG_TIMEOUT_MS;
    let child;
    try {
      child = spawnFn(
        process.execPath,
        [SEND_WATCHDOG_SCRIPT, entryId, script, String(timeoutMs)],
        {
          detached: true,
          stdio: ["ignore", "ignore", "ignore"],
          env: buildWorkerEnv(env),
          cwd: p.home,
        }
      );
    } catch (e) {
      return { ok: false, error: compactError((e && e.message) || e) };
    }
    // Node 的 spawn 在 ENOENT/EACCES/EAGAIN 时不会同步抛错，而是返回 pid===undefined 并在
    // nextTick 触发 'error'；必须在 !pid 提前返回之前挂上监听，否则同步回退成功后仍会崩溃。
    if (child && typeof child.on === "function") child.on("error", () => {});
    const pid = child && Number.isInteger(child.pid) && child.pid > 0 ? child.pid : null;
    if (!child || !pid) {
      return { ok: false, error: "spawn 未返回有效 pid" };
    }
    if (typeof child.unref === "function") child.unref();
    return { ok: true, pid, logFile };
  } catch (e) {
    return { ok: false, error: compactError((e && e.message) || e) };
  }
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
function agentLaunchArgv({ bot, agent, home, worktree, prompt }) {
  const selector = String(worktree || (home ? `path:${home}` : "")).trim();
  return [
    "agent",
    "launch",
    "--environment",
    "local",
    "--agent",
    String(agent),
    "--worktree",
    selector,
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

// 发出去的完整消息：正文前加 A2Orca 消息头。不得出现 Reply:/botRequest 等指令。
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

function totalBudgetMs(timeoutMs, budgetMs) {
  const raw = budgetMs != null ? budgetMs : timeoutMs;
  const n = Number(raw);
  if (!Number.isFinite(n) || n <= 0) return AGENT_TOTAL_BUDGET_MS;
  return Math.min(n, AGENT_TOTAL_BUDGET_MS);
}

function createBudget({ timeoutMs, budgetMs, now = Date.now } = {}) {
  const totalMs = totalBudgetMs(timeoutMs, budgetMs);
  const deadline = now() + totalMs;
  return {
    totalMs,
    deadline,
    remainingMs() {
      return Math.max(0, deadline - now());
    },
  };
}

function nextCallTimeout(budget) {
  if (!budget || typeof budget.remainingMs !== "function") {
    return { ok: true, timeoutMs: AGENT_CALL_TIMEOUT_MS };
  }
  const remaining = budget.remainingMs();
  if (remaining < 1) return { ok: false, timeoutMs: 0 };
  return {
    ok: true,
    timeoutMs: Math.max(1, Math.min(AGENT_CALL_TIMEOUT_MS, Math.floor(remaining))),
  };
}

// 重试前等待也计入总预算：剩余不足时只等到预算耗尽并返回 false，不再发起下一次 orca 调用。
function waitForRetry(budget) {
  if (!budget || typeof budget.remainingMs !== "function") {
    sleepSync(RETRY_DELAY_MS);
    return true;
  }
  const remaining = budget.remainingMs();
  if (remaining < 1) return false;
  sleepSync(Math.min(RETRY_DELAY_MS, Math.floor(remaining)));
  return budget.remainingMs() >= 1;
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
  if (!data) return "";
  const id =
    data.orchestrationRequestId ||
    data.orchestration_request_id ||
    data.requestId ||
    data.request_id;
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

function replayedFailureError(error) {
  const base = compactError(error) || "没送出去";
  if (base.includes("已按原 ID 重放仍未确认，请先核对会话")) return base;
  return compactError(`已按原 ID 重放仍未确认，请先核对会话：${base}`);
}

function launchOutcomeError(outcome, result) {
  const kind = String(outcome.kind).trim();
  const worktreeId = outcome.worktreeId || (result && result.worktreeId) || "未知";
  const handle = outcome.handle || outcome.terminalId || outcome.paneId || outcome.targetHandle || "";
  const detail = [`outcome.kind=${kind}`, `worktreeId=${worktreeId}`];
  if (handle) detail.push(`handle=${handle}`);
  return `该 bot/agent 无法以 chat 模式启动（${detail.join("，")}），未记为已派活；请在 Orca 里确认是否开了终端会话`;
}

function launchOnce({ bin, bot, agent, home, worktree, prompt, env, timeoutMs, budget, retryLaunchId }) {
  const baseArgv = agentLaunchArgv({ bot, agent, home, worktree, prompt });
  const argv = retryLaunchId ? [...baseArgv, "--retry-launch", String(retryLaunchId)] : baseArgv;
  const call = nextCallTimeout(budget || (timeoutMs ? createBudget({ timeoutMs }) : null));
  if (!call.ok) {
    return {
      ok: false,
      argv,
      failureKind: "unknown",
      budgetExhausted: true,
      error: "投递总预算已耗尽，未再调用 orca",
    };
  }
  const run = runOrcaJson(bin, argv, {
    timeoutMs: call.timeoutMs,
    env,
    // worker 不能卡在忽略 SIGTERM 的 orca 子进程上：spawnSync 超时必须硬杀 SIGKILL。
    killSignal: "SIGKILL",
  });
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

function sendOnce({ bin, chatId, prompt, env, timeoutMs, budget, retryRequestId }) {
  const baseArgv = agentSendArgv({ chatId, prompt });
  const argv = retryRequestId ? [...baseArgv, "--retry-request", String(retryRequestId)] : baseArgv;
  const call = nextCallTimeout(budget || (timeoutMs ? createBudget({ timeoutMs }) : null));
  if (!call.ok) {
    return {
      ok: false,
      argv,
      chatUsed: chatId,
      failureKind: "unknown",
      budgetExhausted: true,
      error: "投递总预算已耗尽，未再调用 orca",
    };
  }
  const run = runOrcaJson(bin, argv, { timeoutMs: call.timeoutMs, env, killSignal: "SIGKILL" });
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
  "agent_unknown",
  "agent_invalid_id",
  "agent_not_found",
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
  return /^(?:(?:chat|session|agent)[_-])+(?:not[_-]?found|unknown|invalid(?:[_-]?id)?|missing|closed|ended|expired|not[_-]?live)$/.test(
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
  /\bno\s+agent\b[^\n]{0,80}\bon\s+this\s+orca\b/i,
];

function isStaleText(text) {
  return STALE_SESSION_PATTERNS.some((re) => re.test(text));
}

function isStaleSessionError(error) {
  if (error && typeof error === "object") {
    const code = normalizeErrorCode(error.code);
    const text = String(error.message || error.error || "");
    // 结构化 code 是本轮事件的强线索，但泛化 code（invalid_argument/runtime_error 等）
    // 仍要回看 message：真实 closed chat 会报 invalid_argument + "chat was closed"。
    if (code && isStaleCode(code)) return true;
    return isStaleText(text);
  }
  const text = String(error == null ? "" : error);
  if (!text) return false;
  if (!/\s/.test(text) && isStaleCode(text)) return true;
  return isStaleText(text);
}

function finalFailure(run, attempts, fallbackError, replayed = false) {
  const base = run.error || fallbackError || "没送出去";
  const unknownish = run.failureKind === "unknown" || run.failureKind === "replay";
  let error;
  if (replayed) {
    error = replayedFailureError(base);
  } else if (unknownish) {
    error = unknownResultError(base);
  } else {
    error = compactError(base) || "没送出去";
  }
  return {
    ok: false,
    error,
    attempts,
    failureKind: run.failureKind || "unknown",
  };
}

// 失败重试一次：结果未知且有 replay id 时原样带 --retry-launch / --retry-request 重放；
// 结果未知但无 id 绝不 fresh 重试；明确失败才允许一次普通重试或 stale fallback。
// 整次投递共享同一 total budget：所有调用（含 replay、fallback、重试延迟、rename）都受它限制。
function attemptDelivery(opts) {
  const { bin, bot, chat, subject, body, env } = opts;
  const budget =
    opts.budget && typeof opts.budget.remainingMs === "function"
      ? opts.budget
      : createBudget({ timeoutMs: opts.timeoutMs, budgetMs: opts.budgetMs });
  const prompt = buildPrompt({ subject, body });
  const state = { attempts: 0 };

  const launch = (retryLaunchId) => {
    if (opts.home && typeof opts.home === "object") {
      const home = opts.home;
      const selector = String(home.worktree || home.folderId || (home.path ? `path:${home.path}` : "")).trim();
      if (!selector) {
        return {
          ok: false,
          error: "Home 普通会话缺少 folder workspace 选择器，拒绝落回 Bot",
          nonRetryable: true,
          failureKind: "nonRetryable",
        };
      }
      return launchOnce({
        bin,
        bot: home.label || "Home",
        agent: home.agent || "pi",
        home: null,
        worktree: selector,
        prompt,
        env,
        budget,
        retryLaunchId,
      });
    }
    const info = resolveBot({ bot, env });
    if (!info.ok) {
      return {
        ok: false,
        error: info.error,
        nonRetryable: true,
        failureKind: "nonRetryable",
      };
    }
    return launchOnce({
      bin,
      bot,
      agent: info.agent,
      home: info.home,
      prompt,
      env,
      budget,
      retryLaunchId,
    });
  };

  const send = (retryRequestId) =>
    sendOnce({ bin, chatId: chat, prompt, env, budget, retryRequestId });

  const budgetExpiredResult = () =>
    finalFailure(
      { ok: false, failureKind: "unknown", error: "投递总预算已耗尽，未再调用 orca" },
      state.attempts
    );

  // 执行一个逻辑操作（launch 或 send）：若首次结果未知且带 replay id，原样带 id 重放一次。
  const runStep = (kind) => {
    const call = (retryId) => (kind === "launch" ? launch(retryId) : send(retryId));
    const firstRun = call(null);
    if (firstRun.budgetExhausted) {
      return { ok: false, run: firstRun, noCall: true, replayed: false, budgetExpired: true };
    }
    if (!firstRun.skipped) state.attempts += 1;
    if (firstRun.ok) return { ok: true, run: firstRun, replayed: false };
    const retryId =
      kind === "launch" ? firstRun.retryLaunchId : firstRun.retryRequestId;
    if (firstRun.failureKind === "replay" && retryId) {
      if (!waitForRetry(budget)) {
        return {
          ok: false,
          run: firstRun,
          replayed: false,
          budgetExpired: true,
          firstError: firstRun.error,
        };
      }
      const retried = call(retryId);
      if (retried.budgetExhausted) {
        return { ok: false, run: retried, noCall: true, replayed: true, budgetExpired: true };
      }
      if (!retried.skipped) state.attempts += 1;
      if (retried.ok) return { ok: true, run: retried, replayed: true };
      return { ok: false, run: retried, replayed: true, firstError: firstRun.error };
    }
    return { ok: false, run: firstRun, replayed: false };
  };

  // 入口 send 已重放一次仍失败：若明确是 stale，再做一次 launch fallback（launch 自身也可 replay）。
  const finishReplayedFailure = (step) => {
    const r = step.run;
    if (r.failureKind === "explicit" && r.stale === true) {
      if (!waitForRetry(budget)) return budgetExpiredResult();
      const fallback = runStep("launch");
      if (fallback.ok) return { ...fallback.run, attempts: state.attempts };
      if (fallback.budgetExpired || fallback.noCall) return budgetExpiredResult();
      return finalFailure(fallback.run, state.attempts, r.error, true);
    }
    return finalFailure(r, state.attempts, step.firstError, true);
  };

  if (chat) {
    const first = runStep("send");
    if (first.ok) return { ...first.run, attempts: state.attempts };
    if (first.budgetExpired || first.noCall) return budgetExpiredResult();
    if (first.replayed) return finishReplayedFailure(first);
    const firstRun = first.run;
    if (
      firstRun.failureKind === "unknown" ||
      firstRun.failureKind === "nonRetryable" ||
      firstRun.nonRetryable
    ) {
      return finalFailure(firstRun, state.attempts);
    }
    const staleEntry = firstRun.stale === true;
    if (!waitForRetry(budget)) return budgetExpiredResult();
    const second = runStep(staleEntry ? "launch" : "send");
    if (second.ok) return { ...second.run, attempts: state.attempts };
    if (second.budgetExpired || second.noCall) return budgetExpiredResult();
    if (second.replayed) {
      if (!staleEntry) return finishReplayedFailure(second);
      return finalFailure(second.run, state.attempts, second.firstError, true);
    }
    return finalFailure(second.run, state.attempts, firstRun.error);
  }

  const first = runStep("launch");
  if (first.ok) return { ...first.run, attempts: state.attempts };
  if (first.budgetExpired || first.noCall) return budgetExpiredResult();
  if (first.replayed) return finalFailure(first.run, state.attempts, first.firstError, true);
  const firstRun = first.run;
  if (
    firstRun.failureKind === "unknown" ||
    firstRun.failureKind === "nonRetryable" ||
    firstRun.nonRetryable
  ) {
    return finalFailure(firstRun, state.attempts);
  }
  if (!waitForRetry(budget)) return budgetExpiredResult();
  const second = runStep("launch");
  if (second.ok) return { ...second.run, attempts: state.attempts };
  if (second.budgetExpired || second.noCall) return budgetExpiredResult();
  if (second.replayed) return finalFailure(second.run, state.attempts, second.firstError, true);
  return finalFailure(second.run, state.attempts, firstRun.error);
}

function renameChat({ bin, sessionId, name, env, budget }) {
  const remaining =
    budget && typeof budget.remainingMs === "function" ? budget.remainingMs() : RENAME_TIMEOUT_MS;
  if (remaining < 1) return { ok: false, error: "投递总预算已耗尽，跳过改名" };
  const timeoutMs = Math.max(1, Math.min(RENAME_TIMEOUT_MS, Math.floor(remaining)));
  const rename = runOrca(
    bin,
    ["chat", "rename", "--environment", "local", "--session", sessionId, "--name", name, "--json"],
    {
      timeoutMs,
      env,
      killSignal: "SIGKILL",
    }
  );
  return { ok: !rename.error && rename.status === 0, error: compactError(rename.stderr) };
}

function rememberEntry({ bin, bot, sessionId, env, budget }) {
  // 整段读-改-写持锁：并发给不同 bot 建入口会话时不会互相覆盖 entryChats。
  updateConfig((cfg) => withEntry(cfg, bot, sessionId), { env });
  return renameChat({ bin, sessionId, name: entryName(bot), env, budget });
}

function renameNewChat({ bin, sessionId, from, subject, env, budget }) {
  return renameChat({ bin, sessionId, name: newChatTitle({ from, subject }), env, budget });
}

function deliveryContext(opts = {}) {
  const env = opts.env || process.env;
  return {
    env,
    paths: paths(env),
    bin: opts.bin || findOrca(env),
    from: resolveFrom({ from: opts.from, env }),
    timeoutMs: opts.timeoutMs,
    budget:
      opts.budget || createBudget({ timeoutMs: opts.timeoutMs, budgetMs: opts.budgetMs }),
  };
}

// 同一 bot 的「首次建入口会话」串行化：并发首发时后到的进程等锁、读配置、直接复用。
// 拿不到锁也照常发送，不拿用户的内容陪葬。
function lockEntrySession({ ctx, bot, mode }) {
  if (mode !== "entry") return null;
  const remaining =
    ctx.budget && typeof ctx.budget.remainingMs === "function"
      ? ctx.budget.remainingMs()
      : ENTRY_LOCK_WAIT_MS;
  const waitMs = Math.max(0, Math.min(ENTRY_LOCK_WAIT_MS, Math.floor(remaining)));
  if (waitMs < 1) return null;
  const key = crypto.createHash("sha1").update(String(bot)).digest("hex").slice(0, 12);
  try {
    return acquireDirLock(path.join(ctx.paths.home, "locks", `entry-${key}.lock`), {
      waitMs,
      // 入口锁可能持到一次发送重试结束；刚陈旧阈值必须大于最长持锁时间，
      // 否则会把还在进行的首发当成死锁抢走。
      staleMs: ENTRY_LOCK_STALE_MS,
    });
  } catch {
    return null;
  }
}

function finalizeDelivery({ ctx, bot, mode, subject, run, resolved, routeTitle = null }) {
  let chatId = run.chatUsed || run.sessionId || resolved.chat || null;
  if (run.launched && run.sessionId) {
    // 改名/存配置失败不能把已发出去的消息抹成失败：outbox 仍记 sent。
    try {
      if (mode === "entry") {
        rememberEntry({ bin: ctx.bin, bot, sessionId: run.sessionId, env: ctx.env, budget: ctx.budget });
      } else if (routeTitle) {
        renameChat({
          bin: ctx.bin,
          sessionId: run.sessionId,
          name: routeTitle,
          env: ctx.env,
          budget: ctx.budget,
        });
      } else {
        renameNewChat({
          bin: ctx.bin,
          sessionId: run.sessionId,
          from: ctx.from,
          subject,
          env: ctx.env,
          budget: ctx.budget,
        });
      }
    } catch {
      /* 下次发送会再处理 */
    }
    chatId = run.sessionId;
  }
  return chatId;
}

function deliver({
  ctx,
  bot,
  mode,
  subject,
  body,
  resolved,
  notify,
  routeMeta = null,
  routeTitle = null,
  home = null,
  entry: existingEntry = null,
}) {
  const routeFields = {};
  if (routeMeta) routeFields.routeMeta = routeMeta;
  if (routeTitle) {
    routeFields.routeTitle = routeTitle;
    routeFields.title = routeTitle;
  }
  let entry = existingEntry;
  if (!entry) {
    entry = outbox.createEntry(ctx.paths.outbox, {
      bot,
      subject,
      body,
      from: ctx.from,
      chatMode: mode,
      chatId: resolved.chat || null,
      ...routeFields,
    });
  }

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
      budget: ctx.budget,
      home,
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
  // agent 投递已确认成功：先立刻把 outbox 落成 sent，再 best-effort 做改名/记入口/写话题。
  // 否则改名慢/卡住时看门狗超时会把仍是 pending 的条目标 failed，retry 造成二次投递。
  const chatId = run.chatUsed || run.sessionId || resolved.chat || null;
  outbox.updateEntry(ctx.paths.outbox, entry.id, {
    status: "sent",
    messageId: run.messageId || null,
    chatId,
    attempts: run.attempts,
  });

  try {
    finalizeDelivery({ ctx, bot, mode, subject, run, resolved, routeTitle });
  } catch {
    /* 改名/入口记录失败不能抹掉已确认的 sent */
  }

  if (routeMeta) {
    try {
      router.commitRouteSuccess({
        routeMeta,
        bot,
        chatId,
        launched: Boolean(run.launched),
        mode,
        subject,
        title: routeTitle || null,
        env: ctx.env,
      });
    } catch {
      /* 话题索引写失败不影响已确认的发送结果 */
    }
  }

  return {
    ok: true,
    queued: false,
    messageId: run.messageId || null,
    chatId,
    outboxId: entry.id,
    attempts: run.attempts,
  };
}

// 处理一条已落盘的 pending/claimed outbox 条目：自动路由 → 解析会话 → 投递 → outbox 收口。
// 前台同步回退与 detached 后台 worker 共用这一条路径，保证语义完全一致。
function processEntry({ entry, env, notify, opts = {} }) {
  const ctx = deliveryContext({ ...opts, env, from: entry.from });
  const config = loadConfig({ env: ctx.env });
  const id = entry.id;
  const profiles = loadBotProfiles({ env: ctx.env });
  const rawRequested =
    String(entry.requestedBot || entry.bot || "").trim() ||
    String(config.targetBot || "").trim();
  const preCheck = resolveAvailableBot({
    requested: rawRequested,
    env: ctx.env,
    profiles,
    configured: config.targetBot,
  });
  const requestedBot = preCheck.bot;
  const preFallback = fallbackRecord(preCheck);
  const requestedMode = entry.chatMode === "new" ? "new" : "entry";
  const requestedSubject = String(entry.subject || "").trim() || "未命名";
  const requestedBody = entry.body == null ? "" : String(entry.body);
  const shouldNotify = notify === undefined ? entry.notify !== false : notify !== false;

  if (!requestedBot) {
    const error = "没有可用的 Bot：请先在 Orca 创建 Bot，或用 a2orca target <bot> 指定默认目标 Bot";
    outbox.updateEntry(ctx.paths.outbox, id, { status: "failed", error, attempts: 0 });
    if (shouldNotify) {
      try {
        notifyFailure(error, { env: ctx.env });
      } catch {
        /* ignore */
      }
    }
    appendSendLog(ctx.env, {
      event: "delivery",
      outboxId: id,
      ok: false,
      status: "failed",
      bot: "",
      mode: requestedMode,
      attempts: 0,
      error,
      errorCode: "no_bot",
      ...logBotFields(preFallback, rawRequested),
    });
    return { ok: false, queued: true, error, outboxId: id, attempts: 0 };
  }

  // 找不到 orca 时直接失败，不再先花最长 6 秒跑自动路由（OCR/检索/LLM 都不做）。
  if (!ctx.bin) {
    const error =
      "找不到 orca 命令：先在终端确认 `orca status` 能用，或用 ORCA_CLI_COMMAND 指定路径";
    outbox.updateEntry(ctx.paths.outbox, id, { status: "failed", error, attempts: 0, interrupted: true });
    if (shouldNotify) {
      try {
        notifyFailure(error, { env: ctx.env });
      } catch {
        /* ignore */
      }
    }
    appendSendLog(ctx.env, {
      event: "delivery",
      outboxId: id,
      ok: false,
      status: "failed",
      bot: requestedBot,
      mode: requestedMode,
      attempts: 0,
      error,
      errorCode: "orca_missing",
      ...logBotFields(preFallback, rawRequested),
    });
    return { ok: false, queued: true, error, outboxId: id, attempts: 0 };
  }

  let bot = requestedBot;
  let mode = requestedMode;
  let subject = requestedSubject;
  let body = requestedBody;
  let routeMeta = null;
  let routeTitle = null;
  let routeChatId = null;
  let targetKind = "bot";
  let homeTarget = null;
  let fallbackInfo = preFallback;

  if (ctx.env.A2ORCA_ROUTING === "off") {
    appendSendLog(ctx.env, {
      event: "route",
      outboxId: id,
      action: "off",
      skipped: true,
      reason: "routing_off",
      bot,
      mode,
      ...logBotFields(preFallback, rawRequested),
    });
  } else {
    let routeOutcome = { action: "none", skipped: false, reason: "" };
    try {
      const route = router.resolveRoute({
        bot: rawRequested,
        mode: requestedMode,
        subject: requestedSubject,
        body: requestedBody,
        from: ctx.from,
        env: ctx.env,
        budget: ctx.budget,
        bin: ctx.bin,
        outboxId: id,
      });
      if (route) {
        const meta = route.routeMeta && typeof route.routeMeta === "object" ? route.routeMeta : null;
        if (meta && meta.botFallback) fallbackInfo = meta.botFallback;
        const isHomeRoute = Boolean(
          route.targetKind === "home" || (meta && (meta.action === "home" || meta.target === "home"))
        );
        routeOutcome = {
          action: (meta && meta.action) || route.action || null,
          skipped: Boolean(route.skipped),
          reason: safeRouteReason((meta && meta.reason) || route.reason || "", meta),
          deliveryAction: (meta && meta.deliveryAction) || null,
          confidence: meta && meta.confidence != null ? meta.confidence : null,
          degraded: Boolean(meta && meta.degraded),
          totalMs: meta && meta.totalMs != null ? meta.totalMs : null,
          llmOk: meta && typeof meta.llmOk === "boolean" ? meta.llmOk : null,
          ...(meta && meta.target ? { target: meta.target } : {}),
          ...(meta && meta.homeReason ? { homeReason: meta.homeReason } : {}),
          ...(meta && meta.llmErrorCode ? { llmErrorCode: meta.llmErrorCode } : {}),
          ...(meta && Number.isInteger(meta.llmAttempts) ? { llmAttempts: meta.llmAttempts } : {}),
          ...(meta && (meta.llmModel || meta.model) ? { llmModel: meta.llmModel || meta.model } : {}),
          ...logBotFields(fallbackInfo || preFallback, rawRequested),
        };
        if (isHomeRoute) {
          targetKind = "home";
          homeTarget = route.home || (meta && meta.home) || null;
          bot = String(route.bot || (meta && meta.targetLabel) || "Home").trim() || "Home";
          mode = "new";
          if (!route.skipped) {
            routeMeta = meta;
            routeTitle = route.title || null;
            routeChatId = null;
          }
        } else {
          // skipped 只表示「不切换路由/复用目标」；显式标记 applyOverrides 时
          // （entry + @<默认 Bot> 返回 skipped）仍应用去 token 后的 bot/subject/body/mode。
          // 但 bot 始终取路由校验后的结果，绝不把不存在的 Bot 写回投递目标。
          const applyFields = !route.skipped || route.applyOverrides === true;
          if (route.bot) bot = String(route.bot).trim() || bot;
          if (applyFields) {
            if (route.mode === "new" || route.mode === "entry") mode = route.mode;
            if (route.subject != null && String(route.subject).trim()) subject = String(route.subject).trim();
            if (route.body != null) body = String(route.body);
          }
          if (!route.skipped) {
            routeMeta = meta;
            routeTitle = route.title || null;
            routeChatId = route.chatId || null;
          }
        }
      }
    } catch (e) {
      // 路由本身抛异常（route_exception）也一律降级 Home 普通会话，绝不落回总管。
      let fallback = null;
      try {
        fallback = router.buildHomeFallbackRoute({
          env: ctx.env,
          subject: requestedSubject,
          body: requestedBody,
          mainBot: String(config.targetBot || requestedBot || (preFallback && preFallback.resolved) || "").trim(),
          reason: "route_exception",
        });
      } catch {
        fallback = null;
      }
      if (fallback) {
        targetKind = "home";
        homeTarget = fallback.home;
        bot = fallback.bot;
        mode = "new";
        routeMeta = fallback.routeMeta;
        routeTitle = fallback.title;
        routeChatId = null;
        routeOutcome = {
          action: "home",
          skipped: false,
          reason: "route_exception",
          deliveryAction: "home",
          degraded: true,
          llmOk: false,
          target: "home",
          homeReason: "route_exception",
          ...logBotFields(fallbackInfo || preFallback, rawRequested),
        };
      } else {
        routeOutcome = {
          action: "error",
          skipped: false,
          reason: "route_exception",
          error: compactError((e && e.message) || e),
          errorCode: "route_exception",
          ...logBotFields(preFallback, rawRequested),
        };
      }
    }
    appendSendLog(ctx.env, { event: "route", outboxId: id, ...routeOutcome, bot, mode });
  }

  // 最后再校验一次目标 Bot：防止任何路径把不存在的 Bot 交给投递层。
  // Home 普通会话不是 Bot：跳过 Bot 校验/入口会话/话题复用，直接准备独立新会话投递。
  let resolved;
  let release = null;
  if (targetKind === "home") {
    if (!homeTarget) {
      try {
        homeTarget = router.buildHomeFallbackRoute({ env: ctx.env, subject, body }).home;
      } catch {
        homeTarget = null;
      }
    }
    bot = String(bot || "Home").trim() || "Home";
    mode = "new";
    resolved = { chat: null, mode: "new", reused: false };
  } else {
    const finalCheck = resolveAvailableBot({
      requested: bot,
      env: ctx.env,
      profiles,
      configured: config.targetBot,
    });
    if (!finalCheck.bot) {
      const error = "没有可用的 Bot：请先在 Orca 创建 Bot，或用 a2orca target <bot> 指定默认目标 Bot";
      outbox.updateEntry(ctx.paths.outbox, id, { status: "failed", error, attempts: 0 });
      if (shouldNotify) {
        try {
          notifyFailure(error, { env: ctx.env });
        } catch {
          /* ignore */
        }
      }
      appendSendLog(ctx.env, {
        event: "delivery",
        outboxId: id,
        ok: false,
        status: "failed",
        bot: "",
        mode,
        attempts: 0,
        error,
        errorCode: "no_bot",
        ...logBotFields(fallbackInfo || preFallback, rawRequested),
      });
      return { ok: false, queued: true, error, outboxId: id, attempts: 0 };
    }
    if (finalCheck.fallback) {
      const finalFallback = fallbackRecord(finalCheck);
      if (finalFallback) fallbackInfo = fallbackInfo || finalFallback;
      if (routeMeta) withBotFallback(routeMeta, finalFallback);
    }
    bot = finalCheck.bot;

    // 话题复用（routeChatId）直接走 agent send --id，忽略原 entry 会话；其它情况沿用 resolveChat。
    resolved = routeChatId
      ? { chat: routeChatId, mode: "new", reused: true }
      : resolveChat({ config, bot, mode });
    release = resolved.chat ? null : lockEntrySession({ ctx, bot, mode });
    if (release) {
      // 等锁期间别的进程可能已把入口会话写进配置：先读最新，再决定建不建。
      try {
        resolved = routeChatId
          ? { chat: routeChatId, mode: "new", reused: true }
          : resolveChat({ config: loadConfig({ env: ctx.env }), bot, mode });
      } catch {
        /* 读不到就按当前判断走 */
      }
    }
  }

  const routedFields = {
    bot,
    subject,
    body,
    from: ctx.from,
    chatMode: mode,
    chatId: resolved.chat || null,
  };
  if (targetKind === "home") {
    routedFields.targetKind = "home";
    if (homeTarget) routedFields.home = homeTarget;
  }
  if (routeMeta) routedFields.routeMeta = routeMeta;
  if (routeTitle) {
    routedFields.routeTitle = routeTitle;
    routedFields.title = routeTitle;
  }
  let routedEntry = { ...entry, ...routedFields };
  try {
    routedEntry = outbox.updateEntry(ctx.paths.outbox, id, routedFields) || routedEntry;
  } catch {
    /* 保留已落盘 pending 条目，deliver 仍会继续更新同一条 */
  }

  try {
    let result;
    try {
      result = deliver({
        ctx,
        bot,
        mode,
        subject,
        body,
        resolved,
        notify: shouldNotify,
        routeMeta,
        routeTitle,
        home: targetKind === "home" ? homeTarget : null,
        entry: routedEntry,
      });
    } catch (e) {
      const error = compactError((e && e.message) || e) || "没送出去";
      appendSendLog(ctx.env, {
        event: "delivery",
        outboxId: id,
        ok: false,
        status: "failed",
        bot,
        mode,
        error,
      });
      throw e;
    }
    appendSendLog(ctx.env, {
      event: "delivery",
      outboxId: id,
      ok: Boolean(result && result.ok),
      status: result && result.ok ? "sent" : "failed",
      bot,
      mode,
      chatId: (result && result.chatId) || null,
      attempts: (result && result.attempts) || 0,
      error: result && !result.ok ? compactError(result.error) : null,
      ...logBotFields(fallbackInfo, rawRequested),
    });
    return result;
  } finally {
    if (release) release();
  }
}

// 前台同步路径（A2ORCA_ASYNC=off、直接调用 sync/background:false、或 detached spawn 失败回退）：
// 自己拿 claim 锁并处理同一 pending 条目，返回实际投递结果。
function processOwnedEntry({ entry, env, notify, opts = {} }) {
  const p = paths(env);
  // 同步路径（A2ORCA_ASYNC=off 或 detached spawn 失败回退）仍顺手清扫其它陈旧 pending；
  // 当前条目是新落的 pending，排除在外。
  try {
    sweepStalePending(env, { excludeId: entry.id });
  } catch {
    /* 清扫失败不阻塞当前同步发送 */
  }
  const release = claimOutboxEntry(env, entry.id, { waitMs: 0 });
  if (!release) {
    const latest = outbox.readEntry(p.outbox, entry.id);
    if (latest && latest.status === "sent") {
      return {
        ok: true,
        queued: false,
        messageId: latest.messageId || null,
        chatId: latest.chatId || null,
        outboxId: entry.id,
        attempts: Number(latest.attempts || 0),
      };
    }
    const error = "条目正在处理中";
    appendSendLog(env, { event: "claim_busy", outboxId: entry.id });
    return { ok: false, queued: true, error, outboxId: entry.id, attempts: 0 };
  }
  try {
    const latest = outbox.readEntry(p.outbox, entry.id) || entry;
    return processEntry({ entry: latest, env, notify, opts });
  } catch (e) {
    const error = compactError((e && e.message) || e) || "没送出去";
    let cur = null;
    try {
      cur = outbox.readEntry(p.outbox, entry.id);
    } catch {
      /* ignore */
    }
    if (cur && cur.status === "pending") {
      try {
        outbox.updateEntry(p.outbox, entry.id, {
          status: "failed",
          error,
          attempts: Number(cur.attempts || 0),
          interrupted: true,
        });
      } catch {
        /* 保留 pending，稍后 retry */
      }
      if (notify !== false) {
        try {
          notifyFailure(error, { env });
        } catch {
          /* ignore */
        }
      }
    }
    appendSendLog(env, { event: "delivery", outboxId: entry.id, ok: false, status: "failed", error });
    return { ok: false, queued: true, error, outboxId: entry.id, attempts: 0 };
  } finally {
    release();
  }
}

// 后台 worker 入口：只处理一条 pending 条目；拿不到 claim 锁或条目已是终态就跳过，
// 确保重复 spawn / 并发 retry 都不会二次投递。
function runWorkerEntry(entryId, opts = {}) {
  const env = opts.env || process.env;
  const p = paths(env);
  const id = String(entryId == null ? "" : entryId).trim();
  appendSendLog(env, { event: "worker_start", outboxId: id });
  if (!id) {
    appendSendLog(env, { event: "worker_error", outboxId: id, error: "missing outbox id" });
    return { ok: false, error: "缺少 outbox id", outboxId: id };
  }
  // worker 启动时顺手清扫其它陈旧 pending（例如机器重启遗留）；当前条目排除在外。
  try {
    sweepStalePending(env, { excludeId: id });
  } catch {
    /* 清扫失败不阻塞当前条目 */
  }
  let entry = null;
  try {
    entry = outbox.readEntry(p.outbox, id);
  } catch {
    entry = null;
  }
  if (!entry) {
    appendSendLog(env, { event: "worker_error", outboxId: id, error: "outbox entry not found" });
    return { ok: false, error: "找不到 outbox 条目", outboxId: id };
  }
  if (entry.status !== "pending") {
    appendSendLog(env, {
      event: "worker_skip",
      outboxId: id,
      reason: `status_${entry.status}`,
    });
    return { ok: true, skipped: true, status: entry.status, outboxId: id };
  }
  const release = claimOutboxEntry(env, id, { waitMs: 0 });
  if (!release) {
    appendSendLog(env, { event: "worker_skip", outboxId: id, reason: "claim_busy" });
    return { ok: true, skipped: true, busy: true, outboxId: id };
  }
  try {
    let latest = null;
    try {
      latest = outbox.readEntry(p.outbox, id);
    } catch {
      latest = null;
    }
    if (!latest || latest.status !== "pending") {
      appendSendLog(env, {
        event: "worker_skip",
        outboxId: id,
        reason: latest ? `status_${latest.status}` : "missing",
      });
      return { ok: true, skipped: true, outboxId: id };
    }
    const callOpts = {};
    if (opts.bin) callOpts.bin = opts.bin;
    // 后台 worker 的失败无法同步返回给调用方（前台早已 accepted），一律弹失败通知。
    return processEntry({ entry: latest, env, notify: true, opts: callOpts });
  } catch (e) {
    const error = compactError((e && e.message) || e) || "后台发送异常";
    let cur = null;
    try {
      cur = outbox.readEntry(p.outbox, id);
    } catch {
      cur = null;
    }
    if (cur && cur.status === "pending") {
      try {
        outbox.updateEntry(p.outbox, id, {
          status: "failed",
          error,
          attempts: Number(cur.attempts || 0),
          interrupted: true,
        });
      } catch {
        /* 条目仍是 pending，等 stale retry 接管 */
      }
      try {
        notifyFailure(error, { env });
      } catch {
        /* ignore */
      }
    }
    appendSendLog(env, { event: "worker_error", outboxId: id, error });
    return { ok: false, error, outboxId: id };
  } finally {
    release();
  }
}

/**
 * 前台立即接受：先把请求原样落成 pending outbox，再 detached 拉起后台 worker
 * 做自动路由 + 投递 + outbox 收口。detached spawn 失败时同步回退并返回实际结果。
 * opts: { bot, mode, subject, body, from, notify, env, bin, timeoutMs, sync, spawnFn }
 */
function performSend(opts = {}) {
  const env = opts.env || process.env;
  const p = paths(env);
  const config = loadConfig({ env });
  const profiles = loadBotProfiles({ env });
  const requestedRaw =
    String(opts.bot || "").trim() ||
    String(config.targetBot || "").trim();
  const botCheck = resolveAvailableBot({
    requested: requestedRaw,
    env,
    profiles,
    configured: config.targetBot,
  });
  const requestedBot = botCheck.bot;
  const botFallback = fallbackRecord(botCheck);
  const requestedMode = opts.mode === "new" ? "new" : "entry";
  const requestedSubject = String(opts.subject || "").trim() || "未命名";
  const requestedBody = opts.body == null ? "" : String(opts.body);
  const notify = opts.notify !== false;
  const from = resolveFrom({ from: opts.from, env });

  // 路由/投递前先按请求原字段落一条 pending outbox：前台返回后进程退出也不丢单。
  // 陈旧 pending 清扫不放在前台：由后台 worker（或同步回退路径 / queue / retry）处理，
  // 避免扫描整个 outbox 与逐条通知拖慢立即 accepted。
  // notify:false 只用于「同步失败直接返回给调用方」时避免与调用方提示重复；
  // 不写进持久 outbox，后台投递失败必须弹通知。
  const entry = outbox.createEntry(p.outbox, {
    bot: requestedBot,
    ...(botFallback ? { requestedBot: botFallback.requested, botFallback } : {}),
    subject: requestedSubject,
    body: requestedBody,
    from,
    chatMode: requestedMode,
    chatId: null,
  });

  const syncMode =
    opts.sync === true ||
    opts.background === false ||
    String(env.A2ORCA_ASYNC || "").trim().toLowerCase() === "off";
  if (syncMode) {
    appendSendLog(env, { event: "sync_mode", outboxId: entry.id });
    return processOwnedEntry({ entry, env, notify, opts });
  }

  const spawned = spawnBackgroundWorker({
    env,
    entryId: entry.id,
    spawnFn: opts.spawnFn || spawn,
    workerScript: opts.workerScript || null,
  });
  if (!spawned.ok) {
    appendSendLog(env, { event: "spawn_failed", outboxId: entry.id, error: spawned.error });
    appendSendLog(env, { event: "fallback_sync", outboxId: entry.id });
    return processOwnedEntry({ entry, env, notify, opts });
  }
  appendSendLog(env, { event: "spawn", outboxId: entry.id, pid: spawned.pid });
  return {
    ok: true,
    accepted: true,
    queued: true,
    background: true,
    status: "pending",
    outboxId: entry.id,
    messageId: null,
    chatId: null,
    attempts: 0,
  };
}

function processRetryEntry({ entry, env, opts = {} }) {
  const ctx = deliveryContext({ ...opts, env });
  const config = loadConfig({ env: ctx.env });
  const profiles = loadBotProfiles({ env: ctx.env });
  const routeMeta = entry.routeMeta && typeof entry.routeMeta === "object" ? entry.routeMeta : null;
  const isHomeEntry = Boolean(
    entry.targetKind === "home" ||
      (routeMeta && (routeMeta.action === "home" || routeMeta.target === "home"))
  );
  const rawRequested =
    String(entry.requestedBot || entry.bot || (routeMeta && routeMeta.bot) || "").trim() ||
    String(config.targetBot || "").trim();
  let bot;
  let fallbackInfo = null;
  if (isHomeEntry) {
    bot = String(entry.bot || "Home").trim() || "Home";
  } else {
    const botCheck = resolveAvailableBot({
      requested: rawRequested,
      env: ctx.env,
      profiles,
      configured: config.targetBot,
    });
    bot = botCheck.bot;
    fallbackInfo = fallbackRecord(botCheck);
  }
  const routedAction = routeMeta && ["reuse", "new", "egg_bot", "suggest_bot"].includes(routeMeta.action);
  const intent = isHomeEntry
    ? "new"
    : entry.chatMode === "new"
      ? "new"
      : entry.chatMode === "entry"
        ? "entry"
        : routedAction && routeMeta.deliveryAction !== "fallback_main"
          ? "new"
          : "entry";
  const routeTitle =
    entry.routeTitle || entry.title || (routeMeta && routeMeta.title) || null;
  let homeTarget = null;
  if (isHomeEntry) {
    homeTarget = entry.home || (routeMeta && routeMeta.home) || null;
    if (!homeTarget) {
      try {
        homeTarget = router.buildHomeFallbackRoute({ env: ctx.env, subject: entry.subject, body: entry.body }).home;
      } catch {
        homeTarget = null;
      }
    }
  }
  if (!bot) {
    const error = "没有可用的 Bot：请先在 Orca 创建 Bot，或用 a2orca target <bot> 指定默认目标 Bot";
    outbox.updateEntry(ctx.paths.outbox, entry.id, { status: "failed", error });
    appendSendLog(ctx.env, {
      event: "retry_delivery",
      outboxId: entry.id,
      ok: false,
      status: "failed",
      error,
      errorCode: "no_bot",
      ...logBotFields(fallbackInfo, rawRequested),
    });
    return { ok: false, error, outboxId: entry.id };
  }
  if (!ctx.bin) {
    const error = "找不到 orca 命令";
    outbox.updateEntry(ctx.paths.outbox, entry.id, { status: "failed", error });
    appendSendLog(ctx.env, {
      event: "retry_delivery",
      outboxId: entry.id,
      ok: false,
      status: "failed",
      error,
      ...logBotFields(fallbackInfo, rawRequested),
    });
    return { ok: false, error, outboxId: entry.id };
  }
  const from = resolveFrom({ from: entry.from || DEFAULT_FROM, env: ctx.env });

  // entry 模式用配置里最新的 entryChats[bot]；
  // new 模式若 outbox 已有非空 chatId 则优先复用它，避免重发时重复建出多余的空会话。
  // Home 普通会话永远开新会话，绝不复用旧 chatId。
  const existingNewChat =
    !isHomeEntry && intent === "new"
      ? String(entry.chatId || (routeMeta && routeMeta.reuseChatId) || "").trim()
      : "";
  let resolved = isHomeEntry
    ? { chat: null, mode: "new", reused: false }
    : existingNewChat
      ? { chat: existingNewChat, mode: "new" }
      : resolveChat({ config, bot, mode: intent });
  const release = isHomeEntry || resolved.chat ? null : lockEntrySession({ ctx, bot, mode: intent });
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
      budget: ctx.budget,
      home: isHomeEntry ? homeTarget : null,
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
    appendSendLog(ctx.env, {
      event: "retry_delivery",
      outboxId: entry.id,
      ok: false,
      status: "failed",
      bot,
      mode: intent,
      attempts: Number(entry.attempts || 0) + run.attempts,
      error,
      ...logBotFields(fallbackInfo, rawRequested),
    });
    return { ok: false, error, outboxId: entry.id };
  }

  const deliveryCtx = { ...ctx, from };
  const chatId = run.chatUsed || run.sessionId || resolved.chat || entry.chatId || null;
  const updatedRouteMeta =
    routeMeta && fallbackInfo
      ? { ...routeMeta, bot, botFallback: { ...fallbackInfo } }
      : routeMeta;
  // 与 deliver 一致：agent 投递成功后先落 sent，再做改名/入口记录等 best-effort 收尾，
  // 避免 retry 期间改名超时/被杀后条目仍为 pending，之后又被清扫成 failed 重发一次。
  outbox.updateEntry(ctx.paths.outbox, entry.id, {
    status: "sent",
    messageId: run.messageId || null,
    chatId,
    attempts: Number(entry.attempts || 0) + run.attempts,
    ...(fallbackInfo
      ? {
          bot,
          requestedBot: fallbackInfo.requested,
          botFallback: { ...fallbackInfo },
          ...(updatedRouteMeta ? { routeMeta: updatedRouteMeta } : {}),
        }
      : {}),
  });
  try {
    finalizeDelivery({
      ctx: deliveryCtx,
      bot,
      mode: intent,
      subject: entry.subject,
      run,
      resolved,
      routeTitle,
    });
  } catch {
    /* 改名/入口记录失败不能抹掉已确认的 sent */
  }
  if (updatedRouteMeta) {
    try {
      router.commitRouteSuccess({
        routeMeta: updatedRouteMeta,
        bot,
        chatId,
        launched: Boolean(run.launched),
        mode: intent,
        subject: entry.subject,
        title: routeTitle,
        env: ctx.env,
      });
    } catch {
      /* 话题索引写失败不影响已确认的发送结果 */
    }
  }
  appendSendLog(ctx.env, {
    event: "retry_delivery",
    outboxId: entry.id,
    ok: true,
    status: "sent",
    bot,
    mode: intent,
    chatId,
    attempts: Number(entry.attempts || 0) + run.attempts,
    error: null,
    ...logBotFields(fallbackInfo, rawRequested),
  });
  return { ok: true, messageId: run.messageId || null, chatId, outboxId: entry.id };
}

/** 重发一条 outbox 里的 failed/陈旧 pending 记录，成功与否都写回同一条；claim 锁防并发重复。 */
function resendEntry(entry, opts = {}) {
  const env = opts.env || process.env;
  const p = paths(env);
  // 刚标记 failed 的后台 worker 可能还在释放 claim 锁：短暂等锁，避免紧接着的 retry 被误跳过。
  const release = claimOutboxEntry(env, entry.id, { waitMs: RETRY_CLAIM_WAIT_MS });
  if (!release) {
    let latest = null;
    try {
      latest = outbox.readEntry(p.outbox, entry.id);
    } catch {
      latest = null;
    }
    if (!latest || !outbox.isRetryable(latest, { now: Date.now() })) {
      return { ok: true, skipped: true, outboxId: entry.id };
    }
    appendSendLog(env, { event: "retry_skip", outboxId: entry.id, reason: "claim_busy" });
    return {
      ok: true,
      skipped: true,
      busy: true,
      unprocessed: latest.status === "pending",
      outboxId: entry.id,
    };
  }
  try {
    let latest = null;
    try {
      latest = outbox.readEntry(p.outbox, entry.id);
    } catch {
      latest = null;
    }
    if (!latest || !outbox.isRetryable(latest, { now: Date.now() })) {
      return { ok: true, skipped: true, outboxId: entry.id };
    }
    // 先把条目置回 pending 作为「已被接管」状态；中途崩溃后按陈旧 pending 语义可再次 retry。
    const claimed = outbox.updateEntry(p.outbox, entry.id, { status: "pending" });
    if (!claimed) return { ok: false, error: "找不到 outbox 条目", outboxId: entry.id };
    appendSendLog(env, { event: "retry_start", outboxId: entry.id });
    // 陈旧/被恢复层标 failed 的 pending 若还没走到路由（无 routeMeta 且 attempts=0，
    // 例如 worker 在路由前被杀），按新请求走 processEntry 补跑路由与 @ 覆盖；
    // 已路由的 failed 条目保持 processRetryEntry，不重路由。
    const wasInterruptedPending = latest.status === "pending" || latest.interrupted === true;
    const needsRoute =
      wasInterruptedPending && !latest.routeMeta && Number(latest.attempts || 0) === 0;
    try {
      if (needsRoute) return processEntry({ entry: claimed, env, opts });
      return processRetryEntry({ entry: claimed, env, opts });
    } catch (e) {
      const error = compactError((e && e.message) || e) || "没送出去";
      let cur = null;
      try {
        cur = outbox.readEntry(p.outbox, entry.id);
      } catch {
        cur = null;
      }
      if (cur && cur.status === "pending") {
        try {
          outbox.updateEntry(p.outbox, entry.id, { status: "failed", error });
        } catch {
          /* 保留 pending，稍后再 retry */
        }
      }
      appendSendLog(env, {
        event: "retry_delivery",
        outboxId: entry.id,
        ok: false,
        status: "failed",
        error,
      });
      return { ok: false, error, outboxId: entry.id };
    }
  } finally {
    release();
  }
}

module.exports = {
  performSend,
  resendEntry,
  runWorkerEntry,
  spawnBackgroundWorker,
  processEntry,
  appendSendLog,
  sweepStalePending,
  CLAIM_LOCK_STALE_MS,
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
  AGENT_TOTAL_BUDGET_MS,
  RENAME_TIMEOUT_MS,
};
