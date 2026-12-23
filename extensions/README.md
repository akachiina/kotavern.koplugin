# KOTavern extensions

An extension adds features to KOTavern with a folder holding a `manifest.json`
and a Lua entry file. This folder has the bundled ones; installed ones live in
`<data>/kotavern/extensions/<id>/`.

> **Trust model.** An extension is plain Lua loaded in-process. There is no
> sandbox: it can read and write files and make requests with the same rights
> as the plugin. Install only code you trust.

## Installing

Settings → Extensions → **＋ Install**:

- an explicit HTTPS address of the prepared ZIP package;
- a ZIP file on the device;
- a folder (pick its `manifest.json`).

The archive holds `manifest.json` at its root or inside a single folder. An
installed extension starts disabled. Removing it deletes its code folder and global settings; conversation/message
metadata and managed resources are preserved. **Safe mode** (same menu) loads only the bundled extensions.

## Updating

Open an installed extension → Distribution. Check for updates if the author
provides an update index, or update from a ZIP or folder. The index explicitly
identifies the prepared ZIP; a repository link is never used to guess it.
The manager validates package identity, version and API compatibility before
replacing it. Settings, data and activation preferences survive updates.
Alternative indices require confirmation. Included extensions update with KOTavern.
README and CHANGELOG can be read offline in the manager.

## Writing one

Start with the [developer quickstart](GETTING_STARTED.md). Then use the
[API v3 reference](API.md), [UI reference](UI.md), [theme reference](THEMES.md)
and [installable SDK examples](../sdk/README.md). These describe the public
contracts; reading KOTavern's implementation is not required.


| Extension | Shows |
|---|---|
| `memory` | prompt hook, events, background requests, screen, service |
| `translator` (off by default) | input and display hooks, message action, settings form |
| `claude`, `gemini`, `textgen` | new API types |
| `luathemes` | experimental List and Book themes, grids, bar, HUD |
| `visual_novel` | custom conversation mode, actor presentation, canvas, tools |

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

### Presentation

Labels registered with actions, screens, or themes are literal strings by
default. Set `translate_label`, `translate_title`, or `translate_name` to
`true` respectively and pass the untranslated message ID to resolve the
extension's locale as the language changes. Translate text built inside a
screen or callback with `api.t` directly.

A custom chat mode registers with `api.modes.register{ id, title, open,
changed, close }`. The host calls `open(path)` on entering the mode for a
conversation, `changed(path, options)` while it is active, and
`close(path, reason)` when leaving it. The optional `leave` callback is an
alias for `close`; prefer one, not both. Use `forget(path)` for deletion
notifications instead (including a nil path for deleting all chats). A mode
can open its own contributed screen with `api.screens.open`; navigation
outside its presentation ends the mode. The regular List and Book modes
remain available.

The bundled Lua Themes demonstrate declarative layouts and Lua callbacks in
both List and Book. `api.themes.grid(spec)` compiles a List message grid;
`api.themes.surface("bar", spec)` or `api.themes.surface("hud", spec)`
compiles a Book surface, allowing Lua to decorate the result. Call
`api.themes.invalidate()` when theme data changes, not during painting. An
open Book uses its normal debounced update; identical HTML is not reopened.

Bundled extension icon sources and licenses are listed in [Icon credits](../assets/icon-licenses/README.md).
