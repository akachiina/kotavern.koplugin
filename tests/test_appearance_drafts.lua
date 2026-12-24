-- Opening and editing a draft neither writes data nor changes the live look.
-- Use real App controller and schema; fake storage and UI only.
package.loaded["kt/core/i18n"]={t=function(s)return s end}
for _,n in ipairs({"ui/uimanager","device","ui/event","ui/geometry","ui/widget/infomessage","ktui/app_view",
    "kt/files/chat_repo","kt/platform/extensions","kt/platform/ext_sessions","kt/modes/registry","kt/app/groups",
    "kt/core/constants","kt/platform/ext_api","kt/files/images","kt/platform/events"}) do package.loaded[n]={} end
local messages, details = {},{}
local chat_meta, write_chat = {},true
package.loaded["kt/files/chat_repo"].update=function(_,fn)
    if not write_chat then return false end
    return fn({header={chat_metadata=chat_meta}}) ~= false
end
package.loaded["ktui/notify"]={toast=function(s) messages[#messages+1]=s end}
package.loaded["ktui/screens/appearance"]={open_details=function(_,kind,id)details={kind,id} end}
local chat,book,fail,writes={{id="personal",name="My chat",theme={name="My chat",colors={ai_panel="#aaaaaa"}}}},
    {{id="book",name="My book",theme={name="My book",labels={chapter="Chapter"}}}},false,0
package.loaded["kt/files/storage"]={list_chat_themes=function()return chat end,list_book_themes=function()return book end,
    save_chat_themes=function(items)if fail then return false end;chat=items;writes=writes+1;return true end,
    save_book_themes=function(items)if fail then return false end;book=items;writes=writes+1;return true end,
    save_settings=function()return not fail end}
local App=require("kt/app/app")
local state={page="settings_appearance",settings={bubble_theme_id="personal",book_theme_id="book"},
    current_chat_path="fixture.jsonl",in_chat_context=true}
local app=setmetatable({state=state},{__index=App})
function app:refresh()end
function app:navigate(page,extra)state.page=page;for k,v in pairs(extra or {})do state[k]=v end end
function app:go_back()state.page="settings_appearance" end
function app:refresh_bubble_theme()self.chat_refresh=(self.chat_refresh or 0)+1 end
function app:refresh_book_theme()self.book_refresh=(self.book_refresh or 0)+1 end
assert(app:appearance_open_editor("chat","chat"));local d=state.appearance_draft
assert(d.copy and not d.id and d.theme.colors.ai_panel=="#aaaaaa" and writes==0)
app:edit_chat_theme_key("colors.ai_panel","#333333")
assert(app:chat_look().colors.ai_panel=="#333333" and chat[1].theme.colors.ai_panel=="#aaaaaa")
app:appearance_draft_reset("colors.ai_panel");assert(app:chat_look().colors.ai_panel=="")
app:appearance_draft_cancel();assert(not state.appearance_draft and #chat==1 and writes==0)
assert(app:appearance_open_editor("chat","global","builtin:balloons"));d=state.appearance_draft
assert(d.copy and not d.id and d.theme.style=="balloons")
app:appearance_draft_set("name","Created");app:appearance_draft_set("colors.user_panel","#123456")
fail=true;assert(not app:appearance_draft_save() and state.appearance_draft==d and #chat==1)
fail=false;assert(app:appearance_draft_save() and #chat==2 and writes==1 and chat[2].name=="Created")
assert(chat[2].theme.colors.user_panel=="#123456" and not state.appearance_draft and details[2]==chat[2].id)
assert(state.settings.bubble_theme_id=="personal" and not app.chat_refresh)
assert(app:appearance_open_editor("chat","global","personal"));d=state.appearance_draft
assert(d.id=="personal" and not d.copy)
app:appearance_draft_set("show_tokens",true);assert(app:appearance_draft_save())
assert(chat[1].theme.show_tokens==true and #chat==2 and app.chat_refresh==1)
assert(app:appearance_open_editor("book","global","book"));app:set_book_label("chapter","Section")
app:set_book_theme_key("font_size",36);assert(app:book_theme().font_size==36 and book[1].theme.labels.chapter=="Chapter")
assert(app:appearance_draft_apply_book_preset("compact") and app:book_theme().preset=="compact" and app:book_theme().labels.chapter=="Section")
app:appearance_draft_reset();assert(app:book_theme().labels.chapter=="Section")
assert(app:appearance_draft_save() and book[1].theme.labels.chapter=="Section" and app.book_refresh==1)
write_chat=false
assert(not app:appearance_apply("chat", "builtin:balloons", "chat"))
assert(state.current_chat_bubble_theme_id==nil and chat_meta.bubble_theme_id==nil)
write_chat=true
assert(app:appearance_apply("chat","builtin:balloons","chat"))
assert(state.current_chat_bubble_theme_id=="builtin:balloons" and chat_meta.bubble_theme_id=="builtin:balloons")
assert(app:appearance_follow_default("chat") and chat_meta.bubble_theme_id==nil)
fail=true
assert(not app:appearance_apply("chat","builtin:balloons","global") and state.settings.bubble_theme_id=="personal")
assert(not app:appearance_apply("book","builtin:compact","global") and state.settings.book_theme_id=="book")
fail=false
-- Cover files are copied only on explicit save, not when choosing/canceling.
local dir=os.tmpname();os.remove(dir)
local created=os.execute("mkdir -p "..dir)
assert(created==true or created==0)
local source=dir.."/fixture.png";local file=assert(io.open(source,"wb"));file:write("fixture");file:close()
local store=package.loaded["kt/files/storage"]
store.covers_dir=function()return dir end
function app:choose_file_path(cb)cb(source)end
assert(app:appearance_open_editor("book","global","builtin:default"));app:choose_cover_image()
assert(app:book_theme().cover_image_custom==source and #book==1)
app:appearance_draft_cancel();assert(#book==1)
assert(app:appearance_open_editor("book","global","builtin:default"));app:choose_cover_image()
fail=true;assert(not app:appearance_draft_save() and #book==1 and state.appearance_draft.cover_source==source)
fail=false;assert(app:appearance_draft_save() and #book==2)
local saved=book[2].theme.cover_image_custom;assert(saved~=source)
file=assert(io.open(saved,"rb"));assert(file:read("*a")=="fixture");file:close()
os.remove(saved);os.remove(source);os.execute("rmdir "..dir)
-- Saving away from the editor must not leave an empty editor on Back.
state.page="appearance_chat_edit";state.history={"settings_appearance","appearance_gallery"}
app:_remember_page("appearance_details");assert(#state.history==2)
state.page="settings_appearance"
state.in_chat_context=false;assert(not app:appearance_has_chat())
assert(not app:appearance_apply("chat","personal","chat"))
assert(not app:appearance_apply("book","wrong","global"))
print("Appearance drafts: copies, cancel, colors, failure, persist and scope passed")

-- A chat load must update both live looks even for missing overrides and a
-- selected extension layout. Changing conversation must not change its JSONL.
local theme, picker, ui = {}, nil, package.loaded["ui/uimanager"]
package.loaded["ktui/theme"] = theme
theme.apply_chat_look = function(t) theme.applied = t end
theme.get_base_font_size = function() return state.settings.base_font_size end
theme.MAX_BASE_FONT_SIZE = 32
package.loaded["ui/widget/spinwidget"] = {new=function(_,o) return o end}
ui.show = function(_,widget) picker = widget end
local active_renderer
package.loaded["kt/platform/ext_api"].theme = function() return active_renderer end
package.loaded["kt/modes/registry"].leave = function() end
package.loaded["kt/app/groups"].load = function() end
store.load_chat = function(path)
    return {header={chat_metadata={character_name="Fixture",bubble_theme_id=({
        ["a.jsonl"]="builtin:balloons",["c.jsonl"]="missing",
    })[path],book_theme_id=path=="a.jsonl" and "builtin:compact" or nil}},messages={}}
end
app.refresh_bubble_theme, app.refresh_book_theme = nil, nil
function app:_book_look_changed() end
function app:_close_impersonation() end
function app:_clear_context_inspection() end
state.scroll = {}
for _,item in ipairs({{"a.jsonl","balloons"},{"b.jsonl",chat[1].theme.style},
                       {"c.jsonl","script"},{"a.jsonl","balloons"}}) do
    assert(app:_load_chat_state(nil,item[1]))
    assert(theme.applied.style == (item[2] or "script"), "wrong applied theme for "..item[1])
    assert(state.book_theme_applied.actions_compact==(item[1]=="a.jsonl" or book[1].theme.actions_compact))
end
active_renderer = {look={style="bubbles"}}
assert(app:_load_chat_state(nil,"a.jsonl"));assert(state.chat_theme_applied.style=="bubbles")
active_renderer = nil
assert(app:_load_chat_state(nil,"a.jsonl"));assert(state.chat_theme_applied.style=="balloons")

-- Picker opens on the actual size; opening/canceling does not pin an
-- inherited font. Restoring the app size remains dynamic across app changes.
state.settings.base_font_size=22
assert(app:appearance_open_editor("chat","global","personal"))
local before_writes=writes
app:prompt_chat_font_size();assert(picker.value==22 and state.appearance_draft.theme.font_size==0)
picker.callback({value=23});assert(state.appearance_draft.theme.font_size==23)
state.settings.base_font_size=24;app:prompt_chat_font_size();assert(picker.value==23)
picker.extra_callback();app:prompt_chat_font_size()
assert(picker.value==24 and state.appearance_draft.theme.font_size==0 and writes==before_writes)
app:appearance_draft_set("font_size",64);app:prompt_chat_font_size()
assert(picker.value==64 and picker.value_max>=64)
-- Direct Home uses the same appearance cleanup as regular navigation and
-- must leave no draft, preview or history when called from either editor.
app.navigate=nil
package.loaded["kt/platform/diag"]={set=function() end,note=function() end}
package.loaded["ktui/kthtml"]={free_all=function() end}
package.loaded["kt/modes/registry"].navigating=function() end
local released=0
package.loaded["ktui/screens/appearance"].clear=function() released=released+1 end
package.loaded["ktui/gifanim"]={stop_all=function() end}
function app:refresh_characters() end
function app:refresh_chats_index() end
for i,kind in ipairs({"chat","book"}) do
    assert(app:appearance_open_editor(kind,"global",kind=="chat" and "personal" or "book"))
    app:appearance_draft_set("name","Unsaved name")
    state.editing_book_theme_id, state.editing_theme_id, state.in_chat_context="book","personal",true
    app:show_dashboard()
    assert(not state.editing_book_theme_id and not state.editing_theme_id and not state.in_chat_context)
    assert(state.page=="dashboard" and not state.appearance_draft and #state.history==0 and released==i)
    assert(writes==before_writes and chat[1].name~="Unsaved name" and book[1].name~="Unsaved name")
end
print("Loaded chat looks, direct Home draft cleanup and inherited font picker passed")

-- Creating (rather than reopening) a conversation must also drop both
-- overrides, without reading the already-built chat back from disk.
store.create_chat = function() return {id="new",path="new.jsonl"} end
package.loaded["kt/modes/registry"].open = function() end
package.loaded["kt/platform/events"].emit = function() end
function app:_cancel_generation() end
function app:_persona_for_character() end
state.current_chat_bubble_theme_id="builtin:balloons"
state.current_chat_book_theme_id="builtin:compact"
app:_start_new_chat(nil,"Fixture",{id="mock"},{},"new","")
assert(not state.current_chat_bubble_theme_id and not state.current_chat_book_theme_id)
assert(state.chat_theme_applied.style==(chat[1].theme.style or "script"))

-- Returning from the gallery opened from the App tab restores that tab,
-- while a gallery opened from List or Book keeps its respective origin.
app.go_back=nil
for _,tab in ipairs({"app","chat","book"}) do
    state.page="appearance_gallery"
    state.history={"dashboard","settings","settings_appearance"}
    state.appearance_tab=tab=="book" and "chat" or "book"
    state.appearance_gallery_origin_tab=tab
    app:go_back()
    assert(state.page=="settings_appearance" and state.appearance_tab==tab)
    assert(state.appearance_gallery_origin_tab==nil)
end
state.page="appearance_gallery"
state.appearance_gallery_origin_tab="app"
state.history={"dashboard","settings"}
app:go_back()
assert(state.page=="settings" and not state.appearance_gallery_origin_tab)
print("Appearance: gallery Back preserves source tab, direct exit clears origin")
