"use strict";

const crypto = require("node:crypto");
const path = require("node:path");

const { loadConfig, updateConfig, acquireDirLock, paths } = require("./config");
const { resolveChat, parseSessionId, withEntry, entryName } = require("./entry");
const outbox = require("./outbox");
const { findOrca, runOrca, runOrcaJson } = require("./orca");
const { notifyFailure } = require("./notify");

const RETRY_DELAY_MS = 1500;
const RENAME_TIMEOUT_MS = 15000;
const ENTRY_LOCK_WAIT_MS = 150000;
const ENTRY_LOCK_STALE_MS = 300000;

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

// 2026-12-13 真机验证，别再把下面三条当「未验证」：
// - 不带 --from 时 send 成功，result.message.to_handle = orca_session_id:<id>；
// - 带 --chat <该 id> 再发一次，to_handle 仍是同一个 id —— 固定入口会话确实生效；
// - chat rename --session <id> --name '[入口] <bot>' --json 成功（applied: true）。
// `[入口] 主` 已是 15753a71-0a93-4a4a-b6ed-195d93124a04，真机测试别再新建入口会话。
//
// Orca 自己的终端/agent 会话里，CLI 会把 --from 当成冒充别的调用方并 exit 2：
//   "This command runs as agent session <id>, so --from a2orca would act as a different caller."
// 环境里有下面任一变量就说明我们在这种会话里，省掉 --from，让 CLI 用当前会话身份。
// Chrome 原生宿主与 Automator 服务没有这些变量（它们的 from 是 ext:orca-select），行为不变。
const ORCA_SESSION_ENV = ["ORCA_AGENT_SESSION_ID", "ORCA_TERMINAL_HANDLE"];

function inOrcaSession(env = process.env) {
  return ORCA_SESSION_ENV.some((key) => String((env && env[key]) || "").trim() !== "");
}

const DEFAULT_FROM = "app:a2orca";
const A2ORCA_DEFAULT_HANDLES = new Set(["a2orca", DEFAULT_FROM]);
// orca_session_id:<id> 是聊天身份，Orca 只认它自己环境变量里发出来的会话身份，
// 用 --from 指名会被直接拒绝（"... is a chat, and a chat is identified only by the
// Orca session ID its own environment sends, never by naming it"）。旧 outbox 条目里
// 存过这种 from，原样透传会让这条失败记录永远重发不成功，所以也按默认句柄归一化。
const INVALID_FROM_HANDLE = /^orca_session_id:/i;

// a2orca CLI / App 的默认句柄统一为 app:a2orca（含旧别名 a2orca 与空值）；
// Orca 会话里返回空串，sendArgv 就不拼 --from。
// 显式传进来的其它句柄（Chrome 的 ext:orca-select 等）原样保留。
function resolveFrom({ from, env = process.env } = {}) {
  const raw = from == null ? "" : String(from).trim();
  const value = !raw || INVALID_FROM_HANDLE.test(raw) ? DEFAULT_FROM : raw;
  if (!A2ORCA_DEFAULT_HANDLES.has(value)) return value;
  return inOrcaSession(env) ? "" : DEFAULT_FROM;
}

function sendArgv({ bot, chat, subject, from }) {
  const argv = [
    "orchestration",
    "send",
    "--environment",
    "local",
    "--to",
    `bot:${bot}`,
    "--chat",
    chat || "new",
    "--type",
    "handoff",
    "--subject",
    subject,
    "--body-file",
    "-",
  ];
  if (from) argv.push("--from", from);
  argv.push("--json", "--full");
  return argv;
}

function sendOnce({ bin, bot, chat, subject, body, from, env, timeoutMs }) {
  const argv = sendArgv({ bot, chat, subject, from });
  const run = runOrcaJson(bin, argv, { input: body, timeoutMs, env });
  if (!run.ok) return { ok: false, error: run.error || "没送出去", argv, chatUsed: chat || null };
  const message = run.json && run.json.result && run.json.result.message;
  return {
    ok: true,
    argv,
    messageId: (message && message.id) || null,
    sessionId: parseSessionId(message && message.to_handle),
    chatUsed: chat || null,
  };
}

// 只有明确的「会话不存在 / 无效」才值得抛弃已建立的入口会话。
// 超时、runtime busy、HTTP 抖动这类瞬时错误必须继续用原会话，否则每次抖动都会
// 把 [入口] <bot> 分裂出一个新会话。
const STALE_SESSION_PATTERNS = [
  /\b(?:session|chat)\b[^\n]{0,40}?\b(?:not\s*found|not\s*exist|does\s+not\s+exist|no\s+longer|expired|revoked|invalid|unknown)\b/i,
  /\b(?:invalid|unknown|missing)\s+(?:session|chat)\b/i,
  /\bnot\s+a\s+valid\s+(?:session|chat)\b/i,
  /(?:session|chat)[_\s-]*(?:not[_\s-]*found|invalid|unknown|expired)/i,
  /no\s+such\s+(?:session|chat)/i,
  /会话[^\n，。]{0,12}(?:不存在|无效|已失效|失效|找不到|已删除)/,
  /(?:不存在|无效)的会话/,
];

function isStaleSessionError(error) {
  const text = String(error == null ? "" : error);
  if (!text) return false;
  return STALE_SESSION_PATTERNS.some((re) => re.test(text));
}

// 失败重试一次；入口会话确认失效时第二次改开新会话，并把新 id 覆盖回配置。
function attemptDelivery(opts) {
  let attempts = 1;
  let run = sendOnce({ ...opts, chat: opts.chat });
  if (run.ok) return { ...run, attempts };
  const firstError = run.error;

  sleepSync(RETRY_DELAY_MS);
  attempts += 1;
  const staleEntry = Boolean(opts.chat) && isStaleSessionError(firstError);
  run = sendOnce({ ...opts, chat: staleEntry ? null : opts.chat });
  if (run.ok) return { ...run, attempts };
  return { ok: false, error: run.error || firstError, attempts };
}

function rememberEntry({ bin, bot, sessionId, env }) {
  // 整段读-改-写持锁：并发给不同 bot 建入口会话时不会互相覆盖 entryChats。
  updateConfig((cfg) => withEntry(cfg, bot, sessionId), { env });
  const rename = runOrca(
    bin,
    ["chat", "rename", "--environment", "local", "--session", sessionId, "--name", entryName(bot), "--json"],
    {
      timeoutMs: RENAME_TIMEOUT_MS,
      env,
    }
  );
  return { ok: !rename.error && rename.status === 0, error: compactError(rename.stderr) };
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

  // chatId 记实际投递用的会话：复用的入口会话优先，其次才是返回的 to_handle。
  let chatId = run.chatUsed || run.sessionId || resolved.chat || null;
  if (!run.chatUsed && run.sessionId && mode === "entry") {
    // 改名/存配置失败不能把已发出去的消息抹成失败：outbox 仍记 sent。
    try {
      rememberEntry({ bin: ctx.bin, bot, sessionId: run.sessionId, env: ctx.env });
    } catch {
      /* 下次发送会再建一个入口会话 */
    }
    chatId = run.sessionId;
  }

  outbox.updateEntry(ctx.paths.outbox, entry.id, {
    status: "sent",
    messageId: run.messageId,
    chatId,
    attempts: run.attempts,
  });

  return {
    ok: true,
    queued: false,
    messageId: run.messageId,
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
      // 旧条目里的 from 可能是 a2orca / app:a2orca 或空值；重发时统一归一化为 app:a2orca 并按当前环境决定要不要带。
      from: resolveFrom({ from: entry.from || DEFAULT_FROM, env: ctx.env }),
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

  let chatId = run.chatUsed || run.sessionId || resolved.chat || entry.chatId || null;
  if (!run.chatUsed && run.sessionId && intent === "entry") {
    try {
      rememberEntry({ bin: ctx.bin, bot, sessionId: run.sessionId, env: ctx.env });
    } catch {
      /* 同上 */
    }
    chatId = run.sessionId;
  }
  outbox.updateEntry(ctx.paths.outbox, entry.id, {
    status: "sent",
    messageId: run.messageId,
    chatId,
    attempts: Number(entry.attempts || 0) + run.attempts,
  });
  return { ok: true, messageId: run.messageId, chatId, outboxId: entry.id };
}

module.exports = {
  performSend,
  resendEntry,
  sendArgv,
  attemptDelivery,
  resolveFrom,
  DEFAULT_FROM,
  inOrcaSession,
  isStaleSessionError,
  RETRY_DELAY_MS,
};
