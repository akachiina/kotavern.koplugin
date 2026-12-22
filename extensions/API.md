# Extension API v3 (experimental)

The entry file returns `function(api) ... end`. It can return a cleanup
function. Install a folder named with a unique ASCII id containing
`manifest.json` and the entry file. For example:

```json
{"name":"Example","version":"0.1.0","api":3,"entry":"init.lua","default_enabled":false}
```

```lua
return function(api)
    api.hooks.add("prompt.build", function(ctx, prompt)
        local note = api.store.chat.get("note", "")
        if note ~= "" then
            table.insert(prompt.blocks, { text = note, position = "depth", depth = 2 })
        end
    end)
    api.actions.add{ id = "note", label = "Edit note", where = {"chat_menu"},
        run = function()
            api.ui.input("Note", api.store.chat.get("note", ""), "", "Save", function(text)
                api.store.chat.set("note", text)
            end, true)
        end }
end
```

## Lifetimes and data

- `api.id`, `api.version`, `api.has(feature)`, `api.log(text)`,
  `api.asset(relative_path)`, `api.load(module_name)`, `api.language()`,
  `api.t(msgid)`. A manifest may set `locales` to a locale folder.
- `api.store.get(key, default)`, `set(key, value)`, `all()`, `ref(key, default)`.
  Values are JSON-compatible; reads are snapshots. Writes return success;
  nil deletes a value. `api.migrate(fn)` upgrades global extension settings
  to the manifest's integer `data_version`; the callback receives the previous
  version and may use store.set. Failed writes and callback errors roll back
  these global settings. External side effects are not transactional.
- `api.store.chat.get(key, default, path?)`, `set(key, value, path?)` scope
  values to one conversation and extension. Missing path means the open chat.
- `api.chat.path()`, `count()`, `messages(first?, limit?)`, `character()`,
  `portrait()`, `preset()`, `connection()`, `choose_connection()`.
  Messages are snapshots, ordered from oldest, with one-based indices and
  stable string ids. Avoid copying the whole history when a range suffices.
  Connection snapshots omit secrets.
- `api.chat.metadata(key?, path?)` and `set_metadata(key, value, path?)`
  access shared JSONL header metadata. Prefer namespaced store.chat for own data.
- `api.chat.update_messages(fn, path?)`: callback receives a mutable
  snapshot of messages and header. Returning false aborts. On success the
  file and active session are updated together; the active chat rejects
  this operation during generation. Use `message_data(id,key)` and
  `set_message_data(id,key,value)` for namespaced data on an existing message
  in the open conversation. These writes preserve unknown ST extras; nil
  deletes a key. The callbacks do not run for every separate edited message.
- `api.chat.send(text)` uses the ordinary input hooks and generation;
  false means not accepted (including deferred input). `draft(path?)` and
  `set_draft(text_or_nil,path?,expected?)` recover deferred input in the
  normal composer. The optional expected string performs a compare-and-set.
  A draft is not a sent message. `api.chat.refresh()` updates presentation;
  the open Book follows its normal debounced reload.

## Hooks, events and background work

`api.hooks.add(name, fn, {priority = 100})` gets `fn(ctx,value)`.
Return a replacement or mutate the supplied copy. Invalid results or errors
discard that contribution. Order is ascending priority then extension id and
registration order. `input`, `reply`, `display` use strings; display
context includes message_id and role. `prompt.build` uses
`{blocks={{text,position,depth,role}}}` (position "prompt" or "depth"; role
0/1/2). input and reply/prompt contexts identify the chat by path. Input may
call `ctx:cancel(reason)`; preserve deferred text through the draft API.

`api.events.on(name,fn)` receives a snapshot:
- chat.opened: path
- message.added, message.changed, message.swiped, message.deleted: path, id, index
- generation.started: path, kind; generation.delta: path, accumulated text;
  generation.finished: path, kind, status (done, empty, failed, stopped or
  cancelled). Observe the active chat again before applying late results.
- app.suspend: empty payload.

Callbacks run synchronously on the UI thread; keep them short. The host
contains callback errors and disables repeated failing event/hook callbacks.
`api.generate{messages,opts,name,on_done,on_error,on_cancel,urgent}` uses the
normal connection at submission; returns a task or nil and an error. One
request runs per extension, others wait. `api.cancel(task)` cancels the
owner's task; `api.busy()` reports pending work. Disable/reload/close cancels
the queue without starting waiting tasks. A remote server may already have
accepted an active request. Capture chat path and content/revision, and
validate them before writing the result. Reload currently restarts all
extensions; cleanup should release extension-owned references.

## Contributions

- `api.macros.add(name, fn)`: synchronous string macro; built-ins take
  precedence. `api.services.provide(name,version,table)` and
  `require(name,version)` resolve exact service versions; resolve it when
  needed rather than retaining old closures across reload.
- `api.tools.register{ name, description, parameters, run }`: registers
  an extension-prefixed tool; the model sees the name, description and JSON
  schema. `run(args,ctx)` receives decoded JSON object and chat path.
  Use explicit ids and validate all arguments. Return a short string.
  Calls are synchronous and currently offered together when enabled on a
  compatible connection. Do not perform irreversible operations implicitly.
- `api.providers.register(spec)`: see Claude, Gemini and Text completion
  for HTTP payload, headers, URL and parse_response/parse_event contracts.
  Set `supports_tools=false` when tool calls cannot be encoded/decoded.
  Omitted preserves legacy v3 behavior; the built-in OpenAI adapter supports
  tools. The host protects parser failures, not malicious in-process code.
- `api.actions.add{ id,label,where,run }` and
  `api.screens.register{ id,title,where,build }`, `screens.open(id,params?)`.
  Screen build gets path and params and returns `api.ui.page{...}`.
  UI helpers: tabs, hero, choices, row, toggle_row, text, primary, button,
  canvas; dialogs input/number/sheet/confirm/toast, and reload/back.
  Canvas paint gets w/h, rect/frame/text/paragraph/image/tap/button in design
  units; the host owns its header and touch routing. Keep paints free of
  side effects; the canvas image helper fills its rectangle by cropping.
- `api.modes.register{ id,title,open,changed,close,forget }` uses the same
  screen API. See README for lifecycle and the theme API (List/Book layouts,
  CSS/templates, declarative grids, bar, HUD, and invalidation).

This remains an experimental in-process Lua API. Safe mode skips installed
extensions; it does not restrict Lua permissions, CPU time or memory. See the
bundled implementations for concrete examples. No private module is a public
contract. Report missing operations rather than depending on internals.
