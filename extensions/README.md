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

## SillyTavern

SillyTavern extensions are JavaScript for a browser and do not run here. The
nearest equivalents: `extensionSettings` → `api.store`; `chatMetadata` →
`api.chat.metadata`; `setExtensionPrompt` and `generate_interceptor` → the
`prompt.build` hook; `generateQuietPrompt` → `api.generate`; event types →
`api.events.on`; `macros.register` → `api.macros.add`; slash commands and quick
replies → `api.actions.add`.
