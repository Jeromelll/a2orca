"use strict";

// 离线验证 detached proposal-runner：不调用真实 bridge / Orca，只注入 fake spawnSync。
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

const topics = require("../bridge/lib/topics");
const router = require("../bridge/lib/router");
const proposalRunner = require("../bridge/lib/proposal-runner");

function setupEnv() {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "a2orca-proposal-runner-"));
  const env = {
    HOME: path.join(root, "user-home"),
    A2ORCA_HOME: path.join(root, "home"),
    A2ORCA_ROUTING: "on",
  };
  fs.mkdirSync(path.join(env.HOME, ".orca", "bots", "bot-egg"), { recursive: true });
  fs.writeFileSync(
    path.join(env.HOME, ".orca", "bots", "bot-egg", "bot.json"),
    JSON.stringify({ name: "Eggbot", agent: "pi" })
  );
  fs.mkdirSync(path.join(env.HOME, ".orca", "bots", "bot-main"), { recursive: true });
  fs.writeFileSync(
    path.join(env.HOME, ".orca", "bots", "bot-main", "bot.json"),
    JSON.stringify({ name: "主", agent: "pi" })
  );
  return env;
}

function seedProposal(env, now, label = "拼多多TEMU广告变现") {
  const store = topics.emptyStore();
  const rec = topics.recordUnassigned(store, {
    topicLabel: label,
    keywords: ["temu"],
    recurring: true,
    proposedBotName: "投研｜TEMU广告",
    now,
  });
  topics.saveTopics(store, { env });
  assert.ok(rec.proposal);
  return rec.proposal;
}

function encodePayload(proposal, instruction = "提议发送文本") {
  return Buffer.from(JSON.stringify({ proposal, instruction }), "utf8").toString("base64");
}

const argValue = (args, flag) => args[args.indexOf(flag) + 1];

test("proposal-runner：spawnSync 调 bridge/a2orca 发 Eggbot 提案，timeout 45s/ROUTING=off，exit 0 保留冷却", () => {
  const env = setupEnv();
  const now = Date.parse("2026-12-18T04:00:00Z");
  const proposal = seedProposal(env, now);
  const payload = encodePayload(proposal, "【建 Bot 提议】测试文本");
  let captured = null;
  const result = proposalRunner.runProposal({
    payload,
    env,
    now: now + 1000,
    spawnSyncFn: (cmd, args, opts) => {
      captured = { cmd, args, opts };
      return { status: 0, signal: null, error: null };
    },
  });
  assert.equal(result.ok, true);
  assert.equal(result.rolledBack, false);
  assert.ok(captured);
  assert.equal(captured.cmd, process.execPath);
  assert.equal(captured.args[0], path.join(__dirname, "..", "bridge", "a2orca"));
  assert.equal(captured.args[1], "send");
  assert.equal(argValue(captured.args, "--bot"), "Eggbot");
  assert.equal(captured.args.includes("--new-chat"), true);
  assert.equal(argValue(captured.args, "--from"), "app:a2orca");
  assert.equal(argValue(captured.args, "--instruction"), "【建 Bot 提议】测试文本");
  assert.equal(captured.opts.timeout, 45000);
  assert.equal(captured.opts.env.A2ORCA_ROUTING, "off");
  assert.equal(captured.opts.env.A2ORCA_ASYNC, "off", "runner 自己已 detached，子发送同步等真实结果才能失败回滚");
  assert.equal(captured.opts.env.A2ORCA_HOME, env.A2ORCA_HOME, "runner 继承父进程 topics 环境");

  const after = topics.loadTopics({ env });
  assert.equal(after.proposals.length, 1, "exit 0 应保留 proposal 记录");
  assert.ok(after.unassigned[topics.topicKey(proposal.topicLabel)].lastProposalAt);
  assert.ok(after.lastProposalAt);
});

test("proposal-runner：子发送退出非 0 或 timeout/error 时回滚冷却与 proposal 记录", () => {
  const now = Date.parse("2026-12-18T04:00:00Z");
  const cases = [
    { name: "exit 1", result: { status: 1, signal: null, error: null } },
    { name: "exit 2", result: { status: 2, signal: null } },
    {
      name: "timeout",
      result: {
        status: null,
        signal: "SIGTERM",
        error: Object.assign(new Error("spawnSync ETIMEDOUT"), { code: "ETIMEDOUT" }),
      },
    },
    { name: "signal", result: { status: null, signal: "SIGKILL" } },
  ];
  for (const c of cases) {
    const env = setupEnv();
    const proposal = seedProposal(env, now);
    const result = proposalRunner.runProposal({
      payload: encodePayload(proposal),
      env,
      now: now + 1000,
      spawnSyncFn: () => c.result,
    });
    assert.equal(result.ok, false, c.name);
    assert.equal(result.rolledBack, true, c.name);
    const after = topics.loadTopics({ env });
    assert.equal(after.proposals.length, 0, `${c.name}: 回滚 proposal 记录`);
    const rec = after.unassigned[topics.topicKey(proposal.topicLabel)];
    assert.equal(rec.lastProposalAt, null, `${c.name}: 回滚 lastProposalAt`);
    assert.equal(rec.proposalCount, 0, `${c.name}: 回滚 proposalCount`);
    assert.ok(!after.lastProposalAt, `${c.name}: 回滚全局 lastProposalAt`);
  }
});

test("proposal-runner：main 返回退出码（成功 0 / 失败 1 / 无效 payload 2）", () => {
  const now = Date.parse("2026-12-18T04:00:00Z");
  const successEnv = setupEnv();
  const successProposal = seedProposal(successEnv, now);
  assert.equal(
    proposalRunner.main([encodePayload(successProposal)], successEnv, {
      now,
      spawnSyncFn: () => ({ status: 0 }),
    }),
    0
  );
  const failEnv = setupEnv();
  const failProposal = seedProposal(failEnv, now);
  assert.equal(
    proposalRunner.main([encodePayload(failProposal)], failEnv, {
      now,
      spawnSyncFn: () => ({ status: 1 }),
    }),
    1
  );
  assert.equal(
    proposalRunner.main(["not a payload"], failEnv, {
      now,
      spawnSyncFn: () => {
        throw new Error("不应调用");
      },
    }),
    2
  );
});

test("spawnProposal：detached runner + unref 立即返回，不等待子进程；禁用/同步失败路径保持", () => {
  const proposal = {
    topicLabel: "PQC专题",
    keywords: ["pqc"],
    proposedBotName: "投研｜PQC",
    createdAt: "2026-12-18T04:00:00.000Z",
    lastProposalAt: "2026-12-18T04:00:00.000Z",
    recurring: true,
  };
  let captured = null;
  let unrefCalled = false;
  const started = Date.now();
  const ok = router.spawnProposal(proposal, {
    env: { A2ORCA_PROPOSAL_SPAWN: "1" },
    spawnFn: (cmd, args, opts) => {
      captured = { cmd, args, opts };
      return {
        on() {},
        unref() {
          unrefCalled = true;
        },
      };
    },
  });
  const elapsed = Date.now() - started;
  assert.equal(ok, true);
  assert.ok(elapsed < 200, `父进程应立即返回，实际 ${elapsed}ms`);
  assert.equal(captured.cmd, process.execPath);
  assert.equal(captured.opts.detached, true);
  assert.equal(captured.opts.stdio, "ignore");
  assert.equal(captured.opts.env.A2ORCA_ROUTING, "off");
  assert.equal(unrefCalled, true, "必须 unref 不阻塞父进程退出");
  assert.ok(captured.args[0].endsWith(path.join("lib", "proposal-runner.js")));
  const payload = JSON.parse(Buffer.from(captured.args[1], "base64").toString("utf8"));
  assert.equal(payload.proposal.topicLabel, "PQC专题");
  assert.ok(payload.instruction.includes("PQC专题"));

  // A2ORCA_PROPOSAL_SPAWN=0：不 spawn。
  let called = false;
  assert.equal(
    router.spawnProposal(proposal, {
      env: { A2ORCA_PROPOSAL_SPAWN: "0" },
      spawnFn: () => {
        called = true;
        return { on() {}, unref() {} };
      },
    }),
    false
  );
  assert.equal(called, false);

  // 同步 spawn 失败（throw / null）：返回 false，由 commitRouteSuccess 立即回滚。
  assert.equal(
    router.spawnProposal(proposal, {
      env: { A2ORCA_PROPOSAL_SPAWN: "1" },
      spawnFn: () => {
        throw new Error("spawn boom");
      },
    }),
    false
  );
  assert.equal(
    router.spawnProposal(proposal, {
      env: { A2ORCA_PROPOSAL_SPAWN: "1" },
      spawnFn: () => null,
    }),
    false
  );
});
