-- Extension API v3: the table an extension's entry function receives
-- (extensions/API.md). Everything registered here is recorded under the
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
local Context = require("kt/platform/ext_context")

local ExtApi = {}

ExtApi.FEATURES = {
    tools = true, sessions = true, library = true, ["library.personas"] = true, ["library.personas.export"] = true, ["library.actions"] = true, ["json.decode"] = true, ["json.encode"] = true,
    ["events"] = true, ["hooks"] = true, ["chat"] = true, ["store"] = true,
    ["generate"] = true, ["generate.indicator"] = true, ["macros"] = true, ["actions"] = true, ["screens"] = true,
    ["modes"] = true, ["providers"] = true, ["services"] = true, ["ui.canvas"] = true,
    ["menus.chat_menu"] = true, ["actions.character"] = true, ["actions.available"] = true, ["ui.form.wrap"] = true,
    themes = true, ["chat.commands"] = true, ["chat.participants"] = true,
    ["chat.display_text"] = true, ["reasoning.display"] = true, ["chat.update_message_extra"] = true, ["chat.swipe_extra"] = true, ["modes.select"] = true, ["connections"] = true,
    ["tools.availability"] = true, ["generation.identity"] = true,
    ["ui.collection"] = true,
    ["screens.immersive"] = true, ["screens.book_overlay"] = true, ["ui.input.context"] = true, ["ui.read"] = true, ["ui.sheet.toggle"] = true, ["ui.canvas.metrics"] = true, ["defer"] = true,
    ["ui.canvas.image"] = true, ["resources"] = true, ["resources.validate"] = true,
}

local contributions

function ExtApi.reset()
    contributions = {
        sessions = Registry.new("session profiles"),
        actions = Registry.new("actions"),
        menus = Registry.new("menus"),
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
function ExtApi.tools(ctx, current)
    local list, offered = {}, {}
    local function snapshot(context)
        local out={}
        for k,v in pairs(context or {}) do out[k]=v end
        return out
    end
    local function available(tool, context)
        if not tool.available then return true end
        local ok,result=Events.guard(tool.available,"tool.available",snapshot(context))
        return ok and result==true
    end
    for _i, tool in ipairs(contributions.tools:list()) do
        if Events.allows(tool.owner, ctx) and available(tool, ctx) then
            offered[tool.id] = tool
            list[#list + 1] = { name = tool.id, description = tool.description, parameters = tool.parameters }
        end
    end
    if not list[1] then return nil end
    return {
        list = list,
        run = function(call)
            if type(call) ~= "table" or type(call.name) ~= "string" then return "Error: invalid tool call" end
            local tool = contributions.tools:get(call.name)
            if not tool or offered[call.name] ~= tool then return "Error: unknown or unavailable tool" end
            local now=ctx
            if current then now=current() end
            if current and (not now or now.path~=ctx.path or now.generation_id~=ctx.generation_id) then
                return "Error: generation context changed"
            end
            if not available(tool,now) then return "Error: tool is no longer available" end
            local decoded, args = pcall(require("kt/core/util").decode_json, call.arguments)
            if not decoded or type(args) ~= "table" or type(call.arguments) ~= "string"
                    or not call.arguments:match("^%s*{") then
                return "Error: invalid tool arguments (expected a JSON object)"
            end
            local ok, result = pcall(function()
                return tostring(tool.run(args, snapshot(now)) or ""):sub(1, TOOL_RESULT_LIMIT)
            end)
            if not ok then
                local ok_log, logger = pcall(require, "logger")
                if ok_log then logger.warn("kotavern: tool", call.name, tostring(result)) end
                return "Error: the tool failed"
            end
            return result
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
    Tasks.invalidate(id)
    for _kind, registry in pairs(contributions) do registry:remove_owner(id) end
    Events.remove_owner(id)
    Events.forget_problems(id)
    if ExtApi.modes then ExtApi.modes.remove_owner(id) end
    Providers.remove_owner(id)
end

local function copy(value, depth, seen)
    if type(value) ~= "table" or depth == 0 then return value end
    seen = seen or {}
    if seen[value] then return seen[value] end
    local out = {}
    seen[value] = out
    for k, v in pairs(value) do out[k] = copy(v, depth and depth - 1, seen) end
    return out
end

local function serializable(value, stack)
    local kind = type(value)
    if kind == "nil" or kind == "boolean" or kind == "string" then return true end
    if kind == "number" then return value == value and math.abs(value) < math.huge end
    if kind ~= "table" then return false end
    stack = stack or {}
    if stack[value] then return false end
    stack[value] = true
    for k, v in pairs(value) do
        if (type(k) ~= "string" and type(k) ~= "number") or not serializable(v, stack) then
            return false
        end
    end
    stack[value] = nil
    return true
end

-- Contributions may explicitly opt into live translation without being
-- re-registered. Literal names, labels and titles remain literal by default.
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
    -- A collection owns the body and uses the native pager. Cells are built
    -- lazily: drawing one page must not open every record in the Library.
    function ui.collection(t)
        assert(type(t)=="table" and type(t.items)=="table" and type(t.render)=="function",
            "collection needs items and render(item, index)")
        assert(t.key==nil or type(t.key)=="string", "collection key must be a string")
        for _,name in ipairs{"columns","min_width","item_height"} do
            local n=t[name]
            assert(n==nil or (type(n)=="number" and n>=1 and n<=65535 and n==math.floor(n)),
                "invalid collection "..name)
        end
        return {kind="collection", items=t.items, render=t.render, key=t.key,
            columns=t.columns, min_width=t.min_width, item_height=t.item_height}
    end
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
    local task_owner = Tasks.activate(id)
    local settings = app.state.settings
    settings.extension_settings = settings.extension_settings or {}
    if type(settings.extension_settings[id]) ~= "table" then settings.extension_settings[id] = {} end
    local namespace = settings.extension_settings[id]
    local function save() return Storage.save_settings(settings) end
    local migrating = false

    local defaults = {}
    for _i, item in ipairs(entry.settings_schema or {}) do
        if item.default ~= nil then defaults[item.key] = item.default end
    end

    local function own(name)
        assert(type(name) == "string" and name:match("^[%w_%-]+$"), "invalid name: " .. tostring(name))
        return id .. "." .. name
    end

    local api = { id = id, version = 3, dir = entry.dir }

    api.sessions = require("kt/platform/ext_sessions").api(app, id,
        function() return Tasks.active(id, task_owner) end, copy, serializable)

    local library = require("kt/platform/ext_library").create(app)
    api.library = {}
    for name, method in pairs(library) do
        api.library[name] = function(...)
            if not Tasks.active(id, task_owner) then return nil, "extension_unloaded" end
            return method(...)
        end
    end
    api.json = require("kt/platform/ext_json").create()

    function api.has(feature) return ExtApi.FEATURES[feature] == true end
    function api.features()
        local out={}
        for feature,enabled in pairs(ExtApi.FEATURES) do if enabled then out[#out+1]=feature end end
        table.sort(out)
        return out
    end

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
                catalogue = I18n.package_catalogue(lang, function(locale)
                    return I18n.read_po(entry.dir .. "/" .. entry.locales .. "/" .. locale .. ".po")
                end) or false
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
    local modules, loaded_modules = {}, {}
    function api.load(name)
        if type(name) ~= "string" or not name:match("^[%w_%-]+$") then return nil, "invalid module name" end
        if loaded_modules[name] then return modules[name] end
        local chunk, err = loadfile(entry.dir .. "/" .. name .. ".lua")
        if not chunk then return nil, tostring(err) end
        local ok, result = pcall(chunk)
        if not ok then return nil, tostring(result) end
        modules[name], loaded_modules[name] = result, true
        return result
    end

    -- === Storage ==========================================================

    api.store = {
        get = function(key, default)
            local value = namespace[key]
            if value ~= nil then return copy(value) end
            if defaults[key] ~= nil then return copy(defaults[key]) end
            return copy(default)
        end,
        set = function(key, value)
            if type(key) ~= "string" or not serializable(value) then return false, "invalid storage value" end
            local previous = namespace[key]
            namespace[key] = copy(value)
            if migrating then return true end
            local ok, err = save()
            if not ok then namespace[key] = previous end
            return ok, err
        end,
        all = function() return copy(namespace) end,
    }
    function api.store.ref(key, default)
        return {
            get = function() return api.store.get(key, default) end,
            set = function(value) return api.store.set(key, value) end,
        }
    end

    function api.migrate(fn)
        local target = entry.data_version or 1
        local from = namespace._data_version
        assert(type(target) == "number" and target >= 1 and target % 1 == 0, "invalid data version")
        assert(from == nil or (type(from) == "number" and from >= 1 and from % 1 == 0), "invalid stored data version")
        if from and from >= target then return true end
        local original = namespace
        namespace = copy(original)
        migrating = true
        local ok, err = pcall(function()
            if from then fn(from) end
            namespace._data_version = target
        end)
        migrating = false
        if not ok then namespace = original; error(err, 0) end
        settings.extension_settings[id] = namespace
        local saved, save_err = save()
        if not saved then
            namespace = original
            settings.extension_settings[id] = original
            error(tostring(save_err or "could not persist migration"), 0)
        end
        return true
    end

    -- === Chat =============================================================

    local function chat_path() return app.state.current_chat_path end

    local function allowed(path)
        path = path or chat_path()
        if type(path) == "string" and path:find("/extension_sessions/",1,true) and not Tasks.active(id,task_owner) then return false end
        return require("kt/platform/ext_sessions").allows_path(app,id,path)
    end

    local function metadata(key, path)
        path = path or chat_path()
        local header = path and allowed(path) and Storage.chat_header(path)
        if not header then return nil end
        local meta = require("kt/domain/models").from_st_header(header)
        if key == nil then return copy(meta) end
        return copy(meta[key])
    end

    local function set_metadata(key, value, path)
        path = path or chat_path()
        if not path or not allowed(path) or type(key) ~= "string" or not serializable(value) then return false end
        return Repo.update(path, function(chat)
            local meta = (chat.header and chat.header.chat_metadata) or {}
            meta[key] = copy(value)
            chat.header = { chat_metadata = meta }
        end)
    end

    api.store.chat = {
        get = function(key, default, path)
            local all = metadata("extensions", path)
            local owner = type(all) == "table" and all[id]
            local value
            if type(owner) == "table" then value = owner[key] end
            if value == nil then return default end
            return value
        end,
        set = function(key, value, path)
            local all = metadata("extensions", path)
            if all ~= nil and type(all) ~= "table" then return false end
            all = all or {}
            if all[id] ~= nil and type(all[id]) ~= "table" then return false end
            all[id] = all[id] or {}
            all[id][key] = copy(value)
            return set_metadata("extensions", all, path)
        end,
    }

    local function find_message(message_id)
        if not allowed() or type(message_id) ~= "string" or message_id == "" then return nil end
        for _i, msg in ipairs(app.state.messages or {}) do
            if msg.id == message_id then return msg end
        end
    end

    local function refresh_display()
        if app.refresh_extension_display then return app:refresh_extension_display() end
        if app.bump_display then app:bump_display() end
        if app.refresh then app:refresh(true) end
    end

    local function rendered(msg)
        if not msg then return nil,"message_not_found" end
        if app._extension_display_guard then return nil,"recursive_display_request" end
        app._extension_display_guard=true
        local ok,text=pcall(app.reader_text,app,msg,msg.content or "")
        app._extension_display_guard=nil
        if not ok then return nil,"display_failed" end
        return text
    end

    api.chat = {
        path = chat_path,
        swipe_extra = require("kt/domain/models").swipe_extra,
        status = function() return Context.status(app) end,
        commands = function(message_id) return Context.commands(app,message_id) end,
        run = function(command,options)
            if not allowed() then return false, "session_not_shared" end
            return Context.run(app,command,options)
        end,
        participants = function() return Context.participants(app) end,
        participant = function(actor_id) return copy(Context.participant(app,actor_id)) end,
        message = function(message_id) return copy(find_message(message_id)) end,
        display_text = function(message_id) return rendered(find_message(message_id)) end,
        -- Recover deferred input on the next composer open, including after
        -- extension unload. expected enables a compare-and-set clear.
        draft = function(path)
            if not allowed(path) then return nil end
            return app:chat_draft(path)
        end,
        set_draft = function(text, path, expected)
            if not allowed(path) then return false, "session_not_shared" end
            return app:set_chat_draft(text, path, expected)
        end,
        count = function() return allowed() and #(app.state.messages or {}) or 0 end,
        messages = function(first, limit, options)
            local messages = allowed() and app.state.messages or {}
            if first == nil and limit == nil and not (options and options.display) then return copy(messages) end
            first = math.max(1, math.floor(tonumber(first) or 1))
            limit = math.max(0, math.floor(tonumber(limit) or #messages))
            local out = {}
            for i = first, math.min(#messages, first + limit - 1) do
                local message=copy(messages[i])
                if options and options.display then message.display_text=rendered(messages[i]) end
                out[#out + 1] = message
            end
            return out
        end,
        character = function() return copy(app.state.current_character_data) end,
        -- The card image of the open character, for canvas painters.
        portrait = function() return app.state.current_character_file end,
        preset = function() return app.active_preset and copy(app:active_preset()) end,
        -- A copy without the secrets.
        connection = function()
            local conn = app.state.current_connection
            if not conn then return nil end
            local out = copy(conn)
            out.api_key, out.headers, out.extra_headers = nil, nil, nil
            return out
        end,
        choose_connection = function()
            if Tasks.active(id,task_owner) and app.choose_connection then app:choose_connection() end
        end,
        metadata = metadata,
        set_metadata = set_metadata,
        -- Change messages and persist them. fn gets the list of one chat file.
        update_messages = function(fn, path)
            path = path or chat_path()
            if not path or not allowed(path) or type(fn) ~= "function" then return false end
            -- A single committed snapshot is shared by disk and the active
            -- session. Do not replace an in-flight generation's live messages.
            local active = path == chat_path()
            if active and app.state.is_generating then return false, "generation in progress" end
            local chat
            if active then
                local header = Storage.chat_header(path)
                if header then
                    chat = { header = { chat_metadata = copy(require("kt/domain/models").from_st_header(header)) },
                        messages = copy(app.state.messages or {}) }
                end
            else
                chat = Repo.load(path)
            end
            if not chat then return false, "chat not found" end
            -- Record immutable references to narrative fields only. A metadata
            -- write (translation, summary, extension settings) must not
            -- invalidate other extensions' history checkpoints.
            local before = {}
            for i, msg in ipairs(chat.messages) do
                before[i] = { id=msg.id, content=msg.content, role=msg.role,
                    name=msg.name, hidden=msg.hidden, swipe_id=msg.swipe_id,
                    speaker_id=msg.speaker_id, image=msg.image, reasoning=msg.reasoning }
            end
            local ok, result = pcall(fn, chat.messages, chat.header)
            if not ok or result == false then return false, ok and "cancelled" or tostring(result) end
            if type(chat.header.chat_metadata) ~= "table" or not serializable(chat) then
                return false, "invalid chat data"
            end
            local seen = {}
            for _, msg in ipairs(chat.messages) do
                if type(msg) ~= "table" or type(msg.content) ~= "string" or type(msg.role) ~= "string" then
                    return false, "invalid message"
                end
                if msg.id == nil then msg.id = Repo.new_id() end
                if type(msg.id) ~= "string" or seen[msg.id] then return false, "invalid message id" end
                seen[msg.id] = true
            end
            local changed_index, changed_id
            for i = 1, math.max(#before, #chat.messages) do
                local old, new = before[i], chat.messages[i]
                if not old or not new or old.id ~= new.id or old.content ~= new.content
                    or old.role ~= new.role or old.name ~= new.name or old.hidden ~= new.hidden
                    or old.swipe_id ~= new.swipe_id or old.speaker_id ~= new.speaker_id
                    or old.image ~= new.image or old.reasoning ~= new.reasoning then
                    changed_index, changed_id = i, old and old.id or new.id
                    break
                end
            end
            local wrote, saved = pcall(Repo.save, path, chat)
            if not wrote or not saved then return false, "could not save chat" end
            if active and path == chat_path() then
                local messages, by_id = app.state.messages, {}
                -- Keep list and surviving message identities: session and
                -- presentation adapters may have references to them.
                for i = #messages, 1, -1 do
                    if messages[i].id then by_id[messages[i].id] = messages[i] end
                    messages[i] = nil
                end
                for i, msg in ipairs(chat.messages) do
                    local original = by_id[msg.id]
                    if original then
                        for k in pairs(original) do original[k] = nil end
                        for k, v in pairs(msg) do original[k] = v end
                    end
                    messages[i] = original or msg
                end
                refresh_display()
            end
            if changed_index then
                Events.emit("message.changed", {path=path,id=changed_id,index=changed_index})
            end
            return true
        end,
        -- A shared ST-compatible extra field update is a single-message
        -- transaction. Prefer set_message_data for private extension data.
        update_message_extra = function(message_id, fn)
            local msg = find_message(message_id)
            if not msg or type(fn) ~= "function" then return false, "invalid message or callback" end
            local old = msg.extra
            if old ~= nil and type(old) ~= "table" then return false, "invalid extra data" end
            local extra = copy(old or {})
            local ok, result = pcall(fn, extra)
            if not ok or result == false then return false, ok and "cancelled" or tostring(result) end
            if not serializable(extra) then return false, "invalid extra data" end
            -- Recheck identity after callback; a nested mutation must not be
            -- overwritten by a delayed transaction.
            if find_message(message_id) ~= msg or msg.extra ~= old then return false, "message changed" end
            msg.extra = extra
            if not app:session():save_message(msg) then msg.extra = old; return false, "could not save message" end
            refresh_display()
            return true
        end,
        message_data = function(message_id, key)
            local msg = find_message(message_id)
            local all = msg and type(msg.extra) == "table" and msg.extra.extensions
            local owner = type(all) == "table" and all[id]
            if type(owner) == "table" then return copy(owner[key]) end
        end,
        set_message_data = function(message_id, key, value)
            local msg = find_message(message_id)
            if not msg then return false end
            if type(key) ~= "string" or not serializable(value) then return false end
            local old = msg.extra
            if old ~= nil and type(old) ~= "table" then return false end
            local extra = copy(old or {})
            if extra.extensions ~= nil and type(extra.extensions) ~= "table" then return false end
            extra.extensions = extra.extensions or {}
            if extra.extensions[id] ~= nil and type(extra.extensions[id]) ~= "table" then return false end
            extra.extensions[id] = extra.extensions[id] or {}
            extra.extensions[id][key] = copy(value)
            msg.extra = extra
            if not app:session():save_message(msg) then msg.extra = old; return false end
            refresh_display()
            return true
        end,
        -- The player's next line, through the same path as the composer.
        send = function(text)
            if type(text) ~= "string" or text:match("^%s*$") then return false, "empty message" end
            if not chat_path() then return false, "no open chat" end
            if not allowed() then return false, "session_not_shared" end
            if app.state.is_generating then return false, "a reply is still being generated" end
            return app:_do_send_message(text)
        end,
        refresh = refresh_display,
    }

    local function guarded_ui(fn, path, book_scope)
        if type(fn)~="function" then return fn end
        local epoch=app._workspace_epoch
        local book=book_scope~=false and app.state.book_active
        local book_epoch=app._book_ui_epoch
        return function(...)
            if not Tasks.active(id,task_owner) or chat_path()~=path or app._workspace_epoch~=epoch
                or (book and (not app.state.book_active or app._book_ui_epoch~=book_epoch)) then return end
            local ok,result=pcall(fn,...)
            if not ok then api.log("UI callback failed: "..tostring(result));return end
            return result
        end
    end

    function api.defer(fn)
        if type(fn)~="function" or not Tasks.active(id,task_owner) then return false,"unavailable" end
        require("ui/uimanager"):nextTick(guarded_ui(fn,chat_path(),false))
        return true
    end

    local resources
    local function resource_api()
        if not resources then
            resources=require("kt/platform/ext_resources").build(entry.dir,
                Storage.kotavern_root().."/extension_resources/"..id,
                require("libs/libkoreader-lfs"),require("kt/core/util").uuid)
        end
        return resources
    end
    api.resources = {
        list=function(prefix,source) return resource_api().list(prefix,source) end,
        path=function(name,source) return resource_api().path(name,source) end,
        remove=function(name)
            if not Tasks.active(id,task_owner) then return false,"extension_unloaded" end
            return resource_api().remove(name)
        end,
        import=function(spec)
            if not Tasks.active(id,task_owner) or not app.choose_file_path then return false,"unavailable" end
            if type(spec)~="table" or type(spec.on_done)~="function"
                or (spec.validate~=nil and type(spec.validate)~="function") then return false,"invalid_import_spec" end
            local opts=copy(spec)
            local owner_path=chat_path()
            local widget=app:choose_file_path(guarded_ui(function(source)
                local ok,entry_or_err,err=pcall(resource_api().import_selected,source,opts)
                if not ok then opts.on_done(nil,"import_failed") else opts.on_done(entry_or_err,err) end
            end,owner_path),nil,app.state.book_active and true or nil)
            if app.state.book_active then require("ktui/book_overlay").track(app,widget) end
            return true
        end,
    }

    api.connections = {
        current = function() return Context.connection_info(app.state.current_connection) end,
        list = function()
            local out={}
            for _,conn in ipairs(Storage.list_connections()) do out[#out+1]=Context.connection_info(conn) end
            return out
        end,
    }

    -- === Background generation ===========================================

    -- One request in flight per extension, the rest wait in order.
    -- spec = { name, messages, opts, on_done, on_error, on_cancel, urgent }
    function api.generate(spec)
        if not allowed() then return nil,"session_not_shared" end
        return Tasks.start(id, spec, task_owner)
    end
    function api.cancel(task)
        return Tasks.owns(id, task_owner, task) and Tasks.cancel(task)
    end
    function api.busy()
        return Tasks.active(id, task_owner) and Tasks.busy(id)
    end

    -- === Registrations ====================================================

    local event_names={"app.suspend","chat.opened","generation.started","generation.delta","generation.finished",
        "message.added","message.changed","message.swiped","message.deleted"}
    local hook_names={"input","reply","display","reasoning.display","prompt.build"}
    local function known(names,name)
        for _,value in ipairs(names) do if value==name then return true end end
        return false
    end
    api.events = {
        list=function() return copy(event_names) end,
        on = function(name, fn)
            if type(fn)~="function" then return false,"invalid_callback" end
            if not known(event_names,name) then api.log("Unknown event: "..tostring(name));return false,"unknown_event" end
            Events.on(name, fn, id)
            return true
        end,
    }
    api.hooks = {
        list=function() return copy(hook_names) end,
        add = function(name, fn, opts)
            if type(fn)~="function" then return false,"invalid_callback" end
            if not known(hook_names,name) then api.log("Unknown hook: "..tostring(name));return false,"unknown_hook" end
            local priority=opts and opts.priority
            if priority~=nil and (type(priority)~="number" or priority~=priority or math.abs(priority)==math.huge) then
                return false,"invalid_priority"
            end
            Events.add_hook(name, fn, { owner = id, priority = priority })
            return true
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
            assert(spec.available==nil or type(spec.available)=="function","available must be a function")
            local name=(id .. "_" .. spec.name):gsub("[^%w_%-]", "_"):sub(1, 64)
            contributions.tools:register(name, {
                description = spec.description or "",
                parameters = spec.parameters or { type = "object" },
                run = spec.run,
                available = spec.available and { fn=spec.available, owner=id, failures=0 } or nil,
            }, id)
            return name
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
            if app.invalidate_book_theme then app:invalidate_book_theme() end
        end,
        -- Compile a grid spec to a message callback, to call from your own
        -- callback and add more on top of the same recorder.
        grid = function(spec)
            local Grid = require("kt/platform/theme_grid")
            local err = Grid.validate(spec)
            assert(not err, err)
            return Grid.compile(spec)
        end,
        -- The Book equivalent of grid(): combine a declarative surface with
        -- Lua adjustments to the same recorder.
        surface = function(kind, spec)
            assert(kind == "bar" or kind == "hud", "unknown book surface")
            local Grid = require("kt/platform/theme_grid")
            local err = Grid.validate_surface(spec, kind)
            assert(not err, err)
            return Grid.compile_surface(spec, kind)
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
            local translate = spec.translate_name == true and api.t
            contributions.themes:register(own(spec.id), localized(item, "name", translate), id)
        end,
    }
    local action_places={"chat_menu","message","menu_item","character"}
    local screen_places={"chat_menu","library","settings"}
    local function placements(spec,names)
        if spec.where==nil then return true end
        if type(spec.where)~="table" then return false end
        for _,place in ipairs(spec.where)do if not known(names,place) then return false end end
        return true
    end
    api.actions = {
        places = function() return copy(action_places) end,
        add = function(spec)
            assert(type(spec)=="table" and type(spec.run)=="function","action needs run()")
            if type(spec.where) == "string" then spec = copy(spec,1); spec.where = {spec.where} end
            if not placements(spec,action_places) then api.log("Unknown action placement");return nil,"unknown_placement" end
            local item = copy(spec, 1)
            item.id = nil
            item.translate_label = nil
            assert(spec.available == nil or type(spec.available) == "function", "available must be a function")
            item.available = spec.available and {fn=spec.available, owner=id, failures=0} or nil
            local translate = spec.translate_label == true and api.t
            item.order=tonumber(item.order)
            local key=own(spec.id)
            contributions.actions:register(key, localized(item, "label", translate), id)
            return key
        end,
    }
    api.menus = {
        register = function(spec)
            if not Tasks.active(id, task_owner) then return nil, "extension_unloaded" end
            if type(spec) ~= "table" or spec.where ~= "chat_menu" or type(spec.build) ~= "function" then
                return nil, "invalid_menu"
            end
            local scope = spec.scope or "owned"
            if scope ~= "owned" and scope ~= "chat" then return nil, "invalid_scope" end
            if spec.profile ~= nil and (scope ~= "owned" or type(spec.profile) ~= "string") then
                return nil, "invalid_profile"
            end
            local key = own(spec.id)
            contributions.menus:register(key, {scope=scope, profile=spec.profile,
                order=tonumber(spec.order), fn=spec.build, failures=0}, id)
            return key
        end,
    }
    api.screens = {
        places=function() return copy(screen_places) end,
        register = function(spec)
            assert(type(spec)=="table" and type(spec.build)=="function","screen needs build()")
            if not placements(spec,screen_places) then api.log("Unknown screen placement");return nil,"unknown_placement" end
            local item = copy(spec, 1)
            item.id = nil
            assert(item.chrome==nil or item.chrome=="standard" or item.chrome=="immersive","invalid screen chrome")
            item.translate_title = nil
            local translate = spec.translate_title == true and api.t
            item.order=tonumber(item.order)
            local key=own(spec.id)
            contributions.screens:register(key, localized(item, "title", translate), id)
            return key
        end,
        open = function(name, params)
            local key=own(name)
            if not contributions.screens:get(key) then return false,"unknown_screen" end
            if not app.show_extension_screen then return false,"unavailable" end
            if not Tasks.active(id,task_owner) then return false,"extension_unloaded" end
            local ok,err=app:show_extension_screen(key,params)
            if ok==false then return false,err end
            return true
        end,
    }
    api.modes = {
        current = function() return Context.mode(app) end,
        list = function()
            local out={}
            for _,mode in ipairs(ExtApi.modes.list()) do
                out[#out+1]={id=mode.id,title=mode.title or I18n.t(mode.id=="book" and "Book" or "List")}
            end
            return out
        end,
        select = function(name)
            if app.state.extension_session then return false,"session_mode_fixed" end
            if type(name)~="string" then return false,"invalid_mode" end
            local key=ExtApi.modes.get(name) and name or id.."."..name
            if not ExtApi.modes.get(key) then return false,"unknown_mode" end
            app:set_chat_mode(key)
            return true
        end,
        register = function(spec)
            assert(type(spec)=="table" and type(spec.open)=="function","mode needs open()")
            local mode_id = own(spec.id)
            local mode = {
                title = spec.title or entry.name, order=tonumber(spec.order),
                surface = "window",
                open = function(_app, path) if spec.open then spec.open(path) end end,
                mutated = spec.changed and function(_app, opts)
                    spec.changed(chat_path(), copy(opts))
                end or nil,
                leave = (spec.leave or spec.close) and function(_app, path, reason)
                    (spec.leave or spec.close)(path, reason)
                end or nil,
                forget = spec.forget and function(_app, path) spec.forget(path) end or nil,
            }
            ExtApi.modes.register(mode_id, localized(mode,"title",spec.translate_title==true and api.t), id)
            return mode_id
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
            provider.translate_title = nil
            Providers.register(own(spec.id), localized(provider, "title", spec.translate_title == true and api.t), id)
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
    function api.ui.image_info(path, decode)
        return require("ktui/primitives").image_info(path, decode)
    end
    function api.ui.pick_file(on_done)
        if not Tasks.active(id,task_owner) or type(on_done)~="function" or not app.choose_file_path then return false end
        local owner_path=chat_path()
        local widget=app:choose_file_path(guarded_ui(on_done,owner_path),nil,app.state.book_active and true or nil)
        if app.state.book_active then require("ktui/book_overlay").track(app,widget) end
        return true
    end
    function api.ui.repaint()
        if not Tasks.active(id,task_owner) then return false end
        local overlay=app._extension_book_overlay
        local screen=overlay and overlay.app.state.extension_screen
        if type(screen)=="string" and screen:sub(1,#id+1)==id.."." then
            overlay:refresh();return true
        end
        if Tasks.active(id,task_owner) and app.state.page=="extension_screen"
            and type(app.state.extension_screen)=="string"
            and app.state.extension_screen:sub(1,#id+1)==id.."." then app:refresh();return true end
        return false
    end
    local function dialogs()
        return app.extension_dialogs and app:extension_dialogs() or {}
    end
    for _i, name in ipairs({ "toast", "reload", "back" }) do
        api.ui[name] = function(...)
            if not Tasks.active(id,task_owner) then return false,"extension_unloaded" end
            local fn = dialogs()[name]
            if fn then return fn(...) end
        end
    end
    api.ui.input=function(title,value,hint,label,fn,multiline,options)
        if not Tasks.active(id,task_owner) then return false,"extension_unloaded" end
        if type(fn)~="function" then return false,"invalid_callback" end
        if options~=nil and (type(options)~="table" or (options.context~=nil and type(options.context)~="string")) then
            return false,"invalid_options"
        end
        local dialog=dialogs().input
        if dialog then
            dialog(title,value,hint,label,guarded_ui(fn,chat_path()),multiline,options)
            return true
        end
        return false,"unavailable"
    end
    api.ui.read=function(spec)
        if not Tasks.active(id,task_owner) then return false,"extension_unloaded" end
        if type(spec)~="table" or type(spec.title)~="string" or type(spec.text)~="string"
            or (spec.actions~=nil and type(spec.actions)~="table") then return false,"invalid_arguments" end
        local out={title=spec.title,text=spec.text,actions={}}
        local path=chat_path()
        -- A short action list preserves the native viewer's reading area.
        if spec.actions and #spec.actions>3 then return false,"too_many_actions" end
        for _,action in ipairs(spec.actions or {}) do
            if type(action)~="table" or type(action.label)~="string" or action.label==""
                or type(action.on_tap)~="function" then return false,"invalid_action" end
            out.actions[#out.actions+1]={label=action.label,on_tap=guarded_ui(action.on_tap,path)}
        end
        local dialog=dialogs().read
        if not dialog then return false,"unavailable" end
        dialog(out)
        return true
    end
    api.ui.number=function(spec)
        if not Tasks.active(id,task_owner) then return false,"extension_unloaded" end
        if type(spec)~="table" then return false,"invalid_arguments" end
        local dialog=dialogs().number
        if dialog then
            local out=copy(spec,1);out.callback=guarded_ui(out.callback,chat_path())
            return dialog(out)
        end
    end
    api.ui.sheet=function(spec)
        if not Tasks.active(id,task_owner) then return false,"extension_unloaded" end
        if type(spec)~="table" then return false,"invalid_arguments" end
        local dialog=dialogs().sheet
        if dialog then
            local out=copy(spec);local path=chat_path()
            out.on_close=guarded_ui(out.on_close,path)
            for _,action in ipairs(out.actions or {}) do action.on_tap=guarded_ui(action.on_tap,path) end
            for _,action in ipairs(out.quick or {}) do action.on_tap=guarded_ui(action.on_tap,path) end
            return dialog(out)
        end
    end
    api.ui.confirm=function(spec)
        if not Tasks.active(id,task_owner) then return false,"extension_unloaded" end
        if type(spec)~="table" then return false,"invalid_arguments" end
        local dialog=dialogs().confirm
        if dialog then
            local out=copy(spec,1);out.on_ok=guarded_ui(out.on_ok,chat_path())
            return dialog(out)
        end
    end

    return api
end

return ExtApi
