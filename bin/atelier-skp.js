#!/usr/bin/env node
"use strict";

const fs = require("node:fs");
const path = require("node:path");
const os = require("node:os");
const crypto = require("node:crypto");

const VERSION = "1.0.0";
const TOOLS = [
  "model.summary",
  "entities.list",
  "entity.inspect",
  "script.run",
  "view.screenshot",
  "model.save",
];

const STALE_MS = 3000;
const MIN_SU_VERSION = 2021;
const INSTALL_HINT =
  "SketchUp bridge is not running. Install the extension with " +
  "`node <skill-root>/bin/atelier-skp.js install` and restart SketchUp.";

function homeDir(opts = {}) {
  return opts.home || path.join(os.homedir(), ".atelier-sketchup");
}

function writeAtomic(file, text) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const tmp = `${file}.${process.pid}.${crypto.randomBytes(3).toString("hex")}.tmp`;
  fs.writeFileSync(tmp, text, "utf8");
  // POSIX rename replaces atomically; Windows rename fails if the destination exists.
  try {
    fs.renameSync(tmp, file);
  } catch {
    if (fs.existsSync(file)) fs.unlinkSync(file);
    fs.renameSync(tmp, file);
  }
}

function makeId(nowMs = Date.now(), rand = crypto.randomBytes(3)) {
  const d = new Date(nowMs);
  const p = (n) => String(n).padStart(2, "0");
  const stamp =
    `${d.getFullYear()}${p(d.getMonth() + 1)}${p(d.getDate())}-` +
    `${p(d.getHours())}${p(d.getMinutes())}${p(d.getSeconds())}`;
  return `${stamp}-${rand.toString("hex")}`;
}

function readStatus(home, nowMs = Date.now()) {
  let status = null;
  // A heartbeat rewrite can briefly hide status.json (unlink+rename on Windows);
  // retry a few times before declaring the bridge dead.
  for (let attempt = 0; attempt < 3 && !status; attempt++) {
    try {
      const parsed = JSON.parse(fs.readFileSync(path.join(home, "status.json"), "utf8"));
      if (parsed && typeof parsed === "object") status = parsed;
    } catch {}
    if (!status && attempt < 2) {
      const buf = new Int32Array(new SharedArrayBuffer(4));
      try {
        Atomics.wait(buf, 0, 0, 10);
      } catch {}
    }
  }
  if (!status || typeof status.updatedAt !== "number") {
    return { alive: false, ageMs: null, status };
  }
  const ageMs = nowMs - status.updatedAt;
  return { alive: ageMs <= STALE_MS, ageMs, status };
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function parseSemver(v) {
  const m = /^(\d+)\.(\d+)\.(\d+)/.exec(String(v == null ? "" : v));
  return m ? { major: Number(m[1]), minor: Number(m[2]), patch: Number(m[3]) } : null;
}

function checkVersion(extVersion, cliVersion = VERSION) {
  const ext = parseSemver(extVersion);
  const cli = parseSemver(cliVersion);
  if (!ext || !cli || ext.major !== cli.major) return { ok: false, warn: null };
  if (String(extVersion) !== String(cliVersion)) {
    return { ok: true, warn: `extension ${extVersion} != CLI ${cliVersion}` };
  }
  return { ok: true, warn: null };
}

function sketchupYears() {
  const latest = Math.max(2026, new Date().getFullYear() + 1);
  const years = [];
  for (let y = latest; y >= MIN_SU_VERSION; y--) years.push(String(y));
  return years;
}

function pluginDirCandidates({ platform, home, appdata } = {}) {
  const versions = sketchupYears();
  if (platform === "darwin") {
    return versions.map((v) =>
      path.posix.join(
        home,
        "Library/Application Support",
        `SketchUp ${v}`,
        "SketchUp",
        "Plugins"
      )
    );
  }
  if (platform === "win32") {
    return versions.map((v) =>
      path.win32.join(appdata, "SketchUp", `SketchUp ${v}`, "SketchUp", "Plugins")
    );
  }
  return [];
}

function findPluginDir(ctx, existsFn = fs.existsSync) {
  for (const dir of pluginDirCandidates(ctx)) {
    if (existsFn(dir)) return dir;
  }
  return null;
}

function installExtension({ dir, platform, home, appdata, existsFn = fs.existsSync, source } = {}) {
  const src = source || path.join(__dirname, "..", "extension", "atelier_bridge.rb");
  const join = platform === "win32" ? path.win32.join : path.join;
  let targetDir = dir;
  if (!targetDir) {
    targetDir = findPluginDir({ platform, home, appdata }, existsFn);
    if (!targetDir) {
      throw new Error("no SketchUp Plugins directory found; pass --dir <path>");
    }
  }
  fs.mkdirSync(targetDir, { recursive: true });
  const target = join(targetDir, "atelier_bridge.rb");
  fs.copyFileSync(src, target);
  return { dir: targetDir, source: src, target };
}

async function callTool({ home, tool, args, timeoutMs = 30000, pollMs = 30 }) {
  if (!TOOLS.includes(tool)) {
    throw new Error(`unknown tool "${tool}"; valid tools: ${TOOLS.join(", ")}`);
  }
  const { alive, status } = readStatus(home);
  if (!alive) throw new Error(INSTALL_HINT);
  const v = checkVersion(status.version);
  if (!v.ok) {
    throw new Error(
      `extension ${status.version} != CLI ${VERSION} — run install and restart SketchUp`
    );
  }
  if (v.warn) process.stderr.write(v.warn + "\n");

  const id = makeId();
  const inboxFile = path.join(home, "inbox", `${id}.json`);
  const outboxFile = path.join(home, "outbox", `${id}.json`);
  const req = { id, tool, args: args ?? {}, expiresAt: Date.now() + timeoutMs };
  writeAtomic(inboxFile, JSON.stringify(req));

  const deadline = Date.now() + timeoutMs;
  for (;;) {
    if (fs.existsSync(outboxFile)) {
      const text = fs.readFileSync(outboxFile, "utf8");
      try {
        fs.unlinkSync(outboxFile);
      } catch {}
      return JSON.parse(text);
    }
    if (Date.now() >= deadline) {
      if (fs.existsSync(inboxFile)) {
        try {
          fs.unlinkSync(inboxFile);
        } catch {}
      }
      throw new Error(
        `timed out after ${timeoutMs}ms — the script may still have run; re-read model.summary before retrying`
      );
    }
    await sleep(pollMs);
  }
}

function parseArgs(argv) {
  const positionals = [];
  const flags = {};
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a.startsWith("--")) {
      const eq = a.indexOf("=");
      if (eq !== -1) {
        flags[a.slice(2, eq)] = a.slice(eq + 1);
      } else {
        const key = a.slice(2);
        const next = argv[i + 1];
        if (next !== undefined && !next.startsWith("--")) {
          flags[key] = next;
          i++;
        } else {
          flags[key] = true;
        }
      }
    } else {
      positionals.push(a);
    }
  }
  return { positionals, flags };
}

function printJson(obj) {
  process.stdout.write(JSON.stringify(obj, null, 2) + "\n");
}

async function main(argv) {
  const { positionals, flags } = parseArgs(argv);
  const command = positionals[0];
  const home = homeDir({ home: flags.home });

  if (command === "tools") {
    printJson(TOOLS);
    return 0;
  }
  if (command === "status") {
    const st = readStatus(home);
    printJson({ ...(st.status || {}), alive: st.alive, ageMs: st.ageMs });
    if (!st.alive) {
      process.stderr.write(INSTALL_HINT + "\n");
      return 1;
    }
    return 0;
  }
  if (command === "install") {
    try {
      const res = flags.dir
        ? installExtension({ dir: flags.dir })
        : installExtension({ platform: process.platform, home: os.homedir(), appdata: process.env.APPDATA });
      process.stdout.write(
        `Installed extension to ${res.target}\nRestart SketchUp to load Atelier Bridge.\n`
      );
      return 0;
    } catch (e) {
      process.stderr.write(e.message + "\n");
      return 1;
    }
  }
  if (command === "call") {
    const tool = positionals[1];
    const rawArgs = positionals[2] ?? "{}";
    let args;
    try {
      args = JSON.parse(rawArgs);
    } catch (e) {
      process.stderr.write(`invalid JSON args: ${e.message}\n`);
      return 1;
    }
    // --timeout is in seconds, matching the docs; internal protocol uses ms.
    const timeoutSec = flags.timeout !== undefined ? Number(flags.timeout) : 30;
    const timeoutMs = Math.round(timeoutSec * 1000);
    if (!Number.isFinite(timeoutSec) || timeoutSec <= 0) {
      process.stderr.write("invalid --timeout value (seconds)\n");
      return 1;
    }
    try {
      const res = await callTool({ home, tool, args, timeoutMs });
      printJson(res);
      return res && res.ok ? 0 : 1;
    } catch (e) {
      process.stderr.write(e.message + "\n");
      return 1;
    }
  }
  if (command) {
    process.stderr.write(`unknown command "${command}"; use tools | status | install | call\n`);
    return 1;
  }
  process.stderr.write("usage: atelier-skp.js <tools|status|call> ...\n");
  return 1;
}

module.exports = {
  VERSION,
  TOOLS,
  homeDir,
  writeAtomic,
  makeId,
  readStatus,
  callTool,
  checkVersion,
  pluginDirCandidates,
  findPluginDir,
  installExtension,
  main,
};

if (require.main === module) {
  main(process.argv.slice(2)).then((code) => {
    process.exitCode = code;
  });
}
