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
print("storage migration, identity, chat import, and backup integrity: OK")
