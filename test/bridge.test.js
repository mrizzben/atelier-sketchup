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

// --- Task 5: version check and install ---

test("checkVersion compares majors and warns on same-major differences", () => {
  const { checkVersion } = require("../bin/atelier-skp.js");
  assert.deepEqual(checkVersion("1.2.0", "1.0.0"), {
    ok: true,
    warn: "extension 1.2.0 != CLI 1.0.0",
  });
  const bad = checkVersion("2.0.0", "1.0.0");
  assert.equal(bad.ok, false);
  assert.equal(bad.warn, null);
  assert.deepEqual(checkVersion("1.0.0", "1.0.0"), { ok: true, warn: null });
});

test("extension VERSION matches CLI VERSION and package version", () => {
  const { VERSION } = require("../bin/atelier-skp.js");
  const ext = fs.readFileSync(
    path.join(__dirname, "..", "extension", "atelier_bridge.rb"),
    "utf8"
  );
  const m = /VERSION\s*=\s*'([^']+)'/.exec(ext);
  assert.ok(m, "extension VERSION not found");
  assert.equal(m[1], VERSION);
  const pkg = JSON.parse(fs.readFileSync(path.join(__dirname, "..", "package.json"), "utf8"));
  assert.equal(pkg.version, VERSION);
});

test("npm test script avoids shell globs for Windows Node 20", () => {
  const pkg = JSON.parse(fs.readFileSync(path.join(__dirname, "..", "package.json"), "utf8"));
  assert.ok(pkg.scripts.test.includes("test/bridge.test.js"));
  assert.ok(!pkg.scripts.test.includes("*.test.js"));
});

test("pluginDirCandidates covers future SketchUp years", () => {
  const { pluginDirCandidates } = require("../bin/atelier-skp.js");
  const future = `SketchUp ${new Date().getFullYear() + 1}`;
  const mac = pluginDirCandidates({ platform: "darwin", home: "/Users/ana" });
  assert.ok(mac.some((p) => p.includes(future)), mac.slice(0, 3).join("\n"));
});

test("pluginDirCandidates uses platform-specific newest-first paths", () => {
  const { pluginDirCandidates } = require("../bin/atelier-skp.js");
  const mac = pluginDirCandidates({ platform: "darwin", home: "/Users/ana" });
  const i2026 = mac.findIndex((p) => p.includes("SketchUp 2026"));
  const i2025 = mac.findIndex((p) => p.includes("SketchUp 2025"));
  assert.ok(i2026 !== -1 && i2025 !== -1 && i2026 < i2025, mac.join("\n"));
  assert.ok(mac[i2026].startsWith("/Users/ana/Library/Application Support/SketchUp 2026/SketchUp/Plugins"));

  const win = pluginDirCandidates({
    platform: "win32",
    appdata: "C:\\Users\\José\\AppData\\Roaming",
  });
  const w2026 = win.find((p) => p.includes("2026"));
  assert.equal(
    w2026,
    "C:\\Users\\José\\AppData\\Roaming\\SketchUp\\SketchUp 2026\\SketchUp\\Plugins"
  );
  assert.deepEqual(pluginDirCandidates({ platform: "linux" }), []);
});

test("findPluginDir picks newest existing candidate", () => {
  const { pluginDirCandidates, findPluginDir } = require("../bin/atelier-skp.js");
  const ctx = { platform: "darwin", home: "/Users/ana" };
  const dirs = pluginDirCandidates(ctx);
  const existing = new Set([dirs.find((d) => d.includes("2025"))]);
  assert.equal(
    findPluginDir(ctx, (p) => existing.has(p)),
    dirs.find((d) => d.includes("2025"))
  );
  assert.equal(findPluginDir(ctx, () => false), null);
});

test("call rejects major version mismatch and warns on minor mismatch", async () => {
  const home = makeHome();
  let calls = 0;
  const fake = startFakeExtension(
    home,
    (req) => {
      calls++;
      return { id: req.id, ok: true, result: { tool: req.tool, args: req.args } };
    },
    { version: "2.0.0" }
  );
  try {
    const r = await runCliAsync(["call", "model.summary", "{}", "--home", home]);
    assert.equal(r.status, 1);
    assert.match(r.stderr, /version|!=/i);
    assert.match(r.stderr, /install/i);
    assert.match(r.stderr, /restart/i);
    assert.equal(calls, 0);
    const inbox = path.join(home, "inbox");
    assert.ok(!fs.existsSync(inbox) || fs.readdirSync(inbox).length === 0);
  } finally {
    fake.stop();
  }

  const home2 = makeHome();
  const fake2 = startFakeExtension(
    home2,
    (req) => ({ id: req.id, ok: true, result: { tool: req.tool } }),
    { version: "1.3.0" }
  );
  try {
    const r = await runCliAsync(["call", "model.summary", "{}", "--home", home2]);
    assert.equal(r.status, 0, r.stderr);
    assert.match(r.stderr, /extension 1\.3\.0 != CLI 1\.0\.0/);
    assert.equal(JSON.parse(r.stdout).ok, true);
  } finally {
    fake2.stop();
  }
});

test("call timeout removes pending request and warns", async () => {
  const home = makeHome();
  const fake = startFakeExtension(home, () => undefined);
  try {
    const start = Date.now();
    const r = await runCliAsync([
      "call",
      "model.summary",
      "{}",
      "--timeout",
      "0.2",
      "--home",
      home,
    ]);
    const elapsed = Date.now() - start;
    assert.equal(r.status, 1);
    assert.ok(elapsed < 1000, `took ${elapsed}ms`);
    assert.match(r.stderr, /timed out after 200ms/);
    assert.match(r.stderr, /may still have run/);
    assert.match(r.stderr, /model\.summary/);
    const inbox = path.join(home, "inbox");
    assert.ok(!fs.existsSync(inbox) || fs.readdirSync(inbox).length === 0);
  } finally {
    fake.stop();
  }
});

test("install --dir copies extension byte-for-byte and prints restart hint", () => {
  const dir = path.join(makeHome(), "Plugins");
  const r = runCli(["install", "--dir", dir]);
  assert.equal(r.status, 0, r.stderr);
  const target = path.join(dir, "atelier_bridge.rb");
  const source = path.join(__dirname, "..", "extension", "atelier_bridge.rb");
  assert.deepEqual(fs.readFileSync(target), fs.readFileSync(source));
  assert.ok(r.stdout.includes(target));
  assert.match(r.stdout, /restart sketchup/i);
});

test("installExtension writes to detected Windows appdata plugin dir", () => {
  const { installExtension, pluginDirCandidates } = require("../bin/atelier-skp.js");
  const tmp = makeHome();
  const appdata = "C:\\Users\\José\\AppData\\Roaming";
  const ctx = { platform: "win32", appdata };
  const candidates = pluginDirCandidates(ctx);
  const chosen = candidates.find((d) => d.includes("2026"));
  const prev = process.cwd();
  process.chdir(tmp);
  try {
    const res = installExtension({ ...ctx, existsFn: (p) => p === chosen });
    assert.equal(res.dir, chosen);
    assert.equal(res.target, chosen + "\\atelier_bridge.rb");
    const source = path.join(__dirname, "..", "extension", "atelier_bridge.rb");
    assert.deepEqual(fs.readFileSync(res.target), fs.readFileSync(source));
  } finally {
    process.chdir(prev);
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

// --- Task 6: SKILL.md, README and end-to-end ---

test("SKILL.md frontmatter and tool list match TOOLS", () => {
  const { TOOLS } = require("../bin/atelier-skp.js");
  const skillPath = path.join(__dirname, "..", "SKILL.md");
  assert.ok(fs.existsSync(skillPath), "SKILL.md missing");
  const skill = fs.readFileSync(skillPath, "utf8");
  const fm = /^---\n([\s\S]*?)\n---\n/.exec(skill);
  assert.ok(fm, "frontmatter missing");
  assert.match(fm[1], /^name: atelier-sketchup$/m);
  assert.match(fm[1], /^description: .+/m);
  const found = [
    ...new Set(
      skill.match(
        /model\.summary|entities\.list|entity\.inspect|script\.run|view\.screenshot|model\.save/g
      )
    ),
  ];
  assert.deepEqual(found, TOOLS);
  assert.ok(skill.includes("bin/atelier-skp.js"));
  assert.ok(!/atelier-skp (status|call|tools|install)/.test(skill));
});

test("README.md documents both platforms and manual acceptance checklist", () => {
  const readmePath = path.join(__dirname, "..", "README.md");
  assert.ok(fs.existsSync(readmePath), "README.md missing");
  const readme = fs.readFileSync(readmePath, "utf8");
  for (const needle of ["Library/Application Support", "APPDATA", "Ctrl+Z", "view.screenshot"]) {
    assert.ok(readme.includes(needle), `README missing ${needle}`);
  }
  assert.match(readme, /\[ \]/);
  assert.match(readme, /3000/);
  assert.match(readme, /2700/);
});

test("end-to-end CLI flow against fake extension", async () => {
  const home = makeHome();
  const t0 = Date.now();
  const seen = [];
  const fake = startFakeExtension(home, (req) => {
    seen.push({ req, fileExists: fs.existsSync(path.join(home, "inbox", `${req.id}.json`)) });
    if (req.tool === "model.summary") {
      return { id: req.id, ok: true, result: { entities: 5 } };
    }
    if (req.tool === "script.run") {
      return { id: req.id, ok: true, result: { value: "ok", entitiesDelta: 1 } };
    }
    if (req.tool === "view.screenshot") {
      return { id: req.id, ok: true, result: { path: req.args.path, bytes: 123 } };
    }
    return { id: req.id, ok: false, error: "unexpected" };
  });
  try {
    let r = await runCliAsync(["status", "--home", home]);
    assert.equal(r.status, 0, r.stderr);
    assert.equal(JSON.parse(r.stdout).alive, true);

    r = await runCliAsync(["call", "model.summary", "{}", "--home", home]);
    assert.equal(r.status, 0, r.stderr);
    assert.deepEqual(JSON.parse(r.stdout).result, { entities: 5 });

    r = await runCliAsync([
      "call",
      "script.run",
      JSON.stringify({ ruby: "1", label: "e2e" }),
      "--home",
      home,
    ]);
    assert.equal(r.status, 0, r.stderr);
    assert.deepEqual(JSON.parse(r.stdout).result, { value: "ok", entitiesDelta: 1 });

    r = await runCliAsync([
      "call",
      "view.screenshot",
      JSON.stringify({ path: "/tmp/shot.png" }),
      "--home",
      home,
    ]);
    assert.equal(r.status, 0, r.stderr);
    assert.equal(JSON.parse(r.stdout).result.bytes, 123);

    assert.equal(seen.length, 3);
    for (const { req, fileExists } of seen) {
      assert.ok(req.expiresAt > t0, `expiresAt ${req.expiresAt} <= ${t0}`);
      assert.equal(fileExists, true);
    }
    for (const sub of ["inbox", "outbox"]) {
      const files = fs.readdirSync(path.join(home, sub)).filter((f) => f.endsWith(".json"));
      assert.deepEqual(files, [], `${sub} not empty`);
    }
  } finally {
    fake.stop();
  }
});
