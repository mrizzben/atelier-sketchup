# SketchUp Bridge Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A portable coding-agent skill that drives a live SketchUp model through a zero-dependency, file-drop Ruby extension and Node CLI on macOS and Windows.

**Architecture:** The CLI writes one JSON request into `~/.atelier-sketchup/inbox/<id>.json`; a SketchUp Ruby extension polling every 150 ms executes the tool (edits wrapped in one `start_operation`/`commit_operation`) and atomically writes `outbox/<id>.json`. Six tools: `model.summary`, `entities.list`, `entity.inspect`, `script.run`, `view.screenshot`, `model.save`. `SKILL.md` at the repo root teaches an agent to use them.

**Tech Stack:** Node 20+ (`node:fs`, `node:path`, `node:os`, `node:crypto`, `node:test`), SketchUp Ruby API (stdlib `json` only), plain Ruby test script, portable `SKILL.md`.

**Spec:** `/Users/rizz/codebase/atelier-sketchup/docs/superpowers/specs/2026-12-25-sketchup-bridge-design.md`

## Global Constraints

- Repo root is `/Users/rizz/codebase/atelier-sketchup`; own git repo; skill folder = repo root.
- Zero dependencies: Node 20+ stdlib only; Ruby stdlib only; no gems.
- Version string `"1.0.0"` in CLI, extension, and `status.json`.
- State dir fixed at `~/.atelier-sketchup/` (`os.homedir()` / `ENV['USERPROFILE'] || ENV['HOME'] || Dir.home`); `--home DIR` and handler constructor arg exist only for tests/unusual setups.
- State layout: `inbox/<id>.json`, `outbox/<id>.json`, `status.json`, `bridge.lock`. Create dirs on demand.
- Atomic write helper everywhere: write `<target>.<pid>.<rand>.tmp` in the same dir, unlink existing target if present (required on Windows), rename tmp to target. CLI and Ruby each have their own helper with this exact behaviour.
- Request: `{ "id": "YYYYMMDD-HHmmss-xxxxxx", "tool": "<name>", "args": { ... }, "expiresAt": <epoch ms> }`.
- Success response: `{ "id": "<id>", "ok": true, "result": <any> }`. Failure: `{ "id": "<id>", "ok": false, "error": "<message>", "backtrace": ["<=5 lines", ...] }` (`backtrace` omitted outside `script.run`/unexpected exceptions).
- Tool names, exactly, in this order: `model.summary`, `entities.list`, `entity.inspect`, `script.run`, `view.screenshot`, `model.save`.
- `script.run` value capped at 2000 chars; attribute dictionaries capped at 10 dictionaries × 1000 chars; `entities.list` limit default 50, hard cap 500; traversal guard 50 000 entities.
- CLI is always invoked as `node <skill-root>/bin/atelier-skp.js <command> …`; no PATH shim. Flags accept `--flag value` and `--flag=value`.
- Plain JSON on stdout with no ANSI codes. Diagnostics go to stderr. Exit code 0 on success, 1 on failure.
- Commits author from the user's configured git identity; never pass `-c user.*` overrides.
- SketchUp UI thread: the poller does no sleeping or waiting; one timer callback = one non-blocking tick.

## Review Focus

Uncovered failure modes most likely to bite users, each pinned by a test in the task noted:

1. **Windows backslash paths** in `view.screenshot`/`model.save` args must survive JSON untouched and reach Ruby intact — Task 5 (CLI preservation) and Task 3 (handler passes the path to `File.expand_path`/SketchUp without mangling).
2. **Non-ASCII model/user paths and titles** (e.g. `C:\Users\José\...`, title `厨房`) — Task 2 (UTF-8 JSON round trip in Ruby) and Task 1 (UTF-8 request file in Node).
3. **Oversized models** — traversal stops at the guard, returns `truncated: true`, stays fast — Task 2.
4. **Two SketchUp instances / stale lock** — second instance stays passive, takes over only when heartbeat is >3 s stale — Task 4.
5. **Expired request or CLI timeout** — expired requests never execute; timeout removes the pending request and prints the "may still have run" warning — Task 4 and Task 5.

---

## File Structure

- `package.json` — `"private": true`, `"scripts": {"test": "node --test test/*.test.js && ruby test/handler_test.rb && ruby -c extension/atelier_bridge.rb"}`. No dependencies.
- `bin/atelier-skp.js` — CLI: argument parsing, protocol constants, atomic write, `call`, `status`, `tools`, `install`, exports functions for tests.
- `extension/atelier_bridge.rb` — single-file SketchUp extension: `AtelierBridge::Handler`, `AtelierBridge::Poller`, `AtelierBridge` UI registration, version/tool constants.
- `SKILL.md` — portable agent instructions (frontmatter `name`, `description`).
- `README.md` — human install for macOS + Windows, manual acceptance checklist.
- `test/protocol.js` — shared test helper: fake state dir, fake extension tick loop (Node), `waitFor`.
- `test/bridge.test.js` — CLI + protocol tests (`node --test`).
- `test/handler_test.rb` — Ruby handler + poller tests with stub SketchUp objects.
- `docs/superpowers/specs/2026-12-25-sketchup-bridge-design.md` — spec (already written).

---

### Task 1: CLI foundation — constants, atomic write, status, tools, round-trip call

**Files:**
- Create: `package.json`, `.gitignore`, `bin/atelier-skp.js`, `test/protocol.js`, `test/bridge.test.js`
- Test: `test/bridge.test.js`

**Interfaces:**
- Consumes: nothing.
- Produces (all exported from `bin/atelier-skp.js` unless noted):
  - `VERSION = "1.0.0"`, `TOOLS = ["model.summary","entities.list","entity.inspect","script.run","view.screenshot","model.save"]`
  - `homeDir(opts) -> string` (`opts.home` or `path.join(os.homedir(), ".atelier-sketchup")`)
  - `writeAtomic(file, text) -> void`
  - `makeId(nowMs = Date.now(), rand = crypto.randomBytes(3)) -> string` (`YYYYMMDD-HHmmss-` + 6 lowercase hex)
  - `readStatus(home, nowMs = Date.now()) -> { alive: boolean, ageMs: number|null, status: object|null }` (alive iff `status.json` exists and `nowMs - status.updatedAt <= 3000`)
  - `callTool({ home, tool, args, timeoutMs = 30000, pollMs = 30 }) -> Promise<response>` (throws `Error` on dead bridge, unknown tool, timeout; returns parsed response object with `ok` true or false)
  - `main(argv) -> Promise<number>` exit code for `tools | status | call`
  - `test/protocol.js`: `makeHome()` temp dir; `startFakeExtension(home, onRequest)` returns `{ stop() }` — polls inbox every 30 ms, calls `onRequest(req)` → response object (or `undefined` to ignore), writes `outbox/<id>.json` atomically, deletes request; `waitFor(fn, timeoutMs = 2000)`.

- [ ] **Step 1: Scaffold the repo**

```bash
cd /Users/rizz/codebase/atelier-sketchup
git init
```
Create `package.json`:
```json
{
  "name": "atelier-sketchup",
  "private": true,
  "version": "1.0.0",
  "description": "Coding-agent skill that drives a live SketchUp model through a file-drop bridge",
  "engines": { "node": ">=20" },
  "scripts": {
    "test": "node --test test/*.test.js && ruby test/handler_test.rb && ruby -c extension/atelier_bridge.rb"
  }
}
```
Create `.gitignore` with `node_modules/`, `.DS_Store`, `*.tmp`.

- [ ] **Step 2: Write failing CLI tests** in `test/bridge.test.js`

Tests (each spawns or imports `bin/atelier-skp.js`):
1. `tools` prints exactly the six `TOOLS` JSON array.
2. `status` with a fresh `status.json` (`{version:"1.0.0",pid:123,modelTitle:"Kitchen — 厨房",modelPath:"C:\\Users\\José\\plan.skp",updatedAt:Date.now()}`) prints JSON with `alive:true`, `ageMs < 3000`, `pid:123`, `modelTitle:"Kitchen — 厨房"`, `modelPath:"C:\\Users\\José\\plan.skp"`; exit 0. With a 4-second-old `updatedAt` or missing file: `alive:false`, exit 1, stderr mentions the extension/install hint.
3. `call` round trip: fake extension sets fresh status, echoes `{ id, ok: true, result: { tool: req.tool, args: req.args } }`; call `model.summary` with `{}` → stdout JSON `ok:true`, `result.args` deep-equals input; inbox and outbox files removed.
4. `call` passes non-ASCII and backslash args verbatim: args `{"path":"C:\\Users\\José\\Día 1\\shot.png","title":"厨房"}` reach `onRequest` unchanged (Review Focus 1 & 2).
5. `call` unknown tool → exit 1, no inbox file left, stderr lists valid tools.
6. `call` with no fresh status → exit 1 within 500 ms, stderr contains install hint; does not write an inbox file.
7. `writeAtomic` overwrites an existing file (the macOS-safe path; on Windows unlink+rename is the same code path).
8. `makeId` with fixed `now` and fixed bytes is deterministic and matches `/^\d{8}-\d{6}-[0-9a-f]{6}$/`.

- [ ] **Step 3: Run tests to verify they fail**

Run: `node --test test/bridge.test.js`
Expected: FAIL — cannot find `bin/atelier-skp.js`.

- [ ] **Step 4: Implement `bin/atelier-skp.js` (`VERSION`, `TOOLS`, `homeDir`, `writeAtomic`, `makeId`, `readStatus`, `callTool`, `main` for tools/status/call) and helper `test/protocol.js`**

Rules:
- `writeAtomic`: `fs.mkdirSync(path.dirname(file), {recursive:true})`; tmp = `${file}.${process.pid}.${crypto.randomBytes(3).toString("hex")}.tmp`; `fs.writeFileSync(tmp, text, "utf8")`; `if (fs.existsSync(file)) fs.unlinkSync(file); fs.renameSync(tmp, file)`.
- `callTool`: validate tool against `TOOLS` first; require `readStatus(home).alive`; `id = makeId()`; `req = { id, tool, args: args ?? {}, expiresAt: Date.now() + timeoutMs }`; write `inbox/${id}.json`; poll 30 ms for `outbox/${id}.json`; on response unlink outbox and return parsed; on timeout unlink `inbox/${id}.json` if it still exists and throw `Error("timed out after <n>ms — the script may still have run; re-read model.summary before retrying")`.
- `main` arg parser handles `${command}`, optional positionals, `--home`, `--timeout`; `call` without JSON uses `{}`; invalid JSON → stderr + exit 1.
- JSON responses printed with `JSON.stringify(obj, null, 2)`. Status dead: print the status JSON on stdout, hint to stderr, exit 1.
- `module.exports = { VERSION, TOOLS, homeDir, writeAtomic, makeId, readStatus, callTool, main }`; run `main(process.argv.slice(2))` only when `require.main === module`.

- [ ] **Step 5: Run tests to verify they pass**

Run: `node --test test/bridge.test.js`
Expected: PASS. Also `node bin/atelier-skp.js tools` prints the array.

- [ ] **Step 6: Commit**

```bash
git add package.json .gitignore bin/atelier-skp.js test/protocol.js test/bridge.test.js
git commit -m "feat(cli): file-drop protocol, status, tools and call"
```

---

### Task 2: Ruby handler — read tools (`model.summary`, `entities.list`, `entity.inspect`)

**Files:**
- Create: `extension/atelier_bridge.rb`, `test/handler_test.rb`
- Test: `test/handler_test.rb`

**Interfaces:**
- Consumes: request/response envelopes and read-tool contracts from the spec and Global Constraints.
- Produces (inside `extension/atelier_bridge.rb`, loadable outside SketchUp via `require_relative`):
  - `module AtelierBridge` with `VERSION = "1.0.0"`, `TOOLS = [...]`
  - `AtelierBridge::Handler#initialize(adapter:, max_entities: 50_000)`
  - `AtelierBridge::Handler#handle(request) -> Hash` — request has string keys; returns the response envelope.
  - `AtelierBridge::ModelReader.new(model, max_entities:)` with `#summary -> Hash`, `#list(filters) -> Hash`, `#inspect_entity(id) -> Hash`; `#each_node(limit, depth)` internal.
  - Adapter duck type: `#active_model` (returns a model-like object or raises `AtelierBridge::NoActiveModelError`), `#app_version -> String`.
  - Model-like duck type used by `ModelReader`: `entities` (Enumerable of entities), `title`, `path`, `layers` (`#each` / `#length` / names via `entity.layer.name`), `materials` (`#length`), `pages` (`#length`), `selection` (`#length`), `bounds` (`#min`/`#max` `Geom::Point3d`-like with `x,y,z` in inches), plus entity methods: `typename`, `persistent_id`, `bounds`, `layer.name`, `material&.name`, `name` (when defined), `definition` (ComponentInstance), `entities` (Group/ComponentInstance), `attribute_dictionaries` (`#each` yielding `#name` and `#each_pair`), `definition.entities`, `definition.name`.

- [ ] **Step 1: Write failing Ruby tests** in `test/handler_test.rb`

Plain Ruby script (no minitest): tiny `check(name) { ... rescue => e }` helper that prints failures and exits 1 at the end if any failed. Define stub classes `StubVec(x,y,z)`, `StubBounds(min,max)`, `StubLayer(name)`, `StubDict(name, pairs)`, `StubEntity` with `typename, persistent_id, bounds, layer, material, name, definition, entities, attribute_dictionaries`, `StubModel` with `entities, title, path, layers, materials, pages, selection, bounds`, `StubAdapter` with `active_model, app_version`.

Build a fixture tree: model root has two faces, a `Group` ("Wall", persistent_id 10, layer "A-Wall") containing a face and a `ComponentInstance` ("Door", pid 11) whose definition "DoorDef" contains a face; another `ComponentInstance` ("Door", pid 12) sharing the same definition. Inches values: root bounds min `(0,0,0)` max `(100,100,10)` → mm `[0,0,0]` to `[2540,2540,254]`.

Tests:
1. `Handler#handle` unknown tool → `{"id"=>..., "ok"=>false, "error"=>...}`.
2. No active model (`adapter.active_model` raises) → `ok:false`, error mentions SketchUp model.
3. `model.summary` → counts: `entities` includes recursively visited entities, `faces` counts instance-expanded faces (DoorDef's face counted twice), `groups`, `instances` = 2, `tags`/`materials`/`pages` sizes, `selection` size; `bounds_mm` = `{"min"=>[0.0,0.0,0.0],"max"=>[2540.0,2540.0,254.0],"size"=>[2540.0,2540.0,254.0]}`; `truncated=>false`; `sketchup_version` from adapter; `title`, `path` UTF-8 (`"厨房"`, `"C:\\Users\\José\\plan.skp"`) survive `JSON.generate`/`JSON.parse` (Review Focus 2).
4. Traversal guard: Handler with `max_entities: 3` on the fixture → `truncated: true` and counts stop at ≤ 3 visited entities (Review Focus 3).
5. `entities.list` default (`depth` 1) → only root rows; ids are pid strings (`"10"`), row keys `id,type,name,tag,bounds_mm,shared`; `shared` false. `depth: 2` → children appear with ids `"10/..."`, component children under instances carry `/` path through the definition and `shared: true`; both Door instances list the same definition child separately with their own id paths.
6. `entities.list` filters: `type:"Group"` only groups; `tag:"A-Wall"` only matching layer; `limit:1, offset:1` slices rows; `limit:9999` returns at most rows and caps internal limit at 500; `depth:0` walks everything.
7. `entity.inspect` on `"10"` → type, name, tag, bounds mm, child counts, `material`, `attribute_dictionaries` (values truncated to 1000 chars, at most 10 dicts), `shared:false`; on a shared definition child id → `shared:true`, `definition_name`; unknown id `"999"` → `ok:false` error.
8. `entities.list` with non-ASCII tag name and zero-size bounds does not crash (JSON output parses).

- [ ] **Step 2: Run test to verify it fails**

Run: `ruby test/handler_test.rb`
Expected: FAIL — cannot load `extension/atelier_bridge.rb`.

- [ ] **Step 3: Implement `AtelierBridge`, `Handler#handle` dispatch + read tools + `ModelReader` in `extension/atelier_bridge.rb`**

Conventions:
- `require 'json'`; all code inside `module AtelierBridge`; at bottom `if defined?(Sketchup)` register the UI (Task 4 will add `register!`), otherwise load cleanly.
- `handle(request)`: `id = request["id"]`; wrap dispatch in `begin/rescue => e` returning `{ "id" => id, "ok" => false, "error" => "#{e.class}: #{e.message}" }` (no backtrace except `script.run`). Validate `args` is a Hash.
- `ModelReader#each_node(limit)` recursively yields `[id_path_string, entity, depth, shared]` for Group/ComponentInstance children; increments visited count per entity visited (all types); stops when count reaches `limit` and sets `truncated`. ComponentInstance child ids continue under the instance pid; `shared = shared || entity.type == "ComponentInstance"` when descending into a definition. Guard against cyclic definitions with a visited definition set.
- Numbers in mm: `(inches * 25.4).round(1)`; bounds arrays `[x,y,z]`.
- `entity` `type` is `entity.typename` (e.g. `"Group"`, `"ComponentInstance"`, `"Face"`).
- Attribute dictionaries: `entity.attribute_dictionaries` may be nil or an object iterating dicts; for each dict, `pairs = {}; dict.each_pair { |k,v| pairs[k.to_s] = v.to_s[0, 1000] }`; stop after 10 dicts.

- [ ] **Step 4: Run test to verify it passes**

Run: `ruby test/handler_test.rb && ruby -c extension/atelier_bridge.rb`
Expected: PASS + `Syntax OK`.

- [ ] **Step 5: Commit**

```bash
git add extension/atelier_bridge.rb test/handler_test.rb
git commit -m "feat(extension): read tools with stubbed SketchUp handler tests"
```

---

### Task 3: Ruby handler — write tools (`script.run`, `model.save`, `view.screenshot`)

**Files:**
- Modify: `extension/atelier_bridge.rb`, `test/handler_test.rb`
- Test: `test/handler_test.rb`

**Interfaces:**
- Consumes: `Handler`, `ModelReader`, stub adapter from Task 2.
- Produces: `Handler` methods `run_script(model, args)`, `save_model(model, args)`, `screenshot(model, args)` reachable via `handle` for `script.run`, `model.save`, `view.screenshot`. Stub model gains `start_operation/commit_operation/abort_operation` recording call order and `saved_to`; `active_view` with `write_image(filename:, width:, height:, antialias:, transparent:)` returning `true` and creating the file; `entities` recorder. `Handler#handle("script.run")` returns `{"value"=>String, "entitiesDelta"=>Integer}`.

- [ ] **Step 1: Write failing tests** (append to `test/handler_test.rb`)

1. `script.run` success: ruby `"model.entities << :new_entity; 'ok'\"` (stub `entities <<` appends a countable entity) → `ok:true`, `result.value == "\"ok\""` (capped `inspect`), stub order `[:start_operation, :commit_operation]`, label default `"Atelier"`, custom label passed through, `entitiesDelta == 1`.
2. `script.run` failure: ruby `"raise 'boom'"` → `ok:false`, error contains `boom`, backtrace array length <= 5, order `[:start_operation, :abort_operation]`, no commit.
3. `script.run` value cap: ruby `"'x' * 5000"` → `result.value.length == 2000`.
4. `script.run` rejects missing/empty `ruby` → `ok:false`; does not call `start_operation`.
5. `script.run` binding: local `model` inside snippet refers to active model (`"model.title"` → kitchen title).
6. `model.save` untitled + no path → `ok:false`, error mentions path; untitled + `path` → `model.save(path)` called once, `result.saved == true`; saved model + same path → `model.save` (no args) called; saved model + different existing path → `ok:false` "refusing"; saved model + no path → `model.save` no args; SketchUp `save` returning `false` → `ok:false`.
7. `view.screenshot` defaults: calls `write_image(filename: File.expand_path(path), width: 1200, height: 800, antialias: true, transparent: false)`; returns `{path, bytes}` with actual file size (temp dir file); explicit width/height passed; a Windows-style path string `"C:\\Users\\José\\Día 1\\shot.png"` is passed to the view unchanged on non-Windows (assert recorded arg ends with that string after expand; no error from path parsing) (Review Focus 1); missing path → `ok:false`; `write_image` false → `ok:false`.

- [ ] **Step 2: Run test to verify new tests fail**

Run: `ruby test/handler_test.rb`
Expected: FAIL — `script.run` unknown tool.

- [ ] **Step 3: Implement the three tools in `AtelierBridge::Handler`**

- `run_script`: validate non-empty `args["ruby"]`; `before = model_reader.entity_count`; `model.start_operation(label, true)`; evaluate with `TOPLEVEL_BINDING.dup`? Use `b = binding` in a dedicated method where `model` is a local and `model_reader` not exposed: `def eval_script(model, code); eval(code, binding, "(atelier)", 1); end` (inside `run_script`, `binding` has local `model`). On exception call `model.abort_operation` and return error with class, message, 5 backtrace lines. On success `model.commit_operation`; `after = entity_count`; result `{"value" => val.inspect[0, 2000], "entitiesDelta" => after - before}`.
- `save_model`: implement rules from tests exactly; path comparison uses `File.expand_path`; use `model.save(path)` / `model.save`; raise on false.
- `screenshot`: `path = File.expand_path(args["path"])`; `width = Integer(args["width"] || 1200)`, `height = Integer(args["height"] || 800)`; call `model.active_view.write_image(filename: path, width: width, height: height, antialias: true, transparent: false)`; error if path missing or result false; `{"path" => path, "bytes" => File.size(path)}`; error if file missing after write.
- Add `AgentError < StandardError` for human messages; `handle` uses `e.message` without class prefix for `AgentError`, with class prefix otherwise.

- [ ] **Step 4: Run test to verify it passes**

Run: `ruby test/handler_test.rb && ruby -c extension/atelier_bridge.rb`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add extension/atelier_bridge.rb test/handler_test.rb
git commit -m "feat(extension): atomic script.run, save and screenshot tools"
```

---

### Task 4: Ruby poller — heartbeat, lock, inbox processing, expiry, SketchUp glue

**Files:**
- Modify: `extension/atelier_bridge.rb`, `test/handler_test.rb`
- Test: `test/handler_test.rb`

**Interfaces:**
- Consumes: `Handler` from Tasks 2–3.
- Produces:
  - `AtelierBridge::Poller#initialize(home:, adapter:, handler: nil, pid: Process.pid, now: -> { (Time.now.to_f * 1000).to_i }, poll_limit: 20, stale_ms: 3000)`
  - `Poller#tick! -> :active | :passive` — writes `bridge.lock` + `status.json` when it owns the lock, processes at most `poll_limit` inbox requests in sorted-id order, writes each response atomically and deletes the request.
  - `AtelierBridge.atomic_write(path, text)` (unlink-before-rename), `AtelierBridge.read_json(path)` (nil if missing/invalid, UTF-8).
  - `AtelierBridge.start!(home: nil)` registers `UI.start_timer(0.15, true)` calling `tick!`, adds `Extensions → Atelier Bridge → Restart` menu item recreating the poller, uses `SketchupAdapter.new`; only called when `defined?(Sketchup)`.
  - `SketchupAdapter#active_model` → `Sketchup.active_model or raise NoActiveModelError`; `#app_version` → `Sketchup.version`.

- [ ] **Step 1: Write failing poller tests** (append to `test/handler_test.rb`, using `Dir.mktmpdir`)

1. `tick!` on empty home creates `status.json` with `version, pid, modelTitle, modelPath, updatedAt` and `bridge.lock`; returns `:active`; state dir contains `inbox/`, `outbox/`.
2. Second instance with a different pid and fresh owner heartbeat → returns `:passive`, does not overwrite the owner's `status.json`/`bridge.lock`, does not process inbox. After rewriting owner `updatedAt` to `now - 4000`, second instance returns `:active`, takes over lock/status, processes inbox.
3. Valid `model.summary` request → `outbox/<id>.json` parses to `{"id"=>id,"ok"=>true,"result"=>...}`, request deleted, `ok:true`; requests processed in sorted filename order; a 21-request batch leaves 1 request for the next tick (`poll_limit: 20`).
4. Expired request (`expiresAt` in the past) → response `{"ok"=>false,"error"=>"request expired before execution"}`, handler never called, request deleted (Review Focus 5).
5. Malformed JSON inbox file `bad.json` → `outbox/bad.json` gets `{"id"=>"bad","ok"=>false,"error"=>...}` and the file is deleted; next valid request in the same tick still executes.
6. Handler exception on one request → error envelope, loop continues with next request.
7. `atomic_write` overwrites existing UTF-8 file (`"厨房\n"`); `read_json` returns `nil` for missing and invalid JSON.
8. Status heartbeat `modelTitle`/`modelPath` null when adapter has no active model; still `:active`.

- [ ] **Step 2: Run test to verify new tests fail**

Run: `ruby test/handler_test.rb`
Expected: FAIL — `AtelierBridge::Poller` undefined.

- [ ] **Step 3: Implement `Poller`, `AtelierBridge.atomic_write/read_json`, `SketchupAdapter`, `AtelierBridge.start!`**

Rules:
- `tick!`: `FileUtils.mkdir_p` inbox/outbox; read lock; owned = lock && lock["pid"] == pid; read status; stale = status.nil? || now.call - status["updatedAt"] > stale_ms; return `:passive` unless owned || stale; write lock and status atomically; `Dir.glob(File.join(inbox, "*.json")).sort.first(poll_limit)`; per file read raw, parse; on parse error respond with `id = basename without .json`; else `id = req["id"] || basename`, check `expiresAt` numeric and `< now.call` → expired envelope without handler; else `handler.handle(req)`; write `outbox/#{id}.json`; delete request; rescue per-file and continue.
- `start!`: `poller = Poller.new(home: File.join(ENV["USERPROFILE"] || ENV["HOME"] || Dir.home, ".atelier-sketchup"), adapter: SketchupAdapter.new)`; timer id stored in module variable; register menu item with `UI.menu("Extensions").add_item("Atelier Bridge") { … }` submenu "Restart" (add submenu `Extensions → Atelier Bridge → Restart`); rescues and writes errors to `$stderr` / `SKETCHUP_CONSOLE` if present.
- Windows: `ENV["USERPROFILE"]` first; no `Process.kill` probing.

- [ ] **Step 4: Run test to verify it passes**

Run: `ruby test/handler_test.rb && ruby -c extension/atelier_bridge.rb`
Expected: PASS + `Syntax OK`.

- [ ] **Step 5: Commit**

```bash
git add extension/atelier_bridge.rb test/handler_test.rb
git commit -m "feat(extension): file-drop poller with heartbeat, lock and expiry"
```

---

### Task 5: CLI — version check, timeout cleanup, install for macOS + Windows

**Files:**
- Modify: `bin/atelier-skp.js`, `test/bridge.test.js`
- Test: `test/bridge.test.js`

**Interfaces:**
- Consumes: Task 1 CLI functions; Task 4 extension file.
- Produces:
  - `checkVersion(extVersion, cliVersion = VERSION) -> { ok: boolean, warn: string|null }` — major mismatch → `{ok:false, warn:null}`; same major different minor → `{ok:true, warn:"extension X != CLI Y"}`.
  - `pluginDirCandidates({ platform, home, appdata }) -> string[]` — macOS (`process.platform === "darwin"`): `path.join(home, "Library/Application Support", "SketchUp 20xx", "SketchUp", "Plugins")` for 20xx descending; Windows (`"win32"`): `path.join(appdata, "SketchUp", "SketchUp 20xx", "SketchUp", "Plugins")` descending; other platforms → `[]`.
  - `findPluginDir(ctx, existsFn = fs.existsSync) -> string|null` — first existing candidate.
  - `installExtension({ dir, platform, home, appdata, existsFn, source }) -> { dir, source, target }` — target `path.join(dir, "atelier_bridge.rb")`; creates `dir` when `dir` is passed explicitly; copies `source` (default `path.join(__dirname, "..", "extension", "atelier_bridge.rb")`).
  - `main` gains `install [--dir DIR]`; `call` gains status version check and timeout cleanup message.

- [ ] **Step 1: Write failing tests** (append to `test/bridge.test.js`)

1. `checkVersion("1.2.0","1.0.0")` → `{ok:true, warn:"extension 1.2.0 != CLI 1.0.0"}`; `checkVersion("2.0.0","1.0.0")` → `{ok:false}`; same versions → `{ok:true, warn:null}`.
2. `pluginDirCandidates` macOS fixture (`home: "/Users/ana"`) yields paths with `SketchUp 2026` before `SketchUp 2025`; Windows fixture (`appdata: "C:\\Users\\José\\AppData\\Roaming"`) uses `\` separators and `SketchUp\\SketchUp 2026\\SketchUp\\Plugins`.
3. `findPluginDir` picks the newest existing fixture; null when none exist.
4. CLI `call` against status version `"2.0.0"` → exit 1, stderr says version mismatch + install/restart, no inbox file written; `"1.3.0"` → proceeds and writes warning to stderr while response still succeeds on stdout.
5. CLI `call --timeout 200` with a fake extension that never responds → exit 1 within 1 s, stderr contains `may still have run` and `model.summary`; `inbox/<id>.json` removed.
6. `install --dir <temp dir>` copies the real extension file byte-for-byte, creates the dir if absent, prints target path + "restart SketchUp", exit 0; prints the same UTF-8 path on Windows-style `--dir` strings in unit test of `installExtension`.
7. `install` pure function with Windows `appdata` fixture (injected `existsFn`) writes into the chosen `%APPDATA%` path.

- [ ] **Step 2: Run tests to verify new tests fail**

Run: `node --test test/bridge.test.js`
Expected: FAIL — missing exports `checkVersion`, `pluginDirCandidates`, `findPluginDir`, `installExtension`.

- [ ] **Step 3: Implement version check in `callTool`/`status`, timeout cleanup, and `install` in `bin/atelier-skp.js`**

- `callTool`: after liveness check, `const v = checkVersion(status.version); if (!v.ok) throw new Error("extension " + status.version + " != CLI " + VERSION + " — run install and restart SketchUp"); if (v.warn) console.error(v.warn);`
- Timeout path per Task 1; ensure `fs.existsSync(inboxFile)` guard before unlink (extension may have just claimed it).
- `install` action: if `--dir` → `installExtension({dir})`; else detect `process.platform`, `os.homedir()`, `process.env.APPDATA`; `findPluginDir`; error with a hint to pass `--dir` when none found; call `installExtension`; print `"Installed extension to <target>\nRestart SketchUp to load Atelier Bridge."`.
- Export new functions.

- [ ] **Step 4: Run tests to verify it passes**

Run: `node --test test/bridge.test.js && ruby test/handler_test.rb && ruby -c extension/atelier_bridge.rb`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add bin/atelier-skp.js test/bridge.test.js
git commit -m "feat(cli): version check, timeout cleanup, cross-platform install"
```

---

### Task 6: `SKILL.md`, README, and end-to-end fake-extension integration

**Files:**
- Create: `SKILL.md`, `README.md`
- Modify: `test/bridge.test.js` (tool-list cross-check + end-to-end flow)
- Test: `test/bridge.test.js`

**Interfaces:**
- Consumes: all previous tasks.
- Produces: `test/bridge.test.js` parses tool names out of `SKILL.md` and compares with `TOOLS`; an end-to-end test drives CLI `status` → `call model.summary` → `call script.run` → `call view.screenshot` against a fake extension using Ruby-independent canned responses; `npm test` (or the script command) passes.

- [ ] **Step 1: Write failing tests**

1. Tool-list sync: `SKILL.md` exists, has YAML frontmatter with `name: atelier-sketchup` and a `description:`, mentions all six tool names, and its tool table/names equal `TOOLS`.
2. SKILL.md references only `node <skill-root>/bin/atelier-skp.js` invocation form (contains `bin/atelier-skp.js`) and no bare `atelier-skp ` command wording.
3. End-to-end: fake extension responds to `model.summary` (`{entities: 5}`), `script.run` (`{value:"ok", entitiesDelta:1}`), `view.screenshot` (`{path, bytes}`); CLI calls each in sequence against a fresh status; all exit 0 and outbox/inbox empty afterward; one request file observed with `expiresAt > now`.
4. README.md contains both macOS and Windows plugin paths and the manual checklist command block (checked as substrings: `Library/Application Support`, `APPDATA`, `Ctrl+Z`, `view.screenshot`).

- [ ] **Step 2: Run tests to verify they fail**

Run: `node --test test/bridge.test.js`
Expected: FAIL — `SKILL.md` missing.

- [ ] **Step 3: Write `SKILL.md` and `README.md`**

`SKILL.md` frontmatter:
```markdown
---
name: atelier-sketchup
description: Inspect and edit a live SketchUp model through the atelier file-drop bridge — model summary, entity inspection, atomic Ruby edits visible in the viewport, screenshots and saving. Use when the user wants changes made in SketchUp itself.
---
```
Sections:
- "Before you start": verify with `node <skill-root>/bin/atelier-skp.js status`; if dead, tell the user to install the extension (`node <skill-root>/bin/atelier-skp.js install`) and restart SketchUp; how to find `<skill-root>` (directory containing this SKILL.md).
- "Tools" table with all six names + args + returns, and rules: read before edit (`model.summary`, then `entities.list`/`entity.inspect`), one small `script.run` per logical edit, verify with `model.summary`, screenshot when useful; timeout means re-read summary before retrying; destructive edits need explicit user consent; never promise code compliance.
- "Ruby recipes" (each a short snippet the agent can adapt, using mm→inch conversion): units (`def mm(v); v.to_f / 25.4; end` style floats — in SketchUp Ruby `3000.mm` works natively; note `Length` helpers), wall box group with face + pushpull + tag/material, component definition + instance, dimension, reading names/bounds. Use SketchUp's built-in `.mm` extension for numbers; for arrays convert with `.mm`.
- "Traps": internal inches; `script.run` already wraps `start_operation` (don't nest); `model.entities.clear!`/deleting large sets needs consent; scripts return a short value (`inspect` capped 2000); untitled models need `path` to save; shared component definitions edit every instance (`shared:true` in tool output); undo is one Cmd/Ctrl+Z per `script.run`.

`README.md`: what it is, install on macOS (`~/Library/Application Support/SketchUp 20xx/SketchUp/Plugins`) and Windows (`%APPDATA%\SketchUp\SketchUp 20xx\SketchUp\Plugins`), or `install`; usage examples; manual acceptance checklist (install, restart, status, add 3000×200×2700 mm wall group via `script.run`, visible in viewport, one undo removes it, screenshot PNG, save .skp) with `[ ]` boxes for macOS and Windows; tests command; honest limitations (SketchUp must be open, desktop GUI only, one active bridge).

- [ ] **Step 4: Run full suite to verify all pass**

Run: `npm test` (or `node --test test/*.test.js && ruby test/handler_test.rb && ruby -c extension/atelier_bridge.rb`)
Expected: all PASS, `Syntax OK`.

- [ ] **Step 5: Commit**

```bash
git add SKILL.md README.md test/bridge.test.js
git commit -m "docs: portable SKILL.md, README and tool-list sync test"
```

---

## Self-review notes (for the implementer)

- Run `npm test` before every commit; Node tests spawn the real CLI against a temp state dir only (never `~/.atelier-sketchup`).
- The two manual checks left for a human with SketchUp installed: macOS and Windows acceptance checklists in `README.md` (verifying real Ruby API names, Plugins folder casing, `write_image` with Windows paths).
- Do not add features outside the spec: no HTTP/MCP transport, no generic patch schema, no other apps.
