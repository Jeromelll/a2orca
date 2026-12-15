"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

const { paths, loadConfig, saveConfig, setTarget, DEFAULT_INSTRUCTION } = require("../bridge/lib/config");

function tmpEnv() {
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "a2orca-cfg-"));
  return { A2ORCA_HOME: home };
}

test("paths：A2ORCA_HOME 决定配置与 outbox 位置", () => {
  const env = tmpEnv();
  const p = paths(env);
  assert.equal(p.home, env.A2ORCA_HOME);
  assert.equal(p.config, path.join(env.A2ORCA_HOME, "config.json"));
  assert.equal(p.outbox, path.join(env.A2ORCA_HOME, "outbox"));
  assert.equal(p.botsCache, path.join(env.A2ORCA_HOME, "bots.json"));
  assert.equal(p.screenshots, path.join(env.A2ORCA_HOME, "screenshots"));
});

test("paths：没有 A2ORCA_HOME 时落在 Application Support", () => {
  const p = paths({ HOME: "/Users/example" });
  assert.equal(p.home, path.join("/Users/example", "Library", "Application Support", "a2orca"));
  assert.equal(p.screenshots, path.join("/Users/example", "Library", "Application Support", "a2orca", "screenshots"));
});

test("loadConfig：文件不存在时自动建，写默认值，0644", () => {
  const env = tmpEnv();
  const p = paths(env);
  const cfg = loadConfig({ env });
  assert.equal(cfg.targetBot, "主");
  assert.deepEqual(cfg.entryChats, {});
  assert.equal(cfg.defaultInstruction, DEFAULT_INSTRUCTION);
  assert.ok(fs.existsSync(p.config));
  assert.equal(fs.statSync(p.config).mode & 0o777, 0o644);
  assert.deepEqual(JSON.parse(fs.readFileSync(p.config, "utf8")), cfg);
});

test("loadConfig：缺键补默认值，未知键原样保留", () => {
  const env = tmpEnv();
  const p = paths(env);
  fs.mkdirSync(env.A2ORCA_HOME, { recursive: true });
  fs.writeFileSync(
    p.config,
    JSON.stringify({ targetBot: "Eggbot", entryChats: { 主: "c1" }, custom: 42 })
  );
  const cfg = loadConfig({ env });
  assert.equal(cfg.targetBot, "Eggbot");
  assert.deepEqual(cfg.entryChats, { 主: "c1" });
  assert.equal(cfg.defaultInstruction, DEFAULT_INSTRUCTION);
  assert.equal(cfg.custom, 42);
});

test("saveConfig：原子写入并保留未知键", () => {
  const env = tmpEnv();
  const p = paths(env);
  loadConfig({ env });
  const cfg = loadConfig({ env });
  cfg.entryChats["主"] = "abc";
  saveConfig(cfg, { env });
  const back = JSON.parse(fs.readFileSync(p.config, "utf8"));
  assert.equal(back.entryChats["主"], "abc");
  assert.equal(back.defaultInstruction, DEFAULT_INSTRUCTION);
});

test("setTarget：只改 targetBot，不动 entryChats", () => {
  const env = tmpEnv();
  const p = paths(env);
  const cfg = loadConfig({ env });
  cfg.entryChats["主"] = "keep-me";
  saveConfig(cfg, { env });
  const next = setTarget("投研｜周会", { env });
  assert.equal(next.targetBot, "投研｜周会");
  assert.equal(next.entryChats["主"], "keep-me");
  assert.equal(JSON.parse(fs.readFileSync(p.config, "utf8")).targetBot, "投研｜周会");
});
