#!/usr/bin/env node
"use strict";

// detached 后台发送看门狗：由 send.spawnBackgroundWorker 拉起，自己再拉起真正的 send-worker。
// 前台只等 detach 成功就返回 accepted；看门狗等到子进程退出/超时：
//   - 正常 exit 0（含重复 spawn / claim_busy skip）→ 什么都不做，绝不误标 failed；
//   - 非 0 / 被信号杀 / 超时，且 outbox 条目仍是 pending → 标 failed + 失败通知 + 脱敏日志；
//   - 子进程已自己标 failed/notified → 看门狗读到非 pending 直接退出，不重复通知/覆盖。
// worker 以独立进程组（detached）拉起：超时/异常退出时按进程组 (-child.pid) 清理 worker 及其
// 子进程（orca / rename 等），确认整个进程组退出后才允许 failPendingEntry，避免孤儿进程在
// outbox 已标 failed 后继续投递、retry 又二次发送。
// 看门狗与 worker 的 stderr 都不重定向进 send.log，日志只走 send-log.js 的字段白名单。

const fs = require("node:fs");
const path = require("node:path");
const { spawn } = require("node:child_process");

const { paths } = require("./config");
const outbox = require("./outbox");
const { appendSendLog } = require("./send-log");
const { failPendingEntry } = require("./send-recovery");

const DEFAULT_TIMEOUT_MS = 90 * 1000;
const KILL_GRACE_MS = 500;
const GROUP_EXIT_WAIT_MS = 5000;
const GROUP_POLL_MS = 25;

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

function processGroupAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try {
    process.kill(-pid, 0);
    return true;
  } catch (e) {
    return Boolean(e && e.code === "EPERM");
  }
}

function killProcessGroup(pid, signal) {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try {
    process.kill(-pid, signal);
    return true;
  } catch (e) {
    if (e && e.code === "ESRCH") return false;
    // 权限异常时退回只杀组长进程，确保至少 worker 本身会被终止。
    try {
      process.kill(pid, signal);
      return true;
    } catch {
      return false;
    }
  }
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
        // 独立进程组：pgid == child.pid，超时/异常时用 kill(-pid) 连同 orca 子进程一起清理。
        detached: true,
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
    let groupPollTimer = null;
    let timeoutTimer = null;
    let pendingExit = null;
    let failing = false;
    const childPid = child && Number.isInteger(child.pid) && child.pid > 0 ? child.pid : null;

    const clearTimers = () => {
      clearTimeout(timeoutTimer);
      if (killTimer) clearTimeout(killTimer);
      if (groupPollTimer) clearTimeout(groupPollTimer);
    };

    const finish = (result) => {
      if (finalized) return;
      finalized = true;
      clearTimers();
      resolve(result);
    };

    const failAfterGroupGone = (exit) => {
      if (failing || finalized) return;
      failing = true;
      clearTimeout(timeoutTimer);
      const { code, signal, error } = exit;
      const done = () => {
        if (finalized) return;
        if (error) {
          const userError = "后台发送进程启动失败，已标记失败，可 a2orca retry 重发";
          const res = failPendingEntry({
            env,
            entryId: id,
            userError,
            logError: (error && (error.message || error.code)) || "spawn error",
            errorCode: "watchdog_spawn_error",
            event: "watchdog_failed_pending",
            notify: true,
            deadOwnerPid: childPid,
            extra: { timedOut: false, signal: null, childPid },
          });
          finish({ ok: false, changed: Boolean(res && res.changed), error: userError });
          return;
        }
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
        finish({
          ok: true,
          changed: Boolean(res && res.changed),
          exitCode: code,
          signal,
          timedOut,
        });
      };

      if (!childPid || !processGroupAlive(childPid)) {
        done();
        return;
      }
      // 非超时的异常退出（例如 worker 崩溃但留下子进程）直接 SIGKILL 残留组；
      // 超时路径按 SIGTERM → 宽限 → SIGKILL 的既有节奏，由 killTimer 发 SIGKILL。
      if (!timedOut) killProcessGroup(childPid, "SIGKILL");
      const startedAt = Date.now();
      const poll = () => {
        if (finalized) return;
        if (!processGroupAlive(childPid)) {
          appendSendLog(env, {
            event: "watchdog_group_exited",
            outboxId: id,
            childPid,
            timedOut: Boolean(timedOut),
          });
          done();
          return;
        }
        if (Date.now() - startedAt >= GROUP_EXIT_WAIT_MS) {
          appendSendLog(env, {
            event: "watchdog_group_kill_timeout",
            outboxId: id,
            childPid,
            timedOut: Boolean(timedOut),
          });
          done();
          return;
        }
        groupPollTimer = setTimeout(poll, GROUP_POLL_MS);
      };
      poll();
    };

    const finalize = (exit) => {
      if (finalized || failing) return;
      if (!pendingExit) pendingExit = exit;
      const { code = null, signal = null, error = null } = pendingExit;
      if (error) spawnError = error;
      const abnormal = Boolean(timedOut || spawnError || signal || code !== 0);
      if (!abnormal) {
        appendSendLog(env, {
          event: "watchdog_child_exit",
          outboxId: id,
          exitCode: typeof code === "number" ? code : null,
          signal: null,
          timedOut: false,
          childPid,
        });
        // exit 0 也核对最终状态：自定义 worker 直接 exit 0 却把条目留在 pending 时兜底标 failed；
        // 真正的 claim_busy skip 会看到 claim 锁仍被另一个 worker 持有，不得误标。
        let latest = null;
        try {
          latest = outbox.readEntry(p.outbox, id);
        } catch {
          latest = null;
        }
        if (latest && latest.status === "pending") {
          const claimLock = path.join(p.home, "locks", `outbox-${id}.lock`);
          if (!fs.existsSync(claimLock)) {
            const userError = "后台发送进程正常退出但条目仍是 pending，已标记失败，可 a2orca retry 重发";
            const res = failPendingEntry({
              env,
              entryId: id,
              userError,
              logError: "worker exited 0 with pending entry",
              errorCode: "watchdog_child_exit",
              event: "watchdog_failed_pending",
              notify: true,
              deadOwnerPid: childPid,
              extra: { exitCode: 0, signal: null, timedOut: false, childPid },
            });
            appendSendLog(env, {
              event: "watchdog_done",
              outboxId: id,
              ok: Boolean(res && res.changed),
              status: res && res.status ? res.status : null,
              exitCode: 0,
              signal: null,
              timedOut: false,
              childPid,
            });
            finish({ ok: true, changed: Boolean(res && res.changed), exitCode: 0 });
            return;
          }
        }
        finish({ ok: true, exitCode: code });
        return;
      }
      if (error && !timedOut && !signal) {
        appendSendLog(env, {
          event: "watchdog_child_exit",
          outboxId: id,
          signal: null,
          timedOut: false,
          childPid,
        });
      } else {
        appendSendLog(env, {
          event: "watchdog_child_exit",
          outboxId: id,
          exitCode: typeof code === "number" ? code : null,
          signal: signal || null,
          timedOut: Boolean(timedOut),
          childPid,
        });
      }
      failAfterGroupGone(pendingExit);
    };

    timeoutTimer = setTimeout(() => {
      timedOut = true;
      appendSendLog(env, {
        event: "watchdog_timeout",
        outboxId: id,
        timeoutMs,
        childPid,
        timedOut: true,
      });
      killProcessGroup(childPid, "SIGTERM");
      killTimer = setTimeout(() => {
        killProcessGroup(childPid, "SIGKILL");
      }, KILL_GRACE_MS);
    }, timeoutMs);

    if (child && typeof child.on === "function") {
      child.on("error", (err) => {
        if (pendingExit) return;
        finalize({ code: null, signal: null, error: err });
      });
      child.on("close", (code, signal) => {
        if (pendingExit) return;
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

module.exports = {
  parseWatchdogArgs,
  runWatchdog,
  main,
  DEFAULT_TIMEOUT_MS,
  KILL_GRACE_MS,
};
