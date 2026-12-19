"use strict";

// 默认/兜底 Bot 的共享解析规则（bridge、App、扩展、Orca 插件保持一致）：
// 1) 配置里的 targetBot 非空且存在于当前 Bot 列表 → 用它；
// 2) 否则若存在名为「主」的 Bot → 用它（兼容老用户）；
// 3) 否则取当前 Bot 列表第一个；
// 4) 列表为空 → 返回空字符串，绝不凭空发明 Bot 名。
const COMPAT_MAIN_BOT_NAME = "主";

function normalizeBotNames(bots) {
  const list = Array.isArray(bots) ? bots : [];
  const names = [];
  for (const item of list) {
    let name = "";
    if (typeof item === "string") name = item;
    else if (item && typeof item === "object") name = item.name;
    name = String(name == null ? "" : name).trim();
    if (name && !names.includes(name)) names.push(name);
  }
  return names;
}

function resolveDefaultBot({ configured = "", bots = [] } = {}) {
  const names = normalizeBotNames(bots);
  if (!names.length) return "";
  const wanted = String(configured == null ? "" : configured).trim();
  if (wanted && names.includes(wanted)) return wanted;
  if (names.includes(COMPAT_MAIN_BOT_NAME)) return COMPAT_MAIN_BOT_NAME;
  return names[0];
}

module.exports = {
  resolveDefaultBot,
  normalizeBotNames,
  COMPAT_MAIN_BOT_NAME,
};
