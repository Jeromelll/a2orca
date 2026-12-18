"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

const {
  idFor,
  createEntry,
  updateEntry,
  readEntry,
  listEntries,
  byStatus,
  isStalePending,
  isRetryable,
  retryableEntries,
  STALE_PENDING_MS,
} = require("../bridge/lib/outbox");

function tmpDir() {
  return fs.mkdtempSync(path.join(os.tmpdir(), "a2orca-outbox-"));
}

test("idFor：时间戳可排序，后缀随机", () => {
  const id = idFor(new Date("2026-12-13T19:35:01.123Z"), "a1b2c3");
  assert.equal(id, "20261213T193501123Z-a1b2c3");
});

test("createEntry：先落盘为 pending，文件名就是 id，0600", () => {
  const dir = tmpDir();
  const e = createEntry(dir, { bot: "主", subject: "[入口] T", body: "B", chatMode: "entry" });
  assert.match(e.id, /^\d{8}T\d{9}Z-[0-9a-f]{6}$/);
  assert.equal(e.path, path.join(dir, `${e.id}.json`));
  const raw = JSON.parse(fs.readFileSync(e.path, "utf8"));
  assert.equal(raw.status, "pending");
  assert.equal(raw.bot, "主");
  assert.equal(raw.body, "B");
  assert.equal(fs.statSync(e.path).mode & 0o777, 0o600);
});

test("updateEntry：改成 sent 并写回结果字段", () => {
  const dir = tmpDir();
  const e = createEntry(dir, { bot: "主", subject: "s", body: "b" });
  const next = updateEntry(dir, e.id, { status: "sent", messageId: "m1", chatId: "c1" });
  assert.equal(next.status, "sent");
  const back = readEntry(dir, e.id);
  assert.equal(back.messageId, "m1");
  assert.equal(back.chatId, "c1");
  assert.ok(back.updatedAt >= back.createdAt);
});

test("updateEntry：不存在时返回 null，不建文件", () => {
  const dir = tmpDir();
  assert.equal(updateEntry(dir, "nope", { status: "sent" }), null);
  assert.deepEqual(fs.existsSync(path.join(dir, "nope.json")), false);
});

test("listEntries：新的在前，可按状态过滤", () => {
  const dir = tmpDir();
  const a = createEntry(dir, { bot: "主", subject: "a", body: "" }, { now: 1000 });
  const b = createEntry(dir, { bot: "主", subject: "b", body: "" }, { now: 2000 });
  updateEntry(dir, a.id, { status: "failed", error: "boom" });
  const all = listEntries(dir);
  assert.deepEqual(all.map((x) => x.subject), ["b", "a"]);
  assert.deepEqual(byStatus(all, "failed").map((x) => x.id), [a.id]);
  assert.deepEqual(byStatus(all, "pending").map((x) => x.id), [b.id]);
});

test("listEntries：目录不存在时返回空数组", () => {
  assert.deepEqual(listEntries(path.join(tmpDir(), "missing")), []);
});

test("listEntries：坏文件跳过，不影响其它条目", () => {
  const dir = tmpDir();
  createEntry(dir, { bot: "主", subject: "ok", body: "" });
  fs.writeFileSync(path.join(dir, "broken.json"), "{not json");
  assert.equal(listEntries(dir).length, 1);
});

test("pending 陈旧判定：超过 STALE_PENDING_MS 才算中断，可被 retry 选中；新 pending/failed 规则", () => {
  const now = Date.parse("2026-12-18T04:00:00Z");
  const old = new Date(now - STALE_PENDING_MS - 1000).toISOString();
  const recent = new Date(now - 30 * 1000).toISOString();
  const stalePending = { id: "a", status: "pending", createdAt: old, updatedAt: old };
  const freshPending = { id: "b", status: "pending", createdAt: recent, updatedAt: recent };
  const failed = { id: "c", status: "failed", createdAt: recent, updatedAt: recent };
  const sent = { id: "d", status: "sent", createdAt: old, updatedAt: old };
  assert.equal(isStalePending(stalePending, { now }), true);
  assert.equal(isStalePending(freshPending, { now }), false);
  assert.equal(isStalePending(failed, { now }), false);
  assert.equal(isRetryable(stalePending, { now }), true);
  assert.equal(isRetryable(freshPending, { now }), false);
  assert.equal(isRetryable(failed, { now }), true);
  assert.equal(isRetryable(sent, { now }), false);
  assert.deepEqual(
    retryableEntries([stalePending, freshPending, failed, sent], { now }).map((e) => e.id),
    ["a", "c"]
  );
  // updatedAt 比 createdAt 新时按 updatedAt 看是否仍在安全阈值内。
  const touched = { id: "e", status: "pending", createdAt: old, updatedAt: recent };
  assert.equal(isStalePending(touched, { now }), false);
});
