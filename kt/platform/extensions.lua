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

-- Package metadata must stay inside the installed directory. Reject links
-- as well as traversal, so local documentation cannot expose other files.
local function relative_file(dir, path)
    if type(path) ~= "string" or path == "" or path:sub(1, 1) == "/"
        or path:find("\\") or path:find("%c") or path:find(":") then return nil end
    local lfs = require("libs/libkoreader-lfs")
    local current = dir
    for part in path:gmatch("[^/]+") do
        if part == "." or part == ".." then return nil end
        current = current .. "/" .. part
        local attr = lfs.symlinkattributes and lfs.symlinkattributes(current)
        if attr and attr.mode == "link" then return nil end
    end
    if path:find("//", 1, true) or path:sub(-1) == "/" then return nil end
    local attrs = lfs.attributes(current)
    return attrs and attrs.mode == "file" and path or nil
end
Extensions.relative_file = relative_file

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

-- Distribution URLs are explicit HTTPS locations, never repository aliases.
-- Reject userinfo, fragments, spaces and alternate URL syntax.
function Extensions.normalize_https_url(value)
    if type(value) ~= "string" then return nil end
    local url = value:match("^%s*(.-)%s*$")
    if #url > 2048 or url:find("[%s%c]") or url:find("\\") or url:find("#", 1, true) then return nil end
    local authority = url:match("^https://([^/%?]+)")
    if not authority then return nil end
    if not authority:match("^[%w%.%-]+$") and not authority:match("^[%w%.%-]+:%d+$")
        and not authority:match("^%[[%x:%.]+%]$") and not authority:match("^%[[%x:%.]+%]:%d+$") then return nil end
    return url
end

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
    local api = data.api or data.api_version
    local api_min = type(api) == "table" and tonumber(api.min) or tonumber(api)
    local api_max = type(api) == "table" and tonumber(api.max) or tonumber(api)
    if not api_min or not api_max or api_min % 1 ~= 0 or api_max % 1 ~= 0
        or api_min > Extensions.API_VERSION or api_max < Extensions.API_VERSION then
        return nil, "incompatible extension API; this version needs " .. Extensions.API_VERSION
    end
    if type(data.min_app) == "string" and older(Constants.VERSION, data.min_app) then
        return nil, "needs KOTavern " .. data.min_app .. " or newer"
    end
    if data.id ~= nil and not valid_id(data.id) then return nil, "invalid extension id" end
    local entry = relative_file(dir, data.entry or "init.lua")
    if not entry then return nil, "invalid or missing entry path" end
    local function optional_string(v)
        return type(v) == "string" and v ~= "" and v or nil
    end
    local function documentation_file(value, fallback)
        return relative_file(dir, value or fallback)
    end
    local repo = optional_string(data.repository) or optional_string(data.repo)
    local update_url = type(data.update) == "table" and Extensions.normalize_https_url(data.update.url) or nil
    local locales = type(data.locales) == "string" and data.locales:match("^[%w_%-]+$") or nil
    return {
        id = valid_id(data.id) and data.id or nil,
        name = tostring(data.name or ""),
        version = tostring(data.version or ""),
        author = tostring(data.author or ""),
        description = tostring(data.description or ""),
        manifest_id = data.id,
        repo = repo,
        repository = repo,
        homepage = optional_string(data.homepage),
        documentation = optional_string(data.documentation),
        license = optional_string(data.license),
        readme = documentation_file(data.readme, "README.md"),
        changelog = documentation_file(data.changelog, "CHANGELOG.md"),
        icon = relative_file(dir, data.icon),
        api_min = api_min,
        api_max = api_max,
        min_app = optional_string(data.min_app),
        update_url = update_url,
        entry = entry,
        locales = locales,
        data_version = tonumber(data.data_version) or 1,
        loading_order = tonumber(data.loading_order) or 10,
        default_enabled = data.default_enabled == true,
        bundled = bundled == true,
        settings_schema = parse_settings_schema(data.settings),
    }
end

-- Presentation only. Cache the two labels on the discovered entry's lifetime;
-- compiling/running the extension (especially in Safe Mode) is not required.
local display_cache = setmetatable({}, { __mode = "k" })
function Extensions.display_metadata(entry)
    local I18n = require("kt/core/i18n")
    local lang = I18n.get_lang()
    local cached = display_cache[entry]
    if cached and cached.lang == lang then return cached.name, cached.description end
    local catalog
    if entry.locales then
        catalog = I18n.package_catalogue(lang, function(locale)
            local file = relative_file(entry.dir, entry.locales .. "/" .. locale .. ".po")
            return file and I18n.read_po(entry.dir .. "/" .. file) or nil
        end)
    end
    local function label(text)
        return catalog and catalog[text] or (entry.bundled and I18n.t(text)) or text
    end
    local name = entry.name_is_id and entry.id or label(entry.name)
    local raw = entry.description or ""
    local description = label(raw)
    if description == raw and raw:find("\n", 1, true) then
        description = raw:gsub("[^\n]+", label)
    end
    display_cache[entry] = { lang = lang, name = name, description = description }
    return name, description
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
            if not root.bundled then
                -- If a process stopped between the two renames, make the
                -- previous installed copy visible again, not a lost extension.
                for _,name in ipairs(names) do
                    local id = name:match("^%.old%-(.+)$")
                    if valid_id(id) and is_dir(root.dir .. "/" .. name) and not is_dir(root.dir .. "/" .. id) then
                        if os.rename(root.dir .. "/" .. name, root.dir .. "/" .. id) then
                            names[#names + 1] = id
                        end
                    end
                end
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
                if not entry.name or entry.name == "" then entry.name, entry.name_is_id = name, true end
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
    Tasks.set_runner(nil, nil, Tasks._activity_changed)
    local loaded = Extensions._loaded
    Extensions._loaded = {}
    Extensions._app = nil
    for _i, ext in ipairs(loaded) do
        -- Background work dies with the code that started it.
        Tasks.invalidate(ext.id)
        if ext.cleanup then pcall(ext.cleanup) end
        ExtApi.drop(ext.id)
    end
    Tasks.set_runner(nil)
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
    end, function(path)
        if app.refresh_task_indicator then app:refresh_task_indicator(path) end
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
function Extensions.problems(settings, entries)
    local out = {}
    local state = type(settings) == "table" and settings.extensions or {}
    for _i, entry in ipairs(entries or Extensions.list(settings)) do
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
    local function available(item)
        if not item.available then return true end
        -- Action contexts contain public scalar identity/status fields. Do
        -- not give a predicate a mutable reference to the menu's bindings.
        local context = {}
        for k,v in pairs(ctx or {}) do
            if type(v) ~= "table" and type(v) ~= "function" then context[k] = v end
        end
        local ok, yes = Events.guard(item.available, "action.available", context)
        return ok and yes == true
    end
    for _i, item in ipairs(ExtApi.registry("actions"):list()) do
        if listed_in(item, where) and (not ctx or not ctx.owner or item.owner == ctx.owner) and available(item) then
            out[#out + 1] = {
                id = item.id, owner = item.owner, label = item.label, icon = item.icon,
                section = item.section, order = item.order,
                on_tap = function()
                    if ExtApi.registry("actions"):get(item.id)~=item then return end
                    if ctx and ctx.path and Extensions._app and Extensions._app.state.current_chat_path~=ctx.path then return end
                    if not available(item) then return end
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
function Extensions.screens(where, ctx)
    local out = {}
    for _i, spec in ipairs(ExtApi.registry("screens"):list()) do
        if listed_in(spec, where) and (not ctx or not ctx.owner or spec.owner == ctx.owner) then
            out[#out + 1] = spec
        end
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
    local entries, total, seen = 0, 0, {}
    local lfs = require("libs/libkoreader-lfs")
    local function mkdir(path)
        local attrs = lfs.attributes(path)
        if attrs then return attrs.mode == "directory" end
        local parent = path:match("^(.*)/[^/]+$")
        return parent and mkdir(parent) and lfs.mkdir(path)
    end
    for entry in archive:iterate() do
        local path = tostring(entry.path or ""):gsub("/$", "")
        local size = tonumber(entry.size)
        if unsafe_entry(path) or #path > 1024 or path:find("%c") or path:find(":", 1, true)
            or path:find("//", 1, true) or path:sub(1, 2) == "./" or path:find("/./", 1, true)
            or path:sub(-2) == "/." or path == "." or seen[path]
            or (entry.mode ~= "file" and entry.mode ~= "directory") or not size or size < 0
            or size > 16 * 1024 * 1024 or total + size > 128 * 1024 * 1024 or entries >= 4096 then
            archive:close()
            return false, "the archive has an invalid or oversized layout"
        end
        seen[path] = true
        local dest = stage_dir .. "/" .. path
        if entry.mode == "directory" then
            if not mkdir(dest) then archive:close(); return false, "cannot create archive directory" end
        else
            -- Write only regular file contents. Never give libarchive a disk
            -- path: an archive entry may contain hardlink or other metadata.
            if not mkdir(dest:match("^(.*)/[^/]+$")) then archive:close(); return false, "cannot create archive directory" end
            local content = archive:extractToMemory(entry.path)
            local f = type(content) == "string" and #content == size and io.open(dest, "wb")
            if not f then archive:close(); return false, "cannot unpack archive file" end
            local wrote = f:write(content)
            local closed = f:close()
            if not wrote or not closed then archive:close(); return false, "cannot unpack archive file" end
        end
        entries = entries + 1
        total = total + size
    end
    local err = archive.err
    archive:close()
    if err or entries == 0 then return false, err or "the archive is empty" end
    return true
end

Extensions.extract_zip = extract_zip

-- Resolve the folder that holds manifest.json: the archive root or a single
-- wrapping directory from an author-prepared package.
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
function Extensions.install_dir(source, settings, id, options)
    options = options or {}
    local manifest, err = Extensions.parse_manifest(source, false)
    if not manifest then return nil, err end
    if options.expected_id then
        -- Legacy packages did not declare an id. The installed folder stays
        -- authoritative; do not migrate settings or persisted data implicitly.
        if manifest.id and manifest.id ~= (options.manifest_id or options.expected_id) then
            return nil, "extension identity does not match"
        end
        if options.require_id and manifest.id ~= (options.manifest_id or options.expected_id) then
            return nil, "the new source must declare the installed extension id"
        end
        if options.version and manifest.version:gsub("^v", "") ~= options.version:gsub("^v", "") then
            return nil, "package version does not match the update feed"
        end
        if options.validate then
            local ok, reason = options.validate(manifest)
            if not ok then return nil, reason end
        end
        id = options.expected_id
    end
    id = options.expected_id or manifest.id or id or tostring(source:match("([^/]+)/*$") or "")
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
    if is_dir(old) and not is_dir(target) then
        if not os.rename(old, target) then return nil, "cannot recover the previous extension" end
    end
    local update = is_dir(target)
    if update and not options.expected_id then return nil, "an extension already uses this id; use its update action" end
    remove_tree(old)
    if not make_dir(stage) or not shell_ok("cp -R " .. quoted(source .. "/.") .. " " .. quoted(stage)) then
        remove_tree(stage)
        return nil, "cannot copy the extension"
    end
    if options.before_replace then
        local ok, result = pcall(options.before_replace, id, manifest, update)
        if not ok or result == false then
            remove_tree(stage)
            return nil, "extension replacement cancelled"
        end
    end
    if update and not os.rename(target, old) then
        remove_tree(stage)
        return nil, "cannot replace the installed copy"
    end
    if not os.rename(stage, target) then
        if update then os.rename(old, target) end
        remove_tree(stage)
        return nil, "cannot install the extension"
    end
    if options.verify_replacement then
        local ok, accepted, reason = pcall(options.verify_replacement, id, manifest)
        if not ok or not accepted then
            remove_tree(target)
            if update then os.rename(old, target) end
            return nil, (ok and reason) or "new extension could not be loaded"
        end
    end
    -- A fresh install must start disabled even if old preferences happened to
    -- mention its id. Commit this together with any source metadata.
    local enabled, old_enabled, crashed, old_crashed
    if not update and type(settings) == "table" then
        enabled = Extensions.enabled_map(settings)
        old_enabled, enabled[id] = enabled[id], false
        crashed = settings.extensions.crashed
        if crashed then old_crashed, crashed[id] = crashed[id], nil end
    end
    local ok, saved = true, true
    if options.after_replace then
        ok, saved = pcall(options.after_replace, id)
    elseif enabled then
        ok, saved = pcall(Storage.save_settings, settings)
    end
    if not ok or not saved then
        if enabled then enabled[id] = old_enabled end
        if crashed then crashed[id] = old_crashed end
        remove_tree(target)
        if update then os.rename(old, target) end
        return nil, "could not save extension installation information"
    end
    remove_tree(old)
    return id
end

-- Install an extension from a .zip. Returns id, or nil + error.
function Extensions.install_zip(zip_path, settings, name, options)
    local archive = io.open(zip_path, "rb")
    if not archive then return nil, "file not found" end
    local signature = archive:read(4)
    archive:close()
    if signature ~= "PK\003\004" and signature ~= "PK\005\006" then
        return nil, "package must be a ZIP archive"
    end
    local root = Extensions.root()
    if not make_dir(root) then return nil, "cannot create the extensions folder" end
    local stage = root .. "/.stage"
    remove_tree(stage)
    make_dir(stage)
    local ok, err = Extensions.extract_zip(zip_path, stage)
    local dir = ok and Extensions.resolve_manifest_dir(stage)
    if not dir then
        remove_tree(stage)
        return nil, err or "the archive has no extension manifest"
    end
    if not name then
        local manifest = Extensions.parse_manifest(dir, false)
        -- A prepared package may wrap its content in one directory.
        local folder = dir ~= stage and dir:match("([^/]+)$")
        name = folder or (manifest and manifest.name:lower():gsub("[^%w]+", "-"))
    end
    local id, install_err = Extensions.install_dir(dir, settings, name, options)
    remove_tree(stage)
    return id, install_err
end

-- Manual installation accepts the exact package URL. Repository pages and
-- owner/name are not package locations; never infer a source archive.
Extensions.archive_url = Extensions.normalize_https_url

function Extensions.install_url(address, settings, cb, before_replace, verify_replacement)
    local url = Extensions.archive_url(address)
    if not url then cb(nil, "package must be an HTTPS URL"); return end
    local handle, err = require("kt/platform/bgcurl").get(url, {
        max_time = 120, max_bytes = 64 * 1024 * 1024, user_agent = "KOTavern", https_only = true,
        on_done = function(path, _, problem)
            if not path then cb(nil, problem or "download failed"); return end
            cb(Extensions.install_zip(path, settings, nil, {
                before_replace = before_replace,
                verify_replacement = verify_replacement,
            }))
        end,
    })
    if not handle then cb(nil, err or "download failed") end
    return handle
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
    if settings.extensions.sources then settings.extensions.sources[id] = nil end
    if settings.extensions.installed_builds then settings.extensions.installed_builds[id] = nil end
    Storage.save_settings(settings)
    return true
end

return Extensions
