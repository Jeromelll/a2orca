"use strict";

// 送进 Orca 的正文与标题拼装。Chrome 扩展侧有一份等价实现（extension/core.js），
// 两者由 test/core.test.js 逐例比对，改这里必须同步改那边。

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

function truncate(text, max = MAX_SELECTION) {
  const s = String(text == null ? "" : text);
  const originalLength = s.length;
  if (originalLength <= max) return { text: s, truncated: false, originalLength };
  // 截断点不能劈开代理对（emoji 占两个码元），否则下游 UTF-8 序列化会出现孤立代理项。
  let end = max;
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
  if (appName && bundleId) lines.push(`App：${appName}（${bundleId}）`);
  else if (appName) lines.push(`App：${appName}`);
  else if (bundleId) lines.push(`App：${bundleId}`);
  lines.push(windowTitle ? `窗口：${windowTitle}` : "窗口：（无标题）");
  for (const image of images) {
    lines.push(`![窗口截图](<${image}>)`);
    lines.push(`原图文件：${image}`);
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
    lines.push(`窗口文字（AX）：${reason}（${key}）`);
  }
  return lines.join("\n");
}

// 来源：标题 > 来源 App > 「剪贴板/服务」；URL 与来源 App 只在有值且不重复时出现。
// 有选中文字才写「选中内容」块，有文件才写「文件」块，指令永远在最后。
function composeBody(input = {}) {
  const title = normalizeLine(input.title);
  const sourceApp = normalizeLine(input.sourceApp);
  const url = String(input.url == null ? "" : input.url).trim();
  const text = normalizeText(input.text);
  const images = fileList(input.images);
  const files = fileList(input.files);
  const appshot = input.appshot && typeof input.appshot === "object" ? input.appshot : null;
  const source = title || sourceApp || SERVICE_SOURCE;

  const head = [`来源：${source}`];
  if (url) head.push(`URL：${url}`);
  if (sourceApp && sourceApp !== source) head.push(`来源 App：${sourceApp}`);

  const blocks = [head.join("\n")];

  if (images.length) {
    if (appshot) {
      blocks.push(appshotBlock(appshot, images));
    } else {
      const lines = ["已附当前窗口截图（AppShot）："];
      for (const image of images) {
        lines.push(`![窗口截图](<${image}>)`);
        lines.push(`原图文件：${image}`);
      }
      blocks.push(lines.join("\n"));
    }
  }

  if (text) {
    const cut = truncate(text, MAX_SELECTION);
    const quoted = cut.text
      .split("\n")
      .map((line) => `> ${line}`)
      .join("\n");
    const heading = images.length ? "选中内容（重点强调）：" : "选中内容：";
    let block = `${heading}\n${quoted}`;
    if (cut.truncated) {
      block += `\n\n（原文共 ${cut.originalLength} 字，只送前 ${MAX_SELECTION} 字）`;
    }
    blocks.push(block);
  }

  if (files.length) {
    blocks.push(`文件：\n${files.map((f) => `- ${f}`).join("\n")}`);
  }

  blocks.push(`指令：${pickInstruction(input)}`);
  return blocks.join("\n\n");
}

function buildSubject(input = {}, prefix) {
  const p = (prefix || input.prefix || "[入口]").trim() || "[入口]";
  const title = normalizeLine(input.title);
  if (title) return `${p} ${truncate(title, SUBJECT_TITLE_MAX).text}`;
  const text = normalizeText(input.text);
  if (text) return `${p} 选中内容 ${text.length} 字`;
  const images = fileList(input.images);
  if (images.length) return `${p} ${images.length} 张截图`;
  const files = fileList(input.files);
  if (files.length) return `${p} ${files.length} 个文件`;
  const instruction = normalizeLine(input.instruction);
  if (instruction) return `${p} ${truncate(instruction, SUBJECT_TITLE_MAX).text}`;
  return `${p} 空内容`;
}

// 新建独立会话（--new-chat）时的标题：不带误导性的 [入口] 前缀，
// 优先用用户输入的指令摘要，其次标题，再其次来源 App + 选中内容摘要 / 窗口截图 / 文件数。
function buildNewChatSubject(input = {}) {
  const instruction = normalizeLine(input.instruction);
  if (instruction) return truncate(instruction, SUBJECT_TITLE_MAX).text;
  const title = normalizeLine(input.title);
  if (title) return truncate(title, SUBJECT_TITLE_MAX).text;
  const sourceApp = normalizeLine(input.sourceApp);
  const textLine = normalizeLine(input.text);
  if (textLine) {
    const raw = sourceApp ? `${sourceApp}：${textLine}` : textLine;
    return truncate(raw, SUBJECT_TITLE_MAX).text;
  }
  const images = fileList(input.images);
  if (images.length) {
    const shotLabel = images.length === 1 ? "窗口截图" : `${images.length} 张截图`;
    const raw = sourceApp ? `${sourceApp}：${shotLabel}` : shotLabel;
    return truncate(raw, SUBJECT_TITLE_MAX).text;
  }
  const files = fileList(input.files);
  if (files.length) {
    const raw = sourceApp ? `${sourceApp}：${files.length} 个文件` : `${files.length} 个文件`;
    return truncate(raw, SUBJECT_TITLE_MAX).text;
  }
  return truncate(sourceApp || "新派活", SUBJECT_TITLE_MAX).text;
}

module.exports = {
  composeBody,
  buildSubject,
  buildNewChatSubject,
  truncate,
  normalizeText,
  normalizeLine,
  MAX_SELECTION,
  MAX_AX_TEXT,
  DEFAULT_INSTRUCTION,
  SERVICE_SOURCE,
};
