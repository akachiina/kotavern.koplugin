-- Extension-owned conversations use the normal JSONL history and native List.
-- Keep them outside the roleplay index; never manufacture a character file.
local Storage = require("kt/files/storage")
local Repo = require("kt/files/chat_repo")
local Events = require("kt/platform/events")
local Util = require("kt/core/util")
local Sessions = {}

local function token(s)
    return type(s) == "string" and #s <= 128 and s:match("^[%w_%-]+$") ~= nil
end

local function dir(owner, create)
    if not token(owner) then return end
    local root = Storage.data_dir() .. "/extension_sessions"
    local d = root .. "/" .. owner
    if create then
        local lfs = require("libs/libkoreader-lfs")
        Storage.ensure_data_dirs()
        for _, path in ipairs({ root, d }) do
            if lfs.attributes(path, "mode") ~= "directory" and not lfs.mkdir(path) then return end
        end
    end
    return d
end

local function location(owner, id)
    local d = dir(owner)
    if token(id) and d then return d .. "/" .. id .. ".jsonl" end
end

local function describe(owner, id, meta)
    if not meta or meta.session_owner ~= owner or meta.chat_id ~= id or not token(meta.session_profile) then return end
    return { id = id, owner = owner, profile = meta.session_profile, title = meta.chat_name,
        session_id = id, connection_id = meta.connection_id }
end

local function get(owner, id)
    local path = location(owner, id)
    local header = path and Storage.chat_header(path)
    local meta = header and header.chat_metadata
    return describe(owner, id, meta), path, meta
end

local function profile(owner, key)
    return token(key) and require("kt/platform/ext_api").registry("sessions"):get(owner .. "." .. key)
end

-- Cooperative API access to an explicitly named workspace does not become
-- public when its owner closes it. Sharing only lasts while that session is
-- active. Ordinary chat paths retain their existing public contract.
function Sessions.allows_path(app, owner, path)
    if not path then return true end
    if type(path) ~= "string" then return false end
    if not path:find("/extension_sessions/", 1, true) then return true end
    local prefix = Storage.data_dir() .. "/extension_sessions/"
    if path:sub(1,#prefix) ~= prefix then return false end
    local file_owner, key = path:sub(#prefix + 1):match("^([%w_%-]+)/([%w_%-]+)%.jsonl$")
    if not file_owner then return false end
    local active = app.state.extension_session
    if active and app.state.current_chat_path == path and active.owner == file_owner and active.id == key then
        return Events.allows(owner,{path=path})
    end
    return owner == file_owner
end

local function find_connection(id)
    if id == nil then return nil end
    for _, c in ipairs(Storage.list_connections()) do
        if c.id == id then return c end
    end
end

function Sessions.api(app, owner, live, copy, serializable)
    local api = {}
    function api.register(spec)
        if not live() then return nil, "extension_unloaded" end
        if type(spec) ~= "table" or not token(spec.id) or type(spec.title) ~= "string" or
                (type(spec.instructions) ~= "function" and type(spec.instructions) ~= "string") then
            return nil, "invalid_profile"
        end
        local allowed = {}
        for _, other in ipairs(type(spec.shared_with) == "table" and spec.shared_with or {}) do
            if not token(other) then return nil, "invalid_owner" end
            allowed[other] = true
        end
        local key = owner .. "." .. spec.id
        if profile(owner, spec.id) then return nil, "duplicate_profile" end
        require("kt/platform/ext_api").registry("sessions"):register(key, {
            title = spec.title, instructions = spec.instructions, shared_with = allowed,
        }, owner)
        return spec.id
    end
    function api.create(spec)
        if not live() then return nil, "extension_unloaded" end
        if type(spec) ~= "table" or not profile(owner, spec.profile) then return nil, "unknown_profile" end
        local title = type(spec.title) == "string" and Util.trim(spec.title)
        if not title or title == "" or #title > 256 then return nil, "invalid_title" end
        if spec.initial_message ~= nil and (type(spec.initial_message) ~= "string" or #spec.initial_message > 65536) then
            return nil, "invalid_initial_message"
        end
        if spec.connection_id ~= nil and not find_connection(spec.connection_id) then return nil, "unknown_connection" end
        local lfs = require("libs/libkoreader-lfs")
        if not dir(owner, true) then return nil, "storage_error" end
        local id, path
        repeat id = Util.uuid(); path = location(owner, id) until not lfs.attributes(path)
        local meta = { session_owner = owner, session_profile = spec.profile, chat_id = id,
            character_name = profile(owner, spec.profile).title, chat_name = title, connection_id = spec.connection_id }
        local messages = {}
        if spec.initial_message and spec.initial_message ~= "" then
            messages[1] = { id = Repo.new_id(), role = "assistant", name = meta.character_name,
                send_date = os.time(), content = spec.initial_message }
        end
        if not Repo.save(path, { header = {chat_metadata=meta}, messages = messages }) then return nil, "storage_error" end
        return describe(owner, id, meta)
    end
    function api.list(key)
        if not live() then return {}, "extension_unloaded" end
        local d, lfs = dir(owner), require("libs/libkoreader-lfs")
        local out = {}
        if d and lfs.attributes(d, "mode") == "directory" then
            for file in lfs.dir(d) do
                local id = file:match("^([%w_%-]+)%.jsonl$")
                local info = id and get(owner, id)
                if info and (not key or info.profile == key) then out[#out + 1] = info end
            end
        end
        table.sort(out, function(a,b) if a.title == b.title then return a.id < b.id end; return a.title < b.title end)
        return out
    end
    function api.current()
        local info = app.state.extension_session
        if live() and info and info.owner == owner then
            local out = copy(info)
            out.connection_id = app.state.current_connection and app.state.current_connection.id
            return out
        end
    end
    function api.get_data(id, key, default)
        if not live() then return nil, "extension_unloaded" end
        local info, _, meta = get(owner, id)
        if not info then return nil, "unknown_session" end
        local value = meta.session_data and meta.session_data[key]
        if value == nil then value = default end
        return copy(value)
    end
    function api.set_data(id, key, value)
        if not live() then return false, "extension_unloaded" end
        if not token(key) or not serializable(value) then return false, "invalid_data" end
        local info, path = get(owner, id)
        if not info then return false, "unknown_session" end
        local ok = Repo.update(path, function(chat)
            local meta = chat.header.chat_metadata
            if not describe(owner, id, meta) then return false end
            meta.session_data = meta.session_data or {}
            meta.session_data[key] = copy(value)
        end)
        if not ok then return false, "storage_error" end
        return true
    end
    function api.open(id)
        if not live() then return false, "extension_unloaded" end
        local info, path = get(owner, id)
        if not info then return false, "unknown_session" end
        return Sessions.open(app, info, path)
    end
    function api.close()
        if not api.current() then return false, "no_session" end
        return Sessions.leave(app)
    end
    function api.delete(id)
        if not live() then return false, "extension_unloaded" end
        local info, path = get(owner, id)
        if not info then return false, "unknown_session" end
        if app.state.current_chat_path == path then Sessions.leave(app) end
        if not os.remove(path) then return false, "storage_error" end
        return true
    end
    return api
end

-- Store only the return route, not another in-memory copy of a long chat.
local function route(app)
    local s = app.state
    return { page=s.page, history=s.history, screen=s.extension_screen, params=s.extension_params,
        stack=app._extension_screen_stack, path=s.current_chat_path, session=s.extension_session,
        connection=s.current_connection, pending_image=s.pending_image,
        user_scrolled_up=s.user_scrolled_up, offset=s.scroll[app:scroll_key()] }
end

local function activate(app, info, path, connection)
    local p = profile(info.owner, info.profile)
    if not p then return false, "unknown_profile" end
    if app.state.extension_session then
        require("kt/platform/ext_tasks").cancel_scope(app.state.current_chat_path)
    end
    if not app:_load_chat_state(nil, path, connection) then return false, "read_failed" end
    app._workspace_epoch = {}
    app.state.extension_session = info
    app.state.current_character = p.title
    app.state.current_character_data = nil
    Events.set_scope(path, info, p.shared_with)
    return true
end

function Sessions.open(app, info, path)
    local s = app.state
    if s.is_generating and s.current_chat_path ~= path then return false, "generating" end
    if s.book_active then return false, "reader_open" end
    if s.current_chat_path == path and s.extension_session then
        app:navigate("chat")
        return true
    end
    if app._session_frames and #app._session_frames >= 4 then return false, "navigation_limit" end
    local back = route(app)
    local ok, err = activate(app, info, path)
    if not ok then return false, err end
    app._session_frames = app._session_frames or {}
    table.insert(app._session_frames, back)
    s.history, s.page, app._extension_screen_stack = {}, nil, nil
    require("kt/modes/registry").open(app, path, require("kt/modes/registry").get("list"))
    Events.emit("chat.opened", {path=path})
    return true
end

function Sessions.leave(app, quiet)
    local s = app.state
    if not s.extension_session then return false end
    app:_cancel_generation()
    require("kt/platform/ext_tasks").cancel_scope(s.current_chat_path)
    Events.set_scope(nil)
    s.extension_session, app._workspace_epoch = nil, nil
    local back = table.remove(app._session_frames or {}) or {}
    local restored
    if back.path then
        if back.session then restored = activate(app, back.session, back.path, back.connection)
        else restored = app:_load_chat_state(nil, back.path, back.connection) end
    end
    if restored and s.current_chat_path == back.path then
        s.pending_image, s.user_scrolled_up = back.pending_image, back.user_scrolled_up
    else
        s.current_chat_id, s.current_character, s.current_chat_path, s.current_character_data = nil,nil,nil,nil
        s.current_character_file, s.current_chat_preset_id, s.current_chat_persona_id = nil,nil,nil
        s.current_chat_bubble_theme_id, s.current_chat_book_theme_id = nil,nil
        s.messages, s.current_connection, s.pending_image = {}, back.connection, nil
        app._session = nil
    end
    app:_clear_context_inspection()
    s.history, s.page = back.history or {}, back.page or "library"
    if back.session and not restored and s.page == "chat" then s.page = "library" end
    s.extension_screen, s.extension_params = back.screen, back.params
    app._extension_screen_stack = back.stack
    if back.offset then s.scroll[app:scroll_key()] = back.offset end
    if not quiet then app:refresh(true) end
    return true
end

function Sessions.prompt(app, history, instruction, continuation_prefill, trigger)
    local s = app.state
    local info = s.extension_session
    local spec = profile(info.owner, info.profile)
    if not spec then return nil, "unknown_profile" end
    local ctx = { id=info.id, session_id=info.id, owner=info.owner, profile=info.profile,
        title=info.title, connection_id=s.current_connection and s.current_connection.id, trigger=trigger or "normal" }
    local system = spec.instructions
    if type(system) == "function" then
        local ok, result = pcall(system, ctx)
        if not ok then return nil, "session_instructions_failed" end
        system = result
    end
    if type(system) ~= "string" or #system > 262144 then return nil, "invalid_instructions" end
    local out = {}
    local Models = require("kt/domain/models")
    for _, msg in ipairs(history or {}) do
        -- Transcript system notes are local annotations, not profile instructions.
        if not msg.hidden and (msg.role == "user" or msg.role == "assistant") then
            out[#out+1] = {role=msg.role, content=msg.content or "", image=msg.image}
        end
    end
    local injections = {}
    local blocks = Events.run_hook("prompt.build", {blocks={}}, {path=s.current_chat_path,trigger=ctx.trigger})
    for _, block in ipairs(blocks.blocks) do
        if block.text ~= "" then
            local role = ({[0]="system",[1]="user",[2]="assistant"})[tonumber(block.role)] or "system"
            injections[#injections+1] = {role=role,content=block.text,
                depth=block.position == "prompt" and #out or tonumber(block.depth) or 2}
        end
    end
    Models.inject_history(out, injections)
    if system ~= "" then table.insert(out,1,{role="system",content=system}) end
    if instruction then out[#out+1] = {role="system",content=instruction,_keep=true} end
    local preset = app:active_preset() or {}
    local trace = {history=#history, character=spec.title, hooks={}, macros={}, lore_count=0}
    local messages, trimmed = require("kt/domain/models").enforce_context_budget(out, {
        inspection=trace, continuation_prefill=continuation_prefill, openai_max_context=preset.openai_max_context or 8192,
        openai_max_tokens=preset.max_tokens or (s.current_connection or {}).max_tokens or 1024,
    })
    require("kt/files/images").resolve(messages)
    return messages, nil, trace, trimmed
end
return Sessions
