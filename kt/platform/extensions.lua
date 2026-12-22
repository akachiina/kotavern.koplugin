-- Extension host: discovery, manifests, enable/disable, loading with crash
-- recovery, and installs. The API an extension receives is kt/platform/ext_api
-- and its contract is extensions/API.md.
--
-- Trust model: an extension is plain Lua loaded in-process. There is NO
-- sandbox - it can do whatever the plugin can - so installing one is an
-- explicit user decision (with a warning) and it starts disabled. Bundled
-- extensions ship with the plugin and are the only ones enabled by default.
--
-- Layout (one folder per extension, both places scanned):
--   <plugin>/extensions/<id>/manifest.json   (bundled, read-only)
--   <data>/kotavern/extensions/<id>/          (installed by the user)

local Constants = require("kt/core/constants")
local Storage = require("kt/files/storage")
local Events = require("kt/platform/events")
local Tasks = require("kt/platform/ext_tasks")
local ExtApi = require("kt/platform/ext_api")

local Extensions = {}

Extensions.API_VERSION = 3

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

-- manifest `settings` -> rows the host can paint by itself (see
-- Extensions.schema_spec). Values are normalized here so a typo in the
-- manifest degrades to a text row instead of a broken page.
local function parse_settings_schema(raw)
    if type(raw) ~= "table" then return nil end
    local out = {}
    for _i, item in ipairs(raw) do
        if type(item) == "table" and type(item.key) == "string"
            and item.key ~= "" then
            local kind = tostring(item.type or item.kind or "text")
            if kind == "bool" or kind == "boolean" then kind = "toggle"
            elseif kind == "int" or kind == "float" then kind = "number"
            elseif kind == "string" then kind = "edit" end
            local options
            if type(item.options) == "table" then
                options = {}
                for _oi, option in ipairs(item.options) do
                    if type(option) == "table" then
                        options[#options + 1] = {
                            label = tostring(option.label or option.value or ""),
                            value = option.value,
                            icon = option.icon,
                        }
                    else
                        options[#options + 1] = {
                            label = tostring(option),
                            value = option,
                        }
                    end
                end
            end
            out[#out + 1] = {
                key = item.key,
                label = tostring(item.label or item.key),
                kind = kind,
                default = item.default,
                min = tonumber(item.min),
                max = tonumber(item.max),
                step = tonumber(item.step),
                unit = item.unit,
                hint = item.hint,
                multiline = item.multiline == true,
                options = options,
            }
        end
    end
    if #out == 0 then return nil end
    return out
end

-- "1.2.3" < "1.10" by numbers, not by letters.
local function older(version, wanted)
    local have, need = {}, {}
    for n in tostring(version):gmatch("%d+") do have[#have + 1] = tonumber(n) end
    for n in tostring(wanted):gmatch("%d+") do need[#need + 1] = tonumber(n) end
    for i = 1, math.max(#have, #need) do
        local a, b = have[i] or 0, need[i] or 0
        if a ~= b then return a < b end
    end
    return false
end

-- Decode and normalize one manifest. Never throws: a broken manifest is a
-- listed entry with `error` set, so the Extensions page can say what is wrong
-- instead of hiding the folder.
function Extensions.parse_manifest(dir, bundled)
    local text = read_text(dir .. "/manifest.json")
    if not text then
        return nil, "missing manifest.json"
    end
    local ok, data = pcall(function() return require("kt/core/util").decode_json(text) end)
    if not ok or type(data) ~= "table" then
        return nil, "manifest.json is not valid JSON"
    end
    local api = tonumber(data.api)
    if api ~= Extensions.API_VERSION then
        return nil, "made for extension API " .. tostring(api or tonumber(data.api_version) or 1)
            .. "; this version needs " .. Extensions.API_VERSION
    end
    if type(data.min_app) == "string" and older(Constants.VERSION, data.min_app) then
        return nil, "needs KOTavern " .. data.min_app .. " or newer"
    end
    local entry = tostring(data.entry or "init.lua")
    if entry:find("%.%.") or entry:sub(1, 1) == "/" then
        return nil, "invalid entry path"
    end
    local locales = type(data.locales) == "string" and data.locales:match("^[%w_%-]+$") or nil
    return {
        id = valid_id(data.id) and data.id or nil,
        name = tostring(data.name or ""),
        version = tostring(data.version or ""),
        author = tostring(data.author or ""),
        description = tostring(data.description or ""),
        repo = type(data.repo) == "string" and data.repo ~= "" and data.repo or nil,
        entry = entry,
        locales = locales,
        data_version = tonumber(data.data_version) or 1,
        loading_order = tonumber(data.loading_order) or 10,
        default_enabled = data.default_enabled == true,
        bundled = bundled == true,
        settings_schema = parse_settings_schema(data.settings),
    }
end

-- Every extension folder found, enabled or not, with its manifest state.
-- Bundled entries win on an id collision (the shipped one is the trusted copy).
function Extensions.list(settings)
    local enabled = Extensions.enabled_map(settings)
    local out, seen = {}, {}
    for _ri, root in ipairs(Extensions.roots()) do
        local names = {}
        if is_dir(root.dir) then
            local lfs = require("libs/libkoreader-lfs")
            for name in lfs.dir(root.dir) do
                if name ~= "." and name ~= ".." then names[#names + 1] = name end
            end
        end
        table.sort(names)
        for _ni, name in ipairs(names) do
            local dir = root.dir .. "/" .. name
            if valid_id(name) and is_dir(dir) and not seen[name] then
                local manifest, err = Extensions.parse_manifest(dir, root.bundled)
                seen[name] = true
                local entry = manifest or {}
                local on = enabled[name]
                if on == nil then
                    on = manifest ~= nil and manifest.default_enabled and root.bundled == true
                end
                entry.id, entry.dir, entry.bundled = name, dir, root.bundled
                entry.enabled = on == true
                entry.error = err
                if not entry.name or entry.name == "" then entry.name = name end
                entry.status = err and "error" or (entry.enabled and "on" or "off")
                out[#out + 1] = entry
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

-- Turning an extension on or off also clears what is remembered against it.
function Extensions.set_enabled(settings, id, on)
    Extensions.enabled_map(settings)[id] = on == true
    local state = settings.extensions
    if state.crashed then state.crashed[id] = nil end
    Storage.save_settings(settings)
end

-- === Host-painted settings ================================================

-- Rows for an extension that only declares a `settings` schema: the host
-- paints the knobs (toggle/number/choice/edit) with no page code at all.
-- Returns a spec, so it goes through the same compiler as any other page.
function Extensions.schema_spec(entry, api)
    local schema = type(entry) == "table" and entry.settings_schema or nil
    if type(schema) ~= "table" or #schema == 0 or not api then return nil end
    local rows = {}
    for _i, item in ipairs(schema) do
        rows[#rows + 1] = {
            kind = item.kind,
            text = api.t and api.t(item.label) or item.label,
            hint = item.hint and api.t and api.t(item.hint) or item.hint,
            unit = item.unit,
            min = item.min,
            max = item.max,
            step = item.step,
            options = item.options,
            multiline = item.multiline,
            get = function() return api.store.get(item.key, item.default) end,
            set = function(value) return api.store.set(item.key, value) end,
        }
    end
    local title = tostring(entry.name or entry.id or "")
    if title == "" then title = nil end
    return { sections = { { text = title, rows = rows } } }
end

-- === Load / unload ========================================================

Extensions._loaded = Extensions._loaded or {}
Extensions._errors = Extensions._errors or {}

-- Written before an extension loads and removed right after: when KOReader
-- dies inside, the next start finds it and keeps that extension off.
function Extensions.marker_path()
    return Storage.kotavern_root() .. "/extensions.loading"
end

local function recover(settings)
    local path = Extensions.marker_path()
    local id = read_text(path)
    if not id then return end
    os.remove(path)
    id = id:match("^%s*(.-)%s*$")
    if not valid_id(id) then return end
    Extensions.enabled_map(settings)[id] = false
    settings.extensions.crashed = settings.extensions.crashed or {}
    settings.extensions.crashed[id] = true
    Storage.save_settings(settings)
end

function Extensions.unload_all(app)
    if app and Extensions._app ~= app then return end
    -- Reject new work before any cancellation or cleanup callback can run.
    Tasks.set_runner(nil)
    local loaded = Extensions._loaded
    Extensions._loaded = {}
    Extensions._app = nil
    for _i, ext in ipairs(loaded) do
        -- Background work dies with the code that started it.
        Tasks.invalidate(ext.id)
        if ext.cleanup then pcall(ext.cleanup) end
        ExtApi.drop(ext.id)
    end
    Extensions._loaded = {}
    Extensions._errors = {}
end

local function load_one(app, entry)
    local chunk, err = loadfile(entry.dir .. "/" .. entry.entry)
    if not chunk then return nil, "cannot load: " .. tostring(err) end
    local ok, init = pcall(chunk)
    if not ok then return nil, "cannot load: " .. tostring(init) end
    if type(init) ~= "function" then return nil, "the entry file must return a function" end
    local started, api = pcall(ExtApi.build, app, entry)
    if not started then
        ExtApi.drop(entry.id)
        return nil, "failed to build API: " .. tostring(api)
    end
    local started, cleanup = pcall(init, api)
    if not started then
        ExtApi.drop(entry.id)
        return nil, "failed to start: " .. tostring(cleanup)
    end
    return { id = entry.id, entry = entry, api = api,
        cleanup = type(cleanup) == "function" and cleanup or nil }
end

-- Load every enabled extension. Failures are isolated: one broken extension
-- disables itself, never the app.
function Extensions.load_all(app)
    Extensions.unload_all()
    local settings = app.state.settings
    recover(settings)
    -- api.generate runs through the same request path a reply uses.
    Extensions._app = app
    Tasks.set_runner(function(messages, opts, cb, context)
        return app:extension_request(messages, opts, cb, context)
    end, app.extension_request_context and function(spec)
        return app:extension_request_context(spec)
    end)
    local safe = type(settings.extensions) == "table" and settings.extensions.safe_mode
    local entries = Extensions.list(settings)
    table.sort(entries, function(a, b)
        local ao, bo = a.loading_order or 10, b.loading_order or 10
        if ao ~= bo then return ao < bo end
        return a.id < b.id
    end)
    for _i, entry in ipairs(entries) do
        if entry.enabled and not entry.error and (entry.bundled or not safe) then
            local marker = io.open(Extensions.marker_path(), "w")
            if marker then
                marker:write(entry.id)
                marker:close()
            end
            local ext, err = load_one(app, entry)
            os.remove(Extensions.marker_path())
            if ext then
                Extensions._loaded[#Extensions._loaded + 1] = ext
            else
                Extensions._errors[entry.id] = err
                log_warn("load failed", entry.id, err)
                pcall(Storage.append_debug, "[extension:" .. entry.id .. "] " .. err)
            end
        end
    end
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

-- Everything the user should see, so an extension cannot fail silently.
function Extensions.problems(settings)
    local out = {}
    local state = type(settings) == "table" and settings.extensions or {}
    for _i, entry in ipairs(Extensions.list(settings)) do
        local text = entry.error or Extensions._errors[entry.id]
        if not text and state.crashed and state.crashed[entry.id] then
            text = "closed KOReader while loading and was turned off"
        end
        if not text then
            for _j, problem in ipairs(Events.problems()) do
                if problem.owner == entry.id then
                    text = problem.name .. " keeps failing: " .. problem.error
                end
            end
        end
        if text then out[#out + 1] = { id = entry.id, name = entry.name, text = tostring(text) } end
    end
    return out
end

-- === What the loaded extensions contribute ================================

-- {{name}} values for the prompt being built.
function Extensions.macros(ctx)
    local out = {}
    for _i, item in ipairs(ExtApi.registry("macros"):list()) do
        local ok, value = pcall(item.run, ctx)
        if ok and value ~= nil then out[item.id] = tostring(value) end
    end
    return out
end

local function listed_in(spec, where)
    for _i, name in ipairs(spec.where or {}) do
        if name == where then return true end
    end
    return false
end

-- Menu rows for one place ("chat_menu", "message"), each with an
-- `on_tap` that runs the action with `ctx`.
function Extensions.actions(where, ctx)
    local out = {}
    for _i, item in ipairs(ExtApi.registry("actions"):list()) do
        if listed_in(item, where) then
            out[#out + 1] = {
                id = item.id, owner = item.owner, label = item.label, icon = item.icon,
                section = item.section, order = item.order,
                on_tap = function()
                    if ExtApi.registry("actions"):get(item.id)~=item then return end
                    if ctx and ctx.path and Extensions._app and Extensions._app.state.current_chat_path~=ctx.path then return end
                    local ok, err = pcall(item.run, ctx)
                    if not ok then
                        log_warn("action failed", item.id, tostring(err))
                        pcall(Storage.append_debug, "[extension:" .. tostring(item.owner) .. "] " .. tostring(err))
                    end
                end,
            }
        end
    end
    return out
end

function Extensions.screen(id)
    return ExtApi.registry("screens"):get(id)
end

-- Screens offered in one place ("chat_menu", "library", "settings").
function Extensions.screens(where)
    local out = {}
    for _i, spec in ipairs(ExtApi.registry("screens"):list()) do
        if listed_in(spec, where) then out[#out + 1] = spec end
    end
    return out
end

function Extensions.service(name, version)
    local item = ExtApi.registry("services"):get(name)
    if item and item.version == version then return item.service end
end

-- === Install / remove =====================================================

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

Extensions.extract_zip = extract_zip

-- Resolve the folder that holds manifest.json: the archive root or a single
-- wrapping directory (GitHub zips put everything under repo-branch/).
function Extensions.resolve_manifest_dir(stage_dir)
    if has_file(stage_dir .. "/manifest.json") then return stage_dir end
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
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

local function quoted(path)
    return "'" .. tostring(path):gsub("'", "'\"'\"'") .. "'"
end

-- LuaJIT answers 0 for success, or true when built with 5.2 compatibility.
local function shell_ok(command)
    local status = os.execute(command)
    return status == 0 or status == true
end

local function make_dir(path)
    if not is_dir(path) then pcall(require("libs/libkoreader-lfs").mkdir, path) end
    return is_dir(path)
end

-- Install (or update) from a folder holding manifest.json. The new copy is
-- checked before it replaces the old one. Returns id, or nil + error.
function Extensions.install_dir(source, settings, id)
    local manifest, err = Extensions.parse_manifest(source, false)
    if not manifest then return nil, err end
    id = manifest.id or id or tostring(source:match("([^/]+)/*$") or "")
    if not valid_id(id) then return nil, "invalid extension id" end
    if is_dir(Extensions.bundled_root() .. "/" .. id) then
        return nil, "a bundled extension already uses this id"
    end
    local chunk, load_err = loadfile(source .. "/" .. manifest.entry)
    if not chunk then return nil, "cannot load: " .. tostring(load_err) end
    local root = Extensions.root()
    if not make_dir(root) then return nil, "cannot create the extensions folder" end
    local stage, target, old = root .. "/.new-" .. id, root .. "/" .. id, root .. "/.old-" .. id
    remove_tree(stage)
    remove_tree(old)
    if not make_dir(stage) or not shell_ok("cp -R " .. quoted(source .. "/.") .. " " .. quoted(stage)) then
        remove_tree(stage)
        return nil, "cannot copy the extension"
    end
    local update = is_dir(target)
    if update and not os.rename(target, old) then
        remove_tree(stage)
        return nil, "cannot replace the installed copy"
    end
    if not os.rename(stage, target) then
        if update then os.rename(old, target) end
        remove_tree(stage)
        return nil, "cannot install the extension"
    end
    remove_tree(old)
    -- Fresh installs wait for the user to turn them on.
    if not update and type(settings) == "table" then Extensions.set_enabled(settings, id, false) end
    return id
end

-- Install an extension from a .zip. Returns id, or nil + error.
function Extensions.install_zip(zip_path, settings, name)
    if not has_file(zip_path) then return nil, "file not found" end
    local root = Extensions.root()
    if not make_dir(root) then return nil, "cannot create the extensions folder" end
    local stage = root .. "/.stage"
    remove_tree(stage)
    make_dir(stage)
    local ok, err = extract_zip(zip_path, stage)
    local dir = ok and Extensions.resolve_manifest_dir(stage)
    if not dir then
        remove_tree(stage)
        return nil, err or "the archive has no extension manifest"
    end
    if not name then
        local manifest = Extensions.parse_manifest(dir, false)
        -- A GitHub archive wraps everything in <repo>-<ref>/.
        local folder = dir ~= stage and dir:match("([^/]+)$"):gsub("%-[%w%.]+$", "")
        name = folder or (manifest and manifest.name:lower():gsub("[^%w]+", "-"))
    end
    local id, install_err = Extensions.install_dir(dir, settings, name)
    remove_tree(stage)
    return id, install_err
end

-- "owner/name[@ref]" or a GitHub page becomes its archive; any other http(s)
-- address is taken as the zip itself.
function Extensions.archive_url(address)
    address = tostring(address or ""):match("^%s*(.-)%s*$")
    local repo, ref = address:match("^([%w%._%-]+/[%w%._%-]+)@([%w%._%-]+)$")
    repo = repo or address:match("^([%w%._%-]+/[%w%._%-]+)$")
        or address:match("^https://github%.com/([%w%._%-]+/[%w%._%-]+)/?$")
    if repo then
        return "https://github.com/" .. repo .. "/archive/" .. (ref or "HEAD") .. ".zip"
    end
    if address:match("^https?://") then return address end
    return nil
end

function Extensions.install_url(address, settings, cb)
    local url = Extensions.archive_url(address)
    if not url then
        cb(nil, "only http(s) URLs and owner/name are supported")
        return
    end
    local root = Extensions.root()
    make_dir(root)
    local tmp = root .. "/.download.zip"
    os.remove(tmp)
    local ok = shell_ok("curl -sfL --max-redirs 5 --max-time 120 --connect-timeout 15 "
        .. quoted(url) .. " -o " .. quoted(tmp) .. " 2>/dev/null")
    if not ok or not has_file(tmp) then
        os.remove(tmp)
        cb(nil, "download failed")
        return
    end
    local repo = url:match("^https://github%.com/[^/]+/([^/]+)/archive/")
    local id, err = Extensions.install_zip(tmp, settings, repo)
    os.remove(tmp)
    cb(id, err)
end

-- Remove an installed extension, its settings and what is remembered about it.
function Extensions.remove(id, settings)
    if not valid_id(id) then return false, "invalid id" end
    local entry = Extensions.find(id, settings)
    if not entry then return false, "not installed" end
    if entry.bundled then return false, "bundled extensions cannot be removed" end
    remove_tree(entry.dir)
    if type(settings) == "table" and type(settings.extension_settings) == "table" then
        settings.extension_settings[id] = nil
    end
    local map = Extensions.enabled_map(settings)
    map[id] = nil
    if settings.extensions.crashed then settings.extensions.crashed[id] = nil end
    Storage.save_settings(settings)
    return true
end

return Extensions
