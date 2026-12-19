"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

const { writeStubOrca, writeFakeBot } = require("./helpers/stub-orca");
const { getBotNames, refreshCache, resolveBot } = require("../bridge/lib/bots");

function tmp() {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "a2orca-bots-"));
  return { root, cachePath: path.join(root, "bots.json"), env: { ...process.env } };
}

function writeBotsDir(root, names) {
  const dir = path.join(root, "orca-bots");
  names.forEach((name, i) => {
    const sub = path.join(dir, `bot-${i}`);
    fs.mkdirSync(sub, { recursive: true });
    fs.writeFileSync(path.join(sub, "bot.json"), JSON.stringify({ id: `id-${i}`, name }));
  });
  return dir;
}

function sorted(names) {
  return names.slice().sort();
}

test("bots：~/.orca/bots 可用时直接返回名称，不调 orca CLI", () => {
  const t = tmp();
  const bin = writeStubOrca(path.join(t.root, "bin"));
  const argvLog = path.join(t.root, "argv.log");
  const env = { ...t.env, ORCA_CLI_COMMAND: bin, A2ORCA_ARGV_LOG: argvLog };
  const botsDir = writeBotsDir(t.root, ["主", "Eggbot", "投研｜周会"]);
  let refreshed = 0;

  const started = Date.now();
  const r = getBotNames({
    bin,
    cachePath: t.cachePath,
    env,
    now: 1000,
    botsDir,
    refresh: () => {
      refreshed += 1;
    },
  });
  const elapsed = Date.now() - started;

  assert.equal(r.ok, true);
  assert.deepEqual(sorted(r.bots), sorted(["主", "Eggbot", "投研｜周会"]));
  assert.equal(r.source, "dir");
  assert.equal(r.stale, false);
  assert.equal(refreshed, 1, "缓存为空时应安排后台刷新");
  assert.ok(elapsed < 1000, `应从目录即时返回，实际 ${elapsed}ms`);
  assert.equal(fs.existsSync(argvLog), false, "目录可用时不应调用 orca CLI");
});

test("bots：目录可用且缓存新鲜时不再后台刷新", () => {
  const t = tmp();
  const botsDir = writeBotsDir(t.root, ["主"]);
  fs.writeFileSync(t.cachePath, JSON.stringify({ bots: ["缓存里的主"], fetchedAt: 1000 }));
  let refreshed = 0;
  const r = getBotNames({
    bin: null,
    cachePath: t.cachePath,
    env: t.env,
    now: 1000 + 60_000,
    botsDir,
    refresh: () => {
      refreshed += 1;
    },
  });
  assert.equal(r.ok, true);
  assert.equal(r.source, "dir");
  assert.equal(refreshed, 0);
});

test("bots：没有目录时缓存新鲜就直接用（不调 orca）", () => {
  const t = tmp();
  const bin = writeStubOrca(path.join(t.root, "bin"));
  const env = { ...t.env, ORCA_CLI_COMMAND: bin };
  fs.writeFileSync(t.cachePath, JSON.stringify({ bots: ["主", "Eggbot"], fetchedAt: 1000 }));
  let refreshed = 0;
  const r = getBotNames({
    bin,
    cachePath: t.cachePath,
    env,
    now: 1000 + 60_000,
    refresh: () => {
      refreshed += 1;
    },
  });
  assert.equal(r.ok, true);
  assert.equal(r.source, "cache");
  assert.equal(r.stale, false);
  assert.deepEqual(r.bots, ["Eggbot", "主"]);
  assert.equal(refreshed, 0);
});

test("bots：没有目录且缓存过期时用旧缓存并安排后台刷新", () => {
  const t = tmp();
  fs.writeFileSync(t.cachePath, JSON.stringify({ bots: ["主", "Eggbot"], fetchedAt: 1000 }));
  let refreshed = 0;
  const r = getBotNames({
    bin: "/fake/orca",
    cachePath: t.cachePath,
    env: t.env,
    now: 1000 + 365 * 86_400_000,
    refresh: () => {
      refreshed += 1;
    },
  });
  assert.equal(r.ok, true);
  assert.equal(r.source, "cache");
  assert.equal(r.stale, true);
  assert.deepEqual(r.bots, ["Eggbot", "主"]);
  assert.equal(refreshed, 1);
});

test("bots：目录与缓存都没有时报错并安排后台刷新", () => {
  const t = tmp();
  let refreshed = 0;
  const r = getBotNames({
    bin: "/fake/orca",
    cachePath: t.cachePath,
    env: t.env,
    now: 1000,
    refresh: () => {
      refreshed += 1;
    },
  });
  assert.equal(r.ok, false);
  assert.equal(refreshed, 1);
  assert.equal(fs.existsSync(t.cachePath), false);
});

test("bots：找不到 orca 也还没有缓存时错误里提到 orca", () => {
  const t = tmp();
  const r = getBotNames({ bin: null, cachePath: t.cachePath, env: t.env, now: 1000, refresh: false });
  assert.equal(r.ok, false);
  assert.match(r.error, /orca/);
});

test("bots：orca 输出不是 bot 列表时不写缓存", () => {
  const t = tmp();
  const bad = path.join(t.root, "bin", "orca");
  fs.mkdirSync(path.dirname(bad), { recursive: true });
  fs.writeFileSync(bad, '#!/bin/sh\necho "not json"\n', { mode: 0o755 });
  const ok = refreshCache({ bin: bad, cachePath: t.cachePath, env: t.env, timeoutMs: 5000 });
  assert.equal(ok, false);
  assert.equal(fs.existsSync(t.cachePath), false);
});

test("bots：orca bot list 超时会被 SIGKILL，不挂住调用方", () => {
  const t = tmp();
  const slow = path.join(t.root, "bin", "orca-slow");
  const pidFile = path.join(t.root, "orca.pid");
  fs.mkdirSync(path.dirname(slow), { recursive: true });
  fs.writeFileSync(
    slow,
    [
      "#!/usr/bin/env node",
      'const fs = require("node:fs");',
      'process.on("SIGTERM", () => {});',
      `fs.writeFileSync(${JSON.stringify(pidFile)}, String(process.pid));`,
      "setInterval(() => {}, 1000);",
      "",
    ].join("\n"),
    { mode: 0o755 }
  );

  const started = Date.now();
  const ok = refreshCache({ bin: slow, cachePath: t.cachePath, env: t.env, timeoutMs: 300 });
  const elapsed = Date.now() - started;

  assert.equal(ok, false);
  assert.ok(elapsed < 3000, `超时后应立即返回，实际 ${elapsed}ms`);
  assert.equal(fs.existsSync(t.cachePath), false);
  const pid = Number(fs.readFileSync(pidFile, "utf8"));
  assert.throws(() => process.kill(pid, 0), (e) => e.code === "ESRCH", "子进程应已退出");
});

test("resolveBot：按 env.HOME 扫描 ~/.orca/bots/<dir>/bot.json，按 name 匹配主目录与 agent", () => {
  const t = tmp();
  const mainDir = writeFakeBot(t.root, { name: "主", dir: "bot", agent: "pi" });
  const otherDir = writeFakeBot(t.root, { name: "Eggbot", dir: "egg", agent: "claude" });
  fs.mkdirSync(path.join(t.root, ".orca", "bots", "broken"), { recursive: true });
  fs.writeFileSync(path.join(t.root, ".orca", "bots", "broken", "bot.json"), "{not json");
  const okMain = resolveBot({ bot: "主", env: { HOME: t.root } });
  assert.equal(okMain.ok, true);
  assert.equal(okMain.home, mainDir);
  assert.equal(okMain.agent, "pi");
  const okOther = resolveBot({ bot: "Eggbot", env: { HOME: t.root } });
  assert.equal(okOther.ok, true);
  assert.equal(okOther.home, otherDir);
  assert.equal(okOther.agent, "claude");
});

test("resolveBot：bot 不存在或目录缺失时给出清晰报错", () => {
  const t = tmp();
  writeFakeBot(t.root, { name: "主", dir: "bot", agent: "pi" });
  const missing = resolveBot({ bot: "不存在", env: { HOME: t.root } });
  assert.equal(missing.ok, false);
  assert.match(missing.error, /找不到 bot：不存在/);

  const noDir = resolveBot({ bot: "主", env: { HOME: path.join(t.root, "nohome") } });
  assert.equal(noDir.ok, false);
  assert.match(noDir.error, /找不到 bot：主/);
});
