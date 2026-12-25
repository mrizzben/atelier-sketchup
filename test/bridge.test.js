"use strict";

const { test } = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const { spawn, spawnSync } = require("node:child_process");
const { makeHome, startFakeExtension } = require("./protocol.js");

const CLI = path.join(__dirname, "..", "bin", "atelier-skp.js");

function runCli(args) {
  return spawnSync(process.execPath, [CLI, ...args], { encoding: "utf8" });
}

// Async spawn keeps this process's event loop free for the fake extension timer.
function runCliAsync(args) {
  return new Promise((resolve) => {
    const child = spawn(process.execPath, [CLI, ...args]);
    let stdout = "";
    let stderr = "";
    child.stdout.on("data", (d) => (stdout += d));
    child.stderr.on("data", (d) => (stderr += d));
    child.on("close", (status) => resolve({ status, stdout, stderr }));
  });
}

test("tools prints exactly the six TOOLS JSON array", () => {
  const r = runCli(["tools"]);
  assert.equal(r.status, 0, r.stderr);
  const tools = JSON.parse(r.stdout);
  assert.deepEqual(tools, [
    "model.summary",
    "entities.list",
    "entity.inspect",
    "script.run",
    "view.screenshot",
    "model.save",
  ]);
});

test("status reports fresh heartbeat and dead heartbeat", () => {
  const home = makeHome();
  const status = {
    version: "1.0.0",
    pid: 123,
    modelTitle: "Kitchen — 厨房",
    modelPath: "C:\\Users\\José\\plan.skp",
    updatedAt: Date.now(),
  };
  fs.writeFileSync(path.join(home, "status.json"), JSON.stringify(status));

  let r = runCli(["status", "--home", home]);
  assert.equal(r.status, 0, r.stderr);
  let out = JSON.parse(r.stdout);
  assert.equal(out.alive, true);
  assert.ok(out.ageMs < 3000);
  assert.equal(out.pid, 123);
  assert.equal(out.modelTitle, "Kitchen — 厨房");
  assert.equal(out.modelPath, "C:\\Users\\José\\plan.skp");

  status.updatedAt = Date.now() - 4000;
  fs.writeFileSync(path.join(home, "status.json"), JSON.stringify(status));
  r = runCli(["status", "--home", home]);
  assert.equal(r.status, 1);
  out = JSON.parse(r.stdout);
  assert.equal(out.alive, false);
  assert.match(r.stderr, /install/i);
  assert.match(r.stderr, /SketchUp/i);

  const empty = makeHome();
  r = runCli(["status", "--home", empty]);
  assert.equal(r.status, 1);
  assert.equal(JSON.parse(r.stdout).alive, false);
  assert.match(r.stderr, /install/i);
});

test("call round trip echoes args and cleans inbox/outbox", async () => {
  const home = makeHome();
  const fake = startFakeExtension(home, (req) => ({
    id: req.id,
    ok: true,
    result: { tool: req.tool, args: req.args },
  }));
  try {
    const args = { type: "Group" };
    const r = await runCliAsync([
      "call",
      "model.summary",
      JSON.stringify(args),
      "--home",
      home,
    ]);
    assert.equal(r.status, 0, r.stderr);
    const out = JSON.parse(r.stdout);
    assert.equal(out.ok, true);
    assert.deepEqual(out.result.args, args);
    assert.equal(out.result.tool, "model.summary");
    assert.deepEqual(fs.readdirSync(path.join(home, "inbox")), []);
    assert.deepEqual(fs.readdirSync(path.join(home, "outbox")), []);
  } finally {
    fake.stop();
  }
});

test("call passes non-ASCII and backslash args verbatim", async () => {
  const home = makeHome();
  let seen = null;
  const fake = startFakeExtension(home, (req) => {
    seen = req;
    return { id: req.id, ok: true, result: { ok: 1 } };
  });
  try {
    const args = { path: "C:\\Users\\José\\Día 1\\shot.png", title: "厨房" };
    const r = await runCliAsync(["call", "view.screenshot", JSON.stringify(args), "--home", home]);
    assert.equal(r.status, 0, r.stderr);
    assert.deepEqual(seen.args, args);
  } finally {
    fake.stop();
  }
});

test("call unknown tool exits 1, lists valid tools, writes no inbox file", () => {
  const home = makeHome();
  fs.writeFileSync(
    path.join(home, "status.json"),
    JSON.stringify({ version: "1.0.0", updatedAt: Date.now() })
  );
  const r = runCli(["call", "not.a.tool", "{}", "--home", home]);
  assert.equal(r.status, 1);
  assert.match(r.stderr, /model\.summary/);
  assert.ok(!fs.existsSync(path.join(home, "inbox")) || fs.readdirSync(path.join(home, "inbox")).length === 0);
});

test("call with no fresh status fails fast with install hint", () => {
  const home = makeHome();
  const start = Date.now();
  const r = runCli(["call", "model.summary", "{}", "--home", home]);
  const elapsed = Date.now() - start;
  assert.equal(r.status, 1);
  assert.ok(elapsed < 500, `took ${elapsed}ms`);
  assert.match(r.stderr, /install/i);
  assert.ok(!fs.existsSync(path.join(home, "inbox")) || fs.readdirSync(path.join(home, "inbox")).length === 0);
});

test("writeAtomic overwrites an existing file", () => {
  const { writeAtomic } = require("../bin/atelier-skp.js");
  const dir = makeHome();
  const file = path.join(dir, "nested", "target.txt");
  writeAtomic(file, "old");
  writeAtomic(file, "厨房\n");
  assert.equal(fs.readFileSync(file, "utf8"), "厨房\n");
  assert.deepEqual(fs.readdirSync(path.dirname(file)), ["target.txt"]);
});

test("makeId is deterministic", () => {
  const { makeId } = require("../bin/atelier-skp.js");
  const now = new Date(2026, 11, 25, 14, 12, 33).getTime();
  const rand = Buffer.from([0xab, 0xcd, 0xef]);
  const id = makeId(now, rand);
  assert.equal(id, "20261225-141233-abcdef");
  assert.match(id, /^\d{8}-\d{6}-[0-9a-f]{6}$/);
});
