"use strict";

const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

const { runOrcaJson } = require("./orca");

// bot 列表给扩展的「发给」下拉用。orca bot list 有时很慢（2026-12-13 实测 >40s 不返回），
// 所以带缓存 + 硬超时：新鲜缓存直接用，拉不到就退回旧缓存 / ~/.orca/bots 的元数据。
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

function namesOf(bots) {
  if (!Array.isArray(bots)) return [];
  return bots
    .map((bot) => {
      if (typeof bot === "string") return bot;
      if (bot && typeof bot === "object") return String(bot.name || bot.bot || "").trim();
      return "";
    })
    .filter(Boolean);
}

function fetchLive(bin, env, timeoutMs) {
  const run = runOrcaJson(bin, ["bot", "list", "--json"], { timeoutMs, env });
  if (!run.ok) return null;
  const result = run.json && run.json.result;
  const list = (result && (result.bots || result.items)) || (run.json && run.json.bots);
  const names = namesOf(list);
  return names.length ? names : null;
}

// 最后兜底：orca 的 bot 元数据就在 ~/.orca/bots/<dir>/bot.json，不需要额外权限。
function readBotsDir(botsDir) {
  if (!botsDir) return null;
  let entries;
  try {
    entries = fs.readdirSync(botsDir, { withFileTypes: true });
  } catch {
    return null;
  }
  const names = [];
  for (const entry of entries) {
    if (!entry.isDirectory()) continue;
    try {
      const meta = JSON.parse(fs.readFileSync(path.join(botsDir, entry.name, "bot.json"), "utf8"));
      const name = String((meta && meta.name) || "").trim();
      if (name) names.push(name);
    } catch {
      /* 不是 bot 目录就跳过 */
    }
  }
  return names.length ? names : null;
}

function getBotNames(args = {}) {
  const {
    bin = null,
    cachePath = null,
    env = process.env,
    now = Date.now(),
    botsDir = null,
    timeoutMs = LIST_TIMEOUT_MS,
  } = args;

  const cache = readCache(cachePath);
  if (cache && Array.isArray(cache.bots) && cache.bots.length) {
    const age = now - Number(cache.fetchedAt || 0);
    if (age >= 0 && age < CACHE_TTL_MS) {
      return { ok: true, bots: cache.bots, source: "cache", stale: false };
    }
  }

  if (bin) {
    const live = fetchLive(bin, env, timeoutMs);
    if (live) {
      writeCache(cachePath, { bots: live, fetchedAt: now });
      return { ok: true, bots: live, source: "live", stale: false };
    }
  }

  if (cache && Array.isArray(cache.bots) && cache.bots.length) {
    return { ok: true, bots: cache.bots, source: "cache", stale: true };
  }

  const fromDir = readBotsDir(botsDir);
  if (fromDir) return { ok: true, bots: fromDir, source: "dir", stale: true };

  return {
    ok: false,
    error: bin
      ? "orca bot list 没有返回可用的 bot 列表"
      : "找不到 orca 命令，也还没有 bot 缓存",
  };
}

module.exports = { getBotNames, readBotsDir, CACHE_TTL_MS, LIST_TIMEOUT_MS };
