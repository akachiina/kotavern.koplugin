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

The API is documented in
[`docs/extension-api.md`](../docs/extension-api.md) of the repository. Working
examples:

| Extension | Shows |
|---|---|
| `extensions/memory` (bundled) | prompt hook, events, background requests, screen, service |
| `examples/dice` | kit screen, macro, reply hook, per-chat storage, translations |
| `extensions/translator` (bundled, off) | input and display hooks, message action, settings form |
| `examples/azure-provider` | a new API type |
| `examples/scene` (experimental) | chat mode drawn on a canvas, assets |

`examples/` is not part of the release package: copy a folder to the device
and install it from its `manifest.json`.

Check manifests with `python3 tools/check_extensions.py`.

## SillyTavern

SillyTavern extensions are JavaScript for a browser and do not run here. The
nearest equivalents: `extensionSettings` → `api.store`; `chatMetadata` →
`api.chat.metadata`; `setExtensionPrompt` and `generate_interceptor` → the
`prompt.build` hook; `generateQuietPrompt` → `api.generate`; event types →
`api.events.on`; `macros.register` → `api.macros.add`; slash commands and quick
replies → `api.actions.add`.
