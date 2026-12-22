-- Run with KOReader's LuaJIT, setupkoenv.lua, and KOTavern on package.path.
-- Real filesystem/archive reader; no GitHub requests or user settings.
local lfs=require("libs/libkoreader-lfs")
local root=os.tmpname()
os.remove(root)
assert(lfs.mkdir(root))
assert(lfs.mkdir(root.."/bundled"))
package.loaded["kt/core/constants"]={PLUGIN_DIR=root.."/bundled",VERSION="1.0.1"}
local fail_save=false
package.loaded["kt/files/storage"]={
    kotavern_root=function()return root end,
    save_settings=function()return not fail_save end,
}
package.loaded["kt/platform/events"]={}
package.loaded["kt/platform/ext_tasks"]={}
package.loaded["kt/platform/ext_api"]={}
local request
package.loaded["kt/platform/bgcurl"]={get=function(url,options)
    request={url=url,options=options}
    return {abort=function() request=nil end}
end}
local E=require("kt/platform/extensions")
local U=require("kt/platform/ext_updates")
local json=require("json")
local settings={extension_settings={legacy={note="preserve"}}}
local n=0
local function check(v,label) assert(v,label);n=n+1 end
local function write(path,body) local f=assert(io.open(path,"wb")); assert(f:write(body));f:close() end
local function read(path) local f=assert(io.open(path,"rb"));local s=f:read("*a");f:close();return s end
local source=root.."/candidate"
assert(lfs.mkdir(source))
local function package_manifest(data,code)
    write(source.."/manifest.json",json.encode(data))
    write(source.."/init.lua",code or "return {}")
end
local function pack()
    local path=root.."/candidate.zip"
    os.remove(path)
    assert(os.execute("cd '"..source.."' && zip -q '"..path.."' manifest.json init.lua README.md")==0)
    return path
end
local function respond(body,code)
    local path=root.."/response"
    write(path,body)
    request.options.on_done(path,code or 200)
    os.remove(path)
end
local function received(result,err) _G.test_result,_G.test_error=result,err end
local function result() return _G.test_result,_G.test_error end
write(source.."/README.md","A local README")
package_manifest({api=3,name="Old extension",version="1.0.0",repo="owner/example"})
local info=assert(E.parse_manifest(source))
check(info.readme=="README.md" and info.repo=="owner/example","legacy metadata and README")
check(E.install_dir(source,settings,"legacy")=="legacy","legacy installation")
E.set_enabled(settings,"legacy",true)
local entry=E.find("legacy",settings)
check(entry.id=="legacy" and entry.enabled and not entry.manifest_id,"legacy installed folder identity")
check(not E.install_dir(source,settings,"legacy"),"reject duplicate installation")
assert(os.rename(entry.dir,root.."/extensions/.old-legacy"))
check(E.find("legacy",settings).version=="1.0.0","interrupted replacement recovers backup")
package_manifest({api={min=2,max=4},id="legacy",name="Modern extension",version="1.1.0",repository="https://github.com/owner/example",readme="../outside",icon="/outside"})
local info2=assert(E.parse_manifest(source))
check(info2.api_min==2 and info2.api_max==4 and not info2.readme and not info2.icon,"range and resource confinement")
check(not U.normalize_repo("owner/../bad") and U.normalize_repo("https://github.com/owner/example/")=="owner/example","repository syntax")
check(U.version_gt("1.10.0","1.2.9") and not U.version_gt("1.2.0-alpha","1.1.0"),"stable version comparison")
local handle=assert(U.check(entry,settings,received))
check(request.url=="https://api.github.com/repos/owner/example/releases?per_page=100","release lookup")
handle.abort()
check(not request,"check cancellation")
U.check(entry,settings,received)
respond(json.encode({{tag_name="v1.2.0",draft=true},{tag_name="v1.1.0"},{tag_name="v1.3.0",prerelease=true}}))
local candidate=assert(result())
check(candidate.version=="1.1.0" and candidate.available,"select stable version")
check(candidate.download_url:find("refs/tags/v1.1.0",1,true),"release source archive")
local before=0
U.install(entry,settings,candidate,received,function()before=before+1;return true end)
request.options.on_done(pack(),200)
check(result()=="legacy" and before==1,"update exact legacy folder")
entry=E.find("legacy",settings)
check(entry.enabled and entry.version=="1.1.0" and settings.extension_settings.legacy.note=="preserve","settings/enabled preserved")
U.check(entry,settings,received)
respond(json.encode({{tag_name="v1.1.0"}}))
check(not result().available,"no duplicate update")
U.check(entry,settings,received,{repo="fork/example",channel="commits"})
local sha=string.rep("a",40)
respond(json.encode({{sha=sha}}))
candidate=assert(result())
check(candidate.commit==sha and candidate.available and candidate.download_url:find(sha,1,true),"immutable commit archive")
package_manifest({api=3,id="not-legacy",version="1.2.0"})
U.install(entry,settings,candidate,received,function() before=before+1 end)
request.options.on_done(pack(),200)
check(not result() and before==1 and U.source(entry,settings).repo=="owner/example","wrong identity rejected before unload")
package_manifest({api=4,id="legacy",version="1.2.0"})
U.install(entry,settings,candidate,received)
request.options.on_done(pack(),200)
check(not result() and E.find("legacy",settings).version=="1.1.0","incompatible archive left old copy")
package_manifest({api=3,id="legacy",version="1.2.0",repository="owner/example"})
U.install(entry,settings,candidate,received,function()return false end)
request.options.on_done(pack(),200)
check(not result() and E.find("legacy",settings).version=="1.1.0","cancel before replacement")
local rename=os.rename
os.rename=function(from,to)
    if from==root.."/extensions/.new-legacy" then return nil,"simulated failure" end
    return rename(from,to)
end
U.install(entry,settings,candidate,received)
request.options.on_done(pack(),200)
os.rename=rename
check(not result() and E.find("legacy",settings).version=="1.1.0","failed rename rolls back old extension")
U.install(entry,settings,candidate,received,nil,function(id,manifest)
    assert(E.find(id,settings).version==manifest.version)
    return false,"simulated load error"
end)
request.options.on_done(pack(),200)
check(not result() and E.find("legacy",settings).version=="1.1.0","failed activation rolls back old extension")
fail_save=true
U.install(entry,settings,candidate,received)
request.options.on_done(pack(),200)
check(not result() and E.find("legacy",settings).version=="1.1.0","failed persistence rolls back files")
fail_save=false
U.install(entry,settings,candidate,received)
request.options.on_done(pack(),200)
check(result()=="legacy" and E.find("legacy",settings).version=="1.2.0","verified source switch")
entry=E.find("legacy",settings)
check(U.source(entry,settings).repo=="fork/example" and entry.repo=="owner/example","source override separate from manifest")
U.check(entry,settings,received)
respond(json.encode({{sha=sha}}))
check(not result().available,"installed immutable revision remembered")
U.check(entry,settings,received)
request.options.on_done(nil,429,"HTTP 429")
local _,problem=result()
check(problem:find("rate limited",1,true),"rate limit diagnostic")
U.check(entry,settings,received)
respond('{"message":"unexpected"}')
check(not result(),"invalid response fails closed")
check(U.set_channel(entry,settings,"stable") and U.source(entry,settings).channel=="stable","channel preference")
local symlink_archive=root.."/bad.zip"
assert(os.execute("ln -s /etc/passwd '"..source.."/jump' && cd '"..source.."' && zip -qy '"..symlink_archive.."' manifest.json init.lua jump")==0)
check(not E.install_zip(symlink_archive,settings,"bad"),"archive symlink rejected")
check(E.remove("legacy",settings) and not settings.extensions.sources.legacy and not settings.extensions.installed_builds.legacy,"remove update metadata")
-- An older manually placed extension can have a declared id different from
-- its folder. Updates preserve the real folder and namespace.
assert(lfs.mkdir(root.."/extensions/mismatched"))
write(root.."/extensions/mismatched/init.lua","return {}")
write(root.."/extensions/mismatched/manifest.json",json.encode({api=3,id="canonical",version="1.0.0",repo="owner/example"}))
local mismatch=E.find("mismatched",settings)
package_manifest({api_version=3,id="canonical",version="1.1.0",repo="owner/example"})
U.check(mismatch,settings,received)
respond(json.encode({{tag_name="v1.1.0"}}))
U.install(mismatch,settings,assert(result()),received)
request.options.on_done(pack(),200)
check(result()=="mismatched" and not E.find("canonical",settings),"declared id never renames legacy folder")
check(E.find("mismatched",settings).manifest_id=="canonical","declared id retained separately")
E.remove_tree(root)
print("EXTENSION DISTRIBUTION PASS "..n)
