-- Run from KOReader with KOTAVERN_ROOT and a fresh KOTAVERN_TEST_DIR.
dofile("setupkoenv.lua")
package.path = assert(os.getenv("KOTAVERN_ROOT")) .. "/?.lua;" .. package.path
local dir = assert(os.getenv("KOTAVERN_TEST_DIR"))
local fs = require("libs/libkoreader-lfs")
assert(fs.mkdir(dir .. "/settings"), "Use a fresh profile")
package.loaded.datastorage = {getSettingsDir=function() return dir .. "/settings" end}
G_reader_settings = {readSetting=function() return nil end}
local storage = require("kt/files/storage")
local export = require("kt/files/export")
local util = require("kt/core/util")
local json = require("json")
local function bytes(path)
    local f = assert(io.open(path, "rb"))
    local data = assert(f:read("*a"))
    f:close()
    return data
end
storage.ensure_data_dirs()
local img_dir = storage.personas_images_dir()
local avatar = img_dir .. "/portrait.png"
assert(export.character_to_png({name="Synthetic"}, avatar))
local catalog = {active="one", list=json.util.InitArray({
    {id="one", name="Aster", title="Archive keeper", description="First paragraph.\n\nSecond.",
     avatar=avatar, position="depth", role="assistant", depth=3, lorebook="Map",
     characters=json.util.InitArray({storage.characters_dir().."/Travel.png"}),
     extra={unknown=json.util.null, empty=json.util.InitArray({})}},
    {id="two", name="Aster", description="Never export a second Persona by name."},
})}
assert(storage.save_personas(catalog, true))
local store_path = storage.kotavern_root() .. "/personas.json"
local original = bytes(store_path)
local dest = dir .. "/aster.persona.json"
assert(export.persona_to_json("one", dest))
local text = bytes(dest)
assert(not text:find(dir,1,true) and not text:find("Never export",1,true))
local doc = json.decode(text)
local key = next(doc.personas)
local d = doc.persona_descriptions[key]
assert(key:match("^kt%-%x+%.png$") and doc.personas[key]=="Aster" and not next(doc.personas,key))
assert(not doc.default_persona and d.title=="Archive keeper" and d.description==catalog.list[1].description)
assert(d.position==4 and d.depth==3 and d.role==2 and d.lorebook=="Map")
assert(d.connections[1].type=="character" and d.connections[1].id=="Travel.png")
assert(d.kotavern.is_default==true and d.kotavern.persona.id=="one" and d.kotavern.persona.avatar=="portrait.png")
assert(d.kotavern.persona.characters[1]=="Travel.png" and d.kotavern.persona.extra.unknown==json.util.null)
assert(json.util.IsArray(d.kotavern.persona.extra.empty) and #d.kotavern.persona.extra.empty==0)
assert(d.kotavern.avatar_data=="data:image/png;base64,"..export.base64(bytes(avatar)))
assert(bytes(store_path)==original)
assert(not export.persona_to_json("missing",dir.."/missing"))
assert(not export.persona_to_json("one",dir.."/unknown-dir/export.json"))
assert(not export.persona_to_json("one",dir,true))
assert(not export.persona_to_json("one",dest) and bytes(dest)==text)
catalog.list[1].description="Latest saved text"
assert(storage.save_personas(catalog,true))
assert(export.persona_to_json("one",dest,true))
assert(json.decode(bytes(dest)).persona_descriptions[key].description=="Latest saved text")
local second=dir.."/second.json"
assert(export.persona_to_json("two",second))
local other=json.decode(bytes(second))
local second_key=next(other.personas)
assert(second_key~=key and not other.persona_descriptions[second_key].kotavern.is_default)
local function rejected_avatar(path)
    catalog.list[1].avatar=path
    assert(storage.save_personas(catalog,true))
    local previous=bytes(dest)
    assert(not export.persona_to_json("one",dest,true) and bytes(dest)==previous)
end
rejected_avatar(second)
rejected_avatar(avatar.."\0suffix")
assert(fs.link(avatar,img_dir.."/linked.png",true)); rejected_avatar(img_dir.."/linked.png")
assert(util.write_file(img_dir.."/bogus.png","not an image")); rejected_avatar(img_dir.."/bogus.png")
local large=assert(io.open(img_dir.."/large.png","wb"));assert(large:seek("set",20*1024*1024));assert(large:write("x"));large:close()
rejected_avatar(img_dir.."/large.png")
catalog.list[1].avatar=avatar
assert(storage.save_personas(catalog,true))
local link=dir.."/link.json"
assert(fs.link(dest,link,true));assert(not export.persona_to_json("one",link,true))
local temp=dir.."/symlink.json.tmp"
assert(fs.link(dest,temp,true));assert(not export.persona_to_json("one",dir.."/symlink.json"))
-- A destination created during encoding has not been approved for replacement.
local late=dir.."/late.json"
local encode=json.encode
json.encode=function(value, ...)
    if value.personas then assert(util.write_file(late,"keep this")) end
    return encode(value,...)
end
assert(not export.persona_to_json("one",late));json.encode=encode
assert(bytes(late)=="keep this")
print("Native Persona export: ST format, saved metadata, assets, replacement boundaries and integrity passed")
