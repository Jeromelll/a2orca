"use strict";

// content.js 的轻量离屏回归：用最小假 DOM/chrome 驱动真实扩展脚本，验证 Bot 列表为空或旧 currentBot 失效时
// 会清掉存储里的旧 Bot、禁用发送、不向不存在的 Bot 发消息。
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

const core = require("../extension/core.js");

class FakeElement {
  constructor(tag) {
    this.tagName = String(tag || "div").toUpperCase();
    this.style = {};
    this.children = [];
    this.attributes = {};
    this.listeners = {};
    this.hidden = false;
    this.disabled = false;
    this.selected = false;
    this.className = "";
    this._textContent = "";
    this._value = "";
    this.offsetWidth = 120;
    this.offsetHeight = 40;
    this.parentElement = null;
  }
  setAttribute(key, value) {
    this.attributes[key] = value;
  }
  addEventListener(type, fn) {
    (this.listeners[type] || (this.listeners[type] = [])).push(fn);
  }
  appendChild(child) {
    this.children.push(child);
    child.parentElement = this;
    return child;
  }
  contains() {
    return false;
  }
  focus() {}
  get textContent() {
    return this._textContent;
  }
  set textContent(value) {
    this._textContent = String(value == null ? "" : value);
    if (this.tagName === "SELECT") this.children = [];
  }
  get value() {
    if (this.tagName === "SELECT") {
      const selected = this.children.find((option) => option.selected) || this.children[0];
      return selected ? selected.value : "";
    }
    return this._value;
  }
  set value(value) {
    this._value = String(value == null ? "" : value);
    if (this.tagName === "SELECT") {
      for (const option of this.children) option.selected = option.value === this._value;
    }
  }
  emit(type, event = {}) {
    for (const fn of [...(this.listeners[type] || [])]) fn({ preventDefault() {}, ...event });
  }
}

function makeContentEnv({ storedBot = "", botsResponse = { ok: true, bots: [] } }) {
  const storage = storedBot ? { bot: storedBot } : {};
  const storageWrites = [];
  const sentMessages = [];
  const docListeners = {};
  const windowListeners = {};

  const btn = new FakeElement("div");
  const panel = new FakeElement("div");
  const ta = new FakeElement("textarea");
  const statusEl = new FakeElement("div");
  const selectEl = new FakeElement("select");
  const quoteEl = new FakeElement("div");
  const sendBtn = new FakeElement("button");
  const cancelBtn = new FakeElement("button");
  const toastEl = new FakeElement("div");

  const shadowMap = {
    ".btn": btn,
    ".panel": panel,
    "textarea": ta,
    ".status": statusEl,
    "select.bot": selectEl,
    ".quote": quoteEl,
    "[data-send]": sendBtn,
    "[data-cancel]": cancelBtn,
    ".toast": toastEl,
  };
  const shadow = {
    innerHTML: "",
    querySelector(selector) {
      return shadowMap[selector] || new FakeElement("div");
    },
  };
  const documentElement = new FakeElement("html");
  documentElement.contains = (node) => documentElement.children.includes(node);
  const root = new FakeElement("div");
  root.attachShadow = () => shadow;
  const document = {
    title: "测试页面",
    documentElement,
    createElement(tag) {
      const el = new FakeElement(tag);
      if (tag === "div") el.attachShadow = () => shadow;
      return el;
    },
    addEventListener(type, fn) {
      (docListeners[type] || (docListeners[type] = [])).push(fn);
    },
  };
  const selection = {
    rangeCount: 1,
    isCollapsed: false,
    toString: () => "选中的一段文字",
    anchorNode: { nodeType: 3, parentElement: null },
    getRangeAt: () => ({
      getBoundingClientRect: () => ({ left: 10, top: 10, right: 80, bottom: 30, width: 70, height: 20 }),
    }),
  };
  const window = {
    innerWidth: 1200,
    innerHeight: 800,
    OrcaCore: core,
    getSelection: () => selection,
    addEventListener(type, fn) {
      (windowListeners[type] || (windowListeners[type] = [])).push(fn);
    },
  };
  const chrome = {
    storage: {
      sync: {
        get(defaults, cb) {
          cb({ ...defaults, ...storage });
        },
        set(values, cb) {
          Object.assign(storage, values);
          storageWrites.push({ ...values });
          if (cb) cb();
        },
      },
    },
    runtime: {
      lastError: undefined,
      sendMessage(msg, cb) {
        sentMessages.push(msg);
        if (msg && msg.type === "bots") {
          cb(JSON.parse(JSON.stringify(botsResponse)));
        } else if (msg && msg.type === "ask") {
          cb({ ok: true });
        } else {
          cb({ ok: true });
        }
      },
    },
  };
  const context = {
    window,
    document,
    chrome,
    navigator: { platform: "MacIntel", userAgentData: { platform: "macOS" } },
    location: { href: "https://example.test/page" },
    setTimeout(fn) {
      fn();
      return 1;
    },
    clearTimeout() {},
    console,
  };
  const source = fs.readFileSync(path.join(__dirname, "..", "extension", "content.js"), "utf8");
  vm.runInNewContext(source, context, { filename: "content.js" });
  return { btn, panel, ta, statusEl, selectEl, sendBtn, cancelBtn, storage, storageWrites, sentMessages, docListeners, windowListeners };
}

function openPanel(env) {
  for (const fn of env.docListeners.mouseup || []) fn({});
  env.btn.emit("click");
}

test("content：Bot 列表为空时清掉旧 currentBot、禁用发送并明确提示，不发 ask", () => {
  const env = makeContentEnv({ storedBot: "已暂停的旧Bot", botsResponse: { ok: true, bots: [] } });
  openPanel(env);

  assert.deepEqual(env.storage, { bot: "" });
  assert.ok(env.storageWrites.some((w) => w.bot === ""));
  assert.equal(env.selectEl.children.length, 1);
  assert.equal(env.selectEl.children[0].textContent, "无可用 Bot");
  assert.equal(env.selectEl.disabled, true);
  assert.equal(env.sendBtn.disabled, true);
  assert.match(env.statusEl.textContent, /没有可用的 Bot/);

  env.ta.value = "发送测试";
  env.sendBtn.emit("click");
  assert.equal(env.sentMessages.some((m) => m && m.type === "ask"), false);
});

test("content：旧 currentBot 已删除/paused 但还有别的 Bot 时，清掉旧选项并回到默认 Bot，不发送旧 Bot", () => {
  const env = makeContentEnv({
    storedBot: "已删除的旧Bot",
    botsResponse: { ok: true, bots: ["助理", "翻译"] },
  });
  openPanel(env);

  assert.deepEqual(env.storage, { bot: "" });
  const optionValues = env.selectEl.children.map((o) => o.value);
  assert.deepEqual(optionValues, ["", "助理", "翻译"]);
  assert.equal(optionValues.includes("已删除的旧Bot"), false);
  assert.equal(env.selectEl.value, "");
  assert.equal(env.selectEl.disabled, false);
  assert.equal(env.sendBtn.disabled, false);

  env.ta.value = "发送测试";
  env.sendBtn.emit("click");
  const asks = env.sentMessages.filter((m) => m && m.type === "ask");
  assert.equal(asks.length, 1);
  assert.equal(asks[0].bot, "");
  assert.notEqual(asks[0].bot, "已删除的旧Bot");
});

test("content：已保存的 currentBot 仍在列表里时保持选中并可正常发送", () => {
  const env = makeContentEnv({
    storedBot: "翻译",
    botsResponse: { ok: true, bots: ["助理", "翻译"] },
  });
  openPanel(env);

  assert.deepEqual(env.storage, { bot: "翻译" });
  assert.deepEqual(env.selectEl.children.map((o) => o.value), ["助理", "翻译"]);
  assert.equal(env.selectEl.value, "翻译");
  assert.equal(env.sendBtn.disabled, false);

  env.ta.value = "翻译一下";
  env.sendBtn.emit("click");
  const asks = env.sentMessages.filter((m) => m && m.type === "ask");
  assert.equal(asks.length, 1);
  assert.equal(asks[0].bot, "翻译");
});
