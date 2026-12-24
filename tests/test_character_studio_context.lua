-- Test real Studio prompt builders and proposal gates; use only synthetic
-- session data and a deterministic substitute for the native transport.
local dir="extensions/character_studio/"
local M=dofile(dir.."project.lua")
local project=M.new("Mira",{workflow="quick",method="auto"})
local p=project
p.card.description=string.rep("x",1100)
p.card.personality=string.rep("y",6400)
p.card.scenario=string.rep("z",6200)
p.card.first_mes=string.rep("w",8000)
p.card.mes_example="LATE_CARD_SOURCE"
p.card.tags={"META_TAG"}
p.card.creator_notes="META_CREATOR_NOTES"
p.card.alternate_greetings={"ALTERNATE_GREETING"}
p.notes="PRIVATE_PROJECT_NOTE"
p.reference={text="USER_APPROVED_EXCERPT"}
for i=0,7 do p.lore[tostring(i)]={uid=i,comment="LABEL_"..i,key={"KEY_"..i},content="BODY_"..i} end

local current,has_tools,generation,sends="project",true,0,0
local calls,profiles,hooks,events,tools,marks,messages={}, {}, {}, {}, {}, {}, {}
local api={t=function(s)return s end,store={get=function(_,default)return default end},
    sessions={current=function() return {id=current,profile=current=="project" and "author" or "playtest"} end,
        open=function(id) return current==id end, register=function(s)profiles[s.id]=s end,
        get_data=function()return {card=p.card} end},
    connections={current=function()return {tools_enabled=has_tools} end},
    hooks={add=function(k,f)hooks[k]=f end},events={on=function(k,f)events[k]=f end},
    tools={register=function(s)tools[s.name]=s end},ui={toast=function()end}}
local function has(s,x) return s:find(x,1,true)~=nil end
local function render(trigger) return profiles.author.instructions({id=current,session_id=current,trigger=trigger}) end
local function turn(trigger)
    local prompt=render(trigger);calls[#calls+1]=prompt
    generation=generation+1
    events["generation.started"]{generation_id=generation,path="synthetic",session_id="project"}
    return prompt
end
local function propose(args)
    return tools.propose.run(args,{generation_id=generation,path="synthetic",session_id="project"})
end
local function card(k,v) return {kind="card",field=k,value=v} end
local function lore(i) return {kind="lore",uid=i,title="New",keys={"new"},content="Change"} end
api.chat={count=function()return #messages end,status=function()return {} end,
    messages=function(n,limit) local v={} for i=n,math.min(#messages,n+limit-1) do v[#v+1]=messages[i] end return v end,
    message_data=function(id,k)return marks[id..k] end,set_message_data=function(id,k,v) marks[id..k]=v;return true end,
    message=function(id)for _,m in ipairs(messages)do if m.id==id then return m end end end,
    send=function(text)
        sends=sends+1
        messages[#messages+1]={role="user",id="u"..sends,content=text}
        turn("normal")
        return true
    end}
local template=dofile(dir.."templates.lua")(api)
local saved=0
local agent
agent=dofile(dir.."agent.lua")(api,M,function()return p end,function(id,value) saved=saved+1;agent.track(id,value);return true end,template)
local s=turn("normal")
assert(has(s,"6/8 titles") and has(s,"LABEL_5") and not has(s,"LABEL_6") and not has(s,"KEY_0"))
assert(has(s,"Incomplete or omitted card fields"))
assert(not has(s,"LATE_CARD_SOURCE") and has(s,"USER_APPROVED_EXCERPT"))
for _,v in ipairs({"PRIVATE_PROJECT_NOTE","META_TAG","META_CREATOR_NOTES"}) do assert(not has(s,v)) end
assert(has(propose(card("description","Changed")),"staged"))
for _,a in ipairs({card("creator_notes","x"),card("tags",{"new"}),card("personality","t"),card("mes_example","t"),lore(0),lore(7)}) do
    assert(not has(propose(a),"staged"))
end
-- Both legacy and current test snapshots exclude editorial metadata, unchosen
-- openings, private notes, writing brief, and shared editorial excerpts.
p.brief="AUTHOR_BRIEF"
local pt=profiles.playtest.instructions({id="test"})
for _,v in ipairs({"META_TAG","PRIVATE_PROJECT_NOTE","META_CREATOR_NOTES","ALTERNATE_GREETING","USER_APPROVED_EXCERPT","AUTHOR_BRIEF"}) do assert(not has(pt,v)) end
assert(not agent.can_focus("card","creator_notes") and not agent.can_focus("card","tags"))
assert(not agent.request_focus(current,"card","creator_notes","Review notes") and sends==0)
assert(not agent.request_focus(current,"lore","1000","Review entry") and sends==0)
assert(agent.request_focus(current,"lore","7","Revise entry seven"))
s=calls[#calls]
assert(sends==1 and has(s,"[7] LABEL_7") and has(s,"1. KEY_7") and has(s,"BODY_7") and not has(s,"LABEL_1"))
assert(has(propose(lore(7)),"staged") and not has(propose(lore(6)),"staged"))
p.lore["7"].content="Manual edit after prompt capture"
assert(not has(propose(lore(7)),"staged"))
messages[#messages+1]={role="assistant",id="a",content="Alternative"}
assert(has(turn("swipe"),"Manual edit after prompt capture") and sends==1)
assert(has(turn("continue"),"Manual edit after prompt capture"))
messages[1].content="Edited user turn"
assert(not has(turn("swipe"),"Manual edit after prompt capture"))
assert(agent.request_focus(current,"card","mes_example","Please revise the dialogue examples"))
assert(has(calls[#calls],"LATE_CARD_SOURCE") and has(propose(card("mes_example","Revised.")),"staged"))
-- A very long list can exceed the focused budget. It is still visible to the
-- writer as incomplete, never a silently replaceable proposal source.
p.card.alternate_greetings={string.rep("a",8000),string.rep("b",8000),string.rep("c",8000)}
assert(agent.request_focus(current,"card","alternate_greetings","Review alternate openings"))
assert(has(calls[#calls],"Incomplete or omitted") and not has(propose(card("alternate_greetings",{"x"})),"staged"))
-- Text-only provider must use the identical complete-source gate.
has_tools=false
api.json={decode=function()return lore(4) end}
turn("normal");messages[#messages+1]={role="assistant",id="t",content="Suggested.\n```proposal\n{}\n```"}
events["generation.finished"]({generation_id=generation,path="synthetic",status="done",message_id="t"})
assert(saved==0)
api.json.decode=function()return lore(7)end
assert(agent.request_focus(current,"lore",7,"Try one variation") and has(calls[#calls],'"uid":7'))
messages[#messages+1]={role="assistant",id="t2",content="Suggested.\n```proposal\n{}\n```"}
events["generation.finished"]({generation_id=generation,path="synthetic",status="done",message_id="t2"})
assert(saved==1 and p.pending[#p.pending].value.uid==7)
-- Even a valid imported document can contain malformed optional fields.
-- Neither authoring nor testing may crash or authorize a blind replacement.
p.card.alternate_greetings={"Valid greeting",{unexpected=true}}
p.card.personality={wrong="shape"}
p.lore.bad={comment={}}
p.lore["0"].key={nested={}}
s=turn("normal")
assert(has(s,"Incomplete or omitted card fields") and not has(propose(card("personality","replacement")),"staged"))
assert(not has(propose(card("alternate_greetings",{"replacement"})),"staged"))
assert(profiles.playtest.instructions({id="test"}))
assert(agent.request_focus(current,"lore",0,"Review malformed entry"))
assert(has(calls[#calls],"unavailable or malformed") and not has(propose(lore(0)),"staged"))
assert(sends==5)
print("Character Studio: focused native requests, privacy, bounded sources, retry and grounded proposals passed")

-- Persona drafts may have a long but valid description. A model connected
-- through an adapter advertising tools can return a structured block instead
-- of a native tool call. This must reach review, not silently turn into prose.
messages,marks={},{}
p=M.new("Iara",{workflow="guided",method="auto"},nil,"persona")
p.card.description=string.rep("a",16370).."END_OF_PERSONA"
local original=p.card.description
has_tools=true
local proposal={kind="persona",field="description",value="I keep a record of the harbor."}
api.json.decode=function(raw)
    if raw=='{"persona":1}' then return proposal end
    return nil
end
local function finish(id,content,status)
    messages[#messages+1]={role="assistant",id=id,content=content}
    events["generation.finished"]{path="synthetic",generation_id=generation,status=status or "done",message_id=id}
end
s=turn("normal")
assert(has(s,"END_OF_PERSONA") and has(s,"Editable persona fields in this turn: name, description"))
assert(has(s,"Use the proposal tool") and has(s,"fenced proposal JSON") and has(s,"Never tell the writer to copy"))
assert(tools.propose.available({session_id=current}))
assert(has(propose(proposal),"staged"))
finish("persona_tool","I prepared the suggestion.")
assert(#p.pending==1 and p.card.description==original)
p.pending={}
s=turn("normal")
local reply='A suggested revision.\n```proposal\n{"persona":1}\n```\nReview it before saving.'
finish("persona_fallback",reply)
assert(#p.pending==1 and p.card.description==original)
assert(hooks.display({role="assistant",message_id="persona_fallback",swipe_id=1},reply)=="A suggested revision.\nReview it before saving.\n\nReview this suggestion in Menu → Review.")
assert(hooks.display({role="assistant",message_id="persona_fallback",swipe_id=2},reply)==reply)
-- A native proposal plus its identical fallback is still only one queued item.
p.pending={}
s=turn("normal")
assert(has(propose(proposal),"staged"))
finish("persona_duplicate",reply)
assert(#p.pending==1 and p.card.description==original)
-- Changing settings after the request starts must not discard its explicit
-- proposal, and selecting Advice only before the request suppresses all of it.
p.pending={}
s=turn("normal");p.opts.method="manual"
finish("persona_auto_before_change",'```json\n{"persona":1}\n```')
assert(#p.pending==1 and p.card.description==original)
p.pending={}
s=turn("normal")
assert(has(s,"Proposals are disabled") and not tools.propose.available({session_id=current}))
finish("persona_manual",reply)
assert(#p.pending==0)
p.opts.method="auto"
s=turn("normal");finish("persona_cancelled",reply,"stopped")
assert(#p.pending==0)
s=turn("normal");finish("persona_prose","Here is something you can paste.")
assert(#p.pending==0)
s=turn("normal");finish("persona_malformed",'Possible edit:\n```proposal\n{invalid}\n```')
assert(#p.pending==0)
s=turn("normal");finish("persona_multiple",reply..'\n```proposal\n{"persona":1}\n```')
assert(#p.pending==0)
-- A Continue must not interpret the already displayed block a second time.
s=turn("normal")
generation=generation+1
events["generation.started"]{generation_id=generation,path="synthetic",session_id=current,kind="continue",message_id="persona_fallback"}
for _,m in ipairs(messages) do if m.id=="persona_fallback" then m.content=m.content.."\nA concluding sentence." end end
events["generation.finished"]{path="synthetic",generation_id=generation,status="done",message_id="persona_fallback"}
assert(#p.pending==0)
-- A provider with tools disabled follows the same validated fallback.
has_tools=false
s=turn("normal");finish("persona_text",reply)
assert(#p.pending==1 and p.card.description==original)
print("Character Studio: complete Persona sources, automatic tool/text fallback, safe review and mode snapshot passed")
