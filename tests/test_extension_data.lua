-- Run against a fresh KOReader desktop profile with the native test harness.
-- q contains the real App, Storage, ExtApi and UIManager.
local q=...
local app,S,A=q.app,q.storage,q.api
local E=require("kt/platform/events")
local a=A.build(app,{id="audit_data",dir="/tmp",data_version=3})
local b=A.build(app,{id="audit_other",dir="/tmp"})
local failures=0
local function expect(name, condition)
 print(condition and "PASS" or "FAIL",name)
 if not condition then failures=failures+1 end
end
local path=assert(S.create_chat("Synthetic",nil,"Data tests").path)
assert(S.append_message(path,"user","original",{extra={custom={tag="preserved"}}}))
assert(S.append_message(path,"assistant","reply",{reasoning="thinking",extra={other="original"}}))
assert(app:_load_chat_state("Synthetic",path,nil))
local id=app.state.messages[1].id
expect("unknown ST extra preserved", app.state.messages[1].extra and app.state.messages[1].extra.custom and app.state.messages[1].extra.custom.tag=="preserved")
expect("message data set",a.chat.set_message_data(id,"probe",{nested="clean"}))
local stored=S.load_chat(path).messages[1]
expect("message data survives disk",stored.extra and stored.extra.extensions and stored.extra.extensions.audit_data.probe.nested=="clean")
local snapshot=a.chat.messages()
snapshot[1].extra.extensions.audit_data.probe.nested="changed"
expect("history snapshot independent",a.chat.message_data(id,"probe").nested=="clean")
expect("shared extra callback abort",not a.chat.update_message_extra(id,function(extra)extra.display_text="abort";return false end) and not S.load_chat(path).messages[1].extra.display_text)
expect("shared extra transaction persists",a.chat.update_message_extra(id,function(extra)extra.display_text="translated" end) and S.load_chat(path).messages[1].extra.display_text=="translated" and app.state.messages[1].extra.display_text=="translated")
local updated=a.chat.update_messages(function(m) m[1].content="modified";return false end)
expect("abort does not change disk or live", not updated and S.load_chat(path).messages[1].content=="original" and app.state.messages[1].content=="original")
expect("committed history synchronized", a.chat.update_messages(function(m,h) m[1].content="new"; h.chat_metadata.probe="new" end) and app.state.messages[1].content=="new" and S.load_chat(path).messages[1].content=="new" and a.chat.metadata("probe")=="new")
expect("data deletion persists",a.chat.set_message_data(id,"probe",nil) and not a.chat.message_data(id,"probe") and not (((S.load_chat(path).messages[1].extra or {}).extensions or {}).audit_data or {}).probe)
expect("nil ID rejected",not a.chat.set_message_data(nil,"probe","bad"))
local oldcount=#app.state.messages
expect("send without connection returns false",not a.chat.send("not sent") and #app.state.messages==oldcount)
local nested=0
expect("unknown event is rejected",not a.events.on("isolation",function()end))
a.events.on("generation.delta",function(p) p.detail.value=9 end)
b.events.on("generation.delta",function(p) nested=p.detail.value end)
local payload={detail={value=1}}
E.emit("generation.delta",payload)
expect("event payload independent",nested==1 and payload.detail.value==1)
a.hooks.add("prompt.build",function(_,v) v.blocks[#v.blocks+1]={text="first"} end)
b.hooks.add("prompt.build",function(_,v) v.blocks=7 end,{priority=200})
local ok,ctx=pcall(function()return app:_gen_context()end)
expect("malformed hook contained",ok and ctx.injections and ctx.injections[1].content=="first")
a.store.set("_data_version",1)
local ok=pcall(a.migrate,function() a.store.set("partial","discard");error("test rollback")end)
expect("failed migration rolls back",not ok and a.store.get("partial")==nil and a.store.get("_data_version")==1)
expect("valid migration commits atomically",a.migrate(function(from) assert(from==1); a.store.set("migrated",true) end) and a.store.get("_data_version")==3 and S.load_settings().extension_settings.audit_data.migrated==true)
local v2=A.build(app,{id="audit_data",dir="/tmp",data_version=2})
v2.migrate(function()error("must not run")end)
expect("downgrade doesn't alter version",v2.store.get("_data_version")==3)
a.chat.set_metadata("extensions",{audit_data="bad"})
local okay,result=pcall(a.store.chat.set,"entry","bad")
expect("invalid namespace rejected",okay and not result)
a.chat.set_metadata("extensions",{})
expect("false value preserved",a.store.chat.set("disabled",false) and a.store.chat.get("disabled",true)==false)
local old=S.save_settings;S.save_settings=function()return false,"simulated failure"end
local saved=a.store.set("migrated",false)
S.save_settings=old
expect("failed write rolls back and reports",saved==false and a.store.get("migrated")==true)
assert(failures == 0, tostring(failures) .. " data regressions")
print("DATA REGRESSION PASS")
q.U:quit()
