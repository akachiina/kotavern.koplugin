-- Labels are presentation only: imported ST prompts stay untouched and
-- following the default writes no per-chat Persona override.
local translate = {["Main Prompt"]="Translated main", Scenario="Translated scenario"}
package.loaded["kt/core/i18n"]={t=function(s)return translate[s] or s end}
for _,n in ipairs({"ui/uimanager","device","ui/event","ui/geometry","ui/widget/infomessage",
    "ktui/app_view","kt/files/storage","kt/files/chat_repo","kt/platform/events","kt/platform/extensions",
    "kt/platform/ext_sessions","kt/modes/registry","kt/app/groups","kt/core/constants","ktui/notify",
    "libs/libkoreader-lfs","json"}) do package.loaded[n]={} end
local App=require("kt/app/app")
local Export=require("kt/files/export")
local raw={prompts={
    {identifier="main",name="Main Prompt",content="Write {{user}}.",extra="keep"},
    {identifier="scenario",name="A scenario of my own",content="User text"},
    {identifier="third-party",name="Main Prompt",content="Custom"},
},prompt_order={{character_id="100001",order={
    {identifier="third-party"},{identifier="main"},{identifier="scenario",enabled=false},{identifier="missing"}
}}},extensions={unknown="keep"}}
local preset=Export.preset_from_st(raw)
local app=setmetatable({state={editing_preset=preset}}, {__index=App})
assert(not app:ensure_preset_prompts(preset))
local rows=app:prompt_order_items()
assert(#rows==4 and rows[1].name=="Main Prompt" and rows[2].name=="Translated main")
assert(rows[3].name=="A scenario of my own" and not rows[3].enabled and rows[4].name=="missing")
local saved=Export.preset_to_st(preset)
assert(saved.prompts[1].name=="Main Prompt" and saved.prompts[1].content=="Write {{user}}.")
assert(saved.prompts[1].extra=="keep" and saved.extensions.unknown=="keep")
assert(saved.prompts[3].identifier=="third-party" and saved.prompts[3].name=="Main Prompt")
assert(saved.prompt_order[1].order[1].identifier=="third-party" and not saved.prompt_order[1].order[3].enabled)
local S=package.loaded["kt/files/storage"]
local data={active="A",list={{id="A",name="Alba"},{id="B",name="Bia",characters={"card"}}}}
function S.list_personas()return data end
function S.get_active_persona()return data.active end
function S.get_persona(id)for _,p in ipairs(data.list) do if p.id==id then return p end end end
function S.set_active_persona(id)data.active=id end
local shown,meta=nil,{}
package.loaded["ktui/sheets"]={show=function(_,spec)shown=spec end}
package.loaded["kt/files/chat_repo"].update=function(path,fn)
    assert(path=="fixture");fn({header={chat_metadata=meta}})
end
app.state.current_chat_path="fixture"
function app:refresh()end
function app:_close_impersonation()end
function app:_book_mutated()end
app:choose_chat_persona()
assert(shown.actions[1].checked and shown.actions[1].label=="Follow default: Alba")
shown.actions[3].on_tap()
assert(meta.persona_id=="B" and meta.persona=="Bia" and app:_active_persona_name()=="Bia")
app:choose_chat_persona()
assert(not shown.actions[1].checked and shown.actions[3].checked)
shown.actions[1].on_tap()
assert(meta.persona_id==nil and meta.persona==nil and app:_active_persona_name()=="Alba")
assert(app:_persona_for_character("card")=="B" and app:_persona_for_character("other")=="A")
app:show_persona_actions(data.list[2])
assert(shown.actions[1].label=="Edit" and shown.actions[2].label=="Use as default Persona")
shown.actions[2].on_tap()
assert(data.active=="B" and meta.persona_id==nil and app:_active_persona_name()=="Bia")
app.state.extension_session={owner="test"}
assert(app:_active_persona()==nil and app:_active_persona_name(true)==nil)
app.state.extension_session=nil
data.active=nil
assert(app:default_persona_choice(data)=="Follow default (none set)" and app:_active_persona()==nil)
assert(app:_active_persona_name()=="You" and app:_active_persona_name(true)==nil)
data.active="A";data.list[1].name="You"
assert(app:_active_persona_name()=="You" and app:_active_persona_name(true)=="You")
print("Preset labels, ST field preservation and default Persona selection passed")
