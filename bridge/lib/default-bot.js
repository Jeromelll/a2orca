"use strict";

// 默认/兜底 Bot 的共享解析规则（bridge、App、扩展、Orca 插件保持一致）：
// 1) 配置里的 targetBot 非空且存在于当前 Bot 列表 → 用它；
// 2) 否则若存在名为「主」的 Bot → 用它（兼容老用户）；
// 3) 否则若存在名为「总管」的 Bot → 用它（总管兜底，避免落到码点第一个 A2ORCA）；
// 4) 否则取当前 Bot 列表第一个；
// 5) 列表为空 → 返回空字符串，绝不凭空发明 Bot 名。
const COMPAT_MAIN_BOT_NAME = "主";
const COMPAT_OVERSEER_BOT_NAME = "总管";

// 与 ECMAScript String.prototype.trim 的空白集合一致（不含 U+200B/U+0085/U+180E）。
const ECMA_WS = "\u0009\u000A\u000B\u000C\u000D\u0020\u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000\uFEFF";
const ECMA_TRIM_START_RE = new RegExp(`^[${ECMA_WS}]+`);
const ECMA_TRIM_END_RE = new RegExp(`[${ECMA_WS}]+$`);

function trimBotName(value) {
  return String(value == null ? "" : value)
    .replace(ECMA_TRIM_START_RE, "")
    .replace(ECMA_TRIM_END_RE, "");
}

// 按 Unicode 码点逐个比较，等价于 Swift unicodeScalars 比较；不使用 localeCompare。
function compareCodePoints(a, b) {
  const left = Array.from(String(a == null ? "" : a));
  const right = Array.from(String(b == null ? "" : b));
  const limit = Math.min(left.length, right.length);
  for (let i = 0; i < limit; i += 1) {
    const ca = left[i].codePointAt(0);
    const cb = right[i].codePointAt(0);
    if (ca !== cb) return ca < cb ? -1 : 1;
  }
  if (left.length === right.length) return 0;
  return left.length < right.length ? -1 : 1;
}

function sortBotNames(names) {
  return (Array.isArray(names) ? names : []).slice().sort(compareCodePoints);
}

function normalizeBotNames(bots) {
  const list = Array.isArray(bots) ? bots : [];
  const names = [];
  for (const item of list) {
    let name = "";
    if (typeof item === "string") name = item;
    else if (item && typeof item === "object") name = item.name;
    name = trimBotName(name);
    if (name && !names.includes(name)) names.push(name);
  }
  return names;
}

function resolveDefaultBot({ configured = "", bots = [] } = {}) {
  const names = normalizeBotNames(bots);
  if (!names.length) return "";
  const wanted = trimBotName(configured);
  if (wanted && names.includes(wanted)) return wanted;
  if (names.includes(COMPAT_MAIN_BOT_NAME)) return COMPAT_MAIN_BOT_NAME;
  if (names.includes(COMPAT_OVERSEER_BOT_NAME)) return COMPAT_OVERSEER_BOT_NAME;
  return names[0];
}

module.exports = {
  resolveDefaultBot,
  normalizeBotNames,
  compareCodePoints,
  sortBotNames,
  trimBotName,
  COMPAT_MAIN_BOT_NAME,
  COMPAT_OVERSEER_BOT_NAME,
};
