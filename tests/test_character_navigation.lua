-- The card is a detail page, not a new visit to its origin list.
for _, name in ipairs({
    "ui/uimanager", "device", "ui/event", "ui/geometry", "ui/widget/infomessage", "ktui/app_view",
    "kt/files/storage", "kt/files/chat_repo", "kt/platform/extensions",
    "kt/platform/ext_sessions", "kt/modes/registry", "kt/app/groups",
    "kt/core/constants", "kt/platform/ext_api", "kt/files/images",
    "kt/platform/events", "ktui/notify", "ktui/primitives", "ktui/theme",
    "ktui/kit", "ktui/geom",
}) do package.loaded[name] = {} end
package.loaded["kt/core/i18n"] = { t = function(s) return s end }
package.loaded["ktui/gifanim"] = { stop_all = function() end }
package.loaded["kt/modes/registry"].navigating = function() end

local Nav = require("ktui/nav")
local App = require("kt/app/app")
local state = { scroll = { characters = 684, dashboard = 412, chats = 178 } }
local app = setmetatable({ state = state }, { __index = App })
function app:refresh() end
for origin, section in pairs({ characters = "library", dashboard = "dashboard" }) do
    local offset = state.scroll[origin]
    state.page, state.history = "character_view", { origin }
    assert(Nav.section(state.page, state.history) == section)
    app:go_back()
    assert(state.page == origin and state.scroll[origin] == offset)
end
assert(Nav.section("character_view") == "dashboard")
state.sheet = { _saved_scroll = 684 }
app:set_dashboard_query("Moon")
assert(state.scroll.characters == 0 and state.scroll.dashboard == 0 and state.scroll.chats == 178)
assert(state.sheet._saved_scroll == nil)
state.scroll.characters, state.scroll.dashboard = 684, 412
app:set_dashboard_query("Moon")
assert(state.scroll.characters == 684 and state.scroll.dashboard == 412)
app:set_dashboard_filter("fav")
assert(state.scroll.characters == 0 and state.scroll.dashboard == 0)
state.scroll.characters, state.scroll.dashboard = 107, 201
app:set_dashboard_recent()
assert(state.scroll.characters == 0 and state.scroll.dashboard == 0 and state.dashboard_recent)
state.scroll.characters, state.scroll.dashboard = 39, 65
app:set_dashboard_filter("all")
assert(state.scroll.characters == 0 and state.scroll.dashboard == 0 and not state.dashboard_recent)
print("Character navigation: origin, Back offset, search and filter resets passed")

-- A native item visit borrows pages, not the session. Returning should
-- restore even a nested extension screen whose ancestors include a card.
package.loaded["kt/platform/diag"] = { set=function() end, note=function() end }
package.loaded["ktui/kthtml"] = { free_all=function() end }
local origin_history, stack = {"dashboard","character_view","chat"}, { {id="probe.root"} }
local workspace = {owner="probe"}
state.page, state.history = "extension_screen", origin_history
state.extension_screen, state.extension_params = "probe.saved", {id="123"}
state.extension_session, state.current_chat_path = workspace, "synthetic.jsonl"
state.scroll.extension_screen, state.in_chat_context = 312, true
app._extension_screen_stack = stack
app:visit_library_page(function() app:navigate("character_view") end)
app:navigate("character_editor")
app:navigate("character_greetings")
assert(state.page=="character_greetings" and state.extension_session==workspace)
app:go_back();app:go_back();app:go_back()
assert(state.page=="extension_screen" and state.history==origin_history)
assert(state.extension_screen=="probe.saved" and state.extension_params.id=="123")
assert(app._extension_screen_stack==stack and state.extension_session==workspace)
assert(state.scroll.extension_screen==312 and state.in_chat_context and not app._library_origin)
local ok=pcall(function() app:visit_library_page(function() error("not opened") end) end)
assert(not ok and not app._library_origin and state.history==origin_history)
print("Library navigation: nested routes restore the same session, screen, history and scroll")
