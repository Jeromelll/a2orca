#!/usr/bin/env node
"use strict";

// detached 后台发送 worker：由 send-watchdog.js 拉起（看门狗再由 send.performSend 在落 pending 后 detach）。
// 负责自动路由 + 投递 + outbox 收口；所有诊断只走 send-log.js 脱敏白名单，
// 原始 stderr/stdout 不再重定向进 send.log。

const crypto = require("node:crypto");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawnSync } = require("node:child_process");

const FATAL_USER_ERROR = "后台发送启动失败，已标记失败，可 a2orca retry 重发";

function hashText(text) {
  return crypto.createHash("sha256").update(String(text || "")).digest("hex").slice(0, 16);
}

function resolveOutbox(env) {
  const home = env.A2ORCA_HOME
    ? path.resolve(String(env.A2ORCA_HOME))
    : path.join(env.HOME || os.homedir(), "Library", "Application Support", "a2orca");
  return {
    home,
    outbox: path.join(home, "outbox"),
    logFile: path.join(home, "logs", "send.log"),
  };
}

function writeEntryAtomic(file, entry) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const tmp = `${file}.${process.pid}.${Date.now()}.tmp`;
  fs.writeFileSync(tmp, `${JSON.stringify(entry, null, 2)}\n`, { mode: 0o600 });
  fs.renameSync(tmp, file);
}

// 最内层兜底：即使 ./send 与 ./send-recovery 都加载失败（例如启动期 JS 异常/文件缺失），
// 仍用 Node 内置模块把已落盘的 pending 标 failed + 弹一次失败通知 + 写脱敏日志。
function inlineFatal(entryId, rawError, env) {
  const id = String(entryId == null ? "" : entryId).trim();
  if (!id || id.includes("/") || id.includes("\\") || id.includes("..")) return false;
  let changed = false;
  let outbox = null;
  try {
    outbox = resolveOutbox(env);
    const file = path.join(outbox.outbox, `${id}.json`);
    const current = JSON.parse(fs.readFileSync(file, "utf8"));
    if (current && current.id === id && current.status === "pending") {
      const next = {
        ...current,
        status: "failed",
        error: FATAL_USER_ERROR,
        attempts: Number(current.attempts || 0),
        interrupted: true,
        updatedAt: new Date().toISOString(),
        id,
      };
      writeEntryAtomic(file, next);
      changed = true;
    }
  } catch {
    /* 条目不存在/读不了就不改 */
  }
  if (changed) {
    try {
      const script = `display notification "${FATAL_USER_ERROR}" with title "Orca 没送出去"`;
      spawnSync("osascript", ["-e", script], {
        env,
        timeout: 5000,
        stdio: ["ignore", "ignore", "ignore"],
      });
    } catch {
      /* 通知失败不影响 failed 落盘 */
    }
  }
  try {
    if (!outbox) outbox = resolveOutbox(env);
    fs.mkdirSync(path.dirname(outbox.logFile), { recursive: true });
    const record = {
      ts: new Date().toISOString(),
      pid: process.pid,
      event: "worker_fatal",
      outboxId: /^[A-Za-z0-9._-]{1,120}$/.test(id) ? id : hashText(id),
      ok: false,
      status: changed ? "failed" : null,
      error: "worker_fatal",
      errorCode: "worker_fatal",
      errorHash: hashText(rawError),
    };
    fs.appendFileSync(outbox.logFile, `${JSON.stringify(record)}\n`, { mode: 0o600 });
  } catch {
    /* 日志失败不影响恢复 */
  }
  return changed;
}

function handleFatal(entryId, error, env = process.env) {
  const id = String(entryId == null ? "" : entryId).trim();
  const rawError = (error && (error.stack || error.message || error)) || "worker fatal";
  if (!id) return false;
  try {
    const { failPendingEntry } = require("./send-recovery");
    const res = failPendingEntry({
      env,
      entryId: id,
      userError: FATAL_USER_ERROR,
      logError: rawError,
      errorCode: "worker_fatal",
      event: "worker_fatal",
      notify: true,
    });
    return Boolean(res && res.changed);
  } catch {
    return inlineFatal(id, rawError, env);
  }
}

function main(argv = [], env = process.env) {
  const entryId = String((argv && argv[0]) || "").trim();
  if (!entryId) return 2;
  try {
    const { runWorkerEntry } = require("./send");
    const result = runWorkerEntry(entryId, { env });
    return result && result.ok ? 0 : 1;
  } catch (e) {
    handleFatal(entryId, e, env);
    return 1;
  }
}

if (require.main === module) {
  const entryId = String((process.argv[2] || "")).trim();
  let code = 1;
  try {
    code = main(process.argv.slice(2), process.env);
  } catch (e) {
    try {
      handleFatal(entryId, e, process.env);
    } catch {
      /* ignore */
    }
    code = 1;
  }
  process.exitCode = code;
}

module.exports = { main, handleFatal, inlineFatal };
