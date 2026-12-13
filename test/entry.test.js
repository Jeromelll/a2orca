"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");

const { resolveChat, chatArgv, parseSessionId, withEntry, entryName } = require("../bridge/lib/entry");

test("resolveChat：配置里有入口会话就直接用", () => {
  const r = resolveChat({ config: { entryChats: { 主: "abc" } }, bot: "主", mode: "entry" });
  assert.deepEqual(r, { chat: "abc", mode: "entry", reused: true });
});

test("resolveChat：没有入口会话就是新建一个，并且要记下来", () => {
  const r = resolveChat({ config: { entryChats: {} }, bot: "主", mode: "entry" });
  assert.deepEqual(r, { chat: null, mode: "new", reused: false });
});

test("resolveChat：⌘Enter 的显式新建永远开新会话", () => {
  const r = resolveChat({ config: { entryChats: { 主: "abc" } }, bot: "主", mode: "new" });
  assert.deepEqual(r, { chat: null, mode: "new", reused: false });
});

test("chatArgv：没有会话 id 时才出现 new", () => {
  assert.deepEqual(chatArgv(null), ["--chat", "new"]);
  assert.deepEqual(chatArgv("abc"), ["--chat", "abc"]);
});

test("parseSessionId：从 to_handle 取出会话 id", () => {
  assert.equal(parseSessionId("orca_session_id:abc-123"), "abc-123");
  assert.equal(parseSessionId("bot:5976d811"), null);
  assert.equal(parseSessionId(""), null);
  assert.equal(parseSessionId(undefined), null);
});

test("withEntry：写入新入口会话，不污染原对象", () => {
  const config = { entryChats: { Eggbot: "keep" } };
  const next = withEntry(config, "主", "new-id");
  assert.deepEqual(next.entryChats, { Eggbot: "keep", 主: "new-id" });
  assert.deepEqual(config.entryChats, { Eggbot: "keep" });
});

test("entryName：入口会话的固定标题", () => {
  assert.equal(entryName("主"), "[入口] 主");
  assert.equal(entryName("投研｜周会"), "[入口] 投研｜周会");
});
