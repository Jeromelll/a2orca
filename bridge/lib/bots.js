"use strict";

const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawn } = require("node:child_process");

const { runOrcaJson } = require("./orca");
const { compareCodePoints, trimBotName } = require("./default-bot");
const { loadBotProfiles, isPaused } = require("./bot-profiles");

// bot 列表给扩展的「发给」下拉用。2026-12-13 真机实测 `orca bot list --json` >40s
// 不返回、文本版 42.7s；而 `~/.orca/bots/<dir>/bot.json` 0.003s 就能读完。
// 所以取值顺序改成：先读 bots 目录（即时）→ 再退回缓存；`orca bot list` 只在缓存
// 过期时起一个 detached 子进程后台刷新，绝不让面板等它。
const CACHE_TTL_MS = 6 * 60 * 60 * 1000;
const LIST_TIMEOUT_MS = 8000;

function readCache(cachePath) {
  if (!cachePath) return null;
  try {
    const parsed = JSON.parse(fs.readFileSync(cachePath, "utf8"));
    if (!parsed || !Array.isArray(parsed.bots)) return null;
    return parsed;
  } catch {
    return null;
  }
}

function writeCache(cachePath, payload) {
  if (!cachePath) return;
  try {
    fs.mkdirSync(path.dirname(cachePath), { recursive: true });
    fs.writeFileSync(cachePath, `${JSON.stringify(payload, null, 2)}\n`, { mode: 0o644 });
  } catch {
    /* 缓存写不进去不影响本次结果 */
  }
}

function normalizeNames(bots) {
  if (!Array.isArray(bots)) return [];
  const names = [];
  for (const bot of bots) {
    let name = "";
    if (typeof bot === "string") name = bot;
    else if (bot && typeof bot === "object") name = String(bot.name || bot.bot || "");
    name = trimBotName(name);
    if (name && !names.includes(name)) names.push(name);
  }
  return names.sort(compareCodePoints);
}

function namesOf(bots) {
  return normalizeNames(bots);
}

function fetchLive(bin, env, timeoutMs) {
  // killSignal 必须显式给 SIGKILL：spawnSync 默认 SIGTERM，而 orca bot list 会忽略
  // SIGTERM，超时后仍会等它自己退出（实测 timeout=300ms 等了 30s）。只读列表用
  // SIGKILL 才真的结束子进程，不留僵尸 orca。
  const run = runOrcaJson(bin, ["bot", "list", "--json"], {
    timeoutMs,
    env,
    killSignal: "SIGKILL",
  });
  if (!run.ok) return null;
  const result = run.json && run.json.result;
  const list = (result && (result.bots || result.items)) || (run.json && run.json.bots);
  const names = namesOf(list);
  return names.length ? names : null;
}

// bot 元数据就在 ~/.orca/bots/<dir>/bot.json，不需要额外权限，毫秒级。
// 与 bot-profiles / App / Orca 插件共用同一枚举口径：过滤 paused/group-bot/无名/同名后按名称码点排序。
function readBotsDir(botsDir) {
  if (!botsDir) return null;
  // 目录不可读时才返回 null 让调用方回退缓存；目录可读但过滤后为空必须返回 []，
  // 不能用旧缓存复活已暂停/删除的 Bot。
  try {
    fs.readdirSync(botsDir);
  } catch {
    return null;
  }
  return loadBotProfiles({ botsDir }).map((p) => p.name);
}

// 解析目标 bot 的主目录与 agent：读 ~/.orca/bots/<dir>/bot.json，按 name 匹配。
// 新通道 `orca agent launch --worktree path:<bot 主目录>` 需要这两个值。
// HOME 取 env.HOME（测试用临时 HOME 构造假 bot 目录），没有才退回 os.homedir()。
function botsRoot(env = process.env) {
  const home = (env && env.HOME) || os.homedir();
  return path.join(home, ".orca", "bots");
}

function resolveBot({ bot, env = process.env } = {}) {
  const name = trimBotName(bot);
  if (!name) return { ok: false, error: "目标 bot 不能为空" };
  const root = botsRoot(env);
  let entries;
  try {
    entries = fs.readdirSync(root, { withFileTypes: true });
  } catch (e) {
    return { ok: false, error: `找不到 bot：${name}（读不到 ${root}：${(e && e.code) || e.message}）` };
  }
  entries.sort((a, b) => compareCodePoints(a.name, b.name));
  for (const entry of entries) {
    if (!entry.isDirectory()) continue;
    if (entry.name.startsWith(".") || /^group-bot-/.test(entry.name)) continue;
    const dir = path.join(root, entry.name);
    let meta;
    try {
      meta = JSON.parse(fs.readFileSync(path.join(dir, "bot.json"), "utf8"));
    } catch {
      continue;
    }
    if (!meta || typeof meta !== "object" || Array.isArray(meta)) continue;
    if (isPaused(meta)) continue;
    if (!trimBotName(meta.name) || trimBotName(meta.name) !== name) continue;
    const agent = trimBotName(meta.agent);
    if (!agent) return { ok: false, error: `bot ${name} 的 bot.json 缺少 agent（${path.join(dir, "bot.json")}）` };
    return { ok: true, name, home: dir, dir, agent, meta };
  }
  return { ok: false, error: `找不到 bot：${name}（${root} 下没有 name 匹配的 bot.json）` };
}

// 同步刷新一次（后台子进程里跑）。失败返回 false，不写缓存。
function refreshCache({ bin, cachePath, env = process.env, timeoutMs = LIST_TIMEOUT_MS } = {}) {
  if (!bin || !cachePath) return false;
  const names = fetchLive(bin, env, timeoutMs);
  if (!names) return false;
  writeCache(cachePath, { bots: names, fetchedAt: Date.now() });
  return true;
}

// detached + unref：调用方（native host 或 a2orca CLI）可以立刻退出，下拉不等它。
function spawnRefresh({ bin, cachePath, env = process.env, timeoutMs = LIST_TIMEOUT_MS } = {}) {
  if (!bin || !cachePath) return false;
  try {
    const child = spawn(process.execPath, [__filename, "--refresh", bin, cachePath, String(timeoutMs)], {
      detached: true,
      stdio: "ignore",
      env,
    });
    child.on("error", () => {
      /* 后台刷新起不来不影响本次返回 */
    });
    child.unref();
    return true;
  } catch {
    return false;
  }
}

function getBotNames(args = {}) {
  const {
    bin = null,
    cachePath = null,
    env = process.env,
    now = Date.now(),
    botsDir = null,
    timeoutMs = LIST_TIMEOUT_MS,
    refresh = spawnRefresh,
  } = args;

  const cache = readCache(cachePath);
  const normalizedCached = cache && Array.isArray(cache.bots) ? normalizeNames(cache.bots) : [];
  const cachedBots = normalizedCached.length ? normalizedCached : null;
  const cacheAge = cache ? now - Number(cache.fetchedAt || 0) : -1;
  const cacheFresh = Boolean(cachedBots) && cacheAge >= 0 && cacheAge < CACHE_TTL_MS;

  const requestRefresh = () => {
    if (cacheFresh || typeof refresh !== "function") return;
    try {
      refresh({ bin, cachePath, env, timeoutMs });
    } catch {
      /* 后台刷新起不来不影响本次返回 */
    }
  };

  // 1) ~/.orca/bots/<dir>/bot.json：即时返回，面板打开不阻塞。
  const fromDir = readBotsDir(botsDir);
  if (fromDir !== null) {
    requestRefresh();
    return { ok: true, bots: fromDir, source: "dir", stale: false };
  }

  // 2) 目录不可用时用缓存；过期的也先返回，同时后台刷新。
  if (cachedBots) {
    requestRefresh();
    return { ok: true, bots: cachedBots, source: "cache", stale: !cacheFresh };
  }

  // 3) 目录和缓存都没有：本次报错，后台 refresh 把缓存补上，下次就有。
  requestRefresh();
  return {
    ok: false,
    error: bin ? "还没读到 bot 列表（正在后台刷新）" : "找不到 orca 命令，也还没有 bot 缓存",
  };
}

if (require.main === module) {
  const [, , command, bin, cachePath, timeout] = process.argv;
  if (command === "--refresh" && bin && cachePath) {
    const ok = refreshCache({
      bin,
      cachePath,
      env: process.env,
      timeoutMs: Number(timeout) || LIST_TIMEOUT_MS,
    });
    process.exitCode = ok ? 0 : 1;
  }
}

module.exports = {
  getBotNames,
  readBotsDir,
  resolveBot,
  botsRoot,
  refreshCache,
  spawnRefresh,
  CACHE_TTL_MS,
  LIST_TIMEOUT_MS,
};
