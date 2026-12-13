#!/usr/bin/env node
"use strict";

const { spawnSync } = require("child_process");
const fs = require("fs");
const os = require("os");
const path = require("path");

const HOME = os.homedir();
const BIN_DIRS = [
  "/opt/homebrew/bin",
  "/usr/local/bin",
  path.join(HOME, ".local/bin"),
  "/usr/bin",
  "/bin",
];
const PATH = BIN_DIRS.join(":") + ":/usr/sbin:/sbin";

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

function findOrca() {
  const candidates = [process.env.ORCA_CLI_COMMAND].filter(Boolean);
  for (const dir of BIN_DIRS) candidates.push(path.join(dir, "orca"));
  for (const c of candidates) {
    try {
      fs.accessSync(c, fs.constants.X_OK);
      return c;
    } catch {
      /* keep looking */
    }
  }
  return null;
}

function parseJsonLoose(text) {
  const t = (text || "").trim();
  if (!t) return null;
  try {
    return JSON.parse(t);
  } catch {
    /* try concatenated objects */
  }
  const parts = t.split(/\n(?=\s*\{)/).filter(Boolean);
  for (let i = parts.length - 1; i >= 0; i--) {
    try {
      return JSON.parse(parts[i]);
    } catch {
      /* keep going */
    }
  }
  return null;
}

const req = readRequest();
if (!req) {
  reply({ ok: false, error: "请求为空" });
  process.exit(0);
}

const bot = String(req.bot || "主").trim() || "主";
const subject = String(req.subject || "[划词]").slice(0, 100);
const body = String(req.body || "");

const bin = findOrca();
if (!bin) {
  reply({ ok: false, error: "找不到 orca 命令，先在终端确认 `orca status` 能用" });
  process.exit(0);
}

const args = [
  "orchestration",
  "send",
  "--to",
  `bot:${bot}`,
  "--chat",
  "new",
  "--type",
  "question",
  "--subject",
  subject,
  "--body-file",
  "-",
  "--from",
  "ext:orca-select",
  "--json",
  "--full",
];

let run;
try {
  run = spawnSync(bin, args, {
    input: body,
    encoding: "utf8",
    timeout: 60000,
    env: { ...process.env, PATH },
  });
} catch (e) {
  reply({ ok: false, error: String((e && e.message) || e) });
  process.exit(0);
}

const out = (run.stdout || "").trim();
const errText = (run.stderr || "").trim();
const parsed = parseJsonLoose(out);

if (run.error) {
  reply({ ok: false, error: String(run.error.message || run.error) });
  process.exit(0);
}

if (parsed && parsed.ok === false) {
  const e = parsed.error;
  reply({ ok: false, error: (e && (e.message || e.code)) || "Orca 拒绝了这次投递" });
  process.exit(0);
}

if (run.status !== 0) {
  reply({ ok: false, error: errText || out || `orca 退出码 ${run.status}` });
  process.exit(0);
}

const msg = parsed && parsed.result && parsed.result.message;
const messageId = msg && msg.id;
// 新会话标题默认是「<发送方>: <subject>」，改成干净的 subject
const toHandle = (msg && msg.to_handle) || "";
const sessionId = toHandle.startsWith("orca_session_id:") ? toHandle.slice("orca_session_id:".length) : "";
if (sessionId) {
  try {
    spawnSync(bin, ["chat", "rename", "--session", sessionId, "--name", subject, "--json"], {
      encoding: "utf8",
      timeout: 15000,
      env: { ...process.env, PATH },
    });
  } catch {
    /* 标题改不动不影响投递 */
  }
}
reply({ ok: true, title: subject, messageId: messageId || null });
