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
  // Windows rename fails if the destination exists; unlink first.
  if (fs.existsSync(file)) fs.unlinkSync(file);
  fs.renameSync(tmp, file);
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
  try {
    status = JSON.parse(fs.readFileSync(path.join(home, "status.json"), "utf8"));
  } catch {
    status = null;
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

async function callTool({ home, tool, args, timeoutMs = 30000, pollMs = 30 }) {
  if (!TOOLS.includes(tool)) {
    throw new Error(`unknown tool "${tool}"; valid tools: ${TOOLS.join(", ")}`);
  }
  const { alive } = readStatus(home);
  if (!alive) throw new Error(INSTALL_HINT);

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
    const timeoutMs = flags.timeout !== undefined ? Number(flags.timeout) : 30000;
    if (!Number.isFinite(timeoutMs) || timeoutMs <= 0) {
      process.stderr.write("invalid --timeout value\n");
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
    process.stderr.write(`unknown command "${command}"; use tools | status | call\n`);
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
  main,
};

if (require.main === module) {
  main(process.argv.slice(2)).then((code) => {
    process.exitCode = code;
  });
}
