"use strict";

// 测试用 Orca profile-state 夹具：在临时 HOME 下写入真实的 SQLite profile-state.db，
// 让 Home folder workspace 解析走和生产同一条「读 profile-state.db、按 folderPath 匹配」路径。
const fs = require("node:fs");
const path = require("node:path");
const { spawnSync } = require("node:child_process");

function orcaDataDir(userHome) {
  return path.join(userHome, "Library", "Application Support", "orca");
}

function writeOrcaProfileState(userHome, { profileId = "local-default", folderWorkspaces = [] } = {}) {
  const dataDir = orcaDataDir(userHome);
  const profileDir = path.join(dataDir, "profiles", profileId);
  fs.mkdirSync(profileDir, { recursive: true });
  fs.writeFileSync(
    path.join(dataDir, "orca-profile-index.json"),
    JSON.stringify(
      {
        schemaVersion: 1,
        activeProfileId: profileId,
        profiles: [{ id: profileId, name: "Personal" }],
      },
      null,
      2
    )
  );
  const dbPath = path.join(profileDir, "profile-state.db");
  try {
    fs.rmSync(dbPath, { force: true });
  } catch {
    /* ignore */
  }
  const entries = folderWorkspaces.map((w) => ({
    id: w.id,
    projectGroupId: w.projectGroupId || `thread-home-${w.id}`,
    name: w.name || "Home",
    folderPath: w.folderPath,
    connectionId: null,
    creatorProvenance: { kind: "host" },
    linkedTask: null,
    linkedTaskSourceContext: null,
    comment: "",
    isArchived: false,
    isUnread: false,
    isPinned: false,
    sortOrder: 1,
    lastActivityAt: 1,
    createdAt: 1,
    updatedAt: 1,
  }));
  const payload = JSON.stringify(entries).replace(/'/g, "''");
  const sql = `
    CREATE TABLE profile_state_documents (
      domain TEXT PRIMARY KEY NOT NULL,
      payload TEXT NOT NULL,
      domain_version INTEGER NOT NULL,
      revision INTEGER NOT NULL,
      updated_at INTEGER NOT NULL,
      content_hash TEXT NOT NULL
    );
    INSERT INTO profile_state_documents (domain, payload, domain_version, revision, updated_at, content_hash)
    VALUES ('folderWorkspaces', '${payload}', 1, 1, 1, 'test-hash');
  `;
  const run = spawnSync("sqlite3", [dbPath], { input: sql, encoding: "utf8" });
  if (run.error || run.status !== 0) {
    throw new Error(`sqlite3 创建测试夹具失败：${(run.error && run.error.message) || run.stderr || run.status}`);
  }
  return dbPath;
}

function writeHomeFolderWorkspace(userHome, {
  id = "11111111-2222-3333-4444-555555555555",
  extra = [],
} = {}) {
  const homePath = path.join(userHome, ".orca", "threads", "home");
  fs.mkdirSync(homePath, { recursive: true });
  const folderWorkspaces = [
    // 放一个同名但不同 path 的干扰项：解析必须按 path，不是按 name。
    { id: "dddddddd-0000-0000-0000-000000000001", name: "Home", folderPath: path.join(userHome, "somewhere-else") },
    ...extra.map((w) => ({ name: "Other", ...w })),
    { id, name: "Home", folderPath: homePath },
  ];
  const dbPath = writeOrcaProfileState(userHome, { folderWorkspaces });
  return { id, folderId: `folder:${id}`, homePath, dbPath };
}

module.exports = { writeOrcaProfileState, writeHomeFolderWorkspace };
