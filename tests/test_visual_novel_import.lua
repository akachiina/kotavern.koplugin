-- Run on KOReader desktop with a disposable profile and an initialized app.
-- The normal native picker callback receives synthetic files from this test.
local q = ...
local app = assert(q.app)
local X = require("kt/platform/extensions")
local fs = require("libs/libkoreader-lfs")
X.set_enabled(app.state.settings, "visual_novel", true)
app:load_extensions()
local api = assert(X.loaded_entry("visual_novel")).api
local Packs = assert(api.load("packs"))
local tmp = os.tmpname(); os.remove(tmp); assert(fs.mkdir(tmp))
local function write(path, body)
    local f=assert(io.open(path,"wb"));assert(f:write(body));assert(f:close())
end
local function read(path)
    local f=assert(io.open(path,"rb"));local data=f:read("*a");f:close();return data
end
local function archive(name,files)
    assert(os.execute("cd '"..tmp.."' && zip -q "..name..".zip "..files)==0)
    return tmp.."/"..name..".zip"
end
local function choose(source,spec)
    local original=app.choose_file_path
    app.choose_file_path=function(_,cb) cb(source) end
    local entry,reason
    spec.on_done=function(e,r)entry,reason=e,r end
    local ok,err=pcall(Packs.import,api,spec)
    app.choose_file_path=original
    assert(ok,err)
    return entry,reason
end
-- Opaque black synthetic 1x1 PNG.
local sample=("89504e470d0a1a0a0000000d4948445200000001000000010802000000907753de0000000c49444154789c63606060000000040001f61738550000000049454e44ae426082"):gsub("..",function(v)return string.char(tonumber(v,16))end)
write(tmp.."/joy.png",sample)
write(tmp.."/notes.txt","Credits")
local unsupported=archive("empty","notes.txt")
local name=tmp:match("([^/]+)$")
local slot="sprites/"..name
assert(not choose(unsupported,{directory=slot,archive=true}))
assert(not api.resources.path(slot.."/notes.txt","data"))
assert(fs.mkdir(tmp.."/costume"))
write(tmp.."/costume/joy.png",sample)
assert(not choose(archive("ambiguous","joy.png costume/joy.png"),{directory=slot,archive=true}))
local entry=assert(choose(archive("valid","costume/joy.png notes.txt"),{directory=slot,archive=true}))
assert(Packs.inspect(api,entry.id).valid==1,"valid retry after rejected ZIP")
local id=slot.."/costume/joy.png"
local file=assert(api.resources.path(id,"data"))
write(tmp.."/invalid.png","not an image")
assert(not choose(tmp.."/invalid.png",{id=id,overwrite=true}))
assert(read(file)==sample,"invalid replacement retains old image")
write(tmp.."/header.png",sample:sub(1,24))
assert(not choose(tmp.."/header.png",{id=id,overwrite=true}))
assert(read(file)==sample,"undecodable header does not replace working image")
assert(choose(tmp.."/joy.png",{id=id,overwrite=true}),"valid replacement")
local old_picker=app.choose_file_path
app.choose_file_path=function(_,cb)cb(tmp.."/invalid.png")end
local problem
assert(api.resources.import{id=id,overwrite=true,validate=function()error("test")end,
    on_done=function(_,err)problem=err end})
app.choose_file_path=old_picker
assert(problem=="resource_rejected" and read(file)==sample,"validator exceptions leave installed file intact")
print("VISUAL_NOVEL_IMPORT_OK")
