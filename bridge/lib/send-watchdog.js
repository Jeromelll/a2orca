#!/usr/bin/env node
"use strict";

// detached 后台发送看门狗：由 send.spawnBackgroundWorker 拉起，自己再拉起真正的 send-worker。
// 前台只等 detach 成功就返回 accepted；看门狗等到子进程退出/超时：
//   - 正常 exit 0（含重复 spawn / claim_busy skip）→ 什么都不做，绝不误标 failed；
//   - 非 0 / 被信号杀 / 超时，且 outbox 条目仍是 pending → 标 failed + 失败通知 + 脱敏日志；
//   - 子进程已自己标 failed/notified → 看门狗读到非 pending 直接退出，不重复通知/覆盖。
// 看门狗与 worker 的 stderr 都不重定向进 send.log，日志只走 send-log.js 的字段白名单。

const path = require("node:path");
const { spawn } = require("node:child_process");

const { paths } = require("./config");
const { appendSendLog } = require("./send-log");
const { failPendingEntry } = require("./send-recovery");

const DEFAULT_TIMEOUT_MS = 60 * 1000;
const KILL_GRACE_MS = 500;

function parseWatchdogArgs(argv = [], env = process.env) {
  const args = Array.isArray(argv) ? argv : [];
  const entryId = String(args[0] != null ? args[0] : env.A2ORCA_WATCHDOG_ENTRY_ID || "").trim();
  const rawWorker =
    args[1] != null
      ? args[1]
      : env.A2ORCA_WATCHDOG_WORKER || env.A2ORCA_SEND_WORKER || path.join(__dirname, "send-worker.js");
  const workerScript = path.resolve(String(rawWorker || ""));
  const rawTimeout = args[2] != null ? args[2] : env.A2ORCA_WATCHDOG_TIMEOUT_MS;
  const num = Number(rawTimeout);
  const timeoutMs = Number.isFinite(num) && num > 0 ? Math.floor(num) : DEFAULT_TIMEOUT_MS;
  return { entryId, workerScript, timeoutMs };
}

function runWatchdog(entryId, workerScript, timeoutMs, env = process.env) {
  return new Promise((resolve) => {
    const id = String(entryId == null ? "" : entryId).trim();
    appendSendLog(env, { event: "watchdog_start", outboxId: id, timeoutMs });
    if (!id) {
      resolve({ ok: false, error: "缺少 outbox id" });
      return;
    }
    const p = paths(env);
    let child;
    try {
      child = spawn(process.execPath, [workerScript, id], {
        stdio: ["ignore", "ignore", "ignore"],
        env,
        cwd: p.home,
      });
    } catch (e) {
      const userError = "后台发送进程启动失败，已标记失败，可 a2orca retry 重发";
      failPendingEntry({
        env,
        entryId: id,
        userError,
        logError: (e && (e.message || e.code)) || "spawn error",
        errorCode: "watchdog_spawn_error",
        event: "watchdog_failed_pending",
        notify: true,
        extra: { timedOut: false },
      });
      resolve({ ok: false, error: userError });
      return;
    }

    let finalized = false;
    let timedOut = false;
    let spawnError = null;
    let killTimer = null;
    const childPid = child && Number.isInteger(child.pid) && child.pid > 0 ? child.pid : null;

    const timeoutTimer = setTimeout(() => {
      timedOut = true;
      appendSendLog(env, {
        event: "watchdog_timeout",
        outboxId: id,
        timeoutMs,
        childPid,
        timedOut: true,
      });
      try {
        if (child && typeof child.kill === "function") child.kill("SIGTERM");
      } catch {
        /* ignore */
      }
      killTimer = setTimeout(() => {
        try {
          if (child && typeof child.kill === "function") child.kill("SIGKILL");
        } catch {
          /* ignore */
        }
      }, KILL_GRACE_MS);
    }, timeoutMs);

    const clearTimers = () => {
      clearTimeout(timeoutTimer);
      if (killTimer) clearTimeout(killTimer);
    };

    const finalize = ({ code = null, signal = null, error = null } = {}) => {
      if (finalized) return;
      finalized = true;
      clearTimers();
      if (error) spawnError = error;
      const abnormal = Boolean(timedOut || spawnError || signal || code !== 0);
      if (!abnormal) {
        appendSendLog(env, {
          event: "watchdog_child_exit",
          outboxId: id,
          exitCode: typeof code === "number" ? code : null,
          signal: signal || null,
          timedOut: false,
          childPid,
        });
        resolve({ ok: true, exitCode: code });
        return;
      }
      if (spawnError && !timedOut && !signal) {
        const userError = "后台发送进程启动失败，已标记失败，可 a2orca retry 重发";
        const res = failPendingEntry({
          env,
          entryId: id,
          userError,
          logError: (spawnError && (spawnError.message || spawnError.code)) || "spawn error",
          errorCode: "watchdog_spawn_error",
          event: "watchdog_failed_pending",
          notify: true,
          deadOwnerPid: childPid,
          extra: { timedOut: false, signal: null, childPid },
        });
        appendSendLog(env, {
          event: "watchdog_child_exit",
          outboxId: id,
          signal: null,
          timedOut: false,
          childPid,
        });
        resolve({ ok: false, changed: Boolean(res && res.changed), error: userError });
        return;
      }
      appendSendLog(env, {
        event: "watchdog_child_exit",
        outboxId: id,
        exitCode: typeof code === "number" ? code : null,
        signal: signal || null,
        timedOut: Boolean(timedOut),
        childPid,
      });
      let userError;
      let errorCode;
      if (timedOut) {
        userError = `后台发送超时（>${timeoutMs}ms），已标记失败，可 a2orca retry 重发`;
        errorCode = "watchdog_timeout";
      } else if (signal) {
        userError = `后台发送进程被信号终止（${signal}），已标记失败，可 a2orca retry 重发`;
        errorCode = "watchdog_signal";
      } else {
        userError = `后台发送进程异常退出（exit ${code}），已标记失败，可 a2orca retry 重发`;
        errorCode = "watchdog_child_exit";
      }
      const res = failPendingEntry({
        env,
        entryId: id,
        userError,
        logError: userError,
        errorCode,
        event: "watchdog_failed_pending",
        notify: true,
        deadOwnerPid: childPid,
        extra: {
          exitCode: typeof code === "number" ? code : null,
          signal: signal || null,
          timedOut: Boolean(timedOut),
          childPid,
        },
      });
      appendSendLog(env, {
        event: "watchdog_done",
        outboxId: id,
        ok: Boolean(res && res.changed),
        status: res && res.status ? res.status : null,
        exitCode: typeof code === "number" ? code : null,
        signal: signal || null,
        timedOut: Boolean(timedOut),
        childPid,
      });
      resolve({ ok: true, changed: Boolean(res && res.changed), exitCode: code, signal, timedOut });
    };

    if (child && typeof child.on === "function") {
      child.on("error", (err) => {
        finalize({ code: null, signal: null, error: err });
      });
      child.on("close", (code, signal) => {
        finalize({ code, signal: signal || null });
      });
    } else {
      finalize({ code: 1, signal: null, error: new Error("spawn 未返回子进程") });
    }
  });
}

function main(argv = [], env = process.env) {
  const { entryId, workerScript, timeoutMs } = parseWatchdogArgs(argv, env);
  if (!entryId) return 2;
  runWatchdog(entryId, workerScript, timeoutMs, env).then(
    () => {},
    (e) => {
      try {
        failPendingEntry({
          env,
          entryId,
          userError: "后台发送看门狗异常，已标记失败，可 a2orca retry 重发",
          logError: (e && (e.message || e)) || "watchdog error",
          errorCode: "watchdog_child_exit",
          event: "watchdog_failed_pending",
          notify: true,
        });
      } catch {
        /* ignore */
      }
    }
  );
  return 0;
}

if (require.main === module) {
  // 异步流程由子进程/定时器维持事件循环；这里不立刻退出。
  try {
    const code = main(process.argv.slice(2), process.env);
    if (code) process.exitCode = code;
  } catch (e) {
    try {
      const parsed = parseWatchdogArgs(process.argv.slice(2), process.env);
      if (parsed.entryId) {
        failPendingEntry({
          env: process.env,
          entryId: parsed.entryId,
          userError: "后台发送看门狗异常，已标记失败，可 a2orca retry 重发",
          logError: (e && (e.message || e)) || "watchdog error",
          errorCode: "watchdog_child_exit",
          event: "watchdog_failed_pending",
          notify: true,
        });
      }
    } catch {
      /* ignore */
    }
    process.exitCode = 1;
  }
}

module.exports = { parseWatchdogArgs, runWatchdog, main, DEFAULT_TIMEOUT_MS };
