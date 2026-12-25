# Extension API v3 (experimental)

New to extensions? Read the [quickstart](GETTING_STARTED.md) and try the
[SDK examples](../sdk/README.md). The [UI](UI.md) and [theme](THEMES.md)
references cover presentation in detail. This document is the public contract.

The entry file returns `function(api) ... end`. It can return a cleanup
function. Install a folder named with a unique ASCII id containing
`manifest.json` and the entry file. For example:

```json
{"id":"example","name":"Example","version":"0.1.0","api":3,"entry":"init.lua","default_enabled":false}
```

```lua
return function(api)
    api.actions.add{ id = "note", label = "Edit note", where = {"chat_menu"},
        run = function()
            api.ui.input("Note", api.store.chat.get("note", ""), "", "Save", function(text)
                api.store.chat.set("note", text)
            end, true)
        end }
end
```

## Additive capability discovery

Older API v3 hosts may not provide the following additions. Check api.has
before using a new contract; choose a fallback or show a clear explanation.

| Feature flag | Surface |
|---|---|
| chat.commands | chat.status, chat.commands, chat.run, chat.message |
| chat.participants | chat.participants and chat.participant |
| chat.display_text | chat.display_text and messages(...,{display=true}) |
| modes.select | modes.current/list/select |
| connections | connections.current/list; generate with connection_id |
| tools.availability | context-aware available() and stable invocation context |
| generation.identity | generation lifecycle ID, message and swipe IDs |
| screens.immersive | compact chrome and same-extension nested screens |
| ui.canvas.metrics | painter.measure/paginate |
| ui.canvas.image | image options, overlay, ui.image_info |
| resources | managed catalog and picker import/remove |
| resources.validate | validate a staged import before replacing any installed resource |
| chat.swipe_extra | inspect and edit stored metadata for individual variants |
| defer | next-tick lifetime-scoped callback |
| library.actions | library.open: native view, edit and export |
| library.personas.export | Request a single saved Persona backup through the native export action |
| ui.collection | responsive paged collections and page-level Back |
| screens.book_overlay | opt-in extension screens and Canvas menus over ReaderUI |
| ui.input.context | optional excerpt and full context during native editing |
| ui.read | read-only native text viewer with explicit actions |
| ui.sheet.toggle | visible native switch, including off state, in sheet rows |
| actions.available | optional contextual availability and dispatch recheck |
| ui.form.wrap | optional wrapped explanatory form text |

## Manifest and lifecycle

Installed packages can be updated manually through the manager. Bundled
packages follow the KOTavern distribution. A repository is informational:
the host never guesses archives, branches, releases, or build instructions.
An update index explicitly tells the host where to download the author's
prepared package. Updates verify identity and compatibility, keep settings
and activation state, and retain a backup until replacement succeeds.

| Field | Meaning |
|---|---|
| id | Stable ASCII identifier: starts with letter/digit; letters, digits, underscore, hyphen. Installed folder name determines runtime id. Installer uses manifest id when present. |
| name, version, author, description | Human-facing metadata; version is an extension version, not an API version. |
| api | Required major API, currently 3, or inclusive range `{"min":3,"max":3}`. Legacy `api_version` is accepted. |
| entry | Relative entry Lua file; default init.lua. |
| default_enabled | Bundled extensions only. Installed extensions always begin disabled. |
| min_app | Optional minimum KOTavern version, compared numerically. |
| data_version | Integer global-settings schema version; default 1. |
| loading_order | Number; default 10. Lower loads first, then id. |
| locales | Relative single directory containing .po files; e.g. locales/pt_BR.po. |
| repository | Optional GitHub repository (`owner/name` or HTTPS URL); legacy `repo` is accepted. |
| update.url | Optional HTTPS URL of the author-published update index. No URL means no declared network updater. |
| license, homepage, documentation | Optional license identifier and project/documentation URLs. |
| readme, changelog, icon | Optional relative local paths within the extension; README.md and CHANGELOG.md are discovered automatically. |
| settings | Array of declarative settings; see below. |

### Distributing updates

In the installed extension's manifest, declare an explicit feed:

```json
{
  "id": "reading_note",
  "version": "1.2.0",
  "api": 3,
  "repository": "https://github.com/example/reading-note",
  "update": { "url": "https://example.org/reading-note/update.json" }
}
```

Publish this JSON at that URL when the package is ready:

```json
{
  "id": "reading_note",
  "version": "1.3.0",
  "download": "https://example.org/reading-note/reading-note-1.3.0.zip"
}
```

The index and downloadable ZIP use HTTPS. Use a numeric major.minor.patch
version, the exact same stable ID and version inside the ZIP's manifest,
and the public API range appropriate to the new package. An optional
`sha256` field (64 hexadecimal characters) verifies the downloaded ZIP;
it is an integrity check, not a signature or proof of trust. A release
asset on GitHub or a package on another server works equally well. Build
the ZIP however your project requires; the host does not build from source.

A user can deliberately select an alternative HTTPS index: the package must
declare the installed identity, and the source preference is only saved
after successful verification and replacement. No implicit downgrades or
periodic requests. Manual ZIP and folder updates remain available regardless
of feed configuration.

Settings rows: key, label, type, default, and optional hint, multiline,
options, min, max, step, unit. Types toggle (bool/boolean), number
(int/float), choice, string/edit, and legacy text (editable). A bounded
number uses the native spinner; a number without both limits uses text
input and numeric validation. Choice options are {label,value,icon?}.
Extension-provided Settings screens take precedence over the manifest form.
Default values are returned by store.get even before a value was saved.

Entry runs once per load; return optional cleanup(). The host unregisters
contributions, aborts pending tasks and calls cleanup on disable/reload/
close. Reload currently restarts all enabled extensions. A load interrupted
by a crash is disabled on next startup. Safe Mode loads bundled extensions
only. Failure details are in the manager; preference "on" does not guarantee
that an extension loaded successfully. Remove deletes code and global
settings, not namespaced chat/message data or managed resources.

Reload restarts all enabled extensions in manifest `loading_order`, then ID order. Incremental reload is not supported: consumers can keep provider references, and the runtime does not track those dependencies. Changing activation or replacing/removing a package never silently cancels another extension's background work: retry after that work finishes. When only the affected extension is busy, the manager asks before cancelling its pending tasks and checks again before making the change. A new task is not covered by an earlier confirmation. A fresh ZIP/folder install is disabled and does not reload running extensions. Safe Mode waits for all pending extension tasks; it pauses installed packages without changing the saved activation preferences. Normal app close still cancels owned work and ignores late completions. These are host lifecycle guarantees, not new public methods; extensions continue to use api.generate, api.cancel, and api.busy.

## Lifetimes and data

- `api.id`, `api.version`, `api.has(feature)`, `api.features()`, `api.log(text)`,
  `api.asset(relative_path)`, `api.load(module_name)`, `api.language()`,
  `api.t(msgid)`. features() returns a sorted list of capability identifiers;
  has() allows additive v3 features to be detected. asset() constructs
  an extension-relative path; it is not an existence check. load() caches
  the module returned from <extension>/<module_name>.lua; names are ASCII
  letters, digits, underscore, hyphen. log() writes capped diagnostic data,
  never log credentials or private conversations. api.defer(fn) schedules
  one UI-tick callback and drops it if the extension or chat changes.
  A manifest may set locales to a locale folder.
- `api.store.get(key, default)`, `set(key, value)`, `all()`, `ref(key, default)`.
  Values are JSON-compatible; reads are snapshots. all() returns persisted keys (not unsaved defaults). Writes return success;
  nil deletes a value. `api.migrate(fn)` upgrades global extension settings
  to the manifest's integer `data_version`; the callback receives the previous
  version and may use store.set. Failed writes and callback errors roll back
  these global settings. New installs record the version without running a migration from nonexistent previous data. Downgrades do not rerun migrations. External side effects are not transactional.
- `api.store.chat.get(key, default, path?)`, `set(key, value, path?)` scope
  values to one conversation and extension. Missing path means the open chat.
- `api.chat.path()`, `count()`, `messages(first?, limit?)`, `character()`,
  `portrait()`, `preset()`, `connection()`, `choose_connection()`.
  Messages are snapshots, ordered from oldest, with one-based indices and
  stable string ids. Avoid copying the whole history when a range suffices.
  Legacy connection() excludes api_key, headers and extra_headers; URLs may
  still be sensitive. Prefer connections.current/list for safe metadata.
- chat.message(id) is a stable-id snapshot. chat.messages(first?,limit?,
  {display=true}?) optionally adds display_text to each snapshot after the
  current display hooks and regex. chat.display_text(id) returns just the
  rendered text (nil plus reason if unavailable). Do not call these from a
  display hook itself. These calls never modify history; request short ranges.
- `api.chat.swipe_extra(message, index)` returns an existing response variant's
  extra metadata table, or nil (1-based index). Use it on the mutable messages
  passed to `api.chat.update_messages` to edit per-variant values atomically.
  Outside that transaction, edits to a message snapshot are not saved. The
  current display also reads the message's top-level `extra`.
- chat.status() returns {path,mode,count,generating,generation_id,
  generation_kind,group}. mode is active presentation (nil outside a
  conversation presentation), not the saved preference. generation_id is
  an in-process identifier, not persisted.
- chat.participants() returns ordered summaries {id,role,name,portrait?,
  active?,muted?,persona_id?}. The user has id="user"; assistant IDs are card
  filenames or the single-chat fallback "character". Group members use
  the same speaker_id as their stored messages. chat.participant(id) gives
  a snapshot with card (assistant) or persona (user) when present; nil if
  unavailable. Missing group cards are not fabricated.

### Native conversation commands

chat.commands(message_id?) describes native commands as
{id,label,enabled,reason?}, defaulting to the latest message. Use the
stable id, not localized labels. chat.run(id,{message_id?,path?}) rechecks
availability, resolves message identity at invocation and dispatches the
normal host command. Returns true if dispatched, false plus a reason
otherwise; generation success is reported separately by events. Supplying
path protects against a delayed UI callback operating in a different chat.

| ID | Operation |
|---|---|
| reply | Generate another reply for current history without appending user text. |
| regenerate | New swipe of the last assistant message. |
| continue | Extend the last assistant message. |
| stop | Stop the current conversation generation (not an auxiliary task). |
| previous_swipe / next_swipe | Cycle alternatives of the selected assistant message. |
| edit | Native editor for selected message. |
| message_menu | Native message actions, including confirmation for destructive operations. |
| context_inspector | Open the native read-only request inspector. Does not expose the captured body to the extension. |

Availability/reasons include no_chat, generating, no_connection,
not_last_assistant, no_alternatives, message_not_found, not_generating,
unknown_command, chat_changed. Never reproduce the host's generation /
confirmation logic in a custom mode. Conversation mutations are not a
replacement for the namespaced storage APIs.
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

## Editing the Library

When `api.has("library")` is true, an extension can edit the same local Character
Cards and Lorebooks as the native editor. Hosts with `api.has("library.personas")`
also support Personas. Show the proposed changes and obtain
the user's approval before writing. These calls do not open an editor.

- `api.library.list(kind)` returns lightweight `{id,name}` rows. Kinds are
  `"characters"`, `"lorebooks"` and (when available) `"personas"`. IDs are opaque within their kind, not paths.
  Character list labels may use the filename until the card metadata is loaded.
- `read(kind,id)` returns a detached `{id,name,revision,data}` or `nil, reason`.
  Character data contains ST fields, not the format envelope; Lorebook data
  includes its name and an `entries` object keyed by UID. JSON null fields
  are omitted from the Lua view, not stripped from the stored original.
- `create(kind,data)` requires a nonblank name and returns the new snapshot.
  New cards use V3 JSON. A second card with the same name gets a fresh ID;
  an occupied Lorebook name returns `already_exists`.
- `update(kind,id,patch,expected_revision)` requires the revision read **before**
  review. On success it returns the new snapshot. On `nil, "conflict"`, keep the
  user's draft and compare it with the latest version. The revision covers card
  metadata, not image pixels; changing text in a PNG preserves its latest image.
  This is an optimistic local check, not a cross-process file lock.

For `"personas"`, the writable data is `{name, description}`. The name is
required on creation; the description defaults to an empty string. Creating a
Persona always assigns a new ID, even when the name matches another Persona.
It does not change the active Persona or any conversation. Updates may change
either text field and check the revision of that text. Images, character and
Lorebook associations, placement and other native settings are left untouched;
they are not part of the extension's record.

Patch only the fields the user approved. Strings (including empty strings)
replace text; lists such as tags or alternate greetings replace the whole
list. Nested objects in `extensions` and `character_book` merge. Providing a
new embedded `entries` array explicitly replaces it. For standalone ST
Lorebooks, supply an object mapping string UIDs to sparse entry patches;
other entries and unspecified keys survive. There is no delete/rename operation
for files here, and one call changes just one record. Original imported CHARX
archives are preserved rather than rebuilt.

```lua
local card, err = api.library.read("characters", selected_id)
if not card then return api.ui.toast(err) end
api.ui.confirm{ title = "Apply the new greeting?", text = proposed_greeting, on_ok = function()
    local saved, reason = api.library.update("characters", card.id,
        { first_mes = proposed_greeting }, card.revision)
    if not saved then api.ui.toast(reason) end
end }
```

### Open a Library item in the host

Capability: `api.has("library.actions")`. Use `api.library.open(kind, id, action?)` in response to a user action. Supply the exact opaque ID from `list`, `read`, `create` or `update`, not a display name or filesystem path. Returns `true` when the native flow is opened, **not** when an edit or export has completed. No file is written and no Persona is activated merely by opening an item. The user chooses the destination and, for Character Cards, the format. Opening/editing is distinct from a programmatic write: `update` still requires reviewing changes and passing the correct revision.

| Kind | `view` (default) | `edit` | `export` |
| --- | --- | --- | --- |
| `characters` | Character Card profile | Card editor | Native PNG/JSON chooser; original CHARX only if present |
| `personas` | Persona actions | Persona editor | Single-Persona SillyTavern backup JSON; check `api.has("library.personas.export")` |
| `lorebooks` | Lorebook actions | Lorebook editor | Native JSON export chooser |

Native item pages preserve Back to the originating extension screen, its nested screen history and an active authoring session. Choosing to navigate elsewhere is an ordinary navigation. In Book mode, `export` opens a reader-owned export flow and returns to the caller without switching conversation or closing ReaderUI. It can return `nil,"busy"` while another modal is open or `nil,"reader_unavailable"` if the reader is going away. Native Library `view` and `edit` routes still return `nil,"reader_open"` there.

For a Persona, the JSON contains one entry in SillyTavern’s `personas` and `persona_descriptions` maps. The stable avatar key derives from the saved ID, not the display name. Character connections match by filename. A descriptor-local `kotavern` object retains the native Persona metadata (including whether it was the default) and, if present, its managed portrait as a data URI. The portrait must be a managed PNG, JPEG or WebP up to 20 MiB; an unreadable, oversized or unmanaged image stops the export rather than silently omitting it. Known local image and character paths are stored as filenames. The backup intentionally omits ST’s `default_persona` so restoring it does not switch the recipient’s default. ST skips already-known Persona keys and supplies its default portrait for a missing avatar; its restore UI does not unpack embedded images. KOTavern’s full backup/restore remains unchanged; there is no individual Persona importer.

Other failures: `unknown_kind`, `unsupported_action`, `not_found` (including invalid/removed IDs), `invalid_card`, `invalid_lorebook`, an existing Persona catalog read error, or `extension_unloaded` after unload. Never retry by guessing a path. Older v3 hosts do not have the method.

```lua
local function open_saved_card(id)
    if not api.has("library.actions") then
        api.ui.toast(api.t("Open the saved card from the Library."))
        return
    end
    local ok, reason = api.library.open("characters", id, "view")
    if not ok then
        api.ui.toast(reason == "reader_open" and api.t("Open the Library in List mode.")
            or api.t("This card is no longer available."))
    end
end
```

## Extension-owned conversations (experimental)

A presentation mode changes **how an existing conversation is shown**.
A session is different: it is an independent conversation owned by an
extension. The host opens the real List UI and retains responsibility for
the composer, history, generation, cancellation and persistence. It does
not create a character or change the user's default conversation mode.

Feature-detect with `api.has("sessions")`.

```lua
api.sessions.register{
    id = "writing", title = "Writing assistant",
    instructions = function(ctx)
        return "Help the user revise their draft. Ask concise questions."
    end,
}

local session, err = api.sessions.create{
    profile = "writing", title = "My draft",
    connection_id = selected_connection_id,
    initial_message = "What are we writing today?",
}
if session then api.sessions.open(session.id) end
```

A profile has a local ID, title, and a string or synchronous instructions
callback. Do not do I/O, write data, or initiate generation in that
callback. The host resolves the session on each request. Choose a
connection from `api.connections.list()`; the host handles credentials.

- `sessions.create(spec)` creates a saved session without opening it.
- `sessions.list(profile?)` returns the caller's sessions.
- `sessions.open(id)` opens one session in the native List view.
- `sessions.current()` returns the active session belonging to the caller,
  or nil.
- `sessions.close()` returns to the opening route without deleting anything.
- `sessions.delete(id)` deletes a caller-owned session.
- `sessions.get_data(id,key,default?)` and `set_data(id,key,value)` store
  JSON-compatible extension data with that session and its history.

A profile can explicitly list other extension IDs in `shared_with` for
hook/event/tool participation. Default participation is the owning extension
only; this is composition policy, not a Lua sandbox.

Use the returned IDs, not paths or file names. Sessions carry owner,
profile and session identity in their context. They are not shown in the
normal character chat index and do not automatically inherit roleplay
instructions, Persona, Lorebooks or unrelated extensions' tools. Existing
List presentation and generation commands apply where appropriate.

## Structured JSON

`api.json.decode(text)` parses a JSON object or array and returns its
value or nil and a reason. `api.json.encode(table)` returns JSON text
or nil and a reason. These helpers use the host parser, handle Unicode
and bound input/output (256 KiB) and nesting (48 levels). `api.json.null`
represents a JSON null inside parsed values; it is not ordinary
extension-store data. Validate the application schema after parsing:
successful parsing is not approval to modify anything.

## Hooks, events and background work

`api.hooks.add(name, fn, {priority = 100})` gets `fn(ctx,value)`.
Return a replacement or mutate the supplied copy. Invalid results or errors
discard that contribution. Order is ascending priority then extension id and
registration order. `input`, `reply`, `display` use strings; display
context includes path, message_id, role, speaker_id and swipe_id (speaker/swipe optional). `prompt.build` uses
`{blocks={{text,position,depth,role}}}` (position "prompt" or "depth"; role
0/1/2). input and reply/prompt contexts identify the chat by path. Input may
call `ctx:cancel(reason)`; preserve deferred text through the draft API.

`api.events.on(name,fn)` receives a snapshot:
- chat.opened: path
- message.added, message.changed, message.swiped, message.deleted: path, id, index
- generation.started: path, kind, generation_id, message_id? and speaker_id.
- generation.delta: same identity with accumulated text in text.
- generation.finished: path, kind, generation_id, message_id?, swipe_id?,
  speaker_id and status (done, empty, failed, stopped or cancelled).
  A non-streaming reply may lack message_id until it settles; cancelled /
  failed jobs may retain partial text or restore an earlier swipe. Apply
  visual/extension metadata to the actual settled ID only on the intended
  status, not to the last array index. generation_id is process-local.
  Do not start a chain of new chat actions inside the finalizer; defer
  work with api.defer and recheck context.
- app.suspend: empty payload.

Callbacks run synchronously on the UI thread; keep them short. No event
order is promised. The host contains callback errors and disables a hook/
listener after three failures in the current session. api.events.list()
and api.hooks.list() list supported names. Registration returns true or
false with a reason for unsupported names, invalid callbacks or priorities.

api.generate{messages,opts,name,on_done,on_error,on_cancel,urgent,
connection_id?,indicator?} uses the current connection by default; an optional
connection_id selects an existing user-configured connection without
changing the active chat's connection. This may cost money; make optional
additional requests explicit to users. Request messages are role/content
tables; opts.max_tokens overrides the completion limit. Connection, preset,
backend, messages and options are snapshotted at submission.
Returns task or nil and error. on_done(content), on_error(reason),
on_cancel(task); task.status is queued/running/done/failed/cancelled.
A task may settle synchronously. urgent prioritizes waiting tasks, not
interrupting the active request. Pass an optional short, localized `indicator`
(e.g. `api.t("Translating…")`, at most 256 bytes) to show a static status while a request is
queued or running in its originating chat. It uses the List header or Book bar, not
a dialog. A hidden Book bar or a theme without status text may omit it.
Overlapping requests show the oldest label and the number of other pending
indicators. Immediately settled and silent requests do not trigger a status
repaint. Completion, failure and cancellation clear it automatically. One
request runs per extension, others wait. `api.cancel(task)` cancels the
owner's task; `api.busy()` reports pending work. Disable/reload/close cancels
the queue without starting waiting tasks. A remote server may already have
accepted an active request. Capture chat path and content/revision, and
validate them before writing the result. Reload currently restarts all
extensions; cleanup should release extension-owned references.

### Connections

api.connections.list() returns safe summaries {id,name,provider,model_id,
streaming,supports_tools,tools_enabled}. api.connections.current() returns
the active summary or nil. supports_tools describes the adapter; tools_enabled
also accounts for configured function calling and incompatible post-processing.
Neither contains URL, key, headers or raw credentials.

## Contributions

- `api.macros.add(name, fn)`: synchronous string macro; built-ins take
  precedence. `api.services.provide(name,version,table)` and
  `require(name,version)` resolve exact service versions; resolve it when
  needed rather than retaining old closures across reload.
- api.tools.register{name,description,parameters,run,available?} registers
  an extension-prefixed tool and returns its actual provider name
  (extension_id + underscore + local name, sanitized and limited to 64
  characters; duplicate names reject). parameters is JSON schema.
  run(args,ctx) receives a decoded JSON object and a context snapshot
  {path,mode,kind,generation_id,speaker_id}. Optional available(ctx) must
  return true to advertise and run the tool. It is evaluated before offering
  and rechecked at execution; stale generations and removed registrations
  are rejected. Default omitted preserves legacy all-mode availability.
  Use explicit ids, validate arguments, return short text, and do not
  perform irreversible operations implicitly. Bad JSON never enters run.
- api.providers.register(spec) adds a provider with id, title, optional
  base_url, supports_tools, and adapter functions described below. Missing
  functions inherit OpenAI behavior; preserve legacy omitted supports_tools
  semantics or explicitly set false for a provider without tools. Optional
  translate_title=true uses live extension localization for the provider's
  display title. Existing connection names are not rewritten.
- `api.actions.add{ id,label,where,run }` and
  `api.screens.register{ id,title,where,build }`, `screens.open(id,params?)`.
  Screen build gets path and params and returns `api.ui.page{...}`.
  UI helpers: tabs, hero, choices, row, toggle_row, text, primary, button,
  canvas, collection; dialogs input/number/sheet/confirm/read/toast, and reload/back.
  Canvas paint gets w/h, rect/frame/text/paragraph/image/tap/button in design
  units; the host owns its header and touch routing. Keep paints free of
  side effects; the canvas image helper fills its rectangle by cropping.
- api.modes.register{id,title,translate_title?,open,changed?,close?,
  forget?} registers a custom presentation and returns the full id.
  open(path) shows its own contributed screen; changed(path,opts) is delivered
  only during active presentation; close(path,reason) runs on navigation,
  switch, app close, reload or deletion. forget(path) handles removed chats.
  api.modes.current() returns active id or nil; list() returns {id,title}
  summaries; select(id) uses the host switch and persists the normal chat
  mode setting. Local short IDs or full registered IDs are accepted;
  unknown IDs return false, not a silent fallback.

See [UI.md](UI.md) for layouts, immutable screen chrome requirements,
nested navigation, typography and dialogs. See [THEMES.md](THEMES.md)
for List/Book customization, grid, bar, HUD and lifecycle.

### Provider adapter contract

| Field | Callback/result |
|---|---|
| chat_url | (connection,preset,stream) → URL string. |
| headers | (connection) → map of HTTP header strings. |
| payload | (messages,connection,preset,stream,tools?) → JSON-compatible request body. |
| parse_response | (decoded_json) → {content?,choices?,reasoning?,usage?,finish?,tool_calls?,error?}. |
| parse_event | (decoded_json) → {text?,reasoning?,usage?,finish?,tool_calls?,native_fragment?,error?}. text/reasoning are deltas, not accumulated strings. |
| finish_stream | Optional (native_fragments,finish) → {native_turn?,tool_calls?,error?} for providers requiring native tool-turn envelopes. |
| continuation_prefill | Optional true for adapters that continue an existing trailing assistant turn directly. |

A successful non-stream response supplies content or choices (array of
strings). usage.prompt_tokens and usage.completion_tokens are numbers. For native tool protocols, parse_response may additionally return native_turn, an opaque provider-specific envelope. It is passed only to the next payload call, never stored in the conversation. Tool results include native_call_id when provided. finish="length" indicates
token limit; stop is normal. Return error text for provider error responses.
Tool calls use {id,name,arguments} with JSON arguments string; streaming
chunks may additionally include index and argument fragments. The host
handles transport, retries, cancellation and composition of tool rounds.
Provider callbacks receive credentials because they need to authenticate:
never log them or expose them to other extensions. See Claude, Gemini
and Text completion for full protocol-specific examples, not hidden
requirements.

## Managed resources

Use api.asset(relative_path) for files shipped with your extension.
For runtime imports use api.resources. Imported data has a separate
per-extension directory, retained across updates (and removal of code).
No direct filesystem access is needed for ordinary assets.

| Operation | Result |
|---|---|
| resources.list(prefix?,source?) | Sorted entries for one directory; {id,name,kind,source,size?,path?}. kind is file/directory; source package/data. Default lists both. |
| resources.path(id,source?) | Existing file path, nil+reason otherwise. Default prefers managed data; explicit source resolves collisions. |
| resources.import{ id?,directory?,archive?,overwrite?,validate?,on_done } | Opens native picker. Returns true if opened. Callback(entry_or_nil,error?) only on accepted selection and current owner/chat. id is destination file name/path; if omitted use the selected basename under directory. archive=true requires a new directory and ZIP; no archive overwrite. |
| resources.remove(id) | Removes an imported file, not a package asset/directory; true or false+reason. |

Imports are bounded (8 MiB per file, 32 MiB ZIP aggregate, 256 entries),
relative paths only, no dot/traversal/symlink entries, atomic file replacement
only when overwrite=true; ZIP is extracted to staging and promoted only if
complete. With `api.has("resources.validate")`, an optional synchronous
`validate(files)` receives one entry per staged file: final relative `id` and
temporary readable `path`. Return true to accept, or false and an optional
reason to reject the entire import. Do not retain these paths. If validation
fails or throws, installed bytes are unchanged. Data and package scopes are distinct. Do not scan resources on
every paint; scan at entry or when an import/refresh completes. This is
a lifecycle/convenience contract, not a sandbox. For user-provided paths
outside your resource store use the native ui.pick_file callback; never
construct arbitrary paths from model arguments.

Example:

~~~lua
api.resources.import{
    directory="covers",
    on_done=function(entry,err)
        if not entry then api.ui.toast(err); return end
        api.ui.repaint()
    end,
}
~~~

The host's image metadata and painter operations are documented in UI.md.


This remains an experimental in-process Lua API. Safe mode skips installed
extensions; it does not restrict Lua permissions, CPU time or memory. See the
bundled implementations for concrete examples. No private module is a public
contract. Report missing operations rather than depending on internals.

### Message metadata and reasoning

`api.chat.update_message_extra(id, fn)` applies a callback to a detached copy of message extras, persists the modified copy, and returns success or an error. Returning false aborts the write. `reasoning.display` is the counterpart to `display` for a message’s reasoning text; it does not change canonical history.
