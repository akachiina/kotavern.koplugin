-- Run with KOReader's LuaJIT from the directory containing setupkoenv.lua.
-- KOTAVERN_ROOT is this checkout; KOTAVERN_TEST_DIR must be a fresh empty directory.
dofile("setupkoenv.lua")
package.path = assert(os.getenv("KOTAVERN_ROOT")) .. "/?.lua;" .. package.path
local r = assert(os.getenv("KOTAVERN_TEST_DIR"))
local lfs = require("libs/libkoreader-lfs")
assert(lfs.mkdir(r .. "/settings"), "Use a fresh test directory")
package.loaded.datastorage = { getSettingsDir = function() return r .. "/settings" end }
local values = {}
G_reader_settings = {
    readSetting = function(_, k) return values[k] end,
    saveSetting = function(_, k, v) values[k] = v end,
    flush = function() end,
}
local Storage = require("kt/files/storage")
local Backup = require("kt/files/backup")
local Util = require("kt/core/util")
local function put(path, data) assert(Util.write_file(path, data)) end
local function read(path)
    local f = assert(io.open(path, "rb"))
    local s = assert(f:read("*a"))
    f:close()
    return s
end

local root = Storage.ensure_data_dirs()
local card = root .. "/characters/Val.json"
put(card, '{"name":"Val","description":"First"}')
local chat = Storage.create_chat("Val", card, "Evening")
Storage.upsert_persona({ id = "p", name = "Pat", characters = { card } })
Storage.toggle_favorite(card)
local external = r .. "/another/kotavern/characters/Val.json"
Storage.toggle_favorite(external)
assert(lfs.mkdir(r .. "/new"))
assert(Storage.migrate_data_root(r .. "/new"))
local newroot = Storage.data_dir()
local newcard = newroot .. "/characters/Val.json"
local moved = Storage.load_chat(newroot .. chat.path:sub(#root + 1))
assert(moved.header.chat_metadata.character_path == newcard)
assert(Storage.is_favorite(newcard) and Storage.is_favorite(external))
assert(Storage.get_persona("p").characters[1] == newcard)

assert(lfs.mkdir(r .. "/occupied"))
assert(lfs.mkdir(r .. "/occupied/kotavern"))
local occupied = r .. "/occupied/kotavern/settings.json"
put(newroot .. "/settings.json", '{"source":true}')
put(occupied, '{"existing":true}')
assert(not Storage.migrate_data_root(r .. "/occupied"))
assert(read(occupied) == '{"existing":true}' and Storage.data_dir() == newroot)

local header = '{"user_name":"unused","character_name":"unused","chat_metadata":{}}'
local row = '{"name":"Val","is_user":false,"mes":"Hello","extra":{"third_party":[1,2]}}'
local src = r .. "/chat.jsonl"
local dst = Storage.chat_path("Val", "Chat")
put(src, header .. "\n" .. row .. "\n")
assert(Storage.import_chat(src, dst, "Val", newcard, "Custom title"))
assert(read(src) == header .. "\n" .. row .. "\n")
assert(read(dst):match("\n(.*)") == row .. "\n")
assert(Storage.load_chat(dst).header.chat_metadata.character_path == newcard)
local broken = r .. "/invalid.jsonl"
local damaged = header .. "\n" .. row .. "\n2\n" .. row .. "\n"
put(broken, damaged)
assert(not Storage.import_chat(broken, dst, "Val", newcard, "Wrong"))
assert(#Storage.load_chat(broken).messages == 2)
assert(read(broken) == damaged and read(broken .. ".corrupt") == damaged)
put(broken, "2\n" .. row .. "\n")
assert(not Storage.load_chat(broken))
assert(Storage.load_chat(dst).header.chat_metadata.chat_name == "Custom title")

Storage.create_chat("Aria A", newcard, "A")
Storage.create_chat("Aria_A", newcard, "B")
assert(#Storage.list_chats("Aria A") == 1 and #Storage.list_chats("Aria_A") == 1)

local orphan = Storage.chat_path("Aria A", "Unknown owner")
put(orphan, "invalid header\n")
local foreign = Storage.create_chat("Aria A", "another-card.json", "Other owner")
Storage.delete_chats_for("Aria A", newcard, true)
assert(lfs.attributes(orphan, "mode") == "file" and lfs.attributes(foreign.path, "mode") == "file")
assert(#Storage.list_chats("Aria_A") == 2) -- the verified owner plus the retained damaged file

local function archive(label, declared)
    local path = r .. "/" .. label .. ".zip"
    assert(Backup.zip_write(path, {
        {name = "chat/", data = ""},
        {name = "chat/example", data = "content"},
        {name = Backup.MANIFEST_NAME, data = Backup.manifest(declared)},
    }))
    return Backup.restore_zip(path, r .. "/" .. label)
end
assert(not archive("partial", 2))
assert(archive("complete", 1))
assert(read(r .. "/complete/chat/example") == "content")
local legacy = r .. "/legacy.zip"
assert(Backup.zip_write(legacy, {
    {name = "settings.json", data = "{}"},
    {name = Backup.MANIFEST_NAME, data = Backup.manifest(1)},
    {name = Backup.MANIFEST_NAME, data = Backup.manifest(2)},
}))
assert(Backup.restore_zip(legacy, r .. "/legacy"))
assert(Backup.read_manifest(r .. "/legacy").files == 2)
local duplicate = r .. "/duplicate.zip"
assert(Backup.zip_write(duplicate, {
    {name = "settings.json", data = "{}"}, {name = "settings.json", data = "{}"},
    {name = Backup.MANIFEST_NAME, data = Backup.manifest(2)},
}))
assert(not Backup.restore_zip(duplicate, r .. "/duplicate"))
print("storage migration, identity, chat import, and backup integrity: OK")

local Export = require("kt/files/export")
local Cards = require("kt/files/card_import")
local Png = require("kt/files/png")
local World = require("kt/domain/world_info")
local json = require("json")
local copy = r .. "/v2.json"
put(copy, '{"spec":"chara_card_v2","spec_version":"2.0","future":null,"data":{"name":"Val","description":"Before","future":{"nullable":null},"extensions":{"opaque":[1,2]},"alternate_greetings":[]}}')
local char = assert(Png.parse_character(copy))
char.description = "After"
local edited = r .. "/updated.png"
assert(Export.character_to_png(char, edited))
local doc = Png.document(edited)
assert(doc.spec == "chara_card_v2" and doc.future == json.util.null)
assert(doc.data.description == "After" and doc.data.future.nullable == json.util.null)
assert(doc.data.extensions.opaque[2] == 2 and json.util.IsArray(doc.data.alternate_greetings))
local v3 = r .. "/v3.png"
assert(Export.character_to_png({name="Val", creator_notes="Original note"}, v3))
assert(Png.document(v3).spec == "chara_card_v3" and Png.document(v3).data.creator_notes == "Original note")
-- Simulate a V2-only reader by omitting the complete ccv3 chunk; other
-- chunks and CRCs remain unchanged.
local png, parts, pos = read(v3), {}, 9
while pos <= #png do
    local a,b,c,d = png:byte(pos, pos+3)
    local len = ((a*256+b)*256+c)*256+d
    local last = pos + len + 11
    if png:sub(pos+4,pos+7) ~= "tEXt" or png:sub(pos+8,pos+12) ~= "ccv3\0" then
        parts[#parts+1] = png:sub(pos,last)
    end
    pos = last+1
end
local legacy_card = r .. "/legacy-card.png"
put(legacy_card, png:sub(1,8) .. table.concat(parts))
local fallback = Png.document(legacy_card)
assert(fallback.spec == "chara_card_v2" and fallback.spec_version == "2.0")
assert(fallback.data.creator_notes:find("Original note", 1, true) and fallback.data.creator_notes:find("V3", 1, true))
assert(Cards.copy(copy, newroot .. "/characters").status == "imported")
assert(Cards.copy(copy, newroot .. "/characters").status == "duplicate")
put(r .. "/unrelated.json", '{"name":"A setting"}')
assert(Cards.copy(r .. "/unrelated.json", newroot .. "/characters").status == "failed")
local preset_path = r .. "/preset.json"
put(preset_path, '{"openai_max_tokens":444,"unknown":null,"deep":{"null":null}}')
local pre = assert(Export.read_preset_json(preset_path))
pre.max_tokens = nil
local exported = Export.preset_to_st(pre)
assert(exported.openai_max_tokens == nil and exported.unknown == json.util.null)
assert(exported.deep.null == json.util.null and pre.st_fields.deep.null == nil)
local text_preset = Export.preset_from_st({temp=0.6, rep_pen=1.12, freq_pen=0.4, top_p=0.95,
    dynatemp=false, custom_sampler="untouched"})
assert(text_preset.temperature == 0.6 and text_preset.repetition_penalty == 1.12)
text_preset.temperature = 0.7
local text_out = Export.preset_to_st(text_preset)
assert(text_out.temp == 0.7 and text_out.temperature == nil and text_out.custom_sampler == "untouched")
assert(text_out.dynatemp == false and text_out.rep_pen == 1.12 and text_out.freq_pen == 0.4)
local w = World.parse_world({entries={ ["1"]={ uid=1, keysecondary={"x"}, selective=false,
    useProbability=false, probability=5, scanDepth=6, caseSensitive=json.util.null } }})
w[1].scanDepth = nil
local out = World.to_world_file(w).entries["1"]
assert(out.selective == false and out.useProbability == false and out.scanDepth == nil)
assert(out.caseSensitive == json.util.null)
local embedded = { entries={{ id=1, keys={"A"}, name="N", content="X",
    extensions={ automation_id="hooks", unknown=7 }, future="retain" }} }
local extracted = World.to_world_file(World.from_character_book(embedded), embedded)
assert(extracted.entries["1"].extensions.unknown == 7 and extracted.entries["1"].future == "retain")
assert(extracted.entries["1"].automationId == "hooks" and extracted.originalData == embedded)
-- Imported source archives stay portable even when the host uses only the portrait.
local archive_path = r .. "/Val.charx"
assert(Backup.zip_write(archive_path, {
    {name = "card.json", data = '{"spec":"chara_card_v3","spec_version":"3.0","data":{"name":"Val","description":"Original","assets":[{"uri":"embeded://art/joy.png","type":"emotion"}]}}'},
    {name = "art/joy.png", data = "synthetic asset contents"},
}))
local from_archive = assert(require("kt/files/charx").import(archive_path, newroot .. "/characters"))
assert(Png.parse_character(from_archive).name == "Val")
assert(read(from_archive .. ".source.charx") == read(archive_path))
print("cards, source archives, preset fields and lorebooks: OK")
