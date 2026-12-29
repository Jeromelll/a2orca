"use strict";

// 路由 LLM 连续失败计数 / 诊断日志 / 跨 Bot 故障总线上报。
// - 状态文件：<A2ORCA_HOME>/router-llm-state.json（原子写 + 目录锁，跨进程并发安全）。
// - 诊断日志：<A2ORCA_HOME>/logs/router-llm.log（脱敏后的失败详情）。
// - 连续 llm_error 跨越 3 次阈值时，只在该次调用 ~/bin/bot-incident report（6h 冷却去重由总线负责）。

const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawnSync } = require("node:child_process");

const { paths, withDirLock, writeFileAtomic } = require("./config");

const FAILURE_THRESHOLD = 3;
const DEFAULT_INCIDENT_TIMEOUT_MS = 1500;
const MAX_INCIDENT_TIMEOUT_MS = 5000;
const SERVICE = "a2orca_router";
const ERROR_CODE = "llm_error";
const CALLER = "A2ORCA";
const SEVERITY = "high";
const SAFE_MODEL_RE = /^[A-Za-z0-9._/-]{1,160}$/;

function stateFile(env = process.env) {
  return path.join(paths(env).home, "router-llm-state.json");
}

function stateLockPath(env = process.env) {
  return path.join(paths(env).home, "locks", "router-llm-state.lock");
}

function routerLogFile(env = process.env) {
  return path.join(paths(env).logs, "router-llm.log");
}

function safeModel(model) {
  const text = String(model == null ? "" : model).trim();
  return SAFE_MODEL_RE.test(text) ? text : null;
}

// 脱敏：去掉 Bearer / sk- 密钥 / key=value 凭据 / 超长不透明串，压平空白并限长。
function sanitizeErrorText(raw, maxLen = 240) {
  let s = String(raw == null ? "" : raw);
  if (!s) return "";
  s = s.replace(/Bearer\s+[A-Za-z0-9._~+/=-]+/gi, "Bearer <redacted>");
  s = s.replace(/\b(?:sk|pk|rk|api)[_-][A-Za-z0-9_-]{6,}\b/gi, "<redacted>");
  s = s.replace(/((?:api[_-]?key|access[_-]?token|refresh[_-]?token|token|secret|authorization|pass(?:word)?)\s*[:=]\s*)[^\s,;]+/gi, "$1<redacted>");
  s = s.replace(/\b[A-Za-z0-9_+=-]{32,}\b/g, (m) => (/[A-Za-z]/.test(m) ? "<redacted>" : m));
  s = s.replace(/[\u0000-\u001f\u007f]+/g, " ").replace(/\s+/g, " ").trim();
  if (!s) return "";
  return s.length > maxLen ? `${s.slice(0, maxLen - 1)}…` : s;
}

function defaultState() {
  return {
    version: 1,
    service: SERVICE,
    consecutiveLlmErrors: 0,
    threshold: FAILURE_THRESHOLD,
    thresholdReportedForStreak: false,
    thresholdReportPending: false,
    lastErrorCode: null,
    lastErrorDetail: null,
    lastErrorAt: null,
    lastModel: null,
    lastAttempts: [],
    lastSuccessAt: null,
    lastIncidentAt: null,
    lastIncidentOk: null,
    lastIncidentError: null,
    updatedAt: null,
  };
}

function normalizeState(raw) {
  const base = defaultState();
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return base;
  const n = Number(raw.consecutiveLlmErrors);
  base.consecutiveLlmErrors = Number.isFinite(n) && n > 0 ? Math.floor(n) : 0;
  base.threshold = FAILURE_THRESHOLD;
  base.thresholdReportedForStreak = Boolean(raw.thresholdReportedForStreak);
  base.thresholdReportPending = Boolean(raw.thresholdReportPending);
  for (const key of [
    "lastErrorCode",
    "lastErrorDetail",
    "lastErrorAt",
    "lastModel",
    "lastSuccessAt",
    "lastIncidentAt",
    "lastIncidentError",
    "updatedAt",
  ]) {
    if (raw[key] == null) continue;
    base[key] = typeof raw[key] === "string" ? raw[key] : String(raw[key]);
  }
  if (typeof raw.lastIncidentOk === "boolean") base.lastIncidentOk = raw.lastIncidentOk;
  if (Array.isArray(raw.lastAttempts)) base.lastAttempts = raw.lastAttempts.slice(0, 12);
  return base;
}

function readState({ env = process.env } = {}) {
  const file = stateFile(env);
  try {
    const parsed = JSON.parse(fs.readFileSync(file, "utf8"));
    return normalizeState(parsed);
  } catch {
    return defaultState();
  }
}

function writeState(env, state) {
  const next = { ...state, updatedAt: new Date().toISOString() };
  writeFileAtomic(stateFile(env), `${JSON.stringify(next, null, 2)}\n`, 0o600);
  return next;
}

function rotateRouterLogIfNeeded(file, maxBytes = 1024 * 1024) {
  try {
    if (fs.statSync(file).size > maxBytes) fs.renameSync(file, `${file}.1`);
  } catch {
    /* 不存在或轮转失败不阻塞 */
  }
}

function appendRouterLog(env, record) {
  try {
    const file = routerLogFile(env);
    fs.mkdirSync(path.dirname(file), { recursive: true });
    rotateRouterLogIfNeeded(file);
    const line = { ts: new Date().toISOString(), ...record };
    fs.appendFileSync(file, `${JSON.stringify(line)}\n`, { mode: 0o600 });
  } catch {
    /* 日志失败不影响路由 */
  }
}

function normalizeAttempts(attempts) {
  const list = Array.isArray(attempts) ? attempts : [];
  return list.map((a) => {
    const item = a && typeof a === "object" ? a : {};
    return {
      model: safeModel(item.model),
      ok: Boolean(item.ok),
      ...(item.ok
        ? {}
        : {
            errorCode: String(item.errorCode || "").trim().slice(0, 60) || null,
            errorDetail: sanitizeErrorText(item.errorDetail || item.error || "", 240),
          }),
    };
  });
}

function recordLlmSuccess({ env = process.env, model = null, now = new Date() } = {}) {
  try {
    return withDirLock(stateLockPath(env), () => {
      const prev = readState({ env });
      const fileExisted = fs.existsSync(stateFile(env));
      if (!fileExisted && prev.consecutiveLlmErrors === 0) return prev;
      const next = {
        ...prev,
        consecutiveLlmErrors: 0,
        thresholdReportedForStreak: false,
        thresholdReportPending: false,
        lastErrorCode: null,
        lastErrorDetail: null,
        lastErrorAt: null,
        lastModel: safeModel(model) || prev.lastModel || null,
        lastAttempts: [],
        lastSuccessAt: now.toISOString(),
      };
      return writeState(env, next);
    });
  } catch {
    return readState({ env });
  }
}

function incidentTimeoutMs(env) {
  const n = Number(env && env.A2ORCA_BOT_INCIDENT_TIMEOUT_MS);
  if (!Number.isFinite(n) || n <= 0) return DEFAULT_INCIDENT_TIMEOUT_MS;
  return Math.min(MAX_INCIDENT_TIMEOUT_MS, Math.max(100, Math.floor(n)));
}

function incidentCommand(env) {
  const override = String((env && env.A2ORCA_BOT_INCIDENT_CMD) || "").trim();
  if (override) return override;
  return path.join((env && env.HOME) || os.homedir(), "bin", "bot-incident");
}

function buildIncidentPayload({ count, errorCode, errorDetail, attempts, model }) {
  const code = String(errorCode || ERROR_CODE).trim() || ERROR_CODE;
  const detail = sanitizeErrorText(errorDetail || "", 240);
  const shortDetail = detail.length > 120 ? `${detail.slice(0, 119)}…` : detail;
  const summary = `路由 LLM 连续失败 ${count} 次；最后错误：${code}${shortDetail ? ` ${shortDetail}` : ""}`.slice(0, 260);
  const attemptBits = normalizeAttempts(attempts)
    .map((a) => {
      const m = a.model || "unknown-model";
      return a.ok ? `${m}:ok` : `${m}:${a.errorCode || "error"}${a.errorDetail ? `(${a.errorDetail.slice(0, 100)})` : ""}`;
    })
    .join(" | ");
  const evidence = sanitizeErrorText(
    `service=${SERVICE}; attempts=${Array.isArray(attempts) ? attempts.length : 0}; lastModel=${safeModel(model) || "unknown"}; detail=${detail}; attemptSummary=${attemptBits}`,
    520
  );
  return { summary, evidence };
}

function reportIncident({ env = process.env, count, errorCode, errorDetail, attempts, model }) {
  const cmd = incidentCommand(env);
  if (!cmd) return { ok: false, error: "missing_incident_command" };
  if (cmd.includes(path.sep) || cmd.startsWith(".")) {
    try {
      fs.accessSync(cmd, fs.constants.X_OK);
    } catch {
      return { ok: false, error: "incident_command_not_executable" };
    }
  }
  const { summary, evidence } = buildIncidentPayload({ count, errorCode, errorDetail, attempts, model });
  const args = [
    "report",
    "--service",
    SERVICE,
    "--code",
    ERROR_CODE,
    "--caller",
    CALLER,
    "--severity",
    SEVERITY,
    "--summary",
    summary,
    "--evidence",
    evidence,
  ];
  try {
    const run = spawnSync(cmd, args, {
      encoding: "utf8",
      timeout: incidentTimeoutMs(env),
      killSignal: "SIGKILL",
      maxBuffer: 512 * 1024,
      stdio: ["ignore", "pipe", "pipe"],
      env,
    });
    if (run.error) return { ok: false, error: String(run.error.code || run.error.message || run.error) };
    if (run.status !== 0) return { ok: false, error: `exit_${run.status}` };
    return { ok: true, error: null };
  } catch (e) {
    return { ok: false, error: String((e && e.code) || (e && e.message) || e) };
  }
}

function recordLlmFailure({
  env = process.env,
  attempts = [],
  errorCode = "llm_error",
  errorDetail = "",
  model = null,
  outboxId = null,
  now = new Date(),
  lock = null,
}) {
  const safeAttempts = normalizeAttempts(attempts);
  const cleanCode = String(errorCode || "llm_error").trim().slice(0, 60) || "llm_error";
  const cleanDetail = sanitizeErrorText(errorDetail, 240);
  const safeModelId = safeModel(model);
  const acquireLock = typeof lock === "function" ? lock : withDirLock;
  let state = null;
  let shouldReport = false;
  try {
    state = acquireLock(stateLockPath(env), () => {
      const prev = readState({ env });
      const next = {
        ...prev,
        consecutiveLlmErrors: prev.consecutiveLlmErrors + 1,
        lastErrorCode: cleanCode,
        lastErrorDetail: cleanDetail,
        lastErrorAt: now.toISOString(),
        lastModel: safeModelId || prev.lastModel || null,
        lastAttempts: safeAttempts.slice(0, 12),
      };
      const crossed =
        prev.consecutiveLlmErrors < FAILURE_THRESHOLD &&
        next.consecutiveLlmErrors >= FAILURE_THRESHOLD;
      // 上一轮上报超时/非零失败后 thresholdReportedForStreak 会保持 false，
      // 下一次失败应再次尝试（故障总线自身 6h 冷却去重）；pending 只防并发重复上报。
      const retryDue =
        next.consecutiveLlmErrors >= FAILURE_THRESHOLD &&
        !prev.thresholdReportedForStreak &&
        !prev.thresholdReportPending;
      if ((crossed || retryDue) && !prev.thresholdReportPending) {
        shouldReport = true;
        next.thresholdReportPending = true;
        next.thresholdReportedForStreak = false;
      }
      return writeState(env, next);
    });
  } catch {
    // 锁等待失败不能把连续失败计数清回 1：在已落盘状态上保留原计数 + 本次失败，并尽力落盘。
    const prev = readState({ env });
    state = {
      ...prev,
      consecutiveLlmErrors: prev.consecutiveLlmErrors + 1,
      lastErrorCode: cleanCode,
      lastErrorDetail: cleanDetail,
      lastErrorAt: now.toISOString(),
      lastModel: safeModelId || prev.lastModel || null,
      lastAttempts: safeAttempts.slice(0, 12),
    };
    shouldReport = false;
    try {
      state = writeState(env, state);
    } catch {
      /* 落盘也失败时保留内存态；下次失败再继续累计 */
    }
  }
  appendRouterLog(env, {
    event: "llm_failure",
    outboxId: outboxId || null,
    consecutiveLlmErrors: state.consecutiveLlmErrors,
    errorCode: cleanCode,
    errorDetail: cleanDetail,
    model: safeModelId,
    attempts: safeAttempts,
    reported: shouldReport,
  });
  let report = null;
  if (shouldReport) {
    report = reportIncident({
      env,
      count: state.consecutiveLlmErrors,
      errorCode: cleanCode,
      errorDetail: cleanDetail,
      attempts: safeAttempts,
      model: safeModelId,
    });
    const reportOk = Boolean(report && report.ok);
    const reportError = reportOk ? null : (report && report.error) || "incident_failed";
    const applyReportState = (base) => ({
      ...base,
      // 只有上报成功才把本 streak 标记为已上报；超时/非零失败保持 false 以便下次失败重试。
      thresholdReportedForStreak: reportOk,
      thresholdReportPending: false,
      lastIncidentAt: now.toISOString(),
      lastIncidentOk: reportOk,
      lastIncidentError: reportError,
    });
    try {
      state = withDirLock(stateLockPath(env), () => writeState(env, applyReportState(readState({ env }))));
    } catch {
      // 二次落盘拿不到锁时直接原子写回报告结果，避免 pending 标记残留成幽灵阻塞。
      try {
        state = writeState(env, applyReportState(readState({ env })));
      } catch {
        state = applyReportState(state || defaultState());
      }
    }
    appendRouterLog(env, {
      event: "incident_report",
      consecutiveLlmErrors: state.consecutiveLlmErrors,
      ok: reportOk,
      error: reportError,
      errorCode: cleanCode,
    });
  }
  return { state, shouldReport, report };
}

module.exports = {
  FAILURE_THRESHOLD,
  SERVICE,
  ERROR_CODE,
  CALLER,
  SEVERITY,
  stateFile,
  routerLogFile,
  readState,
  recordLlmSuccess,
  recordLlmFailure,
  sanitizeErrorText,
  safeModel,
  buildIncidentPayload,
  reportIncident,
};
