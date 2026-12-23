-- Real scanner with a synthetic header and two independent Persona books.
local WI = require("kt/domain/world_info")
local meta, reads, writes = {}, 0, 0
local worlds = {
    Amber = {entries={["0"]={uid=0,key={"yes"},content="amber",sticky=3}}},
    Blue = {entries={["0"]={uid=0,key={"absent"},content="blue"}}},
    Shared = {entries={
        {uid=1,key={"deep"},content="old",scanDepth=3},
        {uid=2,key={"forest"},content="scene",matchScenario=true},
        {uid=3,key={"secret"},content="private"},
        {uid=4,key={"later"},content="stale"},
        {uid=5,constant=true,content="continue-only",triggers={"continue"}},
    }},
}
package.loaded["kt/files/storage"] = {
    chat_header=function() reads=reads+1; return {chat_metadata=meta} end,
    load_chat=function() error("scan must not read all messages") end,
    load_world=function(w) return worlds[w] end,
}
package.loaded["kt/files/chat_repo"] = { update=function(_,fn)
    writes=writes+1; fn({header={chat_metadata=meta}});return true end }
local hist={{role="user",content="deep"},{role="assistant",content="plain"},{role="user",content="yes"}}
local persona={description="secret",lorebook="Amber"}
local app={state={current_chat_path="x",messages={{role="assistant",content="later"}}}, _active_persona=function() return persona end}
local card={scenario="forest"}
assert(WI.active_context(app,card,hist).before=="amber")
assert(writes==1)
assert(WI.active_context(app,card,hist).before=="amber" and writes==1)
persona.lorebook="Blue"
assert(WI.active_context(app,card,hist).before=="")
meta.world_info.selected="Shared"
local normal=WI.active_context(app,card,hist).before
assert(normal:find("old",1,true) and normal:find("scene",1,true))
assert(not normal:find("private") and not normal:find("stale") and not normal:find("continue%-only"))
assert(WI.active_context(app,card,hist,"continue").before:find("continue%-only"))
local oldwrites=writes
WI.active_context(app,card,hist)
assert(writes==oldwrites)
local function scan(list,opts)
    local a={}; for i,v in ipairs(list) do a[i]=WI.parse_entry(v) end
    return WI.scan(a,opts)
end
for _, key in ipairs({"猫","#tag","café"}) do
    assert(scan({{uid=0,key={key},matchWholeWords=true,content="yes"}},{text=key}).before=="yes")
end
assert(scan({{uid=0,key={"blue"},matchWholeWords=true,content="yes"}},{text="blue_gecko"}).before=="")
local blocked=scan({{uid=0,key={"go"},content=string.rep("x",30).." secret",sticky=2},
    {uid=1,key={"secret"},content="B"}},{text="go",budget=4})
assert(#blocked.activated==0 and not next(blocked.state.sticky))
local slots = {}
for _, pos in ipairs({2,3,5,6,7}) do
    slots[#slots+1] = WI.parse_entry({uid=pos, constant=true, position=pos, outletName="stage", content="p"..pos})
end
local special=WI.scan(slots, {})
assert(special.before=="" and special.after=="" and special.slots.note_before=="p2")
assert(special.slots.note_after=="p3" and special.slots.example_before=="p5")
assert(special.slots.example_after=="p6" and special.slots.outlets.stage=="p7")
print("World Info context checks passed.")
