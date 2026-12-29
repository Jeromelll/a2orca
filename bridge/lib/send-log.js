"use strict";

// 后台发送诊断日志（send.log）的唯一写入口。
// 安全约束：只允许固定字段白名单；reason/error 等可能带自由文本的字段永不原样落盘，
// 只记安全枚举码或不可逆哈希，避免正文、OCR/选中文字、LLM 自由理由、投递 stderr 泄进日志。

const crypto = require("node:crypto");
const fs = require("node:fs");
const path = require("node:path");

const { paths } = require("./config");

const SEND_LOG_MAX_BYTES = 5 * 1024 * 1024;

const SAFE_ACTIONS = new Set([
  "off",
  "new",
  "home",
  "reuse",
  "egg_bot",
  "suggest_bot",
  "fallback_main",
  "none",
  "error",
  "other",
  "unknown",
]);
const SAFE_HOME_REASONS = new Set([
  "llm_error",
  "low_confidence",
  "exploratory",
  "unknown_bot",
  "trade_gate_blocked",
  "route_exception",
  "other",
]);
const SAFE_MODEL_RE = /^[A-Za-z0-9._/-]{1,160}$/;
const SAFE_LLM_ERROR_CODE_RE = /^[a-z][a-z0-9_]{0,59}$/;
const SAFE_MODES = new Set(["entry", "new", "off", "auto"]);
const SAFE_STATUSES = new Set(["pending", "sent", "failed", "skipped", "missing"]);
const SAFE_REASONS = new Set([
  "routing_off",
  "entry_main_override_skip",
  "entry_mode_skip",
  "claim_busy",
  "missing",
  "route_exception",
  "llm_prediction",
  "llm_error",
  "other",
  "status_pending",
  "status_sent",
  "status_failed",
  "status_skipped",
]);

// 失败分类只输出固定安全码；真实错误文本最多折算成 16 位 sha256 前缀用于关联排障。
const SAFE_ERROR_CODES = new Set([
  "invalid_argument",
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
  "operation_unknown",
  "agent_session_operation_unknown",
  "runtime_timeout",
  "runtime_unavailable",
  "runtime_error",
  "runtime_busy",
  "bot_not_found",
  "no_bot",
  "orca_missing",
  "result_unknown",
  "budget_exhausted",
  "parse_error",
  "delivery_failed",
  "delivery_exception",
  "spawn_failed",
  "worker_fatal",
  "worker_error",
  "recovery_failed",
  "watchdog_spawn_error",
  "watchdog_child_exit",
  "watchdog_signal",
  "watchdog_timeout",
  "stale_pending",
  "outbox_missing",
  "missing_outbox_id",
  "entry_not_found",
  "route_exception",
  "missing",
  "unknown",
  "error",
]);

const ID_RE = /^[A-Za-z0-9._-]{1,120}$/;
const CHAT_ID_RE = /^[A-Za-z0-9._:-]{1,120}$/;
const EVENT_RE = /^[a-z][a-z0-9_]{0,39}$/;
const SIGNAL_RE = /^[A-Z0-9]{1,16}$/;
const HASH_RE = /^[0-9a-f]{8,64}$/;

function hashText(text) {
  return crypto.createHash("sha256").update(String(text)).digest("hex").slice(0, 16);
}

function classifyError(raw) {
  if (raw == null) return { code: null, hash: null };
  const text = typeof raw === "string" ? raw : String(raw.message || raw.code || raw);
  if (!text) return { code: null, hash: null };
  const lower = text.trim().toLowerCase();
  let code;
  if (SAFE_ERROR_CODES.has(lower)) {
    code = lower;
  } else if (/找不到\s*orca|orca.*(?:not found|missing)/i.test(text)) {
    code = "orca_missing";
  } else if (/投递总预算|预算已耗尽/.test(text)) {
    code = "budget_exhausted";
  } else if (/结果未知|operation_unknown|runtime_timeout|runtime_unavailable/.test(lower)) {
    code = "result_unknown";
  } else if (/超时|timed?\s*out/i.test(text)) {
    code = "watchdog_timeout";
  } else if (/不是合法\s*JSON|没有返回可解析/.test(text)) {
    code = "parse_error";
  } else if (/没送出去|not sent/i.test(text)) {
    code = "delivery_failed";
  } else {
    code = "error";
  }
  return { code, hash: hashText(text) };
}

function safeLabel(value, max = 80) {
  if (typeof value !== "string") return null;
  const cleaned = value.replace(/[\u0000-\u001f\u007f]+/g, " ").trim();
  if (!cleaned || cleaned.length > max) return null;
  return cleaned;
}

function safeEnum(value, allowed) {
  if (value == null || value === "") return null;
  const text = String(value).trim();
  return allowed.has(text) ? text : "other";
}

function sanitizeFields(fields) {
  const src = fields && typeof fields === "object" ? fields : {};
  const out = {};
  const has = (key) => Object.prototype.hasOwnProperty.call(src, key);

  if (has("event")) {
    const text = typeof src.event === "string" ? src.event.trim() : "";
    out.event = EVENT_RE.test(text) ? text : "unknown";
  }
  if (has("outboxId")) {
    if (src.outboxId == null || src.outboxId === "") out.outboxId = null;
    else if (typeof src.outboxId === "string" && ID_RE.test(src.outboxId)) out.outboxId = src.outboxId;
    else out.outboxId = hashText(src.outboxId);
  }
  if (has("action")) out.action = safeEnum(src.action, SAFE_ACTIONS);
  if (has("deliveryAction")) out.deliveryAction = safeEnum(src.deliveryAction, SAFE_ACTIONS);
  if (has("target")) out.target = safeEnum(src.target, new Set(["home", "bot", "other"]));
  if (has("homeReason")) out.homeReason = safeEnum(src.homeReason, SAFE_HOME_REASONS);
  if (has("llmErrorCode")) {
    const code = String(src.llmErrorCode == null ? "" : src.llmErrorCode).trim();
    out.llmErrorCode = SAFE_LLM_ERROR_CODE_RE.test(code) ? code : "other";
  }
  if (has("llmModel") || has("model")) {
    const rawModel = src.llmModel != null ? src.llmModel : src.model;
    const model = String(rawModel == null ? "" : rawModel).trim();
    if (SAFE_MODEL_RE.test(model)) out.llmModel = model;
  }
  if (has("llmAttempts") && Number.isInteger(src.llmAttempts) && src.llmAttempts >= 0) {
    out.llmAttempts = src.llmAttempts;
  }
  if (has("mode")) out.mode = safeEnum(src.mode, SAFE_MODES);
  if (has("status")) out.status = safeEnum(src.status, SAFE_STATUSES);
  if (has("bot")) {
    const bot = safeLabel(src.bot);
    if (bot != null) out.bot = bot;
  }
  if (has("requestedBot")) {
    const requestedBot = safeLabel(src.requestedBot);
    if (requestedBot != null) out.requestedBot = requestedBot;
  }
  if (has("botFallback") && typeof src.botFallback === "boolean") {
    out.botFallback = src.botFallback;
  }
  if (has("chatId")) {
    if (src.chatId == null || src.chatId === "") out.chatId = null;
    else if (typeof src.chatId === "string" && CHAT_ID_RE.test(src.chatId)) out.chatId = src.chatId;
    else out.chatId = hashText(src.chatId);
  }
  for (const key of ["ok", "skipped", "degraded", "timedOut", "llmOk"]) {
    if (has(key) && typeof src[key] === "boolean") out[key] = src[key];
  }
  for (const key of ["attempts", "pid", "childPid", "workerPid"]) {
    if (has(key) && Number.isInteger(src[key]) && src[key] >= 0) out[key] = src[key];
  }
  if (has("exitCode") && src.exitCode != null && Number.isInteger(src.exitCode)) {
    out.exitCode = src.exitCode;
  }
  if (has("signal")) {
    if (src.signal == null) out.signal = null;
    else if (typeof src.signal === "string" && SIGNAL_RE.test(src.signal)) out.signal = src.signal;
    else out.signal = null;
  }
  for (const key of ["confidence", "totalMs", "timeoutMs"]) {
    if (has(key) && src[key] != null && Number.isFinite(Number(src[key]))) out[key] = Number(src[key]);
  }
  if (has("reason")) {
    if (src.reason == null || src.reason === "") out.reason = src.reason == null ? null : "";
    else {
      const text = String(src.reason);
      out.reason = SAFE_REASONS.has(text) ? text : "other";
    }
  }
  if (has("error")) {
    const { code, hash } = classifyError(src.error);
    if (src.error == null || src.error === "") out.error = null;
    else {
      out.error = code || "error";
      if (hash) out.errorHash = hash;
    }
  }
  if (has("errorCode")) {
    const text = String(src.errorCode == null ? "" : src.errorCode).trim().toLowerCase();
    out.error = SAFE_ERROR_CODES.has(text) ? text : "error";
  }
  if (has("errorHash")) {
    const text = String(src.errorHash == null ? "" : src.errorHash).trim().toLowerCase();
    if (HASH_RE.test(text)) out.errorHash = text;
  }
  return out;
}

function rotateSendLogIfNeeded(file) {
  try {
    if (fs.statSync(file).size > SEND_LOG_MAX_BYTES) {
      fs.renameSync(file, `${file}.1`);
    }
  } catch {
    /* 文件不存在或轮转失败都不阻塞发送 */
  }
}

function appendSendLog(env, fields = {}) {
  try {
    const file = path.join(paths(env).logs, "send.log");
    fs.mkdirSync(path.dirname(file), { recursive: true });
    rotateSendLogIfNeeded(file);
    const record = { ts: new Date().toISOString(), pid: process.pid, ...sanitizeFields(fields) };
    fs.appendFileSync(file, `${JSON.stringify(record)}\n`, { mode: 0o600 });
  } catch {
    /* 日志失败不影响发送 */
  }
}

module.exports = {
  appendSendLog,
  sanitizeFields,
  classifyError,
  hashText,
  SEND_LOG_MAX_BYTES,
  SAFE_ERROR_CODES,
  SAFE_HOME_REASONS,
};
