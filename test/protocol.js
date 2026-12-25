"use strict";

const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const crypto = require("node:crypto");

function makeHome() {
  return fs.mkdtempSync(path.join(os.tmpdir(), "atelier-home-"));
}

function writeAtomic(file, text) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const tmp = `${file}.${process.pid}.${crypto.randomBytes(3).toString("hex")}.tmp`;
  fs.writeFileSync(tmp, text, "utf8");
  if (fs.existsSync(file)) fs.unlinkSync(file);
  fs.renameSync(tmp, file);
}

// Fake extension: polls inbox, refreshes heartbeat, calls onRequest(req).
function startFakeExtension(home, onRequest, opts = {}) {
  const inbox = path.join(home, "inbox");
  const outbox = path.join(home, "outbox");
  fs.mkdirSync(inbox, { recursive: true });
  fs.mkdirSync(outbox, { recursive: true });

  const version = opts.version || "1.0.0";
  const writeStatus = () => {
    writeAtomic(
      path.join(home, "status.json"),
      JSON.stringify({
        version,
        pid: opts.pid || 4242,
        modelTitle: opts.modelTitle ?? "Kitchen — 厨房",
        modelPath: opts.modelPath ?? "C:\\Users\\José\\plan.skp",
        updatedAt: Date.now(),
      })
    );
  };
  writeStatus();

  let running = true;
  const timer = setInterval(() => {
    if (!running) return;
    writeStatus();
    let files = [];
    try {
      files = fs.readdirSync(inbox).filter((f) => f.endsWith(".json")).sort();
    } catch {
      return;
    }
    for (const f of files) {
      if (!running) break;
      const file = path.join(inbox, f);
      let req;
      try {
        req = JSON.parse(fs.readFileSync(file, "utf8"));
      } catch {
        continue;
      }
      let res;
      try {
        res = onRequest(req);
      } catch (e) {
        res = { id: req.id, ok: false, error: String(e && e.message || e) };
      }
      if (res === undefined) continue;
      writeAtomic(path.join(outbox, `${req.id}.json`), JSON.stringify(res));
      if (fs.existsSync(file)) fs.unlinkSync(file);
    }
  }, 30);

  return {
    stop() {
      running = false;
      clearInterval(timer);
    },
  };
}

function waitFor(fn, timeoutMs = 2000) {
  const start = Date.now();
  return new Promise((resolve, reject) => {
    const check = () => {
      let v;
      try {
        v = fn();
      } catch (e) {
        return reject(e);
      }
      if (v) return resolve(v);
      if (Date.now() - start > timeoutMs) return reject(new Error("waitFor timeout"));
      setTimeout(check, 10);
    };
    check();
  });
}

module.exports = { makeHome, writeAtomic, startFakeExtension, waitFor };
