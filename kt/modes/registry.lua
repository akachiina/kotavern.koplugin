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
    local id = not app.state.extension_session and not app.state.force_list and app.state.settings.chat_mode or "list"
    return registry:get(id) or registry:get("list")
end

local function call(mode, hook, ...)
    local fn = mode and mode[hook]
    if not fn then return true end
    if mode.owner then
        -- Separate error budgets: a broken change callback must not prevent
        -- a healthy leave callback from freeing the extension's resources.
        mode.callbacks = mode.callbacks or {}
        local entry = mode.callbacks[hook]
        if not entry then
            entry = { fn = fn, owner = mode.owner, failures = 0 }
            mode.callbacks[hook] = entry
        end
        return require("kt/platform/events").guard(entry, "mode." .. hook, ...)
    end
    local ok, err = pcall(fn, ...)
    if not ok then
        local ok_log, logger = pcall(require, "logger")
        if ok_log then logger.warn("kotavern: mode", mode.id, hook, tostring(err)) end
    end
    return ok
end

-- Only extension-owned windows need a separate active record. Book's native
-- ReaderUI can also be opened directly from List, and owns its own lifetime.
function Modes.active(app)
    return app._extension_mode
end

function Modes.leave(app, reason)
    local current = Modes.active(app)
    if not current then return end
    app._extension_mode = nil
    call(current.mode, "leave", app, current.path, reason)
    return current
end

function Modes.open(app, path, mode)
    Modes.leave(app, "chat")
    mode = mode or Modes.current(app)
    if mode.owner then
        app._extension_mode = { mode = mode, path = path, entering = true }
        local ok = call(mode, "open", app, path)
        local active = Modes.active(app)
        if active and active.mode == mode then
            active.entering = nil
            active.page = app.state.page
        end
        if not ok then
            Modes.leave(app, "error")
            call(registry:get("list"), "open", app, path)
        end
    else
        call(mode, "open", app, path)
    end
end

-- A mode owns its original page and its own contributed extension screens.
-- Navigation to the rest of the app ends presentation, not the chat data.
function Modes.navigating(app, page, screen_id)
    local current = Modes.active(app)
    if not current or current.entering then return end
    if page == "extension_screen" and type(screen_id) == "string"
        and screen_id:sub(1, #current.mode.owner + 1) == current.mode.owner .. "." then
        return
    end
    if page ~= current.page or page == "extension_screen" then
        Modes.leave(app, "navigation")
    end
end

function Modes.notify(hook, app, ...)
    local active = Modes.active(app)
    if hook == "forget" and active then
        local path = ...
        if path == nil or path == active.path then Modes.leave(app, "deleted") end
    end
    for _i, mode in ipairs(registry:list()) do
        -- Native Book still needs notifications when it was opened directly.
        -- Deletion notifications can be observed separately by any mode.
        if not mode.owner or hook == "forget" or (active and mode == active.mode
            and active.path == app.state.current_chat_path) then
            call(mode, hook, app, ...)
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
