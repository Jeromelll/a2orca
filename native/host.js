#!/usr/bin/env node
"use strict";

// Chrome 原生消息宿主：一次请求、一条回复，然后退出。
// 请求处理放在 handleRequest 里，测试可注入假的 performSend / getBotNames。

const fs = require("fs");
const os = require("os");
const path = require("path");

const { composeBody, buildSubject } = require("../bridge/lib/compose");
const { loadConfig, paths } = require("../bridge/lib/config");
const { performSend } = require("../bridge/lib/send");
const { getBotNames } = require("../bridge/lib/bots");
const { findOrca } = require("../bridge/lib/orca");

const SLEEP_BUF = new Int32Array(new SharedArrayBuffer(4));
function sleepMs(ms) {
  Atomics.wait(SLEEP_BUF, 0, 0, ms);
}

// stdin 是管道时可能处在非阻塞模式，readSync 会抛 EAGAIN；
// 这时不能当成“没有请求”，要等数据到达。
function readSome(fd, buf, off, len) {
  for (let i = 0; i < 3000; i++) {
    try {
      return fs.readSync(fd, buf, off, len, null);
    } catch (e) {
      if (e && e.code === "EAGAIN") {
        sleepMs(10);
        continue;
      }
      throw e;
    }
  }
  return 0;
}

function readExact(fd, n) {
  const buf = Buffer.alloc(n);
  let off = 0;
  while (off < n) {
    const read = readSome(fd, buf, off, n - off);
    if (read <= 0) return off > 0 ? buf.subarray(0, off) : null;
    off += read;
  }
  return buf;
}

// Chrome 用 sendNativeMessage 发一条消息后不会关 stdin，读到 EOF 会永远卡住，
// 所以按 4 字节长度头精确读一帧就返回。
function readRequest() {
  let head, body, len;
  try {
    head = readExact(0, 4);
    if (!head || head.length < 4) return null;
    len = head.readUInt32LE(0);
    if (len === 0) return null;
    body = readExact(0, len);
    if (!body || body.length < len) return null;
  } catch {
    return null;
  }
  try {
    return JSON.parse(body.subarray(0, len).toString("utf8"));
  } catch {
    return null;
  }
}

function reply(obj) {
  const body = Buffer.from(JSON.stringify(obj), "utf8");
  const head = Buffer.alloc(4);
  head.writeUInt32LE(body.length, 0);
  fs.writeSync(1, Buffer.concat([head, body]));
}

function handleRequest(request, deps) {
  const req = request || {};
  // v0.1.2 的 background.js 只发 {subject, body, bot}，没有 type。缺 type 但带 subject
  // 的一律按旧 ask 兼容：原样用它的 subject/body 投递，不套新正文模板；其余未知 type 仍拒绝。
  const legacyAsk = req.type == null && Object.prototype.hasOwnProperty.call(req, "subject");
  const type = legacyAsk ? "ask" : req.type;

  if (type === "bots") {
    const options = typeof deps.botOptions === "function" ? deps.botOptions() : {};
    const found = deps.getBotNames(options) || { ok: false, error: "取不到 bot 列表" };
    if (!found.ok) return { ok: false, error: found.error || "取不到 bot 列表" };
    return {
      ok: true,
      bots: found.bots || [],
      cached: found.source === "cache" || found.source === "dir",
      stale: Boolean(found.stale),
    };
  }

  if (type === "ask") {
    const mode = req.mode === "new" ? "new" : "entry";
    const bot = String(req.bot || "主").trim() || "主";
    const hasRawFields =
      req.text !== undefined ||
      req.title !== undefined ||
      (Array.isArray(req.files) && req.files.length > 0);

    let subject;
    let body;
    if (hasRawFields && !legacyAsk) {
      const prefix = mode === "new" ? "[新会话]" : "[入口]";
      subject = deps.buildSubject({ title: req.title, text: req.text, files: req.files }, prefix);
      body = deps.composeBody({
        title: req.title,
        url: req.url,
        sourceApp: req.sourceApp,
        text: req.text,
        files: req.files,
        instruction: req.instruction,
        defaultInstruction: deps.defaultInstruction,
      });
    } else {
      // v0.1.2 客户端只发拼好的 subject/body（没有 type），原样转发。
      subject = String(req.subject || "").trim() || "未命名";
      body = String(req.body || "");
    }

    const result = deps.performSend({
      bot,
      mode,
      subject,
      body,
      from: req.from || "ext:orca-select",
      notify: false,
    });

    if (!result || !result.ok) return result || { ok: false, error: "没送出去" };
    // 兼容旧扩展（只看 ok/queued/messageId），同时把后台 accepted 的归一化字段原样带回去。
    return {
      ok: true,
      queued: Boolean(result.queued),
      messageId: result.messageId || null,
      accepted: Boolean(result.accepted),
      background: Boolean(result.background),
      status: result.status || (result.queued ? "pending" : "sent"),
      outboxId: result.outboxId == null ? null : result.outboxId,
    };
  }

  return { ok: false, error: `未知请求类型：${req.type}` };
}

function realDeps() {
  let defaultInstruction;
  try {
    defaultInstruction = loadConfig().defaultInstruction;
  } catch {
    defaultInstruction = undefined;
  }
  return {
    performSend: (opts) => performSend(opts),
    getBotNames: (opts) => getBotNames(opts),
    botOptions: () => ({
      bin: findOrca(),
      cachePath: paths().botsCache,
      botsDir: path.join(os.homedir(), ".orca", "bots"),
    }),
    composeBody,
    buildSubject,
    defaultInstruction,
  };
}

if (require.main === module) {
  const req = readRequest();
  if (!req) {
    reply({ ok: false, error: "请求为空" });
    process.exit(0);
  }
  let response;
  try {
    response = handleRequest(req, realDeps());
  } catch (e) {
    response = { ok: false, error: String((e && e.message) || e) };
  }
  reply(response);
  process.exit(0);
}

module.exports = { handleRequest, readRequest, reply };
