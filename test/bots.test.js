"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

const { writeStubOrca } = require("./helpers/stub-orca");
const { getBotNames } = require("../bridge/lib/bots");

function tmp() {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "a2orca-bots-"));
  return { root, cachePath: path.join(root, "bots.json"), env: { ...process.env } };
}

test("bots：没有缓存时拉一次 orca bot list 并写缓存", () => {
  const t = tmp();
  const bin = writeStubOrca(path.join(t.root, "bin"));
  const env = { ...t.env, ORCA_CLI_COMMAND: bin };
  const r = getBotNames({ bin, cachePath: t.cachePath, env, now: 1000 });
  assert.equal(r.ok, true);
  assert.deepEqual(r.bots, ["主", "Eggbot", "投研｜周会"]);
  assert.equal(r.source, "live");
  const cached = JSON.parse(fs.readFileSync(t.cachePath, "utf8"));
  assert.deepEqual(cached.bots, ["主", "Eggbot", "投研｜周会"]);
  assert.equal(cached.fetchedAt, 1000);
});

test("bots：缓存还新鲜就不再调 orca（bin 为 null 也能返回）", () => {
  const t = tmp();
  const bin = writeStubOrca(path.join(t.root, "bin"));
  getBotNames({ bin, cachePath: t.cachePath, env: { ...t.env, ORCA_CLI_COMMAND: bin }, now: 1000 });
  const r = getBotNames({ bin: null, cachePath: t.cachePath, env: t.env, now: 1000 + 60_000 });
  assert.equal(r.ok, true);
  assert.equal(r.source, "cache");
  assert.equal(r.stale, false);
  assert.deepEqual(r.bots, ["主", "Eggbot", "投研｜周会"]);
});

test("bots：缓存过期且拉不到时用旧缓存并标 stale", () => {
  const t = tmp();
  const bin = writeStubOrca(path.join(t.root, "bin"));
  getBotNames({ bin, cachePath: t.cachePath, env: { ...t.env, ORCA_CLI_COMMAND: bin }, now: 1000 });
  const r = getBotNames({ bin: null, cachePath: t.cachePath, env: t.env, now: 1000 + 365 * 86_400_000 });
  assert.equal(r.ok, true);
  assert.equal(r.source, "cache");
  assert.equal(r.stale, true);
  // 用旧缓存就得原样返回缓存里的 bot；骨架里原来写的两个名字与上面写入的三条对不上。
  assert.deepEqual(r.bots, ["主", "Eggbot", "投研｜周会"]);
});

test("bots：既没缓存也找不到 orca 时报错", () => {
  const t = tmp();
  const r = getBotNames({ bin: null, cachePath: t.cachePath, env: t.env, now: 1000 });
  assert.equal(r.ok, false);
  assert.match(r.error, /orca/);
});

test("bots：orca 输出不是 bot 列表时不写缓存", () => {
  const t = tmp();
  const bad = path.join(t.root, "bin", "orca");
  fs.mkdirSync(path.dirname(bad), { recursive: true });
  fs.writeFileSync(bad, '#!/bin/sh\necho "not json"\n', { mode: 0o755 });
  const r = getBotNames({ bin: bad, cachePath: t.cachePath, env: t.env, now: 1000 });
  assert.equal(r.ok, false);
  assert.equal(fs.existsSync(t.cachePath), false);
});
