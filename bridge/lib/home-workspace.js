"use strict";

// 动态解析 Orca 原生「Home 普通会话」的 folder workspace。
// 路径默认 ~/.orca/threads/home；folder workspace id 不写死：运行时读取 Orca 当前活动 profile 的
// profile-state.db → folderWorkspaces → 按 folderPath 精确匹配，拿到 folder:<id>。
// 解析失败时退回 path:<path> 选择器（仍指向 Home 文件夹，绝不落回总管 Bot）。

const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawnSync } = require("node:child_process");

const HOME_THREAD_REL = path.join(".orca", "threads", "home");
const DEFAULT_AGENT = "pi";

function userHomeOf(env = process.env) {
  return (env && env.HOME) || os.homedir();
}

function resolvePathOrRaw(p) {
  const raw = String(p == null ? "" : p).trim();
  if (!raw) return "";
  try {
    return path.resolve(raw);
  } catch {
    return raw;
  }
}

function homeThreadPath(env = process.env) {
  return path.join(userHomeOf(env), HOME_THREAD_REL);
}

function orcaDataDir(env = process.env) {
  const override = String((env && env.A2ORCA_ORCA_DATA_DIR) || "").trim();
  if (override) return path.resolve(override);
  return path.join(userHomeOf(env), "Library", "Application Support", "orca");
}

function activeProfileId(dataDir) {
  try {
    const parsed = JSON.parse(fs.readFileSync(path.join(dataDir, "orca-profile-index.json"), "utf8"));
    const id = String((parsed && parsed.activeProfileId) || "").trim();
    if (id && /^[A-Za-z0-9._-]{1,80}$/.test(id)) return id;
  } catch {
    /* profile 索引不存在或格式变动时走默认 profile */
  }
  return "local-default";
}

function candidateProfileStateDbs(env = process.env) {
  const explicit = String((env && env.A2ORCA_ORCA_PROFILE_STATE_DB) || "").trim();
  if (explicit) return [path.resolve(explicit)];
  const dataDir = orcaDataDir(env);
  const active = activeProfileId(dataDir);
  const out = [path.join(dataDir, "profiles", active, "profile-state.db")];
  try {
    for (const name of fs.readdirSync(path.join(dataDir, "profiles"))) {
      if (name === active) continue;
      const p = path.join(dataDir, "profiles", name, "profile-state.db");
      if (fs.existsSync(p)) out.push(p);
    }
  } catch {
    /* profiles 目录不存在时只尝试 active 路径 */
  }
  return out;
}

function readFolderWorkspacesPayloadFromSqlite(dbPath) {
  // 优先系统 sqlite3（-readonly，macOS 自带，无 ExperimentalWarning）；
  // 不可用时再退回 Node 内置 sqlite。
  const run = spawnSync(
    "sqlite3",
    ["-readonly", dbPath, "SELECT payload FROM profile_state_documents WHERE domain='folderWorkspaces'"],
    { encoding: "utf8", timeout: 1500, killSignal: "SIGKILL", stdio: ["ignore", "pipe", "pipe"] }
  );
  if (!run.error && run.status === 0 && String(run.stdout || "").trim()) {
    return String(run.stdout).trim();
  }
  try {
    const { DatabaseSync } = require("node:sqlite");
    const db = new DatabaseSync(dbPath, { readOnly: true });
    try {
      const row = db
        .prepare("SELECT payload FROM profile_state_documents WHERE domain = ?")
        .get("folderWorkspaces");
      return row && row.payload ? String(row.payload) : null;
    } finally {
      try {
        db.close();
      } catch {
        /* ignore */
      }
    }
  } catch {
    return null;
  }
}

function readFolderWorkspaces(dbPath) {
  const payload = readFolderWorkspacesPayloadFromSqlite(dbPath);
  if (!payload) return [];
  try {
    const parsed = JSON.parse(payload);
    return Array.isArray(parsed) ? parsed.filter((w) => w && typeof w === "object") : [];
  } catch {
    return [];
  }
}

function resolveHomeWorkspace({ env = process.env, homePath = null } = {}) {
  const homeThread = resolvePathOrRaw(homePath || homeThreadPath(env));
  let fallbackPath = homePath || homeThreadPath(env);
  try {
    if (fs.existsSync(homeThread)) fallbackPath = fs.realpathSync(homeThread);
  } catch {
    /* 保留原路径 */
  }
  const wanted = new Set([homeThread, resolvePathOrRaw(fallbackPath)].filter(Boolean));
  let lastError = "";
  for (const dbPath of candidateProfileStateDbs(env)) {
    if (!fs.existsSync(dbPath)) {
      lastError = lastError || `profile-state.db 不存在：${dbPath}`;
      continue;
    }
    const workspaces = readFolderWorkspaces(dbPath);
    const match = workspaces.find((w) => {
      const raw = String(w.folderPath || "").trim();
      if (!raw) return false;
      let p = resolvePathOrRaw(raw);
      try {
        if (fs.existsSync(p)) p = fs.realpathSync(p);
      } catch {
        /* 保留 resolve 结果 */
      }
      return wanted.has(p) || wanted.has(resolvePathOrRaw(raw));
    });
    if (match && match.id) {
      const id = String(match.id).trim();
      return {
        ok: true,
        folderId: `folder:${id}`,
        worktreeSelector: `folder:${id}`,
        path: homeThread,
        name: String(match.name || "Home"),
        source: "profile_state",
        dbPath,
        error: null,
      };
    }
    lastError = lastError || `folderWorkspaces 中找不到 folderPath=${homeThread}`;
  }
  try {
    fs.mkdirSync(homeThread, { recursive: true });
  } catch {
    /* 目录创建失败不影响 path 选择器回退 */
  }
  return {
    ok: false,
    folderId: null,
    // 仍指向同一个 Home 文件夹（Orca CLI 的 path: selector 会再解析成 folder:<id>）。
    worktreeSelector: `path:${homeThread}`,
    path: homeThread,
    name: "Home",
    source: "path_selector_fallback",
    dbPath: null,
    error: lastError || "未找到 Home folder workspace",
  };
}

function resolveHomeTarget({ env = process.env } = {}) {
  const ws = resolveHomeWorkspace({ env });
  const agentRaw = String((env && env.A2ORCA_HOME_AGENT) || DEFAULT_AGENT).trim();
  const agent = /^[A-Za-z0-9._-]{1,40}$/.test(agentRaw) ? agentRaw : DEFAULT_AGENT;
  return {
    kind: "home",
    label: "Home",
    path: ws.path,
    folderId: ws.folderId,
    worktree: ws.worktreeSelector,
    agent,
    source: ws.source,
    dbPath: ws.dbPath,
    error: ws.error,
  };
}

module.exports = {
  HOME_THREAD_REL,
  DEFAULT_AGENT,
  homeThreadPath,
  orcaDataDir,
  candidateProfileStateDbs,
  resolveHomeWorkspace,
  resolveHomeTarget,
};
