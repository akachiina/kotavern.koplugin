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
