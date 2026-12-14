"use strict";

const { spawnSync } = require("node:child_process");

const DEFAULT_TITLE = "Orca 没送出去";

// 先把原文截断再转义：先转义后截断会把 \\ 切回单个 \，
// 落在字符串结尾时 osascript 直接编译失败，通知被静默吞掉。
function buildScript(error, title = DEFAULT_TITLE) {
  const message = String(error == null ? "" : error)
    .replace(/\s+/g, " ")
    .slice(0, 160)
    .replace(/\\/g, "\\\\")
    .replace(/"/g, "'");
  return `display notification "${message || "已入队，稍后重试"}" with title "${title}"`;
}

// 失败时弹系统通知；走 PATH 上的 osascript，测试用同名的 stub 截获。
// 内容里不放选中文字，只放错误摘要。
function notifyFailure(error, { env = process.env, title = DEFAULT_TITLE } = {}) {
  const script = buildScript(error, title);
  try {
    spawnSync("osascript", ["-e", script], {
      env,
      timeout: 5000,
      stdio: ["ignore", "ignore", "ignore"],
    });
  } catch {
    /* 通知弹不出来不影响投递结果 */
  }
}

module.exports = { notifyFailure, buildScript, DEFAULT_TITLE };
