"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");

const { resolveDefaultBot } = require("../bridge/lib/default-bot");

test("default-bot：配置的 targetBot 有效时优先", () => {
  assert.equal(resolveDefaultBot({ configured: "翻译", bots: ["助理", "翻译"] }), "翻译");
  assert.equal(resolveDefaultBot({ configured: "主", bots: ["主", "翻译"] }), "主");
});

test("default-bot：配置缺省或指向已删除 Bot 时，有「主」兼容用它，否则取列表第一个", () => {
  assert.equal(resolveDefaultBot({ configured: "", bots: ["助理", "主", "翻译"] }), "主");
  assert.equal(resolveDefaultBot({ configured: "已删除", bots: ["主", "助理"] }), "主");
  assert.equal(resolveDefaultBot({ configured: "", bots: ["助理", "翻译"] }), "助理");
  assert.equal(resolveDefaultBot({ configured: "已删除", bots: ["助理", "翻译"] }), "助理");
});

test("default-bot：Bot 列表为空时返回空字符串，绝不凭空发明「主」", () => {
  assert.equal(resolveDefaultBot({ configured: "", bots: [] }), "");
  assert.equal(resolveDefaultBot({ configured: "主", bots: [] }), "");
  assert.equal(resolveDefaultBot({ configured: null, bots: null }), "");
});
