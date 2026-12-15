"use strict";

// 把 App 临时目录里的窗口截图（AppShot）复制到 A2ORCA_HOME/screenshots/，
// 这样送进 Bot 会话的 markdown 图片链接在系统清理临时目录后仍能回看。
//
// 文件按「内容 sha1 + 原 basename」定位，同一张图重复发送复用同一个文件，不增生。
// 源文件不可读或复制失败时逐个回退原路径，发送流程不中断。
// 不做自动清理任务：截图文件很小，持久保留以便回看历史会话。

const crypto = require("node:crypto");
const fs = require("node:fs");
const path = require("node:path");

const { paths } = require("./config");

function listImages(images) {
  return (Array.isArray(images) ? images : []).map((image) => String(image == null ? "" : image));
}

function sha1File(file) {
  return crypto.createHash("sha1").update(fs.readFileSync(file)).digest("hex");
}

function targetPath(dir, source, hash) {
  return path.join(dir, `${hash}-${path.basename(source)}`);
}

function planScreenshots(images, { env = process.env } = {}) {
  const dir = paths(env).screenshots;
  return listImages(images).map((source) => {
    try {
      return targetPath(dir, source, sha1File(source));
    } catch {
      return source;
    }
  });
}

function storeScreenshots(images, { env = process.env, onFallback } = {}) {
  const dir = paths(env).screenshots;
  const reportFallback = (source, error) => {
    if (typeof onFallback === "function") onFallback({ source, error });
  };

  return listImages(images).map((source) => {
    let tmp = null;
    try {
      const hash = sha1File(source);
      const target = targetPath(dir, source, hash);
      fs.mkdirSync(dir, { recursive: true });

      // 已有同名同内容的文件直接复用（按内容 sha1 验证，防止残留半截文件）。
      try {
        if (sha1File(target) === hash) return target;
      } catch {
        /* 目标不存在或不可读，重新复制 */
      }

      tmp = path.join(
        dir,
        `.${process.pid}.${Date.now()}.${crypto.randomBytes(4).toString("hex")}.tmp`
      );
      fs.copyFileSync(source, tmp);
      if (sha1File(tmp) !== hash) throw new Error("复制后内容校验不一致");
      fs.renameSync(tmp, target);
      tmp = null;
      return target;
    } catch (error) {
      if (tmp) {
        try {
          fs.rmSync(tmp, { force: true });
        } catch {
          /* 临时文件已不在 */
        }
      }
      reportFallback(source, error);
      return source;
    }
  });
}

module.exports = { planScreenshots, storeScreenshots };
