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
    "api_version": 2,
    "entry": "init.lua",
    "loading_order": 10,
    "default_enabled": true,
    "permissions": ["settings", "chat.write", "prompt", "network", "ui"],
    "settings": [
        { "key": "enabled", "label": "Enabled", "type": "toggle", "default": true },
        { "key": "depth", "label": "Depth", "type": "number", "default": 2, "min": 1, "max": 20 },
        { "key": "template", "label": "Template", "type": "string", "default": "" }
    ]
}
```

- `name` is shown in Settings → Extensions.
- `api_version` above the host's `Extensions.API_VERSION` disables the
  extension with a readable error instead of loading it.
- `default_enabled` only applies to bundled extensions; installed ones always
  start disabled.
- `loading_order` sorts hooks (lower runs first).
- `permissions` declares the capabilities the API grants (see
  [Permissions](#permissions)). A manifest WITHOUT the field keeps every
  capability: bundled extensions and older third-party code must not break.
- `settings` lets the host paint the extension's page with no `page` code.
  Each entry is a row: `key`, `label`, `type` (`toggle`, `number`,
  `choice`, `string`, `text`), `default`, and the fields that type needs
  (`min`, `max`, `step`, `unit`, `hint`, `multiline`, `options`). A declared
  `default` is what `api.settings.get(key)` answers until a value is written.

## Entry file

The entry file returns a table. `init(api)` is called once after load; the
other fields are optional hooks:

| Hook | Called with | Purpose |
| --- | --- | --- |
| `init(api)` | the API table | store the API, register state |
| `disabled(api)` | the API table | release state (unload/disable) |
| `prompt_context(ctx)` | the generation context | add prompt blocks and macros |
| `intercept_user_input(text, info)` | text, `{ path }` | rewrite the typed text; return a string, `nil` keeps it |
| `intercept_prompt(messages, info)` | API array, `{ path, character }` | rewrite what the model sees; return a message list |
| `intercept_reply(text, info)` | model output, `{ path }` | rewrite the reply before it is stored |
| `generation_started(info)` | `{ path, regenerate }` | a reply is starting |
| `generation_finished(info)` | `{ path, ok, stopped? }` | a reply settled (done, failed or stopped) |
| `after_reply(info)` | `{ path = <chat path> }` | react to a finished reply |
| `chat_changed(info)` | `{ path = <chat path> }` | the open chat changed (opened/switched) |
| `chat_actions()` | – | rows added to Chat Options (`{label, icon, on_tap, section?, order?}`) |
| `page(api, opts)` | `{ has_chat = bool }` | the extension's settings page, as a **spec** (see below) |
| `page_rows(api, opts)` | `{ has_chat = bool }` | legacy: raw rows. The host uses `page` first |
| `installed(info)` | `{ id, dir }` | right after the install finished |
| `removed(api)` | the API table | before the folder is deleted |

Every hook runs inside `pcall`: a throwing hook is logged, disabled for the
session, and never breaks a reply or a paint. The failures are listed on
Settings → Extensions under **Problems**, so nothing fails silently.

## Chat Options rows

`chat_actions()` returns one row or a list of rows. The extension decides where
its row sits, because only it knows how important the row is:

| Field | Meaning |
| --- | --- |
| `label` | row text (required) |
| `icon` | name from the host icon set |
| `on_tap` | the callback |
| `section` | `"top"` puts the row right below the first row; anything else (default) puts it last, above *Delete Chat* |
| `order` | number inside the section, lower first; default 1000; equal values keep the extension order |

Use `section = "top"` for a row the user opens often: the sheet holds about 19
rows, so a row at the end needs a scroll to be found at all.

## Interceptors

Three hooks transform what the host is about to use. They run in
`loading_order`, one after the other, and each one receives the output of the
previous one:

| Hook | Value | What the host does with the result |
| --- | --- | --- |
| `intercept_user_input` | the typed text | appends it as the user message (an empty result drops it) |
| `intercept_prompt` | the final API message array | sends it to the model |
| `intercept_reply` | the model output | stores it (contents, swipes) |

Return `nil` to keep the value. Return a new string (or a new message list)
to replace it. A broken interceptor is skipped and reported, and the reply
still lands.

```lua
function M.intercept_reply(text)
    return text:gsub("%s+$", "")          -- trim what the model left
end

function M.intercept_prompt(messages, info)
    table.insert(messages, { role = "system", content = "Stay in character." })
    return messages
end
```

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
    api_version = 2,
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

    -- Capability-gated (manifest `permissions`): without it the call returns
    -- false + "permission denied: <name>".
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
| `interceptUserInput` (user input) | `intercept_user_input(text, info)` |
| `event_types.GENERATION_STARTED` / `GENERATION_ENDED` | `generation_started(info)` / `generation_finished(info)` |
| `event_types.MESSAGE_SENT` (rewrite before storage) | `intercept_reply(text, info)` |
| `event_types.MESSAGE_SWIPED` (all swipes) | `intercept_reply` runs on each choice of a multi-reply |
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

## Permissions

An extension is plain Lua, so a permission is a boundary in the API, not a
sandbox. `permissions` in the manifest names the capabilities the API grants:

| Capability | Unlocks |
| --- | --- |
| `settings` | `api.settings.set` (reads always work) |
| `chat.write` | `api.chat.set_metadata`, `update_messages`, `send` |
| `prompt` | `api.prompt.add_block`, `add_macro` |
| `network` | `api.request`, `api.task.start` |
| `ui` | `api.ui.input`, `number`, `sheet`, `confirm`, `toast`, `navigate` |

A denied call returns `false, "permission denied: <name>"`. No `permissions`
field means every capability (bundled extensions, older third-party code).
Settings → Extensions shows the declared list under the extension's name.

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
summary completion through `api.request` (queued with `api.task`), the panel
through `page`, the Chat Options entry through `chat_actions` and the pure
policy in its own `policy.lua`, pulled in with `api.load`.

## Installing a third-party extension

1. Settings → Debug → enable Debug Mode (tap "Installed" three times).
2. Settings → Extensions → *Allow third-party extensions*.
3. *Install from URL…* (a `.zip` of the extension repository) or *Install
   from file…* (a `.zip` on disk).

The archive must contain `manifest.json` at its root or inside a single
wrapper folder. Nothing is loaded until the toggle is on; toggling reloads the
host in place, and removing an extension deletes its folder and its settings
namespace.
