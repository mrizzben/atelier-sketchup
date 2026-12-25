# Atelier SketchUp bridge

A portable coding-agent skill that lets an agent inspect and edit the
SketchUp model you have open, visible in the viewport as it happens. It is a
file-drop bridge: a small SketchUp Ruby extension polls a state directory and
runs one atomic Ruby operation per request; a zero-dependency Node CLI hides
the protocol.

- Skill instructions for agents: [`SKILL.md`](SKILL.md)
- CLI: `bin/atelier-skp.js` (Node 20+, no dependencies)
- SketchUp extension: `extension/atelier_bridge.rb` (Ruby stdlib only, macOS and Windows, SketchUp 2021+)

No ports, no network, no gems. State lives in `~/.atelier-sketchup/`.

## Install

Copy `extension/atelier_bridge.rb` into SketchUp's `Plugins` folder, or let the
CLI find the newest SketchUp install:

```
node <skill-root>/bin/atelier-skp.js install
```

Plugin folders:

- macOS: `~/Library/Application Support/SketchUp 20xx/SketchUp/Plugins`
- Windows: `%APPDATA%\SketchUp\SketchUp 20xx\SketchUp\Plugins`

Use `--dir <path>` for custom installs. Restart SketchUp after installing. The
extension starts automatically and adds `Extensions → Atelier Bridge → Restart`.

## Usage

```
node <skill-root>/bin/atelier-skp.js status
node <skill-root>/bin/atelier-skp.js tools
node <skill-root>/bin/atelier-skp.js call model.summary '{}'
node <skill-root>/bin/atelier-skp.js call entities.list '{"type":"Group","limit":20}'
node <skill-root>/bin/atelier-skp.js call entity.inspect '{"id":"10"}'
node <skill-root>/bin/atelier-skp.js call script.run '{"label":"Wall","ruby":"..."}'
node <skill-root>/bin/atelier-skp.js call view.screenshot '{"path":"/tmp/shot.png"}'
node <skill-root>/bin/atelier-skp.js call model.save '{"path":"/path/to/model.skp"}'
```

Pass absolute paths for `view.screenshot` and `model.save`; relative paths
resolve inside SketchUp's working directory, not your shell.

`status` reports the heartbeat, PID, model title and path, and exits 1 when the
extension is not running. `call` prints the response JSON and exits 1 on
`ok:false` or timeout; `--timeout <seconds>` overrides the default 30 s. A
timeout does not cancel Ruby already running in SketchUp — re-read
`model.summary` before retrying.

## Tests

```
npm test
```

This runs the Node CLI/protocol tests against a fake extension, the Ruby
handler/poller tests with stubbed SketchUp objects, and a Ruby syntax check.

## Manual acceptance checklist

Run once on macOS and once on Windows with a real SketchUp install.

macOS:

- [ ] `node bin/atelier-skp.js install` copies the extension and prints the target path; restart SketchUp
- [ ] `node bin/atelier-skp.js status` reports the live model within 0.3 s
- [ ] `node bin/atelier-skp.js call model.summary '{}'` returns compact JSON in under 1 s
- [ ] `call script.run` creates a 3000×200×2700 mm wall group and it is visible in the viewport immediately
- [ ] One Cmd+Z removes the whole wall script in one undo
- [ ] `call view.screenshot '{"path":"..."}'` writes a PNG (accepts `/` or `\` paths)
- [ ] `call model.save '{"path":"..."}'` writes the `.skp`

Windows:

- [ ] `node bin/atelier-skp.js install` copies the extension into `%APPDATA%\SketchUp\SketchUp 20xx\SketchUp\Plugins`; restart SketchUp
- [ ] `node bin/atelier-skp.js status` reports the live model within 0.3 s
- [ ] `node bin/atelier-skp.js call model.summary '{}'` returns compact JSON in under 1 s
- [ ] `call script.run` creates a 3000×200×2700 mm wall group and it is visible in the viewport immediately
- [ ] One Ctrl+Z removes the whole wall script in one undo
- [ ] `call view.screenshot '{"path":"..."}'` writes a PNG (accepts `/` or `\` paths)
- [ ] `call model.save '{"path":"..."}'` writes the `.skp`

## Limitations

- SketchUp must be open in its desktop GUI; there is no headless mode.
- One active bridge at a time: a second SketchUp instance stays passive until
  the owner's heartbeat is stale (over 3 seconds).
- Ruby cannot be interrupted mid-script, so a CLI timeout leaves the edit
  ambiguous until you re-read the model.
- Geometry results are not code, permit or compliance advice.
