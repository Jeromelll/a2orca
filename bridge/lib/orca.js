"use strict";

const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawnSync } = require("node:child_process");

const DEFAULT_TIMEOUT_MS = 60000;

// 显式给了 ORCA_CLI_COMMAND 就只用它：测试和自动化靠这个把真实 Orca 挡在外面。
function findOrca(env = process.env) {
  const explicit = String(env.ORCA_CLI_COMMAND || "").trim();
  if (explicit) {
    try {
      fs.accessSync(explicit, fs.constants.X_OK);
      return explicit;
    } catch {
      return null;
    }
  }
  const candidates = [
    "/Applications/Orca.app/Contents/Resources/bin/orca",
    path.join(env.HOME || os.homedir(), ".local/bin/orca"),
    "/opt/homebrew/bin/orca",
    "/usr/local/bin/orca",
    ...String(env.PATH || "")
      .split(":")
      .filter(Boolean)
      .map((dir) => path.join(dir, "orca")),
  ];
  const seen = new Set();
  for (const candidate of candidates) {
    if (!candidate || seen.has(candidate)) continue;
    seen.add(candidate);
    try {
      fs.accessSync(candidate, fs.constants.X_OK);
      return candidate;
    } catch {
      /* 继续找 */
    }
  }
  return null;
}

// 永远不让子进程继承 stdin：stub 或 orca 等 stdin 关闭时会让调用方一起挂住。
// killSignal 默认 SIGTERM；忽略 SIGTERM 的子进程会让 spawnSync 一直等到它自己退出
// （实测 timeout 300ms 仍等了 30s），只读命令需要硬超时时显式传 SIGKILL。
function runOrca(
  bin,
  args,
  { input, timeoutMs = DEFAULT_TIMEOUT_MS, env = process.env, killSignal = "SIGTERM" } = {}
) {
  const hasInput = input !== undefined && input !== null;
  return spawnSync(bin, args, {
    input: hasInput ? input : undefined,
    encoding: "utf8",
    timeout: timeoutMs,
    killSignal,
    maxBuffer: 8 * 1024 * 1024,
    stdio: [hasInput ? "pipe" : "ignore", "pipe", "pipe"],
    env,
  });
}

function parseJsonLoose(text) {
  const trimmed = String(text == null ? "" : text).trim();
  if (!trimmed) return null;
  try {
    return JSON.parse(trimmed);
  } catch {
    /* 可能是多段 JSON，逐段试 */
  }
  const parts = trimmed.split(/\n(?=\s*\{)/).filter(Boolean);
  for (let i = parts.length - 1; i >= 0; i--) {
    try {
      return JSON.parse(parts[i]);
    } catch {
      /* 继续试前一段 */
    }
  }
  return null;
}

function describeOrcaError(error) {
  if (!error) return "";
  if (typeof error === "string") return error;
  return String(error.message || error.code || JSON.stringify(error));
}

function runOrcaJson(bin, args, opts = {}) {
  const run = runOrca(bin, args, opts);
  if (run.error) {
    return { ok: false, error: `orca 跑不起来：${run.error.message || run.error.code}`, json: null };
  }
  const json = parseJsonLoose(run.stdout);
  if (json && json.ok === false) {
    return { ok: false, error: describeOrcaError(json.error) || "orca 拒绝了这次调用", json };
  }
  const stderr = String(run.stderr || "").trim();
  if (run.status !== 0) {
    return {
      ok: false,
      error: (stderr || String(run.stdout || "").trim() || `orca 退出码 ${run.status}`).slice(0, 400),
      json,
    };
  }
  if (!json) return { ok: false, error: "orca 没有返回可解析的 JSON", json: null };
  return { ok: true, json, error: "" };
}

module.exports = { findOrca, runOrca, runOrcaJson, parseJsonLoose, describeOrcaError, DEFAULT_TIMEOUT_MS };
