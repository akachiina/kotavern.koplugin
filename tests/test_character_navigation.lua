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
