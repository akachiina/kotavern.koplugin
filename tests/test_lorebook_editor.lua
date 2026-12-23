-- Exercise the actual controller, field callbacks and world-file serializer.
-- Only the screen, keyboard and storage are fakes.
package.loaded["kt/core/i18n"] = { t = function(text) return text end }
for _, name in ipairs({
    "ui/uimanager", "device", "ui/event", "ui/geometry", "ui/widget/infomessage",
    "ktui/app_view", "kt/files/chat_repo", "kt/platform/extensions", "kt/platform/ext_sessions",
    "kt/modes/registry", "kt/app/groups", "kt/core/constants", "kt/platform/ext_api",
    "kt/files/images", "kt/platform/events",
}) do package.loaded[name] = {} end
package.loaded["util"] = { tableDeepCopy = function(list) return {unpack(list)} end }
package.loaded["json"] = { util = { null = {} } }
local input, notice, field_options
package.loaded["ktui/modals"] = { input = function(title, _, _, _, save, clear, multiline)
    field_options = { title = title, clear = clear, multiline = multiline }
    save(input)
end }
package.loaded["ktui/notify"] = { toast = function(msg) notice = msg end }
local stored = { vendor = { value = "keep" }, entries = {
    ["04"] = { uid = "04", key = {"rose"}, keysecondary = {"sea"}, comment = "Garden",
        content = "wind", disable = true, extensions = { custom = { answer = 42 } } },
    ["4"] = { uid = 4, key = {"tree"} }, ["0"] = { uid = 2, key = {} },
    ["01"] = { key = {"map only"} }, ["1"] = { key = {"also map only"} },
} }
package.loaded["kt/files/storage"] = {
    load_world = function() return stored end,
    save_world = function(_, body) stored = body; return true end,
}
local App = require("kt/app/app")
local app = setmetatable({ state = {} }, { __index = App })
function app:navigate(page) self.state.page = page end
function app:go_back() self.state.page = "lorebook_editor" end
function app:refresh() end
local function open_entry()
    app:edit_lorebook("Garden")
    for _, entry in ipairs(app.state.editing_world.entries) do
        if entry.uid == "04" then app:edit_world_entry(entry); return entry end
    end
    error("original entry missing")
end
local function field(key, text)
    input = text
    app:edit_world_entry_field(key)
    assert(field_options.clear == nil and not not field_options.multiline == (key == "content"))
    if key == "content" then assert(field_options.title == "Content") end
end
open_entry()
field("key", "")
app:save_world_entry()
assert(app.state.page == "lorebook_entry" and notice == "Add at least one key (or mark as constant).")
app:go_back()
app:save_lorebook()
assert(stored.entries["04"].key[1] == "rose", "rejected edit leaked into the saved book")
local original = open_entry()
local draft = app.state.editing_entry
draft.key[1], draft.keysecondary[1], draft.disable = "other", "other", false
app:go_back()
app:save_lorebook()
assert(original.key[1] == "rose" and original.keysecondary[1] == "sea" and original.disable)
assert(stored.entries["04"].key[1] == "rose" and stored.entries["04"].disable)
open_entry()
field("key", "  new rose, leaf ")
field("comment", "")
field("content", "")
app.state.editing_entry.disable = false
app:save_world_entry()
app:new_world_entry()
local new = app.state.editing_entry
assert(tostring(new.uid) ~= "0" and tostring(new.uid) ~= "1" and tostring(new.uid) ~= "2")
new.constant = true
app:save_world_entry()
assert(#app.state.editing_world.entries == 6, "edit must replace; new must append")
app:save_lorebook()
for _ = 1, 2 do
    app:edit_lorebook("Garden")
    assert(#app.state.editing_world.entries == 6)
    app:save_lorebook()
end
local book, edited = stored.entries, stored.entries["04"]
assert(edited.uid == "04" and book["4"].uid == 4)
assert(book["01"].uid == nil and book["01"].key[1] == "map only")
assert(book["1"].uid == nil and book["1"].key[1] == "also map only")
assert(book["0"].uid == 2 and #book["0"].key == 0, "untouched legacy data must not block save")
assert(edited.key[1] == "new rose" and edited.key[2] == "leaf" and edited.keysecondary[1] == "sea")
assert(edited.comment == "" and edited.content == "" and edited.disable == false)
assert(edited.extensions.custom.answer == 42 and stored.vendor.value == "keep")
assert(book[tostring(new.uid)].constant == true)
local WI = require("kt/domain/world_info")
local exported = WI.to_world_file(WI.from_character_book({entries = {
    {keys = {"fallback"}}, {id = "04", keys = {"explicit"}},
}})).entries
assert(exported["1"].uid == 1 and exported["04"].uid == "04")
print("Lorebook editor: rejected and discarded edits, add, re-enable, clear and identity round trips passed")
