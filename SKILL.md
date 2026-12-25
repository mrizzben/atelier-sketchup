---
name: atelier-sketchup
description: Inspect and edit a live SketchUp model through the atelier file-drop bridge — model summary, entity inspection, atomic Ruby edits visible in the viewport, screenshots and saving. Use when the user wants changes made in SketchUp itself.
---

# Atelier SketchUp bridge

Drive the SketchUp model the user has open on screen. SketchUp stays the source
of truth: this skill reads it, edits it atomically with Ruby, and verifies the
result. It does not replace SketchUp's own model.

Invoke the CLI as `node <skill-root>/bin/atelier-skp.js …` on macOS and Windows.
`<skill-root>` is the directory containing this `SKILL.md`.

## Before you start

1. Check the bridge is alive:

   ```
   node <skill-root>/bin/atelier-skp.js status
   ```

   Exit 0 means SketchUp is running with a fresh heartbeat. Exit 1 means the
   bridge is dead: tell the user to install the extension with
   `node <skill-root>/bin/atelier-skp.js install` and restart SketchUp (or copy
   `extension/atelier_bridge.rb` into SketchUp's `Plugins` folder).
2. Read the model before changing it (`model.summary`, then `entities.list` or
   `entity.inspect` as needed).
3. One small `script.run` per logical edit. Verify with `model.summary` after
   each edit; take a screenshot when it helps the user see the result.

## Tools

| Tool | Args | Returns |
|------|------|---------|
| `model.summary` | `{}` | Counts (`entities`, `faces`, `edges`, `groups`, `instances`, `tags`, `materials`, `pages`), recursive `bounds_mm`, `title`, `path`, `sketchup_version`, `selection`, `truncated` |
| `entities.list` | `{"type"?, "tag"?, "depth"?: 1, "offset"?: 0, "limit"?: 50}` | Rows `{id, type, name, tag, bounds_mm, shared}`; `depth` 1 = root only, 0 = unlimited; limit caps at 500 |
| `entity.inspect` | `{"id": "pid1/pid2"}` | Type, name, tag, material, bounds mm, child counts, definition name, `shared`, attribute dictionaries |
| `script.run` | `{"ruby": "...", "label"?: "..."}` | `{value, entitiesDelta}` — Ruby runs in one undoable SketchUp operation |
| `view.screenshot` | `{"path", "width"?: 1200, "height"?: 800}` | `{path, bytes}` |
| `model.save` | `{"path"?}` | `{saved, path}` — omitted path saves an already-named model; a path is required for an untitled model |

Rules:

- Read before edit: `model.summary` first, then `entities.list` or
  `entity.inspect` for the part you will change.
- IDs are persistent-id paths from the model root (`"10"`, `"10/103"`, `"11/201"`).
  `shared: true` means the entity lives in a component definition used
  elsewhere; edits affect every instance.
- A timeout (`timed out … may still have run`) does not cancel a running Ruby
  script: re-read `model.summary` before retrying.
- Destructive edits (clearing entities, deleting large sets, overwriting a
  saved file) need explicit user consent.
- Never present geometry as code, permit or compliance approval.
- Responses are capped to keep context small (script value 2000 chars, list 50
  rows by default). Return a short value from scripts.

## Ruby recipes

SketchUp's internal unit is inches. Ruby numbers ending in `.mm` convert to
inches (`3000.mm`); arrays and computed values use `v.to_f / 25.4`.

Units and reading the model:

```ruby
mm = ->(v) { v.to_f.mm }
"#{model.title}: #{model.entities.length} top-level, path=#{model.path.inspect}"
```

A wall box as a group, with tag and material:

```ruby
w, d, h = 3000.mm, 200.mm, 2700.mm
pts = [[0, 0, 0], [w, 0, 0], [w, d, 0], [0, d, 0]].map { |a| Geom::Point3d.new(*a) }
group = model.entities.add_group
face = group.entities.add_face(pts)
face.reverse! if face.normal.z < 0
face.pushpull(h)
group.name = "Wall"
layer = model.layers["A-Wall"] || model.layers.add("A-Wall")
group.layer = layer
mat = model.materials["Wall"] || model.materials.add("Wall")
group.material = mat
{ id: group.persistent_id, size: group.bounds.diagonal.to_mm.round(0) }
```

Component definition and instance:

```ruby
defn = model.definitions["Door"] || model.definitions.add("Door")
f = defn.entities.add_face([[0, 0, 0], [900.mm, 0, 0], [900.mm, 2100.mm, 0], [0, 2100.mm, 0]])
f.pushpull(50.mm)
inst = model.entities.add_instance(defn, Geom::Transformation.new([0, 0, 0]))
inst.name = "Door 1"
inst.persistent_id
```

Dimension:

```ruby
dim = model.entities.add_dimension_linear(
  [0, 0, 0], [3000.mm, 0, 0], [0, 0, 500.mm]
)
dim.text = "3000 mm"
```

Read names and bounds of what you just made:

```ruby
target = model.entities.grep(Sketchup::Group).find { |g| g.persistent_id == 10 }
b = target.bounds
{ name: target.name, tag: target.layer&.name, min_mm: b.min.to_a.map { |v| v.to_mm.round(1) },
  max_mm: b.max.to_a.map { |v| v.to_mm.round(1) } }
```

Adapt these to the user's model; do not assume empty models or default tags.

## Traps

- **Internal units are inches.** Convert millimetres with `.mm` or `/ 25.4`.
- **Undo is one operation per `script.run`.** The tool already wraps
  `start_operation`/`commit_operation`; do not nest them.
- **`model.entities.clear!` or mass deletion** requires explicit user consent.
- **Script values are capped at 2000 chars** (`inspect` of the return value).
  Return a small hash or string, not entity collections.
- **Untitled models need `path`** when calling `model.save`. A model with a
  path saves to that path and refuses to overwrite a different file.
- **Shared component definitions** (`shared: true`) change every instance when
  edited.
- **Timeout is ambiguous**: the script may still commit. Re-read
  `model.summary` before retrying.
- **Use absolute paths** for `view.screenshot` and `model.save` (`path`).
  Relative paths resolve inside SketchUp's working directory (often `/` on
  macOS or the install directory on Windows), not your shell's cwd.
- **Nested bounds are reported in model space** (accumulated group/instance
  transforms); `model.summary` bounds are model bounds in mm.
- The extension must be running in an open SketchUp window; the bridge does
  not start SketchUp.
