"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawn } = require("node:child_process");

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
  assert.notEqual(cfg.targetBot, "主");
  assert.equal(cfg.targetBot, "");
  assert.deepEqual(cfg.entryChats, {});
  assert.equal(cfg.defaultInstruction, DEFAULT_INSTRUCTION);
  assert.deepEqual(cfg.routerModels, []);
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

test("loadConfig：routerModels 可选配置保留数组或逗号分隔字符串，非法类型回退空数组", () => {
  const env = tmpEnv();
  const p = paths(env);
  fs.mkdirSync(env.A2ORCA_HOME, { recursive: true });
  fs.writeFileSync(
    p.config,
    JSON.stringify({ targetBot: "主", entryChats: {}, routerModels: ["vendor/model-a", "vendor/model-b"] })
  );
  assert.deepEqual(loadConfig({ env }).routerModels, ["vendor/model-a", "vendor/model-b"]);
  fs.writeFileSync(
    p.config,
    JSON.stringify({ targetBot: "主", entryChats: {}, routerModels: "vendor/model-a, vendor/model-b" })
  );
  assert.equal(loadConfig({ env }).routerModels, "vendor/model-a, vendor/model-b");
  fs.writeFileSync(p.config, JSON.stringify({ targetBot: "主", entryChats: {}, routerModels: { bad: true } }));
  assert.deepEqual(loadConfig({ env }).routerModels, []);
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

test("acquireDirLock：带 owner token，release 不会删掉已被接管的新锁", () => {
  const { acquireDirLock, readDirLockOwner } = require("../bridge/lib/config");
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "a2orca-lock-"));
  const lockPath = path.join(home, "x.lock");
  const release1 = acquireDirLock(lockPath, { waitMs: 0, staleMs: 60000 });
  const owner1 = readDirLockOwner(lockPath);
  assert.ok(owner1 && owner1.token && owner1.pid === process.pid);
  // 模拟旧锁被陈旧接管：原锁目录被挪走，新进程建了同路径新锁。
  const trash = `${lockPath}.trash`;
  fs.renameSync(lockPath, trash);
  const release2 = acquireDirLock(lockPath, { waitMs: 0, staleMs: 60000 });
  const owner2 = readDirLockOwner(lockPath);
  assert.ok(owner2 && owner2.token !== owner1.token);
  release1();
  assert.equal(fs.existsSync(lockPath), true, "旧持有者的 release 不得删除新锁");
  assert.equal(readDirLockOwner(lockPath).token, owner2.token);
  release2();
  assert.equal(fs.existsSync(lockPath), false);
  fs.rmSync(trash, { recursive: true, force: true });
});

test("acquireDirLock：陈旧锁 rename 失败时按 waitMs 等待，不忙等绕过阈值", () => {
  const { acquireDirLock } = require("../bridge/lib/config");
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "a2orca-lockwait-"));
  const parent = path.join(home, "parent");
  fs.mkdirSync(parent, { recursive: true });
  const lockPath = path.join(parent, "x.lock");
  fs.mkdirSync(lockPath);
  const old = new Date(Date.now() - 60000);
  fs.utimesSync(lockPath, old, old);
  fs.chmodSync(parent, 0o555);
  const started = Date.now();
  let threw = false;
  try {
    acquireDirLock(lockPath, { waitMs: 120, staleMs: 1000 });
  } catch (e) {
    threw = true;
    assert.match(e.message, /等锁超时/);
  } finally {
    fs.chmodSync(parent, 0o755);
  }
  const elapsed = Date.now() - started;
  assert.equal(threw, true);
  assert.ok(elapsed >= 100, `应等待接近 waitMs，实际 ${elapsed}ms`);
});

test("acquireDirLock：陈旧锁接管串行化，takeover 持有时不抢走锁", () => {
  const { acquireDirLock } = require("../bridge/lib/config");
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "a2orca-takeover-"));
  const lockPath = path.join(home, "x.lock");
  fs.mkdirSync(lockPath);
  const old = new Date(Date.now() - 60000);
  fs.utimesSync(lockPath, old, old);
  const breaker = `${lockPath}.takeover`;
  fs.mkdirSync(breaker);
  const started = Date.now();
  let threw = false;
  try {
    acquireDirLock(lockPath, { waitMs: 80, staleMs: 1000 });
  } catch (e) {
    threw = true;
    assert.match(e.message, /等锁超时/);
  }
  assert.equal(threw, true);
  assert.ok(Date.now() - started >= 60);
  assert.equal(fs.existsSync(lockPath), true, "takeover 期间不得挪走原锁");
  assert.equal(fs.existsSync(breaker), true);
  fs.rmSync(breaker, { recursive: true, force: true });
  const release = acquireDirLock(lockPath, { waitMs: 100, staleMs: 1000 });
  assert.equal(fs.existsSync(lockPath), true);
  release();
  assert.equal(fs.existsSync(lockPath), false);
});

test("acquireDirLock：多进程并发接管同一把陈旧锁时仍保持互斥", async () => {
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "a2orca-takeover-race-"));
  const lockPath = path.join(home, "race.lock");
  fs.mkdirSync(lockPath);
  const old = new Date(Date.now() - 60000);
  fs.utimesSync(lockPath, old, old);
  const log = path.join(home, "events.log");
  const configPath = require.resolve("../bridge/lib/config");
  const script = `
    const fs = require("fs");
    const { acquireDirLock } = require(${JSON.stringify(configPath)});
    const release = acquireDirLock(${JSON.stringify(lockPath)}, { waitMs: 8000, staleMs: 10000 });
    fs.appendFileSync(${JSON.stringify(log)}, "enter " + process.pid + "\\n");
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 60);
    fs.appendFileSync(${JSON.stringify(log)}, "exit " + process.pid + "\\n");
    release();
  `;
  await Promise.all(
    Array.from({ length: 5 }, () =>
      new Promise((resolve, reject) => {
        const child = spawn(process.execPath, ["-e", script], { stdio: "ignore" });
        child.on("error", reject);
        child.on("close", (code) => {
          if (code === 0) resolve();
          else reject(new Error(`child exit ${code}`));
        });
      })
    )
  );
  const events = fs.readFileSync(log, "utf8").trim().split("\n").filter(Boolean);
  assert.equal(events.length, 10);
  const active = new Set();
  let maxActive = 0;
  for (const line of events) {
    const [kind, pid] = line.split(" ");
    if (kind === "enter") {
      assert.equal(active.has(pid), false, "同一进程不应重入");
      active.add(pid);
    } else {
      assert.equal(active.has(pid), true);
      active.delete(pid);
    }
    maxActive = Math.max(maxActive, active.size);
  }
  assert.equal(maxActive, 1, "任一时刻只能有一个进程持锁");
  assert.equal(active.size, 0);
});
