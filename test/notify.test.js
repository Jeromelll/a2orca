"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawnSync } = require("node:child_process");

const { buildScript, notifyFailure, DEFAULT_TITLE } = require("../bridge/lib/notify");
const { writeOsascriptStub } = require("./helpers/stub-orca");

function tmpDir(prefix = "a2orca-notify-") {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

function compile(script) {
  const out = path.join(tmpDir(), "t.scpt");
  return spawnSync("/usr/bin/osacompile", ["-e", script, "-o", out], { encoding: "utf8" });
}

test("buildScript：反斜杠先转义，以 \\ 结尾的报错不再让 osascript 编译失败", () => {
  const script = buildScript("path C:\\temp\\");
  assert.ok(script.includes("C:\\\\temp\\\\"), script);
  assert.ok(script.endsWith(`with title "${DEFAULT_TITLE}"`));

  if (!fs.existsSync("/usr/bin/osacompile")) return;
  const r = compile(script);
  assert.equal(r.status, 0, String(r.stderr || ""));
});

test("buildScript：双引号换成单引号，先截断后转义（结尾不会留半个转义）", () => {
  const quoted = buildScript('say "hi"');
  assert.ok(quoted.includes("say 'hi'"), quoted);

  const long = buildScript("\\".repeat(200));
  // 160 个原始反斜杠 → 转义成 320 个，结尾是完整的 \\ 而不是孤立的 \
  assert.equal((long.match(/\\/g) || []).length, 320);
  if (!fs.existsSync("/usr/bin/osacompile")) return;
  assert.equal(compile(long).status, 0);
});

test("notifyFailure：错误摘要真的进了 osascript（PATH stub 截获）", () => {
  const root = tmpDir();
  const bin = path.join(root, "bin");
  writeOsascriptStub(bin);
  const log = path.join(root, "notify.log");
  const env = { ...process.env, PATH: `${bin}:${process.env.PATH}`, A2ORCA_NOTIFY_LOG: log };

  notifyFailure("path C:\\temp\\", { env });

  const [line] = fs.readFileSync(log, "utf8").split("\n").filter(Boolean);
  assert.ok(line, "没有调用 osascript");
  assert.ok(line.includes("-e display notification"), line);
  assert.ok(line.includes("C:\\\\temp\\\\"), line);
  assert.ok(line.includes(DEFAULT_TITLE), line);
});
