"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

const core = require("../extension/core.js");
const bridge = require("../bridge/lib/compose.js");

test("core：正文与桥的正文格式完全一致（防止两套拼装漂移）", () => {
  const cases = [
    { title: "Example", url: "https://x.test/a", sourceApp: "Chrome", text: "a\nb", instruction: "做事" },
    { text: "只有文字" },
    { files: ["/tmp/a.txt", "/tmp/b"] },
    { title: "T", text: "", files: ["/x"], sourceApp: "Finder" },
    { text: "长".repeat(20000) },
    // 截断点正好落在 emoji 的代理对中间
    { text: "a".repeat(core.MAX_SELECTION - 1) + "😀" + "b".repeat(20) },
    // 截图内联（含空格路径）
    { sourceApp: "Safari", images: ["/tmp/appshot-1.png"], instruction: "看图" },
    // AppShot AX 可读文本流
    {
      sourceApp: "Google Chrome",
      images: ["/tmp/appshot-1.png"],
      appshot: {
        appName: "Google Chrome",
        bundleId: "com.google.Chrome",
        windowTitle: "Q3 财报",
        axStatus: "ok",
        axText: "Q3 财报\n摘要\n营收 42%",
      },
      instruction: "看财报",
    },
    // AppShot OCR 兜底来源标注
    {
      sourceApp: "Safari",
      images: ["/tmp/shot.png"],
      appshot: {
        appName: "Safari",
        bundleId: "com.apple.Safari",
        windowTitle: "文档",
        axStatus: "ax_not_granted",
        axText: "截图 OCR 正文",
        windowTextSource: "ocr",
      },
    },
    // AppShot AX + OCR 来源标注
    {
      sourceApp: "Safari",
      images: ["/tmp/shot.png"],
      appshot: {
        appName: "Safari",
        bundleId: "com.apple.Safari",
        windowTitle: "文档",
        axStatus: "ok",
        axText: "AX 正文\n\n[OCR 补充]\nOCR 补充行",
        windowTextSource: "ax+ocr",
      },
    },
    // 3.1.0 AppShot AX 降级状态
    {
      sourceApp: "Safari",
      images: ["/tmp/shot.png"],
      appshot: {
        appName: "Safari",
        bundleId: "com.apple.Safari",
        windowTitle: "",
        axStatus: "ax_not_granted",
        axText: "",
      },
    },
    // 3.1.0 AppShot AX 超长截断（代理对边界）
    {
      sourceApp: "Safari",
      images: ["/tmp/shot.png"],
      appshot: {
        appName: "Safari",
        bundleId: "com.apple.Safari",
        windowTitle: "T",
        axStatus: "ok",
        axText: "a".repeat(core.MAX_AX_TEXT - 1) + "😀" + "b".repeat(20),
      },
      instruction: "看",
    },
    // 3.1.0 AppShot AX 已带 Swift 截断标记（>12000 code point）不重复截断
    {
      sourceApp: "Safari",
      images: ["/tmp/shot.png"],
      appshot: {
        appName: "Safari",
        bundleId: "com.apple.Safari",
        windowTitle: "T",
        axStatus: "ok",
        axText: "字".repeat(12050) + "\n…（窗口文字过长已截断：原 20000 字，保留前 12050 字）",
      },
      instruction: "看",
    },
    {
      title: "问答",
      sourceApp: "Safari",
      text: "重点句子",
      images: [
        "/Users/demo/Library/Application Support/a2orca/screenshots/sha-appshot 1.png",
        "/tmp/appshot-2.png",
      ],
      instruction: "讲讲这道题",
    },
  ];
  for (const c of cases) {
    assert.equal(core.composeBody(c), bridge.composeBody(c), JSON.stringify(c).slice(0, 80));
  }
});

test("core：subject 与桥一致", () => {
  assert.equal(core.buildSubject({ title: "标题" }), bridge.buildSubject({ title: "标题" }));
  assert.equal(core.buildSubject({ text: "一二" }), bridge.buildSubject({ text: "一二" }));
  assert.equal(core.buildSubject({ title: "T", prefix: "[新会话]" }), bridge.buildSubject({ title: "T", prefix: "[新会话]" }));
});

test("core：Enter 发入口会话，⌘/Ctrl+Enter 新建会话", () => {
  const base = { key: "Enter", shiftKey: false, metaKey: false, ctrlKey: false };
  assert.equal(core.enterIntent({ ...base, isMac: true }), "entry");
  assert.equal(core.enterIntent({ ...base, isMac: true, metaKey: true }), "new");
  assert.equal(core.enterIntent({ ...base, isMac: false, ctrlKey: true }), "new");
  assert.equal(core.enterIntent({ ...base, isMac: true, ctrlKey: true }), null);
  assert.equal(core.enterIntent({ ...base, isMac: false, metaKey: true }), null);
  assert.equal(core.enterIntent({ ...base, isMac: true, shiftKey: true }), null);
  assert.equal(core.enterIntent({ ...base, isMac: true, key: "a" }), null);
});

test("core：buildSendRequest 带 bot / 模式 / 正文 / 原始字段", () => {
  const req = core.buildSendRequest({
    bot: "投研｜周会",
    mode: "new",
    text: "hi",
    title: "T",
    url: "https://e.test",
    sourceApp: "Chrome",
    instruction: "看看",
  });
  assert.equal(req.type, "ask");
  assert.equal(req.bot, "投研｜周会");
  assert.equal(req.mode, "new");
  assert.equal(req.subject, "[新会话] T");
  assert.equal(req.text, "hi");
  assert.equal(req.url, "https://e.test");
  assert.ok(req.body.startsWith("来源：T\nURL：https://e.test\n来源 App：Chrome"));
  assert.ok(!("--chat" in req));
});

test("core：状态机 —— 提交中禁用按钮", () => {
  const s0 = { ...core.initialState(), open: true };
  const { state } = core.step(s0, { type: "submit", draft: "hi" });
  assert.equal(state.disabled, true);
  assert.equal(state.statusKind, "busy");
  assert.equal(state.draft, "hi");
});

test("core：状态机 —— 成功后收起、清空草稿、弹提示", () => {
  const s0 = { ...core.initialState(), open: true };
  const submitted = core.step(s0, { type: "submit", draft: "hi" }).state;
  const { state, effects } = core.step(submitted, { type: "result", result: { ok: true } });
  assert.equal(state.open, false);
  assert.equal(state.draft, "");
  assert.equal(state.disabled, false);
  assert.deepEqual(effects, [{ type: "toast", text: "已发送", kind: "ok" }]);
});

test("core：状态机 —— 已入队时收起并提示手动 retry", () => {
  const s0 = { ...core.initialState(), open: true };
  const submitted = core.step(s0, { type: "submit", draft: "hi" }).state;
  const { state, effects } = core.step(submitted, {
    type: "result",
    result: { ok: false, queued: true, error: "orca 超时" },
  });
  assert.equal(state.open, false);
  assert.deepEqual(effects, [{ type: "toast", text: "已入队，运行 a2orca retry 重发", kind: "warn" }]);
});

test("core：状态机 —— 发送中忽略关闭，草稿不丢（滚动/点外面不再清空）", () => {
  const s0 = { ...core.initialState(), open: true };
  let s = core.step(s0, { type: "submit", draft: "重要指令别丢" }).state;
  assert.equal(s.disabled, true);

  // 发送中滚动页面 / 点面板外面 / 按 Esc 都会走 close
  const closed = core.step(s, { type: "close" });
  assert.equal(closed.state.open, true);
  assert.equal(closed.state.disabled, true);
  assert.equal(closed.state.draft, "重要指令别丢");

  s = core.step(closed.state, { type: "result", result: { ok: false, queued: false, error: "本地桥没装好" } }).state;
  assert.equal(s.open, true);
  assert.equal(s.draft, "重要指令别丢");
  assert.equal(s.disabled, false);
  assert.equal(s.status, "本地桥没装好");
});

test("core：buildSendRequest 未指定 bot 时不硬编码「主」", () => {
  const req = core.buildSendRequest({ text: "x", title: "T" });
  assert.notEqual(req.bot, "主");
  assert.equal(req.bot, "");
});

test("扩展源码不再把「主」写死为兜底 Bot", () => {
  const dir = path.join(__dirname, "..", "extension");
  for (const f of ["core.js", "background.js", "content.js", "options.js", "options.html"]) {
    const src = fs.readFileSync(path.join(dir, f), "utf8");
    assert.equal(/["'>]主["'<]/.test(src), false, `${f} 仍把「主」写死为 Bot`);
  }
});

test("core：buildSendRequest 把页面标题带给宿主", () => {
  const req = core.buildSendRequest({ text: "x", title: "重要财报标题", sourceApp: "Chrome" });
  assert.equal(req.title, "重要财报标题");
  const blank = core.buildSendRequest({ text: "x" });
  assert.equal(blank.title, "");
});

test("core：状态机 —— 失败保留草稿、面板不关、按钮恢复", () => {
  const s0 = { ...core.initialState(), open: true };
  const submitted = core.step(s0, { type: "submit", draft: "还没发出去的话" }).state;
  const { state, effects } = core.step(submitted, {
    type: "result",
    result: { ok: false, queued: false, error: "找不到 orca" },
  });
  assert.equal(state.open, true);
  assert.equal(state.draft, "还没发出去的话");
  assert.equal(state.disabled, false);
  assert.equal(state.status, "找不到 orca");
  assert.equal(state.statusKind, "err");
  assert.deepEqual(effects, []);
});

test("core：parseSendResult 兜住本地桥缺失 / 无返回 / 入队", () => {
  assert.deepEqual(core.parseSendResult(undefined, "Could not establish connection"), {
    ok: false,
    queued: false,
    error: "Could not establish connection（本地桥没装好？）",
  });
  assert.equal(core.parseSendResult(undefined, "").error, "本地桥没有返回");
  assert.deepEqual(core.parseSendResult({ ok: true }), { ok: true, queued: false, error: "" });
  assert.deepEqual(core.parseSendResult({ ok: false, queued: true, error: "x" }), {
    ok: false,
    queued: true,
    error: "x",
  });
  assert.equal(core.parseSendResult({}).error, "没送出去");
});

test("core：parseBotsResult 给出名字列表或错误，空数组是成功的空列表", () => {
  assert.deepEqual(core.parseBotsResult({ ok: true, bots: ["主", "Eggbot"] }), {
    ok: true,
    bots: ["主", "Eggbot"],
    error: "",
  });
  assert.deepEqual(core.parseBotsResult({ ok: true, bots: [] }), { ok: true, bots: [], error: "" });
  assert.deepEqual(core.parseBotsResult({ ok: false, error: "x" }), { ok: false, bots: [], error: "x" });
  assert.equal(core.parseBotsResult({ ok: true }).error, "桥没有返回 bot 列表");
  assert.match(core.parseBotsResult(undefined, "port closed").error, /port closed/);
});

test("core：reconcileBotSelection 清掉空列表或 paused/已删除的旧 currentBot", () => {
  assert.deepEqual(core.reconcileBotSelection({ bots: [], currentBot: "主" }), {
    ok: true,
    bots: [],
    currentBot: "",
    clearStoredBot: true,
    noBots: true,
  });
  assert.deepEqual(core.reconcileBotSelection({ bots: [], currentBot: "" }), {
    ok: true,
    bots: [],
    currentBot: "",
    clearStoredBot: false,
    noBots: true,
  });
  assert.deepEqual(core.reconcileBotSelection({ bots: ["助理", "翻译"], currentBot: "已删除" }), {
    ok: true,
    bots: ["助理", "翻译"],
    currentBot: "",
    clearStoredBot: true,
    noBots: false,
  });
  assert.deepEqual(core.reconcileBotSelection({ bots: ["助理"], currentBot: "助理" }), {
    ok: true,
    bots: ["助理"],
    currentBot: "助理",
    clearStoredBot: false,
    noBots: false,
  });
  assert.deepEqual(core.reconcileBotSelection({ bots: ["助理"], currentBot: "" }), {
    ok: true,
    bots: ["助理"],
    currentBot: "",
    clearStoredBot: false,
    noBots: false,
  });
});

test("core：bumpDraft 只裁尾随空白，不清空用户内容", () => {
  assert.equal(core.normalizeDraft("  a \n\n"), "  a");
  assert.equal(core.normalizeDraft(null), "");
});

test("源码：core.js / content.js 里没有硬编码的 --chat new 默认路径", () => {
  const dir = path.join(__dirname, "..", "extension");
  for (const f of ["core.js", "content.js"]) {
    const src = fs.readFileSync(path.join(dir, f), "utf8");
    assert.ok(!/--chat/.test(src), `${f} 里出现了 --chat`);
    assert.ok(!/chat\s+new/.test(src), `${f} 里出现了 chat new`);
  }
});
