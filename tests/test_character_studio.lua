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
local native_input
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
        return nil,"not_found"
    end,
    list=function(kind)local out={};for _,r in ipairs(library) do if r.id:sub(1,#kind)==kind then out[#out+1]=cp(r) end end;return out end,read=function(_,id)for _,r in ipairs(library) do if r.id==id then return cp(r) end end end,
}
api.ui={page=function(x)return x end,row=function(x)return x end,text=function(x)return {title=x} end,
    hero=function(x)return {title=x} end,choices=function(x)return x end,
    button=function(label,f)return {title=label,on_tap=f} end,primary=function(label,f)return {title=label,on_tap=f,primary=true} end,
    input=function(title,value,hint,label,cb,multiline)
        native_input={title=title,value=value,hint=hint,label=label,multiline=multiline};dialog=cb
    end,sheet=function(spec)dialog=spec.actions end,
    confirm=function(spec)confirmed=spec.on_ok end,back=function()end,toast=function()end,repaint=function()end,reload=function()end}
api.chat={message_data=function(id,k)return marks[id..k] end,
    set_message_data=function(id,k,v)marks[id..k]=v;return true end,
    message=function(id)return messages[id] end,status=function()return {generating=false} end,
    send=function(x)return x~="" end}
local function page(id,params)
    local view=screens[id].build({params=params})
    if not view.sections then return view end
    local rows={}
    for _,section in ipairs(view.sections) do
        for _,item in ipairs(section.rows) do rows[#rows+1]=item end
    end
    return rows
end
local function has(rows,label)
    for _,r in ipairs(rows) do if r.title==label or r.label==label or r.text==label then return true end end
end
local function tap(rows,label)
    for _,r in ipairs(rows) do if r.title==label or r.label==label or r.text==label then assert(r.on_tap,label)();return end end
    error("missing UI action: "..label)
end
assert(loadfile(dir.."init.lua"))()(api)
assert(screens.studio.where[1]=="library" and screens.preferences.where[1]=="settings")
assert(has(page("projects"),"You don’t have any projects yet."))
tap(page("projects"),"Create a character")
assert(native_input.title=="Initial name (optional)" and native_input.label=="Continue" and not native_input.multiline)
assert(seq==0 and #library==0) -- Cancel before reaching the workflow picker.
dialog("   ")
assert(seq==0 and #library==0) -- Cancel the workflow picker without creating.
assert(dialog[1].sublabel=="Start with a rough draft, then revise it." and dialog[2].sublabel~="")
tap(dialog,"Quick sketch")
local provisional=active
assert(data[provisional].title=="Untitled character project" and not data[provisional].data.project.card.name)
assert(has(page("projects"),"Untitled character project"))
tap(page("publish",{id=provisional}),"Save Character Card");confirmed()
assert(#library==0) -- The project title is not accepted as a publishable name.
tap(page("card",{id=provisional}),"Name");dialog("North Beacon")
eq(data[provisional].title,"Untitled character project") -- No public session rename API.
assert(has(page("projects"),"North Beacon") and has(page("studio"),"North Beacon"))
assert(not has(page("projects"),"Untitled character project"))
eq(page("project",{id=provisional})[1].title,"North Beacon")
assert(api.sessions.delete(provisional));active=nil
local connections=api.connections.list
api.connections.list=function()return {{id="local",name="Local"},{id="other",name="Other"}} end
tap(page("studio"),"Create a character");dialog("");tap(dialog,"Guided conversation")
assert(not active and #dialog==2 and dialog[1].checked)
tap(dialog,"Other");assert(data[active].connection_id=="other" and #library==0)
assert(api.sessions.delete(active));active=nil
api.connections.list=function()return {} end
tap(page("studio"),"Create a character");dialog("");tap(dialog,"Quick sketch")
assert(not active and #library==0)
confirmed();assert(data[active].connection_id==nil and #library==0)
assert(api.sessions.delete(active));active=nil
api.connections.list=connections
local defaults=screens.preferences.build({params={}})
assert(defaults.sections[1].text=="New project defaults" and defaults.sections[2].text=="Models and language")
tap(page("preferences",{}),"AI suggestions")
assert(#dialog==3 and dialog[1].checked and dialog[3].sublabel=="Discuss ideas; edit the draft yourself.")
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
local notice="Review this suggestion in Menu → Review."
local function shown(id,swipe)
    local read=api.sessions.get_data
    api.sessions.get_data=function()error("opened a project from the display hook")end
    local result=hooks.display({role="assistant",message_id=id,swipe_id=swipe},messages[id].content)
    api.sessions.get_data=read
    return result
end
eq(shown("m",2),messages.m.content.."\n\n"..notice)
eq(shown("m",1),messages.m.content)
events["chat.opened"]{path="path"}
eq(shown("m",2),messages.m.content.."\n\n"..notice)
-- Leaving a playtest restores its author session without another chat.opened.
local test_session=api.sessions.create{profile="playtest"}
api.sessions.open(test_session.id);events["chat.opened"]{path="playtest"}
eq(shown("m",2),messages.m.content)
api.sessions.open(sid)
eq(shown("m",2),messages.m.content.."\n\n"..notice)
for _,r in ipairs(proposal()) do if r.items then
    for _,choice in ipairs(r.items) do if choice.value=="edit" then r.set(choice.value) end end
end end
eq(native_input.label,"Apply to draft");assert(native_input.multiline and #draft().pending==1 and not draft().card.first_mes)
messages.m.swipe_id=1;assert(not has(proposal(),"Apply to draft") and proposal()[1].subtitle=="The source reply changed" and has(proposal(),"Reject"))
local invalid=proposal();assert(invalid[#invalid].title=="Reject" and invalid[#invalid].primary)
messages.m.swipe_id=2;draft().card.first_mes="Independent edit"
assert(has(proposal(),"Current text") and has(proposal(),"Independent edit") and not has(proposal(),"Apply to draft") and proposal()[1].subtitle=="The draft has changed")
draft().card.first_mes=nil
messages.m.swipe_id=2;tap(proposal(),"Apply to draft");assert(#draft().pending==0)
eq(shown("m",2),messages.m.content)
eq(draft().card.first_mes,"Who's there?");assert(#library==0)
tap(page("publish",{id=sid}),"Save Character Card");assert(#library==0);confirmed()
assert(#library==1 and library[1].data.first_mes=="Who's there?")
eq(page("project",{id=sid})[1].subtitle,"Saved to the Library")
assert(has(page("publish",{id=sid}),"To export, find Mira under Library → Characters and choose Export Card from its menu."))
do
    local old,call=api.has,nil
    api.has=function(flag) return flag=="library.actions" end
    api.library.open=function(...) call={...};return true end
    local target,page_with_actions=draft().target.id,page("publish",{id=sid})
    for label,action in pairs({["View Card"]="view",["Edit Card"]="edit",["Export Card"]="export"}) do
        tap(page_with_actions,label);eq(call,{"characters",target,action})
    end
    api.has,api.library.open=old,nil
end
local character_fields=page("card",{id=sid})
assert(character_fields[2].title=="Name" and character_fields[3].title=="Description" and character_fields[4].title=="First message")
tap(character_fields,"Name");assert(not native_input.multiline and native_input.label=="Save to draft")
tap(character_fields,"Description");assert(native_input.multiline and native_input.label=="Save to draft")
send_code=true;assert(not tools.propose.available({session_id=sid}))
events["generation.started"](e);messages.m.content="Sounds good.\n```proposal\n{\"test\":1}\n```"
events["generation.finished"]({path="path",generation_id=42,status="done",message_id="m"})
assert(#draft().pending==1 and draft().pending[1].field=="description")
eq(shown("m",2),"Sounds good.\n\n"..notice)
eq(hooks.display({role="assistant",message_id="m",swipe_id=1},messages.m.content),messages.m.content)
eq(hooks.display({role="assistant",message_id="m",swipe_id=2},"Broken JSON"),"Broken JSON")
tap(page("proposal",{id=sid,proposal=draft().pending[1].id}),"Apply to draft")
eq(shown("m",2),"Sounds good.")
eq(page("project",{id=sid})[1].subtitle,"Draft changes not saved to the Library")
library[1].revision="7"
tap(page("publish",{id=sid}),"Save Character Card");confirmed()
eq(draft().card.description,"An archivist.");assert(not library[1].data.description)
tap(page("publish",{id=sid}),"Save a copy");confirmed()
assert(#library==2 and library[2].data.description=="An archivist.")
actions.project.run({});eq(opened,{id="project",params={id=sid}})
local menu=menus.project.build({},{quick={},sections={}});assert(menu.quick[1].id=="character_studio.project")
draft().notes="PRIVATE";draft().brief="An archivist solving a mystery."
assert(not profiles.author.instructions({id=sid}):find("PRIVATE",1,true))
tap(page("project",{id=sid}),"Test Mira");assert(active~=sid)
assert(not tools.propose.available({session_id=active}))
assert(not profiles.playtest.instructions({id=active}):find("PRIVATE",1,true))
assert(not profiles.playtest.instructions({id=active}):find(draft().brief,1,true))
assert(data[active].initial_message=="Who's there?")
api.sessions.open(sid)
local previous=draft().playtest_id
local function replace_playtest()
    tap(page("project",{id=sid}),"Test Mira")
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
for _,r in ipairs(page("proposal",{id=sid,proposal=proposal_id})) do if r.items then
    for _,it in ipairs(r.items) do if it.value=="edit" then r.set(it.value) end end
end end
tap(page("entry",{id=sid}),"Entry text");dialog("The castle has eight doors.")
assert(not next(draft().lore))
tap(page("entry",{id=sid}),"Apply to draft")
assert(#draft().pending==0)
tap(page("publish",{id=sid}),"Save Lorebook");confirmed();dialog("Aster lore")
assert(draft().lore_target and library[3].data.entries["0"].content=="The castle has eight doors.")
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
local pages=page("card",{id=sid});assert(has(pages,"Nickname") and not has(pages,"Tags"))
tap(pages,"Nickname");dialog("Beacon")
eq(draft().card.nickname,"Beacon")
for _,it in ipairs(pages) do if it.set then it.set(2) end end
tap(page("card",{id=sid}),"Alternate greetings")
local editor=page("greetings",{id=sid});tap(editor,"Greeting 2");tap(dialog,"Edit");dialog("Another place.\n\nIt is late.")
tap(page("greetings",{id=sid}),"Keep changes")
eq(draft().card.alternate_greetings,{"At the window.\n\nKnock, knock.","Another place.\n\nIt is late."})
-- Templates are actual per-turn instructions, not a cosmetic display.
local P=dofile(dir.."templates.lua")(api)
local function author()return profiles.author.instructions({id=sid}) end
local function edit_template(id,key,value)
    tap(page("template",{id=id,key=key}),"Edit template")
    if value~=nil then dialog(value) end
end
local function contains(str,s) return str:find(s,1,true)~=nil end
local function reset_template(id,key)
    if key then tap(page("template",{id=id,key=key}),"Reset template")
    else tap(page("templates",{id=id}),"Reset all templates") end
end
draft().opts.instructions="PRESERVE_EXTRA_INSTRUCTIONS"
local baseline=author()
edit_template(nil,"author") -- cancel without accepting
eq(author(),baseline)
edit_template(nil,"author","Default coach for [[character]] in [[language]] using [[style]].")
assert(contains(author(),"Default coach for Mira in the writer's language using profile."))
edit_template(sid,"author","Project coach for [[character]].")
assert(contains(author(),"Project coach for Mira.") and not contains(author(),"Default coach"))
edit_template(nil,"author","Updated global coach")
assert(contains(author(),"Project coach for Mira."))
edit_template(sid,"author","[[unknown]]")
assert(contains(author(),"Project coach for Mira."))
assert(not P.valid(string.rep("x",4097)));assert(not P.valid("[[broken"))
assert(not P.valid("  "));assert(not P.valid("x]]"));assert(not P.valid("abc"..string.char(0)))
draft().card.name="100% [[language]]"
assert(contains(author(),"Project coach for 100% [[language]]."))
draft().card.name="Mira"
local large=P.render("author",{opts={},card={name=string.rep("é",5000)}},{author=string.rep("[[character]]",300)})
assert(#large<=8192 and large:sub(-3)=="…")
edit_template(sid,"guided","Guided interview marker.")
edit_template(sid,"quick","Quick sketch marker.")
edit_template(sid,"profile","Compact profile marker.")
edit_template(sid,"prose","Prose marker.")
edit_template(sid,"mixed","Mixed marker.")
assert(contains(author(),"Guided interview marker.") and contains(author(),"Compact profile marker."))
local before_switch=cp(draft())
assert(not has(page("preferences",{}),"Creation mode"))
tap(page("preferences",{id=sid}),"Creation mode")
assert(dialog[2].checked and not dialog[1].checked and dialog[1].sublabel and dialog[2].sublabel)
tap(dialog,"Quick sketch")
assert(draft().opts.workflow=="quick" and active==sid)
before_switch.opts.workflow="quick";before_switch.updated_at=draft().updated_at
eq(draft(),before_switch)
draft().opts.format="mixed"
assert(contains(author(),"Quick sketch marker.") and contains(author(),"Mixed marker.") and not contains(author(),"Guided interview marker."))
draft().opts.format="prose";assert(contains(author(),"Prose marker."))
tap(page("preferences",{id=sid}),"Creation mode")
assert(dialog[1].checked and not dialog[2].checked)
tap(dialog,"Guided conversation")
assert(draft().opts.workflow=="guided" and active==sid)
draft().opts.format="profile"
assert(contains(author(),"Only the writer can apply") and contains(author(),"PRESERVE_EXTRA_INSTRUCTIONS") and contains(author(),"Use the proposal tool"))
send_code=true;assert(contains(author(),"fenced proposal JSON"));send_code=false
local nsend=0
api.chat.send=function(txt) nsend=nsend+1;send_code=txt;return true end
local preview=page("prompt_preview",{id=sid})
local shown={};for _,row in ipairs(preview) do shown[#shown+1]=row.title or "" end
local visible=table.concat(shown,"\n")
assert(contains(visible,"Project coach for Mira.") and contains(visible,"Only the writer can apply") and not contains(visible,draft().notes))
assert(has(page("prompt_preview",{key="quick"}),"Example values are used outside a project.") and nsend==0)
edit_template(sid,"critique","Please critique [[character]]'s voice.")
tap(page("publish",{id=sid}),"Ask for a critique");eq(send_code,"Please critique Mira's voice.");eq(nsend,1)
send_code=false
edit_template(sid,"playtest","Play [[character]] as a stage narrator.")
replace_playtest();confirmed();local testid=active
assert(contains(profiles.playtest.instructions({id=testid}),"Play Mira as a stage narrator."))
api.sessions.open(sid)
edit_template(sid,"playtest","Changed after the snapshot")
assert(not contains(profiles.playtest.instructions({id=testid}),"Changed after"))
reset_template(sid,"author");assert(contains(author(),"Project coach for Mira."));confirmed()
assert(contains(author(),"Updated global coach"))
reset_template(sid);confirmed()
assert(contains(author(),"Updated global coach") and not contains(author(),"Guided interview marker."))
reset_template(nil);confirmed()
eq(author(),baseline)
assert(draft().opts.instructions=="PRESERVE_EXTRA_INSTRUCTIONS" and nsend==1)
-- The preset selection is scoped and only augments creative instructions.
-- Old drafts remain Balanced even if the global default changes.
tap(page("preferences",{}),"Writing preset");tap(dialog,"Creative freedom")
eq(stores.preset,"creative");eq(author(),baseline)
tap(page("preferences",{id=sid}),"Writing preset");tap(dialog,"Literary")
assert(contains(author(),"Develop layered motivations") and contains(author(),"Only the writer can apply"))
assert(contains(author(),"PRESERVE_EXTRA_INSTRUCTIONS"))
tap(page("preferences",{id=sid}),"Writing preset");tap(dialog,"Concise")
assert(contains(author(),"compact, high-information fields") and not contains(author(),"Develop layered motivations"))
tap(page("preferences",{id=sid}),"Writing preset");tap(dialog,"Creative freedom")
assert(contains(author(),"unconventional fictional characters") and contains(author(),"Only the writer can apply"))
tap(page("preferences",{id=sid}),"Writing preset");tap(dialog,"Balanced")
eq(author(),baseline)
draft().opts.preset="invalid_from_old_data";eq(author(),baseline)
draft().opts.preset=nil
tap(page("preferences",{}),"Writing preset");tap(dialog,"Balanced")
eq(stores.preset,"balanced")
-- Guidance, templates and proposal method are distinct. Opening a selector
-- or editor without accepting does not change defaults or the current draft.
local preferences={id=sid}
local unchanged=cp(draft())
tap(page("preferences",preferences),"Card style")
assert(dialog[2].checked and dialog[1].sublabel and dialog[2].sublabel and dialog[3].sublabel)
eq(draft(),unchanged)
tap(dialog,"Prose")
assert(draft().opts.format=="prose" and contains(author(),"Card style: prose"))
tap(page("preferences",preferences),"Card style");tap(dialog,"Profile")
tap(page("preferences",{}),"AI suggestions");tap(dialog,"Advice only")
eq(stores.method,"manual");eq(author(),baseline)
tap(page("preferences",{}),"AI suggestions");tap(dialog,"Automatic")
tap(page("preferences",preferences),"AI suggestions");tap(dialog,"Advice only")
assert(draft().opts.method=="manual" and stores.method=="auto" and contains(author(),"Proposals are disabled"))
assert(not tools.propose.available({session_id=sid}))
tap(page("preferences",preferences),"AI suggestions");tap(dialog,"Text proposals")
assert(contains(author(),"fenced proposal JSON") and not contains(author(),"Use the proposal tool"))
tap(page("preferences",preferences),"AI suggestions");tap(dialog,"Automatic")
for _,r in ipairs(page("preferences",preferences)) do
    if r.text=="Extra writing guidance" then assert(r.subtext=="Added to the writing prompt.") end
    if r.text=="Prompt templates" then assert(r.subtext=="Replace base prompts for this project.") end
end
tap(page("preferences",preferences),"Extra writing guidance")
eq(author(),baseline)
dialog("Test a quieter voice.")
assert(contains(author(),"Writer's directions: Test a quieter voice."))
tap(page("preferences",preferences),"Clear extra guidance")
assert(confirmed and contains(author(),"Writer's directions: Test a quieter voice."))
confirmed()
assert(draft().opts.instructions=="" and not contains(author(),"Writer's directions:"))
tap(page("preferences",preferences),"Extra writing guidance");dialog("PRESERVE_EXTRA_INSTRUCTIONS")
eq(author(),baseline)
tap(page("preferences",preferences),"Prompt templates")
eq(opened,{id="templates",params=preferences})
tap(page(opened.id,opened.params),"Preview writing prompt")
eq(opened,{id="prompt_preview",params=preferences})
-- Draw the home without walking every private transcript.
local listing=api.sessions.list;api.sessions.list=function()error("home enumerated every project")end
assert(has(page("studio"),"Mira") and has(page("studio"),"Recent projects"))
api.sessions.list=listing
tap(page("studio"),"All projects");assert(has(page(opened.id),"Mira"))
assert(not has(page("preferences",{}),"Clear extra guidance"))
assert(not has(page("template",{id=sid,key="author"}),"Reset template"))
assert(not has(page("templates",{id=sid}),"Reset all templates"))
assert(has(page("project",{id=sid}),"Test Mira"))
local model=menus.project.build({},{quick={},sections={}})
assert(#model.quick==1 and model.quick[1].id=="character_studio.project")
local oldtext=string.rep("古い文。\n",105).."MIDDLE_OLD"..string.rep("ancien ",70)
local newtext=string.rep("Novo trecho. ",110).."MIDDLE_NEW"..string.rep("後半",150)
draft().card.scenario=oldtext
local temp=M.proposal(draft(),{kind="card",field="scenario",value=newtext})
M.queue(draft(),temp,{message="m"})
model=menus.project.build({},{quick={},sections={}})
assert(#model.quick==2 and model.quick[2].id=="character_studio.review")
actions.review.run();eq(opened,{id="proposal",params={id=sid,proposal=draft().pending[1].id}})
local second=M.proposal(draft(),{kind="card",field="description",value=string.rep("abcdef ",37).."abc"})
M.queue(draft(),second,{message="m"})
actions.review.run();eq(opened,{id="review",params={id=sid}})
local brief=page("proposal",{id=sid,proposal=second.id})
assert(has(brief,second.value))
for _,row in ipairs(brief) do for _,choice in ipairs(row.items or {}) do assert(choice.label~="Next") end end
table.remove(draft().pending)
for _,field in ipairs({"name","nickname"}) do
    local named=M.proposal(draft(),{kind="card",field=field,value="Aster"})
    M.queue(draft(),named,{message="m",swipe=messages.m.swipe_id,
        fingerprint=M.fingerprint(messages.m.content)})
    for _,r in ipairs(page("proposal",{id=sid,proposal=named.id})) do if r.items then
        for _,choice in ipairs(r.items) do if choice.value=="edit" then r.set(choice.value) end end
    end end
    assert(native_input.label=="Apply to draft" and not native_input.multiline)
    assert(draft().pending[#draft().pending].value=="Aster" and draft().card[field]~="Aster")
    table.remove(draft().pending)
end
assert(has(page("publish",{id=sid}),"Pending proposals"))
local saved,proposed={},{}
for pg=1,500 do
    local r=page("proposal",{id=sid,proposal=draft().pending[1].id});local next_page
    local side
    for _,it in ipairs(r) do
        if it.title=="Current text" then side=saved
        elseif it.title=="Proposed edit" then side=proposed
        elseif not it.title or it.title:match("^%d+ / %d+$") then side=nil
        elseif side then side[#side+1]=it.title end
        if it.items then
            for _,opt in ipairs(it.items) do if opt.label=="Next" then next_page=function() it.set(opt.value) end end end
        end
    end
    if not next_page then break end
    opened=nil;next_page()
    eq(opened,{id="proposal",params={id=sid,proposal=draft().pending[1].id}})
end
eq(table.concat(saved),oldtext);eq(table.concat(proposed),newtext)
draft().pending={}
local fields=page("publish",{id=sid});for _,f in ipairs(fields) do
    if f.title=="Name" then assert(f.value:find("Required",1,true)) end
    if f.title=="First message" then assert(f.value:find("Optional",1,true)) end
end
-- Entry fields are independent, and leaving without Save entry never commits a partial draft.
local function editentry(k,v) tap(page("entry",{id=sid}),k);dialog(v) end
tap(page("lore",{id=sid}),"Add entry");editentry("Entry name","Unsaved");assert(not draft().lore["1"])
tap(page("lore",{id=sid}),"Add entry");editentry("Entry name","Guard tower");editentry("Entry text","The staircase is dark.")
tap(page("entry",{id=sid}),"Save entry");assert(not draft().lore["1"])
editentry("Trigger words","tower");tap(page("entry",{id=sid}),"Save entry")
assert(draft().lore["1"].comment=="Guard tower")
local original=draft().lore_target.id
library[3].revision="someone_edited"
tap(page("publish",{id=sid}),"Save Lorebook");confirmed();assert(draft().lore_target.id==original)
confirmed();dialog("Recovered copy")
assert(#library==4 and draft().lore_target.id~=original and library[3].revision=="someone_edited")
assert(library[4].data.entries["1"].content=="The staircase is dark." and not library[3].data.entries["1"])
table.remove(library,4) -- The destination was removed by another editor.
tap(page("lore",{id=sid}),"Guard tower");editentry("Entry text","A lamp burns.");tap(page("entry",{id=sid}),"Save entry")
tap(page("publish",{id=sid}),"Save Lorebook");confirmed();confirmed();dialog("Replacement book")
assert(library[4].data.entries["1"].content=="A lamp burns." and library[3].revision=="someone_edited")
tap(page("preferences",{id=sid}),"Delete project");confirmed()
assert(not data[sid] and #library==4)
print("Character Studio: independent project, proposal and native-flow contracts passed")

-- A player Persona is a native Library item, never a character in disguise.
-- Older hosts can still use card projects without displaying an unusable route.
assert(not has(page("studio"),"Personas"))
api.has=function(name) return name=="library.personas" end
tap(page("preferences",{}),"Writing preset");tap(dialog,"Faithful adaptation")
tap(page("studio"),"Personas");tap(dialog,"Create a Persona");dialog("Harbor writer");tap(dialog,"Quick sketch")
local pid=active
local function persona() return data[pid].data.project end
local function view(screen,extra) return page(screen,extra or {id=pid}) end
assert(persona().kind=="persona" and data[pid].profile=="author" and persona().opts.preset=="adaptation")
assert(has(view("project"),"Persona") and not has(view("project"),"Test Harbor writer") and not has(view("project"),"Lorebook"))
assert(has(view("persona"),"Description") and not has(view("persona"),"First message"))
assert(not has(view("preferences"),"Playtest connection"))
assert(not M.edit(persona(),"scenario","out of scope"))
assert(not M.proposal(persona(),{kind="lore",title="pier",keys={"x"},content="x"}))
for _,args in ipairs({{kind="card",field="name"},{kind="persona",field="first_mes"}}) do
    args.value="discard";assert(not M.proposal(persona(),args))
end
send_code=false
local pe={path="persona_session",generation_id=65,session_id=pid}
local pinstructions=profiles.author.instructions({id=pid,trigger="send"})
assert(pinstructions:find("name, description",1,true) and not pinstructions:find("Editable card fields",1,true))
assert(pinstructions:find("When adapting a supplied character or setting",1,true))
events["generation.started"](pe)
assert(tools.propose.run({kind="persona",field="description",value="I chart the harbor."},pe):find("staged"))
messages.player={id="player",role="assistant",content="A suggestion for your Persona."}
events["generation.finished"]({path=pe.path,generation_id=65,status="done",message_id="player"})
assert(#persona().pending==1 and not persona().card.description)
tap(view("proposal",{id=pid,proposal=persona().pending[1].id}),"Apply to draft")
local n=#library;assert(persona().card.description=="I chart the harbor.")
tap(view("publish"),"Save Persona");assert(#library==n);confirmed()
local record=library[#library];assert(#library==n+1 and record.id:find("^personas") and record.data.description=="I chart the harbor.")
assert(not record.data.first_mes and not record.data.active)
assert(has(view("publish"),"Find Harbor writer under Library → Personas."))
do
    local old,call=api.has,nil
    api.has=function(flag) return flag=="library.actions" or old(flag) end
    api.library.open=function(...) call={...};return true end
    local page_with_actions=view("publish")
    tap(page_with_actions,"Open");eq(call,{"personas",record.id,"view"})
    tap(page_with_actions,"Edit Persona");eq(call,{"personas",record.id,"edit"})
    assert(not has(page_with_actions,"Export Card") and not has(page_with_actions,"Export Persona"))
    local legacy=api.has
    api.has=function(flag) return flag=="library.personas.export" or legacy(flag) end
    tap(view("publish"),"Export Persona");eq(call,{"personas",record.id,"export"})
    api.has,api.library.open=old,nil
end
tap(page("studio"),"Personas");tap(dialog,"Revise a Persona");tap(page(opened.id),record.name)
dialog("Revision project");tap(dialog,"Guided conversation");pid=active
assert(persona().target.id==record.id and persona().card.name==record.data.name)
eq(view("project")[1].title,"Revision project") -- Preserve explicit project titles.
tap(view("preferences"),"Creation mode");tap(dialog,"Quick sketch")
assert(persona().opts.workflow=="quick" and active==pid and persona().target.id==record.id)

tap(view("persona"),"Description");dialog("A lamplighter.")
tap(view("publish"),"Save Persona");confirmed();assert(record.data.description=="A lamplighter." and #library==n+1)
record.revision="external";record.data.description="External edit"
tap(view("persona"),"Description");dialog("Draft to keep")
tap(view("publish"),"Save Persona");confirmed()
assert(record.data.description=="External edit" and persona().card.description=="Draft to keep")
tap(view("publish"),"Save a copy");confirmed();assert(#library==n+2 and library[#library].data.description=="Draft to keep")
-- Providers without tools still see a persona-shaped example, not a card.
send_code=true;pinstructions=profiles.author.instructions({id=pid,trigger="send"})
assert(pinstructions:find('{"kind":"persona","field":"description"',1,true) and not pinstructions:find('"first_mes"',1,true))
local original_decode=api.json.decode
api.json.decode=function(raw)
    if raw=='{"persona":1}' then return {kind="persona",field="description",value="I repair binding thread."} end
    return original_decode(raw)
end
events["generation.started"](pe)
messages.player.content="A new idea.\n```proposal\n{\"persona\":1}\n```"
events["generation.finished"]({path=pe.path,generation_id=pe.generation_id,status="done",message_id="player"})
assert(#persona().pending==1 and persona().pending[1].kind=="persona")
assert(persona().card.description=="Draft to keep")
print("Character Studio: Persona creation, proposal review, sparse revisions and conflict recovery passed")

-- Rebuilding a smaller collection clamps its saved page as well as its
-- displayed page. Growing it again must not jump back to a now valid stale
-- index. This uses the existing extension-local choices, not a host pager.
local function add_projects(n)
    for i=1,n do
        local s=api.sessions.create{profile="author",title="Fixture "..i}
        api.sessions.set_data(s.id,"project",M.new(s.title,{}))
    end
end
local function page_choice(label)
    for _,r in ipairs(page("projects")) do
        for _,item in ipairs(r.items or {}) do
            if item.label==label then return r.set,item.value end
        end
    end
end
add_projects(15)
for _=1,2 do local go_next,v=page_choice("Next");assert(go_next);go_next(v) end
local _,prior_page=page_choice("Previous");assert(prior_page==2)
local removed={}
for id,s in pairs(data) do if s.profile=="author" and id~=pid then removed[id]=s;data[id]=nil end end
assert(not page_choice("Previous") and not page_choice("Next"))
for id,s in pairs(removed) do data[id]=s end
local _,next_page=page_choice("Next")
assert(next_page==2 and not page_choice("Previous"),"collection must retain the clamped first page after shrink/grow")
for _=1,2 do local go_next,v=page_choice("Next");assert(go_next);go_next(v) end
removed={}
for id,s in pairs(data) do if s.profile=="author" then removed[id]=s;data[id]=nil end end
assert(has(page("projects"),"You don’t have any projects yet.") and not page_choice("Previous"))
for id,s in pairs(removed) do data[id]=s end
local _,after_empty=page_choice("Next")
assert(after_empty==2 and not page_choice("Previous"),"empty collection must reset its saved page")
print("Character Studio: local collection page clamping passed")
