# KOTavern extensions (experimental)

An extension is a folder with a `manifest.json` and a Lua entry file that runs
inside the plugin through a small API. Bundled extensions ship in this
folder; third-party ones live in `<data>/kotavern/extensions/<id>/` and are
installed from the app (Settings → Extensions), behind **Debug Mode + the
experimental switch**.

> **Trust model.** An extension is plain Lua loaded in-process. There is no
> sandbox: it can read and write files, make requests and change the UI, with
> the same rights as the plugin. Install only code you trust.

## Layout

```
extensions/<id>/
    manifest.json
    init.lua          (or whatever `entry` says)
```

`<id>` must match `[A-Za-z0-9][A-Za-z0-9_-]*`. A user folder with the same id
as a bundled one is ignored (the shipped copy is the trusted one).

## manifest.json

```json
{
    "name": "Memory",
    "version": "0.2.1",
    "author": "KOTavern",
    "description": "Rolling summary of the chat.",
    "api_version": 1,
    "entry": "init.lua",
    "loading_order": 10,
    "default_enabled": true
}
```

- `name` is shown in Settings → Extensions.
- `api_version` above the host's `Extensions.API_VERSION` disables the
  extension with a readable error instead of loading it.
- `default_enabled` only applies to bundled extensions; installed ones always
  start disabled.
- `loading_order` sorts hooks (lower runs first).

## Entry file

The entry file returns a table. `init(api)` is called once after load; the
other fields are optional hooks:

| Hook | Called with | Purpose |
| --- | --- | --- |
| `init(api)` | the API table | store the API, register state |
| `disabled(api)` | the API table | release state (unload/disable) |
| `prompt_context(ctx)` | the generation context | add prompt blocks and macros |
| `after_reply(info)` | `{ path = <chat path> }` | react to a finished reply |
| `chat_changed(info)` | `{ path = <chat path> }` | the open chat changed (opened/switched) |
| `chat_actions()` | – | rows added to Chat Options (`{label, icon, on_tap}`) |
| `page_rows(api, opts)` | `{ has_chat = bool }` | rows for the extension's settings page |
| `installed(info)` | `{ id, dir }` | right after the install finished |
| `removed(api)` | the API table | before the folder is deleted |

Every hook runs inside `pcall`: a throwing hook is logged, disabled for the
session, and never breaks a reply or a paint.

## API

```lua
local api = {
    id = "my_extension",
    api_version = 1,
    dir = "<folder of the extension>",
    log = function(message) end,

    settings = {                       -- settings.extension_settings[id]
        get = function(key, default) end,
        set = function(key, value) end, -- persists immediately
        all = function() end,
    },

    chat = {
        path = function() end,          -- open chat path or nil
        messages = function() end,      -- live message array
        character = function() end,
        connection = function() end,
        preset = function() end,
        metadata = function(key) end,   -- chat_metadata[key]
        set_metadata = function(key, value, path) end,
        update_messages = function(fn, path) end, -- mutate + persist
        refresh = function() end,
        choose_connection = function() end,
    },

    prompt = {
        -- "prompt" = top of the history, "depth" = in-chat @depth,
        -- "none" = stored only (pair it with add_macro below).
        add_block = function{ text, position, depth, role } end,
        -- {{name}} in the prompt scaffolding (ST's macros.register). Only
        -- valid inside prompt_context: it feeds the generation being built.
        add_macro = function(name, value) end,
    },

    request = function(messages, { max_tokens = 1024 }, cb) end,

    ui = {
        input = function(title, value, hint, ok_label, on_done, multiline) end,
        number = function{ title, value, min, max, step, callback } end,
        sheet = function{ title, actions } end,
        confirm = function{ title, text, ok_label, on_ok } end,
        toast = function(text, timeout) end,
        navigate = function(page) end,
    },
}
```

`api.request` uses the open chat's connection and preset through the same
background path a reply uses; `cb(content, err)` runs on the UI thread and
`request` returns `false, reason` when it cannot start (no connection, no API
key).

## SillyTavern parity

What a SillyTavern UI extension can do, mapped onto this host (LuaJIT, e-ink
canvas, no DOM):

| SillyTavern | Here |
| --- | --- |
| `manifest.json` (`display_name`, `js`, `version`, `author`, `loading_order`) | `manifest.json` (`name`, `entry`, `version`, `author`, `loading_order`) plus `api_version` |
| `extensionSettings[MODULE_NAME]` + `saveSettingsDebounced()` | `api.settings` = `extension_settings.<id>`, written on every `set` |
| `chatMetadata` + `saveMetadata()` | `api.chat.metadata` / `set_metadata` (by path) |
| `chat` array (mutable), `addOneMessage`, `deleteMessage` | `api.chat.messages()` to read, `api.chat.update_messages(fn, path)` to mutate and persist |
| `characters`, `characterId` | `api.chat.character()` (the open chat's card) |
| `setExtensionPrompt(pos, depth, role, scan)` | `api.prompt.add_block{ text, position = "prompt"\|"depth", depth, role }` |
| `generateRaw()` / `generateQuietPrompt()` | `api.request(messages, { max_tokens }, cb)` on the chat's own connection and preset |
| `event_types.MESSAGE_RECEIVED` | `after_reply({ path })` |
| `event_types.CHAT_CHANGED` | `chat_changed({ path })` |
| `generate_interceptor` (prompt interceptors) | `prompt_context(ctx)`, ordered by `loading_order` |
| `macros.register(name, { handler })` | `api.prompt.add_macro(name, value)` |
| `hooks.activate` / `hooks.enable` | `init(api)` |
| `hooks.disable` | `disabled(api)` |
| `hooks.install` | `installed({ id, dir })` |
| `hooks.delete` | `removed(api)` |
| extension HTML settings panel | `page_rows(api, opts)`, painted as native rows |
| slash commands / quick replies / `chat_actions` | `chat_actions()` rows in Chat Options |
| `toastr`, `Popup`, settings inputs | `api.ui`: `input`, `number`, `sheet`, `confirm`, `toast`, `navigate` |

Still missing: `hooks.update` / `hooks.clean` (there is no updater and no
"clean my data" step — removal deletes the folder plus the settings
namespace) and the manifest fields that have no meaning here (`css`,
`dependencies` / `requires`, `minimum_client_version`, per-extension `i18n`).

## Not ported

`fetch`, DOM/CSS, tool calling, TTS/Extras, custom providers and server
plugins have no equivalent: the extension runs inside the plugin's process
and its only network path is `api.request`. The `api.request` completion is a
background call on the chat's connection, not a request to SillyTavern's
server.

## Reference implementation

`extensions/memory/init.lua` is the first consumer and the working example of
the whole contract: global knobs in `api.settings`, the per-chat summary in
`api.chat.metadata`, the prompt block through `api.prompt.add_block`, the
summary completion through `api.request`, the panel through `page_rows` and
the Chat Options entry through `chat_actions`.

## Installing a third-party extension

1. Settings → Debug → enable Debug Mode (tap "Installed" three times).
2. Settings → Extensions → *Allow third-party extensions*.
3. *Install from URL…* (a `.zip` of the extension repository) or *Install
   from file…* (a `.zip` on disk).

The archive must contain `manifest.json` at its root or inside a single
wrapper folder. Nothing is loaded until the toggle is on; toggling reloads the
host in place, and removing an extension deletes its folder and its settings
namespace.
