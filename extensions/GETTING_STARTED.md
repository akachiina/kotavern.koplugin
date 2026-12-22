# Build an extension for KOTavern

Extensions are Lua programs that run inside KOTavern on KOReader. They share
the app's native widgets, chat storage and model connections. API v3 is
experimental: this reference, not the app's implementation files, defines
the supported interface.

## Choose the smallest contribution

| What you want to build | Start with |
|---|---|
| A switch or preference | A manifest settings schema and api.store |
| A command in an existing chat or message menu | api.actions.add |
| A dashboard, settings panel or viewer | api.screens.register and api.ui |
| Modify what reaches the model | api.hooks.add("prompt.build", ...) |
| React to a message or do background work | api.events.on and api.generate |
| Let a model request a named operation | api.tools.register |
| Share a capability with another extension | api.services.provide / require |
| Render the existing chat in a different way | api.modes.register |
| Restyle native List or Book without replacing its behavior | api.themes.register (experimental) |
| Support another remote model protocol | api.providers.register |

Prefer settings, actions and declarative screens before writing a canvas.
A screen opens when requested; a mode owns presentation while a conversation
is open. A theme modifies an existing List or Book presentation, not the
conversation controller.

## Your first extension: Reading Note

The example below is also available as a complete installable folder in
[the SDK](../sdk/examples/reading_note/).

This example gives each conversation a private note. It works with no model
configured. Sending the note with model requests is a separate, opt-in
setting.

Create an empty directory named reading_note, with exactly two files:

manifest.json:

~~~json
{
  "id": "reading_note",
  "name": "Reading Note",
  "version": "0.1.0",
  "api": 3,
  "entry": "init.lua",
  "default_enabled": false,
  "settings": [
    {"key": "inject", "label": "Send note to model", "type": "toggle", "default": false}
  ]
}
~~~

init.lua:

~~~lua
return function(api)
    api.screens.register{
        id = "note",
        title = "Reading Note",
        where = { "chat_menu" },
        build = function(ctx)
            return api.ui.page{
                api.ui.text(api.store.chat.get("note", "", ctx.path)),
                api.ui.button("Edit note", function()
                    api.ui.input("Reading Note", api.store.chat.get("note", "", ctx.path),
                        "A note for this conversation", "Save", function(value)
                            if api.chat.path() ~= ctx.path then return end
                            local ok = api.store.chat.set("note", value, ctx.path)
                            if not ok then
                                api.ui.toast("Could not save note")
                                return
                            end
                            api.ui.reload()
                        end, true)
                end),
            }
        end,
    }
    api.hooks.add("prompt.build", function(ctx, prompt)
        if not api.store.get("inject", false) or not ctx.path then return end
        local note = api.store.chat.get("note", "", ctx.path)
        if note ~= "" then
            prompt.blocks[#prompt.blocks + 1] = { text = note, position = "depth", depth = 2, role = 0 }
        end
    end)
end
~~~

1. Copy the folder to your device or a disposable KOReader desktop profile.
2. Open KOTavern → Settings → Extensions → Install → From a folder; pick
   manifest.json. Installed extensions start disabled.
3. Open Reading Note in Extensions and select Turn on.
4. Open an existing conversation and use Chat Menu → Extensions → Reading
   Note (scroll the menu if needed). Edit a note and save it. Switch conversations and verify the notes
   stay separate.
5. If you deliberately want the model to see the note, use the extension's
   "Send note to model" setting. Otherwise the note never enters the prompt.
6. Disable Reading Note and check that its menu item disappears. Re-enable it
   and confirm the note remains.

You do not need to import a private KOTavern module or manually edit a chat
file. The folder is installed (copied), not symlinked to your development
folder. To update, open the installed extension’s Distribution menu and choose
Update from folder or Update from ZIP. Keep the same manifest.id; the enabled
state and settings are retained.

## Package and diagnose

Use a stable ASCII manifest id, lowercase letters, numbers, underscores or
hyphens, beginning with a letter or digit. A ZIP may hold the two files at
its root or in a single wrapping folder. Include all extension-owned assets
and locale files in that same directory. Install from a local ZIP, a folder,
or an explicit HTTPS address of the prepared ZIP. Set `update.url` in the
manifest if you want to support manual network updates. Repository metadata
is informational; see the update index format in [API.md](API.md#distributing-updates).
Add a local README.md, CHANGELOG.md and optional icon if helpful. Do not rely on the repository or ZIP name to keep
the ID stable. A bundled ID is reserved and cannot be overwritten.

Turn off or reload extensions when you are iterating; reload restarts all
enabled extensions. The manager offers View details and Try again for
reported problems. A load interrupted by a KOReader crash is remembered so
it is turned off on next startup. If a broken installed extension interferes
with the app, Settings → Extensions → Install → Safe mode loads only bundled
extensions. It does not sandbox trusted Lua code.

api.log("Loaded") writes a small capped diagnostic log
(<data>/kotavern/debug.txt). Never log API keys, private prompts or chat
contents. Syntax errors can be caught locally with LuaJIT (Lua 5.1 semantics);
run meaningful tests through the real KOReader UI using a disposable profile,
not your own reading library.

Test portrait and landscape, native back/close, changing chats while work is
pending, disabling/reloading an extension, missing values, and translations
with real controls. Treat callback execution and durable writes as distinct
from UI repaint. On e-ink, repaint only when necessary; do not schedule
continuous animation loops.

## Trust and updates

Publish a prepared standalone ZIP and the update index after the package is
ready. The index version must match the package manifest. Users can select
a different compatible index, but it must declare the same identity.
Updates are manual and cancellable; there is no periodic check.

Extensions run in-process without a sandbox and have the same device access
as KOTavern. Install trusted code. Use the public API and your own modules so
your extension can survive upgrades. Always check return values on writes and
background tasks; avoid retaining an old API, painter, or service across a
reload.

Next try the [Conversation Inspector](../sdk/examples/conversation_inspector/)
to learn nested immersive screens, native commands, participants and exact
text pagination. See [API.md](API.md) for signatures and compatibility,
[UI.md](UI.md) for UI details, and [THEMES.md](THEMES.md) for theme authors.
