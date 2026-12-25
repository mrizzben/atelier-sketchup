# SketchUp coding-agent skill + file-drop bridge — design

## Intent and why

Architects and designers using SketchUp should be able to ask their coding
agent (Claude Code, Codex, pi, opencode, any agent that reads a `SKILL.md` and
can run shell commands) to inspect and change the live SketchUp model, and see
the result on screen as it happens.

This is the first of the external BIM/CAD bridges under the `atelier` idea
(store intent, derive everything, make every edit atomic). SketchUp is first
because its Ruby API is the most agent-friendly. Revit and ArchiCAD follow the
same bridge protocol later; nothing here is SketchUp-specific except the
extension.

SketchUp remains the source of truth while the bridge is active. We are not
porting atelier's intent model into SketchUp.

## Goals

- A portable skill folder: `SKILL.md` + `bin/atelier-skp.js` + `extension/atelier_bridge.rb`.
- Agent can read a compact model summary, inspect one entity, run one atomic
  Ruby edit inside the live model, save, and optionally take a viewport image.
- Every edit appears in the SketchUp viewport immediately and undoes as one
  operation.
- Same install and behaviour on **macOS and Windows 10/11** (SketchUp 2021+),
  from any agent shell (POSIX sh, Git Bash, PowerShell, cmd), by always
  invoking the CLI as `node <skill>/bin/atelier-skp.js`.
- Works offline, no ports, no dependencies (Node 20+ CLI, Ruby stdlib only
  in the extension).
- Responses are small by default so an agent's context is not flooded.

## Non-goals

- No MCP server yet. The same tool registry is the seam for an HTTP/MCP
  transport later.
- No Revit, ArchiCAD, Rhino, Blender bridges in this version.
- No wall/slab/room intent layer inside SketchUp — native SketchUp entities
  and Ruby API are the interface.
- No headless SketchUp, no collaboration, no marketplace packaging.
- No SketchUp gems or third-party extensions.

## Anti-goals

- Fails if the agent has to be told file paths or dialects per harness.
- Fails if a failed script leaves a half-edited model.
- Fails if a summary response can dump thousands of entities.
- Fails if the user has to open a firewall prompt or find a port.

## Constraints

- Ruby code only runs inside a running SketchUp process. The extension must not
  block SketchUp's UI thread: the poller runs on `UI.start_timer` every 150 ms
  and returns immediately.
- SketchUp internal lengths are inches; mm conversions belong in the skill
  recipes and in summary/bounds output.
- SketchUp bundles varying Ruby versions (2.7+). Use stdlib `json` only, avoid
  newer syntax.
- One SketchUp model is active at a time; the bridge operates on
  `Sketchup.active_model` and errors clearly if none.
- File drops are the transport; writes are atomic (write `.tmp` next to the
  target, then rename) so neither side ever reads a partial file. Windows
  `rename` fails if the destination exists (unlike POSIX), so the shared
  write helper unlinks an existing destination immediately before renaming;
  both CLI and extension use the same helper.
- Cross-platform filesystem: resolve home as `os.homedir()` in Node and
  `ENV['USERPROFILE'] || ENV['HOME'] || Dir.home` in Ruby; accept both `/` and
  `\` in paths passed to tools; never rely on file mtimes for ordering (NTFS
  resolution), order inbox requests by their lexically sortable id; treat
  lock-owner liveness as `status.json` age < 3 s rather than probing the pid
  (pid probes are unreliable on Windows).

## Approaches considered

**A. HTTP bridge + CLI.** Extension opens `127.0.0.1:<port>`, CLI sends JSON.
Closest to atelier's registry and supports push events later. Cost: ports,
firewall prompts on Windows/macOS, socket code inside SketchUp (reported
finicky on the SketchUp forum). Rejected for v1.

**B. Wrap an existing SketchUp MCP bridge** (`mhyrr/sketchup-mcp`,
`Shattenjagger/sketchup-mcp-bridge`), write only the skill. Least code, but we
inherit an unknown third-party tool surface, bugs, and a Node MCP runtime.
Rejected.

**C. File-drop bridge (chosen).** Extension polls `~/.atelier-sketchup/inbox`,
CLI hides it behind one command. No network, cross-platform, easiest to reason
about and test. Cost: ~150 ms added latency and a heartbeat file to detect a
dead extension. Chosen: visible edits are indistinguishable from instant, and
the transport can be swapped for A later without changing the skill's tools.

## The parts, as built

### Repo layout

```
atelier-sketchup/
  SKILL.md                       # portable agent instructions + frontmatter
  README.md                      # install for humans
  bin/atelier-skp.js             # Node 20+, zero deps, run via `node`
  extension/atelier_bridge.rb    # single-file SketchUp extension
  test/bridge.test.js            # CLI/protocol tests against a fake extension
  test/handler_test.rb           # Ruby handler tests with stubbed Sketchup
  docs/superpowers/specs/...     # this file
```

The repo root *is* the skill folder, so installing the skill for any harness is
copying/symlinking the folder. Agents always call the CLI as
`node <skill-root>/bin/atelier-skp.js …`, which avoids PATH shims and works
identically in POSIX sh, Git Bash, PowerShell and cmd; SKILL.md documents the
optional shell alias for humans.

New sibling folder: `/Users/rizz/codebase/atelier-sketchup`, its own git repo.

### Bridge state directory

Fixed at `~/.atelier-sketchup/` for both the extension and the CLI: SketchUp is
launched from Finder / the Start Menu and does not see shell env vars, so an
env-var override would make the CLI and extension disagree. Tests pass a
temporary home to both sides directly (`--home` on the CLI, a constructor arg
on the extension handler); the production extension always uses `~/.atelier-sketchup/`:

- `inbox/<id>.json` — one request, written by the CLI
- `outbox/<id>.json` — one response, written by the extension
- `status.json` — heartbeat rewritten every tick:
  `{ "version", "pid", "modelTitle", "modelPath", "updatedAt" }`
- `bridge.lock` — `{ "pid", "startedAt" }`; only the lock owner polls the
  inbox. If `status.json` is missing or older than 3 s (heartbeat liveness, not
  a pid probe), another running SketchUp instance takes the lock over (single
  active bridge; a second instance goes passive and shows "bridge owned by pid
  N" in its menu/status).

Request envelope:

```json
{ "id": "20261225-141233-a1b2", "tool": "model.summary", "args": {},
  "expiresAt": 1798170153000 }
```

`expiresAt` is epoch ms = send time + the CLI timeout. The extension never
executes a request whose `expiresAt` has passed: it writes an error response
`{"ok":false,"error":"request expired before execution"}` and removes the
request. The CLI on timeout removes its still-pending request file and exits 1
with a message to re-read `model.summary` before retrying: a script that had
already started in SketchUp cannot be interrupted (Ruby cannot be aborted
mid-script) and may still commit. Timing out is not a guarantee the edit did
not happen.

Response envelope (success):

```json
{ "id": "...", "ok": true, "result": { ... } }
```

Response envelope (failure):

```json
{ "id": "...", "ok": false, "error": "human message", "backtrace": ["..."] }
```

`backtrace` is capped at 5 lines.

### Tool set (6 tools)

Names follow atelier's dotted style.

Scope rule for all three read tools: counts and bounds are recursive through
groups and component instances (instance-expanded, so a definition used 10
times counts 10 times). A traversal guard stops at 50 000 visited entities and
returns `"truncated": true` with the counts so far instead of blocking
SketchUp's UI thread indefinitely.

1. `model.summary` — counts (`entities`, `faces`, `edges`, `groups`,
   `instances`, `tags`, `materials`, `pages`), recursive bounds in mm, model
   path, title, SketchUp version, selection count, `truncated`. Compact.
2. `entities.list` — args `{ "type"?, "tag"?, "depth"?: 1, "offset"?: 0,
   "limit"?: 50 }`. `depth` = how many levels of group/instance nesting to
   descend (1 = top level only, 0 = unlimited up to the traversal guard). Rows:
   `{ "id": "pid1/pid2", "type", "name", "tag", "bounds_mm", "shared" }`.
   The id is a `/`-separated path of `persistent_id`s from the model root; for a
   component instance's children the path continues into the definition and
   `shared` is true (the same definition is instanced elsewhere; edits affect
   every instance). Default limit 50, hard cap 500.
3. `entity.inspect` — args `{ "id": "pid1/pid2" }`, same id form. Returns
   type, name, tag, material, bounds mm, child counts, definition name,
   `shared`, attribute dictionaries (capped at 1000 chars each, 10 dictionaries).
   Errors clearly if not found or ambiguous.
4. `script.run` — args `{ "ruby": "...", "label"?: "..." }`. Evaluates the
   Ruby snippet against `Sketchup.active_model` inside
   `model.start_operation(label || "Atelier", true)`; result is
   `commit_operation` on success, `abort_operation` on any exception. Returns
   `{ "value": capped_inspect, "entitiesDelta" }`. `value` is capped at 2000
   chars. The skill instructs scripts to return a short value. This is the
   primary write tool; it avoids reimplementing walls/components as JSON ops.
5. `view.screenshot` — args `{ "path", "width"?: 1200, "height"?: 800 }`.
   Uses `active_view.write_image`; returns `{ "path", "bytes" }`.

Plus `model.save` — args `{ "path"? }`. Calls `model.save` when the model has a
path, or `model.save(path)` when a path is given (only allowed when the model
is untitled or the path matches; never silently overwrites a different existing
file). It is the fifth operational tool — keep the tool registry list as the
single place both extension and SKILL.md enumerate tools.

Registry count is 6 names including `model.save`; tests assert the exported
tool list matches SKILL.md's list.

### Extension behaviour

- Single file, copied into SketchUp's `Plugins/` folder; auto-starts on load
  and adds a menu item `Extensions → Atelier Bridge → Restart` (same menu on
  macOS and Windows) for when the user copies a new version.
- `UI.start_timer(0.15, true)` tick: write heartbeat if changed/stale; process
  pending inbox files in id order (all present, capped at 20 per tick); write
  response atomically; delete request.
- `UI.start_timer(0.15, true)` in SketchUp on both platforms runs on the UI
  thread; the tick does no waiting or polling loops of its own.
- Any handler exception becomes an error envelope for that request; the poller
  continues. Bad JSON gets an error envelope keyed by filename.
- `script.run` gets the model from `Sketchup.active_model`, uses a clean
  top-level-ish binding where `model` refers to the active model, and wraps in
  an operation. It refuses to run when `Sketchup.active_model` is nil.
- Handler logic lives in `AtelierBridge::Handler#handle(request)` returning a
  Hash envelope, with Sketchup calls behind small helpers, so it can be unit
  tested with stubs outside SketchUp.

### CLI (`atelier-skp.js`)

Run as `node <skill-root>/bin/atelier-skp.js <command> …` on macOS and Windows.

```
node bin/atelier-skp.js status                 # heartbeat age, pid, model title; exit 1 if stale/dead
node bin/atelier-skp.js call <tool> [json] [--timeout 30] [--home DIR]
node bin/atelier-skp.js install [--dir DIR]    # copy extension into newest detected SketchUp Plugins dir
node bin/atelier-skp.js tools                  # list the six tool names
```

- `call` writes the request atomically, polls for the outbox file every 30 ms,
  prints the response JSON and exits 0 on `ok:true`, 1 on `ok:false` or timeout.
  On a response it removes the response file. On timeout it removes its own
  pending request (if still in the inbox) and prints the "may still have run,
  re-read summary" warning.
- If `status.json` is missing or older than 3 s, `call` fails immediately with
  the install hint instead of waiting for the timeout.
- Version check: `call` compares the CLI's version with `status.version`; on a
  major mismatch it exits 1 with "extension 1.x != CLI 2.x — run install and
  restart SketchUp" without sending the request. Same major, different minor
  is allowed and prints a one-line warning on stderr.
- Timeout default 30 s, override with `--timeout`; `--home` is for tests and
  unusual setups.
- `install` finds SketchUp plugin directories under the standard locations
  and picks the newest version, copies the extension, prints the path and
  "restart SketchUp":
  - macOS: `~/Library/Application Support/SketchUp 20*/SketchUp/Plugins`
  - Windows: `%APPDATA%\SketchUp\SketchUp 20*\SketchUp\Plugins`
  `--dir` overrides for unusual installs (SketchUp Make, custom paths). It
  never modifies anything else. Directory discovery is a pure function taking
  `{ platform, home, appdata }` so Windows resolution is unit-testable on macOS.
- Node 20+, only `node:fs`, `node:path`, `node:os`, `node:crypto`.
- CLI arguments come from `process.argv` and stdout is plain JSON on both
  platforms; no ANSI codes in non-TTY output so PowerShell/cmd handles it.

### SKILL.md

Plain markdown, portable frontmatter (`name`, `description`). Sections:

- when to use it and how to verify the bridge is alive (`node <skill-root>/bin/atelier-skp.js status`);
- the six tools with one-line contracts, plus the rule: read before edit, one
  small script per edit, then `model.summary` to verify; screenshot when useful;
- Ruby recipes tested against SketchUp API patterns: mm→SketchUp units,
  creating a wall as a group with faces + pushpull, adding tags/materials,
  component definitions/instances, adding dimensions, reading entity ids;
- traps: inches, face orientation, `start_operation` is already handled by
  `script.run`, never `model.entities.clear!` without explicit user consent,
  return a short value, large loops, `model.save` needs a path when untitled;
- safety: confirm before deleting large parts, save before destructive edits,
  never present results as code/permit compliance;
- what to do when the extension is not running, and the CLI path fallback when
  `atelier-skp` is not installed; the exact `node <skill-root>/bin/atelier-skp.js`
  form is the only documented invocation (same on macOS and Windows).

### Tests

- `test/handler_test.rb` (Ruby stdlib minitest if present; else plain ruby
  assert script): `model.summary` shape on a stub model, `script.run` success
  commits and failure aborts, unknown tool error, response capping, atomic
  envelope shape, `model.save` rules.
- `test/bridge.test.js` (`node --test`): CLI `call` round trip against a fake
  extension loop (Node script using the same file protocol), timeout, dead
  bridge message, atomic write, `tools` output matches SKILL.md list,
  `install` with `--dir`, and plugin-dir discovery for both macOS and Windows
  fixtures (`%APPDATA%` path).
- `ruby -c extension/atelier_bridge.rb` in the test run.
- Manual SketchUp acceptance checklist in README, run once on macOS and once on
  Windows: install, restart, `status` shows model, `script.run` adds a
  3000×200×2700 mm wall group, visible in viewport, one Cmd/Ctrl+Z removes it,
  `view.screenshot` writes a PNG, `save` writes the `.skp`.

## Acceptance criteria

On a running SketchUp with a new model:

1. `node bin/atelier-skp.js status` reports the live model within 0.3 s.
2. `node bin/atelier-skp.js call model.summary '{}'` returns compact JSON in < 1 s.
3. `node bin/atelier-skp.js call script.run '{"label":"Test wall","ruby":"..."}'` creates
   the wall; it is visible immediately; one undo reverts the whole script.
4. A failing script returns `ok:false` and leaves the model unchanged.
5. `node bin/atelier-skp.js call view.screenshot '{"path":"..."}'` writes a PNG
   (path accepted with either `/` or `\`).
6. Tests pass with Node 20+ (`node --test`) and plain Ruby (`ruby test/...`),
   on macOS and Windows.
7. Manual acceptance checklist passes on one macOS and one Windows SketchUp
   install.

## Decisions already made

- Approach C (file-drop) over A (HTTP) and B (existing MCP bridge).
- `script.run` over a JSON patch schema for edits: native SketchUp Ruby is the
  interface; a schema would duplicate SketchUp.
- New sibling repo `atelier-sketchup`; repo root is the skill.
- Node CLI, Ruby stdlib extension, zero dependencies.
- Tool registry is a single list, mirrored in SKILL.md and asserted in tests.
- Single active bridge via `bridge.lock`; a second SketchUp instance is passive
  and takes over only when the owner dies.
- Expiring requests (`expiresAt`); expired requests never execute; CLI timeout
  is documented as ambiguous, not a cancel.
- Fixed `~/.atelier-sketchup/` state dir (no env override in production);
  temp home only in tests.
- Read tools are recursive with an instance-path id (`pid1/pid2`) and a 50 000
  entity traversal guard; `shared` flags definition-shared children.
- CLI checks extension major version.
- Windows is a first-class target: identical skill and CLI invocation (`node
  <skill>/bin/atelier-skp.js`), `%APPDATA%` plugin discovery, unlink-before-rename
  atomic writes, id ordering instead of mtimes, heartbeat-based lock liveness,
  no ANSI in non-TTY output.

## What's left to the builder

- Exact SketchUp Ruby API names for persistent-id lookup and entity listing
  (verify against `ruby.sketchup.com` on a real install); stub tests cover
  logic, the manual checklist covers the API calls.
- Undo labels, menu wiring, and the untitled-model save rule details.
- Whether `view.screenshot` needs `UI.refresh` first for a current frame.
- First manual run on Windows: plugin folder casing (`SketchUp\SketchUp 20xx\SketchUp\Plugins`
  varies by version), Ruby `JSON` require, and screenshot path handling with
  backslashes.
