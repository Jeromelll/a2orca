"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

const { paths } = require("../bridge/lib/config");
const { planScreenshots, storeScreenshots } = require("../bridge/lib/screenshots");

function tmpEnv(label = "a2orca-shots-") {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), label));
  const home = path.join(root, "Application Support", "a2orca");
  return { root, env: { A2ORCA_HOME: home } };
}

function writeShot(dir, name, body) {
  fs.mkdirSync(dir, { recursive: true });
  const file = path.join(dir, name);
  fs.writeFileSync(file, body);
  return file;
}

test("paths：screenshots 默认在 <home>/screenshots", () => {
  const { env } = tmpEnv();
  assert.equal(paths(env).screenshots, path.join(env.A2ORCA_HOME, "screenshots"));
});

test("planScreenshots：返回持久目录下的目标路径，文件名含原 basename，且不落盘", () => {
  const { root, env } = tmpEnv();
  const source = writeShot(path.join(root, "T", "A2Orca"), "appshot-1797315573-7616.png", "PNG-DEMO-1");

  const planned = planScreenshots([source], { env });
  assert.equal(planned.length, 1);
  const target = planned[0];
  assert.equal(path.dirname(target), paths(env).screenshots);
  assert.ok(path.basename(target).endsWith("appshot-1797315573-7616.png"));
  assert.ok(path.basename(target).includes("appshot-1797315573-7616.png"));
  assert.equal(fs.existsSync(paths(env).screenshots), false, "dry-run 的 plan 不能创建目录或写文件");

  // 同内容 + 同 basename 定位到同一个目标；不同内容或不同 basename 互不覆盖。
  assert.deepEqual(planScreenshots([source], { env }), planned);
  const otherContent = writeShot(path.join(root, "T2"), "appshot-1797315573-7616.png", "PNG-DEMO-2");
  assert.notEqual(planScreenshots([otherContent], { env })[0], target);
  const otherName = writeShot(path.join(root, "T3"), "other.png", "PNG-DEMO-1");
  assert.notEqual(planScreenshots([otherName], { env })[0], target);
});

test("planScreenshots：源文件不存在时回退原路径", () => {
  const { env } = tmpEnv();
  const missing = path.join(os.tmpdir(), "a2orca-missing-shot.png");
  assert.deepEqual(planScreenshots([missing], { env }), [missing]);
});

test("storeScreenshots：复制到持久目录，逐字节一致，文件名含 basename", () => {
  const { root, env } = tmpEnv();
  const source = writeShot(path.join(root, "T", "A2Orca"), "appshot-abc.png", "PNG-BYTES-\u0000-\u00ff");
  const [stored] = storeScreenshots([source], { env });

  assert.equal(path.dirname(stored), paths(env).screenshots);
  assert.ok(path.basename(stored).endsWith("appshot-abc.png"));
  assert.ok(fs.existsSync(stored));
  assert.deepEqual(fs.readFileSync(stored), fs.readFileSync(source));
});

test("storeScreenshots：重复保存同一张图不重复增生", () => {
  const { root, env } = tmpEnv();
  const source = writeShot(path.join(root, "T", "A2Orca"), "appshot-same.png", "SAME-BYTES");

  const first = storeScreenshots([source], { env });
  const second = storeScreenshots([source, source], { env });
  assert.equal(first[0], second[0]);
  assert.equal(second[0], second[1]);
  const files = fs.readdirSync(paths(env).screenshots);
  assert.equal(files.length, 1);
  assert.equal(files[0], path.basename(first[0]));
});

test("storeScreenshots：源文件缺失时逐个回退原路径、不抛错，并回报回退事件", () => {
  const { root, env } = tmpEnv();
  const good = writeShot(path.join(root, "T", "A2Orca"), "good.png", "GOOD");
  const missing = path.join(root, "T", "A2Orca", "missing.png");
  const fallbacks = [];
  const stored = storeScreenshots([good, missing], {
    env,
    onFallback: (info) => fallbacks.push(info),
  });

  assert.equal(stored.length, 2);
  assert.ok(fs.existsSync(stored[0]));
  assert.equal(stored[1], missing);
  assert.equal(fallbacks.length, 1);
  assert.equal(fallbacks[0].source, missing);
  assert.ok(fallbacks[0].error);
});

test("storeScreenshots：目标目录不可用时回退原路径、不抛错", () => {
  const { root, env } = tmpEnv();
  const source = writeShot(path.join(root, "T", "A2Orca"), "blocked.png", "BLOCKED");
  // 把 screenshots 目录位置占成普通文件，mkdir 必然失败。
  fs.mkdirSync(env.A2ORCA_HOME, { recursive: true });
  fs.writeFileSync(paths(env).screenshots, "not a directory");
  const fallbacks = [];
  const stored = storeScreenshots([source], { env, onFallback: (info) => fallbacks.push(info) });

  assert.deepEqual(stored, [source]);
  assert.equal(fallbacks.length, 1);
  assert.equal(fallbacks[0].source, source);
});
