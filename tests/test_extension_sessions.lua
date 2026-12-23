-- Native KOReader integration fixture. Supply a fresh App, Storage and ExtApi.
local q = ...
local app, storage, ext = q.app,q.storage,q.api
local events, modes = require("kt/platform/events"), require("kt/modes/registry")
local a=ext.build(app,{id="test_writer",dir="."})
local b=ext.build(app,{id="test_observer",dir="."})
assert(a.has("sessions"))
local origin=assert(storage.create_chat("Synthetic character",nil,"Roleplay test"))
app:open_chat_in_list(origin.path)
local origin_connection={id="unsaved_choice",name="Synthetic"}
app.state.current_connection=origin_connection
app.state.pending_image="images/origin-not-sent.png"
app.state.user_scrolled_up=true
local old_page, old_mode = app.state.page, app.state.settings.chat_mode
local called={}
for _,api in ipairs({a,b}) do
    api.hooks.add("prompt.build",function(ctx,data)
        called[api.id]=ctx
        data.blocks[#data.blocks+1]={position="prompt",text=api.id}
    end)
end
assert(a.sessions.register{id="writer",title="Editor",instructions=function(ctx)
    assert(ctx.owner==a.id and ctx.id==ctx.session_id and ctx.profile=="writer")
    return a.sessions.get_data(ctx.id,"instructions","Write notes.")
end})
assert(a.sessions.register{id="test",title="Playtest",instructions="Use the approved draft.",shared_with={b.id}})
assert(not a.sessions.register{id="writer",title="dupe",instructions=""})
assert(not a.sessions.create{title="Invalid",profile="unknown"})
assert(not a.sessions.create{title="Invalid",profile="writer",connection_id="never-existed"})
local count_before=#a.sessions.list("writer")
local doc=assert(a.sessions.create{title="Outline",profile="writer",initial_message="Welcome!"})
local second=assert(a.sessions.create{title="Nested playtest",profile="test"})
local value={text="One"}
assert(a.sessions.set_data(doc.id,"draft",value))
value.text="external edit"
assert(a.sessions.get_data(doc.id,"draft").text=="One")
value=a.sessions.get_data(doc.id,"draft");value.text="second edit"
assert(a.sessions.get_data(doc.id,"draft").text=="One")
assert(a.sessions.set_data(doc.id,"instructions","Own prompt {{char}}"))
assert(a.sessions.set_data(doc.id,"flag",false))
assert(a.sessions.get_data(doc.id,"flag",true)==false)
assert(not b.sessions.open(doc.id) and not b.sessions.get_data(doc.id,"draft") and #b.sessions.list()==0)
assert(#a.sessions.list("writer")==count_before+1)
assert(a.sessions.open(doc.id))
assert(app.state.page=="chat" and modes.current(app).id=="list" and app.state.settings.chat_mode==old_mode)
local writer_path=app.state.current_chat_path
assert(app.state.pending_image==nil and app.state.current_connection==nil)
assert(a.sessions.current().id==doc.id and b.sessions.current()==nil and not app.state.current_character_file)
assert(app.state.messages[1].content=="Welcome!")
assert(not b.chat.send("Foreign request") and not b.chat.set_metadata("extra","foreign"))
assert(not a.modes.select("book"))
local messages=assert(app:_build_api_messages(app.state.messages,nil,false,"normal"))
assert(#messages==3 and messages[1].content=="Own prompt {{char}}" and messages[2].content==a.id and messages[3].content=="Welcome!")
assert(called[a.id].session_id==doc.id and not called[b.id])
assert(app:session():add({role="system",name="System",content="Private note, never send"}))
local greeting = app.state.messages[1]
app:hide_message(1)
local filtered = assert(app:_build_api_messages(app.state.messages,nil,false,"normal"))
assert(#filtered==2 and filtered[1].content=="Own prompt {{char}}" and filtered[2].content==a.id)
app:unhide_message(1)
assert(#assert(app:_build_api_messages(app.state.messages,nil,false,"normal"))==3 and not greeting.hidden)
assert(app:session():delete(2))

assert(a.chat.update_messages(function(history) history[1].content="Revised introduction" end))
app.state.pending_image="images/project-not-sent.png"
assert(a.sessions.open(second.id) and a.sessions.current().id==second.id and app.state.pending_image==nil)
assert(not b.chat.metadata("session_data",writer_path) and not b.chat.update_messages(function()error("not allowed")end,writer_path))
assert(b.chat.metadata("session_profile")=="test")
local shared_path=app.state.current_chat_path
local opened=assert(app:_build_api_messages(app.state.messages))
assert(#opened>=2 and called[b.id].session_id==second.id)
app:go_back()
assert(app.state.pending_image=="images/project-not-sent.png")
assert(a.sessions.current().id==doc.id and app.state.messages[1].content=="Revised introduction")
app:go_back()
assert(not b.chat.set_metadata("session_data","wrong",writer_path) and not b.chat.metadata("session_profile",shared_path))
assert(a.sessions.get_data(doc.id,"draft").text=="One")
assert(not a.sessions.current() and app.state.current_chat_path==origin.path and app.state.page==old_page)
assert(app.state.settings.chat_mode==old_mode)
assert(app.state.pending_image=="images/origin-not-sent.png" and app.state.current_connection==origin_connection and app.state.user_scrolled_up)
assert(a.sessions.open(doc.id) and a.sessions.get_data(doc.id,"draft").text=="One")
assert(a.sessions.close())
assert(not b.sessions.delete(doc.id) and a.sessions.delete(doc.id) and not a.sessions.open(doc.id))
assert(a.sessions.delete(second.id))
ext.drop(a.id)
assert(not a.sessions.create{title="Stale",profile="writer"})
print("PASS native extension sessions: JSONL, detached values, opaque ownership, isolated prompt, List, nested return, stale API")
