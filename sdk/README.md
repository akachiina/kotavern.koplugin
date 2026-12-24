# KOTavern extension SDK (experimental API v3)

No separate runtime, build tool, or dependency is required. Create a folder
with manifest.json and init.lua, then install it from KOTavern's Extensions
manager. The plugin runs LuaJIT (Lua 5.1 semantics).

- [Start here](../extensions/GETTING_STARTED.md)
- [Complete API reference](../extensions/API.md)
- [UI components, canvas and navigation](../extensions/UI.md)
- [Experimental List and Book themes](../extensions/THEMES.md)

## Installable examples

| Folder | What it demonstrates |
|---|---|
| [reading_note](examples/reading_note/) | A per-conversation note with native editing with optional context, Book overlays, read-only viewing, manifest preferences and optional prompt injection. No model required. |
| [conversation_inspector](examples/conversation_inspector/) | Read-only actor/message snapshots, display transformations, native conversation commands, nested immersive screens and host typography. |

Copy the folder or ZIP it, install from a folder/ZIP, and explicitly enable
it. These examples are **not** loaded by default or installed as bundled
extensions. Do not copy the private implementation files of KOTavern.

See the API reference for extension-owned conversations, contextual menus, and
revision-checked Library editing. The bundled experimental Character Studio
is a real consumer of those contracts.

Feature-detect additive capabilities with api.has or api.features() and
provide a useful fallback when an older v3 host lacks one. The v3 contract
is experimental; compatible additive improvements do not create a new API
major version.

Run syntax and focused tests with LuaJIT, and verify actual interaction on
KOReader in a disposable profile. See the quickstart for install, update,
diagnostics and e-ink guidance.

## Editor assistance (optional)

For Lua Language Server-compatible editors, add the absolute path to
this SDK's types folder to the editor's workspace.library setting, set
runtime.version to LuaJIT, and annotate your entry's API parameter:

~~~lua
---@param api KOTavernAPI
return function(api)
    api.log("Loaded")
end
~~~

The annotations supply names, parameter hints and completion without loading
KOTavern internals. They are a developer aid only; do not require the file
on the device. The written reference remains authoritative for callback
lifetimes, errors, optional fields and experimental compatibility.
