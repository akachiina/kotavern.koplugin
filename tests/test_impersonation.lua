-- Persona draft behavior with the real prompt builder, generation controller
-- and App actions. Only the screen, storage and completion endpoint are fakes.
local pending, pending_cb, emitted, notices, fx, closes = {},nil,{},{},nil,0
package.loaded["kt/core/i18n"]={t=function(s)return s end}
package.loaded["ui/uimanager"]={scheduleIn=function(_,_,f)pending[#pending+1]=f end}
for _,n in ipairs({"device","ui/event","ui/geometry","ui/widget/infomessage","ktui/app_view","kt/files/storage",
    "kt/files/chat_repo","kt/platform/extensions","kt/platform/ext_sessions","kt/modes/registry","kt/app/groups",
    "kt/core/constants","kt/platform/ext_api","kt/files/images"}) do package.loaded[n]={} end
package.loaded["kt/platform/events"]={emit=function(k,e) emitted[#emitted+1]={k,e} end}
package.loaded["kt/platform/diag"]={note=function()end,set=function()end}
package.loaded["ktui/notify"]={toast=function(msg)notices[#notices+1]=msg end}
package.loaded["ktui/impersonation"]={show=function(_,f)fx=f end,close=function()closes=closes+1 end}
package.loaded["ui/time"]={to_number=function()return 1 end,now=function()return 1 end}
package.loaded["kt/platform/ext_context"]={connection_info=function()return {tools_enabled=true} end}
local Client={}
package.loaded["kt/providers/client"]=Client
function Client:new() return setmetatable({},{__index=self}) end
function Client:set_timeouts()end
function Client:set_retries()end
local aborted,payload=0
function Client:chat_completion(messages,conn,preset,cb,backend,tools)
    assert(tools==nil and preset.n==1 and conn.model_id=="synthetic")
    assert(messages[#messages].role=="user","400: unsupported final role")
    payload,pending_cb=messages,cb
    return nil,nil,function() aborted=aborted+1 end
end

local Models=require("kt/domain/models")
local Builder=require("kt/domain/prompt_builder")
local history={{id=1,role="user",content=string.rep("a",145)},
    {id=2,role="assistant",content=string.rep("b",135)},{id=3,role="user",content="Latest turn."}}
local card={name="Mira",description=""}
local control="Speak as {{user}} to {{char}}. "..string.rep("x",67)
local guidance="Answer briefly. {{setvar::literal::yes}}"
local function build(h,imp,dir,trace)
    local ctx={user_name="Jo",inspection=trace,openai_max_context=82,openai_max_tokens=10}
    return Builder.build{character=card,history=h,context=ctx,impersonate=imp,instruction=control,
        guidance=dir,start_reply_with="ASSISTANT PREFILL"}
end
local trace={}
local output,trimmed=build(history,true,guidance,trace)
local tail=output[#output]
assert(trimmed and not trace.budget_exceeded and tail.role=="user")
assert(tail.content:find("Speak as Jo to Mira.",1,true) and tail.content:find(guidance,1,true))
assert(#history==3 and history[3].content=="Latest turn." and history[3]._keep==nil)
for _,m in ipairs(output) do assert(not m.content:find("ASSISTANT PREFILL",1,true)) end
local normal=build(history,false,nil,{})
assert(normal[#normal].role=="system" and normal[#normal-1].content=="ASSISTANT PREFILL")
assert(Models.post_process_messages(output,"strict")[#Models.post_process_messages(output,"strict")].role=="user")

local App=require("kt/app/app")
local native_sent,hold,paints=0,{},0
local state={page="chat",messages=history,current_chat_path="test.jsonl",current_character="Mira",
    current_group={},group_speaker="mira",current_connection={model_id="synthetic",n=4},settings={},
    pending_image="native composer image",book_active=true}
local app=setmetatable({state=state,_opened=true},{__index=App})
local preset={n=4,impersonation_prompt=control}
function app:active_preset()return preset end
function app:_active_persona_name()return "Jo" end
local persona_id="jo"
function app:_active_persona()return {id=persona_id,name="Jo"} end
function app:chat_draft()return "Unrelated typed draft" end
function app:_build_api_messages(h,ins,_,trigger,dir)
    assert(trigger=="impersonate" and ins==control and h==history)
    return build(h,true,dir,{})
end
function app:_hold_standby(v) hold[#hold+1]=v end
function app:_stop_thinking_pulse()end
function app:_book_generation()paints=paints+1 end
function app:refresh()paints=paints+1 end
function app:_process_reply()error("assistant-only hook ran while drafting") end
function app:report_api_error(o)return o.message end
function app:_do_send_message(text)
    assert(state.pending_image==nil and text=="My edit")
    native_sent=native_sent+1;return true
end
local settled={}
app._max_tokens_once=823
local function done(status,text)settled[#settled+1]={status,text}end
local function dispatch() local f=table.remove(pending,1);assert(f);f() end
app:impersonate()
assert(fx and fx.name=="Jo" and fx.path==state.current_chat_path)
assert(fx.generate(guidance,done));dispatch()
assert(fx.stop());pending_cb("stale output",nil)
assert(#settled==1 and settled[1][1]=="stopped" and aborted==1)
assert(fx.generate("",done));dispatch();pending_cb(nil,"HTTP 400 test")
assert(settled[2][1]=="failed" and settled[2][2]=="HTTP 400 test")
assert(fx.generate("",done));dispatch();pending_cb("<think>thinking only</think>",nil)
assert(settled[3][1]=="empty")
assert(fx.generate("",done));dispatch();pending_cb("<think>private</think>Jo: My suggestion",nil)
assert(settled[4][1]=="done" and settled[4][2]=="My suggestion")
assert(#state.messages==3 and native_sent==0 and not state.thinking and paints==0)
assert(preset.n==4 and app._max_tokens_once==823 and state.pending_image=="native composer image")
assert(not fx.send("My edit") and native_sent==0 and state.pending_image=="native composer image")
state.pending_image=nil
assert(fx.send("My edit") and native_sent==1)
assert(not fx.send("My edit"));app:impersonate()
local draft="original draft"
function app:chat_draft()return draft end
function app:_do_send_message(text)draft=draft.."\n\n"..text;return false,"held for translation" end
local ok,reason=fx.send("Chosen");assert(ok and reason=="held" and draft=="original draft\n\nChosen")
assert(not fx.send("Chosen"));app:impersonate()
assert(fx.generate("",done));dispatch()
local old=fx;app:_cancel_generation();pending_cb("late",nil)
assert(not old.valid() and not old.send("My edit") and #settled==4 and closes==3 and aborted==2)
app:impersonate();state.current_connection.model_id="changed";assert(not fx.valid() and not fx.send("My edit"))
app:impersonate();persona_id="other";assert(not fx.verify() and not fx.valid())
assert(#hold==10 and hold[1] and hold[#hold]==false)
for _,entry in ipairs(emitted) do
    assert(entry[2].kind=="impersonate" and entry[2].speaker_id=="user" and not entry[2].message_id)
end
print("Persona drafts: final user control, budget, edit/send boundary, lifecycle and presentation passed")
