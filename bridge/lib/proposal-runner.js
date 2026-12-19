"use strict";

// detached 提议 runner：父进程 spawn 后立即 unref 退出，不阻塞主发送；
// 由本进程同步等待 Eggbot 提案子发送（最长 45s），只在子发送非 0 / error / 超时时
// 调用共享回滚函数清掉冷却与 proposal 记录；成功则保持冷却不受影响。

const path = require("node:path");
const { spawnSync } = require("node:child_process");
const topics = require("./topics");
const { loadBotProfiles, resolveDefaultBotName } = require("./bot-profiles");
const { resolveBotRoles } = require("./router");

const PROPOSAL_RUN_TIMEOUT_MS = 45000;

function resolveProposalTargetBot(proposal, data, env) {
  const explicit = String(
    (proposal && proposal.targetBot) || (data && data.targetBot) || ""
  ).trim();
  if (explicit) return explicit;
  let profiles = [];
  try {
    profiles = loadBotProfiles({ env });
  } catch {
    profiles = [];
  }
  const mainBot = resolveDefaultBotName({ env, profiles });
  const roles = resolveBotRoles(profiles, mainBot);
  return String(roles.assistant || mainBot || "").trim();
}

function decodePayload(raw) {
  const text = String(raw == null ? "" : raw).trim();
  if (!text) return null;
  let jsonText = text;
  if (!text.startsWith("{")) {
    try {
      jsonText = Buffer.from(text, "base64").toString("utf8");
    } catch {
      return null;
    }
  }
  try {
    const data = JSON.parse(jsonText);
    return data && typeof data === "object" && !Array.isArray(data) ? data : null;
  } catch {
    return null;
  }
}

function runProposal({
  payload,
  env = process.env,
  spawnSyncFn = spawnSync,
  cliPath = null,
  timeoutMs = PROPOSAL_RUN_TIMEOUT_MS,
  now = Date.now(),
} = {}) {
  const data = typeof payload === "string" ? decodePayload(payload) : payload;
  if (!data || typeof data !== "object" || Array.isArray(data)) {
    return { ok: false, invalid: true, error: "invalid payload", rolledBack: false };
  }
  const proposal = data.proposal && typeof data.proposal === "object" ? data.proposal : null;
  if (!proposal || !proposal.topicLabel) {
    return { ok: false, invalid: true, error: "invalid proposal", rolledBack: false };
  }
  const instruction = String(data.instruction || proposal.instruction || "");
  const targetBot = resolveProposalTargetBot(proposal, data, env);
  if (!targetBot) {
    topics.rollbackProposalSpawn(proposal, { env, now });
    return {
      ok: false,
      invalid: false,
      status: null,
      signal: null,
      error: "找不到可接收提议的 Bot",
      rolledBack: true,
    };
  }
  const cli = cliPath || (data.cliPath ? String(data.cliPath) : path.join(__dirname, "..", "a2orca"));
  const args = [
    cli,
    "send",
    "--bot",
    targetBot,
    "--new-chat",
    "--from",
    "app:a2orca",
    "--instruction",
    instruction,
  ];
  let result;
  try {
    const run = typeof spawnSyncFn === "function" ? spawnSyncFn : spawnSync;
    result = run(process.execPath, args, {
      timeout: timeoutMs,
      stdio: "ignore",
      // proposal-runner 自己已 detached 运行；这里等子发送真正完成，失败才能回滚冷却。
      env: { ...env, A2ORCA_ROUTING: "off", A2ORCA_ASYNC: "off" },
    });
  } catch (e) {
    result = { status: null, error: e };
  }
  const ok = Boolean(result && !result.error && result.status === 0);
  if (!ok) {
    topics.rollbackProposalSpawn(proposal, { env, now });
  }
  return {
    ok,
    invalid: false,
    status: result && result.status != null ? result.status : null,
    signal: result && result.signal ? String(result.signal) : null,
    error: result && result.error ? String(result.error.message || result.error) : ok ? null : "non-zero exit",
    rolledBack: !ok,
  };
}

function main(argv = [], env = process.env, opts = {}) {
  const raw = Array.isArray(argv) ? argv[0] : "";
  const result = runProposal({ ...opts, payload: raw, env });
  if (result.ok) return 0;
  if (result.invalid) return 2;
  return 1;
}

if (require.main === module) {
  process.exitCode = main(process.argv.slice(2), process.env);
}

module.exports = {
  decodePayload,
  runProposal,
  main,
  resolveProposalTargetBot,
  PROPOSAL_RUN_TIMEOUT_MS,
};
