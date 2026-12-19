/* 扩展侧的纯逻辑：正文拼装、subject、按 Enter/⌘Enter 决定目标会话、发送状态机。
   不碰 DOM，可在 node --test 里 require 测试。正文拼装必须与 bridge/lib/compose.js 一致。 */
(function (root, factory) {
  const api = factory();
  if (typeof module === "object" && module.exports) module.exports = api;
  else root.OrcaCore = api;
})(typeof globalThis !== "undefined" ? globalThis : this, function () {
  "use strict";

  const MAX_SELECTION = 12000;
  const MAX_AX_TEXT = 16000;
  const DEFAULT_INSTRUCTION = "请按上下文处理，必要时先问我。";
  const SERVICE_SOURCE = "剪贴板/服务";
  const SUBJECT_TITLE_MAX = 60;
  const AX_STATUS_TEXT = {
    ax_not_granted: "未授予辅助功能权限，未读取窗口文字",
    ax_timeout: "读取窗口文字超时，已降级为仅截图",
    ax_unavailable: "当前窗口无法读取辅助功能文字",
    ax_empty: "当前窗口没有可读文字",
    ax_no_window: "未定位到目标窗口，未读取窗口文字",
  };
  const SWIFT_AX_TRUNCATION_MARKER = /\n…（窗口文字过长已截断：原 \d+ 字，保留前 \d+ 字）$/;
const WINDOW_TEXT_SOURCE_LABELS = {
  ax: "AX",
  "ax+ocr": "AX + OCR",
  "ax+vision": "AX + 视觉模型",
  "ocr+vision": "截图 OCR + 视觉模型",
  "ax+ocr+vision": "AX + OCR + 视觉模型",
  vision: "视觉模型",
  ocr: "截图 OCR；AX 不可用",
};

function windowTextHeading(source) {
  const clean = String(source == null ? "" : source).trim().toLowerCase() || "ax";
  const label = WINDOW_TEXT_SOURCE_LABELS[clean] || clean || "AX";
  return "窗口文字（" + label + "）：";
}


  function normalizeText(text) {
    return String(text == null ? "" : text)
      .replace(/\r\n?/g, "\n")
      .trim();
  }

  function normalizeLine(value) {
    return String(value == null ? "" : value)
      .replace(/\s+/g, " ")
      .trim();
  }

  function truncate(text, max) {
    const limit = max == null ? MAX_SELECTION : max;
    const s = String(text == null ? "" : text);
    const originalLength = s.length;
    if (originalLength <= limit) return { text: s, truncated: false, originalLength };
    // 截断点不能劈开代理对（emoji 占两个码元），否则下游 UTF-8 序列化会出现孤立代理项。
    let end = limit;
    const lastCode = s.charCodeAt(end - 1);
    if (lastCode >= 0xd800 && lastCode <= 0xdbff) end -= 1;
    return { text: s.slice(0, end), truncated: true, originalLength };
  }

  function fileList(files) {
    return (Array.isArray(files) ? files : [])
      .map((f) => String(f == null ? "" : f).trim())
      .filter(Boolean);
  }

  function pickInstruction(input) {
    const explicit = normalizeLine(input.instruction);
    if (explicit) return explicit;
    const fallback = normalizeLine(input.defaultInstruction);
    return fallback || DEFAULT_INSTRUCTION;
  }

  function normalizeAXText(raw) {
    return String(raw == null ? "" : raw)
      .replace(/\r\n?/g, "\n")
      .trim();
  }

  function truncateAXText(raw) {
    const s = normalizeAXText(raw);
    if (SWIFT_AX_TRUNCATION_MARKER.test(s)) return s;
    const chars = Array.from(s);
    const original = chars.length;
    if (original <= MAX_AX_TEXT) return s;
    let keep = Math.max(0, MAX_AX_TEXT - 50);
    for (let i = 0; i < 10; i += 1) {
      const marker = `\n…（窗口文字过长已截断：原 ${original} 字，保留前 ${keep} 字）`;
      const next = Math.max(0, MAX_AX_TEXT - marker.length);
      if (next === keep) break;
      keep = next;
    }
    let end = keep;
    let marker = `\n…（窗口文字过长已截断：原 ${original} 字，保留前 ${end} 字）`;
    while (end > 0 && end + marker.length > MAX_AX_TEXT) {
      end -= Math.max(1, end + marker.length - MAX_AX_TEXT);
      marker = `\n…（窗口文字过长已截断：原 ${original} 字，保留前 ${end} 字）`;
    }
    if (end <= 0 || end + marker.length > MAX_AX_TEXT) return chars.slice(0, MAX_AX_TEXT).join("");
    return chars.slice(0, end).join("") + marker;
  }

  function appshotBlock(appshot, images) {
    const lines = ["已附当前窗口截图（AppShot）："];
    const appName = normalizeLine(appshot.appName);
    const bundleId = normalizeLine(appshot.bundleId);
    const windowTitle = normalizeLine(appshot.windowTitle);
    if (appName && bundleId) lines.push("App：" + appName + "（" + bundleId + "）");
    else if (appName) lines.push("App：" + appName);
    else if (bundleId) lines.push("App：" + bundleId);
    lines.push(windowTitle ? "窗口：" + windowTitle : "窗口：（无标题）");
    for (const image of images) {
      lines.push("![窗口截图](<" + image + ">)");
      lines.push("原图文件：" + image);
    }
    lines.push("");
    const status = normalizeLine(appshot.axStatus);
    const ax = normalizeAXText(appshot.axText);
    if (ax) {
      lines.push(windowTextHeading(appshot.windowTextSource));
      lines.push(truncateAXText(ax));
    } else {
      let key = "ax_empty";
      if (status && status !== "ok") {
        key = Object.prototype.hasOwnProperty.call(AX_STATUS_TEXT, status) ? status : "ax_unavailable";
      }
      const reason = AX_STATUS_TEXT[key] || "当前窗口无法读取辅助功能文字";
      lines.push("窗口文字（AX）：" + reason + "（" + key + "）");
    }
    return lines.join("\n");
  }

  function composeBody(input) {
    const src = input || {};
    const title = normalizeLine(src.title);
    const sourceApp = normalizeLine(src.sourceApp);
    const url = String(src.url == null ? "" : src.url).trim();
    const text = normalizeText(src.text);
    const images = fileList(src.images);
    const files = fileList(src.files);
    const appshot = src.appshot && typeof src.appshot === "object" ? src.appshot : null;
    const source = title || sourceApp || SERVICE_SOURCE;

    const head = ["来源：" + source];
    if (url) head.push("URL：" + url);
    if (sourceApp && sourceApp !== source) head.push("来源 App：" + sourceApp);

    const blocks = [head.join("\n")];

    if (images.length) {
      if (appshot) {
        blocks.push(appshotBlock(appshot, images));
      } else {
        const lines = ["已附当前窗口截图（AppShot）："];
        for (const image of images) {
          lines.push("![窗口截图](<" + image + ">)");
          lines.push("原图文件：" + image);
        }
        blocks.push(lines.join("\n"));
      }
    }

    if (text) {
      const cut = truncate(text, MAX_SELECTION);
      const quoted = cut.text
        .split("\n")
        .map((line) => "> " + line)
        .join("\n");
      const heading = images.length ? "选中内容（重点强调）：" : "选中内容：";
      let block = heading + "\n" + quoted;
      if (cut.truncated) {
        block += "\n\n（原文共 " + cut.originalLength + " 字，只送前 " + MAX_SELECTION + " 字）";
      }
      blocks.push(block);
    }

    if (files.length) {
      blocks.push("文件：\n" + files.map((f) => "- " + f).join("\n"));
    }

    blocks.push("指令：" + pickInstruction(src));
    return blocks.join("\n\n");
  }

  function buildSubject(input, prefix) {
    const src = input || {};
    const p = (prefix || src.prefix || "[入口]").trim() || "[入口]";
    const title = normalizeLine(src.title);
    if (title) return p + " " + title.slice(0, SUBJECT_TITLE_MAX);
    const text = normalizeText(src.text);
    if (text) return p + " 选中内容 " + text.length + " 字";
    const images = fileList(src.images);
    if (images.length) return p + " " + images.length + " 张截图";
    const files = fileList(src.files);
    if (files.length) return p + " " + files.length + " 个文件";
    const instruction = normalizeLine(src.instruction);
    if (instruction) return p + " " + instruction.slice(0, SUBJECT_TITLE_MAX);
    return p + " 空内容";
  }

  // Enter = 入口会话；⌘（Win 上是 Ctrl）+ Enter = 新会话；其余组合交回浏览器。
  function enterIntent(input) {
    const e = input || {};
    if (e.key !== "Enter") return null;
    if (e.shiftKey || e.altKey) return null;
    if (e.isMac) {
      if (e.metaKey && !e.ctrlKey) return "new";
      if (e.metaKey || e.ctrlKey) return null;
      return "entry";
    }
    if (e.ctrlKey && !e.metaKey) return "new";
    if (e.metaKey || e.ctrlKey) return null;
    return "entry";
  }

  function buildSendRequest(input) {
    const src = input || {};
    const mode = src.mode === "new" ? "new" : "entry";
    const prefix = mode === "new" ? "[新会话]" : "[入口]";
    const files = Array.isArray(src.files) ? src.files.slice() : [];
    const text = src.text == null ? "" : src.text;
    const body = composeBody({
      title: src.title,
      url: src.url,
      sourceApp: src.sourceApp,
      text,
      files,
      instruction: src.instruction,
      defaultInstruction: src.defaultInstruction,
    });
    const req = {
      type: "ask",
      bot: String(src.bot || "").trim(),
      mode,
      // title 必须一起传：宿主要用原始字段重拼 subject/正文，
      // 缺了它就丢掉页面标题，会话标题退化成「选中内容 N 字」。
      title: src.title == null ? "" : String(src.title),
      subject: buildSubject({ title: src.title, text, files }, prefix),
      text,
      url: src.url || "",
      sourceApp: src.sourceApp || "",
      body,
    };
    if (files.length) req.files = files;
    if (src.instruction) req.instruction = src.instruction;
    return req;
  }

  function initialState() {
    return { open: false, draft: "", disabled: false, status: "", statusKind: "" };
  }

  // 状态机：提交时禁用按钮；发送中不接受关闭（草稿不能因滚动/点外面丢掉）；
  // 成功收起并清空草稿；已入队收起并提示手动 retry；失败保留草稿、面板不关、按钮恢复。
  function step(state, action) {
    const s = state || initialState();
    const a = action || {};
    if (a.type === "open") {
      return { state: { ...s, open: true, status: "", statusKind: "", disabled: false }, effects: [] };
    }
    if (a.type === "close") {
      if (s.disabled) return { state: s, effects: [] };
      return { state: { ...s, open: false, draft: "", disabled: false, status: "", statusKind: "" }, effects: [] };
    }
    if (a.type === "submit") {
      return {
        state: {
          ...s,
          disabled: true,
          status: "发送中…",
          statusKind: "busy",
          draft: a.draft == null ? "" : String(a.draft),
        },
        effects: [],
      };
    }
    if (a.type === "result") {
      const r = a.result || { ok: false, queued: false, error: "没送出去" };
      if (r.ok) {
        return {
          state: { ...s, open: false, draft: "", disabled: false, status: "", statusKind: "" },
          effects: [{ type: "toast", text: "已发送", kind: "ok" }],
        };
      }
      if (r.queued) {
        return {
          state: { ...s, open: false, draft: "", disabled: false, status: "已入队", statusKind: "queued" },
          effects: [{ type: "toast", text: "已入队，运行 a2orca retry 重发", kind: "warn" }],
        };
      }
      return {
        state: { ...s, open: true, disabled: false, status: r.error || "没送出去", statusKind: "err" },
        effects: [],
      };
    }
    return { state: s, effects: [] };
  }

  function parseSendResult(res, lastError) {
    if (lastError) return { ok: false, queued: false, error: lastError + "（本地桥没装好？）" };
    if (!res) return { ok: false, queued: false, error: "本地桥没有返回" };
    if (res.ok === true) return { ok: true, queued: false, error: "" };
    return { ok: false, queued: Boolean(res.queued), error: res.error || "没送出去" };
  }

  function parseBotsResult(res, lastError) {
    if (lastError) return { ok: false, bots: [], error: lastError };
    if (!res) return { ok: false, bots: [], error: "本地桥没有返回" };
    if (res.ok === true) {
      if (!Array.isArray(res.bots)) return { ok: false, bots: [], error: "桥没有返回 bot 列表" };
      const bots = res.bots.filter(Boolean);
      // ok:true + 空数组是合法的「当前没有可用 Bot」，不能当成取列表失败而保留旧 Bot。
      return { ok: true, bots, error: "" };
    }
    return { ok: false, bots: [], error: res.error || "取不到 bot 列表" };
  }

  // 用最新 Bot 列表校准已保存的 currentBot：空列表或旧 Bot 已 paused/删除时清掉，
  // 不允许继续显示/发送一个不存在的 Bot。
  function reconcileBotSelection(input) {
    const src = input || {};
    const bots = [];
    for (const item of Array.isArray(src.bots) ? src.bots : []) {
      const clean = String(item == null ? "" : item).trim();
      if (clean && !bots.includes(clean)) bots.push(clean);
    }
    const previous = String(src.currentBot == null ? "" : src.currentBot).trim();
    if (!bots.length) {
      return { ok: true, bots: [], currentBot: "", clearStoredBot: previous.length > 0, noBots: true };
    }
    if (!previous) {
      return { ok: true, bots, currentBot: "", clearStoredBot: false, noBots: false };
    }
    if (!bots.includes(previous)) {
      return { ok: true, bots, currentBot: "", clearStoredBot: true, noBots: false };
    }
    return { ok: true, bots, currentBot: previous, clearStoredBot: false, noBots: false };
  }

  function normalizeDraft(value) {
    return String(value == null ? "" : value).replace(/\s+$/, "");
  }

  return {
    composeBody,
    buildSubject,
    enterIntent,
    buildSendRequest,
    initialState,
    step,
    parseSendResult,
    parseBotsResult,
    reconcileBotSelection,
    normalizeDraft,
    normalizeText,
    truncate,
    MAX_SELECTION,
    MAX_AX_TEXT,
    DEFAULT_INSTRUCTION,
    SERVICE_SOURCE,
  };
});
