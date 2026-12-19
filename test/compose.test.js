"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");

const {
  composeBody,
  buildSubject,
  buildNewChatSubject,
  truncate,
  MAX_SELECTION,
  MAX_AX_TEXT,
  DEFAULT_INSTRUCTION,
} = require("../bridge/lib/compose");

test("正文：完整字段按固定顺序排列", () => {
  const body = composeBody({
    title: "Example",
    url: "https://x.test/a",
    sourceApp: "Chrome",
    text: "line1\nline2",
    files: ["/a/b.txt"],
    instruction: "看看",
  });
  assert.equal(
    body,
    [
      "来源：Example",
      "URL：https://x.test/a",
      "来源 App：Chrome",
      "",
      "选中内容：",
      "> line1",
      "> line2",
      "",
      "文件：",
      "- /a/b.txt",
      "",
      "指令：看看",
    ].join("\n")
  );
});

test("正文：没有 url / 来源 App 就不写这两行", () => {
  const body = composeBody({ title: "T", text: "x" });
  assert.equal(
    body,
    ["来源：T", "", "选中内容：", "> x", "", `指令：${DEFAULT_INSTRUCTION}`].join("\n")
  );
});

test("正文：来源 App 与来源同名时不重复写一行", () => {
  const body = composeBody({ sourceApp: "Finder", files: ["/x"] });
  assert.equal(
    body,
    ["来源：Finder", "", "文件：", "- /x", "", `指令：${DEFAULT_INSTRUCTION}`].join("\n")
  );
});

test("正文：没有文字就不写选中内容块（只送文件）", () => {
  const body = composeBody({ files: ["/x", "/y"] });
  assert.equal(
    body,
    ["来源：剪贴板/服务", "", "文件：", "- /x", "- /y", "", `指令：${DEFAULT_INSTRUCTION}`].join("\n")
  );
});

test("正文：没有文字也没有文件时仍给出来源与指令", () => {
  const body = composeBody({});
  assert.equal(body, ["来源：剪贴板/服务", "", `指令：${DEFAULT_INSTRUCTION}`].join("\n"));
});

test("正文：显式 instruction 覆盖配置默认话术", () => {
  const body = composeBody({ text: "x", instruction: "短一点", defaultInstruction: "配置默认" });
  assert.ok(body.endsWith("指令：短一点"));
});

test("正文：instruction 为空时回落到配置默认话术", () => {
  const body = composeBody({ text: "x", instruction: "   ", defaultInstruction: "配置默认" });
  assert.ok(body.endsWith("指令：配置默认"));
});

test("正文：CRLF 归一，首尾空白裁掉，保留空行", () => {
  const body = composeBody({ text: "  a\r\n\r\nb  \n" });
  assert.ok(body.includes("> a\n> \n> b"));
});

test("正文：超过 12000 字截断并标注", () => {
  const long = "字".repeat(MAX_SELECTION + 50);
  const body = composeBody({ text: long });
  assert.ok(body.includes(`共 ${MAX_SELECTION + 50} 字`));
  const quoted = body.split("选中内容：\n")[1].split("\n")[0];
  assert.equal(quoted, "> " + "字".repeat(MAX_SELECTION));
});

test("truncate：短文本原样返回", () => {
  assert.deepEqual(truncate("abc", 10), { text: "abc", truncated: false, originalLength: 3 });
});

test("subject：有标题用标题前 60 字", () => {
  const s = buildSubject({ title: "标".repeat(80) });
  assert.equal(s, "[入口] " + "标".repeat(60));
});

test("subject：没标题用字数", () => {
  assert.equal(buildSubject({ text: "一二三" }), "[入口] 选中内容 3 字");
});

test("subject：只送文件用文件个数", () => {
  assert.equal(buildSubject({ files: ["/a", "/b"] }), "[入口] 2 个文件");
});

test("subject：前缀可换（新建会话）", () => {
  assert.equal(buildSubject({ title: "T", prefix: "[新会话]" }), "[新会话] T");
});

test("subject：标题里的换行与多余空白压成单个空格", () => {
  assert.equal(buildSubject({ title: "  a\n b  " }), "[入口] a b");
});

function hasLoneSurrogate(text) {
  const s = String(text == null ? "" : text);
  for (let i = 0; i < s.length; i += 1) {
    const code = s.charCodeAt(i);
    if (code >= 0xd800 && code <= 0xdbff) {
      const next = s.charCodeAt(i + 1);
      if (!(next >= 0xdc00 && next <= 0xdfff)) return true;
      i += 1;
    } else if (code >= 0xdc00 && code <= 0xdfff) {
      return true;
    }
  }
  return false;
}

test("truncate：12000 字截断不劈开代理对（emoji 整体保留或整体丢弃）", () => {
  const text = "a".repeat(MAX_SELECTION - 1) + "😀" + "b".repeat(20);
  const cut = truncate(text);
  assert.equal(cut.truncated, true);
  assert.equal(cut.originalLength, MAX_SELECTION + 21);
  assert.equal(cut.text.length, MAX_SELECTION - 1);
  assert.equal(hasLoneSurrogate(cut.text), false);

  const body = composeBody({ text });
  assert.equal(hasLoneSurrogate(body), false);
  assert.ok(body.includes(`共 ${MAX_SELECTION + 21} 字`));
});

test("truncate：边界不在代理对里时照常切满 12000", () => {
  const cut = truncate("字".repeat(MAX_SELECTION + 5));
  assert.equal(cut.text.length, MAX_SELECTION);
  assert.equal(cut.truncated, true);
});

test("buildNewChatSubject：新建会话标题不带 [入口]，优先指令摘要再退到标题/来源+正文/文件", () => {
  const byInstr = buildNewChatSubject({
    instruction: "  帮我总结这三段\n核心观点  ",
    title: "网页标题",
    sourceApp: "Safari",
    text: "正文内容",
  });
  assert.equal(byInstr, "帮我总结这三段 核心观点");
  assert.equal(byInstr.startsWith("[入口]"), false);

  const byTitle = buildNewChatSubject({
    instruction: "   ",
    title: "Q3 财报要点",
    sourceApp: "Safari",
    text: "正文内容",
  });
  assert.equal(byTitle, "Q3 财报要点");

  const byAppAndText = buildNewChatSubject({
    sourceApp: "Cursor",
    text: "  const x = 1;\n  const y = 2; ",
  });
  assert.equal(byAppAndText, "Cursor：const x = 1; const y = 2;");
  assert.equal(byAppAndText.startsWith("[入口]"), false);

  const byTextOnly = buildNewChatSubject({ text: "只有一段选中文字" });
  assert.equal(byTextOnly, "只有一段选中文字");

  const byFiles = buildNewChatSubject({ sourceApp: "Preview", files: ["/tmp/a.png", "/tmp/b.png"] });
  assert.equal(byFiles, "Preview：2 个文件");

  const longInstr = "字".repeat(80);
  const clipped = buildNewChatSubject({ instruction: longInstr });
  assert.equal(clipped.length, 60);
  assert.equal(hasLoneSurrogate(buildNewChatSubject({ instruction: "a".repeat(59) + "😀" + "b" })), false);
});

test("正文（2.3.0 AppShot）：同时传 images 与 text 时清晰区分窗口截图与重点强调选中内容", () => {
  const body = composeBody({
    title: "Q3 财报.pdf",
    sourceApp: "Preview",
    images: ["/tmp/appshot-1.png"],
    text: "营收同比增长 35%",
    instruction: "帮我核对口径",
  });
  assert.equal(
    body,
    [
      "来源：Q3 财报.pdf",
      "来源 App：Preview",
      "",
      "已附当前窗口截图（AppShot）：",
      "![窗口截图](</tmp/appshot-1.png>)",
      "原图文件：/tmp/appshot-1.png",
      "",
      "选中内容（重点强调）：",
      "> 营收同比增长 35%",
      "",
      "指令：帮我核对口径",
    ].join("\n")
  );
});

test("正文（2.3.0 AppShot）：只有 images 无选中文字时不输出空的选中内容块", () => {
  const body = composeBody({
    sourceApp: "Safari",
    images: ["/tmp/appshot-2.png"],
    instruction: "看图总结",
  });
  assert.equal(
    body,
    [
      "来源：Safari",
      "",
      "已附当前窗口截图（AppShot）：",
      "![窗口截图](</tmp/appshot-2.png>)",
      "原图文件：/tmp/appshot-2.png",
      "",
      "指令：看图总结",
    ].join("\n")
  );
  assert.equal(buildNewChatSubject({ sourceApp: "Safari", images: ["/tmp/appshot-2.png"] }), "Safari：窗口截图");
});

test("正文：截图路径含空格时用尖括号包住 markdown 目标，仍可解析", () => {
  const shot =
    "/Users/demo/Library/Application Support/a2orca/screenshots/sha1-appshot 1.png";
  const body = composeBody({
    title: "问答",
    sourceApp: "Safari",
    images: [shot],
    instruction: "讲讲这道题",
  });
  assert.ok(body.includes("已附当前窗口截图（AppShot）："));
  assert.ok(body.includes(`![窗口截图](<${shot}>)`));
  assert.ok(body.includes(`原图文件：${shot}`));
  const parsed = [...body.matchAll(/!\[窗口截图\]\(<([^<>\n]+)>\)/g)].map((m) => m[1]);
  assert.deepEqual(parsed, [shot]);
});

test("正文：多张截图逐张内联图片并保留原图文件行", () => {
  const body = composeBody({
    sourceApp: "Safari",
    images: ["/a/shot 1.png", "/a/shot-2.png"],
    instruction: "看图",
  });
  const parsed = [...body.matchAll(/!\[窗口截图\]\(<([^<>\n]+)>\)/g)].map((m) => m[1]);
  assert.deepEqual(parsed, ["/a/shot 1.png", "/a/shot-2.png"]);
  assert.ok(body.includes("原图文件：/a/shot 1.png"));
  assert.ok(body.includes("原图文件：/a/shot-2.png"));
});


test("正文（AppShot AX）：带 appshot 输出 App/bundleId/窗口标题/截图/可读窗口文字", () => {
  const body = composeBody({
    sourceApp: "Google Chrome",
    images: ["/tmp/appshot-1.png"],
    appshot: {
      appName: "Google Chrome",
      bundleId: "com.google.Chrome",
      windowTitle: "Q3 财报",
      axStatus: "ok",
      axText: "Q3 财报\n摘要\n营收 42%\n详情（https://example.test）",
    },
    instruction: "看财报",
  });
  assert.equal(
    body,
    [
      "来源：Google Chrome",
      "",
      "已附当前窗口截图（AppShot）：",
      "App：Google Chrome（com.google.Chrome）",
      "窗口：Q3 财报",
      "![窗口截图](</tmp/appshot-1.png>)",
      "原图文件：/tmp/appshot-1.png",
      "",
      "窗口文字（AX）：",
      "Q3 财报",
      "摘要",
      "营收 42%",
      "详情（https://example.test）",
      "",
      "指令：看财报",
    ].join("\n")
  );
});

test("正文（AppShot）：OCR 兜底与 AX+OCR 来源按 windowTextSource 标注", () => {
  const ocrOnly = composeBody({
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
  });
  assert.ok(ocrOnly.includes("窗口文字（截图 OCR；AX 不可用）：\n截图 OCR 正文"));
  assert.equal(ocrOnly.includes("未授予辅助功能权限"), false);
  const combined = composeBody({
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
  });
  assert.ok(combined.includes("窗口文字（AX + OCR）：\nAX 正文"));
  assert.ok(combined.includes("[OCR 补充]\nOCR 补充行"));
});

test("正文（3.1.0 AppShot AX）：五种降级状态保留截图并带中文说明与明确标记", () => {
  const reasons = {
    ax_not_granted: "未授予辅助功能权限",
    ax_timeout: "读取窗口文字超时",
    ax_unavailable: "无法读取辅助功能文字",
    ax_empty: "没有可读文字",
    ax_no_window: "未定位到目标窗口",
  };
  for (const [status, reason] of Object.entries(reasons)) {
    const body = composeBody({
      sourceApp: "Safari",
      images: ["/tmp/shot.png"],
      appshot: {
        appName: "Safari",
        bundleId: "com.apple.Safari",
        windowTitle: status === "ax_no_window" ? "" : "文档",
        axStatus: status,
        axText: "",
      },
      instruction: "看图",
    });
    assert.ok(body.includes("已附当前窗口截图（AppShot）："), status);
    assert.ok(body.includes("![窗口截图](</tmp/shot.png>)"), status);
    assert.ok(body.includes("App：Safari（com.apple.Safari）"), status);
    assert.ok(body.includes(reason), status);
    assert.ok(body.includes(status), status);
    assert.ok(body.includes("窗口文字（AX）："), status);
    assert.equal(body.includes("窗口文字（AX）：\n"), false, status);
  }
});

test("正文（3.1.0 AppShot AX）：空窗口标题写（无标题），缺 appName 时保留 bundleId", () => {
  const body = composeBody({
    images: ["/tmp/shot.png"],
    appshot: { bundleId: "com.example.app", windowTitle: "", axStatus: "ax_no_window", axText: "" },
    instruction: "看图",
  });
  assert.ok(body.includes("App：com.example.app"));
  assert.ok(body.includes("窗口：（无标题）"));
  assert.ok(body.includes("（ax_no_window）"));
});

test("正文（AppShot AX）：axText 超过上限截断并安全处理代理对", () => {
  const text = "a".repeat(MAX_AX_TEXT - 1) + "😀" + "b".repeat(20);
  const body = composeBody({
    sourceApp: "Safari",
    images: ["/tmp/shot.png"],
    appshot: {
      appName: "Safari",
      bundleId: "com.apple.Safari",
      windowTitle: "T",
      axStatus: "ok",
      axText: text,
    },
    instruction: "看",
  });
  assert.equal(hasLoneSurrogate(body), false);
  assert.ok(body.includes(`窗口文字过长已截断：原 ${Array.from(text).length} 字`));
  const axBlock = body.split("窗口文字（AX）：\n")[1].split("\n\n指令：")[0];
  assert.ok(axBlock.length <= MAX_AX_TEXT, `ax block ${axBlock.length}`);
  assert.ok(axBlock.includes("…"));
});

test("正文：无 appshot 对象时 AppShot 块保持旧格式不变", () => {
  const body = composeBody({
    sourceApp: "Safari",
    images: ["/tmp/a.png"],
    instruction: "看图",
  });
  assert.equal(
    body,
    [
      "来源：Safari",
      "",
      "已附当前窗口截图（AppShot）：",
      "![窗口截图](</tmp/a.png>)",
      "原图文件：/tmp/a.png",
      "",
      "指令：看图",
    ].join("\n")
  );
  assert.equal(body.includes("窗口文字（AX）"), false);
});


test("正文（AppShot AX）：文本已带 Swift 截断标记时不再二次截断", () => {
  const swiftTruncated = "字".repeat(MAX_AX_TEXT + 50) + "\n…（窗口文字过长已截断：原 20000 字，保留前 12050 字）";
  assert.ok(Array.from(swiftTruncated).length > MAX_AX_TEXT);
  const body = composeBody({
    sourceApp: "Safari",
    images: ["/tmp/shot.png"],
    appshot: {
      appName: "Safari",
      bundleId: "com.apple.Safari",
      windowTitle: "T",
      axStatus: "ok",
      axText: swiftTruncated,
    },
    instruction: "看",
  });
  const axBlock = body.split("窗口文字（AX）：\n")[1].split("\n\n指令：")[0];
  assert.equal(axBlock, swiftTruncated);
  assert.equal((body.match(/窗口文字过长已截断/g) || []).length, 1);
});
