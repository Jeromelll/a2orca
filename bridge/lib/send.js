"use strict";

const { loadConfig, saveConfig, paths } = require("./config");
const { resolveChat, parseSessionId, withEntry, entryName } = require("./entry");
const outbox = require("./outbox");
const { findOrca, runOrca, runOrcaJson } = require("./orca");
const { notifyFailure } = require("./notify");

const RETRY_DELAY_MS = 1500;
const RENAME_TIMEOUT_MS = 15000;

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

function sendArgv({ bot, chat, subject, from }) {
  return [
    "orchestration",
    "send",
    "--to",
    `bot:${bot}`,
    "--chat",
    chat || "new",
    "--type",
    "question",
    "--subject",
    subject,
    "--body-file",
    "-",
    "--from",
    from,
    "--json",
    "--full",
  ];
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

// 失败重试一次；入口会话失效时第二次改开新会话，并把新 id 覆盖回配置。
function attemptDelivery(opts) {
  let attempts = 1;
  let run = sendOnce({ ...opts, chat: opts.chat });
  if (run.ok) return { ...run, attempts };
  const firstError = run.error;

  sleepSync(RETRY_DELAY_MS);
  attempts += 1;
  const retryChat = opts.chatMode === "entry" && opts.chat ? null : opts.chat;
  run = sendOnce({ ...opts, chat: retryChat });
  if (run.ok) return { ...run, attempts };
  return { ok: false, error: run.error || firstError, attempts };
}

function rememberEntry({ bin, bot, sessionId, env }) {
  const next = withEntry(loadConfig({ env }), bot, sessionId);
  saveConfig(next, { env });
  const rename = runOrca(bin, ["chat", "rename", "--session", sessionId, "--name", entryName(bot), "--json"], {
    timeoutMs: RENAME_TIMEOUT_MS,
    env,
  });
  return { ok: !rename.error && rename.status === 0, error: compactError(rename.stderr) };
}

function deliveryContext(opts = {}) {
  const env = opts.env || process.env;
  return {
    env,
    paths: paths(env),
    bin: opts.bin || findOrca(env),
    from: opts.from || "a2orca",
    timeoutMs: opts.timeoutMs,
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

  if (!ctx.bin) {
    return {
      ok: false,
      queued: false,
      error: "找不到 orca 命令：先在终端确认 `orca status` 能用，或用 ORCA_CLI_COMMAND 指定路径",
    };
  }

  const resolved = resolveChat({ config, bot, mode });
  // chatMode 记的是「用户意图」（entry = 固定入口会话，new = ⌘Enter 新会话），
  // 不是 resolveChat 返回的取值方式：首次发到入口也要建会话，但它仍属于入口。
  const entry = outbox.createEntry(ctx.paths.outbox, {
    bot,
    subject,
    body,
    from: ctx.from,
    chatMode: mode,
    chatId: resolved.chat || null,
  });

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
    if (opts.notify !== false) notifyFailure(error, { env: ctx.env });
    return { ok: false, queued: true, error, outboxId: entry.id, attempts: run.attempts };
  }

  let chatId = run.sessionId || resolved.chat || null;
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

/** 重发一条 outbox 里的 failed 记录，成功与否都写回同一条。 */
function resendEntry(entry, opts = {}) {
  const ctx = deliveryContext(opts);
  const config = loadConfig({ env: ctx.env });
  const bot = entry.bot || config.targetBot || "主";
  const intent = entry.chatMode === "new" ? "new" : "entry";
  if (!ctx.bin) return { ok: false, error: "找不到 orca 命令", outboxId: entry.id };

  let run;
  try {
    run = attemptDelivery({
      bin: ctx.bin,
      bot,
      chat: entry.chatId || null,
      chatMode: intent,
      subject: entry.subject,
      body: entry.body,
      from: entry.from || ctx.from,
      env: ctx.env,
      timeoutMs: ctx.timeoutMs,
    });
  } catch (e) {
    run = { ok: false, error: compactError(e && e.message), attempts: 1 };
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

  let chatId = run.sessionId || entry.chatId || null;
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

module.exports = { performSend, resendEntry, sendArgv, attemptDelivery, RETRY_DELAY_MS };
