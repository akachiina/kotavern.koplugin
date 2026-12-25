-- Run from a KOReader installation: KOTAVERN_ROOT=<checkout>
-- KOTAVERN_TEST_DIR=<fresh empty directory> ./luajit .../test_extension_library.lua
dofile("setupkoenv.lua")
package.path = assert(os.getenv("KOTAVERN_ROOT")) .. "/?.lua;" .. package.path
local r = assert(os.getenv("KOTAVERN_TEST_DIR"))
local fs = require("libs/libkoreader-lfs")
assert(fs.mkdir(r .. "/settings"), "Use a fresh profile")
package.loaded.datastorage = {getSettingsDir=function() return r .. "/settings" end}
G_reader_settings = {readSetting=function() return nil end}
local Lib = require("kt/platform/ext_library")
local S = require("kt/files/storage")
local U = require("kt/core/util")
local Png = require("kt/files/png")
local E = require("kt/files/export")
local json = require("json")
local app = {state={},refresh_characters=function(self) self.refreshed=true end}
local api = Lib.create(app)
local function error_is(want, result, err) assert(result == nil and err == want, tostring(err)) end
local function contents(path)
    local f=assert(io.open(path,"rb")); local s=assert(f:read("*a")); f:close(); return s
end
local function png_image(path)
    local data=contents(path)
    local pos=9
    while pos<=#data do
        local a,b,c,d=data:byte(pos,pos+3)
        local len=((a*256+b)*256+c)*256+d
        if data:sub(pos+4,pos+7) == "IDAT" then return data:sub(pos,pos+11+len) end
        pos=pos+12+len
    end
end
assert(#api.list("characters")==0)
error_is("unknown_kind",api.list("presets"))
error_is("not_found",api.read("characters","../settings.json"))
local original = assert(api.create("characters",{name="雪",description="Cold",tags={"snow"},
    extensions={depth_prompt={prompt="Continue",depth=3,role="system"}}}))
assert(original.data.name=="雪" and original.data.tags[1]=="snow" and #original.revision==64 and app.refreshed)
local id=original.id
local path=S.characters_dir().."/"..id
assert(Lib.character_id(path)==id and not Lib.character_id(r.."/"..id))
assert(Png.document(path).spec=="chara_card_v3" and json.util.IsArray(Png.document(path).data.alternate_greetings))
assert(api.create("characters",{name="雪"}).id ~= id)
original.data.description="changed in RAM"
assert(api.read("characters",id).data.description=="Cold")
local v1path = S.characters_dir().."/v1.json"
assert(U.write_file(v1path,'{"name":"One","description":"old","other":null}'))
local v1=assert(api.read("characters","v1.json"))
assert(api.update("characters",v1.id,{description="new"},v1.revision))
assert(Png.document(v1path).spec==nil and Png.document(v1path).other==json.util.null)
local v2path=S.characters_dir().."/v2.json"
assert(U.write_file(v2path,'{"future":null,"spec":"chara_card_v2","spec_version":"2.0","data":{"name":"Sam","description":"one","extensions":{"unrelated":null,"depth_prompt":{"prompt":"One","depth":4,"future":null}},"character_book":{"future":null,"entries":[]}}}'))
local v2=assert(api.read("characters","v2.json"))
local v2raw=contents(v2path)
assert(U.write_file(v2path,(v2raw:gsub('"one"','"two"'))))
error_is("conflict",api.update("characters",v2.id,{description="three"},v2.revision))
assert(Png.document(v2path).data.description=="two")
v2=api.read("characters",v2.id)
error_is("revision_required",api.update("characters",v2.id,{name="Oops"}))
local patch={nickname="Sammy",extensions={depth_prompt={prompt="New"}},character_book={name="Notes"}}
app.state._card_cache={[v2path]={}}
app.state.current_character_file=v2path; app.state.current_character_data={name="stale"}
local changed=assert(api.update("characters",v2.id,patch,v2.revision))
assert(changed.data.nickname=="Sammy" and changed.revision~=v2.revision)
assert(not app.state._card_cache[v2path] and not app.state.current_character_data)
local doc=Png.document(v2path)
assert(doc.spec=="chara_card_v2" and doc.future==json.util.null and doc.data.extensions.unrelated==json.util.null)
assert(doc.data.extensions.depth_prompt.depth==4 and doc.data.extensions.depth_prompt.future==json.util.null)
assert(doc.data.character_book.future==json.util.null and doc.data.character_book.name=="Notes")
local before=contents(v2path)
error_is("unsupported_field:raw",api.update("characters",v2.id,{raw={}},changed.revision))
error_is("invalid_depth_prompt",api.update("characters",v2.id,{extensions={depth_prompt={depth=-1}}},changed.revision))
local cycle={};cycle.self=cycle
error_is("invalid_patch",api.update("characters",v2.id,{extensions=cycle},changed.revision))
assert(contents(v2path)==before)
local png_path=S.characters_dir().."/test.png"
assert(E.character_to_png({name="PNG",description="before"},png_path))
local image=assert(png_image(png_path))
local png=assert(api.read("characters","test.png"))
assert(api.update("characters",png.id,{description="after",nickname="Alt",tags={}},png.revision))
assert(Png.document(png_path).spec=="chara_card_v3" and Png.parse_character(png_path).nickname=="Alt")
assert(png_image(png_path)==image and contents(png_path):find("chara\0",1,true))
-- Unrecognized files, symlinks and traversal are not API IDs.
assert(fs.link(v2path,S.characters_dir().."/linked.json",true))
assert(not Lib.character_id(S.characters_dir().."/linked.json"))
error_is("not_found",api.read("characters","linked.json"))
assert(fs.link(v1path,v2path..".tmp",true))
error_is("write_failed",api.update("characters",v2.id,{name="Unsafe"},changed.revision))
assert(contents(v2path)==before)
local w=assert(api.create("lorebooks",{name="Tides",entries={["7"]={uid=7,content="At sea",key={"wave"}}}}))
assert(w.name=="Tides" and w.data.entries["7"].uid==7)
error_is("already_exists",api.create("lorebooks",{name="Tides"}))
error_is("invalid_name",api.create("lorebooks",{name="../Tides"}))
local wp=S.worlds_dir().."/Tides.json"
assert(U.write_file(wp,'{"extra":null,"entries":{"7":{"uid":7,"key":["wave"],"content":"At sea","caseSensitive":null,"extensions":{"future":null}}}}'))
w=api.read("lorebooks",w.id)
assert(api.update("lorebooks",w.id,{entries={["7"]={content="Tide",disable=false},["9"]={content="New",key={}}}},w.revision))
assert(S.load_world("Tides").entries["7"].content=="Tide")
local raw=U.decode_json(contents(wp))
assert(raw.extra==json.util.null and raw.entries["7"].caseSensitive==json.util.null)
assert(raw.entries["7"].extensions.future==json.util.null and raw.entries["7"].key[1]=="wave")
assert(raw.entries["7"].disable==false and raw.entries["9"].uid==9 and json.util.IsArray(raw.entries["9"].key))
local ws=assert(api.read("lorebooks",w.id))
error_is("invalid_entry",api.update("lorebooks",w.id,{entries={["7"]={uid=999}}},ws.revision))
error_is("rename_not_supported",api.update("lorebooks",w.id,{name="Other"},ws.revision))
-- The Persona API and native Persona editor use the same collection. Create
-- does not change the active ID; a sparse update must preserve unrelated
-- catalog records, native-only settings and even unknown JSON nulls.
assert(#assert(api.list("personas"))==0)
local a=assert(api.create("personas",{name="夕",description="First person."}))
local b=assert(api.create("personas",{name="夕"}))
assert(a.id~=b.id and b.data.description=="" and #api.list("personas")==2)
assert(S.get_persona(a.id).description=="First person." and S.get_active_persona()==nil)
error_is("revision_required",api.update("personas",a.id,{name="Renamed"}))
error_is("not_found",api.update("personas",nil,{name="No new record"},a.revision))
assert(#api.list("personas")==2)
error_is("unsupported_field:avatar",api.update("personas",a.id,{avatar="x"},a.revision))
local pp=S.kotavern_root().."/personas.json"
local cats=U.decode_json(contents(pp))
cats.active=b.id
cats.unknown=json.util.null
cats.list[1].avatar="/old/location.png"
cats.list[1].lorebook="Tides"; cats.list[1].characters={"Original.png"}; cats.list[1].position="depth"
cats.list[1].custom={future=json.util.null}
assert(U.write_file(pp,json.encode(cats)))
local detached=assert(api.read("personas",a.id))
assert(not detached.data.avatar and not detached.data.characters and not detached.data.custom)
detached.data.description="Not saved"
local res=assert(api.update("personas",a.id,{name="New name"},a.revision))
assert(res.revision~=a.revision and res.data.description=="First person.")
assert(S.get_active_persona()==b.id and S.get_persona(a.id).name=="New name")
local rawcats=U.decode_json(contents(pp))
assert(rawcats.unknown==json.util.null and rawcats.list[1].custom.future==json.util.null)
assert(rawcats.list[1].characters[1]=="Original.png" and rawcats.list[1].avatar=="/old/location.png"
    and rawcats.list[1].lorebook=="Tides" and rawcats.list[1].position=="depth")
assert(rawcats.list[2].id==b.id and rawcats.list[2].name=="夕")
-- Requests reuse native operations and resolve IDs at dispatch, not labels.
local request
function app:visit_library_page(open) open() end
for _, method in ipairs({"view_character","show_character_editor","export_character",
        "edit_persona","show_persona_actions","export_persona","edit_lorebook","export_lorebook","show_lorebook_actions"}) do
    app[method]=function(_,item) request={method,item}; return true end
end
for mode, method in pairs({view="view_character",edit="show_character_editor",export="export_character"}) do
    assert(api.open("characters",id,mode) and request[1]==method and request[2].path==path)
end
assert(api.open("personas",a.id) and request[1]=="show_persona_actions" and request[2].id==a.id)
assert(api.open("personas",b.id,"edit") and request[1]=="edit_persona" and request[2].id==b.id)
assert(api.open("lorebooks",w.id,"edit") and request[1]=="edit_lorebook" and request[2]=="Tides")
assert(api.open("lorebooks",w.id,"export") and request[1]=="export_lorebook")
request=nil
assert(api.open("personas",a.id,"export") and request[1]=="export_persona" and request[2]==a.id)
request=nil
error_is("unsupported_action",api.open("characters",id,"delete"))
error_is("unknown_kind",api.open("presets","x"))
error_is("not_found",api.open("personas",false))
error_is("not_found",api.open("characters","../x.json"))
error_is("not_found",api.open("characters","linked.json","edit"))
assert(U.write_file(S.characters_dir().."/bad.json", "{}"))
error_is("invalid_card",api.open("characters","bad.json"))
assert(os.remove(S.characters_dir().."/bad.json"))
error_is("not_found",api.open("characters","bad.json"))
app.state.book_active=true
for _, pair in ipairs{{"characters",id,"export_character"},{"personas",a.id,"export_persona"},
        {"lorebooks",w.id,"export_lorebook"}} do
    request=nil
    error_is("reader_open",api.open(pair[1],pair[2]))
    error_is("reader_open",api.open(pair[1],pair[2],"edit"))
    assert(not request,"guard must precede navigation")
    assert(api.open(pair[1],pair[2],"export") and request[1]==pair[3])
    app[pair[3]]=function() return nil,"busy" end
    error_is("busy",api.open(pair[1],pair[2],"export"))
end
app.state.book_active=nil
local good=contents(pp)
error_is("conflict",api.update("personas",a.id,{description="Ignore old revision"},a.revision))
error_is("invalid_name",api.create("personas",{name=" "}))
assert(contents(pp)==good)
assert(fs.link(v1path,pp..".tmp",true))
error_is("write_failed",api.update("personas",a.id,{description="Must not persist"},res.revision))
assert(S.get_persona(a.id).description=="First person." and contents(pp)==good)
assert(os.remove(pp..".tmp"))
assert(U.write_file(pp,'{"list":"bad"}'))
error_is("invalid_document",api.create("personas",{name="Cannot clobber broken catalog"}))
assert(contents(pp)=='{"list":"bad"}')
print("extension library: list, opaque IDs, ST V1/V2/V3 and PNG, sparse revisions, refusal paths, native cache, lorebooks and Personas OK")
