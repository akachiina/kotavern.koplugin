-- Run with KOReader's LuaJIT, setupkoenv.lua, and KOTavern on package.path.
-- Real filesystem/archive reader; no live update requests or user settings.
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
local feed="https://example.org/update.json"
local other="https://fork.example.org/update.json"
local download="https://packages.example.org/extension-1.1.0.zip"
local function publish(id,ver,hash,url)
    respond(json.encode({id=id,version=ver,download=url or download,sha256=hash}))
end
local function manifest(id,ver,url,api)
    package_manifest({api=api or 3,id=id,version=ver,name="Example",repository="owner/example",
        update=url and {url=url} or nil})
end
write(source.."/README.md","A local README")
package_manifest({api=3,name="Old extension",version="1.0.0",repo="owner/example",update={channel="commits"}})
local info=assert(E.parse_manifest(source))
check(info.readme=="README.md" and info.repo=="owner/example" and not info.update_url,"legacy metadata, README, no inferred updater")
check(E.install_dir(source,settings,"legacy")=="legacy","legacy installation")
E.set_enabled(settings,"legacy",true)
local entry=E.find("legacy",settings)
settings.extensions.sources={legacy={repo="owner/example",channel="commits"}}
check(entry.id=="legacy" and entry.enabled and not entry.manifest_id,"legacy installed folder")
check(not U.source(entry,settings),"legacy source preference ignored")
request=nil
U.check(entry,settings,received)
check(not result() and not request,"no fetch without explicit feed")
check(not E.install_dir(source,settings,"legacy"),"reject duplicate installation")
assert(os.rename(entry.dir,root.."/extensions/.old-legacy"))
check(E.find("legacy",settings).version=="1.0.0","interrupted replacement recovers backup")
package_manifest({api={min=2,max=4},id="legacy",name="Modern extension",version="1.1.0",repository="https://github.com/owner/example",readme="../outside",icon="/outside",update={url=feed}})
local info2=assert(E.parse_manifest(source))
check(info2.api_min==2 and info2.api_max==4 and not info2.readme and not info2.icon and info2.update_url==feed,"range, resource confinement and explicit feed")
check(not U.normalize_url("http://example.org/feed") and not U.normalize_url("owner/repo") and not U.normalize_url("https://user@example.org/feed") and U.normalize_url(feed)==feed,"HTTPS URL validation")
check(not E.archive_url("owner/repo") and E.archive_url(download)==download,"exact install URL")
write(root.."/nonzip","not a ZIP")
check(not E.install_zip(root.."/nonzip",settings),"reject non-ZIP packages")
check(U.version_gt("1.10.0","1.2.9") and not U.version_gt("1.2.0-alpha","1.1.0"),"version comparison")
local handle=assert(U.check(entry,settings,received,{url=feed}))
check(request.url==feed and request.options.https_only,"explicit feed lookup")
handle.abort()
check(not request,"check cancellation")
U.check(entry,settings,received,{url=feed})
publish("wrong","1.1.0")
check(not result(),"wrong feed identity")
U.check(entry,settings,received,{url=feed})
publish("legacy","0.9.0")
check(not result(),"feed downgrade blocked")
U.check(entry,settings,received,{url=feed})
publish("legacy","1.1.0",nil,"http://bad.example/evil.zip")
check(not result(),"HTTP download rejected")
U.check(entry,settings,received,{url=feed})
publish("legacy","1.1.0","invalid")
check(not result(),"malformed checksum rejected")
U.check(entry,settings,received,{url=feed})
publish("legacy","1.1.0")
local candidate=assert(result())
check(candidate.version=="1.1.0" and candidate.available and candidate.download_url==download,"author-prepared package selected")
local before=0
U.install(entry,settings,candidate,received,function()before=before+1;return true end)
check(request.url==download and request.options.https_only,"exact ZIP download")
request.options.on_done(pack(),200)
check(result()=="legacy" and before==1,"update exact legacy folder")
entry=E.find("legacy",settings)
check(entry.enabled and entry.version=="1.1.0" and settings.extension_settings.legacy.note=="preserve","settings/enabled preserved")
check(U.source(entry,settings).url==feed,"declared feed active")
U.check(entry,settings,received)
publish("legacy","1.1.0")
check(not result().available,"already up to date")
U.check(entry,settings,received,{url=other})
publish("legacy","1.1.0")
candidate=assert(result())
check(candidate.available,"equal version permitted when switching feeds")
manifest("not-legacy","1.1.0",feed)
U.install(entry,settings,candidate,received,function() before=before+1 end)
request.options.on_done(pack(),200)
check(not result() and before==1 and U.source(entry,settings).url==feed,"wrong package identity before unload")
manifest("legacy","1.1.0",feed,4)
U.install(entry,settings,candidate,received)
request.options.on_done(pack(),200)
check(not result() and E.find("legacy",settings).version=="1.1.0","incompatible package left old copy")
manifest("legacy","1.2.0",feed)
U.install(entry,settings,candidate,received)
request.options.on_done(pack(),200)
check(not result(),"package version must match feed")
manifest("legacy","1.1.0",feed)
U.install(entry,settings,candidate,received,function()return false end)
request.options.on_done(pack(),200)
check(not result() and U.source(entry,settings).url==feed,"cancel before replacement")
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
check(not result() and U.source(entry,settings).url==feed,"failed activation retains previous source")
fail_save=true
U.install(entry,settings,candidate,received)
request.options.on_done(pack(),200)
check(not result() and U.source(entry,settings).url==feed,"failed persistence rolls back files and source")
fail_save=false
-- Package hash verified against its actual ZIP bytes.
local archive=pack()
local function hash(path)
    local p=assert(io.popen("sha256sum '"..path.."'"))
    local digest=p:read("*l"):match("^%x+");p:close();return digest
end
candidate.sha256=string.rep("0",64)
U.install(entry,settings,candidate,received)
request.options.on_done(archive,200)
check(not result() and U.source(entry,settings).url==feed,"checksum mismatch leaves old source")
candidate.sha256=hash(archive)
U.install(entry,settings,candidate,received)
request.options.on_done(archive,200)
check(result()=="legacy" and U.source(E.find("legacy",settings),settings).url==other,"checksum and verified feed switch")
entry=E.find("legacy",settings)
check(entry.update_url==feed,"source override separate from manifest")
check(not U.clear_source(entry,settings),"declared feed restored only by verifying a package")
U.check(entry,settings,received,{url=feed})
publish("legacy","1.1.0")
U.install(entry,settings,assert(result()),received)
request.options.on_done(archive,200)
check(result()=="legacy" and not settings.extensions.sources.legacy and U.source(E.find("legacy",settings),settings).url==feed,"verified restore clears override")
entry=E.find("legacy",settings)
U.check(entry,settings,received)
request.options.on_done(nil,429,"HTTP 429")
local _,problem=result()
check(problem:find("rate limited",1,true),"rate-limit diagnostic")
U.check(entry,settings,received)
respond('["unexpected"]')
check(not result(),"invalid feed object fails closed")
-- A package cannot silently redirect the update preference to a new URL.
manifest("legacy","1.2.0",other)
U.check(entry,settings,received)
publish("legacy","1.2.0")
U.install(entry,settings,assert(result()),received)
request.options.on_done(pack(),200)
entry=E.find("legacy",settings)
check(result()=="legacy" and entry.update_url==other and U.source(entry,settings).url==feed,"changed manifest feed remains untrusted")
local symlink_archive=root.."/bad.zip"
assert(os.execute("ln -s /etc/passwd '"..source.."/jump' && cd '"..source.."' && zip -qy '"..symlink_archive.."' manifest.json init.lua jump")==0)
check(not E.install_zip(symlink_archive,settings,"bad"),"archive symlink rejected")
check(E.remove("legacy",settings) and not settings.extensions.sources.legacy,"remove update metadata")
-- Legacy folder may have a different declared id. Never rename the namespace.
assert(lfs.mkdir(root.."/extensions/mismatched"))
write(root.."/extensions/mismatched/init.lua","return {}")
write(root.."/extensions/mismatched/manifest.json",json.encode({api=3,id="canonical",version="1.0.0"}))
local mismatch=E.find("mismatched",settings)
manifest("canonical","1.1.0")
U.check(mismatch,settings,received,{url=feed})
publish("canonical","1.1.0")
U.install(mismatch,settings,assert(result()),received)
request.options.on_done(pack(),200)
check(result()=="mismatched" and not E.find("canonical",settings),"declared id never renames legacy folder")
mismatch=E.find("mismatched",settings)
check(U.source(mismatch,settings).url==feed and U.clear_source(mismatch,settings) and not U.source(mismatch,settings),"clear explicit feed for undeclared source")
E.remove_tree(root)
print("EXTENSION DISTRIBUTION PASS "..n)
