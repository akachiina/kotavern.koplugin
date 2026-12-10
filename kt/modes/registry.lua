-- Chat presentation modes. A mode:
--   surface = "window" (the plugin paints it) | "reader" (KOReader's reader)
--   open(app, chat_path)                    show the chat that app.state holds
--   leave(app)                              optional, the user switched away
--   mutated(app, opts), generation(app, active), stream(app, text, reasoning),
--   forget(app, chat_path)                  optional notices
local Registry = require("kt/platform/registry")

local registry = Registry.new("modes")
local Modes = {}

function Modes.register(id, spec, owner)
    return registry:register(id, spec, owner)
end

function Modes.get(id)
    return registry:get(id)
end

function Modes.list()
    return registry:list()
end

function Modes.remove_owner(owner)
    registry:remove_owner(owner)
end

function Modes.current(app)
    local id = not app.state.force_list and app.state.settings.chat_mode or "list"
    return registry:get(id) or registry:get("list")
end

function Modes.notify(hook, ...)
    for _i, mode in ipairs(registry:list()) do
        if mode[hook] then
            local ok, err = pcall(mode[hook], ...)
            if not ok then
                local ok_log, logger = pcall(require, "logger")
                if ok_log then logger.warn("kotavern: mode", mode.id, hook, tostring(err)) end
            end
        end
    end
end

Modes.register("list", {
    order = 10,
    surface = "window",
    open = function(app) app:navigate("chat") end,
})
Modes.register("book", require("kt/modes/book/mode"))

return Modes
