"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { spawnSync } = require("node:child_process");

const { writeStubOrca, writeOsascriptStub } = require("./helpers/stub-orca");

const CLI = path.join(__dirname, "..", "bridge", "a2orca");

function setup() {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "a2orca-cli-"));
  const bin = path.join(root, "bin");
  const orca = writeStubOrca(bin);
  writeOsascriptStub(bin);
  const env = {
    ...process.env,
    PATH: `${bin}:${process.env.PATH}`,
    A2ORCA_HOME: path.join(root, "home"),
    ORCA_CLI_COMMAND: orca,
    A2ORCA_ARGV_LOG: path.join(root, "argv.log"),
    A2ORCA_NOTIFY_LOG: path.join(root, "notify.log"),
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
  return { root, env, run, calls, notifications, outbox, config, configPath, outboxDir, orca };
}

function argValue(argv, flag) {
  const i = argv.indexOf(flag);
  return i < 0 ? undefined : argv[i + 1];
}

test("send --dry-run：打印 argv/body/subject，不落盘不发", () => {
  const t = setup();
  const r = t.run(["send", "--dry-run", "--text", "hello", "--title", "标题"]);
  assert.equal(r.status, 0, r.stderr);
  const out = JSON.parse(r.stdout);
  assert.equal(argValue(out.argv, "--chat"), "new");
  assert.equal(argValue(out.argv, "--to"), "bot:主");
  assert.equal(argValue(out.argv, "--type"), "question");
  assert.equal(argValue(out.argv, "--subject"), "[入口] 标题");
  assert.equal(argValue(out.argv, "--body-file"), "-");
  assert.ok(out.body.includes("> hello"));
  assert.deepEqual(t.calls(), []);
  assert.deepEqual(t.outbox(), []);
});

test("send --dry-run：Orca 会话里不带 --from，普通环境带 --from a2orca", () => {
  const t = setup();
  const outside = JSON.parse(t.run(["send", "--dry-run", "--text", "x"]).stdout);
  assert.equal(argValue(outside.argv, "--from"), "a2orca");

  const bySession = JSON.parse(
    t.run(["send", "--dry-run", "--text", "x"], {
      ORCA_AGENT_SESSION_ID: "74802563-8c24-4339-837e-57806c2f4eb0",
    }).stdout
  );
  assert.equal(bySession.argv.includes("--from"), false);

  const byTerminal = JSON.parse(
    t.run(["send", "--dry-run", "--text", "x"], { ORCA_TERMINAL_HANDLE: "term-1" }).stdout
  );
  assert.equal(byTerminal.argv.includes("--from"), false);
});

test("send：Orca 会话里真实投递不带 --from，照常记住入口会话", () => {
  const t = setup();
  const r = t.run(["send", "--text", "x"], {
    ORCA_AGENT_SESSION_ID: "74802563-8c24-4339-837e-57806c2f4eb0",
    A2ORCA_STUB_CHAT_ID: "chat-session",
  });
  assert.equal(r.status, 0, r.stderr);

  const send = t.calls().find((c) => c[0] === "orchestration" && c[1] === "send");
  assert.equal(send.includes("--from"), false);
  assert.equal(argValue(send, "--chat"), "new");
  assert.equal(t.outbox()[0].status, "sent");
  assert.equal(t.config().entryChats["主"], "chat-session");
});

test("retry：旧条目的 --from a2orca 在 Orca 会话里重发时去掉", () => {
  const t = setup();
  t.run(["send", "--text", "x"], { A2ORCA_STUB_FAIL: "orchestration send" });
  assert.equal(t.outbox()[0].status, "failed");
  assert.equal(t.outbox()[0].from, "a2orca");

  const r = t.run(["retry"], { ORCA_AGENT_SESSION_ID: "session-1" });
  assert.equal(r.status, 0, r.stderr);

  const sends = t.calls().filter((c) => c[0] === "orchestration" && c[1] === "send");
  const last = sends[sends.length - 1];
  assert.equal(last.includes("--from"), false);
  assert.equal(t.outbox()[0].status, "sent");
});

test("send：第一次落到 --chat new，成功后记住入口会话并改名", () => {
  const t = setup();
  const r = t.run(["send", "--text", "hello", "--title", "标题"], { A2ORCA_STUB_CHAT_ID: "chat-fixed-1" });
  assert.equal(r.status, 0, r.stderr);
  assert.equal(r.stdout, "");

  const calls = t.calls();
  const send = calls.find((c) => c[0] === "orchestration" && c[1] === "send");
  assert.equal(argValue(send, "--chat"), "new");
  assert.equal(argValue(send, "--from"), "a2orca");

  const rename = calls.find((c) => c[0] === "chat" && c[1] === "rename");
  assert.equal(argValue(rename, "--session"), "chat-fixed-1");
  assert.equal(argValue(rename, "--name"), "[入口] 主");

  assert.equal(t.config().entryChats["主"], "chat-fixed-1");

  const [entry] = t.outbox();
  assert.equal(entry.status, "sent");
  assert.equal(entry.chatId, "chat-fixed-1");
  assert.equal(entry.subject, "[入口] 标题");
  assert.ok(entry.body.includes("来源：标题"));
  assert.ok(entry.messageId);
});

test("send：第二次直接用固定入口会话，不再 new、不再改名", () => {
  const t = setup();
  t.run(["send", "--text", "first"], { A2ORCA_STUB_CHAT_ID: "chat-fixed-1" });
  const r = t.run(["send", "--text", "second"], { A2ORCA_STUB_CHAT_ID: "chat-should-not-be-used" });
  assert.equal(r.status, 0, r.stderr);

  const calls = t.calls();
  const sends = calls.filter((c) => c[0] === "orchestration" && c[1] === "send");
  assert.equal(sends.length, 2);
  assert.equal(argValue(sends[1], "--chat"), "chat-fixed-1");
  assert.ok(!sends[1].includes("new"));
  assert.equal(calls.filter((c) => c[0] === "chat").length, 1);
});

test("send --dry-run：已有入口会话时 argv 里就是那个固定 id", () => {
  const t = setup();
  t.run(["send", "--text", "first"], { A2ORCA_STUB_CHAT_ID: "chat-fixed-9" });
  const r = t.run(["send", "--dry-run", "--text", "x"]);
  assert.equal(r.status, 0, r.stderr);
  const out = JSON.parse(r.stdout);
  assert.equal(argValue(out.argv, "--chat"), "chat-fixed-9");
});

test("send：正文带上 url / 来源 App / 文件，instruction 用默认话术", () => {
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
  assert.equal(
    entry.body,
    [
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
    ].join("\n")
  );
});

test("send：--body-file / stdin 与 --text-file - 都能读正文", () => {
  const t = setup();
  const r = t.run(["send", "--text-file", "-"], {}, "stdin 里的话");
  assert.equal(r.status, 0, r.stderr);
  const [entry] = t.outbox();
  assert.ok(entry.body.includes("> stdin 里的话"));
});

test("send：--to 用 --bot 指定的 bot，subject 用它的名字无关", () => {
  const t = setup();
  t.run(["send", "--text", "x", "--bot", "Eggbot"], { A2ORCA_STUB_CHAT_ID: "chat-egg" });
  const send = t.calls().find((c) => c[0] === "orchestration");
  assert.equal(argValue(send, "--to"), "bot:Eggbot");
  assert.equal(t.config().entryChats["Eggbot"], "chat-egg");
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

test("send：失败重试一次，仍失败则 exit 2、标记 failed、弹通知", () => {
  const t = setup();
  const r = t.run(["send", "--text", "x"], { A2ORCA_STUB_FAIL: "orchestration send" });
  assert.equal(r.status, 2);
  assert.match(r.stderr, /没送出去/);

  const sends = t.calls().filter((c) => c[0] === "orchestration" && c[1] === "send");
  assert.equal(sends.length, 2);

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
  t.run(["send", "--text", "x"], { A2ORCA_STUB_FAIL: "orchestration send" });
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
  t.run(["send", "--text", "x"], { A2ORCA_STUB_FAIL: "orchestration send" });
  const r = t.run(["retry"], { A2ORCA_STUB_FAIL: "orchestration send" });
  assert.equal(r.status, 2);
  assert.equal(t.outbox()[0].status, "failed");
});

test("send：入口会话已失效时重试用新会话，并更新记录的 id", () => {
  const t = setup();
  t.run(["send", "--text", "first"], { A2ORCA_STUB_CHAT_ID: "chat-dead" });
  const r = t.run(["send", "--text", "second"], {
    A2ORCA_STUB_FAIL: "chat-dead",
    A2ORCA_STUB_CHAT_ID: "chat-alive",
  });
  assert.equal(r.status, 0, r.stderr);

  const sends = t.calls().filter((c) => c[0] === "orchestration" && c[1] === "send");
  assert.equal(argValue(sends[sends.length - 2], "--chat"), "chat-dead");
  assert.equal(argValue(sends[sends.length - 1], "--chat"), "new");
  assert.equal(t.config().entryChats["主"], "chat-alive");
  assert.equal(t.outbox().filter((e) => e.status === "sent").length, 2);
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
  t.run(["send", "--text", "x"]);
  const send = t.calls().find((c) => c[0] === "orchestration");
  assert.equal(argValue(send, "--to"), "bot:Eggbot");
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
