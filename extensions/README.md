# KOTavern extensions

An extension adds features to KOTavern with a folder holding a `manifest.json`
and a Lua entry file. This folder has the bundled ones; installed ones live in
`<data>/kotavern/extensions/<id>/`.

> **Trust model.** An extension is plain Lua loaded in-process. There is no
> sandbox: it can read and write files and make requests with the same rights
> as the plugin. Install only code you trust.

## Installing

Settings → Extensions → **＋ Install**:

- a GitHub repository (`owner/name` or `owner/name@tag`) or a ZIP address;
- a ZIP file on the device;
- a folder (pick its `manifest.json`).

The archive holds `manifest.json` at its root or inside a single folder. An
installed extension starts disabled. Removing it deletes its folder and its
settings. **Safe mode** (same menu) loads only the bundled extensions.

## Writing one

The bundled extensions are the reference:

| Extension | Shows |
|---|---|
| `memory` | prompt hook, events, background requests, screen, service |
| `translator` (off by default) | input and display hooks, message action, settings form |
| `claude`, `gemini`, `textgen` | new API types |

### A collapsible Book bar (theme API v3)

Tap the arrow above the actions to hide them; tap the remaining strip to
bring them back. The reader menu under **Tools → KOTavern** also offers the
toggle, writing, regeneration and continuation, even when no strip is visible.
Each new Book session starts expanded.

Start with a copy of the standard bar. Change the optional compact layout just
like the expanded layout, then pass the result as your theme's `book.bar`:

```lua
local bar = api.themes.defaults("bar")
bar.collapsed_height = 28
bar.collapsed = {
    cols = { "1fr", "25%", "1fr" }, rows = { "1fr" },
    areas = { { ".", "bar_toggle", "." } },
    style = { bar_toggle = { role = "tiny", edge = "frame" } },
}
```

Heights are design units. Use **0** to hide the entire strip (as in Manuscript),
or **24** through the expanded height for a visible strip. Keep `write`, `menu`
and `bar_toggle` in the expanded layout and `bar_toggle` in a visible compact
layout. In a Lua `draw(b)` callback, use `b.collapsed` and draw each control with
`b.slot(name, x, y, width, height, style)`: the painted and tappable areas
stay together. See Teatro for a compact grid and Dossiê for a callback.
Older bars work unchanged; the host provides their toggle and compact handle.
The host always handles the state change and repagination.

## SillyTavern

SillyTavern extensions are JavaScript for a browser and do not run here. The
nearest equivalents: `extensionSettings` → `api.store`; `chatMetadata` →
`api.chat.metadata`; `setExtensionPrompt` and `generate_interceptor` → the
`prompt.build` hook; `generateQuietPrompt` → `api.generate`; event types →
`api.events.on`; `macros.register` → `api.macros.add`; slash commands and quick
replies → `api.actions.add`.
