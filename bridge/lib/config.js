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

function loadConfig({ env = process.env } = {}) {
  const p = paths(env);
  if (!fs.existsSync(p.config)) {
    const cfg = defaults();
    saveConfig(cfg, { env });
    return cfg;
  }
  return fillDefaults(readJson(p.config));
}

function saveConfig(cfg, { env = process.env } = {}) {
  const p = paths(env);
  writeFileAtomic(p.config, `${JSON.stringify(cfg, null, 2)}\n`, 0o644);
  return cfg;
}

function setTarget(name, { env = process.env } = {}) {
  const bot = String(name == null ? "" : name).trim();
  if (!bot) throw new Error("目标 bot 不能为空");
  const cfg = loadConfig({ env });
  cfg.targetBot = bot;
  saveConfig(cfg, { env });
  return cfg;
}

module.exports = {
  paths,
  loadConfig,
  saveConfig,
  setTarget,
  fillDefaults,
  writeFileAtomic,
  DEFAULT_TARGET_BOT,
  DEFAULT_INSTRUCTION,
};
