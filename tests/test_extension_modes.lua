-- Run from the project root: luajit tests/test_extension_modes.lua
local Modes = require("kt/modes/registry")
local Events = require("kt/platform/events")
local app = { state = { settings = { chat_mode = "fixture.mode" },
    current_chat_path = "first", page = "chat" } }
function app:navigate(page, extra)
    Modes.navigating(self, page, extra and extra.extension_screen)
    self.state.page = page
end

local opened, left, changed, forgotten = 0, 0, 0, 0
local last_path, last_reason
Modes.register("fixture.mode", {
    surface = "window",
    open = function(a, path)
        opened = opened + 1
        assert(path == a.state.current_chat_path)
        a:navigate("extension_screen", { extension_screen = "fixture.reader" })
    end,
    leave = function(_, path, reason)
        left = left + 1
        last_path, last_reason = path, reason
    end,
    mutated = function() changed = changed + 1 end,
    forget = function() forgotten = forgotten + 1 end,
}, "fixture")
Modes.open(app, "first")
assert(opened == 1 and Modes.active(app) and app.state.page == "extension_screen")
Modes.notify("mutated", app, {})
assert(changed == 1)
app:navigate("extension_screen", { extension_screen = "fixture.detail" })
assert(Modes.active(app) and left == 0)
app:navigate("settings")
assert(not Modes.active(app) and left == 1 and last_reason == "navigation")
Modes.notify("mutated", app, {})
assert(changed == 1)
Modes.open(app, "first")
Modes.notify("forget", app, "other")
assert(Modes.active(app) and forgotten == 1 and left == 1)
Modes.notify("forget", app, "first")
assert(not Modes.active(app) and left == 2 and last_path == "first"
    and last_reason == "deleted" and forgotten == 2)

Modes.register("fixture.broken", {
    surface = "window",
    open = function() error("fixture") end,
    leave = function() left = left + 1 end,
}, "fixture")
app.state.settings.chat_mode = "fixture.broken"
for _ = 1, 3 do
    Modes.open(app, "first")
    assert(not Modes.active(app) and app.state.page == "chat")
end
assert(left == 5)
assert(#Events.problems() == 1 and Events.problems()[1].name == "mode.open")

Modes.remove_owner("fixture")
assert(Modes.current(app).id == "list")
print("extension modes: lifecycle, scoping and error fallback passed")
