-- Export helpers for KOTavern.
-- PNG character card writer ported from kotaven.koplugin/kt/files/export.lua.
-- Exported files use the SillyTavern formats so they are interchangeable:
--   character PNG → PNG with ccv3 JSON embedded in the tEXt chunk
--   character JSON → ccv3 JSON card
--   chat → the .jsonl on disk IS the SillyTavern format (raw copy)

local JSON = require("json")
local bit = require("bit")
local lfs = require("libs/libkoreader-lfs")

local Util = require("kt/core/util")

local Export = {}

-- Base64
local B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'

local function b64enc(data)
    local r = {}
    for i = 1, #data, 3 do
        local b1 = data:byte(i) or 0
        local b2 = data:byte(i + 1) or 0
        local b3 = data:byte(i + 2) or 0
        local c1 = bit.rshift(b1, 2)
        local c2 = bit.bor(bit.lshift(bit.band(b1, 3), 4), bit.rshift(b2, 4))
        local c3 = bit.bor(bit.lshift(bit.band(b2, 15), 2), bit.rshift(b3, 6))
        local c4 = bit.band(b3, 63)
        r[#r + 1] = B64:sub(c1 + 1, c1 + 1) .. B64:sub(c2 + 1, c2 + 1)
        if i + 1 <= #data then
            r[#r] = r[#r] .. B64:sub(c3 + 1, c3 + 1)
        else
            r[#r] = r[#r] .. "="
        end
        if i + 2 <= #data then
            r[#r] = r[#r] .. B64:sub(c4 + 1, c4 + 1)
        else
            r[#r] = r[#r] .. "="
        end
    end
    return table.concat(r)
end

-- CRC32
local crc32_tbl
local function crc32_init()
    crc32_tbl = {}
    for i = 0, 255 do
        local c = i
        for _ = 1, 8 do
            if bit.band(c, 1) == 1 then
                c = bit.bxor(0xEDB88320, bit.rshift(c, 1))
            else
                c = bit.rshift(c, 1)
            end
        end
        crc32_tbl[i] = c
    end
end

local function crc32_bytes(data, crc)
    if not crc32_tbl then crc32_init() end
    crc = bit.bxor(crc or 0, 0xFFFFFFFF)
    for i = 1, #data do
        crc = bit.bxor(crc32_tbl[bit.bxor(bit.band(crc, 0xFF), data:byte(i))], bit.rshift(crc, 8))
    end
    return bit.bxor(crc, 0xFFFFFFFF)
end

-- Pre-computed zlib deflate for a 1x1 transparent RGBA pixel
local ZLIB_1x1 = string.char(
    0x08, 0x1D,  -- zlib header
    0x01,        -- BFINAL=1 BTYPE=00
    0x05, 0x00, 0xFA, 0xFF,  -- LEN=5, NLEN=65530
    0x00, 0x00, 0x00, 0x00, 0x00,  -- raw data
    0x00, 0x05, 0x00, 0x01  -- adler32
)

local PNG_SIG = string.char(0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A)

local function png_chunk(ctype, data)
    local len_str = string.char(
        bit.rshift(bit.band(#data, 0xFF000000), 24),
        bit.rshift(bit.band(#data, 0x00FF0000), 16),
        bit.rshift(bit.band(#data, 0x0000FF00), 8),
        bit.band(#data, 0x000000FF)
    )
    local crc_val = crc32_bytes(ctype .. data)
    local crc_str = string.char(
        bit.rshift(bit.band(crc_val, 0xFF000000), 24),
        bit.rshift(bit.band(crc_val, 0x00FF0000), 16),
        bit.rshift(bit.band(crc_val, 0x0000FF00), 8),
        bit.band(crc_val, 0x000000FF)
    )
    return len_str .. ctype .. data .. crc_str
end

local function uint32be_str(n)
    return string.char(
        bit.rshift(bit.band(n, 0xFF000000), 24),
        bit.rshift(bit.band(n, 0x00FF0000), 16),
        bit.rshift(bit.band(n, 0x0000FF00), 8),
        bit.band(n, 0x000000FF)
    )
end

-- Build a ccv3 card object (SillyTavern "chara_card_v3" spec).
local function card_data(char)
    local function arr(v)
        return type(v) == "table" and v or {}
    end
    local function str(v)
        return type(v) == "string" and v or ""
    end
    -- strip private/runtime fields (ST unsetPrivateFields): fav + embedded chat
    local ext = {}
    if type(char.extensions) == "table" then
        for k, v in pairs(char.extensions) do
            if k ~= "fav" and k ~= "chat" then
                ext[k] = v
            end
        end
    end
    -- Fields we do not edit (V3's nickname, assets, source...) go back as read.
    local out = {}
    for k, v in pairs(type(char.raw) == "table" and char.raw or {}) do
        if k ~= "fav" and k ~= "chat" and k ~= "spec" and k ~= "spec_version" and k ~= "data" then
            out[k] = v
        end
    end
    for k, v in pairs({
        name = str(char.name),
        description = str(char.description),
        personality = str(char.personality),
        scenario = str(char.scenario),
        first_mes = str(char.first_mes),
        alternate_greetings = arr(char.alternate_greetings),
        mes_example = str(char.mes_example),
        creator_notes = str(char.creator_notes),
        system_prompt = str(char.system_prompt),
        post_history_instructions = str(char.post_history_instructions),
        creator = str(char.creator),
        tags = arr(char.tags),
        character_version = str(char.character_version) ~= "" and str(char.character_version) or "1.0",
        extensions = ext,
    }) do
        out[k] = v
    end
    -- Round-trip embedded lorebooks: dropping this destroyed the book on
    -- every card edit/save.
    if type(char.character_book) == "table" then
        out.character_book = char.character_book
    end
    return out
end

-- Keep the original envelope and all non-editable fields (including explicit
-- nulls) on edits. Only decode the uncleaned document again on export, never
-- hold a second copy of every character in the library cache.
local function build_card(char)
    local doc = char.png_path and require("kt/files/png").document(char.png_path)
    local original = type(doc) == "table"
    if not original then doc = { spec = "chara_card_v3", spec_version = "3.0", data = card_data(char) } end
    local fields = type(doc.data) == "table" and doc.data or doc
    for _, key in ipairs({ "name", "nickname", "description", "personality", "scenario", "first_mes", "mes_example",
        "creator_notes", "system_prompt", "post_history_instructions", "creator", "character_version" }) do
        if type(char[key]) == "string" and (not original or fields[key] ~= nil or char[key] ~= "") then
            fields[key] = char[key]
        end
    end
    for _, key in ipairs({ "alternate_greetings", "tags", "group_only_greetings" }) do
        local value = char[key] or fields[key]
        if (not original or fields[key] ~= nil or type(value) == "table" and #value > 0
            or key == "group_only_greetings" and doc.spec == "chara_card_v3") then
            local arr = {}
            for _, item in ipairs(type(value) == "table" and value or {}) do arr[#arr + 1] = item end
            fields[key] = JSON.util.InitArray(arr)
        end
    end
    if type(fields.extensions) == "table" then fields.extensions.fav, fields.extensions.chat = nil, nil end
    fields.fav, fields.chat = nil, nil
    return doc
end

local function card_chunks(doc)
    local encoded = b64enc(JSON.encode(doc))
    if doc.spec ~= "chara_card_v3" then return png_chunk("tEXt", "chara" .. "\0" .. encoded) end
    -- Older readers only know the V2 chara chunk. The advisory and the
    -- compatibility envelope must never alter the author’s primary V3 data.
    local v2 = { spec = "chara_card_v2", spec_version = "2.0", data = {} }
    for key, value in pairs(doc.data) do v2.data[key] = value end
    local notice = "V2 compatibility copy of a V3 card. Use a V3 reader for the complete card."
    local notes = type(v2.data.creator_notes) == "string" and v2.data.creator_notes or ""
    v2.data.creator_notes = notes == "" and notice or notes .. "\n\n" .. notice
    return png_chunk("tEXt", "chara" .. "\0" .. b64enc(JSON.encode(v2)))
        .. png_chunk("tEXt", "ccv3" .. "\0" .. encoded)
end

-- With a PNG `source_path` the export keeps that image and only swaps the card
-- chunk; without one (JSON cards) it writes a 1x1 placeholder.
Export.base64 = b64enc

function Export.character_to_png(char, filepath, source_path)
    local source = source_path and io.open(source_path, "rb")
    if source then
        local content = source:read("*a")
        source:close()
        if content:sub(1, 8) == PNG_SIG then
            if not Util.write_file(filepath, content) then
                return false, "Cannot write " .. filepath
            end
            return Export.rewrite_png_card(filepath, char)
        end
    end

    local ihdr_data = uint32be_str(1) .. uint32be_str(1) .. string.char(8, 6, 0, 0, 0)
    local png = PNG_SIG
        .. png_chunk("IHDR", ihdr_data)
        .. card_chunks(build_card(char))
        .. png_chunk("IDAT", ZLIB_1x1)
        .. png_chunk("IEND", "")

    if not Util.write_file(filepath, png) then return false, "Cannot write " .. filepath end
    return true, filepath
end

function Export.character_to_json(char, filepath)
    local card = build_card(char)
    if not Util.write_file(filepath, JSON.encode(card)) then
        return false, "Cannot write " .. filepath
    end
    return true, filepath
end

-- Rewrite a character PNG in place: keeps every chunk (image, palette, ...)
-- and only swaps the card tEXt chunk. For .json files the file is rewritten
-- as a ccv3 card.
function Export.rewrite_png_card(filepath, char)
    return Export.write_card_document(filepath, build_card(char))
end

-- Write an already validated ST envelope without normalizing unknown fields.
-- Both the native editor and sparse library updates use the same PNG writer.
function Export.write_card_document(filepath, doc)
    local ext = (filepath:lower():match("%.([^%.]+)$") or "")
    if ext == "json" then
        return Util.write_file(filepath, JSON.encode(doc))
    end

    local f = io.open(filepath, "rb")
    if not f then return false, "Cannot open " .. filepath end
    local content = f:read("*a")
    f:close()
    if content:sub(1, 8) ~= PNG_SIG then
        return false, "Not a valid PNG file"
    end

    local chunks = card_chunks(doc)

    -- Walk chunks, replace any card tEXt, inject ours before the first IDAT.
    local pos = 9
    local out = { PNG_SIG }
    local injected = false
    while pos <= #content do
        if pos + 11 > #content then return false, "Incomplete PNG chunk" end
        local len = 0
        for i = 0, 3 do
            len = len * 256 + content:byte(pos + i)
        end
        if pos + 11 + len > #content then return false, "Incomplete PNG chunk" end
        local ctype = content:sub(pos + 4, pos + 7)
        local chunk = content:sub(pos, pos + 8 + len + 4 - 1)
        if ctype == "tEXt" then
            local payload = content:sub(pos + 8, pos + 8 + len - 1)
            local keyword = payload:match("^([^%z]+)%z")
            if keyword and (keyword:lower() == "ccv3" or keyword:lower() == "chara") then
                -- drop old card chunk, replaced by ours below
                chunk = nil
            end
        elseif ctype == "IDAT" and not injected then
            out[#out + 1] = chunks
            injected = true
        end
        if chunk then
            out[#out + 1] = chunk
        end
        pos = pos + 12 + len
    end
    if not injected then
        return false, "No image data (IDAT) found in PNG"
    end

    if not Util.write_file(filepath, table.concat(out)) then return false, "Cannot write " .. filepath end
    return true, filepath
end

-- Raw file copy (chats are already in SillyTavern format on disk).
function Export.copy_file(src, dst)
    local f = io.open(src, "rb")
    if not f then return false, "Cannot open " .. src end
    local tmp = dst .. ".tmp"
    local out, err = io.open(tmp, "wb")
    if not out then f:close(); return false, err end
    while true do
        local chunk, read_err = f:read(65536)
        if not chunk then err = read_err; break end
        local written
        written, err = out:write(chunk)
        if not written then break end
    end
    f:close()
    local closed, close_err = out:close()
    if err or not closed then os.remove(tmp); return false, err or close_err end
    local moved, move_err = os.rename(tmp, dst)
    if not moved then os.remove(tmp); return false, move_err end
    return true, dst
end


-- SillyTavern's Persona backups use an avatar key, not a character card.
-- Re-read the lossless catalog: cached display records omit explicit nulls.
function Export.saved_persona(id)
    if type(id) ~= "string" or id == "" then return nil, "not_found" end
    local catalog, err = require("kt/files/storage").personas_for_edit()
    if not catalog then return nil, err end
    local row
    for _, item in ipairs(catalog.list) do
        if type(item) == "table" and item.id == id then
            if row or type(item.name) ~= "string" or not item.name:match("%S") then
                return nil, "invalid_document"
            end
            row = item
        end
    end
    if not row then return nil, "not_found" end
    return row, catalog.active == id
end

local function basename(path)
    return path:match("([^/\\]+)$")
end

local function avatar_data(path)
    local dir = require("kt/files/storage").personas_images_dir()
    local name = basename(path)
    if not name or name:find("%c") or name == "." or name == ".." or path ~= dir .. "/" .. name
        or lfs.symlinkattributes(dir, "mode") ~= "directory"
        or lfs.symlinkattributes(path, "mode") ~= "file" then return nil end
    local limit = 20 * 1024 * 1024
    local f = io.open(path, "rb")
    if not f then return nil end
    local size = f:seek("end")
    if not size or size > limit or not f:seek("set") then f:close(); return nil end
    local parts, count, mime = {}, 0
    -- Aligned chunks bound the working set of the shared Base64 encoder.
    while true do
        local chunk, err = f:read(48 * 1024)
        if err then f:close(); return nil end
        if not chunk then break end
        if count == 0 then
            if chunk:sub(1, 8) == PNG_SIG then mime = "image/png"
            elseif chunk:sub(1, 3) == "\255\216\255" then mime = "image/jpeg"
            elseif chunk:sub(1, 4) == "RIFF" and chunk:sub(9, 12) == "WEBP" then mime = "image/webp" end
            if not mime then f:close(); return nil end
        end
        count = count + #chunk
        if count > size then f:close(); return nil end
        parts[#parts+1] = b64enc(chunk)
    end
    f:close()
    if not mime or count ~= size then return nil end
    return "data:" .. mime .. ";base64," .. table.concat(parts), name
end

-- Writes exactly one Persona. The native chooser owns the path and explicit
-- replacement consent. Never export unrelated records or activate an ST default.
function Export.persona_to_json(id, path, replace)
    local function writable()
        local mode, _, errno = lfs.symlinkattributes(path, "mode")
        return (not mode and errno == 2 or mode == "file" and replace == true)
            and not lfs.symlinkattributes(path .. ".tmp", "mode")
    end
    if not writable() then return false, "destination" end
    local row, is_default = Export.saved_persona(id)
    if not row then return false, is_default end
    local record = {}
    for k,v in pairs(row) do record[k] = v end
    local native = { persona = record, is_default = is_default }
    if row.avatar ~= nil and row.avatar ~= JSON.util.null and row.avatar ~= "" then
        if type(row.avatar) ~= "string" then return false, "avatar" end
        local uri, name = avatar_data(row.avatar)
        if not uri then return false, "avatar" end
        native.avatar_data, record.avatar = uri, name
    end
    local connections = JSON.util.InitArray({})
    if type(row.characters) == "table" and JSON.util.IsArray(row.characters) then
        record.characters = JSON.util.InitArray({})
        for i, path_or_value in ipairs(row.characters) do
            local value = path_or_value
            if type(value) == "string" then
                value = basename(value)
                if not value then return false, "invalid_document" end
                connections[#connections+1] = {type="character", id=value}
            end
            record.characters[i] = value
        end
    end
    local key = "kt-" .. require("ffi/sha2").sha256(id) .. ".png"
    local descriptor = {
        description = type(row.description) == "string" and row.description or "",
        title = type(row.title) == "string" and row.title or "",
        position = ({depth=4, none=9})[row.position] or 0,
        depth = tonumber(row.depth) or 2,
        role = ({user=1, assistant=2})[row.role] or 0,
        lorebook = type(row.lorebook) == "string" and row.lorebook or "",
        connections = connections, kotavern = native,
    }
    local ok, data = pcall(JSON.encode, {personas={[key]=row.name}, persona_descriptions={[key]=descriptor}})
    if not ok then return false, "encode" end
    if not writable() or not Util.write_file(path, data) then return false, "destination" end
    return true, path
end

-- === Presets (SillyTavern flat format) ===
-- ST stores presets as a flat JSON object (file name = preset name + ".json")
-- mapping the fields in settingsToUpdate (openai.js). Round-trip therefore
-- keeps every known ST team member, and unknown keys are preserved.

-- Map our internal fields to the ST flat preset keys.
local ST_PRESET_KEYS = {
    temperature = "temperature",
    top_p = "top_p",
    top_k = "top_k",
    top_a = "top_a",
    min_p = "min_p",
    repetition_penalty = "repetition_penalty",
    frequency_penalty = "frequency_penalty",
    presence_penalty = "presence_penalty",
    seed = "seed",
    n = "n",
    max_tokens = "openai_max_tokens",
    openai_max_context = "openai_max_context",
    -- Not "openai_model": every ST preset carries one, and applying it would
    -- override the connection's model. It stays in st_fields.
    model_id = "kotavern_model_id",
    continue_postfix = "continue_postfix",
    continue_nudge_prompt = "continue_nudge_prompt",
    impersonation_prompt = "impersonation_prompt",
    reasoning_effort = "reasoning_effort",
    verbosity = "verbosity",
    stop = "stop",
    -- Prompt Manager structures (v0.6.7): exported so a preset edited here
    -- lands in ST with its utility prompts and saved order intact. key+role+
    -- injection_position/depth+marker+forbid_overrides ride inside entries.
    prompts = "prompts",
    prompt_order = "prompt_order",
}

-- Text Completion presets use different names for the shared samplers.
-- Preserve provider-only settings for export, without pretending to execute
-- samplers the installed backend does not support.
local TEXT_PRESET_KEYS = { temperature = "temp", repetition_penalty = "rep_pen",
    frequency_penalty = "freq_pen", presence_penalty = "presence_pen", top_p = "top_p",
    top_k = "top_k", top_a = "top_a", min_p = "min_p", seed = "seed" }
local function text_sampler_format(data)
    return data.chat_completion_source == nil and data.temperature == nil
        and type(data.temp) == "number" and (type(data.rep_pen) == "number" or data.dynatemp ~= nil)
end
local mapped_openai, mapped_text = { stream_openai = true }, {}
for _, key in pairs(ST_PRESET_KEYS) do mapped_openai[key] = true end
for _, key in pairs(TEXT_PRESET_KEYS) do mapped_text[key] = true end

-- Convert a KOTavern preset (as persisted in Storage.list_presets()) into the
-- flat ST preset object. Known fields map to ST names; unknown ST fields are
-- preserved from preset.st_fields (round-trip).
function Export.preset_to_st(preset)
    local st = {}
    local text = preset.st_source == "text_completion"
    local mapped_st_keys = text and mapped_text or mapped_openai
    for our_key, st_key in pairs(text and TEXT_PRESET_KEYS or ST_PRESET_KEYS) do
        if preset[our_key] ~= nil then
            st[st_key] = preset[our_key]
        end
    end
    if not text and preset.streaming ~= nil then
        st.stream_openai = not not preset.streaming
    end
    if type(preset.st_fields) == "table" then
        for k, v in pairs(preset.st_fields) do
            if st[k] == nil and not mapped_st_keys[k] then
                st[k] = v
            end
        end
    end
    -- Explicit null is real data in extension-defined preset fields. Restore
    -- it only on the serialized copy, not on the runtime preset.
    if type(preset.st_nulls) == "table" then
        st = require("util").tableDeepCopy(st)
        for _, path in ipairs(preset.st_nulls) do
            local parent = st
            for i = 1, #path - 1 do
                parent = parent[path[i]]
                if type(parent) ~= "table" then break end
            end
            if type(parent) == "table" and parent[path[#path]] == nil then
                parent[path[#path]] = JSON.util.null
            end
        end
    end
    if not text and preset.model_id then st.openai_model = preset.model_id end
    return st
end

-- Remember which effort/verbosity came from an imported file: ST presets carry
-- them by default, so the client only applies them to reasoning models until the
-- user picks a value here (see Client:build_payload).
local function mark_imported(preset)
    preset.imported_effort = preset.reasoning_effort
    preset.imported_verbosity = preset.verbosity
end

-- Presets stored before these fields were mapped still hold them in st_fields.
function Export.promote_st_fields(preset)
    local st = type(preset) == "table" and preset.st_fields
    if type(st) ~= "table" then return preset end
    if not preset.st_source and text_sampler_format(st) then
        preset.st_source = "text_completion"
        for field, external in pairs(TEXT_PRESET_KEYS) do
            if preset[field] == nil then preset[field] = st[external] end
            st[external] = nil
        end
    end
    local promoted
    for _i, key in ipairs({ "continue_nudge_prompt", "impersonation_prompt",
        "reasoning_effort", "verbosity", "stop" }) do
        if st[key] ~= nil and preset[key] == nil then
            preset[key] = st[key]
            st[key] = nil
            promoted = true
        end
    end
    if promoted then mark_imported(preset) end
    return preset
end

-- Convert a flat ST preset object into a KOTavern preset (id/name left to the
-- caller). Fields ST doesn't name get kept in .st_fields for lossless re-export.
function Export.preset_from_st(data)
    data = data or {}
    if type(data) ~= "table" then return {} end
    local text = text_sampler_format(data)
    local mapped_st_keys = text and mapped_text or mapped_openai
    local preset = text and { st_source = "text_completion" } or {}
    for our_key, st_key in pairs(text and TEXT_PRESET_KEYS or ST_PRESET_KEYS) do
        if data[st_key] ~= nil then
            preset[our_key] = data[st_key]
        end
    end
    if type(data.stream_openai) == "boolean" then
        preset.streaming = data.stream_openai
    end
    local st_fields = {}
    for k, v in pairs(data) do
        if not mapped_st_keys[k] then
            st_fields[k] = v
        end
    end
    preset.st_fields = st_fields
    mark_imported(preset)
    return preset
end

-- Write a KOTavern preset as an ST flat JSON preset (name = filename).
function Export.preset_to_json(preset, filepath)
    local st = Export.preset_to_st(preset)
    if not Util.write_file(filepath, JSON.encode(st)) then
        return false, "Cannot write " .. filepath
    end
    return true, filepath
end

-- Read an ST flat JSON preset file.
function Export.read_preset_json(filepath)
    local f = io.open(filepath, "rb")
    if not f then return nil, "Cannot open " .. filepath end
    local content = f:read("*a")
    f:close()
    local ok, data = pcall(Util.decode_json, content)
    if not ok or type(data) ~= "table" then
        return nil, "Invalid preset JSON file"
    end
    -- LuaJSON null sentinels would poison st_fields and break later encodes.
    local mapped_st_keys = text_sampler_format(data) and mapped_text or mapped_openai
    local nulls, path = {}, {}
    local function collect(value)
        for k, v in pairs(value) do
            path[#path + 1] = k
            if v == JSON.util.null then
                local copy = {}
                for i, part in ipairs(path) do copy[i] = part end
                nulls[#nulls + 1] = copy
            elseif type(v) == "table" then collect(v) end
            path[#path] = nil
        end
    end
    for k, v in pairs(data) do
        if not mapped_st_keys[k] then
            if v == JSON.util.null then nulls[#nulls + 1] = {k}
            elseif type(v) == "table" then path[1] = k; collect(v); path[1] = nil end
        end
    end
    local preset = Export.preset_from_st(Util.clean_json(data))
    if #nulls > 0 then preset.st_nulls = nulls end
    return preset
end

return Export
