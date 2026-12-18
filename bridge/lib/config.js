"use strict";

const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

const { DEFAULT_INSTRUCTION } = require("./compose");

const DEFAULT_TARGET_BOT = "主";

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

function acquireDirLock(lockPath, { waitMs = LOCK_WAIT_MS, staleMs = LOCK_STALE_MS } = {}) {
  const dir = String(lockPath);
  fs.mkdirSync(path.dirname(dir), { recursive: true });
  const start = Date.now();
  for (;;) {
    try {
      fs.mkdirSync(dir);
      break;
    } catch (e) {
      if (!e || e.code !== "EEXIST") throw e;
      try {
        // 进程被强杀会留下锁目录；超过陈旧阈值就接管。
        // 用 rename 原子挪走再删，避免两个接管者把对方刚建好的新锁删掉。
        if (Date.now() - fs.statSync(dir).mtimeMs > staleMs) {
          const trash = `${dir}.stale-${process.pid}-${Date.now()}-${Math.random()
            .toString(36)
            .slice(2, 8)}`;
          try {
            fs.renameSync(dir, trash);
            try {
              fs.rmSync(trash, { recursive: true, force: true });
            } catch {
              /* 清理失败留给下次 */
            }
          } catch {
            /* 别的进程已挪走或锁刚被释放 */
          }
          continue;
        }
      } catch {
        /* 锁刚被释放，重试 */
      }
      if (Date.now() - start > waitMs) throw new Error(`等锁超时：${dir}`);
      sleepSync(15);
    }
  }
  let released = false;
  return function release() {
    if (released) return;
    released = true;
    try {
      fs.rmSync(dir, { recursive: true, force: true });
    } catch {
      /* 锁目录已被清理 */
    }
  };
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
  const bot = String(name == null ? "" : name).trim();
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
  configLockPath,
  fillDefaults,
  writeFileAtomic,
  DEFAULT_TARGET_BOT,
  DEFAULT_INSTRUCTION,
};
