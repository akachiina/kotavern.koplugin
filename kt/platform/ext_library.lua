-- Library records are owned by the host. An extension may propose a patch,
-- but must present it to the user before calling create or update.
local Library = {}

local strings = {
    name=true, nickname=true, description=true, personality=true, scenario=true,
    first_mes=true, mes_example=true, creator_notes=true, creator=true,
    character_version=true, system_prompt=true, post_history_instructions=true,
}
local lists = { alternate_greetings=true, group_only_greetings=true, tags=true }
local maps = { extensions=true, character_book=true }
local function kind_ok(k) return k == "characters" or k == "lorebooks" end
local function filemode(path) return require("libs/libkoreader-lfs").symlinkattributes(path, "mode") end
local function leaf(id)
    return type(id) == "string" and #id > 0 and #id <= 255 and id ~= "." and id ~= ".."
        and not id:find("[/\\%c]")
end
local function folder(kind)
    if not kind_ok(kind) then return nil end
    local storage = require("kt/files/storage")
    local dir = kind == "characters" and storage.characters_dir() or storage.worlds_dir()
    return filemode(dir) == "directory" and dir or nil
end

local function resolve(kind, id)
    if not leaf(id) then return nil end
    local ext = id:lower():match("%.([^%.]+)$")
    if ext ~= "json" and (kind ~= "characters" or ext ~= "png") then return nil end
    if kind == "lorebooks" and id:sub(-5) ~= ".json" then return nil end
    local dir = folder(kind)
    local path = dir and dir .. "/" .. id
    if path and filemode(path) == "file" then return path end
end

-- Used by the native character action sheet. Never take an arbitrary
-- basename from a path outside the managed directory.
function Library.character_id(path)
    if type(path) ~= "string" then return nil end
    local id = path:match("([^/]+)$")
    return id and resolve("characters", id) == path and id or nil
end

local function bytes(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

-- A revision protects the card metadata, not the portrait. PNG import and
-- editing can be expensive on a reader: skip IDAT on read; when writing, the
-- shared PNG writer always carries over the latest image bytes.
local function load(kind, path)
    local text
    if kind == "characters" and path:lower():match("%.png$") then
        text = require("kt/files/png").extract_json(path)
    else text = bytes(path) end
    if not text then return nil, "read_failed" end
    local ok, doc = pcall(require("kt/core/util").decode_json, text)
    if not ok or type(doc) ~= "table" then return nil, "invalid_document" end
    local fields
    if kind == "characters" then
        fields = doc.data or doc
        if type(fields) ~= "table" or type(fields.name) ~= "string" or not fields.name:match("%S")
            or (doc.spec ~= "chara_card_v3" and doc.spec ~= "chara_card_v2"
                and not (type(fields.description) == "string" or type(fields.first_mes) == "string"
                    or type(fields.personality) == "string" or type(fields.mes_example) == "string")) then
            return nil, "invalid_card"
        end
    else
        if type(doc.entries) ~= "table" or require("json").util.IsArray(doc.entries) then return nil, "invalid_lorebook" end
        fields = doc
    end
    return doc, fields, require("ffi/sha2").sha256(text)
end

local function snapshot(kind, id, fields, revision)
    local name = kind == "characters" and fields.name or id:sub(1, -6)
    -- Only clean the detached public view, never the original used for a write.
    require("kt/core/util").clean_json(fields)
    if kind == "lorebooks" then fields.name = name end
    return { id=id, name=name, revision=revision, data=fields }
end

local function array(t)
    return type(t) == "table" and (require("json").util.IsArray(t) or t[1] ~= nil)
end

-- Accept JSON-shaped Lua values; reject cycles, sparse/mixed arrays and
-- numbers which cannot be represented in JSON. No caller tables are mutated.
local function valid(v, seen, depth)
    local t = type(v)
    if t == "number" then return v == v and math.abs(v) < math.huge end
    if t ~= "table" then return t == "boolean" or t == "string" end
    if depth > 64 or seen[v] then return false end
    seen[v] = true
    local arr, n = array(v), 0
    for k, x in pairs(v) do
        if arr then
            if type(k) ~= "number" or k < 1 or k ~= math.floor(k) then return false end
        elseif type(k) ~= "string" then return false end
        n = n + 1
        if not valid(x, seen, depth + 1) then return false end
    end
    seen[v] = nil
    return not arr or n == #v
end

-- Objects are sparse patches; supplying an array intentionally replaces it.
local function merge(old, v)
    if type(v) ~= "table" or array(v) then return v end
    if type(old) ~= "table" or array(old) then old = {} end
    for k, x in pairs(v) do old[k] = merge(old[k], x) end
    return old
end

local function string_array(v)
    if type(v) ~= "table" then return nil end
    local out = {}
    for k, x in pairs(v) do
        if type(k) ~= "number" or type(x) ~= "string" then return nil end
        out[k] = x
    end
    return require("json").util.InitArray(out)
end

local function apply(kind, fields, patch, current_name)
    if type(patch) ~= "table" or array(patch) or not valid(patch, {}, 0) then return nil, "invalid_patch" end
    for key, v in pairs(patch) do
        if key == "name" and (type(v) ~= "string" or not v:match("%S")) then return nil, "invalid_name" end
        if kind == "characters" then
            if strings[key] and type(v) == "string" then fields[key] = v
            elseif lists[key] then
                local arr = string_array(v)
                if not arr then return nil, "invalid_array" end
                fields[key] = arr
            elseif maps[key] and type(v) == "table" and not array(v) then
                fields[key] = merge(fields[key], v)
                if key == "character_book" and v.entries ~= nil then
                    if type(v.entries) ~= "table" or next(v.entries) and not array(v.entries) then
                        return nil, "invalid_entries"
                    end
                    for _, entry in ipairs(v.entries) do
                        if type(entry) ~= "table" or type(entry.content) ~= "string" then return nil, "invalid_entry" end
                    end
                    local entries = {}
                    for i, entry in ipairs(v.entries) do entries[i] = entry end
                    fields[key].entries = require("json").util.InitArray(entries)
                elseif key == "extensions" and v.depth_prompt ~= nil then
                    local dp = fields[key].depth_prompt
                    if type(dp) ~= "table" or type(dp.prompt) ~= "string"
                        or (dp.depth ~= nil and (type(dp.depth) ~= "number" or dp.depth < 0 or dp.depth % 1 ~= 0)) then
                        return nil, "invalid_depth_prompt"
                    end
                end
            else return nil, "unsupported_field:" .. key end
        elseif key == "name" then
            if current_name and current_name ~= v then return nil, "rename_not_supported" end
        elseif key == "entries" and type(v) == "table" and not array(v) then
            for uid, entry in pairs(v) do
                if uid == "" or type(entry) ~= "table" or array(entry)
                    or (entry.uid ~= nil and tostring(entry.uid) ~= uid) then return nil, "invalid_entry" end
                local changed = merge(fields.entries[uid], entry)
                if type(changed.content) ~= "string" then return nil, "invalid_entry" end
                for _, k in ipairs({"key", "keysecondary"}) do
                    if entry[k] ~= nil then
                        changed[k] = string_array(entry[k])
                        if not changed[k] then return nil, "invalid_entry" end
                    end
                end
                changed.uid = changed.uid or tonumber(uid) or uid
                fields.entries[uid] = changed
            end
        else return nil, "unsupported_field:" .. key end
    end
    return true
end

-- Personas are records in one native catalog (not individual card files).
-- Expose only authorable text; never expose paths or rewrite preferences.
local function personas()
    local storage = require("kt/files/storage")
    storage.ensure_data_dirs()
    local catalog, err = storage.personas_for_edit()
    if not catalog then return nil, err end
    local by_id = {}
    local null = require("json").util.null
    for _, row in ipairs(catalog.list) do
        if type(row) ~= "table" or type(row.id) ~= "string" or row.id == "" or by_id[row.id]
            or type(row.name) ~= "string"
            or (row.description ~= nil and row.description ~= null and type(row.description) ~= "string") then
            return nil, "invalid_document"
        end
        by_id[row.id] = row
    end
    return catalog, by_id
end

local function persona_record(row)
    local data = { name=row.name, description=type(row.description) == "string" and row.description or "" }
    -- Only modifications to the editable text should invalidate a review.
    -- Length-prefix the name so even embedded separators are unambiguous.
    local rev = require("ffi/sha2").sha256(#data.name .. ":" .. data.name .. data.description)
    return { id=row.id, name=row.name, revision=rev, data=data }
end

local function write_persona(id, patch, revision)
    if type(patch) ~= "table" or array(patch) then return nil, "invalid_patch" end
    if (not id or patch.name ~= nil) and (type(patch.name) ~= "string" or not patch.name:match("%S")) then
        return nil, "invalid_name"
    end
    for key, value in pairs(patch) do
        if type(key) ~= "string" or type(value) ~= "string" then return nil, "invalid_patch" end
        if key ~= "name" and key ~= "description" then return nil, "unsupported_field:" .. key end
    end
    local catalog, by_id = personas()
    if not catalog then return nil, by_id end
    local row
    if id then
        row = by_id[id]
        if not row then return nil, "not_found" end
        if persona_record(row).revision ~= revision then return nil, "conflict" end
    else
        local uuid = require("kt/core/util").uuid
        repeat id = "persona_" .. uuid() until not by_id[id]
        row = { id=id, description="" }
        catalog.list[#catalog.list + 1] = row
    end
    for key, value in pairs(patch) do row[key] = value end
    if not require("kt/files/storage").save_personas(catalog, true) then return nil, "write_failed" end
    return persona_record(row)
end

function Library.create(app)
    local api = {}
    function api.list(kind)
        if kind == "personas" then
            local catalog, err = personas()
            if not catalog then return nil, err end
            local out = {}
            for i, row in ipairs(catalog.list) do out[i] = {id=row.id, name=row.name} end
            return out
        end
        if not kind_ok(kind) then return nil, "unknown_kind" end
        local storage = require("kt/files/storage")
        storage.ensure_data_dirs()
        if not folder(kind) then return nil, "library_unavailable" end
        local out = {}
        if kind == "characters" then
            for _, path in ipairs(storage.list_character_files()) do
                local id = Library.character_id(path)
                if id then
                    local cache = app.state and app.state._card_cache
                    local meta = cache and cache[path]
                    -- Don't parse the entire collection just to open a picker.
                    out[#out+1] = {id=id, name=meta and meta.card_name or storage.character_name_from_path(path)}
                end
            end
        else
            for _, name in ipairs(storage.list_worlds()) do
                local id = name .. ".json"
                if resolve(kind, id) then out[#out+1] = {id=id, name=name} end
            end
        end
        return out
    end
    function api.read(kind, id)
        if kind == "personas" then
            local catalog, by_id = personas()
            if not catalog then return nil, by_id end
            if not by_id[id] then return nil, "not_found" end
            return persona_record(by_id[id])
        end
        if not kind_ok(kind) then return nil, "unknown_kind" end
        local path = resolve(kind, id)
        if not path then return nil, "not_found" end
        local doc, fields, revision = load(kind, path)
        if not doc then return nil, fields end
        return snapshot(kind, id, fields, revision)
    end

    -- Resolve an opaque ID afresh on the user's action. The host owns the
    -- actual editor and export picker; extensions never choose a path here.
    function api.open(kind, id, action)
        if not kind_ok(kind) and kind ~= "personas" then return nil, "unknown_kind" end
        if action == nil then action = "view" end
        if action ~= "view" and action ~= "edit" and action ~= "export" then
            return nil, "unsupported_action"
        end
        if app.state.book_active and action ~= "export" then return nil, "reader_open" end
        if type(id) ~= "string" or id == "" then return nil, "not_found" end
        if kind == "personas" then
            local catalog, by_id = personas()
            if not catalog then return nil, by_id end
            local row = by_id[id]
            if not row then return nil, "not_found" end
            if action == "export" then
                return app:export_persona(id)
            elseif action == "edit" then app:edit_persona(row) else app:show_persona_actions(row) end
        else
            local path = resolve(kind, id)
            if not path then return nil, "not_found" end
            if kind == "characters" then
                local card = require("kt/files/png").parse_character(path)
                if not card then return nil, "invalid_card" end
                local item = {path=path, display_name=card.name}
                if action == "export" then return app:export_character(item, card)
                else
                    app:visit_library_page(function()
                        if action == "edit" then app:show_character_editor(item, card)
                        else app:view_character(item, card) end
                    end)
                end
            else
                local name = id:sub(1, -6)
                local world = require("kt/files/storage").load_world(name)
                if type(world) ~= "table" or type(world.entries) ~= "table" or
                    require("json").util.IsArray(world.entries) then return nil, "invalid_lorebook" end
                if action == "export" then return app:export_lorebook(name, world)
                elseif action == "edit" then app:visit_library_page(function() app:edit_lorebook(name, world) end)
                else
                    -- Its native Library item is an action sheet, not a reader.
                    app:show_lorebook_actions({name=name}, true)
                end
            end
        end
        return true
    end

    local function save(kind, id, path, doc)
        local tmpmode = filemode(path .. ".tmp")
        if tmpmode and tmpmode ~= "file" then return nil, "write_failed" end
        local ok, written
        if kind == "characters" then
            ok, written = pcall(require("kt/files/export").write_card_document, path, doc)
        else
            ok, written = pcall(require("kt/files/storage").save_world, id:sub(1,-6), doc)
        end
        if not ok or not written then return nil, "write_failed" end
        if kind == "characters" then
            local state = app.state or {}
            if state._card_cache then state._card_cache[path] = nil end
            if state.current_character_file == path then state.current_character_data = nil end
            if app.refresh_characters then app:refresh_characters() end
        end
        return api.read(kind,id)
    end
    function api.create(kind, data)
        if kind == "personas" then return write_persona(nil, data) end
        if not kind_ok(kind) then return nil, "unknown_kind" end
        if type(data) ~= "table" or type(data.name) ~= "string" or not data.name:match("%S") then return nil, "invalid_name" end
        local storage = require("kt/files/storage")
        storage.ensure_data_dirs()
        local dir = folder(kind)
        if not dir then return nil, "library_unavailable" end
        local fields, path, doc
        if kind == "characters" then
            local empty = require("json").util.InitArray
            fields = {description="", personality="", scenario="", first_mes="", mes_example="", creator_notes="",
                system_prompt="", post_history_instructions="", alternate_greetings=empty({}), tags=empty({}),
                group_only_greetings=empty({}), extensions={}, creator="", character_version="1.0"}
            doc = {spec="chara_card_v3", spec_version="3.0", data=fields}
            local stem = require("kt/core/util").safe_filename(data.name)
            if #stem > 240 then return nil, "invalid_name" end
            path = storage.unique_path(dir, stem, "json")
        else
            if not leaf(data.name) or #data.name > 240 then return nil, "invalid_name" end
            fields = {entries={}}
            doc = fields
            path = dir .. "/" .. data.name .. ".json"
        end
        if filemode(path) then return nil, "already_exists" end
        local accepted, reason = apply(kind, fields, data)
        if not accepted then return nil, reason end
        return save(kind, path:match("([^/]+)$"), path, doc)
    end
    function api.update(kind, id, patch, expected_revision)
        if kind == "personas" then
            if type(expected_revision) ~= "string" then return nil, "revision_required" end
            if type(id) ~= "string" or id == "" then return nil, "not_found" end
            return write_persona(id, patch, expected_revision)
        end
        if not kind_ok(kind) then return nil, "unknown_kind" end
        if type(expected_revision) ~= "string" then return nil, "revision_required" end
        local path = resolve(kind, id)
        if not path then return nil, "not_found" end
        local doc, fields, revision = load(kind, path)
        if not doc then return nil, fields end
        if revision ~= expected_revision then return nil, "conflict" end
        local accepted, reason = apply(kind, fields, patch, kind == "lorebooks" and id:sub(1,-6) or nil)
        if not accepted then return nil, reason end
        return save(kind, id, path, doc)
    end
    return api
end

return Library
