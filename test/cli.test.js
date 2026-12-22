"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawnSync, spawn } = require("node:child_process");

const { writeStubOrca, writeOsascriptStub, writeFakeBot } = require("./helpers/stub-orca");

const CLI = path.join(__dirname, "..", "bridge", "a2orca");
const HEADER = "[来自 A2Orca]";

function setup() {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "a2orca-cli-"));
  const bin = path.join(root, "bin");
  const orca = writeStubOrca(bin);
  writeOsascriptStub(bin);
  const userHome = path.join(root, "user-home");
  const botSpecs = [
    { name: "主", dir: "bot", agent: "pi" },
    { name: "Eggbot", dir: "egg", agent: "pi" },
    { name: "投研｜周会", dir: "weekly", agent: "pi" },
    { name: "BotA", dir: "bot-a", agent: "pi" },
    { name: "BotB", dir: "bot-b", agent: "pi" },
    { name: "BotC", dir: "bot-c", agent: "pi" },
  ];
  const botDirs = {};
  for (const spec of botSpecs) botDirs[spec.name] = writeFakeBot(userHome, spec);
  const env = {
    ...process.env,
    HOME: userHome,
    PATH: `${bin}:${process.env.PATH}`,
    A2ORCA_HOME: path.join(root, "home"),
    ORCA_CLI_COMMAND: orca,
    A2ORCA_ARGV_LOG: path.join(root, "argv.log"),
    A2ORCA_NOTIFY_LOG: path.join(root, "notify.log"),
    // 既有 CLI 回归用旧行为（不跑自动路由），并显式走同步核心路径断言逐次投递/失败语义；
    // 默认异步前台（立即 accepted + detached worker）由 test/async-send.test.js 覆盖。
    A2ORCA_ROUTING: "off",
    A2ORCA_ASYNC: "off",
  };
  // 测试进程可能就跑在 Orca 会话里；默认场景显式清掉，两种环境由用例自己设置。
  delete env.ORCA_AGENT_SESSION_ID;
  delete env.ORCA_TERMINAL_HANDLE;
  const configPath = path.join(env.A2ORCA_HOME, "config.json");
  const outboxDir = path.join(env.A2ORCA_HOME, "outbox");

  function run(args, extraEnv = {}, input) {
    return spawnSync(CLI, args, {
      encoding: "utf8",
      env: { ...env, ...extraEnv },
      input,
      timeout: 60000,
    });
  }
  function calls() {
    try {
      return fs
        .readFileSync(env.A2ORCA_ARGV_LOG, "utf8")
        .split("\n")
        .filter(Boolean)
        .map((l) => JSON.parse(l));
    } catch {
      return [];
    }
  }
  function notifications() {
    try {
      return fs.readFileSync(env.A2ORCA_NOTIFY_LOG, "utf8").split("\n").filter(Boolean);
    } catch {
      return [];
    }
  }
  function outbox() {
    try {
      return fs
        .readdirSync(outboxDir)
        .filter((f) => f.endsWith(".json"))
        .map((f) => JSON.parse(fs.readFileSync(path.join(outboxDir, f), "utf8")));
    } catch {
      return [];
    }
  }
  function config() {
    return JSON.parse(fs.readFileSync(configPath, "utf8"));
  }
  return { root, env, run, calls, notifications, outbox, config, configPath, outboxDir, orca, botDirs, userHome };
}

function argValue(argv, flag) {
  const i = argv.indexOf(flag);
  return i < 0 ? undefined : argv[i + 1];
}

function launches(calls) {
  return calls.filter((c) => c[0] === "agent" && c[1] === "launch");
}
function agentSends(calls) {
  return calls.filter((c) => c[0] === "agent" && c[1] === "send");
}
function renames(calls) {
  return calls.filter((c) => c[0] === "chat" && c[1] === "rename");
}
function legacyOrchestrationCalls(calls) {
  return calls.filter((c) => c[0] === "orchestration");
}
function promptOf(call) {
  return argValue(call, call[1] === "launch" ? "--prompt" : "--text");
}

function scriptEnv(t, name, steps) {
  return {
    A2ORCA_STUB_FAIL_SCRIPT: JSON.stringify(steps),
    A2ORCA_STUB_SCRIPT_COUNTER: path.join(t.root, `${name}.count`),
  };
}

test("send --new-chat：每次在 bot 主目录 launch 新会话、改名 from: subject、不改 entryChats", () => {
  const t = setup();
  // 先建一个固定入口会话
  const first = t.run(["send", "--text", "入口第一条", "--title", "入口标题"], {
    A2ORCA_STUB_CHAT_ID: "chat-entry-1",
  });
  assert.equal(first.status, 0, first.stderr);
  assert.equal(t.config().entryChats["主"], "chat-entry-1");

  // --new-chat + --from app:a2orca 走 dry-run
  const dry = t.run([
    "send",
    "--dry-run",
    "--new-chat",
    "--from",
    "app:a2orca",
    "--source-app",
    "Safari",
    "--text",
    "一段选中文字",
    "--instruction",
    "帮我提炼三条结论",
  ]);
  assert.equal(dry.status, 0, dry.stderr);
  const dryJson = JSON.parse(dry.stdout);
  assert.equal(dryJson.chatMode, "new");
  assert.equal(argValue(dryJson.argv, "--agent"), "pi");
  assert.equal(argValue(dryJson.argv, "--worktree"), `path:${t.botDirs["主"]}`);
  assert.equal(argValue(dryJson.argv, "--surface"), "chat");
  assert.equal(argValue(dryJson.argv, "--environment"), "local");
  assert.equal(dryJson.argv.includes("--from"), false);
  assert.equal(dryJson.argv.includes("--to"), false);
  assert.equal(dryJson.argv.includes("--chat"), false);
  const dryPrompt = argValue(dryJson.argv, "--prompt");
  assert.ok(dryPrompt.startsWith(`${HEADER}\nSubject: 帮我提炼三条结论\n\n`));
  assert.ok(dryPrompt.includes("> 一段选中文字"));
  assert.equal(dryJson.subject, "帮我提炼三条结论");
  assert.equal(dryJson.subject.startsWith("[入口]"), false);

  // 真实发送 --new-chat：launch + rename，不改入口会话记录
  const real = t.run(
    [
      "send",
      "--new-chat",
      "--from",
      "app:a2orca",
      "--source-app",
      "Safari",
      "--text",
      "一段选中文字",
      "--instruction",
      "帮我提炼三条结论",
    ],
    { A2ORCA_STUB_CHAT_ID: "chat-new-99" }
  );
  assert.equal(real.status, 0, real.stderr);

  const calls = t.calls();
  assert.equal(legacyOrchestrationCalls(calls).length, 0);
  const allLaunches = launches(calls);
  assert.equal(allLaunches.length, 2);
  const lastLaunch = allLaunches[allLaunches.length - 1];
  assert.equal(argValue(lastLaunch, "--environment"), "local");
  assert.equal(argValue(lastLaunch, "--agent"), "pi");
  assert.equal(argValue(lastLaunch, "--worktree"), `path:${t.botDirs["主"]}`);
  assert.equal(argValue(lastLaunch, "--surface"), "chat");
  assert.ok(promptOf(lastLaunch).includes("Subject: 帮我提炼三条结论"));

  const allRenames = renames(calls);
  assert.equal(allRenames.length, 2);
  assert.equal(argValue(allRenames[0], "--name"), "[入口] 主");
  assert.equal(argValue(allRenames[1], "--session"), "chat-new-99");
  assert.equal(argValue(allRenames[1], "--name"), "app:a2orca: 帮我提炼三条结论");
  assert.equal(argValue(allRenames[1], "--environment"), "local");

  assert.equal(t.config().entryChats["主"], "chat-entry-1");
  const newEntry = t.outbox().find((e) => e.subject === "帮我提炼三条结论");
  assert.equal(newEntry.status, "sent");
  assert.equal(newEntry.chatId, "chat-new-99");
});

test("send --new-chat --from ext:orca-select：新会话标题保留 ext 句柄", () => {
  const t = setup();
  const r = t.run(
    ["send", "--new-chat", "--from", "ext:orca-select", "--text", "x", "--instruction", "整理"],
    { A2ORCA_STUB_CHAT_ID: "chat-ext-1" }
  );
  assert.equal(r.status, 0, r.stderr);
  const rename = renames(t.calls())[0];
  assert.equal(argValue(rename, "--name"), "ext:orca-select: 整理");
  assert.deepEqual(t.config().entryChats, {});
});

test("retry：chatMode=new 且 outbox 已有非空 chatId 时优先复用该 chatId（agent send）", () => {
  const t = setup();
  const outboxMod = require("../bridge/lib/outbox");
  const entry = outboxMod.createEntry(t.outboxDir, {
    bot: "主",
    subject: "独立任务标题",
    body: "任务正文",
    from: "app:a2orca",
    chatMode: "new",
    chatId: "chat-new-existing-42",
  });
  outboxMod.updateEntry(t.outboxDir, entry.id, { status: "failed", error: "temporary timeout", attempts: 1 });

  const r = t.run(["retry"], { A2ORCA_STUB_CHAT_ID: "chat-should-not-create" });
  assert.equal(r.status, 0, r.stderr);

  const calls = t.calls();
  assert.equal(launches(calls).length, 0);
  assert.equal(renames(calls).length, 0);
  const sends = agentSends(calls);
  assert.equal(sends.length, 1);
  assert.equal(argValue(sends[0], "--id"), "chat-new-existing-42");
  assert.equal(argValue(sends[0], "--environment"), "local");
  const prompt = promptOf(sends[0]);
  assert.ok(prompt.startsWith(`${HEADER}\nSubject: 独立任务标题\n\n任务正文`));
  assert.equal(t.outbox()[0].status, "sent");
  assert.equal(t.outbox()[0].chatId, "chat-new-existing-42");
});

test("retry <id>：只重发指定的失败条目，其它失败条目保持不变", () => {
  const t = setup();
  const outboxMod = require("../bridge/lib/outbox");
  const e1 = outboxMod.createEntry(t.outboxDir, {
    bot: "主",
    subject: "失败条一",
    body: "内容一",
    from: "app:a2orca",
    chatMode: "new",
    chatId: null,
  });
  outboxMod.updateEntry(t.outboxDir, e1.id, { status: "failed", error: "err1", attempts: 1 });
  const e2 = outboxMod.createEntry(t.outboxDir, {
    bot: "主",
    subject: "失败条二",
    body: "内容二",
    from: "app:a2orca",
    chatMode: "new",
    chatId: null,
  });
  outboxMod.updateEntry(t.outboxDir, e2.id, { status: "failed", error: "err2", attempts: 1 });

  const r = t.run(["retry", e2.id], { A2ORCA_STUB_CHAT_ID: "chat-single-retry" });
  assert.equal(r.status, 0, r.stderr);

  const calls = t.calls();
  const allLaunches = launches(calls);
  assert.equal(allLaunches.length, 1);
  assert.ok(promptOf(allLaunches[0]).includes("Subject: 失败条二"));
  assert.ok(promptOf(allLaunches[0]).includes("内容二"));
  assert.equal(argValue(renames(calls)[0], "--name"), "app:a2orca: 失败条二");

  const entries = new Map(t.outbox().map((e) => [e.id, e]));
  assert.equal(entries.get(e1.id).status, "failed");
  assert.equal(entries.get(e2.id).status, "sent");
});

test("retry：陈旧 pending 视为中断条目重发，新 pending 不动", () => {
  const t = setup();
  const outboxMod = require("../bridge/lib/outbox");
  const old = Date.now() - outboxMod.STALE_PENDING_MS - 60 * 1000;
  const stale = outboxMod.createEntry(
    t.outboxDir,
    {
      bot: "主",
      subject: "陈旧 pending",
      body: "陈旧内容",
      from: "app:a2orca",
      chatMode: "entry",
      chatId: null,
    },
    { now: old }
  );
  const fresh = outboxMod.createEntry(t.outboxDir, {
    bot: "主",
    subject: "新 pending",
    body: "新内容",
    from: "app:a2orca",
    chatMode: "entry",
    chatId: null,
  });

  // retry <id> 不抢跑新 pending。
  const freshRetry = t.run(["retry", fresh.id], { A2ORCA_STUB_CHAT_ID: "chat-should-not-send" });
  assert.equal(freshRetry.status, 1);
  assert.equal(launches(t.calls()).length, 0, "新 pending 不应被 retry <id> 抢跑");
  assert.equal(outboxMod.readEntry(t.outboxDir, fresh.id).status, "pending");

  // retry all：只重发陈旧 pending，新 pending 原封不动。
  const r = t.run(["retry"], { A2ORCA_STUB_CHAT_ID: "chat-stale-pending" });
  assert.equal(r.status, 0, r.stderr);
  const entries = new Map(t.outbox().map((e) => [e.id, e]));
  assert.equal(entries.get(stale.id).status, "sent");
  assert.equal(entries.get(stale.id).chatId, "chat-stale-pending");
  assert.equal(entries.get(fresh.id).status, "pending");
  assert.equal(entries.get(fresh.id).updatedAt, fresh.updatedAt, "新 pending 不应被改写");
  const allLaunches = launches(t.calls());
  assert.equal(allLaunches.length, 1);
  assert.ok(promptOf(allLaunches[0]).includes("Subject: 陈旧 pending"));
  assert.ok(promptOf(allLaunches[0]).includes("陈旧内容"));

  // retry <id> 可重发指定的陈旧 pending。
  const t2 = setup();
  const stale2 = outboxMod.createEntry(
    t2.outboxDir,
    {
      bot: "主",
      subject: "指定陈旧 pending",
      body: "指定陈旧内容",
      from: "app:a2orca",
      chatMode: "new",
      chatId: null,
    },
    { now: old }
  );
  const r2 = t2.run(["retry", stale2.id], { A2ORCA_STUB_CHAT_ID: "chat-stale-by-id" });
  assert.equal(r2.status, 0, r2.stderr);
  assert.equal(outboxMod.readEntry(t2.outboxDir, stale2.id).status, "sent");
  assert.equal(outboxMod.readEntry(t2.outboxDir, stale2.id).chatId, "chat-stale-by-id");
  const launches2 = launches(t2.calls());
  assert.equal(launches2.length, 1);
  assert.ok(promptOf(launches2[0]).includes("Subject: 指定陈旧 pending"));
});

test("send（截图内联）：--image 规划持久路径进正文，dry-run 不落盘、不调用 orca", () => {
  const t = setup();
  const shots = path.join(t.root, "shots");
  fs.mkdirSync(shots, { recursive: true });
  const demo = path.join(shots, "appshot-demo.png");
  const only = path.join(shots, "appshot-only.png");
  fs.writeFileSync(demo, "DEMO-BYTES");
  fs.writeFileSync(only, "ONLY-BYTES");

  const both = t.run([
    "send",
    "--dry-run",
    "--new-chat",
    "--from",
    "app:a2orca",
    "--source-app",
    "Safari",
    "--title",
    "产品方案",
    "--image",
    demo,
    "--text",
    "核心指标同比增长 40%",
    "--instruction",
    "请拆解原因",
  ]);
  assert.equal(both.status, 0, both.stderr);
  const bothJson = JSON.parse(both.stdout);
  assert.equal(argValue(bothJson.argv, "--surface"), "chat");
  assert.equal(bothJson.argv.includes("--from"), false);
  assert.equal(bothJson.from, "app:a2orca");
  assert.ok(bothJson.body.includes("已附当前窗口截图（AppShot）："));
  const bothImages = [...bothJson.body.matchAll(/!\[窗口截图\]\(<([^<>]+)>\)/g)].map((m) => m[1]);
  assert.equal(bothImages.length, 1);
  const target = bothImages[0];
  assert.equal(path.dirname(target), path.join(t.env.A2ORCA_HOME, "screenshots"));
  assert.ok(path.basename(target).endsWith("appshot-demo.png"));
  assert.ok(bothJson.body.includes(`原图文件：${target}`));
  assert.equal(bothJson.body.includes(`- ${demo}`), false);
  assert.ok(bothJson.body.includes("选中内容（重点强调）："));
  assert.ok(bothJson.body.includes("> 核心指标同比增长 40%"));
  assert.ok(bothJson.body.includes("指令：请拆解原因"));
  assert.equal(bothJson.subject, "请拆解原因");

  // 发出去的 prompt 带 A2Orca 消息头 + 完整正文（含截图 markdown / 原图路径 / 来源 / 指令），不含回信指令。
  const prompt = argValue(bothJson.argv, "--prompt");
  assert.ok(prompt.startsWith(`${HEADER}\nSubject: 请拆解原因\n\n`));
  assert.ok(prompt.includes(`![窗口截图](<${target}>)`));
  assert.ok(prompt.includes(`原图文件：${target}`));
  assert.ok(prompt.includes("来源：产品方案"));
  assert.ok(prompt.includes("来源 App：Safari"));
  assert.ok(prompt.includes("指令：请拆解原因"));
  for (const forbidden of ["orchestration reply", "botRequest", "Reply:"]) {
    assert.equal(prompt.includes(forbidden), false, forbidden);
  }
  assert.equal(fs.existsSync(target), false, "dry-run 不能落盘");
  assert.equal(fs.existsSync(path.join(t.env.A2ORCA_HOME, "screenshots")), false);
  assert.equal(fs.existsSync(t.env.A2ORCA_HOME), false, "dry-run 不能创建 A2ORCA_HOME / config.json");
  assert.deepEqual(t.calls(), []);
  assert.deepEqual(t.outbox(), []);

  const shotOnly = t.run([
    "send",
    "--dry-run",
    "--new-chat",
    "--from",
    "app:a2orca",
    "--source-app",
    "Preview",
    "--image",
    only,
  ]);
  assert.equal(shotOnly.status, 0, shotOnly.stderr);
  const shotOnlyJson = JSON.parse(shotOnly.stdout);
  assert.equal(shotOnlyJson.argv.includes("--from"), false);
  assert.ok(shotOnlyJson.body.includes("![窗口截图](<"));
  assert.ok(shotOnlyJson.body.includes(`原图文件：${path.dirname(target)}`));
  const shotPrompt = argValue(shotOnlyJson.argv, "--prompt");
  assert.ok(shotPrompt.includes("![窗口截图](<"));
  assert.ok(shotPrompt.includes("原图文件："));
  assert.equal(shotOnlyJson.body.includes("选中内容"), false);
  assert.equal(shotOnlyJson.subject, "Preview：窗口截图");

  const instrOnly = t.run([
    "send",
    "--dry-run",
    "--new-chat",
    "--from",
    "app:a2orca",
    "--source-app",
    "Safari",
    "--instruction",
    "帮我整理今天的待办事项",
  ]);
  assert.equal(instrOnly.status, 0, instrOnly.stderr);
  const instrOnlyJson = JSON.parse(instrOnly.stdout);
  assert.equal(instrOnlyJson.argv.includes("--from"), false);
  assert.ok(instrOnlyJson.body.includes("指令：帮我整理今天的待办事项"));
  assert.equal(instrOnlyJson.subject, "帮我整理今天的待办事项");
});

test("send：真实发送把截图复制进 screenshots，outbox 存原正文，发给 orca 的 prompt 内联 markdown 且不增生", () => {
  const t = setup();
  const home = path.join(t.root, "Application Support", "a2orca");
  const srcDir = path.join(t.root, "shots");
  fs.mkdirSync(srcDir, { recursive: true });
  const source = path.join(srcDir, "appshot real.png");
  fs.writeFileSync(source, "REAL-PNG-BYTES");

  const first = t.run(
    ["send", "--source-app", "Safari", "--title", "问答", "--image", source, "--instruction", "讲讲这道题"],
    { A2ORCA_HOME: home, A2ORCA_STUB_CHAT_ID: "chat-shots" }
  );
  assert.equal(first.status, 0, first.stderr);

  const homeOutbox = () =>
    fs
      .readdirSync(path.join(home, "outbox"))
      .filter((f) => f.endsWith(".json"))
      .map((f) => JSON.parse(fs.readFileSync(path.join(home, "outbox", f), "utf8")));
  const [entry] = homeOutbox();
  const images = [...entry.body.matchAll(/!\[窗口截图\]\(<([^<>]+)>\)/g)].map((m) => m[1]);
  assert.equal(images.length, 1);
  const stored = images[0];
  assert.equal(path.dirname(stored), path.join(home, "screenshots"));
  assert.ok(path.basename(stored).endsWith("appshot real.png"));
  assert.ok(entry.body.includes(`原图文件：${stored}`));
  assert.ok(entry.body.includes("来源：问答"));
  assert.ok(entry.body.includes("来源 App：Safari"));
  assert.ok(entry.body.includes("指令：讲讲这道题"));
  assert.equal(entry.body.includes(HEADER), false, "outbox body 保持 composeBody 原格式");
  assert.deepEqual(fs.readFileSync(stored), fs.readFileSync(source));
  assert.equal(fs.existsSync(source), true);
  assert.deepEqual(fs.readdirSync(path.join(home, "screenshots")), [path.basename(stored)]);

  const callsAfterFirst = t.calls();
  const launch1 = launches(callsAfterFirst)[0];
  const prompt1 = promptOf(launch1);
  assert.ok(prompt1.startsWith(`${HEADER}\nSubject: [入口] 问答\n\n`));
  assert.ok(prompt1.includes(`![窗口截图](<${stored}>)`));
  assert.ok(prompt1.includes(`原图文件：${stored}`));
  assert.ok(prompt1.includes("来源：问答"));
  assert.ok(prompt1.includes("指令：讲讲这道题"));
  for (const forbidden of ["orchestration reply", "botRequest", "Reply:"]) {
    assert.equal(prompt1.includes(forbidden), false, forbidden);
  }

  const second = t.run(
    ["send", "--source-app", "Safari", "--title", "问答", "--image", source, "--instruction", "讲讲这道题"],
    { A2ORCA_HOME: home, A2ORCA_STUB_CHAT_ID: "chat-shots" }
  );
  assert.equal(second.status, 0, second.stderr);
  assert.equal(fs.readdirSync(path.join(home, "screenshots")).length, 1, "同一张图不能重复增生");
  for (const e of homeOutbox()) {
    assert.ok(e.body.includes(`![窗口截图](<${stored}>)`));
  }
  const secondSend = agentSends(t.calls())[0];
  assert.equal(argValue(secondSend, "--id"), "chat-shots");
  assert.ok(promptOf(secondSend).includes(`![窗口截图](<${stored}>)`));
});

test("send：源截图缺失或持久化失败时回退原路径，发送流程不中断且给出回退提示", () => {
  const t = setup();
  const missing = path.join(t.root, "no-such-shot.png");
  const r = t.run(
    ["send", "--title", "缺图", "--image", missing, "--instruction", "看图"],
    { A2ORCA_STUB_CHAT_ID: "chat-missing" }
  );
  assert.equal(r.status, 0, r.stderr);
  assert.match(r.stderr, /回退/);
  const [entry] = t.outbox();
  assert.equal(entry.status, "sent");
  assert.ok(entry.body.includes(`![窗口截图](<${missing}>)`));
  assert.ok(entry.body.includes(`原图文件：${missing}`));

  // 持久目录被普通文件占住：复制失败也回退原路径。
  const t2 = setup();
  const source = path.join(t2.root, "shot.png");
  fs.writeFileSync(source, "BLOCKED-BYTES");
  fs.mkdirSync(t2.env.A2ORCA_HOME, { recursive: true });
  fs.writeFileSync(path.join(t2.env.A2ORCA_HOME, "screenshots"), "not a directory");
  const blocked = t2.run(
    ["send", "--title", "复制失败", "--image", source, "--instruction", "看图"],
    { A2ORCA_STUB_CHAT_ID: "chat-blocked" }
  );
  assert.equal(blocked.status, 0, blocked.stderr);
  assert.match(blocked.stderr, /回退/);
  const [entry2] = t2.outbox();
  assert.equal(entry2.status, "sent");
  assert.ok(entry2.body.includes(`![窗口截图](<${source}>)`));
  assert.ok(entry2.body.includes(`原图文件：${source}`));
});

test("send：发送失败入 outbox 与 retry 都保留持久截图路径", () => {
  const t = setup();
  const source = path.join(t.root, "retry-shot.png");
  fs.writeFileSync(source, "RETRY-BYTES");
  const failed = t.run(
    ["send", "--title", "重试", "--image", source, "--instruction", "再看"],
    { A2ORCA_STUB_FAIL: "agent launch", A2ORCA_STUB_CHAT_ID: "chat-retry" }
  );
  assert.equal(failed.status, 2, failed.stdout);
  const [entry] = t.outbox();
  assert.equal(entry.status, "failed");
  const images = [...entry.body.matchAll(/!\[窗口截图\]\(<([^<>]+)>\)/g)].map((m) => m[1]);
  assert.equal(images.length, 1);
  const stored = images[0];
  assert.equal(path.dirname(stored), path.join(t.env.A2ORCA_HOME, "screenshots"));
  assert.ok(fs.existsSync(stored));
  assert.deepEqual(fs.readFileSync(stored), fs.readFileSync(source));

  const retry = t.run(["retry"], { A2ORCA_STUB_CHAT_ID: "chat-retry" });
  assert.equal(retry.status, 0, retry.stderr);
  const [after] = t.outbox();
  assert.equal(after.status, "sent");
  assert.equal(after.body, entry.body);
  assert.ok(after.body.includes(`![窗口截图](<${stored}>)`));
});

test("send：复用到入口会话仍保持 [入口] 前缀并用 agent send 复用", () => {
  const t = setup();
  t.run(["send", "--text", "初始化入口"], { A2ORCA_STUB_CHAT_ID: "chat-entry-keep" });
  const dry = t.run([
    "send",
    "--dry-run",
    "--from",
    "app:a2orca",
    "--source-app",
    "Notes",
    "--text",
    "续发到入口",
  ]);
  assert.equal(dry.status, 0, dry.stderr);
  const out = JSON.parse(dry.stdout);
  assert.equal(out.chatMode, "entry");
  assert.equal(argValue(out.argv, "--id"), "chat-entry-keep");
  assert.equal(out.argv[0], "agent");
  assert.equal(out.argv[1], "send");
  assert.equal(out.argv.includes("--from"), false);
  assert.ok(out.subject.startsWith("[入口] "));
  assert.ok(promptOf(out.argv).startsWith(`${HEADER}\nSubject: [入口] `));
});

test("send --dry-run：打印新通道 argv/prompt/body/subject，不落盘不发", () => {
  const t = setup();
  const r = t.run(["send", "--dry-run", "--text", "hello", "--title", "标题"]);
  assert.equal(r.status, 0, r.stderr);
  const out = JSON.parse(r.stdout);
  assert.equal(out.argv[0], "agent");
  assert.equal(out.argv[1], "launch");
  assert.equal(argValue(out.argv, "--worktree"), `path:${t.botDirs["主"]}`);
  assert.equal(argValue(out.argv, "--agent"), "pi");
  assert.equal(argValue(out.argv, "--surface"), "chat");
  assert.equal(argValue(out.argv, "--environment"), "local");
  assert.equal(out.argv.includes("--to"), false);
  assert.equal(out.argv.includes("--chat"), false);
  assert.equal(out.argv.includes("--from"), false);
  assert.ok(promptOf(out.argv).startsWith(`${HEADER}\nSubject: [入口] 标题\n\n`));
  assert.ok(out.body.includes("> hello"));
  assert.ok(promptOf(out.argv).includes("> hello"));
  assert.deepEqual(t.calls(), []);
  assert.deepEqual(t.outbox(), []);
  assert.equal(fs.existsSync(t.env.A2ORCA_HOME), false);
});

test("send --dry-run：from 归一化用于标题标识但不进 orca argv，Orca 会话里仍是 app:a2orca", () => {
  const t = setup();
  const outside = JSON.parse(t.run(["send", "--dry-run", "--text", "x"]).stdout);
  assert.equal(outside.from, "app:a2orca");
  assert.equal(outside.argv.includes("--from"), false);
  assert.equal(promptOf(outside.argv).includes("botRequest"), false);

  for (const legacyFrom of ["a2orca", "app:a2orca"]) {
    const mapped = JSON.parse(t.run(["send", "--dry-run", "--from", legacyFrom, "--text", "x"]).stdout);
    assert.equal(mapped.from, "app:a2orca", `dry-run --from ${legacyFrom}`);
    assert.equal(mapped.argv.includes("--from"), false);
  }

  const ext = JSON.parse(t.run(["send", "--dry-run", "--from", "ext:orca-select", "--text", "x"]).stdout);
  assert.equal(ext.from, "ext:orca-select");
  assert.equal(ext.argv.includes("--from"), false);

  const bySession = JSON.parse(
    t.run(["send", "--dry-run", "--text", "x"], {
      ORCA_AGENT_SESSION_ID: "74802563-8c24-4339-837e-57806c2f4eb0",
    }).stdout
  );
  assert.equal(bySession.from, "app:a2orca");
  assert.equal(bySession.argv.includes("--from"), false);

  const byTerminal = JSON.parse(
    t.run(["send", "--dry-run", "--text", "x"], { ORCA_TERMINAL_HANDLE: "term-1" }).stdout
  );
  assert.equal(byTerminal.from, "app:a2orca");
  assert.equal(byTerminal.argv.includes("--from"), false);
});

test("send：新会话标题使用归一化 from 前缀（default/a2orca/app/ext）", () => {
  const cases = [
    { label: "default", args: ["send", "--new-chat", "--text", "d", "--instruction", "指令"], expectedFrom: "app:a2orca" },
    { label: "a2orca", args: ["send", "--new-chat", "--from", "a2orca", "--text", "a", "--instruction", "指令"], expectedFrom: "app:a2orca" },
    { label: "app:a2orca", args: ["send", "--new-chat", "--from", "app:a2orca", "--text", "b", "--instruction", "指令"], expectedFrom: "app:a2orca" },
    { label: "ext:orca-select", args: ["send", "--new-chat", "--from", "ext:orca-select", "--text", "e", "--instruction", "指令"], expectedFrom: "ext:orca-select" },
  ];
  const t = setup();
  cases.forEach((c, idx) => {
    const r = t.run(c.args, { A2ORCA_STUB_CHAT_ID: `chat-title-${idx}` });
    assert.equal(r.status, 0, `${c.label}: ${r.stderr}`);
  });
  const calls = t.calls();
  assert.equal(legacyOrchestrationCalls(calls).length, 0);
  assert.equal(launches(calls).length, cases.length);
  const allRenames = renames(calls);
  assert.equal(allRenames.length, cases.length);
  cases.forEach((c, idx) => {
    assert.equal(argValue(allRenames[idx], "--session"), `chat-title-${idx}`, c.label);
    assert.equal(argValue(allRenames[idx], "--name"), `${c.expectedFrom}: 指令`, c.label);
    assert.equal(argValue(allRenames[idx], "--environment"), "local", c.label);
  });
  const entries = t.outbox().sort((a, b) => String(a.subject).localeCompare(String(b.subject)));
  assert.ok(entries.some((e) => e.from === "ext:orca-select"));
});

test("send：Orca 会话里真实投递照常用新通道，并记住入口会话", () => {
  const t = setup();
  const r = t.run(["send", "--text", "x"], {
    ORCA_AGENT_SESSION_ID: "74802563-8c24-4339-837e-57806c2f4eb0",
    A2ORCA_STUB_CHAT_ID: "chat-session",
  });
  assert.equal(r.status, 0, r.stderr);

  const calls = t.calls();
  const launch = launches(calls)[0];
  assert.ok(launch);
  assert.equal(launch.includes("--from"), false);
  assert.equal(argValue(launch, "--worktree"), `path:${t.botDirs["主"]}`);
  assert.equal(argValue(renames(calls)[0], "--name"), "[入口] 主");
  assert.equal(t.outbox()[0].status, "sent");
  assert.equal(t.outbox()[0].from, "app:a2orca");
  assert.equal(t.config().entryChats["主"], "chat-session");
});

test("retry：旧 outbox 条目（含 orchestration 时代格式）都走新通道，from 归一化到标题", () => {
  const t = setup();
  const outboxMod = require("../bridge/lib/outbox");

  const legacyCases = [
    { subject: "旧-a2orca", from: "a2orca", expectedFrom: "app:a2orca" },
    { subject: "旧-app", from: "app:a2orca", expectedFrom: "app:a2orca" },
    { subject: "旧-空", from: "", expectedFrom: "app:a2orca" },
    { subject: "旧-扩展", from: "ext:orca-select", expectedFrom: "ext:orca-select" },
    {
      subject: "旧-session句柄",
      from: "orca_session_id:74802563-8c24-4339-837e-57806c2f4eb0",
      expectedFrom: "app:a2orca",
    },
  ];
  for (const item of legacyCases) {
    const entry = outboxMod.createEntry(t.outboxDir, {
      bot: "主",
      subject: item.subject,
      body: "正文",
      from: item.from,
      chatMode: "new",
      chatId: null,
    });
    outboxMod.updateEntry(t.outboxDir, entry.id, { status: "failed", error: "temporary", attempts: 1 });
  }

  const retryNormal = t.run(["retry"], { A2ORCA_STUB_CHAT_ID: "chat-legacy-retry" });
  assert.equal(retryNormal.status, 0, retryNormal.stderr);

  const calls = t.calls();
  assert.equal(legacyOrchestrationCalls(calls).length, 0);
  const allLaunches = launches(calls);
  assert.equal(allLaunches.length, legacyCases.length);
  const allRenames = renames(calls);
  assert.equal(allRenames.length, legacyCases.length);

  for (const item of legacyCases) {
    const launch = allLaunches.find((c) => promptOf(c).includes(`Subject: ${item.subject}\n`));
    assert.ok(launch, `missing launch for ${item.subject}`);
    assert.ok(promptOf(launch).startsWith(`${HEADER}\nSubject: ${item.subject}\n\n正文`));
    assert.equal(argValue(launch, "--worktree"), `path:${t.botDirs["主"]}`);
    const rename = allRenames.find((c) => argValue(c, "--name") === `${item.expectedFrom}: ${item.subject}`);
    assert.ok(rename, `missing rename for ${item.subject} from ${item.from}`);
  }

  // 旧 outbox entry 模式（entryChats 为空）重发时也是 launch 新入口会话并记住。
  const t2 = setup();
  const legacyEntry = outboxMod.createEntry(t2.outboxDir, {
    bot: "主",
    subject: "[入口] 旧入口",
    body: "旧正文",
    from: "app:a2orca",
    chatMode: "entry",
    chatId: null,
  });
  outboxMod.updateEntry(t2.outboxDir, legacyEntry.id, { status: "failed", error: "timeout", attempts: 1 });
  const rr = t2.run(["retry"], { A2ORCA_STUB_CHAT_ID: "chat-legacy-entry" });
  assert.equal(rr.status, 0, rr.stderr);
  const calls2 = t2.calls();
  assert.equal(legacyOrchestrationCalls(calls2).length, 0);
  assert.equal(launches(calls2).length, 1);
  assert.equal(argValue(renames(calls2)[0], "--name"), "[入口] 主");
  assert.equal(t2.config().entryChats["主"], "chat-legacy-entry");
  assert.equal(t2.outbox()[0].status, "sent");
});

test("send：第一次在 bot 主目录 launch，成功后记住入口会话并改名 [入口] bot", () => {
  const t = setup();
  const r = t.run(["send", "--text", "hello", "--title", "标题"], { A2ORCA_STUB_CHAT_ID: "chat-fixed-1" });
  assert.equal(r.status, 0, r.stderr);
  assert.equal(r.stdout, "");

  const calls = t.calls();
  const launch = launches(calls)[0];
  assert.equal(argValue(launch, "--worktree"), `path:${t.botDirs["主"]}`);
  assert.equal(argValue(launch, "--agent"), "pi");
  assert.equal(argValue(launch, "--surface"), "chat");
  assert.equal(argValue(launch, "--environment"), "local");
  assert.ok(promptOf(launch).startsWith(`${HEADER}\nSubject: [入口] 标题\n\n`));
  assert.equal(launch.includes("--from"), false);

  const rename = renames(calls)[0];
  assert.equal(argValue(rename, "--session"), "chat-fixed-1");
  assert.equal(argValue(rename, "--name"), "[入口] 主");
  assert.equal(argValue(rename, "--environment"), "local");

  assert.equal(t.config().entryChats["主"], "chat-fixed-1");

  const [entry] = t.outbox();
  assert.equal(entry.status, "sent");
  assert.equal(entry.chatId, "chat-fixed-1");
  assert.equal(entry.subject, "[入口] 标题");
  assert.ok(entry.body.includes("来源：标题"));
  assert.equal(entry.body.includes(HEADER), false);
  assert.equal(entry.messageId, null);
});

test("send：第二次直接用固定入口会话（agent send），不再 launch、不再改名", () => {
  const t = setup();
  t.run(["send", "--text", "first"], { A2ORCA_STUB_CHAT_ID: "chat-fixed-1" });
  const r = t.run(["send", "--text", "second"], { A2ORCA_STUB_CHAT_ID: "chat-should-not-be-used" });
  assert.equal(r.status, 0, r.stderr);

  const calls = t.calls();
  assert.equal(launches(calls).length, 1);
  const sends = agentSends(calls);
  assert.equal(sends.length, 1);
  assert.equal(argValue(sends[0], "--id"), "chat-fixed-1");
  assert.ok(promptOf(sends[0]).startsWith(`${HEADER}\nSubject: [入口] 选中内容 6 字\n\n`));
  assert.equal(renames(calls).length, 1);
  assert.equal(t.config().entryChats["主"], "chat-fixed-1");
});

test("send --dry-run：已有入口会话时 argv 就是 agent send 的固定 id", () => {
  const t = setup();
  t.run(["send", "--text", "first"], { A2ORCA_STUB_CHAT_ID: "chat-fixed-9" });
  const r = t.run(["send", "--dry-run", "--text", "x"]);
  assert.equal(r.status, 0, r.stderr);
  const out = JSON.parse(r.stdout);
  assert.equal(out.argv[0], "agent");
  assert.equal(out.argv[1], "send");
  assert.equal(argValue(out.argv, "--id"), "chat-fixed-9");
  assert.equal(argValue(out.argv, "--environment"), "local");
  assert.equal(out.argv.includes("--from"), false);
});

test("send：正文带上 url / 来源 App / 文件，instruction 用默认话术；outbox 保持原正文格式", () => {
  const t = setup();
  const r = t.run([
    "send",
    "--text",
    "一\n二",
    "--title",
    "P",
    "--url",
    "https://e.test/p",
    "--source-app",
    "Chrome",
    "--file",
    "/tmp/a.txt",
  ]);
  assert.equal(r.status, 0, r.stderr);
  const [entry] = t.outbox();
  const expected = [
    "来源：P",
    "URL：https://e.test/p",
    "来源 App：Chrome",
    "",
    "选中内容：",
    "> 一",
    "> 二",
    "",
    "文件：",
    "- /tmp/a.txt",
    "",
    "指令：请按上下文处理，必要时先问我。",
  ].join("\n");
  assert.equal(entry.body, expected);
  const launch = launches(t.calls())[0];
  assert.ok(promptOf(launch).endsWith(`\n\n${expected}`));
});

test("send：--body-file / stdin 与 --text-file - 都能读正文", () => {
  const t = setup();
  const r = t.run(["send", "--text-file", "-"], {}, "stdin 里的话");
  assert.equal(r.status, 0, r.stderr);
  const [entry] = t.outbox();
  assert.ok(entry.body.includes("> stdin 里的话"));
  assert.ok(promptOf(launches(t.calls())[0]).includes("> stdin 里的话"));
});

test("send：--bot 指定的 bot 用它自己的主目录 launch，并按它记住入口", () => {
  const t = setup();
  t.run(["send", "--text", "x", "--bot", "Eggbot"], { A2ORCA_STUB_CHAT_ID: "chat-egg" });
  const calls = t.calls();
  const launch = launches(calls)[0];
  assert.equal(argValue(launch, "--worktree"), `path:${t.botDirs.Eggbot}`);
  assert.equal(argValue(renames(calls)[0], "--name"), "[入口] Eggbot");
  assert.equal(t.config().entryChats["Eggbot"], "chat-egg");
});

test("send：--bot 指向不存在的 bot 时回退解析出的默认 Bot 并留痕，不报错", () => {
  const t = setup();
  const dry = t.run(["send", "--dry-run", "--bot", "不存在的bot", "--text", "x"]);
  assert.equal(dry.status, 0, dry.stderr);
  const dryJson = JSON.parse(dry.stdout);
  assert.equal(dryJson.bot, "主");
  assert.deepEqual(dryJson.botFallback, {
    requested: "不存在的bot",
    resolved: "主",
    reason: "unknown_bot_fallback",
  });
  assert.equal(argValue(dryJson.argv, "--worktree"), `path:${t.botDirs["主"]}`);
  assert.deepEqual(t.calls(), []);

  const real = t.run(["send", "--bot", "不存在的bot", "--text", "x"]);
  assert.equal(real.status, 0, real.stderr);
  const launch = launches(t.calls())[0];
  assert.equal(argValue(launch, "--worktree"), `path:${t.botDirs["主"]}`);
  const [entry] = t.outbox();
  assert.equal(entry.status, "sent");
  assert.equal(entry.bot, "主");
  assert.equal(entry.requestedBot, "不存在的bot");
  assert.deepEqual(entry.botFallback, {
    requested: "不存在的bot",
    resolved: "主",
    reason: "unknown_bot_fallback",
  });
});

test("send：--source-app 允许空值，正文不写来源 App 行", () => {
  const t = setup();
  const r = t.run(["send", "--dry-run", "--text", "x", "--source-app", ""]);
  assert.equal(r.status, 0, r.stderr);
  const out = JSON.parse(r.stdout);
  assert.ok(out.body.includes("来源：剪贴板/服务"));
  assert.equal(out.body.includes("来源 App："), false);
});

test("send：空输入不发送，stderr 提示并退出 3，不写 outbox", () => {
  const t = setup();
  const r = t.run(["send"], {}, "");
  assert.equal(r.status, 3);
  assert.equal(r.stderr, "没有可发的内容\n");
  assert.equal(r.stdout, "");
  assert.deepEqual(t.outbox(), []);
  assert.deepEqual(t.calls(), []);
});

test("send：明确失败（有结构化 error.code）重试一次，仍失败则 exit 2、标记 failed、弹通知", () => {
  const t = setup();
  const r = t.run(["send", "--text", "x"], {
    A2ORCA_STUB_FAIL: "agent launch",
    A2ORCA_STUB_FAIL_JSON: JSON.stringify({
      ok: false,
      error: { code: "invalid_argument", message: "stub failure: agent launch" },
    }),
  });
  assert.equal(r.status, 2);
  assert.match(r.stderr, /没送出去/);

  const calls = t.calls();
  assert.equal(legacyOrchestrationCalls(calls).length, 0);
  assert.equal(launches(calls).length, 2);

  const [entry] = t.outbox();
  assert.equal(entry.status, "failed");
  assert.match(entry.error, /stub failure/);
  assert.equal(entry.attempts, 2);

  const notes = t.notifications();
  assert.equal(notes.length, 1);
  assert.match(notes[0], /display notification/);
  assert.match(notes[0], /Orca 没送出去/);
});

test("retry：把 failed 条目重发成功并标 sent", () => {
  const t = setup();
  t.run(["send", "--text", "x"], { A2ORCA_STUB_FAIL: "agent launch" });
  assert.equal(t.outbox()[0].status, "failed");

  const q = t.run(["queue"]);
  assert.equal(q.status, 0);
  assert.match(q.stdout, /failed/);

  const r = t.run(["retry"]);
  assert.equal(r.status, 0, r.stderr);
  assert.equal(t.outbox()[0].status, "sent");
});

test("retry：还失败时保持 failed 并 exit 2", () => {
  const t = setup();
  t.run(["send", "--text", "x"], { A2ORCA_STUB_FAIL: "agent launch" });
  const r = t.run(["retry"], { A2ORCA_STUB_FAIL: "agent launch" });
  assert.equal(r.status, 2);
  assert.equal(t.outbox()[0].status, "failed");
});

test("send：入口会话已失效（invalid_argument + chat was closed）时 fallback 用 launch 建新入口并更新配置", () => {
  const t = setup();
  t.run(["send", "--text", "first"], { A2ORCA_STUB_CHAT_ID: "chat-dead" });
  const r = t.run(["send", "--text", "second"], {
    A2ORCA_STUB_FAIL: "chat-dead",
    A2ORCA_STUB_FAIL_JSON: JSON.stringify({
      ok: false,
      error: { code: "invalid_argument", message: "chat was closed" },
    }),
    A2ORCA_STUB_CHAT_ID: "chat-alive",
  });
  assert.equal(r.status, 0, r.stderr);

  const calls = t.calls();
  assert.equal(legacyOrchestrationCalls(calls).length, 0);
  assert.equal(launches(calls).length, 2);
  const sends = agentSends(calls);
  assert.equal(sends.length, 1);
  assert.equal(argValue(sends[0], "--id"), "chat-dead");
  const lastLaunch = launches(calls)[launches(calls).length - 1];
  assert.equal(argValue(lastLaunch, "--worktree"), `path:${t.botDirs["主"]}`);
  assert.ok(promptOf(lastLaunch).includes("> second"));

  const allRenames = renames(calls);
  assert.equal(allRenames.length, 2);
  assert.equal(argValue(allRenames[1], "--session"), "chat-alive");
  assert.equal(argValue(allRenames[1], "--name"), "[入口] 主");
  assert.equal(t.config().entryChats["主"], "chat-alive");
  const sent = t.outbox().filter((e) => e.status === "sent");
  assert.equal(sent.length, 2);
  assert.equal(sent.find((e) => e.subject.includes("选中内容 6 字")).chatId, "chat-alive");
});

test("send：瞬时失败（busy）不抛弃入口会话，重试仍用原 chatId 且不新建", () => {
  const t = setup();
  t.run(["send", "--text", "first"], { A2ORCA_STUB_CHAT_ID: "chat-fixed" });
  const r = t.run(["send", "--text", "second"], {
    A2ORCA_STUB_FAIL_ONCE: "chat-fixed",
    A2ORCA_STUB_FAIL_JSON: JSON.stringify({
      ok: false,
      error: { code: "runtime_busy", message: "temporary runtime busy" },
    }),
    A2ORCA_STUB_COUNTER: path.join(t.root, "fail-once.count"),
  });
  assert.equal(r.status, 0, r.stderr);

  const calls = t.calls();
  assert.equal(launches(calls).length, 1);
  const sends = agentSends(calls);
  assert.equal(sends.length, 2);
  assert.equal(argValue(sends[0], "--id"), "chat-fixed");
  assert.equal(argValue(sends[1], "--id"), "chat-fixed");
  assert.equal(t.config().entryChats["主"], "chat-fixed");
  assert.equal(renames(calls).length, 1);
  assert.equal(t.outbox().filter((e) => e.status === "sent").length, 2);
});

test("retry：用配置里最新的 entryChats（agent send），不用条目里的旧 chatId", () => {
  const t = setup();
  t.run(["send", "--text", "queued", "--title", "T"], { A2ORCA_STUB_FAIL: "agent launch" });
  const [failed] = t.outbox();
  assert.equal(failed.status, "failed");
  assert.equal(failed.chatId, null);

  // 同期另一条发送已经把入口会话建立起来
  t.run(["send", "--text", "establish"], { A2ORCA_STUB_CHAT_ID: "chat-established" });
  assert.equal(t.config().entryChats["主"], "chat-established");

  const r = t.run(["retry"]);
  assert.equal(r.status, 0, r.stderr);

  const sends = agentSends(t.calls());
  assert.equal(sends.length, 1);
  assert.equal(argValue(sends[sends.length - 1], "--id"), "chat-established");
  assert.equal(t.config().entryChats["主"], "chat-established");
  const retried = t.outbox().find((e) => e.subject === "[入口] T");
  assert.equal(retried.status, "sent");
  assert.equal(retried.chatId, "chat-established");
});

test("send：旗标值可以以 -- 开头（--总结 / ---divider / --notes.txt）", () => {
  const t = setup();
  const a = t.run(["send", "--dry-run", "--text", "hello", "--instruction", "--总结"]);
  assert.equal(a.status, 0, a.stderr);
  const aOut = JSON.parse(a.stdout);
  assert.ok(aOut.body.endsWith("指令：--总结"));
  assert.ok(promptOf(aOut.argv).endsWith("指令：--总结"));

  const b = t.run(["send", "--dry-run", "--text", "---divider"]);
  assert.equal(b.status, 0, b.stderr);
  assert.ok(JSON.parse(b.stdout).body.includes("> ---divider"));

  const c = t.run(["send", "--dry-run", "--file", "--notes.txt"]);
  assert.equal(c.status, 0, c.stderr);
  assert.ok(JSON.parse(c.stdout).body.includes(`- ${path.resolve("--notes.txt")}`));
});

test("send：旗标集合外的一律当值，`--` 之后不再解析旗标", () => {
  const t = setup();
  const bare = t.run(["send", "--dry-run", "裸正文"]);
  assert.equal(bare.status, 0, bare.stderr);
  assert.ok(JSON.parse(bare.stdout).body.includes("> 裸正文"));

  const tail = t.run(["send", "--dry-run", "--", "---divider"]);
  assert.equal(tail.status, 0, tail.stderr);
  assert.ok(JSON.parse(tail.stdout).body.includes("> ---divider"));

  const mixed = t.run(["send", "--text", "上面", "--", "--dry-run"]);
  assert.equal(mixed.status, 0, mixed.stderr);
  assert.ok(t.outbox()[0].body.includes("> 上面\n> --dry-run"));

  const viaFile = t.run(
    ["send", "--dry-run", "--text-file", "-", "--", "尾部"],
    {},
    "文件里的正文"
  );
  assert.equal(viaFile.status, 0, viaFile.stderr);
  assert.ok(JSON.parse(viaFile.stdout).body.includes("> 文件里的正文\n> 尾部"));
});

test("找不到 orca 时也先落一条 failed，不再谎报空队列", () => {
  const t = setup();
  const r = t.run(["send", "--text", "important draft"], { ORCA_CLI_COMMAND: "/nonexistent/orca" });
  assert.equal(r.status, 2);
  assert.match(r.stderr, /已入队/);

  const entries = t.outbox();
  assert.equal(entries.length, 1);
  assert.equal(entries[0].status, "failed");
  assert.match(entries[0].error, /orca/);
  assert.ok(entries[0].body.includes("important draft"));

  const q = t.run(["queue"]);
  assert.equal(q.status, 0);
  assert.match(q.stdout, /failed/);
});

test("target：无参打印当前目标，有参写入配置", () => {
  const t = setup();
  const before = t.run(["target"]);
  assert.equal(before.status, 0);
  assert.match(before.stdout, /目标 bot：主/);

  const set = t.run(["target", "Eggbot"]);
  assert.equal(set.status, 0, set.stderr);
  assert.equal(t.config().targetBot, "Eggbot");

  const after = t.run(["target"]);
  assert.match(after.stdout, /目标 bot：Eggbot/);
});

test("target：写入后 send 默认发给新的目标 bot", () => {
  const t = setup();
  t.run(["target", "Eggbot"]);
  t.run(["send", "--text", "x"], { A2ORCA_STUB_CHAT_ID: "chat-egg-target" });
  const launch = launches(t.calls())[0];
  assert.equal(argValue(launch, "--worktree"), `path:${t.botDirs.Eggbot}`);
  assert.equal(t.config().entryChats["Eggbot"], "chat-egg-target");
});

test("queue：空队列说清楚，不报错", () => {
  const t = setup();
  const r = t.run(["queue"]);
  assert.equal(r.status, 0);
  assert.match(r.stdout, /队列为空/);
});

test("ping：打印 orca 路径与可达性", () => {
  const t = setup();
  const r = t.run(["ping"]);
  assert.equal(r.status, 0, r.stderr);
  assert.ok(r.stdout.includes(t.orca));
  assert.match(r.stdout, /可达：是/);
});

test("ping：orca 跑不通时 exit 1 并说不可达", () => {
  const t = setup();
  const r = t.run(["ping"], { A2ORCA_STUB_FAIL: "status" });
  assert.equal(r.status, 1);
  assert.match(r.stdout, /可达：否/);
});

test("找不到 orca 时 exit 2 并给出可读错误", () => {
  const t = setup();
  const r = t.run(["send", "--text", "x"], { ORCA_CLI_COMMAND: "/nonexistent/orca" });
  assert.equal(r.status, 2);
  assert.match(r.stderr, /orca/);
});

test("未知子命令 / 缺参数 exit 1 并打印用法", () => {
  const t = setup();
  const bad = t.run(["nope"]);
  assert.equal(bad.status, 1);
  assert.match(bad.stderr, /用法/);

  const noValue = t.run(["send", "--text"]);
  assert.equal(noValue.status, 1);
  assert.match(noValue.stderr, /--text/);
});

test("send：launch 结果未知但带 operationId 时用 --retry-launch 原样重放，不再 fresh launch", () => {
  const t = setup();
  const r = t.run(["send", "--new-chat", "--text", "x", "--instruction", "任务"], {
    A2ORCA_STUB_FAIL_ONCE: "agent launch",
    A2ORCA_STUB_COUNTER: path.join(t.root, "launch-unknown.count"),
    A2ORCA_STUB_FAIL_JSON: JSON.stringify({
      ok: false,
      error: {
        code: "agent_session_operation_unknown",
        message: "launch unknown",
        data: { operationId: "op-1", recoveryCommand: "orca agent launch --retry-launch op-1" },
      },
    }),
    A2ORCA_STUB_CHAT_ID: "chat-replay",
  });
  assert.equal(r.status, 0, r.stderr);

  const calls = t.calls();
  const allLaunches = launches(calls);
  assert.equal(allLaunches.length, 2);
  assert.equal(allLaunches[0].includes("--retry-launch"), false);
  assert.equal(argValue(allLaunches[1], "--retry-launch"), "op-1");
  assert.equal(allLaunches[1].length, allLaunches[0].length + 2);
  assert.deepEqual(allLaunches[1].slice(0, allLaunches[0].length), allLaunches[0]);
  assert.equal(agentSends(calls).length, 0);

  const [entry] = t.outbox();
  assert.equal(entry.status, "sent");
  assert.equal(entry.chatId, "chat-replay");
  assert.equal(entry.attempts, 2);
});

test("send：agent send 结果未知但带 orchestrationRequestId 时用 --retry-request 原样重放", () => {
  const t = setup();
  t.run(["send", "--text", "first"], { A2ORCA_STUB_CHAT_ID: "chat-replay-req" });
  const r = t.run(["send", "--text", "second"], {
    A2ORCA_STUB_FAIL_ONCE: "chat-replay-req",
    A2ORCA_STUB_COUNTER: path.join(t.root, "req-unknown.count"),
    A2ORCA_STUB_FAIL_JSON: JSON.stringify({
      ok: false,
      error: {
        code: "operation_unknown",
        message: "send unknown",
        data: { orchestrationRequestId: "req-1" },
      },
    }),
  });
  assert.equal(r.status, 0, r.stderr);

  const calls = t.calls();
  assert.equal(launches(calls).length, 1);
  const allSends = agentSends(calls);
  assert.equal(allSends.length, 2);
  assert.equal(allSends[0].includes("--retry-request"), false);
  assert.equal(argValue(allSends[1], "--retry-request"), "req-1");
  assert.equal(argValue(allSends[1], "--id"), "chat-replay-req");
  assert.equal(allSends[1].length, allSends[0].length + 2);
  assert.deepEqual(allSends[1].slice(0, allSends[0].length), allSends[0]);

  const sent = t.outbox().filter((e) => e.status === "sent");
  assert.equal(sent.length, 2);
  const second = sent.find((e) => e.body.includes("> second"));
  assert.equal(second.chatId, "chat-replay-req");
  assert.equal(second.attempts, 2);
});

test("send：launch 结果未知且无 operationId 时不自动重试，只调用一次并写 outbox failed", () => {
  const t = setup();
  const r = t.run(["send", "--text", "x"], {
    A2ORCA_STUB_FAIL: "agent launch",
    A2ORCA_STUB_FAIL_JSON: JSON.stringify({
      ok: false,
      error: { code: "agent_session_operation_unknown", message: "launch unknown" },
    }),
  });
  assert.equal(r.status, 2);
  assert.match(r.stderr, /结果未知，未自动重试，请先核对会话/);
  assert.equal(launches(t.calls()).length, 1);
  assert.equal(t.calls().length, 1);

  const [entry] = t.outbox();
  assert.equal(entry.status, "failed");
  assert.equal(entry.attempts, 1);
  assert.match(entry.error, /结果未知，未自动重试，请先核对会话/);
});

test("send：agent send 结果未知且无 orchestrationRequestId 时不 fresh 重试也不换会话", () => {
  const t = setup();
  t.run(["send", "--text", "first"], { A2ORCA_STUB_CHAT_ID: "chat-unknown-send" });
  const r = t.run(["send", "--text", "second"], {
    A2ORCA_STUB_FAIL: "chat-unknown-send",
    A2ORCA_STUB_FAIL_JSON: JSON.stringify({
      ok: false,
      error: { code: "runtime_timeout", message: "runtime timeout" },
    }),
  });
  assert.equal(r.status, 2);
  assert.match(r.stderr, /结果未知，未自动重试，请先核对会话/);

  const calls = t.calls();
  assert.equal(launches(calls).length, 1);
  assert.equal(agentSends(calls).length, 1);
  assert.equal(argValue(agentSends(calls)[0], "--id"), "chat-unknown-send");
  assert.equal(agentSends(calls)[0].includes("--retry-request"), false);

  const failed = t.outbox().find((e) => e.body.includes("> second"));
  assert.equal(failed.status, "failed");
  assert.equal(failed.attempts, 1);
  assert.match(failed.error, /结果未知，未自动重试，请先核对会话/);
});

test("send：无 JSON 的失败（stderr）不自动重试，outbox failed 说明结果未知", () => {
  const t = setup();
  const r = t.run(["send", "--text", "x"], { A2ORCA_STUB_FAIL: "agent launch" });
  assert.equal(r.status, 2);
  assert.equal(launches(t.calls()).length, 1);
  const [entry] = t.outbox();
  assert.equal(entry.status, "failed");
  assert.equal(entry.attempts, 1);
  assert.match(entry.error, /结果未知，未自动重试，请先核对会话/);
});

test("send：spawn 超时（orca 跑不起来）只调用一次，outbox failed 且说明结果未知", () => {
  const t = setup();
  const { performSend } = require("../bridge/lib/send");
  const env = { ...t.env, A2ORCA_STUB_SLEEP_MS: "800" };
  const res = performSend({
    bot: "主",
    mode: "new",
    subject: "超时任务",
    body: "正文",
    notify: false,
    env,
    timeoutMs: 120,
  });
  assert.equal(res.ok, false);
  assert.equal(res.attempts, 1);
  assert.match(res.error, /结果未知，未自动重试，请先核对会话/);
  assert.equal(launches(t.calls()).length, 1);
  const [entry] = t.outbox();
  assert.equal(entry.status, "failed");
  assert.equal(entry.attempts, 1);
  assert.match(entry.error, /结果未知，未自动重试，请先核对会话/);
});

test("send：--surface chat 回退 terminal 时 nonRetryable，只 launch 一次且 outbox failed", () => {
  const t = setup();
  const r = t.run(["send", "--new-chat", "--text", "x"], {
    A2ORCA_STUB_LAUNCH_KIND: "terminal",
    A2ORCA_STUB_WORKTREE_ID: "wt-term-1",
  });
  assert.equal(r.status, 2);
  assert.match(r.stderr, /未记为已派活/);

  const calls = t.calls();
  assert.equal(launches(calls).length, 1);
  assert.equal(agentSends(calls).length, 0);
  assert.equal(renames(calls).length, 0);
  assert.equal(legacyOrchestrationCalls(calls).length, 0);

  const [entry] = t.outbox();
  assert.equal(entry.status, "failed");
  assert.equal(entry.attempts, 1);
  assert.match(entry.error, /outcome\.kind=terminal/);
  assert.match(entry.error, /worktreeId=wt-term-1/);
  assert.match(entry.error, /handle=pane-1/);
  assert.match(entry.error, /未记为已派活/);
  assert.match(entry.error, /请在 Orca 里确认是否开了终端会话/);
  assert.deepEqual(t.config().entryChats, {});
});

test("send：真实 CLI 的 agent_unknown 也按入口失效 fallback launch", () => {
  const t = setup();
  t.run(["send", "--text", "first"], { A2ORCA_STUB_CHAT_ID: "chat-gone-real" });
  const r = t.run(["send", "--text", "second"], {
    A2ORCA_STUB_FAIL: "chat-gone-real",
    A2ORCA_STUB_FAIL_JSON: JSON.stringify({
      ok: false,
      error: { code: "agent_unknown", message: "No agent on this Orca" },
    }),
    A2ORCA_STUB_CHAT_ID: "chat-new-real",
  });
  assert.equal(r.status, 0, r.stderr);

  const calls = t.calls();
  assert.equal(launches(calls).length, 2);
  const sends = agentSends(calls);
  assert.equal(sends.length, 1);
  assert.equal(argValue(sends[0], "--id"), "chat-gone-real");
  assert.equal(t.config().entryChats["主"], "chat-new-real");
  const second = t.outbox().find((e) => e.body.includes("> second"));
  assert.equal(second.status, "sent");
  assert.equal(second.chatId, "chat-new-real");
});

test("send：stale fallback 的 launch 返回 replay id 时再用 --retry-launch 重放", () => {
  const t = setup();
  t.run(["send", "--text", "first"], { A2ORCA_STUB_CHAT_ID: "chat-stale-fb" });
  const r = t.run(["send", "--text", "second"], {
    ...scriptEnv(t, "stale-launch-replay", [
      {
        ok: false,
        error: { code: "agent_unknown", message: "No agent on this Orca" },
      },
      {
        ok: false,
        error: {
          code: "agent_session_operation_unknown",
          message: "launch unknown",
          data: { operationId: "op-launch-1" },
        },
      },
    ]),
    A2ORCA_STUB_CHAT_ID: "chat-fb-replayed",
  });
  assert.equal(r.status, 0, r.stderr);

  const calls = t.calls();
  const allLaunches = launches(calls);
  assert.equal(allLaunches.length, 3);
  assert.equal(agentSends(calls).length, 1);
  assert.equal(allLaunches[1].includes("--retry-launch"), false);
  assert.equal(argValue(allLaunches[2], "--retry-launch"), "op-launch-1");
  assert.deepEqual(allLaunches[2].slice(0, allLaunches[1].length), allLaunches[1]);

  const second = t.outbox().find((e) => e.body.includes("> second"));
  assert.equal(second.status, "sent");
  assert.equal(second.chatId, "chat-fb-replayed");
  assert.equal(second.attempts, 3);
  assert.equal(t.config().entryChats["主"], "chat-fb-replayed");
});

test("send：明确失败后重试的 sendOnce 遇到 replay id 也重放 --retry-request", () => {
  const t = setup();
  t.run(["send", "--text", "first"], { A2ORCA_STUB_CHAT_ID: "chat-hop-2" });
  const r = t.run(["send", "--text", "second"], {
    ...scriptEnv(t, "send-retry-replay", [
      { ok: false, error: { code: "runtime_busy", message: "busy" } },
      {
        ok: false,
        error: {
          code: "operation_unknown",
          message: "send unknown",
          data: { orchestrationRequestId: "req-hop-2" },
        },
      },
    ]),
  });
  assert.equal(r.status, 0, r.stderr);

  const sends = agentSends(t.calls());
  assert.equal(sends.length, 3);
  assert.equal(sends[0].includes("--retry-request"), false);
  assert.equal(sends[1].includes("--retry-request"), false);
  assert.equal(argValue(sends[2], "--retry-request"), "req-hop-2");
  assert.equal(argValue(sends[2], "--id"), "chat-hop-2");
  assert.equal(argValue(sends[2], "--text"), argValue(sends[0], "--text"));
  const second = t.outbox().find((e) => e.body.includes("> second"));
  assert.equal(second.status, "sent");
  assert.equal(second.attempts, 3);
});

test("send：明确失败后重试的 launch 遇到 replay id 也重放 --retry-launch", () => {
  const t = setup();
  const r = t.run(["send", "--new-chat", "--text", "x", "--instruction", "任务"], {
    ...scriptEnv(t, "launch-retry-replay", [
      { ok: false, error: { code: "invalid_argument", message: "bad launch" } },
      {
        ok: false,
        error: {
          code: "agent_session_operation_unknown",
          message: "launch unknown",
          data: { operationId: "op-fresh-2" },
        },
      },
    ]),
    A2ORCA_STUB_CHAT_ID: "chat-fresh-replayed",
  });
  assert.equal(r.status, 0, r.stderr);
  const allLaunches = launches(t.calls());
  assert.equal(allLaunches.length, 3);
  assert.equal(allLaunches[1].includes("--retry-launch"), false);
  assert.equal(argValue(allLaunches[2], "--retry-launch"), "op-fresh-2");
  assert.deepEqual(allLaunches[2].slice(0, allLaunches[1].length), allLaunches[1]);
  const [entry] = t.outbox();
  assert.equal(entry.status, "sent");
  assert.equal(entry.chatId, "chat-fresh-replayed");
  assert.equal(entry.attempts, 3);
});

test("send：agent send replay id 接受宿主真实键 requestId / request_id", () => {
  for (const [key, id] of [
    ["requestId", "req-host-1"],
    ["request_id", "req-host-2"],
  ]) {
    const t = setup();
    t.run(["send", "--text", "first"], { A2ORCA_STUB_CHAT_ID: "chat-key" });
    const r = t.run(["send", "--text", "second"], {
      ...scriptEnv(t, `req-key-${key}`, [
        { ok: false, error: { code: "operation_unknown", data: { [key]: id } } },
      ]),
    });
    assert.equal(r.status, 0, `${key}: ${r.stderr}`);
    const sends = agentSends(t.calls());
    assert.equal(sends.length, 2);
    assert.equal(argValue(sends[1], "--retry-request"), id, key);
  }
});

test("send：已按原 ID 重放一次仍失败时，错误文案改为已重放仍未确认", () => {
  const t = setup();
  const r = t.run(["send", "--text", "x"], {
    ...scriptEnv(t, "replay-then-fail", [
      {
        ok: false,
        error: {
          code: "agent_session_operation_unknown",
          message: "launch unknown",
          data: { operationId: "op-fail-1" },
        },
      },
      { ok: false, error: { code: "runtime_timeout", message: "replay timeout" } },
    ]),
  });
  assert.equal(r.status, 2);
  const calls = t.calls();
  assert.equal(launches(calls).length, 2);
  assert.equal(argValue(launches(calls)[1], "--retry-launch"), "op-fail-1");
  const [entry] = t.outbox();
  assert.equal(entry.status, "failed");
  assert.equal(entry.attempts, 2);
  assert.match(entry.error, /已按原 ID 重放仍未确认，请先核对会话/);
  assert.equal(entry.error.includes("未自动重试"), false);
  assert.match(r.stderr, /已按原 ID 重放仍未确认/);
});

test("send：入口 send 已重放后明确 stale 时 fallback launch", () => {
  const t = setup();
  t.run(["send", "--text", "first"], { A2ORCA_STUB_CHAT_ID: "chat-replay-stale" });
  const r = t.run(["send", "--text", "second"], {
    ...scriptEnv(t, "replay-then-stale", [
      {
        ok: false,
        error: {
          code: "operation_unknown",
          data: { orchestrationRequestId: "req-stale-1" },
        },
      },
      {
        ok: false,
        error: { code: "invalid_argument", message: "chat was closed" },
      },
    ]),
    A2ORCA_STUB_CHAT_ID: "chat-after-replay-stale",
  });
  assert.equal(r.status, 0, r.stderr);
  const sends = agentSends(t.calls());
  assert.equal(sends.length, 2);
  assert.equal(argValue(sends[1], "--retry-request"), "req-stale-1");
  const allLaunches = launches(t.calls());
  assert.equal(allLaunches.length, 2);
  assert.equal(allLaunches[1].includes("--retry-launch"), false);
  const second = t.outbox().find((e) => e.body.includes("> second"));
  assert.equal(second.status, "sent");
  assert.equal(second.chatId, "chat-after-replay-stale");
  assert.equal(t.config().entryChats["主"], "chat-after-replay-stale");
});

test("send：整次投递总预算低于 App 45s，预算耗尽后不再起第二次 orca 调用", () => {
  const mod = require("../bridge/lib/send");
  assert.ok(mod.AGENT_TOTAL_BUDGET_MS < 45000);
  assert.ok(mod.AGENT_TOTAL_BUDGET_MS <= 35000);
  assert.ok(mod.RENAME_TIMEOUT_MS <= 8000);
  assert.ok(mod.AGENT_CALL_TIMEOUT_MS <= 30000);

  const t = setup();
  const env = {
    ...t.env,
    A2ORCA_STUB_FAIL: "agent launch",
    A2ORCA_STUB_FAIL_JSON: JSON.stringify({
      ok: false,
      error: { code: "invalid_argument", message: "bad prompt" },
    }),
  };
  const started = Date.now();
  const res = mod.performSend({
    bot: "主",
    mode: "new",
    subject: "预算",
    body: "正文",
    notify: false,
    env,
    timeoutMs: 250,
  });
  const elapsed = Date.now() - started;
  assert.equal(res.ok, false);
  assert.equal(res.attempts, 1);
  assert.match(res.error, /投递总预算已耗尽|结果未知/);
  assert.equal(launches(t.calls()).length, 1);
  assert.ok(elapsed < 1500, `预算耗尽后不应再等/调用，实际 ${elapsed}ms`);
  const [entry] = t.outbox();
  assert.equal(entry.status, "failed");
  assert.equal(entry.attempts, 1);
});

// 并发用例必须真的并行起来：用 spawn（异步）而不是 spawnSync。
function runAsync(t, args, extraEnv = {}) {
  return new Promise((resolve, reject) => {
    const child = spawn(CLI, args, {
      env: { ...t.env, ...extraEnv },
      stdio: ["ignore", "pipe", "pipe"],
    });
    let stdout = "";
    let stderr = "";
    child.stdout.setEncoding("utf8").on("data", (d) => (stdout += d));
    child.stderr.setEncoding("utf8").on("data", (d) => (stderr += d));
    child.on("error", reject);
    child.on("close", (status) => resolve({ status, stdout, stderr }));
  });
}

test("并发：3 个进程同时首次发给同一 bot，只 launch 一个入口会话", async () => {
  const t = setup();
  const env = { A2ORCA_STUB_CHAT_ID: "chat-single" };
  const results = await Promise.all(Array.from({ length: 3 }, () => runAsync(t, ["send", "--text", "x"], env)));
  for (const r of results) assert.equal(r.status, 0, r.stderr);

  const calls = t.calls();
  assert.equal(legacyOrchestrationCalls(calls).length, 0);
  assert.equal(launches(calls).length, 1);
  assert.equal(agentSends(calls).length, 2);
  assert.equal(renames(calls).length, 1);
  assert.equal(t.config().entryChats["主"], "chat-single");
  assert.equal(t.outbox().filter((e) => e.status === "sent").length, 3);
});

test("并发：3 个进程同时发给不同 bot，config 不丢任何一条", async () => {
  const t = setup();
  const bots = ["BotA", "BotB", "BotC"];
  const results = await Promise.all(
    bots.map((bot) =>
      runAsync(t, ["send", "--text", "x", "--bot", bot], { A2ORCA_STUB_CHAT_ID: `chat-${bot}` })
    )
  );
  for (const r of results) assert.equal(r.status, 0, r.stderr);

  const cfg = t.config();
  for (const bot of bots) assert.equal(cfg.entryChats[bot], `chat-${bot}`, `丢了 ${bot}`);
  assert.equal(t.outbox().filter((e) => e.status === "sent").length, 3);
});


test("send --appshot-context：sidecar 元数据进正文；outbox 存完整 body，重发不依赖 sidecar；坏文件优雅忽略", () => {
  const t = setup();
  const shotDir = path.join(t.root, "shots-ax");
  fs.mkdirSync(shotDir, { recursive: true });
  const shot = path.join(shotDir, "appshot-ax.png");
  fs.writeFileSync(shot, "AX-SHOT-BYTES");
  const sidecar = path.join(t.root, "context.json");
  fs.writeFileSync(
    sidecar,
    JSON.stringify({
      appName: "Google Chrome",
      bundleId: "com.google.Chrome",
      windowTitle: "Q3 财报",
      axStatus: "ok",
      axText: 'Q3 财报\n营收 42%',
      windowTextSource: "ax+ocr",
    })
  );

  const dry = t.run([
    "send",
    "--dry-run",
    "--new-chat",
    "--from",
    "app:a2orca",
    "--source-app",
    "Google Chrome",
    "--title",
    "Q3 财报",
    "--image",
    shot,
    "--appshot-context",
    sidecar,
    "--instruction",
    "看财报",
  ]);
  assert.equal(dry.status, 0, dry.stderr);
  const dryJson = JSON.parse(dry.stdout);
  assert.ok(dryJson.body.includes("已附当前窗口截图（AppShot）："));
  assert.ok(dryJson.body.includes("App：Google Chrome（com.google.Chrome）"));
  assert.ok(dryJson.body.includes("窗口：Q3 财报"));
  assert.ok(dryJson.body.includes("窗口文字（AX + OCR）："));
  assert.ok(dryJson.body.includes("Q3 财报"));
  assert.ok(dryJson.body.includes("营收 42%"));
  assert.equal(dryJson.argv.includes("--appshot-context"), false, "桥内部参数不传给 orca");

  // 写坏 sidecar / 缺失 sidecar：优雅忽略，不影响发送、不写错误元数据
  const badSidecar = path.join(t.root, "bad-context.json");
  fs.writeFileSync(badSidecar, "{not-json");
  for (const file of [badSidecar, path.join(t.root, "missing-context.json")]) {
    const fallback = t.run([
      "send",
      "--dry-run",
      "--source-app",
      "Google Chrome",
      "--image",
      shot,
      "--appshot-context",
      file,
      "--instruction",
      "看图",
    ]);
    assert.equal(fallback.status, 0, fallback.stderr);
    const out = JSON.parse(fallback.stdout);
    assert.ok(out.body.includes("已附当前窗口截图（AppShot）："));
    assert.equal(out.body.includes("窗口文字（AX）"), false);
    assert.equal(out.body.includes("App："), false);
  }

  // 真实发送失败入 outbox：body 已含 AX 文本；删除临时 sidecar 后 retry 仍发完整正文
  const failed = t.run(
    [
      "send",
      "--source-app",
      "Google Chrome",
      "--title",
      "Q3 财报",
      "--image",
      shot,
      "--appshot-context",
      sidecar,
      "--instruction",
      "看财报",
    ],
    { A2ORCA_STUB_FAIL: "agent launch", A2ORCA_STUB_CHAT_ID: "chat-ax" }
  );
  assert.equal(failed.status, 2, failed.stdout);
  const [entry] = t.outbox();
  assert.equal(entry.status, "failed");
  assert.ok(entry.body.includes("窗口文字（AX + OCR）："));
  assert.ok(entry.body.includes("营收 42%"));
  assert.equal(entry.body.includes(HEADER), false);
  fs.rmSync(sidecar);
  assert.equal(fs.existsSync(sidecar), false);

  const retry = t.run(["retry"], { A2ORCA_STUB_CHAT_ID: "chat-ax" });
  assert.equal(retry.status, 0, retry.stderr);
  const [after] = t.outbox();
  assert.equal(after.status, "sent");
  assert.equal(after.body, entry.body);
  const launch = launches(t.calls())[0];
  const prompt = promptOf(launch);
  assert.ok(prompt.includes("App：Google Chrome（com.google.Chrome）"));
  assert.ok(prompt.includes("Q3 财报"));
  assert.equal(prompt.includes(HEADER), true);
});
