-- Contract tests for the independent extension. No real provider or user data.
local dir="extensions/character_studio/"
local M=dofile(dir.."project.lua")
local function eq(a,b) assert(M.same(a,b),"unexpected result") end
local s=M.new("Mira",{workflow="quick"})
assert(not M.proposal(s,{kind="card",field="path",value="bad"}))
assert(not M.proposal(s,{kind="card",field="description",value=string.rep("x",16385)}))
assert(not M.proposal(s,{kind="card",field="tags",value={secret="x"}}))
eq(M.from_editor("tags","a\nb"),{"a","b"})
assert(M.from_editor("alternate_greetings","one\nline\n\ntwo")==nil)
local d=M.proposal(s,{kind="card",field="personality",value="Calm."})
assert(M.queue(s,d,{message="a"}));assert(#s.pending==1)
assert(not M.queue(s,M.clone(d),{message="a"}));assert(#s.pending==1)
assert(M.edit(s,"personality","Wry."));assert(not M.apply(s,d))
assert(M.undo(s));assert(s.card.personality==nil and not s.changed.personality)
assert(M.apply(s,d));eq(s.card.personality,"Calm.")
local lore=M.proposal(s,{kind="lore",title="Harbor",keys={"Aster"},content="A foggy port."})
assert(M.apply(s,lore));eq(s.lore["0"].uid,0)
local edit=M.proposal(s,{kind="lore",uid=0,title="Aster Harbor",keys={"Aster"},content="The night ferry."})
assert(edit and M.apply(s,edit));assert(M.undo(s));eq(s.lore["0"].comment,"Harbor")
assert(not M.proposal(s,{kind="lore",uid=99,title="unknown",keys={"x"},content="x"}))
local function decode(x) if x=="{}" then return {ok=true} end; error("invalid") end
assert(not M.parse("ordinary words",decode))
assert(not M.parse("```proposal\n{broken}\n```",decode))
assert(not M.parse("```proposal\n{}\n``` followed by extra",decode))
eq(M.parse("Sure.\n```proposal\n{}\n```",decode),{ok=true})

local screens,actions,profiles,tools,events,menus={}, {}, {}, {}, {}, {}
local data,library,stores,messages={}, {}, {}, {}
local active,dialog,opened,confirmed,send_code,visits,seq=nil,nil,nil,nil,nil,0,0
local function cp(v) return M.clone(v) end
local api={id="character_studio",t=function(x)return x end,load=function(x)return dofile(dir..x..".lua") end}
api.store={get=function(k,def) return stores[k] or def end,set=function(k,v)stores[k]=v;return true end}
api.connections={list=function()return {{id="local",name="Local"}} end,current=function()return {id="local",tools_enabled=not send_code} end}
api.actions={add=function(spec) actions[spec.id]=spec;return "character_studio."..spec.id end}
api.menus={register=function(spec) menus[spec.id]=spec end}
api.screens={register=function(spec) screens[spec.id]=spec end,open=function(id,params) opened={id=id,params=params};return true end}
api.tools={register=function(spec) tools[spec.name]=spec end}
local hooks,marks={},{}
api.hooks={add=function(k,f) hooks[k]=f end}
api.events={on=function(name,fn)events[name]=fn end}
api.json={decode=function(x)
    if x=='{"test":1}' then return {kind="card",field="description",value="An archivist."} end
    return nil
end}
api.sessions={
    register=function(spec)profiles[spec.id]=spec end,
    create=function(spec) seq=seq+1;local row=cp(spec);row.id="s"..seq;row.data={};data[row.id]=row;return cp(row) end,
    current=function()return cp(data[active]) end,list=function(profile)
        local out={};for _,x in pairs(data) do if x.profile==profile then out[#out+1]=cp(x) end end;return out
    end,
    open=function(id) assert(data[id]);active=id;visits=visits+1;return true end,
    get_data=function(id,k,def)if data[id] then return cp(data[id].data[k]) or def end end,
    set_data=function(id,k,v)assert(data[id]);data[id].data[k]=cp(v);return true end,
    delete=function(id)data[id]=nil;return true end,
}
api.library={
    create=function(kind,payload)
        local r={id=kind..tostring(#library+1),revision="1",data=cp(payload),name=payload.name};library[#library+1]=r;return cp(r)
    end,
    update=function(kind,id,patch,expected)
        for _,r in ipairs(library) do if r.id==id then
            if expected~=r.revision then return nil,"conflict" end
            for k,v in pairs(patch) do r.data[k]=cp(v) end
            r.revision=tostring(tonumber(expected)+1);return cp(r)
        end end
    end,
    list=function(kind)local out={};for _,r in ipairs(library) do if r.id:sub(1,#kind)==kind then out[#out+1]=cp(r) end end;return out end,read=function(_,id)for _,r in ipairs(library) do if r.id==id then return cp(r) end end end,
}
api.ui={page=function(x)return x end,row=function(x)return x end,text=function(x)return {title=x} end,
    hero=function(x)return {title=x} end,choices=function(x)return x end,
    button=function(label,f)return {title=label,on_tap=f} end,primary=function(label,f)return {title=label,on_tap=f} end,
    input=function(_,__,___,____,cb)dialog=cb end,sheet=function(spec)dialog=spec.actions end,
    confirm=function(spec)confirmed=spec.on_ok end,back=function()end,toast=function()end,repaint=function()end}
api.chat={message_data=function(id,k)return marks[id..k] end,
    set_message_data=function(id,k,v)marks[id..k]=v;return true end,
    message=function(id)return messages[id] end,status=function()return {generating=false} end,
    send=function(x)return x~="" end}
local function page(id,params)return screens[id].build({params=params}) end
local function has(rows,label)
    for _,r in ipairs(rows) do if r.title==label or r.label==label then return true end end
end
local function tap(rows,label)
    for _,r in ipairs(rows) do if r.title==label or r.label==label then assert(r.on_tap,label)();return end end
    error("missing UI action: "..label)
end
assert(loadfile(dir.."init.lua"))()(api)
assert(screens.studio.where[1]=="library" and screens.preferences.where[1]=="settings")
tap(page("studio"),"Create a character");dialog("Mira");tap(dialog,"Guided conversation")
local sid=active;assert(data[sid].connection_id=="local");local function draft()return data[sid].data.project end
eq(data[sid].profile,"author");eq(draft().opts.workflow,"guided");assert(#library==0)
assert(profiles.author.instructions({id=sid}):find("Mira",1,true))
assert(tools.propose.available({session_id=sid}))
local e={path="path",generation_id=42,session_id=sid}
events["generation.started"](e)
local args={kind="card",field="first_mes",value="Who's there?"}
assert(tools.propose.run(args,e):find("staged",1,true))
assert(#draft().pending==0 and draft().card.first_mes==nil)
events["generation.finished"]({path="path",generation_id=42,status="stopped",message_id="m"})
assert(#draft().pending==0)
events["generation.started"](e);tools.propose.run(args,e)
messages.m={id="m",role="assistant",swipe_id=2,content="Try this opening."}
events["generation.finished"]({path="path",generation_id=42,status="done",message_id="m"})
assert(#draft().pending==1 and #library==0)
local function proposal() return page("proposal",{id=sid,proposal=1}) end
messages.m.swipe_id=1;assert(not has(proposal(),"Apply to draft") and has(proposal(),"The source reply changed") and has(proposal(),"Reject"))
messages.m.swipe_id=2;draft().card.first_mes="Independent edit"
assert(has(proposal(),"Current draft\nIndependent edit") and not has(proposal(),"Apply to draft") and has(proposal(),"The draft has changed"))
draft().card.first_mes=nil
messages.m.swipe_id=2;tap(proposal(),"Apply to draft");assert(#draft().pending==0)
eq(draft().card.first_mes,"Who's there?");assert(#library==0)
tap(page("publish",{id=sid}),"Save Character Card");assert(#library==0);confirmed()
assert(#library==1 and library[1].data.first_mes=="Who's there?")
send_code=true;assert(not tools.propose.available({session_id=sid}))
events["generation.started"](e);messages.m.content="Sounds good.\n```proposal\n{\"test\":1}\n```"
events["generation.finished"]({path="path",generation_id=42,status="done",message_id="m"})
assert(#draft().pending==1 and draft().pending[1].field=="description")
eq(hooks.display({role="assistant",message_id="m",swipe_id=2},messages.m.content),"Sounds good.")
eq(hooks.display({role="assistant",message_id="m",swipe_id=1},messages.m.content),messages.m.content)
eq(hooks.display({role="assistant",message_id="m",swipe_id=2},"Broken JSON"),"Broken JSON")
tap(page("proposal",{id=sid,proposal=draft().pending[1].id}),"Apply to draft")
library[1].revision="7"
tap(page("publish",{id=sid}),"Save Character Card");confirmed()
eq(draft().card.description,"An archivist.");assert(not library[1].data.description)
tap(page("publish",{id=sid}),"Save a copy");confirmed()
assert(#library==2 and library[2].data.description=="An archivist.")
actions.project.run({});eq(opened,{id="project",params={id=sid}})
local menu=menus.project.build({},{quick={},sections={}});assert(menu.sections[1].items[1].id=="character_studio.project")
draft().notes="PRIVATE";draft().brief="An archivist solving a mystery."
assert(not profiles.author.instructions({id=sid}):find("PRIVATE",1,true))
tap(page("publish",{id=sid}),"Test this character");assert(active~=sid)
assert(not tools.propose.available({session_id=active}))
assert(not profiles.playtest.instructions({id=active}):find("PRIVATE",1,true))
assert(not profiles.playtest.instructions({id=active}):find(draft().brief,1,true))
assert(data[active].initial_message=="Who's there?")
api.sessions.open(sid)
local previous=draft().playtest_id
local function replace_playtest()
    tap(page("publish",{id=sid}),"Test this character")
    tap(dialog,"Start a fresh playtest")
end
replace_playtest();draft().notes="edited while the confirmation was open"
local opener=api.sessions.open;api.sessions.open=function() return false,"navigation_limit" end
confirmed();eq(draft().playtest_id,previous);assert(data[previous]);eq(draft().notes,"edited while the confirmation was open")
api.sessions.open=opener
replace_playtest();api.chat.status=function()return {generating=true} end;confirmed()
assert(data[previous] and draft().playtest_id==previous)
api.chat.status=function()return {generating=false} end
replace_playtest();confirmed();assert(not data[previous] and active==draft().playtest_id)
api.sessions.open(sid)
tap(page("preferences",{}),"Card style");tap(dialog,"Mixed");eq(stores.format,"mixed")
assert(draft().opts.format=="prose")
tap(page("preferences",{id=sid}),"Card style");tap(dialog,"Profile");eq(draft().opts.format,"profile")
assert(stores.format=="mixed")
-- Reopening the author session preserves message-bound proposals and settings.
api.sessions.open(sid)
send_code=false
events["generation.started"](e)
assert(tools.propose.run({kind="lore",title="Castle",keys={"Aster"},content="The castle has seven doors."},e):find("staged"))
messages.lore={id="lore",content="Here is an idea.",role="assistant"}
events["generation.finished"]({path="path",generation_id=42,status="done",message_id="lore"})
assert(#draft().pending==1)
local proposal_id=draft().pending[1].id
api.sessions.open(sid)
tap(page("proposal",{id=sid,proposal=proposal_id}),"Apply to draft")
tap(page("publish",{id=sid}),"Save Lorebook");confirmed();dialog("Aster lore")
assert(draft().lore_target and library[3].data.entries["0"].content=="The castle has seven doors.")
tap(page("ref_world",{id=sid}),library[3].name)
assert(opened.id=="ref_entry");tap(page(opened.id,opened.params),"Castle")
assert(not draft().reference)
dialog("There are seven doors.")
assert(draft().reference.text=="There are seven doors.")
assert(profiles.author.instructions({id=sid}):find("There are seven doors.",1,true))
assert(not profiles.playtest.instructions({id=draft().playtest_id}):find("There are seven doors.",1,true))
tap(page("lore",{id=sid}),"Remove reference")
assert(not draft().reference)
-- Edit one multigraph greeting without splitting other greetings on blank lines.
draft().card.alternate_greetings={"At the window.\n\nKnock, knock.","Elsewhere."}
local pages=page("card",{id=sid});pages[#pages].set(2)
tap(page("card",{id=sid}),"Alternate greetings")
local editor=page("greetings",{id=sid});tap(editor,"Greeting 2");tap(dialog,"Edit");dialog("Another place.\n\nIt is late.")
tap(page("greetings",{id=sid}),"Keep changes")
eq(draft().card.alternate_greetings,{"At the window.\n\nKnock, knock.","Another place.\n\nIt is late."})
tap(page("preferences",{id=sid}),"Delete project");confirmed()
assert(not data[sid] and #library==3)
print("Character Studio: independent project, proposal and native-flow contracts passed")
