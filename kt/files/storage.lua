-- Persistence layer: JSON files on disk
-- Characters: .png files with embedded JSON (SillyTavern format)
-- Connections, presets, personas, settings: .json files
-- Chats: .jsonl files

local lfs = require("libs/libkoreader-lfs")
local DataStorage = require("datastorage")

local Util = require("kt/core/util")
local Constants = require("kt/core/constants")

local Storage = {}

-- mtime-keyed read cache: draw functions run on EVERY refresh, and several
-- pages call these loaders per row per paint (chats list, dashboard favorites,
-- lorebooks). Invalidation is automatic - any save bumps the mtime.
local _read_cache = {}
local function cached_table(path, loader, cache_key)
    cache_key = cache_key or path
    local ok_mt, mtime = pcall(lfs.attributes, path, "modification")
    local ent = _read_cache[cache_key]
    if ent and ent.mtime == mtime then
        return ent.value
    end
    local value = loader()
    if ok_mt then
        _read_cache[cache_key] = { mtime = mtime, value = value }
    end
    return value
end

-- Root data directory. A custom root (Settings → Data → Data folder) moves
-- everything under <root>/kotavern; it is honored only while the directory
-- exists (a removed SD card falls back to the default instead of bricking).
local function custom_root()
    local ok, v = pcall(function()
        return G_reader_settings:readSetting("kotavern_data_root")
    end)
    if ok and type(v) == "string" and v ~= "" then
        return v
    end
    return nil
end

local function data_dir()
    local c = custom_root()
    if c then
        local ok, mode = pcall(lfs.attributes, c, "mode")
        if ok and mode == "directory" then
            return c .. "/kotavern"
        end
    end
    return DataStorage:getSettingsDir() .. "/kotavern"
end

local function ensure_dir(path)
    if lfs.attributes(path, "mode") ~= "directory" then
        local ok, err = lfs.mkdir(path)
        if not ok then
            return nil, err
        end
    end
    return path
end

-- Public root of the plugin's data folder (<data>/kotavern). Extensions and
-- their install staging live under it.
function Storage.kotavern_root()
    return data_dir()
end

function Storage.ensure_data_dirs()
    local root = data_dir()
    ensure_dir(root)
    ensure_dir(root .. "/characters")
    ensure_dir(root .. "/chats")
    return root
end

-- Debug log (debug.txt): one entry per failed API request, pulled off the
-- device for diagnosis. Capped so it can never fill e-ink storage.
local DEBUG_PATH_TAIL = "/debug.txt"
local DEBUG_MAX_BYTES = 64 * 1024
local DEBUG_KEEP_BYTES = 32 * 1024

function Storage.debug_path()
    return data_dir() .. DEBUG_PATH_TAIL
end

-- Pure trim: append entry to existing text, keeping the tail under the cap.
-- (Exposed for the headless harness; append_debug adds the file I/O.)
function Storage.trim_debug_log(existing, entry)
    existing = tostring(existing or "")
    local combined = existing
    if combined ~= "" and not combined:match("\n$") then
        combined = combined .. "\n"
    end
    combined = combined .. tostring(entry or "") .. "\n"
    if #combined > DEBUG_MAX_BYTES then
        combined = combined:sub(#combined - DEBUG_KEEP_BYTES + 1)
        local nl = combined:find("\n")
        if nl then
            combined = combined:sub(nl + 1)
        end
    end
    return combined
end

-- Append a debug entry atomically (temp + rename). Never throws: a broken
-- debug write must not mask the API error being recorded.
function Storage.append_debug(entry)
    local ok = pcall(function()
        local path = Storage.debug_path()
        ensure_dir(data_dir())
        local f = io.open(path, "r")
        local existing = ""
        if f then
            existing = f:read("*a") or ""
            f:close()
        end
        local combined = Storage.trim_debug_log(existing, entry)
        local tmp = path .. ".tmp"
        local w = io.open(tmp, "w")
        if not w then
            return
        end
        w:write(combined)
        w:close()
        os.rename(tmp, path)
    end)
    return ok
end

-- Files that failed to parse are copied aside before anything can replace them.
local _corrupted = {}
local function keep_corrupt(path, content)
    local copy = path .. ".corrupt"
    local existing = io.open(copy, "rb")
    if existing then
        local same = existing:read("*a") == content
        existing:close()
        if same then return true end
        copy = path .. "." .. os.time() .. ".corrupt"
    end
    if Util.write_file(copy, content) then
        _corrupted[#_corrupted + 1] = copy
        return true
    end
    if Storage.on_write_error then Storage.on_write_error(copy, "Could not preserve the original file") end
    return false
end

-- The copies made since the last call (the app tells the user about them).
function Storage.take_corrupted()
    local out = _corrupted
    _corrupted = {}
    return out
end

-- Write through the atomic helper; `Storage.on_write_error(path, err)` hears
-- about failures, so a full disk is never silent.
local function write_file(path, content)
    local ok, err = Util.write_file(path, content)
    if not ok and Storage.on_write_error then
        Storage.on_write_error(path, err)
    end
    return ok, err
end

-- JSON file helpers
local function read_json_file(path, keep_null)
    local f = io.open(path, "r")
    if not f then
        return nil
    end
    local content = f:read("*a")
    f:close()
    if content == "" then
        return nil
    end
    local ok, data = pcall(Util.decode_json, content)
    if ok then
        return keep_null and data or Util.clean_json(data)
    end
    keep_corrupt(path, content)
    return nil
end

local function write_json_file(path, data, keep_null)
    local dir = path:match("^(.*/)")
    if dir then
        ensure_dir(dir)
    end
    local json = require("json")
    -- Defensive: LuaJSON null sentinels that leaked through callers would make
    -- json.encode fail and silently drop the whole write.
    if not keep_null then data = Util.clean_json(data) end
    local ok, encoded = pcall(json.encode, data)
    if not ok then
        return false, encoded
    end
    local written, err = write_file(path, encoded)
    if not written then
        return false, err
    end
    -- The read cache is keyed by the mtime, whose resolution is ONE SECOND:
    -- a write inside the same second as the last read would stay invisible
    -- (the theme manager writes and reads back immediately). Drop the entry.
    _read_cache[path] = nil
    return true
end

-- JSONL helpers
local read_jsonl_header  -- forward declaration (defined below)

local function chat_row(data, first)
    if type(data) ~= "table" then return false end
    if first then
        -- Early local files stored metadata directly, without the ST wrapper.
        return type(data.chat_metadata) == "table" or
            (not data.chat_metadata and not data.role and not data.is_user and not data.mes
                and (data.chat_id ~= nil or data.created_at ~= nil or data.character_name ~= nil))
    end
    return type(data.mes) == "string" or type(data.content) == "string"
end

local function read_jsonl(path)
    local f = io.open(path, "r")
    if not f then
        return {}
    end
    local lines = {}
    local broken = false
    for line in f:lines() do
        if line ~= "" then
            local ok, data = pcall(Util.decode_json, line)
            if ok and chat_row(data, #lines == 0) then
                table.insert(lines, Util.clean_json(data))
            else
                broken = true
                if #lines == 0 then break end -- Never promote a surviving message to header.
            end
        end
    end
    f:close()
    if broken then
        local raw = io.open(path, "rb")
        if not raw then return {} end
        local original = raw:read("*a")
        raw:close()
        if not original or not keep_corrupt(path, original) then return {} end
    end
    return lines
end

local function write_jsonl(path, items)
    local dir = path:match("^(.*/)")
    if dir then
        ensure_dir(dir)
    end
    local json = require("json")
    local lines = {}
    for _, item in ipairs(items or {}) do
        item = Util.clean_json(item)
        local ok, encoded = pcall(json.encode, item)
        if not ok then
            -- Dropping the line would silently delete a message.
            if Storage.on_write_error then Storage.on_write_error(path, encoded) end
            return false, encoded
        end
        table.insert(lines, encoded)
    end
    local written, err = write_file(path, table.concat(lines, "\n") .. "\n")
    if not written then
        return false, err
    end
    -- mtime has one-second granularity on some targets: a rewrite in the same
    -- second must still invalidate the header cache used by book rebuilds.
    _read_cache[tostring(path) .. "#header"] = nil
    return true
end

function Storage.data_dir()
    return data_dir()
end

function Storage.characters_dir()
    return data_dir() .. "/characters"
end

function Storage.chats_dir()
    return data_dir() .. "/chats"
end

-- === Disk usage (Settings → Data → Storage usage) ==============================
-- Recursive size walk; never throws (a broken dir must not break the paint).

local function dir_size(path, pattern)
    local bytes, count = 0, 0
    local function walk(dir)
        for name in lfs.dir(dir) do
            if name ~= "." and name ~= ".." and not name:match("%.tmp$") then
                local full = dir .. "/" .. name
                local mode = lfs.attributes(full, "mode")
                if mode == "directory" then
                    walk(full)
                elseif mode == "file" and (not pattern or full:match(pattern)) then
                    bytes = bytes + (lfs.attributes(full, "size") or 0)
                    count = count + 1
                end
            end
        end
    end
    pcall(function()
        if lfs.attributes(path, "mode") == "directory" then
            walk(path)
        end
    end)
    return bytes, count
end

-- Human size: 512 B, 1.9 KB, 3.2 MB, 1.0 GB (units need no translation).
function Storage.format_bytes(n)
    n = tonumber(n) or 0
    if n < 1024 then
        return string.format("%d B", math.floor(n))
    elseif n < 1024 * 1024 then
        return string.format("%.1f KB", n / 1024)
    elseif n < 1024 * 1024 * 1024 then
        return string.format("%.1f MB", n / (1024 * 1024))
    end
    return string.format("%.1f GB", n / (1024 * 1024 * 1024))
end

-- Per-category { key, msgid, bytes, count }. Labels resolve via _() at paint.
function Storage.disk_usage()
    local root = data_dir()
    local cats = {
        { key = "characters", msgid = "Character cards", dir = root .. "/characters" },
        { key = "chats", msgid = "Chats", dir = root .. "/chats", pattern = "%.jsonl$" },
        { key = "personas", msgid = "Personas", dir = root .. "/personas" },
        { key = "presets", msgid = "Presets", dir = nil }, -- presets.json + profiles.json below
        { key = "worlds", msgid = "Lorebooks", dir = root .. "/worlds" },
        { key = "images", msgid = "Chat images", dir = root .. "/chat_images" },
        { key = "config", msgid = "Other files", dir = nil }, -- small JSONs + debug log below
    }
    local out = {}
    for _, c in ipairs(cats) do
        local bytes, count = 0, 0
        if c.key == "presets" then
            for _, f in ipairs({ root .. "/presets.json", root .. "/profiles.json" }) do
                local size = lfs.attributes(f, "size")
                if size then
                    bytes = bytes + size
                    count = count + 1
                end
            end
            local presets = Storage.list_presets()
            if type(presets) == "table" then
                count = count + #presets
            end
        elseif c.key == "personas" then
            bytes, count = dir_size(c.dir)
            local size = lfs.attributes(root .. "/personas.json", "size")
            if size then
                bytes = bytes + size
                count = count + 1
            end
        elseif c.key == "config" then
            bytes, count = dir_size(root .. "/extension_sessions")
            for _, f in ipairs({ root .. "/connections.json", root .. "/settings.json",
                root .. "/favorites.json", root .. "/personas.json", root .. "/debug.txt" }) do
                local size = lfs.attributes(f, "size")
                if size then
                    bytes = bytes + size
                    count = count + 1
                end
            end
        else
            bytes, count = dir_size(c.dir, c.pattern)
        end
        out[#out + 1] = { key = c.key, msgid = c.msgid, bytes = bytes, count = count }
    end
    return out
end

-- Move the whole data tree to a new root (<root>/kotavern) with a pure-Lua
-- recursive copy (no shell dependency on device), then point the core
-- setting at it. Stages and checks every copy before the final rename. src_override exists only for
-- the headless harness (production always migrates the live data dir).
-- Returns ok, err.
function Storage.migrate_data_root(new_root, src_override)
    new_root = tostring(new_root or ""):gsub("/+$", "")
    local src = src_override or data_dir()
    if new_root == "" or new_root == "/" then
        return false, "invalid"
    end
    local dst = new_root .. "/kotavern"
    if dst == src then
        return true, "same"
    end
    -- Refuse nesting either way (would recurse or orphan data).
    if (dst .. "/"):sub(1, #src + 1) == src .. "/"
        or (src .. "/"):sub(1, #dst + 1) == dst .. "/" then
        return false, "invalid"
    end
    -- Never overlay a different installation, even if a later file fails.
    local function empty_or_absent(dir)
        local mode = lfs.attributes(dir, "mode")
        if not mode then return true end
        if mode ~= "directory" then return false end
        for name in lfs.dir(dir) do
            if name ~= "." and name ~= ".." then return false end
        end
        return true
    end
    if not empty_or_absent(dst) then return false, "occupied" end
    local function ensure_tree(path)
        local cur = path:sub(1, 1) == "/" and "/" or ""
        for part in path:gmatch("[^/]+") do
            cur = cur == "/" and cur .. part or (cur ~= "" and cur .. "/" .. part or part)
            if not ensure_dir(cur) then return false end
        end
        return true
    end
    if not ensure_tree(new_root) then return false, "copy" end
    local stage = new_root .. "/.kotavern-move-" .. Util.uuid()
    if not lfs.mkdir(stage) then return false, "copy" end
    local function copy_file(from, to)
        local f = io.open(from, "rb")
        if not f then return false end
        local out = io.open(to, "wb")
        if not out then f:close(); return false end
        local ok = true
        while true do
            local chunk, err = f:read(65536)
            if not chunk then ok = not err; break end
            if not out:write(chunk) then ok = false; break end
        end
        f:close()
        return out:close() and ok
    end
    -- Rewrite only host-owned references with this exact source root. Do
    -- not reinterpret external paths just because a folder is named kotavern.
    local function relocate(target, rel)
        local chat = rel:match("^chats/[^/]+/[^/]+%.jsonl$")
        if not chat and rel ~= "settings.json" and rel ~= "personas.json" and rel ~= "favorites.json" then
            return true
        end
        local f = io.open(target, "rb")
        if not f then return false end
        local raw = f:read(chat and "*l" or "*a")
        local ok, doc = pcall(Util.decode_json, raw or "")
        if not ok or type(doc) ~= "table" then f:close(); return true end
        local changed = false
        local function rebase(path, dir)
            local prefix = src .. "/" .. dir .. "/"
            if type(path) == "string" and path:sub(1, #prefix) == prefix then
                local name = path:sub(#prefix + 1)
                if name ~= "" and name ~= "." and name ~= ".." and not name:find("/", 1, true) then
                    changed = true
                    return dst .. "/" .. dir .. "/" .. name
                end
            end
            return path
        end
        if chat then
            local meta = type(doc.chat_metadata) == "table" and doc.chat_metadata or doc
            meta.character_path = rebase(meta.character_path, "characters")
        elseif rel == "personas.json" then
            for _, person in ipairs(type(doc.list) == "table" and doc.list or {}) do
                if type(person) == "table" then
                    person.avatar = rebase(person.avatar, "personas")
                    for i, card in ipairs(type(person.characters) == "table" and person.characters or {}) do
                        person.characters[i] = rebase(card, "characters")
                    end
                end
            end
        elseif rel == "favorites.json" then
            for i, card in ipairs(doc) do doc[i] = rebase(card, "characters") end
        elseif type(doc.tag_map) == "table" then
            local tags = {}
            for path, values in pairs(doc.tag_map) do tags[rebase(path, "characters")] = values end
            doc.tag_map = tags
        end
        if not changed then f:close(); return true end
        local encoded = require("json").encode(doc)
        if chat then
            local rest = f:read("*a")
            if not rest then f:close(); return false end
            encoded = encoded .. "\n" .. rest
        end
        f:close()
        return Util.write_file(target, encoded)
    end
    local function copy_tree(from, to)
        for name in lfs.dir(from) do
            if name ~= "." and name ~= ".." and not name:match("%.tmp$") then
                local source, target = from .. "/" .. name, to .. "/" .. name
                local mode = lfs.symlinkattributes(source, "mode")
                if mode == "directory" then
                    if not lfs.mkdir(target) or not copy_tree(source, target) then return false end
                elseif mode ~= "file" or not copy_file(source, target) or not relocate(target, target:sub(#stage + 2)) then
                    return false
                end
            end
        end
        return true
    end
    local ok, copied = pcall(function()
        return not lfs.attributes(src, "mode") or copy_tree(src, stage)
    end)
    -- POSIX rename may replace an empty directory but not a populated one.
    if not ok or not copied or not empty_or_absent(dst) or not os.rename(stage, dst) then
        require("ffi/util").purgeDir(stage)
        return false, "copy"
    end
    if G_reader_settings and G_reader_settings.saveSetting then
        G_reader_settings:saveSetting("kotavern_data_root", new_root)
        pcall(function() G_reader_settings:flush() end)
    end
    return true
end

-- === Connections ===
function Storage.list_connections()
    -- mtime cache (audit D2): the header counts connections on EVERY
    -- paint; the file read + JSON decode was per-frame before.
    local path = data_dir() .. "/connections.json"
    return cached_table(path, function()
        return read_json_file(path) or {}
    end)
end

function Storage.save_connections(connections)
    return write_json_file(data_dir() .. "/connections.json", connections)
end

-- === Connection Profiles (SillyTavern parity) ===
-- A profile snapshots {connection_id, preset_id} so the chat can switch both
-- atomically. Optional fields (stop, start_reply_with) ride along for later.
function Storage.list_profiles()
    -- mtime cache (audit D2): profiles ride the chat composer path.
    local path = data_dir() .. "/profiles.json"
    return cached_table(path, function()
        return read_json_file(path) or {}
    end)
end

function Storage.save_profiles(profiles)
    return write_json_file(data_dir() .. "/profiles.json", profiles)
end

-- === Presets ===
function Storage.list_presets()
    -- mtime cache (audit D2): header count per paint.
    local path = data_dir() .. "/presets.json"
    return cached_table(path, function()
        local presets = read_json_file(path) or {}
        local Export = require("kt/files/export")
        for _i, preset in ipairs(presets) do
            Export.promote_st_fields(preset)
        end
        return presets
    end)
end

function Storage.save_presets(presets)
    return write_json_file(data_dir() .. "/presets.json", presets)
end

-- === Chat themes (the full-appearance successors of bubble themes) ===
-- One theme = the WHOLE chat look (style, geometry, text, colors, avatars,
-- backdrop, custom CSS - ktui/chat_theme.lua owns the schema). Stored as
-- {id, name, theme}; the first access migrates any legacy bubble_themes
-- entries in (old file kept untouched for safety).
function Storage.list_chat_themes()
    -- mtime cache (audit D2): the theme manager + editor re-read per
    -- paint. The one-time bubble-themes migration below WRITES this file,
    -- which bumps the mtime and re-loads the cache - no staleness.
    local path = data_dir() .. "/chat_themes.json"
    local themes = cached_table(path, function()
        return read_json_file(path)
    end)
    if themes then return themes end
    -- One-time migration: bubble themes -> full chat themes (new keys
    -- stay unset = inherit). The old file survives for a rollback.
    local old = read_json_file(data_dir() .. "/bubble_themes.json") or {}
    local migrated = {}
    local ChatTheme = require("ktui/chat_theme")
    for mi = 1, #old do
        local t = old[mi]
        if type(t) == "table" then
            local presets = {
                none = { surface = "#ffffff", user = "#f0f0f0" },
                paper = { surface = "#f2f2f2", user = "#e6e6e6" },
                gray = { surface = "#e8e8e8", user = "#dbdbdb" },
            }
            local bg = presets[t.chat_bg] or presets.paper
            local theme = ChatTheme.normalize({
                name = t.name,
                style = t.style,
                bubble_radius = t.radius,
                density = t.density,
                colors = { surface = bg.surface, user_panel = bg.user },
                show_avatars = t.show_avatars,
                show_timestamps = t.show_timestamps,
                show_tokens = t.show_tokens,
            })
            theme.name = t.name or theme.name
            migrated[#migrated + 1] = {
                id = t.id, name = t.name or "?", theme = theme,
            }
        end
    end
    if #migrated > 0 then
        write_json_file(path, migrated)
        return migrated
    end
    return {}
end

function Storage.save_chat_themes(themes)
    return write_json_file(data_dir() .. "/chat_themes.json", themes)
end

-- === Book themes (the Book-mode look) ===
-- The named looks of the generated book: the same model as the chat themes
-- (a store of snapshots + the built-in presets).

function Storage.list_book_themes()
    local path = data_dir() .. "/book_themes.json"
    local themes = cached_table(path, function()
        return read_json_file(path)
    end)
    if themes then return themes end
    return {}
end

function Storage.save_book_themes(themes)
    return write_json_file(data_dir() .. "/book_themes.json", themes)
end

-- Drop-in fonts (KOReader EXT_FONT_DIR parity): anything the user copies
-- here (or installs through the font picker) is listed alongside the
-- system fonts without a KOReader restart.
function Storage.fonts_dir()
    local dir = data_dir() .. "/fonts"
    ensure_dir(dir)
    return dir
end

-- === Personas ===
function Storage.personas_images_dir()
    local dir = data_dir() .. "/personas"
    ensure_dir(dir)
    return dir
end

-- Cover art chosen by the user for the Book mode. Copied here (never
-- referenced in place) so a moved card or a deleted original cannot leave
-- the generated book with a broken cover.
function Storage.covers_dir()
    local dir = data_dir() .. "/covers"
    ensure_dir(dir)
    return dir
end

-- === Chat inline images (ST: images inside message markdown) ===
-- Disk cache keyed by a 64-bit hash of the source URL.
function Storage.chat_images_dir()
    local dir = data_dir() .. "/chat_images"
    ensure_dir(dir)
    return dir
end

-- === World Info / Lorebooks (ST format: { entries = { uid: entry } }) ===
function Storage.worlds_dir()
    local dir = data_dir() .. "/worlds"
    ensure_dir(dir)
    return dir
end

function Storage.list_worlds()
    -- mtime cache keyed on the DIRECTORY (audit D2): every in-app world
    -- write is temp+rename (os.rename rewrites the dir entry) and every
    -- delete is os.remove - both update the dir mtime on POSIX, and a
    -- file-manager copy does too, so the cache cannot go stale.
    local lfs = require("libs/libkoreader-lfs")
    local dir = Storage.worlds_dir()
    local out = cached_table(dir, function()
        local names = {}
        for name in lfs.dir(dir) do
            local file = name:match("^(.+)%.json$")
            if file then
                table.insert(names, file)
            end
        end
        table.sort(names)
        return names
    end)
    return out
end

-- Lorebook names become file names: no path separators.
function Storage.world_name(name)
    return (tostring(name):gsub("[/\\]", "_"))
end

local function world_path(name)
    return Storage.worlds_dir() .. "/" .. Storage.world_name(name) .. ".json"
end

function Storage.unique_world_name(name)
    local base = Storage.world_name(name)
    local out, n = base, 1
    while lfs.attributes(world_path(out), "mode") do
        n = n + 1
        out = base .. " (" .. n .. ")"
    end
    return out
end

function Storage.load_world(name)
    local path = world_path(name)
    return cached_table(path, function()
        local data = read_json_file(path, true)
        return type(data) == "table" and data or nil
    end)
end

function Storage.save_world(name, data)
    -- The list is cached by the directory mtime (one-second resolution).
    _read_cache[Storage.worlds_dir()] = nil
    return write_json_file(world_path(name), data, true)
end

function Storage.delete_world(name)
    local path = world_path(name)
    local removed, err = os.remove(path)
    _read_cache[path] = nil
    _read_cache[Storage.worlds_dir()] = nil
    return not not removed, err
end

-- Save the new copy first; remove the old name only once every referenced
-- chat and Persona is durable. A write error leaves both names usable.
function Storage.rename_world(old, name, body)
    if lfs.attributes(world_path(name)) then return false end
    if not Storage.save_world(name, body) then return false end
    for _, info in ipairs(Storage.list_all_chats()) do
        local header = Storage.chat_header(info.path)
        local cfg = header and header.chat_metadata and header.chat_metadata.world_info
        if type(cfg) == "table" and cfg.selected == old then
            local f = io.open(info.path, "rb")
            if not f then return false end
            local first, rest = f:read("*l"), f:read("*a")
            f:close()
            local ok, original = pcall(Util.decode_json, first or "")
            if not rest or not ok or type(original) ~= "table" then return false end
            original.chat_metadata.world_info.selected = name
            local encoded, data = pcall(require("json").encode, original)
            if not encoded or not write_file(info.path, data .. "\n" .. rest) then return false end
            _read_cache[info.path .. "#header"] = nil
        end
    end
    local personas = read_json_file(data_dir() .. "/personas.json", true)
    local changed = false
    for _, person in ipairs(type(personas) == "table" and type(personas.list) == "table" and personas.list or {}) do
        if type(person) == "table" and person.lorebook == old then person.lorebook = name; changed = true end
    end
    if changed and not write_json_file(data_dir() .. "/personas.json", personas, true) then return false end
    return Storage.delete_world(old)
end

function Storage.list_personas()
    local path = data_dir() .. "/personas.json"
    return cached_table(path, function()
        local data = read_json_file(path)
        if not data then
            return { list = {}, active = nil }
        end
        if type(data.list) ~= "table" then
            data.list = {}
        end
        return data
    end)
end

-- The native list is a cached, forgiving view. A revision-checked library
-- edit must instead work on a fresh, lossless copy and refuse an invalid file.
function Storage.personas_for_edit()
    local path = data_dir() .. "/personas.json"
    local mode, _, errno = lfs.symlinkattributes(path, "mode")
    if not mode and errno == 2 then return { list = require("json").util.InitArray({}) } end
    if mode ~= "file" then return nil, "read_failed" end
    local data = read_json_file(path, true)
    if type(data) ~= "table" or type(data.list) ~= "table" then return nil, "invalid_document" end
    -- Some native installs encode an empty list as {} instead of [].
    if next(data.list) and not require("json").util.IsArray(data.list) then return nil, "invalid_document" end
    return data
end

function Storage.save_personas(data, keep_null)
    local path = data_dir() .. "/personas.json"
    if keep_null then
        local mode = lfs.symlinkattributes(path .. ".tmp", "mode")
        if mode and mode ~= "file" then return false end
    end
    return write_json_file(path, data, keep_null)
end

function Storage.upsert_persona(persona)
    local data = Storage.list_personas()
    if not persona.id or persona.id == "" then
        persona.id = "persona_" .. tostring(os.time()) .. "_" .. tostring(math.random(1000, 9999))
    end
    local found = false
    for i, p in ipairs(data.list) do
        if p.id == persona.id then
            data.list[i] = persona
            found = true
            break
        end
    end
    if not found then
        table.insert(data.list, persona)
    end
    Storage.save_personas(data)
    return persona.id
end

function Storage.delete_persona(id)
    local data = Storage.list_personas()
    local list = {}
    for _, p in ipairs(data.list) do
        if p.id ~= id then
            table.insert(list, p)
        end
    end
    if data.active == id then
        data.active = nil
    end
    data.list = list
    Storage.save_personas(data)
end

function Storage.set_active_persona(id)
    local data = Storage.list_personas()
    data.active = id
    Storage.save_personas(data)
end

-- Remove every chat file belonging to a character (used when deleting the card).
-- The chat dir is keyed on a normalized filename, so distinct names can share
-- one directory ("Anna" vs "anna"); each file's header is the source of truth.
-- With `card_path`, only the chats started from that card go (another card
-- with the same name still exists).
function Storage.delete_chats_for(character_name, card_path, include_unbound)
    local want = (tostring(character_name or ""):lower())
    for _i, chat in ipairs(Storage.list_chats(character_name)) do
        local header = read_jsonl_header(chat.path)
        local meta = header and header.chat_metadata
        local owner = meta and meta.character_name
        -- A damaged or absent header does not prove ownership. A stale
        -- same-name association to another card must survive as well.
        if type(owner) == "string" and owner:lower() == want
            and (not card_path or meta.character_path == card_path or include_unbound and not meta.character_path) then
            os.remove(chat.path)
        end
    end
end

-- A path in `dir` that does not exist yet: stem.ext, stem_2.ext, ...
function Storage.unique_path(dir, stem, ext)
    local path, n = dir .. "/" .. stem .. "." .. ext, 1
    while lfs.attributes(path, "mode") do
        n = n + 1
        path = dir .. "/" .. stem .. "_" .. n .. "." .. ext
    end
    return path
end

-- Preview text of a chat's last message (used by the Chats page).
-- Reads only the last JSONL line; cheap even for many chats.
function Storage.chat_preview(path)
    return cached_table(path, function()
        local f = io.open(path, "r")
        if not f then
            return ""
        end
        local last
        for line in f:lines() do
            last = line
        end
        f:close()
        if not last or last == "" then
            return ""
        end
        local ok, msg = pcall(Util.decode_json, last)
        if not ok or type(msg) ~= "table" then
            return ""
        end
        msg = Util.clean_json(msg)
        local text = tostring(msg.mes or msg.content or "")
        text = text:gsub("<!%-%-.-%-%->", " "):gsub("</?%a[^<>]->", " ")
        text = text:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
        if #text > 110 then
            -- Cut between characters, not inside one.
            local cut = 110
            while cut > 0 and (text:byte(cut + 1) or 0) >= 128 and text:byte(cut + 1) < 192 do
                cut = cut - 1
            end
            text = text:sub(1, cut) .. "…"
        end
        return text
    end)
end

-- === Groups (SillyTavern's group files; members are card file names) ===
local function group_path(id)
    return data_dir() .. "/groups/" .. Util.safe_filename(tostring(id)) .. ".json"
end

function Storage.get_group(id)
    local group = read_json_file(group_path(id))
    if type(group) ~= "table" or group.id ~= id then return nil end
    group.members = group.members or {}
    group.disabled_members = group.disabled_members or {}
    return group
end

function Storage.list_groups()
    local dir = data_dir() .. "/groups"
    ensure_dir(dir)
    local groups = {}
    for f in lfs.dir(dir) do
        local id = f:match("^(.*)%.json$")
        local group = id and Storage.get_group(id)
        if group then groups[#groups + 1] = group end
    end
    table.sort(groups, function(a, b) return tostring(a.name) < tostring(b.name) end)
    return groups
end

function Storage.save_group(group)
    ensure_dir(data_dir() .. "/groups")
    group.id = group.id or (tostring(os.time()) .. tostring(math.random(1000, 9999)))
    return write_json_file(group_path(group.id), group)
end

-- Removes the group and its chats, as SillyTavern does.
function Storage.delete_group(id)
    local dir = Storage.chat_dir("group-" .. id)
    for f in lfs.dir(dir) do
        if f:match("%.jsonl$") then os.remove(dir .. "/" .. f) end
    end
    lfs.rmdir(dir)
    os.remove(group_path(id))
end

-- === Favorites ===
function Storage.list_favorites()
    local path = data_dir() .. "/favorites.json"
    return cached_table(path, function()
        local data = read_json_file(path)
        if type(data) ~= "table" then
            return {}
        end
        return data
    end)
end

function Storage.save_favorites(favorites)
    return write_json_file(data_dir() .. "/favorites.json", favorites)
end

function Storage.is_favorite(path)
    for _, p in ipairs(Storage.list_favorites()) do
        if p == path then
            return true
        end
    end
    return false
end

-- Toggle favorite state for a character path; returns the new state.
function Storage.toggle_favorite(path)
    local favorites = Storage.list_favorites()
    for i, p in ipairs(favorites) do
        if p == path then
            table.remove(favorites, i)
            Storage.save_favorites(favorites)
            return false
        end
    end
    table.insert(favorites, path)
    Storage.save_favorites(favorites)
    return true
end

function Storage.get_active_persona()
    local data = Storage.list_personas()
    return data.active or nil
end

function Storage.get_persona(id)
    if not id then return nil end
    local data = Storage.list_personas()
    for _, p in ipairs(data.list) do
        if p.id == id then
            return p
        end
    end
    return nil
end

-- === Settings ===
function Storage.load_settings()
    local path = data_dir() .. "/settings.json"
    return read_json_file(path) or {}
end

function Storage.save_settings(settings)
    return write_json_file(data_dir() .. "/settings.json", settings)
end

-- === Characters (PNG-based, basic listing) ===
function Storage.list_character_files()
    local dir = Storage.characters_dir()
    ensure_dir(dir)
    local files = {}
    for f in lfs.dir(dir) do
        if f:match("%.[Pp][Nn][Gg]$") or f:match("%.[Jj][Ss][Oo][Nn]$") then
            table.insert(files, dir .. "/" .. f)
        end
    end
    table.sort(files)
    return files
end

function Storage.character_name_from_path(path)
    local name = path:match("([^/\\]+)%.[Pp][Nn][Gg]$") or path:match("([^/\\]+)%.[Jj][Ss][Oo][Nn]$")
    return name or "unknown"
end

-- === Chats ===
function Storage.chat_dir(character_name)
    local sanitized = Util.safe_filename(character_name)
    local dir = data_dir() .. "/chats/" .. sanitized
    ensure_dir(dir)
    return dir
end

function Storage.chat_path(character_name, chat_id)
    local sanitized = Util.safe_filename(character_name)
    ensure_dir(data_dir() .. "/chats")
    local dir = data_dir() .. "/chats/" .. sanitized
    ensure_dir(dir)
    local filename = Util.escape_path_segment(chat_id or "chat") .. ".jsonl"
    return dir .. "/" .. filename
end

read_jsonl_header = function(path)
    local f = io.open(path, "r")
    if not f then
        return nil
    end
    local line = f:read("*l")
    f:close()
    if not line or line == "" then
        return nil
    end
    local ok, data = pcall(Util.decode_json, line)
    if ok and type(data) == "table" then
        return Util.clean_json(data)
    end
    return nil
end

-- Header line of a chat file (mtime-cached; cheap enough for per-paint use).
function Storage.chat_header(path)
    return cached_table(path, function()
        return read_jsonl_header(path)
    end, tostring(path) .. "#header")
end

function Storage.load_chat(path)
    local items = read_jsonl(path)
    if #items == 0 then
        return nil
    end
    local header = table.remove(items, 1)
    local messages = items
    -- Convert ST-schema messages to the internal model (auto-detects legacy too)
    local Models = require("kt/domain/models")
    local meta = Models.from_st_header(header)
    for i, msg in ipairs(messages) do
        msg = Models.normalize_message(msg)
        -- Files without ids: derive one from the position, so two reads of the
        -- same file agree until the next save writes it down.
        if type(msg) == "table" and not msg.id then
            msg.id = "l" .. i .. "-" .. tostring(msg.send_date or 0)
        end
        messages[i] = msg
    end
    return {
        header = { chat_metadata = meta },
        messages = messages,
    }
end

-- Bind the chosen local card in the imported copy only. Keep original ST
-- message lines intact: swipes, dates and other clients' metadata are opaque.
function Storage.import_chat(source, dest, name, card_path, title)
    local f = io.open(source, "rb")
    if not f then return false, "Cannot open chat" end
    local first = f:read("*l")
    local ok, header = pcall(Util.decode_json, first or "")
    if not ok or type(header) ~= "table" or type(header.chat_metadata) ~= "table" then
        f:close()
        return false, "Invalid chat header"
    end
    local meta = header.chat_metadata
    meta.character_name, meta.character_path, meta.chat_name = name, card_path, title
    local body = f:read("*a")
    f:close()
    if not body then return false, "Cannot read chat" end
    local n = 1
    for line in body:gmatch("[^\r\n]+") do
        n = n + 1
        local parsed, row = pcall(Util.decode_json, line)
        if not parsed or not chat_row(row, false) then
            return false, "Invalid chat message at line " .. n
        end
    end
    local encoded, head = pcall(require("json").encode, header)
    if not encoded then return false, head end
    return write_file(dest, head .. "\n" .. body)
end

-- Replace a single message in the chat file (used for edit / swipe / regen).
function Storage.update_message(chat_path, index, msg)
    local chat = Storage.load_chat(chat_path)
    if not chat then
        return false
    end
    index = tonumber(index)
    if not index or index < 1 or index > #chat.messages then
        return false
    end
    chat.messages[index] = msg
    if chat.header and chat.header.chat_metadata then
        chat.header.chat_metadata.updated_at = os.time()
    end
    return Storage.save_chat(chat_path, chat.header, chat.messages)
end

function Storage.save_chat(path, header, messages)
    local Models = require("kt/domain/models")
    local meta = {}
    if type(header) == "table" then
        if type(header.chat_metadata) == "table" then
            meta = header.chat_metadata
        else
            meta = header
        end
    end
    if not meta.integrity then
        meta.integrity = Util.uuid()
    end
    if not meta.created_at then
        meta.created_at = os.time()
    end
    meta.updated_at = os.time()
    local items = { Models.to_st_header(meta) }
    for _, msg in ipairs(messages or {}) do
        table.insert(items, Models.to_st_message(msg))
    end
    return write_jsonl(path, items)
end

-- Create a new chat for a character
function Storage.create_chat(character_name, chat_path, chat_name, connection_id, persona_id, preset_id)
    local now = os.time()
    -- ST parity: the chat id is the chat NAME itself - the .jsonl file is
    -- named after it (like SillyTavern's "<char> - <humanized date>.jsonl").
    -- Empty names fall back to a generated id; an existing file gets a
    -- " (n)" suffix so a rename can never overwrite another chat.
    local chat_id = tostring(chat_name or ""):match("^%s*(.-)%s*$")
    if chat_id == "" then
        chat_id = "chat_" .. tostring(now) .. "_" .. tostring(math.random(1000, 9999))
    end
    local function exists(p)
        local f = io.open(p, "r")
        if f then f:close() return true end
        return false
    end
    local base_id = chat_id
    local path = Storage.chat_path(character_name, chat_id)
    local n = 2
    while exists(path) do
        chat_id = base_id .. " (" .. n .. ")"
        path = Storage.chat_path(character_name, chat_id)
        n = n + 1
    end

    local header = {
        chat_metadata = {
            integrity = Util.uuid(),
            created_at = now,
            updated_at = now,
            chat_id = chat_id,
            chat_name = chat_name,
            character_name = character_name,
            character_path = chat_path,
            connection_id = connection_id,
            persona_id = persona_id,
            preset_id = preset_id,
        },
    }

    local messages = {}
    Storage.save_chat(path, header, messages)

    return {
        id = chat_id,
        character_name = character_name,
        name = chat_name,
        connection_id = connection_id,
        persona_id = persona_id,
        preset_id = preset_id,
        path = path,
        created_at = now,
        updated_at = now,
        message_count = 0,
    }
end

local function chat_from_header(path, header)
    header = header or read_jsonl_header(path)
    if not header or not header.chat_metadata then
        return nil
    end
    local meta = header.chat_metadata
    return {
        id = meta.chat_id,
        name = meta.chat_name or (path:match("([^/]+)%.jsonl$") or "Chat"),
        path = path,
        character_name = meta.character_name,
        character_path = meta.character_path,
        connection_id = meta.connection_id,
        persona_id = meta.persona_id,
        preset_id = meta.preset_id,
        created_at = meta.created_at,
        updated_at = meta.updated_at,
    }
end

-- List all chats for a character
function Storage.list_chats(character_name)
    local dir = Storage.chat_dir(character_name)
    local chats = {}
    for f in lfs.dir(dir) do
        if f:match("%.jsonl$") then
            local path = dir .. "/" .. f
            local attr = lfs.attributes(path)
            local chat = chat_from_header(path)
            if chat then
                if not chat.character_name or chat.character_name == character_name then
                    chat.modified = attr and attr.modification or 0
                    table.insert(chats, chat)
                end
            else
                local name = f:match("^(.*)%.jsonl$")
                table.insert(chats, {
                    id = name,
                    name = name,
                    path = path,
                    character_name = character_name,
                    modified = attr and attr.modification or 0,
                })
            end
        end
    end
    -- Folders written before safe_filename kept non-ASCII names: shared by
    -- several characters, so the header decides which chats are ours.
    local legacy = data_dir() .. "/chats/" .. Util.legacy_filename(character_name)
    if legacy ~= dir and lfs.attributes(legacy, "mode") == "directory" then
        for f in lfs.dir(legacy) do
            if f:match("%.jsonl$") then
                local path = legacy .. "/" .. f
                local chat = chat_from_header(path)
                if chat and chat.character_name == character_name then
                    chat.modified = lfs.attributes(path, "modification") or 0
                    table.insert(chats, chat)
                end
            end
        end
    end
    table.sort(chats, function(a, b) return a.modified > b.modified end)
    return chats
end

function Storage.list_all_chats()
    local root = data_dir() .. "/chats"
    ensure_dir(root)
    local chats = {}
    for char_dir in lfs.dir(root) do
        if char_dir ~= "." and char_dir ~= ".." then
            local path = root .. "/" .. char_dir
            local mode = lfs.attributes(path, "mode")
            if mode == "directory" then
                for f in lfs.dir(path) do
                    if f:match("%.jsonl$") then
                        local full_path = path .. "/" .. f
                        local attr = lfs.attributes(full_path)
                        local chat = chat_from_header(full_path)
                        if chat then
                            chat.modified = attr and attr.modification or 0
                            table.insert(chats, chat)
                        end
                    end
                end
            end
        end
    end
    table.sort(chats, function(a, b) return a.modified > b.modified end)
    return chats
end

-- Change one message without decoding and re-encoding the whole chat: only the
-- header and that message are encoded, the other lines are copied as text. Still
-- an atomic whole-file write. With `replace_id` the line carrying that id is
-- rewritten, otherwise the message is appended. Returns false when the chat or
-- the line does not exist.
function Storage.write_line(chat_path, msg, replace_id)
    local f = io.open(chat_path, "rb")
    if not f then return false end
    local raw = f:read("*a")
    f:close()
    local first, rest = raw:match("^([^\n]*)\n?(.*)$")
    local json = require("json")
    local ok, header = pcall(Util.decode_json, first or "")
    if not ok or type(header) ~= "table" then return false end
    if rest ~= "" and rest:sub(-1) ~= "\n" then rest = rest .. "\n" end

    local from, to
    if replace_id then
        -- Quotes inside message text are escaped, so a plain match can only be
        -- the id field itself.
        local at = rest:find('"kt_id":"' .. replace_id .. '"', 1, true)
        if not at then return false end
        local pos = 1
        while true do
            local nl = rest:find("\n", pos, true)
            if not nl then return false end
            if nl >= at then
                from, to = pos, nl
                break
            end
            pos = nl + 1
        end
    end

    local Models = require("kt/domain/models")
    local meta = Models.from_st_header(Util.clean_json(header))
    meta.updated_at = os.time()
    local head_ok, head = pcall(json.encode, Util.clean_json(Models.to_st_header(meta)))
    local line_ok, line = pcall(json.encode, Util.clean_json(Models.to_st_message(msg)))
    if not head_ok or not line_ok then
        if Storage.on_write_error then Storage.on_write_error(chat_path, line_ok and head or line) end
        return false
    end
    if from then
        rest = rest:sub(1, from - 1) .. line .. "\n" .. rest:sub(to + 1)
    else
        rest = rest .. line .. "\n"
    end
    if not write_file(chat_path, head .. "\n" .. rest) then return false end
    _read_cache[tostring(chat_path) .. "#header"] = nil
    return true
end

-- Append a message to a chat file
function Storage.append_message(chat_path, role, content, extra, extra_name)
    local msg = {
        role = role,
        content = content,
        name = extra_name or ((role == "user") and "User" or nil),
        send_date = os.time(),
    }
    if extra then
        for k, v in pairs(extra) do msg[k] = v end
    end
    if Storage.write_line(chat_path, msg) then return true end
    if lfs.attributes(chat_path, "mode") == "file" then return false end
    local header = { chat_metadata = { integrity = Util.uuid(), updated_at = os.time() } }
    return (Storage.save_chat(chat_path, header, { msg }))
end

return Storage
