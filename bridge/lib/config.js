"use strict";

const crypto = require("node:crypto");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

const { DEFAULT_INSTRUCTION } = require("./compose");
const { trimBotName } = require("./default-bot");

// 默认不写死任何 Bot 名；运行时按当前 Bot 列表动态解析（见 default-bot.js）。
const DEFAULT_TARGET_BOT = "";

// A2ORCA_HOME 让测试和临时运行落到别处；正常运行时是 ~/Library/Application Support/a2orca。
function paths(env = process.env) {
  const home = env.A2ORCA_HOME
    ? path.resolve(env.A2ORCA_HOME)
    : path.join(env.HOME || os.homedir(), "Library", "Application Support", "a2orca");
  return {
    home,
    config: path.join(home, "config.json"),
    outbox: path.join(home, "outbox"),
    botsCache: path.join(home, "bots.json"),
    screenshots: path.join(home, "screenshots"),
    logs: path.join(home, "logs"),
    topics: env.A2ORCA_TOPICS_PATH
      ? path.resolve(String(env.A2ORCA_TOPICS_PATH))
      : path.join(home, "topics.json"),
  };
}

function defaults() {
  return {
    targetBot: DEFAULT_TARGET_BOT,
    entryChats: {},
    defaultInstruction: DEFAULT_INSTRUCTION,
    routerModels: [],
  };
}

function fillDefaults(raw) {
  const cfg = { ...raw };
  if (!cfg.targetBot || typeof cfg.targetBot !== "string") cfg.targetBot = DEFAULT_TARGET_BOT;
  if (!cfg.entryChats || typeof cfg.entryChats !== "object" || Array.isArray(cfg.entryChats)) {
    cfg.entryChats = {};
  }
  if (!cfg.defaultInstruction || typeof cfg.defaultInstruction !== "string") {
    cfg.defaultInstruction = DEFAULT_INSTRUCTION;
  }
  if (cfg.routerModels == null) {
    cfg.routerModels = [];
  } else if (!Array.isArray(cfg.routerModels) && typeof cfg.routerModels !== "string") {
    cfg.routerModels = [];
  }
  return cfg;
}

function readJson(file) {
  const text = fs.readFileSync(file, "utf8");
  try {
    return JSON.parse(text);
  } catch (e) {
    throw new Error(`${file} 不是合法 JSON：${e.message}`);
  }
}

function writeFileAtomic(file, body, mode) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const tmp = `${file}.${process.pid}.${Date.now()}.tmp`;
  fs.writeFileSync(tmp, body, { mode });
  try {
    fs.chmodSync(tmp, mode);
  } catch {
    /* 文件系统不支持时忽略 */
  }
  fs.renameSync(tmp, file);
  try {
    fs.chmodSync(file, mode);
  } catch {
    /* 同上 */
  }
}

// macOS 没有 flock；mkdir 是原子的，拿它当锁。锁里只做「读、改、写」这类短动作。
const LOCK_WAIT_MS = 20000;
const LOCK_STALE_MS = 120000;
const SLEEP_BUFFER = new Int32Array(new SharedArrayBuffer(4));

function sleepSync(ms) {
  Atomics.wait(SLEEP_BUFFER, 0, 0, ms);
}

const LOCK_OWNER_FILE = "owner";
const TAKEOVER_STALE_MS = 5000;

function readDirLockOwner(lockPath) {
  try {
    const raw = fs.readFileSync(path.join(String(lockPath), LOCK_OWNER_FILE), "utf8");
    const parsed = JSON.parse(raw);
    if (
      parsed &&
      typeof parsed === "object" &&
      typeof parsed.token === "string" &&
      parsed.token &&
      Number.isInteger(parsed.pid)
    ) {
      return { token: parsed.token, pid: parsed.pid };
    }
  } catch {
    /* 锁不存在或旧格式没有 owner 文件 */
  }
  return null;
}

// 陈旧锁接管需要串行化：否则两个进程都看到旧锁过期，B 挪走旧锁并建好新锁后，
// A 仍可能把 B 的新锁当旧锁挪走，导致互斥失效。用一个短命的 `<lock>.takeover` 目录
// 保护「复查 mtime → rename 旧锁」临界区；takeover 自身带 owner token，只有持有者能释放。
function tryTakeoverStaleLock(dir, staleMs, now = Date.now()) {
  const breaker = `${dir}.takeover`;
  const token = `${process.pid}-${now}-${crypto.randomBytes(6).toString("hex")}`;
  let created = false;
  try {
    fs.mkdirSync(breaker);
    created = true;
    fs.writeFileSync(
      path.join(breaker, LOCK_OWNER_FILE),
      JSON.stringify({ token, pid: process.pid }),
      { mode: 0o600 }
    );
  } catch (e) {
    if (created) {
      try {
        fs.rmSync(breaker, { recursive: true, force: true });
      } catch {
        /* ignore */
      }
      return false;
    }
    if (e && e.code === "EEXIST") {
      // 另一个进程正在接管：不并发 rename。只有 takeover 目录自身明显过期（持有者崩溃）才清理。
      try {
        if (now - fs.statSync(breaker).mtimeMs > TAKEOVER_STALE_MS) {
          const trash = `${breaker}.stale-${process.pid}-${now}-${Math.random()
            .toString(36)
            .slice(2, 8)}`;
          try {
            fs.renameSync(breaker, trash);
            try {
              fs.rmSync(trash, { recursive: true, force: true });
            } catch {
              /* 清理失败留给下次 */
            }
          } catch {
            /* 别的进程已清理或刚释放 */
          }
        }
      } catch {
        /* breaker 已消失 */
      }
    }
    return false;
  }
  try {
    let stat = null;
    try {
      stat = fs.statSync(dir);
    } catch (err) {
      // 锁刚被释放：可以立刻重试抢锁。
      return Boolean(err && err.code === "ENOENT");
    }
    if (now - stat.mtimeMs <= staleMs) return false;
    const trash = `${dir}.stale-${process.pid}-${now}-${Math.random()
      .toString(36)
      .slice(2, 8)}`;
    try {
      fs.renameSync(dir, trash);
      try {
        fs.rmSync(trash, { recursive: true, force: true });
      } catch {
        /* 清理失败留给下次 */
      }
      return true;
    } catch (err) {
      return Boolean(err && err.code === "ENOENT");
    }
  } finally {
    // 只释放自己仍持有的 takeover 目录；若曾被过期接管不能误删新持有者。
    const owner = readDirLockOwner(breaker);
    if (owner && owner.token === token) {
      try {
        fs.rmSync(breaker, { recursive: true, force: true });
      } catch {
        /* ignore */
      }
    }
  }
}

function acquireDirLock(lockPath, { waitMs = LOCK_WAIT_MS, staleMs = LOCK_STALE_MS } = {}) {
  const dir = String(lockPath);
  fs.mkdirSync(path.dirname(dir), { recursive: true });
  const start = Date.now();
  const deadline = start + Math.max(0, Number(waitMs) || 0);
  for (;;) {
    // 接管临界区内不创建新锁：避免陈旧锁原持有者恰好 release 后，新锁被接管者误 rename 走。
    let breakerFresh = false;
    try {
      const breakerStat = fs.statSync(`${dir}.takeover`);
      breakerFresh = Date.now() - breakerStat.mtimeMs <= TAKEOVER_STALE_MS;
    } catch {
      /* 没有 takeover 目录 */
    }
    if (breakerFresh) {
      const now = Date.now();
      if (now >= deadline) throw new Error(`等锁超时：${dir}`);
      sleepSync(Math.max(1, Math.min(15, deadline - now)));
      continue;
    }
    let acquired = false;
    try {
      fs.mkdirSync(dir);
      acquired = true;
    } catch (e) {
      if (!e || e.code !== "EEXIST") throw e;
    }
    if (acquired) {
      const token = `${process.pid}-${Date.now()}-${crypto.randomBytes(6).toString("hex")}`;
      try {
        fs.writeFileSync(
          path.join(dir, LOCK_OWNER_FILE),
          JSON.stringify({ token, pid: process.pid }),
          { mode: 0o600 }
        );
      } catch (e) {
        try {
          fs.rmSync(dir, { recursive: true, force: true });
        } catch {
          /* ignore */
        }
        throw e;
      }
      let released = false;
      return function release() {
        if (released) return;
        released = true;
        // 只释放自己仍持有的锁；被陈旧接管后原进程的 release 不能删掉新持有者的锁。
        const owner = readDirLockOwner(dir);
        if (!owner || owner.token !== token) return;
        try {
          fs.rmSync(dir, { recursive: true, force: true });
        } catch {
          /* 锁目录已被清理 */
        }
      };
    }

    // EEXIST：只有成功挪走陈旧锁（或确认锁刚被释放）才立即重试；
    // rename/rm 失败不能绕过 waitMs 变成忙等。
    let retryNow = false;
    try {
      // 进程被强杀会留下锁目录；超过陈旧阈值就接管。
      // 接管临界区由 takeover 目录串行化，避免把别人刚建好的新锁挪走。
      if (Date.now() - fs.statSync(dir).mtimeMs > staleMs) {
        retryNow = tryTakeoverStaleLock(dir, staleMs, Date.now());
      }
    } catch (err) {
      if (err && err.code === "ENOENT") retryNow = true;
    }
    if (retryNow) continue;
    const now = Date.now();
    if (now >= deadline) throw new Error(`等锁超时：${dir}`);
    sleepSync(Math.max(1, Math.min(15, deadline - now)));
  }
}

function withDirLock(lockPath, fn, opts) {
  const release = acquireDirLock(lockPath, opts);
  try {
    return fn();
  } finally {
    release();
  }
}

function configLockPath({ env = process.env } = {}) {
  return `${paths(env).config}.lock`;
}

function readConfigOrNull(env) {
  const p = paths(env);
  if (!fs.existsSync(p.config)) return null;
  return fillDefaults(readJson(p.config));
}

function loadConfig({ env = process.env } = {}) {
  const found = readConfigOrNull(env);
  if (found) return found;
  // 并发首启：拿锁后再确认一次。不持锁就写默认值，会把别的进程刚写进去的
  // entryChats 覆盖成空。
  return withDirLock(configLockPath({ env }), () => {
    const again = readConfigOrNull(env);
    if (again) return again;
    const cfg = defaults();
    saveConfig(cfg, { env });
    return cfg;
  });
}

// 只读配置：文件不存在时返回默认值但不写盘（dry-run 用，避免「只打印」却落盘）。
function readConfig({ env = process.env } = {}) {
  return readConfigOrNull(env) || defaults();
}

function saveConfig(cfg, { env = process.env } = {}) {
  const p = paths(env);
  writeFileAtomic(p.config, `${JSON.stringify(cfg, null, 2)}\n`, 0o644);
  return cfg;
}

// 读-改-写整段持锁：并发写不同 bot 的入口会话时不会互相覆盖。
function updateConfig(mutator, { env = process.env } = {}) {
  return withDirLock(configLockPath({ env }), () => {
    const base = readConfigOrNull(env) || defaults();
    const next = mutator(base) || base;
    saveConfig(next, { env });
    return next;
  });
}

function setTarget(name, { env = process.env } = {}) {
  const bot = trimBotName(name);
  if (!bot) throw new Error("目标 bot 不能为空");
  return updateConfig((cfg) => ({ ...cfg, targetBot: bot }), { env });
}

module.exports = {
  paths,
  loadConfig,
  readConfig,
  saveConfig,
  updateConfig,
  setTarget,
  withDirLock,
  acquireDirLock,
  readDirLockOwner,
  configLockPath,
  fillDefaults,
  writeFileAtomic,
  DEFAULT_TARGET_BOT,
  DEFAULT_INSTRUCTION,
};
