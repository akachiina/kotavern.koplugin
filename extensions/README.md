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
| `page(api, opts)` | `{ has_chat = bool }` | the extension's settings page, as a **spec** (see below) |
| `page_rows(api, opts)` | `{ has_chat = bool }` | legacy: raw rows. The host uses `page` first |
| `installed(info)` | `{ id, dir }` | right after the install finished |
| `removed(api)` | the API table | before the folder is deleted |

Every hook runs inside `pcall`: a throwing hook is logged, disabled for the
session, and never breaks a reply or a paint.

## Page specs

An extension does not paint. It describes its settings screen and the host
lays it out with the app's own rows, hitboxes and refresh. Return a spec from
the `page` hook:

```lua
function M.page(api)
    return {
        sections = {
            { text = _("Summary"), rows = {
                { kind = "toggle", text = _("Enabled"),
                  get = function() return api.settings.get("enabled") end,
                  set = function(value) api.settings.set("enabled", value) end },
                { kind = "number", text = _("Depth"),
                  get = function() return api.settings.get("depth", 2) end,
                  set = function(value) api.settings.set("depth", value) end,
                  min = 0, max = 20, step = 1 },
                { kind = "choice", text = _("Where"),
                  get = function() return api.settings.get("position", "prompt") end,
                  set = function(value) api.settings.set("position", value) end,
                  options = { { label = _("In the prompt"), value = "prompt" },
                              { label = _("At depth"), value = "depth" } } },
                { kind = "edit", text = _("Template"),
                  get = function() return api.settings.get("template") end,
                  set = function(value) api.settings.set("template", value) end,
                  multiline = true },
                { kind = "action", text = _("Summarize now"), icon = "bookmark",
                  on_tap = function() M.summarize() end },
            } },
        },
    }
end
```

| Kind | Fields | The host does |
| --- | --- | --- |
| `text` | `text`, `subtext`, `icon` | paints a read-only line |
| `action` | `text`, `subtext`, `icon`, `value`, `on_tap`, `chevron`, `danger` | runs `on_tap` |
| `toggle` | `text`, `get()`, `set(v)` | flips through `set` |
| `number` | `text`, `get()`, `set(v)`, `min`, `max`, `step`, `unit` | opens the number dialog |
| `choice` | `text`, `get()`, `set(v)`, `options` | opens a sheet, marks the current option |
| `edit` | `text`, `get()`, `set(v)`, `multiline` | opens the text dialog |
| `section` | `text` | a header (use `sections` instead) |

`get` and `set` are functions. A row without `kind` is inferred: `options`
makes a `choice`, `on_tap` makes an `action`, anything else is `text`. After a
change the host repaints the page, so a spec may read the live value every
time.

`page(api, opts)` gets one flag: `opts.has_chat` is `true` only when the page
is opened from inside a chat (the chat's own panel). From Settings it is
`false`. Use it to keep the rows that act on the open chat out of Settings.

## API

```lua
local api = {
    id = "my_extension",
    api_version = 1,
    dir = "<folder of the extension>",
    log = function(message) end,

    -- One of the extension's OWN modules (<dir>/<name>.lua), loaded once and
    -- cached per extension (Memory's policy.lua).
    load = function(name) end,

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
        send = function(text) end,      -- send a user message + generate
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

    -- Queued background work: one request in flight per extension, the rest
    -- wait in order. Returns a handle with .status ("queued", "running",
    -- "done", "failed", "cancelled") that the page can read.
    task = {
        start = function{ name, messages, opts, on_done, on_error, on_cancel } end,
        cancel = function(task) end,
        list = function() end,          -- running task, then the queue
        busy = function() end,
    },

    ui = {
        input = function(title, value, hint, ok_label, on_done, multiline) end,
        number = function{ title, value, min, max, step, callback } end,
        sheet = function{ title, actions } end,
        confirm = function{ title, text, ok_label, on_ok } end,
        toast = function(text, timeout) end,
        navigate = function(page) end,
        reload = function() end,         -- repaint the current page
    },
}
```

`api.request` uses the open chat's connection and preset through the same
background path a reply uses; `cb(content, err)` runs on the UI thread and
`request` returns `false, reason` when it cannot start (no connection, no API
key).

`api.task.start` is the same request behind a queue. One task runs at a time
per extension and the rest wait in order, so two answers can never mix. The
handle keeps `.status` for the page to read, `api.task.cancel(task)` drops the
answer of a task already in flight, and unloading the extension cancels its
work (a late answer never reaches a module the host has dropped). Memory uses
this for "Summarize now" and shows a Cancel row while it runs.

## SillyTavern parity

What a SillyTavern UI extension can do, mapped onto this host (LuaJIT, e-ink
canvas, no DOM):

| SillyTavern | Here |
| --- | --- |
| `manifest.json` (`display_name`, `js`, `version`, `author`, `loading_order`) | `manifest.json` (`name`, `entry`, `version`, `author`, `loading_order`) plus `api_version` |
| `extensionSettings[MODULE_NAME]` + `saveSettingsDebounced()` | `api.settings` = `extension_settings.<id>`, written on every `set` |
| `chatMetadata` + `saveMetadata()` | `api.chat.metadata` / `set_metadata` (by path) |
| `chat` array (mutable), `addOneMessage`, `deleteMessage` | `api.chat.messages()` to read, `api.chat.update_messages(fn, path)` to mutate and persist |
| the send button (`sendMessageAsUser`) | `api.chat.send(text)` (returns `false, reason` when a reply is running) |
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
summary completion through `api.request`, the panel through `page_rows`, the
Chat Options entry through `chat_actions` and the pure policy in its own
`policy.lua`, pulled in with `api.load`.

## Installing a third-party extension

1. Settings → Debug → enable Debug Mode (tap "Installed" three times).
2. Settings → Extensions → *Allow third-party extensions*.
3. *Install from URL…* (a `.zip` of the extension repository) or *Install
   from file…* (a `.zip` on disk).

The archive must contain `manifest.json` at its root or inside a single
wrapper folder. Nothing is loaded until the toggle is on; toggling reloads the
host in place, and removing an extension deletes its folder and its settings
namespace.
