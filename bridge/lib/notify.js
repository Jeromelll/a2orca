"use strict";

const { spawnSync } = require("node:child_process");

// 失败时弹系统通知；走 PATH 上的 osascript，测试用同名的 stub 截获。
// 内容里不放选中文字，只放错误摘要。
function notifyFailure(error, { env = process.env, title = "Orca 没送出去" } = {}) {
  const message = String(error == null ? "" : error)
    .replace(/\s+/g, " ")
    .replace(/"/g, "'")
    .slice(0, 160);
  const script = `display notification "${message || "已入队，稍后重试"}" with title "${title}"`;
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

module.exports = { notifyFailure };
