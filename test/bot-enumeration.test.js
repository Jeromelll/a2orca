"use strict";

// 统一 Bot 枚举回归：目录名顺序与 Bot 名称码点顺序相反、paused/group-bot 排在最前、同名重复。
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawnSync } = require("node:child_process");

const { composeBody } = require("../bridge/lib/compose");
const botProfiles = require("../bridge/lib/bot-profiles");
const { getBotNames } = require("../bridge/lib/bots");
const router = require("../bridge/lib/router");

function writeBotJson(root, dirName, payload) {
  const dir = path.join(root, dirName);
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(path.join(dir, "bot.json"), JSON.stringify(payload));
}

// 共享 fixture：三端（bridge / App / Orca 插件）都期望解析出同一个默认 Bot「助理」。
function writeUnifiedFixture(root) {
  const botsDir = path.join(root, ".orca", "bots");
  writeBotJson(botsDir, "bot-000", { name: "主", agent: "pi", paused: true });
  writeBotJson(botsDir, "bot-001", { name: "AAA元暂停", agent: "pi", meta: { paused: true } });
  writeBotJson(botsDir, "group-bot-001", { name: "AAA群聊", agent: "pi" });
  writeBotJson(botsDir, "bot-00", { name: "翻译", agent: "pi" });
  writeBotJson(botsDir, "bot-50", { name: "翻译", agent: "pi" });
  writeBotJson(botsDir, "bot-99", { name: "助理", agent: "pi" });
  writeBotJson(botsDir, "bot-03", { name: "  ", agent: "pi" });
  return botsDir;
}

function makeRoot(prefix) {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

test("bot-profiles：跳过 paused/group-bot/无名/同名，按名称 Unicode 码点排序（与目录顺序无关）", () => {
  const root = makeRoot("a2orca-bot-enum-");
  const botsDir = writeUnifiedFixture(root);
  const profiles = botProfiles.loadBotProfiles({ botsDir });
  assert.deepEqual(profiles.map((p) => p.name), ["助理", "翻译"]);
  assert.equal(profiles.find((p) => p.name === "助理").dir, "bot-99");
  assert.equal(profiles.find((p) => p.name === "翻译").dir, "bot-00");
  assert.equal(botProfiles.resolveDefaultBotName({ profiles, configured: "" }), "助理");
});

test("bridge getBotNames：与 Bot 名录使用同一过滤、去重与码点排序（扩展拿到的列表一致）", () => {
  const root = makeRoot("a2orca-bot-enum-names-");
  const botsDir = writeUnifiedFixture(root);
  const r = getBotNames({
    bin: null,
    cachePath: path.join(root, "bots-cache.json"),
    env: { ...process.env },
    botsDir,
    refresh: false,
  });
  assert.equal(r.ok, true);
  assert.equal(r.source, "dir");
  assert.deepEqual(r.bots, ["助理", "翻译"]);
});

test("bridge getBotNames 缓存兜底也按码点排序去重，不把旧缓存顺序泄漏给扩展", () => {
  const root = makeRoot("a2orca-bot-enum-cache-");
  const cachePath = path.join(root, "bots-cache.json");
  fs.writeFileSync(cachePath, JSON.stringify({ bots: ["翻译", "助理", "翻译", " "], fetchedAt: 1000 }));
  const r = getBotNames({
    bin: null,
    cachePath,
    env: { ...process.env },
    now: 1000 + 60_000,
    refresh: false,
  });
  assert.equal(r.ok, true);
  assert.equal(r.source, "cache");
  assert.deepEqual(r.bots, ["助理", "翻译"]);
});

test("router：App 传入按统一规则解析出的默认 Bot 时，与 mainBot 一致且不被误判为 manualBot", () => {
  const root = makeRoot("a2orca-bot-enum-router-");
  writeUnifiedFixture(root);
  const home = path.join(root, "a2orca-home");
  fs.mkdirSync(home, { recursive: true });
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify({ targetBot: "", entryChats: {} }));
  const env = {
    HOME: root,
    A2ORCA_HOME: home,
    A2ORCA_PROPOSAL_SPAWN: "0",
    A2ORCA_ROUTING: "on",
    PATH: process.env.PATH || "",
  };
  const parsed = botProfiles.loadBotProfiles({ env });
  assert.deepEqual(parsed.map((p) => p.name), ["助理", "翻译"]);
  const appDefaultBot = botProfiles.resolveDefaultBotName({ env, profiles: parsed });
  assert.equal(appDefaultBot, "助理");

  const now = Date.parse("2026-12-18T04:00:00Z");
  const body = composeBody({ title: "翻译材料", text: "", instruction: "翻译这段材料" });
  const route = router.resolveRoute({
    bot: appDefaultBot,
    mode: "new",
    subject: "翻译材料",
    body,
    from: "app:a2orca",
    env,
    now,
    deps: {
      predict: () => ({ bot: "翻译", confidence: 0.92, topic_label: "翻译" }),
      search: () => ({ hits: [] }),
      ocr: () => "",
    },
  });
  assert.equal(route.routeMeta.manualBot, false);
  assert.equal(route.routeMeta.manualBotName, null);
  assert.equal(route.bot, "翻译");
  assert.equal(route.routeMeta.predictedBot, "翻译");

  const fallback = router.resolveRoute({
    bot: appDefaultBot,
    mode: "new",
    subject: "杂务",
    body: composeBody({ title: "杂务", text: "", instruction: "随便聊聊" }),
    from: "app:a2orca",
    env,
    now,
    deps: {
      predict: () => ({ bot: "不存在的Bot", confidence: 0.9, topic_label: "杂务" }),
      search: () => ({ hits: [] }),
      ocr: () => "",
    },
  });
  assert.equal(fallback.routeMeta.manualBot, false);
  assert.equal(fallback.routeMeta.mainBot, "助理");
  assert.equal(fallback.bot, "Home");
  assert.equal(fallback.routeMeta.action, "home");
  assert.equal(fallback.routeMeta.homeReason, "unknown_bot");
});


test("bridge getBotNames：目录可读但过滤后为空时返回空 dir 列表，不回退旧缓存复活 paused/已删除 Bot", () => {
  const root = makeRoot("a2orca-bot-empty-dir-");
  const botsDir = path.join(root, ".orca", "bots");
  writeBotJson(botsDir, "bot-000", { name: "主", agent: "pi", paused: true });
  writeBotJson(botsDir, "group-bot-001", { name: "群聊", agent: "pi" });
  writeBotJson(botsDir, "bot-03", { name: "  ", agent: "pi" });
  const cachePath = path.join(root, "bots-cache.json");
  fs.writeFileSync(cachePath, JSON.stringify({ bots: ["主"], fetchedAt: 1000 }));
  const r = getBotNames({
    bin: null,
    cachePath,
    env: { ...process.env },
    botsDir,
    now: 1000 + 60_000,
    refresh: false,
  });
  assert.equal(r.ok, true);
  assert.equal(r.source, "dir");
  assert.deepEqual(r.bots, []);

  // 目录真正不可读时仍回退缓存（保持既有兜底）。
  const fallback = getBotNames({
    bin: null,
    cachePath,
    env: { ...process.env },
    botsDir: path.join(root, "does-not-exist"),
    now: 1000 + 60_000,
    refresh: false,
  });
  assert.equal(fallback.ok, true);
  assert.equal(fallback.source, "cache");
  assert.deepEqual(fallback.bots, ["主"]);
});

test("bridge 名称 trim：匹配 ECMAScript trim，保留 U+200B/U+0085，不按 macOS whitespacesAndNewlines 裁剪", () => {
  const root = makeRoot("a2orca-bot-trim-");
  const botsDir = path.join(root, ".orca", "bots");
  writeBotJson(botsDir, "bot-01", { name: "\u200B助理", agent: "pi" });
  writeBotJson(botsDir, "bot-02", { name: " \t翻译\n", agent: "pi" });
  writeBotJson(botsDir, "bot-03", { name: "\u0085助手", agent: "pi" });
  const profiles = botProfiles.loadBotProfiles({ botsDir });
  const expected = ["\u0085助手", "\u200B助理", "翻译"];
  assert.deepEqual(profiles.map((p) => p.name), expected);
  const r = getBotNames({
    bin: null,
    cachePath: path.join(root, "bots-cache.json"),
    env: { ...process.env },
    botsDir,
    refresh: false,
  });
  assert.deepEqual(r.bots, expected);
});

test("bridge 同名判定：Unicode 规范等价但标量序列不同的 Bot 是两个独立 Bot", () => {
  const root = makeRoot("a2orca-bot-canonical-");
  const botsDir = path.join(root, ".orca", "bots");
  const decomposed = "cafe\u0301";
  const precomposed = "caf\u00E9";
  writeBotJson(botsDir, "bot-a", { name: decomposed, agent: "pi" });
  writeBotJson(botsDir, "bot-b", { name: precomposed, agent: "pi" });
  const profiles = botProfiles.loadBotProfiles({ botsDir });
  assert.deepEqual(profiles.map((p) => p.name), [decomposed, precomposed]);
  const r = getBotNames({
    bin: null,
    cachePath: path.join(root, "bots-cache.json"),
    env: { ...process.env },
    botsDir,
    refresh: false,
  });
  assert.deepEqual(r.bots, [decomposed, precomposed]);
});

test("bridge 隐藏目录：只跳过点前缀（.git/.hidden），chflags hidden 的目录仍收录", () => {
  const root = makeRoot("a2orca-bot-hiddenflag-");
  const botsDir = path.join(root, ".orca", "bots");
  writeBotJson(botsDir, "normal-bot", { name: "正常", agent: "pi" });
  writeBotJson(botsDir, "hidden-flag-bot", { name: "隐藏标记", agent: "pi" });
  writeBotJson(botsDir, ".git", { name: "点Git", agent: "pi" });
  writeBotJson(botsDir, ".hidden-dot", { name: "点隐藏", agent: "pi" });
  writeBotJson(botsDir, "group-bot-001", { name: "群聊", agent: "pi" });
  const chflags = spawnSync("/usr/bin/chflags", ["hidden", path.join(botsDir, "hidden-flag-bot")], {
    encoding: "utf8",
  });
  assert.equal(chflags.status, 0, chflags.stderr || "chflags hidden failed");
  const profiles = botProfiles.loadBotProfiles({ botsDir });
  assert.deepEqual(profiles.map((p) => p.name), ["正常", "隐藏标记"]);
  const r = getBotNames({
    bin: null,
    cachePath: path.join(root, "bots-cache.json"),
    env: { ...process.env },
    botsDir,
    refresh: false,
  });
  assert.deepEqual(r.bots, ["正常", "隐藏标记"]);
});


test("bridge 默认 Bot：唯一 Bot 为 NFD 名、config.targetBot 为 NFC 等价名时解析到真实 NFD Bot", () => {
  const root = makeRoot("a2orca-bot-nfc-nfd-");
  const botsDir = path.join(root, ".orca", "bots");
  const nfd = "cafe\u0301";
  const nfc = "caf\u00E9";
  writeBotJson(botsDir, "bot-a", { name: nfd, agent: "pi" });
  const home = path.join(root, "a2orca-home");
  fs.mkdirSync(home, { recursive: true });
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify({ targetBot: nfc, entryChats: {} }));
  const env = {
    HOME: root,
    A2ORCA_HOME: home,
    A2ORCA_PROPOSAL_SPAWN: "0",
    A2ORCA_ROUTING: "on",
    PATH: process.env.PATH || "",
  };
  const profiles = botProfiles.loadBotProfiles({ env });
  assert.deepEqual(profiles.map((p) => p.name), [nfd]);
  assert.equal(botProfiles.resolveDefaultBotName({ env, profiles }), nfd);
  const names = getBotNames({
    bin: null,
    cachePath: path.join(root, "bots-cache.json"),
    env,
    botsDir,
    refresh: false,
  });
  assert.deepEqual(names.bots, [nfd]);

  // router 用同一 config + 列表解析 mainBot 也必须是真实 NFD 名，自动路由不被误判 manual。
  const route = router.resolveRoute({
    bot: nfd,
    mode: "new",
    subject: "杂务",
    body: composeBody({ title: "杂务", text: "", instruction: "随便聊聊" }),
    from: "app:a2orca",
    env,
    now: Date.parse("2026-12-18T04:00:00Z"),
    deps: {
      predict: () => ({ bot: nfd, confidence: 0.9, topic_label: "杂务" }),
      search: () => ({ hits: [] }),
      ocr: () => "",
    },
  });
  assert.equal(route.routeMeta.manualBot, false);
  assert.equal(route.routeMeta.mainBot, nfd);
  assert.equal(route.bot, nfd);
  assert.notEqual(route.bot, nfc);

  // 同时存在 NFD/NFC 两个 Bot 时按精确码点匹配各自的真实名字。
  writeBotJson(botsDir, "bot-b", { name: nfc, agent: "pi" });
  const both = botProfiles.loadBotProfiles({ env });
  assert.equal(botProfiles.resolveDefaultBotName({ env, profiles: both, configured: nfc }), nfc);
  assert.equal(botProfiles.resolveDefaultBotName({ env, profiles: both, configured: nfd }), nfd);
});
