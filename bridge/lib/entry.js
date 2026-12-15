"use strict";

// 「入口会话」= 每个 bot 固定一个长期复用的 chat。第一次没有 id 时开一次新会话，
// 从 orca agent launch 的 outcome.sessionId 取 id 存进配置；之后一直复用同一个 chat id。

function resolveChat({ config, bot, mode } = {}) {
  if (mode === "new") return { chat: null, mode: "new", reused: false };
  const entryChats = (config && config.entryChats) || {};
  const known = entryChats[bot];
  if (known) return { chat: String(known), mode: "entry", reused: true };
  return { chat: null, mode: "new", reused: false };
}

function chatArgv(chat) {
  return chat ? ["--chat", String(chat)] : ["--chat", "new"];
}

function parseSessionId(handle) {
  const s = String(handle == null ? "" : handle);
  const prefix = "orca_session_id:";
  if (!s.startsWith(prefix)) return null;
  const id = s.slice(prefix.length).trim();
  return id || null;
}

function withEntry(config, bot, id) {
  return {
    ...config,
    entryChats: { ...((config && config.entryChats) || {}), [bot]: String(id) },
  };
}

function entryName(bot) {
  return `[入口] ${bot}`;
}

module.exports = { resolveChat, chatArgv, parseSessionId, withEntry, entryName };
