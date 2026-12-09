-- Extension host (EXPERIMENTAL): discovery, manifests, enable/disable, hooks
-- and third-party install. The API contract is documented in
-- extensions/README.md.
--
-- Trust model: an extension is plain Lua loaded in-process. There is NO
-- sandbox - it can do whatever the plugin can - so installing one is an
-- explicit user decision, gated behind Debug Mode and the
-- `extensions_experimental` switch. Bundled extensions ship with the plugin
-- and are the only ones enabled by default.
--
-- Layout (one folder per extension, both places scanned):
--   <plugin>/extensions/<id>/manifest.json   (bundled, read-only)
--   <data>/kotavern/extensions/<id>/          (installed by the user)
--
-- manifest.json: { id?, name, version?, author?, description?,
--                  api_version?, entry?, loading_order?, default_enabled? }

local Constants = require("kt_constants")
local Storage = require("kt_storage")
local Tasks = require("kt_ext_tasks")

local Extensions = {}

-- Bump when a host API changes in a way extensions can observe.
Extensions.API_VERSION = 1

local ok_logger, logger = pcall(require, "logger")
local function log_warn(...)
    if ok_logger and logger and logger.warn then
        logger.warn("kotavern/extensions:", ...)
    end
end

local function is_dir(path)
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    local attrs = ok_lfs and lfs.attributes(path)
    return attrs and attrs.mode == "directory"
end

local function has_file(path)
    local f = io.open(path, "r")
    if not f then return false end
    f:close()
    return true
end

local function read_text(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local text = f:read("*a")
    f:close()
    return text
end

-- Folder names double as ids and as load paths: keep them boring (no dots,
-- no separators, no spaces) so a manifest can never point the loader outside
-- the extensions roots.
local function valid_id(id)
    return type(id) == "string" and id:match("^[%w][%w_%-]*$") ~= nil
end
Extensions.valid_id = valid_id

function Extensions.root()
    return Storage.kotavern_root() .. "/extensions"
end

function Extensions.bundled_root()
    return Constants.PLUGIN_DIR .. "/extensions"
end

function Extensions.roots()
    return {
        { dir = Extensions.bundled_root(), bundled = true },
        { dir = Extensions.root(), bundled = false },
    }
end

-- === Manifest =============================================================

-- Decode and normalize one manifest. Never throws: a broken manifest is a
-- listed-but-disabled entry with `error` set, so the Extensions page can say
-- what is wrong instead of hiding the folder.
function Extensions.parse_manifest(dir, bundled)
    local path = dir .. "/manifest.json"
    local text = read_text(path)
    if not text then
        return nil, "missing manifest.json"
    end
    local ok, data = pcall(function() return require("json").decode(text) end)
    if not ok or type(data) ~= "table" then
        return nil, "manifest.json is not valid JSON"
    end
    local api_version = tonumber(data.api_version) or 1
    if api_version > Extensions.API_VERSION then
        return nil, "needs extension API " .. tostring(api_version)
            .. " (this plugin has " .. tostring(Extensions.API_VERSION) .. ")"
    end
    local entry = tostring(data.entry or "init.lua")
    if entry:find("%.%.") or entry:sub(1, 1) == "/" then
        return nil, "invalid entry path"
    end
    return {
        name = tostring(data.name or data.display_name or ""),
        version = tostring(data.version or ""),
        author = tostring(data.author or ""),
        description = tostring(data.description or ""),
        api_version = api_version,
        entry = entry,
        loading_order = tonumber(data.loading_order) or 10,
        default_enabled = data.default_enabled == true,
        bundled = bundled == true,
    }
end

-- Every extension folder found, enabled or not, with its manifest state.
-- Bundled entries win on an id collision (the shipped one is the trusted
-- copy); a user folder with the same id is reported and ignored.
function Extensions.list(settings)
    local enabled = Extensions.enabled_map(settings)
    local out, seen = {}, {}
    for _ri, root in ipairs(Extensions.roots()) do
        if is_dir(root.dir) then
            local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
            local names = {}
            if ok_lfs and lfs.dir then
                local ok_dir, iter, state = pcall(lfs.dir, root.dir)
                if ok_dir and iter then
                    for name in iter, state do
                        if name ~= "." and name ~= ".." then
                            names[#names + 1] = name
                        end
                    end
                end
            end
            table.sort(names)
            for _ni, name in ipairs(names) do
                local dir = root.dir .. "/" .. name
                if valid_id(name) and is_dir(dir) and not seen[name] then
                    local manifest, err = Extensions.parse_manifest(dir, root.bundled)
                    if manifest or err then
                        seen[name] = true
                        -- Bundled extensions with `default_enabled` are on
                        -- until the user flips them; installed ones only when
                        -- the enable map says so explicitly.
                        local state = enabled[name]
                        local is_on
                        if state ~= nil then
                            is_on = state == true
                        else
                            is_on = manifest ~= nil and manifest.default_enabled
                                and root.bundled == true
                        end
                        out[#out + 1] = {
                            id = name,
                            dir = dir,
                            bundled = root.bundled,
                            enabled = is_on,
                            error = err,
                            name = manifest and (manifest.name ~= "" and manifest.name or name) or name,
                            version = manifest and manifest.version or "",
                            author = manifest and manifest.author or "",
                            description = manifest and manifest.description or "",
                            api_version = manifest and manifest.api_version or 0,
                            entry = manifest and manifest.entry or "init.lua",
                            loading_order = manifest and manifest.loading_order or 10,
                        }
                    end
                end
            end
        end
    end
    return out
end

function Extensions.find(id, settings)
    for _i, entry in ipairs(Extensions.list(settings)) do
        if entry.id == id then return entry end
    end
    return nil
end

-- === Enable state =========================================================

-- `settings.extensions.enabled` maps id -> true. Missing bundled extensions
-- with `default_enabled` count as on (so a new bundled extension appears
-- enabled without rewriting everybody's settings); installed ones are only
-- on after the user flips them.
function Extensions.enabled_map(settings)
    if type(settings) ~= "table" then return {} end
    local ext = settings.extensions
    if type(ext) ~= "table" then
        ext = {}
        settings.extensions = ext
    end
    local map = ext.enabled
    if type(map) ~= "table" then
        map = {}
        ext.enabled = map
    end
    return map
end

function Extensions.is_enabled(settings, id)
    local map = Extensions.enabled_map(settings)
    local value = map[id]
    if value ~= nil then return value == true end
    local entry = Extensions.find(id, settings)
    return entry ~= nil and entry.bundled and entry.enabled == true
end

function Extensions.set_enabled(settings, id, on)
    local map = Extensions.enabled_map(settings)
    map[id] = on == true
    Storage.save_settings(settings)
end

-- Third-party code is only loaded when the user turned on both Debug Mode
-- and the experimental switch (Settings → Extensions). Bundled extensions are
-- not affected: they ship with the plugin and are part of its own testing.
function Extensions.experimental_allowed(settings)
    return type(settings) == "table"
        and settings.debug_mode == true
        and settings.extensions_experimental == true
end

-- === Host API =============================================================

-- settings.extension_settings[id]: the namespace every extension's knobs
-- live in (SillyTavern's `extension_settings` object, one key per extension).
local function namespace_for(settings, id)
    if type(settings) ~= "table" then return {} end
    local ext = settings.extension_settings
    if type(ext) ~= "table" then
        ext = {}
        settings.extension_settings = ext
    end
    if type(ext[id]) ~= "table" then
        ext[id] = {}
    end
    return ext[id]
end
Extensions.namespace_for = namespace_for

-- The table handed to an extension's init(). Everything an extension can
-- touch goes through here: no `app`, no raw module handles.
function Extensions.build_api(app, entry)
    local settings = app.state.settings
    local namespace = namespace_for(settings, entry.id)

    local function save_settings()
        Storage.save_settings(settings)
    end

    -- Chat metadata access. Reads the OPEN chat; writes go through the
    -- generic save so a background request that lands after a chat switch
    -- can still target the path it started with.
    local function chat_path()
        return app.state.current_chat_path
    end

    local function load_chat(path)
        path = path or chat_path()
        if not path then return nil end
        return Storage.load_chat(path)
    end

    local function metadata(key, path)
        local chat_data = load_chat(path)
        local meta = chat_data and chat_data.header and chat_data.header.chat_metadata
        if not meta then return nil end
        if key == nil then return meta end
        return meta[key]
    end

    local function set_metadata(key, value, path)
        path = path or chat_path()
        if not path or key == nil then return false end
        local chat_data = load_chat(path)
        if not chat_data then return false end
        local meta = (chat_data.header and chat_data.header.chat_metadata) or {}
        meta[key] = value
        chat_data.header = { chat_metadata = meta }
        Storage.save_chat(path, chat_data.header, chat_data.messages)
        return true
    end

    -- Mutate the message list AND persist it. The callback gets the live
    -- array (the one the UI is showing) and may return nothing.
    local function update_messages(fn, path)
        path = path or chat_path()
        if not path or type(fn) ~= "function" then return false end
        local chat_data = load_chat(path)
        if not chat_data then return false end
        fn(chat_data.messages or {}, chat_data.header or {})
        Storage.save_chat(path, chat_data.header, chat_data.messages)
        return true
    end

    local api = {
        id = entry.id,
        api_version = Extensions.API_VERSION,
        dir = entry.dir,
    }

    function api.log(message)
        local ok, err = pcall(Storage.append_debug,
            "[extension:" .. entry.id .. "] " .. tostring(message))
        if not ok then
            log_warn("log failed", tostring(err))
        end
    end

    api.settings = {
        get = function(key, default)
            local value = namespace[key]
            if value == nil then return default end
            return value
        end,
        set = function(key, value)
            namespace[key] = value
            save_settings()
        end,
        all = function()
            return namespace
        end,
    }

    api.chat = {
        path = chat_path,
        messages = function() return app.state.messages end,
        character = function() return app.state.current_character_data end,
        connection = function() return app.state.current_connection end,
        preset = function() return app:active_preset() end,
        metadata = metadata,
        set_metadata = set_metadata,
        update_messages = update_messages,
        refresh = function()
            if app.refresh then app:refresh(true) end
        end,
        -- Send a user message through the normal send path (append, save,
        -- generate). A VN-style extension needs it to turn a picked choice
        -- into the player's next line; the same guards as the composer.
        send = function(text)
            if type(text) ~= "string" or text:match("^%s*$") then
                return false, "empty message"
            end
            if not app.state.current_chat_path then
                return false, "no open chat"
            end
            if app.state.is_generating then
                return false, "a reply is still being generated"
            end
            if type(app._do_send_message) ~= "function" then
                return false, "cannot send"
            end
            app:_do_send_message(text)
            return true
        end,
        choose_connection = function()
            if app.choose_connection then app:choose_connection() end
        end,
    }

    -- Prompt blocks land in ctx.injections, which kt_models merges into the
    -- history by depth ("prompt" = top of the history).
    api.prompt = {
        add_block = function(block)
            local ctx = entry._ctx
            if type(ctx) ~= "table" then return false end
            if type(block) ~= "table" or type(block.text) ~= "string"
                or block.text == "" then
                return false
            end
            ctx.injections = ctx.injections or {}
            ctx.injections[#ctx.injections + 1] = {
                content = block.text,
                position = block.position or "depth",
                depth = tonumber(block.depth) or 2,
                role = tonumber(block.role) or 0,
            }
            return true
        end,
        -- {{name}} for the prompt scaffolding (SillyTavern's macros.register):
        -- kt_models expands it after the built-ins. Valid for the generation
        -- being built - call it from prompt_context.
        add_macro = function(name, value)
            local ctx = entry._ctx
            if type(ctx) ~= "table" then return false end
            if type(name) ~= "string" or name:match("^[%w_]+$") == nil then
                return false
            end
            if value == nil then return false end
            ctx.macros = ctx.macros or {}
            ctx.macros[name] = tostring(value)
            return true
        end,
    }

    -- One of the extension's OWN modules (<dir>/<name>.lua), loaded once and
    -- cached per extension: how a bundled extension keeps its pure policy
    -- next to its UI instead of inside the plugin's root modules.
    local modules = entry._modules or {}
    entry._modules = modules
    function api.load(name)
        if type(name) ~= "string" or name:match("^[%w_%-]+$") == nil then
            return nil, "invalid module name"
        end
        if modules[name] ~= nil then return modules[name] end
        local path = entry.dir .. "/" .. name .. ".lua"
        if not has_file(path) then return nil, "missing " .. name .. ".lua" end
        local chunk, load_err = loadfile(path)
        if not chunk then return nil, tostring(load_err) end
        local ok, result = pcall(chunk)
        if not ok then return nil, tostring(result) end
        if type(result) ~= "table" then
            return nil, name .. ".lua did not return a table"
        end
        modules[name] = result
        return result
    end

    -- Background completion on the OPEN chat's connection/preset, with the
    -- same curl path a reply uses. cb(content, err) runs on the UI thread.
    api.request = function(messages, opts, cb)
        if type(messages) ~= "table" or type(cb) ~= "function" then
            return false, "invalid request"
        end
        return app:extension_request(messages, opts or {}, cb)
    end

    -- Queued background work (kt_ext_tasks.lua): one request in flight per
    -- extension, the rest wait in order. The handle has .status ("queued",
    -- "running", "done", "failed", "cancelled") the page can read, and
    -- api.task.cancel(task) drops a late answer.
    api.task = {
        start = function(spec)
            return Tasks.start(entry.id, spec)
        end,
        cancel = function(task)
            return Tasks.cancel(task)
        end,
        list = function()
            return Tasks.list(entry.id)
        end,
        busy = function()
            return Tasks.busy(entry.id)
        end,
    }

    api.ui = {
        input = function(title, value, hint, ok_label, on_done, multiline)
            require("ktui/modals").input(title, value, hint,
                ok_label or "Save", on_done, nil, multiline)
        end,
        number = function(spec)
            require("ktui/modals").number(spec)
        end,
        sheet = function(spec)
            require("ktui/sheets").show(app, spec)
        end,
        confirm = function(spec)
            require("ktui/sheets").confirm(app, spec)
        end,
        -- Repaint the page after the extension changed something the spec
        -- reads (a settings page has no other way to refresh itself).
        reload = function()
            if app.refresh then app:refresh(true) end
        end,
        toast = function(text, timeout)
            require("ui/uimanager"):show(
                require("ui/widget/infomessage"):new{
                    text = tostring(text or ""),
                    timeout = tonumber(timeout) or 2,
                })
        end,
        navigate = function(page, params)
            if app.navigate then app:navigate(page, params) end
        end,
    }

    return api
end

-- === Load / unload / hooks ===============================================

Extensions._loaded = Extensions._loaded or {}

local function unload_all()
    for _i, ext in ipairs(Extensions._loaded) do
        -- Background work dies with the code that started it: a late answer
        -- must never reach a module the host is about to drop.
        Tasks.cancel_all(ext.id)
        if ext.module and type(ext.module.disabled) == "function" then
            pcall(ext.module.disabled, ext.api)
        end
    end
    Extensions._loaded = {}
end
Extensions.unload_all = unload_all

-- Load every enabled extension. Failures are isolated per extension: one
-- broken file disables itself, never the app.
function Extensions.load_all(app)
    unload_all()
    -- api.task runs through the same request path a reply uses.
    Tasks.set_runner(function(messages, opts, cb)
        return app:extension_request(messages, opts, cb)
    end)
    local entries = Extensions.list(app.state.settings)
    local experimental = Extensions.experimental_allowed(app.state.settings)
    for _i, entry in ipairs(entries) do
        if entry.enabled and entry.error == nil
            and (entry.bundled or experimental) then
            local path = entry.dir .. "/" .. entry.entry
            if has_file(path) then
                local chunk, load_err = loadfile(path)
                if not chunk then
                    entry.error = "cannot load: " .. tostring(load_err)
                    log_warn("load failed", entry.id, tostring(load_err))
                else
                    local ok, module = pcall(chunk)
                    if not ok or type(module) ~= "table" then
                        entry.error = "entry did not return a table"
                        log_warn("init failed", entry.id, tostring(module))
                    else
                        local api = Extensions.build_api(app, entry)
                        local started, start_err = pcall(function()
                            if type(module.init) == "function" then
                                module.init(api)
                            end
                        end)
                        if not started then
                            entry.error = "init failed: " .. tostring(start_err)
                            log_warn("init failed", entry.id, tostring(start_err))
                        else
                            Extensions._loaded[#Extensions._loaded + 1] = {
                                id = entry.id,
                                entry = entry,
                                module = module,
                                api = api,
                            }
                        end
                    end
                end
            else
                entry.error = "missing " .. entry.entry
            end
        end
    end
    table.sort(Extensions._loaded, function(a, b)
        local ao = a.entry.loading_order or 10
        local bo = b.entry.loading_order or 10
        if ao ~= bo then return ao < bo end
        return a.id < b.id
    end)
    return Extensions._loaded
end

function Extensions.loaded()
    return Extensions._loaded
end

function Extensions.loaded_entry(id)
    for _i, ext in ipairs(Extensions._loaded) do
        if ext.id == id then return ext end
    end
    return nil
end

-- Call a hook on every loaded extension. A hook that throws is reported once
-- and the extension stops receiving events for the session (its other code,
-- like the settings page, keeps working: only that hook is poisoned).
function Extensions.emit(hook, ...)
    local results = {}
    for _i, ext in ipairs(Extensions._loaded) do
        ext._failed_hooks = ext._failed_hooks or {}
        if not ext._failed_hooks[hook] then
            local fn = ext.module[hook]
            if type(fn) == "function" then
                local ok, result = pcall(fn, ...)
                if ok then
                    results[#results + 1] = result
                else
                    ext._failed_hooks[hook] = true
                    log_warn("hook failed", ext.id, hook, tostring(result))
                    pcall(Storage.append_debug, "[extension:" .. ext.id
                        .. "] hook " .. hook .. " failed: " .. tostring(result))
                end
            end
        end
    end
    return results
end

-- Call one named function on one extension (used by core UI that delegates
-- to a bundled extension, e.g. the book's native Memory menu).
function Extensions.call(id, name, ...)
    local ext = Extensions.loaded_entry(id)
    if not ext then return nil end
    local fn = ext.module[name]
    if type(fn) ~= "function" then return nil end
    local args = { ... }
    local ok, result = pcall(function() return fn(unpack(args)) end)
    if not ok then
        log_warn("call failed", id, name, tostring(result))
        return nil
    end
    return result
end

-- Rows for a generic settings page, if the extension provides one.
-- Declarative path (preferred): `page(api, opts)` returns a SPEC (see
-- ktui/ext_spec.lua) and the host compiles it to rows, so the extension never
-- touches the canvas, the hitboxes or the refresh.
function Extensions.page(id, opts)
    local ext = Extensions.loaded_entry(id)
    if not ext then return nil end
    local fn = ext.module.page
    if type(fn) ~= "function" then return nil end
    local ok, spec = pcall(fn, ext.api, opts or {})
    if not ok or type(spec) ~= "table" then
        log_warn("page failed", id, tostring(spec))
        return nil
    end
    local rows = require("ktui/ext_spec").build(spec, ext.api.ui)
    if type(rows) ~= "table" or #rows == 0 then return nil end
    return rows
end

-- Raw row-level fallback for extensions written before the spec existed.
function Extensions.page_rows(id, opts)
    local ext = Extensions.loaded_entry(id)
    if not ext then return nil end
    local fn = ext.module.page_rows
    if type(fn) ~= "function" then return nil end
    local ok, rows = pcall(fn, ext.api, opts or {})
    if not ok or type(rows) ~= "table" then
        log_warn("page_rows failed", id, tostring(rows))
        return nil
    end
    return rows
end

-- Prompt context hooks: the extension receives the SAME ctx table kt_models
-- consumes, so api.prompt.add_block can append injections to it.
function Extensions.prompt_context(ctx)
    for _i, ext in ipairs(Extensions._loaded) do
        ext._ctx = ctx
    end
    local results = Extensions.emit("prompt_context", ctx)
    for _i, ext in ipairs(Extensions._loaded) do
        ext._ctx = nil
    end
    return results
end

-- === Install / remove (experimental) =====================================

local function remove_tree(path)
    os.execute("rm -rf '" .. tostring(path):gsub("'", "'\"'\"'") .. "'")
end
Extensions.remove_tree = remove_tree

local function unsafe_entry(path)
    local value = tostring(path or "")
    return value == "" or value:find("%.%.") or value:sub(1, 1) == "/"
        or value:find("\\") ~= nil
end

local function extract_zip(zip_path, stage_dir)
    local ok_arch, Archiver = pcall(require, "ffi/archiver")
    if not ok_arch or not Archiver then
        return false, "archive support is unavailable in this KOReader build"
    end
    local archive = Archiver.Reader:new()
    if not archive:open(zip_path) then
        return false, archive.err or "cannot open the archive"
    end
    local entries = 0
    for entry in archive:iterate() do
        if unsafe_entry(entry.path)
            or (entry.mode ~= "file" and entry.mode ~= "directory") then
            archive:close()
            return false, "the archive has an invalid layout"
        end
        if not archive:extractToPath(entry.path, stage_dir .. "/" .. entry.path) then
            local err = archive.err or "cannot unpack the archive"
            archive:close()
            return false, err
        end
        entries = entries + 1
    end
    local err = archive.err
    archive:close()
    if err or entries == 0 then return false, err or "the archive is empty" end
    return true
end

-- Resolve the folder that holds manifest.json: the archive root or a single
-- wrapping directory (GitHub zips put everything under repo-branch/).
function Extensions.resolve_manifest_dir(stage_dir)
    if has_file(stage_dir .. "/manifest.json") then return stage_dir end
    local ok_lfs, lfs = pcall(require("libs/libkoreader-lfs"))
    if not ok_lfs then return nil end
    local wrapper
    local ok_dir, iter, state = pcall(lfs.dir, stage_dir)
    if not ok_dir or not iter then return nil end
    for name in iter, state do
        if name ~= "." and name ~= ".." then
            if wrapper then return nil end -- more than one top-level entry
            wrapper = name
        end
    end
    if not wrapper then return nil end
    local dir = stage_dir .. "/" .. wrapper
    if is_dir(dir) and has_file(dir .. "/manifest.json") then return dir end
    return nil
end

-- Install an extension from a .zip. Returns id, or nil + error.
function Extensions.install_zip(zip_path, settings)
    if not Extensions.experimental_allowed(settings) then
        return nil, "extensions are experimental (enable Debug Mode first)"
    end
    if not has_file(zip_path) then
        return nil, "file not found"
    end
    local root = Extensions.root()
    if not is_dir(root) then
        local ok_mkdir = pcall(require("libs/libkoreader-lfs").mkdir, root)
        if not ok_mkdir or not is_dir(root) then
            return nil, "cannot create the extensions folder"
        end
    end
    local stage = root .. "/.stage-" .. tostring(os.time())
    remove_tree(stage)
    if not is_dir(stage) then
        pcall(require("libs/libkoreader-lfs").mkdir, stage)
    end
    local ok, err = extract_zip(zip_path, stage)
    if not ok then
        remove_tree(stage)
        return nil, err
    end
    local dir = Extensions.resolve_manifest_dir(stage)
    if not dir then
        remove_tree(stage)
        return nil, "the archive has no extension manifest"
    end
    local manifest, manifest_err = Extensions.parse_manifest(dir, false)
    if not manifest then
        remove_tree(stage)
        return nil, manifest_err or "invalid manifest"
    end
    local id = tostring(dir:match("([^/]+)$") or "")
    -- A wrapper folder name is not the extension id: prefer the manifest's
    -- own folder when the resolved dir is the stage root.
    if dir == stage then
        id = tostring(manifest.name or ""):lower():gsub("[^%w]+", "-")
    end
    if not valid_id(id) then
        remove_tree(stage)
        return nil, "invalid extension id"
    end
    if Extensions.find(id, settings) then
        remove_tree(stage)
        return nil, "an extension with this id already exists"
    end
    local target = root .. "/" .. id
    local moved = os.rename(dir, target)
    remove_tree(stage)
    if not moved then
        return nil, "cannot install the extension"
    end
    return id
end

-- Download a zip from a URL and install it. Any http(s) host is accepted:
-- there is no curated index yet, and the user already opted into
-- experimental mode. Debug-only, like install_zip.
function Extensions.install_url(url, settings, cb)
    if not Extensions.experimental_allowed(settings) then
        cb(nil, "extensions are experimental (enable Debug Mode first)")
        return
    end
    url = tostring(url or "")
    if not url:match("^https?://") then
        cb(nil, "only http(s) URLs are supported")
        return
    end
    local tmp = Extensions.root() .. "/.download-" .. tostring(os.time()) .. ".zip"
    local cmd = "curl -sL --max-redirs 5 --max-time 120 --connect-timeout 15 "
        .. "'" .. url:gsub("'", "'\"'\"'") .. "' -o '"
        .. tmp:gsub("'", "'\"'\"'") .. "'"
    local p = io.popen(cmd .. " 2>/dev/null", "r")
    local ok = false
    if p then
        p:read("*a")
        ok = p:close()
    end
    if not ok or not has_file(tmp) then
        os.remove(tmp)
        cb(nil, "download failed")
        return
    end
    local id, err = Extensions.install_zip(tmp, settings)
    os.remove(tmp)
    cb(id, err)
end

-- Remove an installed (non-bundled) extension and its settings namespace.
-- The extension's `removed` hook runs first, while it is still loaded (ST's
-- delete hook), so it can flush its own state before the folder goes away.
function Extensions.remove(id, settings)
    if not valid_id(id) then return false, "invalid id" end
    local entry = Extensions.find(id, settings)
    if not entry then return false, "not installed" end
    if entry.bundled then return false, "bundled extensions cannot be removed" end
    local loaded = Extensions.loaded_entry(id)
    if loaded and type(loaded.module.removed) == "function" then
        local ok, err = pcall(loaded.module.removed, loaded.api)
        if not ok then log_warn("removed hook failed", id, tostring(err)) end
    end
    remove_tree(entry.dir)
    local ext = type(settings) == "table" and settings.extension_settings or nil
    if type(ext) == "table" then ext[id] = nil end
    local map = Extensions.enabled_map(settings)
    map[id] = nil
    Storage.save_settings(settings)
    return true
end

return Extensions
