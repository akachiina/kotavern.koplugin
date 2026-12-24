-- Exercise manager decisions against the real per-owner FIFO. Transport is
-- deliberately slow; the fixture releases it or returns a late error.
local Tasks=require("kt/platform/ext_tasks")
local ext,updates,loaded={},{},{}
local confirm,notice,swap,complete,details=nil,nil,nil,nil,nil
local settings={extensions={enabled={a=true,b=true,c=false}}}
local saved,reloads,leaves=0,0,0
local transport={}
local prefs=settings.extensions.enabled
local packages={a={id="a",name="Alba"},b={id="b",name="Brisa"},c={id="c",name="Ceres"}}
function ext.loaded() return loaded end
function ext.loaded_entry(id) for _,entry in ipairs(loaded) do if entry.id==id then return entry end end end
function ext.find(id) return packages[id] end
function ext.display_metadata(entry) return entry.name,entry.description end
function ext.list() return packages end
function ext.enabled_map() return prefs end
function ext.set_enabled(_,id,on) prefs[id]=on; saved=saved+1 end
function ext.unload_all() for _,entry in ipairs(loaded) do Tasks.invalidate(entry.id) end; loaded={} end
local app={_opened=true,state={settings=settings,page="settings_extensions"},refresh=function()end}
function app:load_extensions()
    reloads=reloads+1
    ext.unload_all()
    for _,id in ipairs{"a","b","c"} do
        if prefs[id] then loaded[#loaded+1]={id=id,entry=packages[id]};Tasks.activate(id) end
    end
end
function app:choose_file_path(cb) cb("sample.zip") end
function ext.install_zip(_,_,_,opts)
    assert(opts.before_replace())
    packages.d={id="d",name="Telescope",enabled=false}
    return "d"
end
function updates.source() return {url="https://example.org/index"} end
function updates.install(_,_,_,done,before) swap,complete=before,done end
package.loaded["kt/platform/extensions"]=ext
package.loaded["kt/platform/ext_updates"]=updates
package.loaded["kt/modes/registry"]={leave=function()leaves=leaves+1 end}
package.loaded["ktui/notify"]={toast=function(msg)notice=msg end}
package.loaded["ktui/sheets"]={confirm=function(_,spec)confirm=spec.on_ok end}
package.loaded["ktui/modals"]={}
package.loaded["ktui/screens/extensions"]={actions=function(_,entry)details=entry.name end}
package.loaded["ui/uimanager"]={}
package.loaded["kt/files/storage"]={save_settings=function()saved=saved+1 end}
package.loaded["kt/core/i18n"]={t=function(s)return s end}
local M=require("kt/app/extension_manager")
local function ok(cond,why) assert(cond,why) end
local function press() local f=assert(confirm);confirm=nil;f() end
app:load_extensions()
Tasks.set_runner(function(msg,_,cb)transport[msg[1]]=cb;return true end)
local function job(ext_id,id)
    return assert(Tasks.start(ext_id,{messages={id}}))
end
local a=job("a","first"); local b=job("b","second")
M.set_enabled(app,"c",true)
ok(not prefs.c and reloads==1 and not confirm and notice:match("Alba"),"bystanders not cancelled")
M.set_safe_mode(app,true)
ok(not settings.extensions.safe_mode and a.status=="running" and b.status=="running","safe mode blocked")
M.remove(app,"a")
ok(not app._extension_operation and notice:match("Brisa"),"two busy owners block target removal")
M.install(app,"file");press()
ok(details=="Telescope" and a.status=="running" and b.status=="running" and leaves==0 and reloads==1,"fresh installation needs no reload or implicit execution")
transport.second("done")
M.set_enabled(app,"a",false)
ok(confirm and a.status=="running" and prefs.a,"question is not acceptance")
local queued=job("a","later"); press()
ok(prefs.a and queued.status=="queued" and notice:match("changed"),"approval does not cover new tasks")
M.set_enabled(app,"a",false)
local next_b=job("b","third");press()
ok(prefs.a and a.status=="running" and next_b.status=="running","new other owner blocks confirmation")
transport.third(nil,"failure");ok(next_b.status=="failed","failure settled")
M.set_enabled(app,"a",false);press()
ok(not prefs.a and reloads==2 and a.status=="cancelled" and queued.status=="cancelled","confirm cancels only known target tasks")
transport.first("late");ok(a.status=="cancelled" and not transport.later,"late callback ignored; queued request never sent")
M.set_safe_mode(app,true);ok(settings.extensions.safe_mode and reloads==3,"unblocked explicit retry")
app.state.is_generating=true;M.set_enabled(app,"c",true);ok(not prefs.c and not confirm,"foreground operation blocked")
app.state.is_generating=false
-- A job started after download authorization must not be cancelled when the
-- asynchronous archive has finally arrived.
M.apply(app,"b",{available=true,version="2",url="https://example.org/index",download_url="https://example.org/file.zip"})
press();ok(type(swap)=="function","package download started")
local late_b=job("b","download-race");ok(swap()==false and leaves==0 and late_b.status=="running","new work blocks replacement")
complete(nil,"replacement cancelled");ok(not app._extension_operation and reloads==3 and notice:match("changed"),"no reload or implicit retry")
app._opened=false
M.set_enabled(app,"c",true);ok(not prefs.c and saved==2,"no callbacks after close")
print("Extension manager ownership, consent, install focus and delayed replacement: OK")
