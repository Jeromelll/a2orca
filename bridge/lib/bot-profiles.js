"use strict";

// 动态 Bot 名录：直接扫描 ~/.orca/bots/<dir>/{bot.json,SOUL.md}，毫秒级、无需缓存。
// 新 Bot 建好即自动出现；跳过 group-bot-* 群聊目录、meta.paused / paused 暂停 Bot 与无 name 目录。

const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

const { compareCodePoints, trimBotName } = require("./default-bot");

const SUMMARY_MAX = 140;

function botsRoot(env = process.env) {
  const home = (env && env.HOME) || os.homedir();
  return path.join(home, ".orca", "bots");
}

function readMeta(file) {
  try {
    const parsed = JSON.parse(fs.readFileSync(file, "utf8"));
    return parsed && typeof parsed === "object" && !Array.isArray(parsed) ? parsed : null;
  } catch {
    return null;
  }
}

function availableBotNames(profiles = []) {
  const names = [];
  for (const item of Array.isArray(profiles) ? profiles : []) {
    const name = trimBotName(typeof item === "string" ? item : item && item.name);
    if (name && !names.includes(name)) names.push(name);
  }
  return names;
}

function resolveDefaultBotName({ env = process.env, profiles = null, configured } = {}) {
  const { resolveDefaultBot } = require("./default-bot");
  const list = Array.isArray(profiles) ? profiles : loadBotProfiles({ env });
  const names = availableBotNames(list);
  let targetBot = configured;
  if (targetBot === undefined) {
    try {
      const { readConfig } = require("./config");
      targetBot = readConfig({ env }).targetBot;
    } catch {
      targetBot = "";
    }
  }
  return resolveDefaultBot({ configured: targetBot, bots: names });
}

// 手动选择 / 配置来的 Bot 名必须存在于当前可用名录；否则回退到解析出的默认 Bot。
// 返回 fallback=true 时带 requested/resolved/reason 便于 routeMeta 与日志留痕。
function resolveAvailableBot({ requested, env = process.env, profiles = null, configured } = {}) {
  const { resolveDefaultBot } = require("./default-bot");
  const list = Array.isArray(profiles) ? profiles : loadBotProfiles({ env });
  const names = availableBotNames(list);
  let targetBot = configured;
  if (targetBot === undefined) {
    try {
      const { readConfig } = require("./config");
      targetBot = readConfig({ env }).targetBot;
    } catch {
      targetBot = "";
    }
  }
  const defaultBot = resolveDefaultBot({ configured: targetBot, bots: names });
  const requestedName = trimBotName(requested);
  if (!requestedName) {
    return { requested: "", bot: defaultBot, defaultBot, available: names, fallback: false, reason: null };
  }
  if (names.includes(requestedName)) {
    return { requested: requestedName, bot: requestedName, defaultBot, available: names, fallback: false, reason: null };
  }
  return {
    requested: requestedName,
    bot: defaultBot,
    defaultBot,
    available: names,
    fallback: true,
    reason: defaultBot ? "unknown_bot_fallback" : "no_available_bot",
  };
}

function isPaused(meta) {
  if (!meta || typeof meta !== "object") return false;
  if (meta.paused === true) return true;
  if (meta.meta && typeof meta.meta === "object" && meta.meta.paused === true) return true;
  return false;
}

function readSoulSummary(dir) {
  let soul = "";
  try {
    soul = fs.readFileSync(path.join(dir, "SOUL.md"), "utf8");
  } catch {
    return "";
  }
  const lines = String(soul).split(/\r?\n/);
  for (const raw of lines) {
    const line = raw.trim();
    if (!line) continue;
    if (line.startsWith("#")) continue;
    return Array.from(line).slice(0, SUMMARY_MAX).join("");
  }
  return "";
}

function loadBotProfiles(opts = {}) {
  let { env = process.env, botsDir = null } = opts && typeof opts === "object" ? opts : {};
  // 兼容直接传 env 对象（{HOME, ...}）的调用方式。
  if (
    opts &&
    typeof opts === "object" &&
    !("env" in opts) &&
    !("botsDir" in opts) &&
    ("HOME" in opts || "A2ORCA_HOME" in opts)
  ) {
    env = opts;
    botsDir = null;
  }
  const root = botsDir ? path.resolve(botsDir) : botsRoot(env);
  let entries;
  try {
    entries = fs.readdirSync(root, { withFileTypes: true });
  } catch {
    return [];
  }
  entries.sort((a, b) => compareCodePoints(a.name, b.name));
  const profiles = [];
  const seen = new Set();
  for (const entry of entries) {
    if (!entry.isDirectory()) continue;
    const dirName = entry.name;
    if (dirName.startsWith(".") || /^group-bot-/.test(dirName)) continue;
    const dir = path.join(root, dirName);
    const meta = readMeta(path.join(dir, "bot.json"));
    if (!meta) continue;
    if (isPaused(meta)) continue;
    const name = trimBotName(meta.name);
    if (!name || seen.has(name)) continue;
    seen.add(name);
    const agent = trimBotName(meta.agent);
    profiles.push({
      name,
      dir: dirName,
      home: dir,
      agent,
      summary: readSoulSummary(dir),
    });
  }
  profiles.sort((a, b) => compareCodePoints(a.name, b.name));
  return profiles;
}

function findBotProfile(name, opts = {}) {
  const target = String(name == null ? "" : name).trim();
  if (!target) return null;
  const profiles = Array.isArray(opts.profiles) ? opts.profiles : loadBotProfiles(opts);
  return profiles.find((p) => p.name === target) || null;
}

module.exports = {
  loadBotProfiles,
  findBotProfile,
  resolveDefaultBotName,
  resolveAvailableBot,
  availableBotNames,
  isPaused,
  botsRoot,
  readSoulSummary,
  SUMMARY_MAX,
};
