-- Extension API v3: the table an extension's entry function receives
-- (docs/extension-api.md). Everything registered here is recorded under the
-- extension id, so the host can drop it when the extension is disabled.
--
-- No UI is required from this module: the page components are plain data the
-- host paints, and dialogs come from the app (app:extension_dialogs()).

local Storage = require("kt/files/storage")
local Repo = require("kt/files/chat_repo")
local I18n = require("kt/core/i18n")
local Events = require("kt/platform/events")
local Registry = require("kt/platform/registry")
local Tasks = require("kt/platform/ext_tasks")
local Providers = require("kt/providers/registry")

local ExtApi = {}

ExtApi.FEATURES = {
    tools = true,
    ["events"] = true, ["hooks"] = true, ["chat"] = true, ["store"] = true,
    ["generate"] = true, ["macros"] = true, ["actions"] = true, ["screens"] = true,
    ["modes"] = true, ["providers"] = true, ["services"] = true, ["ui.canvas"] = true,
    themes = true,
}

local contributions

function ExtApi.reset()
    contributions = {
        actions = Registry.new("actions"),
        screens = Registry.new("screens"),
        macros = Registry.new("macros"),
        services = Registry.new("services"),
        tools = Registry.new("tools"),
        themes = Registry.new("themes"),
    }
end
ExtApi.reset()

local TOOL_RESULT_LIMIT = 8000

-- What a generation offers the model: { list, run(call) }, nil without tools.
-- `ctx` is handed to each tool next to the decoded arguments.
function ExtApi.tools(ctx)
    local list = {}
    for _i, tool in ipairs(contributions.tools:list()) do
        list[#list + 1] = { name = tool.id, description = tool.description, parameters = tool.parameters }
    end
    if not list[1] then return nil end
    return {
        list = list,
        run = function(call)
            local tool = contributions.tools:get(call.name or "")
            if not tool then return "Error: unknown tool" end
            local decoded, args = pcall(require("kt/core/util").decode_json, call.arguments)
            local ok, result = pcall(tool.run, decoded and type(args) == "table" and args or {}, ctx)
            if not ok then
                local ok_log, logger = pcall(require, "logger")
                if ok_log then logger.warn("kotavern: tool", call.name, tostring(result)) end
                return "Error: the tool failed"
            end
            return tostring(result or ""):sub(1, TOOL_RESULT_LIMIT)
        end,
    }
end

function ExtApi.registry(kind)
    return contributions[kind]
end

-- Experimental compositions sit on top of the selected native look. Never
-- persist callbacks or replace the global/per-chat look when switching them.
-- Bumped by api.themes.invalidate(): recorded layouts that read data outside
-- the message (an extension's state) are rebuilt on the next paint.
ExtApi.theme_epoch = 0

function ExtApi.theme(settings, mode)
    if not settings or not settings.debug_mode or settings.experimental_lua_themes ~= true then return end
    local spec = contributions.themes:get(settings["lua_" .. mode .. "_theme"])
    local renderer = spec and spec[mode]
    if renderer and not Events.disabled(renderer) then return renderer end
end

-- Everything an extension registered goes away with it.
function ExtApi.drop(id)
    for _kind, registry in pairs(contributions) do registry:remove_owner(id) end
    Events.remove_owner(id)
    Events.forget_problems(id)
    if ExtApi.modes then ExtApi.modes.remove_owner(id) end
    Providers.remove_owner(id)
end

local function copy(value, depth)
    if type(value) ~= "table" or depth == 0 then return value end
    local out = {}
    for k, v in pairs(value) do out[k] = copy(v, depth and depth - 1) end
    return out
end

-- Bundled contributions can resolve their own text at display time without
-- re-registering anything. An extension's literal name, label or title is
-- never treated as a message ID by the host.
local function localized(item, field, translate)
    local msgid = item[field]
    if not translate or type(msgid) ~= "string" then return item end
    item[field] = nil
    return setmetatable(item, { __index = function(_, key)
        if key == field then return translate(msgid) end
    end })
end

-- === Page components ======================================================

-- ui.page{ ... } takes either a list of components or a settings form
-- ({ sections = { { text, rows } } }, see ktui/ext_spec.lua).
local function components()
    local ui = {}
    function ui.page(t)
        t = t or {}
        t.kind = "page"
        return t
    end
    function ui.tabs(t) return { kind = "tabs", items = t.items or t, active = t.active, on_select = t.on_select } end
    function ui.hero(value, caption) return { kind = "hero", value = value, caption = caption } end
    function ui.choices(t) return { kind = "choices", items = t.items, get = t.get, set = t.set } end
    function ui.row(t) return { kind = "row", title = t.title, subtitle = t.subtitle, value = t.value, on_tap = t.on_tap } end
    function ui.toggle_row(title, ref) return { kind = "toggle", title = title, get = ref.get, set = ref.set } end
    function ui.text(text) return { kind = "text", text = text } end
    function ui.primary(label, on_tap) return { kind = "primary", label = label, on_tap = on_tap } end
    function ui.button(label, on_tap) return { kind = "button", label = label, on_tap = on_tap } end
    function ui.canvas(t)
        return { kind = "canvas", paint = t.paint, swipe = t.swipe, back = t.back }
    end
    return ui
end

-- === Build ================================================================

function ExtApi.build(app, entry)
    -- The presentation modes live above this layer: the app hands them over.
    ExtApi.modes = app.extension_modes and app:extension_modes()
    local id = entry.id
    local settings = app.state.settings
    settings.extension_settings = settings.extension_settings or {}
    if type(settings.extension_settings[id]) ~= "table" then settings.extension_settings[id] = {} end
    local namespace = settings.extension_settings[id]
    local function save() Storage.save_settings(settings) end

    local defaults = {}
    for _i, item in ipairs(entry.settings_schema or {}) do
        if item.default ~= nil then defaults[item.key] = item.default end
    end

    local function own(name)
        assert(type(name) == "string" and name:match("^[%w_%-]+$"), "invalid name: " .. tostring(name))
        return id .. "." .. name
    end

    local api = { id = id, version = 3, dir = entry.dir }

    function api.has(feature) return ExtApi.FEATURES[feature] == true end

    function api.log(message)
        pcall(Storage.append_debug, "[extension:" .. id .. "] " .. tostring(message))
    end

    -- A language may change while this API (and its tasks) stay alive.
    -- Remember misses as well as loaded catalogues for this extension.
    local catalogues = {}
    function api.t(msgid)
        if entry.locales then
            local lang = I18n.get_lang()
            local catalogue = catalogues[lang]
            if catalogue == nil then
                catalogue = I18n.read_po(entry.dir .. "/" .. entry.locales .. "/" .. lang .. ".po") or false
                catalogues[lang] = catalogue
            end
            if catalogue and catalogue[msgid] then return catalogue[msgid] end
        end
        return I18n.t(msgid)
    end

    function api.language()
        return I18n.get_lang()
    end

    function api.asset(path)
        path = tostring(path or "")
        if path == "" or path:find("%.%.") or path:sub(1, 1) == "/" then return nil end
        return entry.dir .. "/" .. path
    end

    -- One of the extension's own modules (<dir>/<name>.lua), loaded once.
    local modules = {}
    function api.load(name)
        if type(name) ~= "string" or not name:match("^[%w_%-]+$") then return nil, "invalid module name" end
        if modules[name] then return modules[name] end
        local chunk, err = loadfile(entry.dir .. "/" .. name .. ".lua")
        if not chunk then return nil, tostring(err) end
        local ok, result = pcall(chunk)
        if not ok then return nil, tostring(result) end
        modules[name] = result
        return result
    end

    -- === Storage ==========================================================

    api.store = {
        get = function(key, default)
            local value = namespace[key]
            if value ~= nil then return value end
            if defaults[key] ~= nil then return defaults[key] end
            return default
        end,
        set = function(key, value)
            namespace[key] = value
            save()
        end,
        all = function() return namespace end,
    }
    function api.store.ref(key, default)
        return {
            get = function() return api.store.get(key, default) end,
            set = function(value) api.store.set(key, value) end,
        }
    end

    function api.migrate(fn)
        local target = entry.data_version or 1
        local from = namespace._data_version
        if from and target > from then fn(from) end
        if from ~= target then api.store.set("_data_version", target) end
    end

    -- === Chat =============================================================

    local function chat_path() return app.state.current_chat_path end

    local function metadata(key, path)
        path = path or chat_path()
        local chat = path and Repo.load(path)
        local meta = chat and chat.header and chat.header.chat_metadata
        if not meta or key == nil then return meta end
        return meta[key]
    end

    local function set_metadata(key, value, path)
        path = path or chat_path()
        if not path or key == nil then return false end
        return Repo.update(path, function(chat)
            local meta = (chat.header and chat.header.chat_metadata) or {}
            meta[key] = value
            chat.header = { chat_metadata = meta }
        end)
    end

    api.store.chat = {
        get = function(key, default, path)
            local all = metadata("extensions", path)
            local value = all and all[id] and all[id][key]
            if value == nil then return default end
            return value
        end,
        set = function(key, value, path)
            local all = metadata("extensions", path) or {}
            all[id] = all[id] or {}
            all[id][key] = value
            return set_metadata("extensions", all, path)
        end,
    }

    local function find_message(message_id)
        for _i, msg in ipairs(app.state.messages or {}) do
            if msg.id == message_id then return msg end
        end
    end

    api.chat = {
        path = chat_path,
        messages = function() return copy(app.state.messages or {}, 2) end,
        character = function() return copy(app.state.current_character_data) end,
        -- The card image of the open character, for canvas painters.
        portrait = function() return app.state.current_character_file end,
        preset = function() return app.active_preset and copy(app:active_preset()) end,
        -- A copy without the secrets.
        connection = function()
            local conn = app.state.current_connection
            if not conn then return nil end
            local out = copy(conn)
            out.api_key, out.headers = nil, nil
            return out
        end,
        choose_connection = function()
            if app.choose_connection then app:choose_connection() end
        end,
        metadata = metadata,
        set_metadata = set_metadata,
        -- Change messages and persist them. fn gets the list of one chat file.
        update_messages = function(fn, path)
            path = path or chat_path()
            if not path or type(fn) ~= "function" then return false end
            return Repo.update(path, function(chat) fn(chat.messages or {}, chat.header or {}) end)
        end,
        message_data = function(message_id, key)
            local msg = find_message(message_id)
            local all = msg and msg.extra and msg.extra.extensions
            return all and all[id] and all[id][key]
        end,
        set_message_data = function(message_id, key, value)
            local msg = find_message(message_id)
            if not msg then return false end
            msg.extra = msg.extra or {}
            msg.extra.extensions = msg.extra.extensions or {}
            msg.extra.extensions[id] = msg.extra.extensions[id] or {}
            msg.extra.extensions[id][key] = value
            if app.bump_display then app:bump_display() end
            return app:session():save_message(msg)
        end,
        -- The player's next line, through the same path as the composer.
        send = function(text)
            if type(text) ~= "string" or text:match("^%s*$") then return false, "empty message" end
            if not chat_path() then return false, "no open chat" end
            if app.state.is_generating then return false, "a reply is still being generated" end
            app:_do_send_message(text)
            return true
        end,
        refresh = function()
            if app.bump_display then app:bump_display() end
            if app.refresh then app:refresh(true) end
        end,
    }

    -- === Background generation ===========================================

    -- One request in flight per extension, the rest wait in order.
    -- spec = { name, messages, opts, on_done, on_error, on_cancel, urgent }
    function api.generate(spec) return Tasks.start(id, spec) end
    function api.cancel(task) return Tasks.cancel(task) end
    function api.busy() return Tasks.busy(id) end

    -- === Registrations ====================================================

    api.events = {
        on = function(name, fn) Events.on(name, fn, id) end,
    }
    api.hooks = {
        add = function(name, fn, opts)
            Events.add_hook(name, fn, { owner = id, priority = opts and opts.priority })
        end,
    }
    api.macros = {
        add = function(name, fn)
            assert(type(name) == "string" and name:match("^[%w_]+$"), "invalid macro name")
            contributions.macros:register(name, { run = fn }, id)
        end,
    }
    api.tools = {
        register = function(spec)
            assert(type(spec.name) == "string" and spec.name:match("^[%w_%-]+$"), "invalid tool name")
            assert(type(spec.run) == "function", "a tool needs run()")
            -- APIs allow letters, digits, "_" and "-" only.
            contributions.tools:register((id .. "_" .. spec.name):gsub("[^%w_%-]", "_"):sub(1, 64), {
                description = spec.description or "",
                parameters = spec.parameters or { type = "object" },
                run = spec.run,
            }, id)
        end,
    }
    api.themes = {
        -- The native Book bar written as data: start from a copy and change
        -- what you want (the host's own default is this exact spec).
        defaults = function(kind)
            return require("kt/platform/theme_grid").default(kind)
        end,
        -- The data a theme reads outside the message changed: recompose.
        invalidate = function()
            ExtApi.theme_epoch = ExtApi.theme_epoch + 1
            if app.refresh then app:refresh(true) end
        end,
        -- Compile a grid spec to a message callback, to call from your own
        -- callback and add more on top of the same recorder.
        grid = function(spec)
            local Grid = require("kt/platform/theme_grid")
            local err = Grid.validate(spec)
            assert(not err, err)
            return Grid.compile(spec)
        end,
        register = function(spec)
            assert(type(spec.name) == "string" and spec.name ~= "", "theme name required")
            assert(spec.list or spec.book, "theme renderer required")
            local item = { name = spec.name }
            for _i, mode in ipairs({ "list", "book" }) do
                local renderer = spec[mode]
                if renderer then
                    -- One recorder, two doors: a hand-written callback or a
                    -- declarative grid compiled to the same callback.
                    local fn = renderer.message
                    if renderer.grid ~= nil then
                        assert(mode == "list" and fn == nil, "grid is a list layout, not combined with message")
                        local Grid = require("kt/platform/theme_grid")
                        local err = Grid.validate(renderer.grid)
                        assert(not err, err)
                        fn = Grid.compile(renderer.grid)
                    end
                    -- A shell places the page regions (list mode only); the
                    -- message callback is then optional.
                    -- Book data door: placeholders only ({speaker} {body}
                    -- {index} {role}), no logic; CSS classes carry conditions.
                    if mode == "book" and renderer.template ~= nil then
                        assert(fn == nil and type(renderer.template) == "string", "bad book template")
                        local user = renderer.user_template
                        assert(user == nil or type(user) == "string", "bad user_template")
                        local values
                        local function fill(text)
                            return (text:gsub("{(%l+)}", function(key) return values[key] end))
                        end
                        fn = function(m)
                            values = { speaker = m.speaker_html, body = m.body_html,
                                index = tostring(m.index), role = m.role }
                            return fill(m.role == "user" and user or renderer.template)
                        end
                    end
                    local shell
                    if renderer.shell ~= nil then
                        assert(mode == "list", "shell is a list layout")
                        -- A table is data; a function computes the same table
                        -- from the page (w, h, landscape) and is checked at use.
                        if type(renderer.shell) ~= "function" then
                            local err = require("kt/platform/theme_grid").validate_shell(renderer.shell)
                            assert(not err, err)
                        end
                        shell = renderer.shell
                    end
                    -- The Book's native parts: a region spec (data) or a draw
                    -- callback (Lua), on the same recorder as the messages.
                    local parts = {}
                    for _k, kind in ipairs({ "bar", "hud" }) do
                        local part = renderer[kind]
                        if part ~= nil then
                            assert(mode == "book" and type(part) == "table", kind .. " is a book part (a table)")
                            local Grid = require("kt/platform/theme_grid")
                            local draw, bounds = part.draw, Grid.VOCAB[kind].height
                            if draw == nil then
                                local err = Grid.validate_surface(part, kind)
                                assert(not err, err)
                                draw = Grid.compile_surface(part, kind)
                            else
                                assert(type(draw) == "function", kind .. ".draw must be a function")
                                assert(part.height == nil or (type(part.height) == "number"
                                    and part.height >= bounds[1] and part.height <= bounds[2]), "bad " .. kind .. " height")
                            end
                            local compact = part.collapsed
                            local ch = part.collapsed_height
                            if compact ~= nil or ch ~= nil then
                                assert(kind == "bar", "collapsed state belongs to a book bar")
                                assert(ch == nil or (type(ch) == "number" and (ch == 0 or ch >= 24)
                                    and ch <= (part.height or 88)), "bad collapsed_height")
                                if compact ~= nil then
                                    local err = Grid.validate_surface(compact, kind, true)
                                    assert(not err, err)
                                    compact = Grid.compile_surface(compact, kind)
                                end
                            end
                            if compact then
                                local expanded = draw
                                draw = function(ctx)
                                    if ctx.collapsed then return compact(ctx) end
                                    return expanded(ctx)
                                end
                            end
                            parts[kind] = { collapsible = ch ~= nil or compact ~= nil, collapsed_height = ch, owner = id, fn = draw, failures = 0, dir = entry.dir,
                                height = part.height or (kind == "bar" and 88 or 120) }
                        end
                    end
                    -- Document hooks (Book): the cover and the separator between
                    -- messages return HTML, with their own error budget.
                    for _k, hook in ipairs({ "cover", "separator" }) do
                        if renderer[hook] ~= nil then
                            assert(mode == "book" and type(renderer[hook]) == "function", hook .. " is a book function")
                            parts[hook] = { owner = id, fn = renderer[hook], failures = 0 }
                        end
                    end
                    assert(type(fn) == "function" or shell or parts.bar or parts.hud or parts.cover or parts.separator,
                        "message callback, grid, shell, bar, hud, cover or separator required")
                    -- Optional chat look (colors, fonts, avatars...: the same
                    -- schema as a chat theme). Without one the selected native
                    -- look stays under the composition.
                    local look = renderer.look
                    assert(look == nil or type(look) == "table", "look must be a table")
                    item[mode] = { owner = id, fn = fn, failures = 0, shell = shell, look = look, dir = entry.dir,
                        bar = parts.bar, hud = parts.hud, cover = parts.cover, separator = parts.separator,
                        css = type(renderer.css) == "string" and renderer.css or "" }
                end
            end
            local translate = entry.bundled and spec.translate_name == true and api.t
            contributions.themes:register(own(spec.id), localized(item, "name", translate), id)
        end,
    }
    api.actions = {
        add = function(spec)
            local item = copy(spec, 1)
            item.id = nil
            item.translate_label = nil
            local translate = entry.bundled and spec.translate_label == true and api.t
            contributions.actions:register(own(spec.id), localized(item, "label", translate), id)
        end,
    }
    api.screens = {
        register = function(spec)
            local item = copy(spec, 1)
            item.id = nil
            item.translate_title = nil
            local translate = entry.bundled and spec.translate_title == true and api.t
            contributions.screens:register(own(spec.id), localized(item, "title", translate), id)
        end,
        open = function(name, params)
            if app.show_extension_screen then app:show_extension_screen(own(name), params) end
        end,
    }
    api.modes = {
        register = function(spec)
            local mode_id = own(spec.id)
            ExtApi.modes.register(mode_id, {
                title = spec.title or entry.name,
                surface = "window",
                open = function(_app, path) if spec.open then spec.open(path) end end,
                mutated = spec.changed and function() spec.changed() end or nil,
                forget = spec.close and function() spec.close() end or nil,
            }, id)
        end,
    }
    api.providers = {
        register = function(spec)
            local provider = copy(spec, 1)
            local base = Providers.get("openai")
            for name, value in pairs(base) do
                if provider[name] == nil and name ~= "id" and name ~= "owner" then provider[name] = value end
            end
            provider.id, provider.title = nil, spec.title or entry.name
            Providers.register(own(spec.id), provider, id)
        end,
    }
    api.services = {
        provide = function(name, version, service)
            contributions.services:register(name, { version = version, service = service }, id)
        end,
        require = function(name, version)
            local item = contributions.services:get(name)
            if item and item.version == version then return item.service end
        end,
    }

    -- === Interface ========================================================

    api.ui = components()
    local function dialogs()
        return app.extension_dialogs and app:extension_dialogs() or {}
    end
    for _i, name in ipairs({ "input", "number", "sheet", "confirm", "toast", "reload", "back" }) do
        api.ui[name] = function(...)
            local fn = dialogs()[name]
            if fn then return fn(...) end
        end
    end

    return api
end

return ExtApi
