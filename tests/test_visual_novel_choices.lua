-- Exercise the installed mode's controls without a provider or KOReader widgets.
local function noop() end
local function identity(v) return v end
local function fallback(_, v) return v end
local mode, stage, editor, controls, sent, path = nil, nil, nil, {}, {}, "chat"
local has_context = true
local state = {source="Where next?", choices={"Left","Right",("A long choice. "):rep(10)}}
local msg = {id="m1",role="assistant",name="Guide",content=state.source,display_text="Which way?",
    swipe_id=1,extra={extensions={visual_novel={stage={["1"]=state}}}}}
local api = {
    id="visual_novel", t=identity, asset=noop,
    load=function(name) return dofile("extensions/visual_novel/"..name..".lua") end,
    has=function(name) return name=="chat.display_text" or (name=="ui.input.context" and has_context) end,
    ui={page=identity,canvas=identity,reload=noop,input=function(...) editor={...} end},
    hooks={add=noop},events={on=noop},tools={register=noop},
    screens={open=noop,register=function(s) if s.id=="stage" then stage=s end end},
    modes={register=function(m) mode=m end},
    store={get=fallback,chat={get=fallback}},
    chat={character=function() return {name="Guide"} end, portrait=noop,
        path=function() return path end, count=function() return 1 end,
        messages=function() return {msg} end, draft=function() return "" end,
        send=function(s) sent[#sent+1]=s;return true end},
}
dofile("extensions/visual_novel/init.lua")(api)
mode.open(path)
local p = {w=600,h=800,rect=noop,frame=noop,text=noop,paragraph=noop,
    measure=function(s) return {height=#s>30 and 140 or 22,line_height=22,lines=1} end,
    paginate=function(s) return {s} end,
    button=function(s,_,_,_,_,fn) controls[s]=fn end,
    tap=function(_,_,_,_,fn,id) controls[id]=fn end}
local function paint()
    controls={}
    stage.build()[1].paint(p)
end
local function tap(id)
    assert(controls[id],id)()
    paint()
end
paint()
tap("Choices");tap("choice:1")
local stale = assert(controls["Send choice"])
tap("choice:2");stale()
assert(#sent==0,"Changing choices must invalidate the previous Send button")
tap("Write")
assert(editor[1]=="Reply to Guide" and editor[7].context==msg.display_text,"Context follows the visible line")
assert(#sent==0)
has_context=false;tap("Write");assert(editor[6] and editor[7]==nil,"Legacy input stays usable")
tap("choice:3")
assert(controls.Send and not controls["choice:2"],"Overflow uses full preview")
local old_detail_send=controls.Send
tap("Back");tap("choice:2");old_detail_send();assert(#sent==0,"Closed long preview cannot send newer selection")
stale=controls["Send choice"];state.choices[2]="South";stale();assert(#sent==0,"Changed choices rejected")
paint();tap("Choices");tap("choice:2");stale=controls["Send choice"]
msg.swipe_id=2;stale();assert(#sent==0,"Changed branch rejected")
msg.swipe_id=1;paint();tap("Choices");tap("choice:2");stale=controls["Send choice"]
path="other";stale();assert(#sent==0,"Changed conversation rejected")
path="chat";stale();stale()
assert(#sent==1 and sent[1]=="South","Only the explicit current selection is sent, once")
print("Visual Novel choice selection, stale actions and contextual input: OK")
