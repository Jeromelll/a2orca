"use strict";

const crypto = require("node:crypto");
const fs = require("node:fs");
const path = require("node:path");

const { writeFileAtomic } = require("./config");

// 发送前先落盘的队列。每条一个 JSON 文件，文件名就是 id（时间戳在前，天然可排序）。
// pending → sent / failed；retry 只重发 failed，成功就地把同一条改成 sent。
// 写入走临时文件 + rename：并发 queue 读取或中途崩溃不会看到半截 JSON。

function idFor(date = new Date(), rand = crypto.randomBytes(3).toString("hex")) {
  const stamp = date.toISOString().replace(/[-:]/g, "").replace(".", "");
  return `${stamp}-${rand}`;
}

function entryPath(dir, id) {
  return path.join(dir, `${id}.json`);
}

function writeEntry(file, entry) {
  const { path: _ignored, ...body } = entry;
  fs.mkdirSync(path.dirname(file), { recursive: true });
  writeFileAtomic(file, `${JSON.stringify(body, null, 2)}\n`, 0o600);
  return body;
}

function createEntry(dir, fields = {}, { now } = {}) {
  const at = now == null ? new Date() : new Date(now);
  const id = idFor(at);
  const createdAt = at.toISOString();
  const entry = {
    id,
    status: "pending",
    createdAt,
    updatedAt: createdAt,
    attempts: 0,
    ...fields,
  };
  const file = entryPath(dir, id);
  writeEntry(file, entry);
  return { ...entry, path: file };
}

function readEntry(dir, id) {
  try {
    return JSON.parse(fs.readFileSync(entryPath(dir, id), "utf8"));
  } catch {
    return null;
  }
}

function updateEntry(dir, id, fields = {}) {
  const current = readEntry(dir, id);
  if (!current) return null;
  const next = {
    ...current,
    ...fields,
    id,
    updatedAt: new Date().toISOString(),
  };
  const file = entryPath(dir, id);
  writeEntry(file, next);
  return { ...next, path: file };
}

function listEntries(dir) {
  let names;
  try {
    names = fs.readdirSync(dir);
  } catch {
    return [];
  }
  const entries = [];
  for (const name of names) {
    if (!name.endsWith(".json")) continue;
    const file = path.join(dir, name);
    try {
      const entry = JSON.parse(fs.readFileSync(file, "utf8"));
      if (!entry || typeof entry !== "object" || !entry.id) continue;
      entries.push({ ...entry, path: file });
    } catch {
      /* 坏文件跳过，不影响其它条目 */
    }
  }
  entries.sort((a, b) => {
    const at = String(a.createdAt || "");
    const bt = String(b.createdAt || "");
    if (at !== bt) return at < bt ? 1 : -1;
    return String(b.id).localeCompare(String(a.id));
  });
  return entries;
}

function byStatus(entries, status) {
  return entries.filter((e) => e.status === status);
}

module.exports = { idFor, createEntry, updateEntry, readEntry, listEntries, byStatus };
