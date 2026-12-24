-- Deterministic public-API and ST message round-trip tests.
-- Run from the repository root with LuaJIT.
package.path = "./?.lua;" .. package.path
package.loaded["kt/core/i18n"] = {t=function(s)return s end}
package.loaded["kt/files/chat_repo"] = {replace=function()return true end}
local hooks, events, actions, requests, deferred = {}, {}, {}, {}, {}
package.loaded["kt/platform/events"] = {emit=function(name,e)if events[name] then events[name](e) end end}
local Models=require("kt/domain/models")
local Session=require("kt/domain/chat_session")
local function imported()
    return Models.from_st_message{
        mes="Hello",is_user=false,swipes={"Hello","Hello"},swipe_id=0,
        extra={kt_id="reply",display_text="Olá",other={key="preserved"}},
        swipe_info={{extra={display_text="Olá"}},{extra={display_text="Oi",reasoning_display_text="R"}}},
    }
end
local messages={imported(),{id="later",role="assistant",content="Later",swipe_id=1,swipes={"Later"}}}
local session=Session.new("chat",messages)
local settings={incoming=true,story="English",language="Portuguese",outgoing=false,connection_id="translation"}
local draft=""
local path="chat"
local view_settings={}
local refreshes=0
local function find(id)
    for _,m in ipairs(messages) do if m.id==id then return m end end
end
local function copy(v)
    if type(v)~="table" then return v end
    local r={};for k,x in pairs(v) do r[k]=copy(x) end;return r
end
local function extra_value(m)
    local e=m.extra or {};return ((e.extensions or {}).translator or {}).translation
end
local function change_extra(id,fn)
    local m=find(id);if not m then return false end
    local e=copy(m.extra or {});if fn(e)==false then return false end;m.extra=e;return true
end
local function history()
    return copy(messages)
end
local function foreach(fn)
    local m=history();if fn(m)==false then return false end
    for i,v in ipairs(m) do messages[i]=v end
    session.messages=messages;return true
end
local api={
    chat={swipe_extra=Models.swipe_extra,path=function()return path end,message=function(id)return copy(find(id)) end,messages=history,
        message_data=function(id,key)
            local e=find(id).extra or {}
            return copy(((e.extensions or {}).translator or {})[key])
        end,
        update_message_extra=change_extra,update_messages=foreach,
        refresh=function()refreshes=refreshes+1 end,
        set_message_data=function(id,k,v)return change_extra(id,function(e)
            e.extensions=e.extensions or {};e.extensions.translator=e.extensions.translator or {};e.extensions.translator[k]=v
        end)end,
        draft=function()return draft end,set_draft=function(v,_,expected)
            if expected~=nil and expected~=draft then return false end;draft=v or "";return true
        end,
        send=function(text)
            local m={role="user",id="user",content=text};messages[#messages+1]=m
            events["message.added"]{id=m.id,path="chat"};return true
        end,
    },
    store={get=function(k)return settings[k]end,chat={
        get=function(key,default,p)return copy((view_settings[p or path] or {})[key]) or default end,
        set=function(key,v,p)p=p or path;view_settings[p]=view_settings[p] or {};view_settings[p][key]=copy(v);return true end,
    }},
    t=function(s)return s end,language=function()return "pt_BR"end,
    ui={toast=function()end,confirm=function(s)s.on_ok()end},
    hooks={add=function(name,fn)hooks[name]=fn end,list=function()return {"display","reasoning.display"} end},
    events={on=function(name,fn)events[name]=fn end},
    actions={add=function(s)actions[s.id]=s.run end},
    generate=function(s)requests[#requests+1]=s;return s end,
    cancel=function(s)if s.on_cancel then s.on_cancel(s) end end,
    defer=function(fn)deferred[#deferred+1]=fn end,
}
dofile("extensions/translator/init.lua")(api)
local function displayed(id)
    local m=find(id);return hooks.display({message_id=id},m.content) or m.content
end
local function toggle(id)actions.toggle{message_id=id}end
assert(displayed("reply")=="Olá","ST display import")
toggle("reply")
assert(find("reply").extra.display_text=="Olá" and displayed("reply")=="Hello","manual revert keeps ST data")
toggle("reply");assert(displayed("reply")=="Olá" and #requests==0)
actions.original_chat();assert(displayed("reply")=="Hello")
path="other";events["chat.opened"]{path=path};assert(displayed("reply")=="Olá","presentation isolated by chat")
path="chat";events["chat.opened"]{path=path};assert(displayed("reply")=="Hello","presentation after reopening")
actions.translated_chat();assert(displayed("reply")=="Olá" and #requests==0)
-- Remove only the active imported translation to exercise a new request.
messages[1].extra.display_text=nil
toggle("reply");local work=requests[#requests]
assert(work.connection_id=="translation")
work.on_done("Bom dia")
assert(displayed("reply")=="Bom dia" and find("reply").content=="Hello")
local st=Models.to_st_message(find("reply"))
assert(st.mes=="Hello" and st.extra.display_text=="Bom dia" and st.swipe_info[1].extra.display_text=="Bom dia")
assert(st.extra.other.key=="preserved")
messages[1]=Models.from_st_message(st)
assert(displayed("reply")=="Bom dia","round-trip local translation")
settings.language="French";assert(displayed("reply")=="Hello","language guard")
settings.language="Portuguese"
assert(session:swipe(messages[1],2))
assert(displayed("reply")=="Oi","active imported swipe text restored")
assert(find("reply").extra.reasoning_display_text=="R")
assert(session:swipe(messages[1],1))
assert(displayed("reply")=="Bom dia")
events["generation.finished"]{kind="reply",status="done",path="chat",message_id="reply"}
local stale=requests[#requests]
session:swipe(messages[1],2)
stale.on_done("WRONG")
assert(displayed("reply")=="Oi","same-source different swipe ignores stale completion")
session:set_text(messages[1],"Edited")
assert(displayed("reply")=="Edited" and not messages[1].extra.reasoning_display_text)
session:set_text(messages[1],"Hello")
assert(displayed("reply")=="Hello","editing back cannot resurrect imported text")
events["generation.finished"]{kind="reply",status="done",path="chat",message_id="reply"}
local item=requests[#requests];assert(item.messages[2].content=="Hello","generation event uses its actual target")
settings.language="French";item.on_done("WRONG")
assert(displayed("reply")=="Hello","late language change")
settings.language="Portuguese";settings.outgoing=true
local held=false;hooks.input({path="chat",cancel=function()held=true end},"Meu original")
assert(held and draft=="Meu original")
requests[#requests].on_done("My original")
assert(draft=="" and find("user").content=="My original" and displayed("user")=="Meu original")
assert(Models.to_st_message(find("user")).extra.display_text=="Meu original")
actions.original_chat();assert(displayed("user")=="Meu original" and find("user").content=="My original")
local outbound=#requests
toggle("user");assert(displayed("user")=="Meu original" and #requests==outbound)
messages[#messages]=Models.from_st_message(Models.to_st_message(find("user")))
events["chat.opened"]{path=path};assert(displayed("user")=="Meu original","typed source survives reopening in original view")
actions.translated_chat();assert(displayed("user")=="Meu original" and #requests==outbound)
actions.translate_chat()
local first=requests[#requests]
first.on_done("Primeira")
assert(#deferred==1)
table.remove(deferred,1)()
local second=requests[#requests]
assert(second~=first and second.messages[2].content=="Later")
actions.cancel_chat()
second.on_done("WRONG")
assert(displayed("later")=="Later","batch cancelled")
actions.clear_chat()
assert(displayed("reply")==find("reply").content and displayed("user")=="Meu original")
local reason=Models.from_st_message{
    mes="Answer",is_user=false,
    extra={kt_id="reason",reasoning="A thought",reasoning_display_text="Um pensamento"},
}
messages[#messages+1]=reason
assert(hooks["reasoning.display"]({message_id="reason"},reason.reasoning)=="Um pensamento")
toggle("reason")
local orig_count=#requests
assert(reason.extra.reasoning_display_text=="Um pensamento" and not hooks["reasoning.display"]({message_id="reason"},reason.reasoning),"hidden imported reasoning retained")
toggle("reason");assert(#requests==orig_count)
events["generation.finished"]{kind="reply",status="done",path="chat",message_id="reason"}
local body_request=requests[#requests]
assert(body_request.messages[2].content=="Answer")
body_request.on_done("Resposta")
local reasoning_request=requests[#requests]
assert(reasoning_request~=body_request and reasoning_request.messages[2].content=="A thought")
reasoning_request.on_done("Pensamento")
assert(hooks["reasoning.display"]({message_id="reason"},reason.reasoning)=="Pensamento")
assert(Models.to_st_message(reason).extra.reasoning_display_text=="Pensamento" and reason.reasoning=="A thought")
local reloaded=Models.from_st_message(Models.to_st_message(reason))
messages[#messages]=reloaded
assert(hooks["reasoning.display"]({message_id="reason"},reloaded.reasoning)=="Pensamento")
settings.language="French"
assert(not hooks["reasoning.display"]({message_id="reason"},reloaded.reasoning),"reasoning language guard")
settings.language="Portuguese"
local before_toggle=#requests
toggle("reason"); toggle("reason")
assert(before_toggle==#requests and reloaded.extra.reasoning_display_text=="Pensamento")
events["generation.finished"]{kind="reply",status="done",path="chat",message_id="reason"}
requests[#requests].on_done("New answer")
local stale_reason=requests[#requests]
session:set_text(reloaded,"Edited answer")
stale_reason.on_done("WRONG")
assert(not reloaded.extra.reasoning_display_text,"edited message drops pending reasoning")
messages[1]=imported()
local confirm = api.ui.confirm
local pending_confirm
api.ui.confirm = function(s) pending_confirm=s end
actions.clear_chat()
assert(pending_confirm and pending_confirm.danger and messages[1].extra.display_text=="Olá", "waiting for explicit deletion")
path="different";pending_confirm.on_ok();path="chat"
assert(messages[1].extra.display_text=="Olá","confirmation from an old chat cannot delete")
api.ui.confirm=confirm
messages[1]._st.swipe_info[2].extra.unrelated = "preserve"
actions.clear_chat()
local cleared = Models.to_st_message(messages[1])
assert(cleared.swipe_info[2].extra.unrelated == "preserve")
messages[1] = Models.from_st_message(cleared)
assert(session:swipe(messages[1],2))
assert(displayed("reply") == "Hello" and not messages[1].extra.reasoning_display_text,
    "explicit deletion clears inactive alternatives after a round trip")
local count,queued = #requests,#deferred
actions.translate_chat()
assert(#requests==count+1)
requests[#requests].on_error("Service unavailable")
assert(#deferred==queued and #requests==count+1,"failed batch must not repeat a failed request for every message")
actions.translate_chat()
assert(#requests==count+2,"retry is explicit after an error")
actions.cancel_chat()
print("TRANSLATOR PARITY PASS")

-- Read and send targets are independent, and migration preserves any
-- previously stored free-form language names and boolean preference.
local page,sheet,input
api.connections={list=function()return {{id="translation",name="Local"}}end}
api.screens={register=function(spec) page=spec end}
api.store.set=function(k,v) settings[k]=v;return true end
api.store.ref=function(k,default)return {
    get=function() if settings[k]==nil then return default end return settings[k] end,
    set=function(v) settings[k]=v;return true end,
}end
api.ui.page=function(p)return p end
api.ui.reload=function() end
api.ui.sheet=function(s)sheet=s end
api.ui.input=function(_,_,_,_,cb)input=cb end
settings.language="";settings.story="";settings.incoming=true;settings.outgoing=false
dofile("extensions/translator/init.lua")(api)
local sections=page.build().sections
local function row(section,label)
    for _,r in ipairs(sections[section].rows) do if r.text==label then return r end end
end
local function choose(name)
    for _,a in ipairs(sheet.actions) do if a.label==name then a.on_tap();return end end
    error("missing selection: "..name)
end
local incoming=row(1,"Translate new replies")
local outgoing=row(2,"Translate before sending")
local reading=row(1,"Reading target language")
local sending=row(2,"Sending target language")
assert(incoming.kind=="toggle" and incoming.get() and outgoing.kind=="toggle" and not outgoing.get())
assert(reading.value()=="Interface language" and sending.value()=="English")
reading.on_tap();choose("Portuguese (Brazil)")
assert(settings.language=="Portuguese (Brazil)" and settings.story=="")
sending.on_tap();choose("Japanese")
assert(sending.value()=="Japanese" and settings.language=="Portuguese (Brazil)")
reading.on_tap();choose("Other language…");input(" Ukrainian ")
assert(settings.language=="Ukrainian" and reading.value()=="Ukrainian")
reading.on_tap();choose("Interface language")
assert(settings.language=="" and sending.value()=="Japanese")
sending.on_tap();choose("Other language…");input("  ")
assert(settings.story=="Japanese")
incoming.set(false);outgoing.set(true)
assert(not settings.incoming and settings.outgoing)
local before=#requests
hooks.input({path="chat",cancel=function()end},"New draft")
assert(#requests==before+1 and requests[#requests].messages[1].content:find("Japanese",1,true))
requests[#requests].on_cancel()
print("TRANSLATOR SETTINGS TARGETS AND NATIVE SWITCH CONTRACT PASS")
