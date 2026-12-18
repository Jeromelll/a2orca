"use strict";

// 发送队列恢复层：后台 worker 崩溃/超时/启动失败后把仍为 pending 的 outbox 条目标 failed，
// 以及按 STALE_PENDING_MS 清扫机器重启/进程中断留下的陈旧 pending。
// 只依赖 config/outbox/notify/send-log，不依赖 send.js，保证 worker 启动失败时 watchdog 仍能恢复。

const fs = require("node:fs");
const path = require("node:path");

const { paths, acquireDirLock, readDirLockOwner } = require("./config");
const outbox = require("./outbox");
const { notifyFailure } = require("./notify");
const { appendSendLog } = require("./send-log");

// outbox 条目 claim 锁的陈旧阈值：必须大于「路由 6s + 投递 32s + 余量」的最长处理时间（32s 总预算），
// 同时小于 pending 的 3 分钟安全阈值，保证陈旧 pending 被 retry 接管时锁也已可安全回收。
const CLAIM_LOCK_STALE_MS = 2 * 60 * 1000;
// worker 最长处理时间（与看门狗默认 90s 对齐）：无 owner 文件的锁目录超过该时长才允许回收。
const WORKER_MAX_PROCESSING_MS = 90 * 1000;

function outboxClaimLockPath(env, id) {
  return path.join(paths(env).home, "locks", `outbox-${id}.lock`);
}

function claimOutboxEntry(env, id, { waitMs = 0 } = {}) {
  try {
    return acquireDirLock(outboxClaimLockPath(env, id), {
      waitMs,
      staleMs: CLAIM_LOCK_STALE_MS,
    });
  } catch {
    return null;
  }
}

// 子进程已退出但仍留着它自己持有的 claim 锁（被 kill/崩溃）：确认 owner pid 就是死掉的那个后挪走。
// 若 owner 文件缺失（进程刚 mkdir 还没写 owner 就被杀），只有锁目录 mtime 超过 worker 最长处理时长才回收。
function clearDeadOwnerLock(env, id, deadPid, { now = Date.now() } = {}) {
  if (!Number.isInteger(deadPid)) return false;
  const lockPath = outboxClaimLockPath(env, id);
  const owner = readDirLockOwner(lockPath);
  if (owner) {
    if (owner.pid !== deadPid) return false;
  } else {
    let stat;
    try {
      stat = fs.statSync(lockPath);
    } catch {
      return false;
    }
    if (now - stat.mtimeMs <= WORKER_MAX_PROCESSING_MS) return false;
  }
  const trash = `${lockPath}.dead-${process.pid}-${Date.now()}-${Math.random()
    .toString(36)
    .slice(2, 8)}`;
  try {
    fs.renameSync(lockPath, trash);
  } catch {
    return false;
  }
  try {
    fs.rmSync(trash, { recursive: true, force: true });
  } catch {
    /* 清理失败留给下次 */
  }
  return true;
}

/**
 * 把一条仍为 pending 的 outbox 条目标成 failed（可同时通知 + 写脱敏日志）。
 * opts:
 *   userError    写进 outbox / 通知的安全错误摘要（不得含正文）
 *   logError     传给日志脱敏器的原始错误文本（只输出 code/hash）
 *   errorCode    固定安全错误码
 *   requireStale 仅当条目仍超过陈旧阈值时才处理
 *   deadOwnerPid 子进程已死时，允许回收它遗留的 claim 锁
 */
function failPendingEntry({
  env = process.env,
  entryId,
  userError = "没送出去",
  logError = null,
  errorCode = "error",
  event = "entry_failed",
  notify = true,
  now = Date.now(),
  requireStale = false,
  deadOwnerPid = null,
  extra = {},
} = {}) {
  const id = String(entryId == null ? "" : entryId).trim();
  if (!id) return { ok: false, changed: false, reason: "missing_id" };
  const p = paths(env);
  let release = claimOutboxEntry(env, id, { waitMs: 0 });
  if (!release && deadOwnerPid != null && clearDeadOwnerLock(env, id, deadOwnerPid, { now })) {
    release = claimOutboxEntry(env, id, { waitMs: 0 });
  }
  if (!release) {
    appendSendLog(env, {
      event: "recovery_skip",
      outboxId: id,
      reason: "claim_busy",
      errorCode,
    });
    return { ok: true, changed: false, reason: "claim_busy" };
  }
  try {
    const latest = outbox.readEntry(p.outbox, id);
    if (!latest) {
      appendSendLog(env, {
        event: "recovery_skip",
        outboxId: id,
        reason: "missing",
        errorCode,
      });
      return { ok: false, changed: false, reason: "missing" };
    }
    if (latest.status !== "pending") {
      return {
        ok: true,
        changed: false,
        reason: `status_${latest.status}`,
        status: latest.status,
      };
    }
    if (requireStale && !outbox.isStalePending(latest, { now })) {
      return { ok: true, changed: false, reason: "not_stale", status: latest.status };
    }
    const updated = outbox.updateEntry(p.outbox, id, {
      status: "failed",
      error: userError,
      attempts: Number(latest.attempts || 0),
      // 保留「崩溃前尚未路由的 pending」身份，retry 时可按新请求补跑路由/@ 覆盖。
      interrupted: true,
    });
    if (notify) {
      try {
        notifyFailure(userError, { env });
      } catch {
        /* 通知失败不影响 failed 落盘 */
      }
    }
    appendSendLog(env, {
      event,
      outboxId: id,
      ok: false,
      status: "failed",
      attempts: Number(latest.attempts || 0),
      error: logError != null ? logError : userError,
      errorCode,
      ...extra,
    });
    return { ok: true, changed: true, status: "failed", entry: updated };
  } finally {
    release();
  }
}

// 清扫超过 STALE_PENDING_MS 的陈旧 pending：标 failed + 通知，让队列立即可见并可 retry。
// 正在被别的进程 claim（锁未过期）的条目不抢跑。
function sweepStalePending(env = process.env, { now = Date.now(), notify = true, excludeId = null } = {}) {
  const p = paths(env);
  let entries = [];
  try {
    entries = outbox.listEntries(p.outbox);
  } catch {
    entries = [];
  }
  const swept = [];
  for (const entry of entries) {
    if (!entry || !entry.id || entry.id === excludeId) continue;
    if (!outbox.isStalePending(entry, { now })) continue;
    const res = failPendingEntry({
      env,
      entryId: entry.id,
      userError: "后台发送中断（陈旧 pending），已标记失败，可 a2orca retry 重发",
      logError: "stale_pending",
      errorCode: "stale_pending",
      event: "stale_pending_failed",
      notify,
      now,
      requireStale: true,
    });
    if (res && res.changed) swept.push(entry.id);
  }
  return swept;
}

module.exports = {
  CLAIM_LOCK_STALE_MS,
  WORKER_MAX_PROCESSING_MS,
  outboxClaimLockPath,
  claimOutboxEntry,
  failPendingEntry,
  sweepStalePending,
};
