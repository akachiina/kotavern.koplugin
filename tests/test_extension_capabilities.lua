-- Pure v3 contracts; no KOReader or network.
package.loaded["kt/core/i18n"]={t=function(s)return s end}
local C=require("kt/platform/ext_context")
local R=require("kt/platform/ext_resources")
local Layout=require("ktui/layout")
local Tasks=require("kt/platform/ext_tasks")
local n=0
local function check(value,label) assert(value,label);n=n+1 end
local app={state={current_chat_path="a",messages={{id="1",role="user"},{id="2",role="assistant",swipes={"a","b"}}},
    current_connection={},page="chat"}}
function app:regenerate_message(index) self.regenerated=index end
function app:continue_message(index) self.continued=index end
function app:cycle_swipe(index,dir) self.swipe={index,dir} end
function app:stop_generation() self.stopped=true end
function app:show_context_inspector() self.inspected=true end
function app:extension_modes() return {active=function()end} end
local function enabled(command,id)
    for _,item in ipairs(C.commands(app,id)) do if item.id==command then return item.enabled end end
end
check(enabled("regenerate","2") and not enabled("regenerate","1"),"last assistant availability")
check(C.run(app,"regenerate",{message_id="2",path="a"}) and app.regenerated==2,"stable ID dispatch")
check(not C.run(app,"regenerate",{message_id="1"}),"reject old message")
check(not C.run(app,"continue",{message_id="2",path="b"}),"stale conversation")
check(C.run(app,"next_swipe",{message_id="2"}) and app.swipe[2]==1,"native swipe")
app.state.is_generating=true
check(not enabled("regenerate","2") and enabled("stop"),"busy gating")
check(C.run(app,"stop") and app.stopped,"stop dispatch")
check(enabled("context_inspector") and C.run(app,"context_inspector",{path="a"}) and app.inspected,"read-only inspector command during generation")
check(not C.run(app,"context_inspector",{path="b"}),"reject stale inspector command")
check(C.status(app).mode=="list" and C.status(app).count==2,"mode/status snapshot")
for _,id in ipairs{"a/b.png","Aqua winter/joy-1.png","nested/日本語.txt"} do check(R.valid(id),"valid resource ID") end
for _,id in ipairs{"","../secret","/absolute","a//b","a/","a\\b","a/../b",".hidden","x\0y","a\ny"} do
    check(not R.valid(id),"reject unsafe resource ID")
end
for _,size in ipairs{{600,800},{800,600}} do
    local g=Layout.compute(size[1],size[2],{header_h=48,nav_h=66,rail_w=130,page="extension_screen",immersive=true})
    check(g.content.w==size[1] and g.content.h==size[2]-48 and not g.bar and not g.rail,"immersive area")
end
local owner=Tasks.activate("test")
local sent,callback,context
Tasks.set_runner(function(messages,opts,cb,ctx)
    sent={messages=messages,opts=opts};callback=cb;context=ctx;return true
end,function(spec)return spec.connection_id end)
local first=assert(Tasks.start("test",{messages={"first"}},owner))
local spec={connection_id="second",messages={{role="user",content="original"}},opts={max_tokens=12}}
local second=assert(Tasks.start("test",spec,owner))
spec.messages[1].content="edited";spec.opts.max_tokens=99;spec.connection_id="changed"
callback("first result")
check(second.status=="running" and sent.messages[1].content=="original" and sent.opts.max_tokens==12
    and context=="second","queued request snapshot and connection")
Tasks.invalidate("test");Tasks.set_runner(nil)
print("extension capabilities:",n,"checks passed")
