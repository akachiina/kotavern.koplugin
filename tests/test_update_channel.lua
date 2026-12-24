-- A fresh or legacy profile must show the actual effective update channel.
-- The picker changes only the existing setting, never installs anything.
package.loaded["kt/core/i18n"]={t=function(s)return s end}
for _,name in ipairs({"ui/uimanager","device","ui/event","ui/geometry","ui/widget/infomessage",
    "ktui/app_view","kt/files/storage","kt/files/chat_repo","kt/platform/events","kt/platform/extensions",
    "kt/domain/chat_session","kt/platform/ext_sessions","kt/domain/generation","kt/modes/registry",
    "kt/core/constants","kt/core/util","kt/app/groups","ktui/notify","ktui/chat_theme"}) do
    package.loaded[name]={}
end
local shown
package.loaded["ktui/sheets"]={show=function(_,spec)shown=spec end}
local App=require("kt/app/app")
local settings={update_auto_check=false}
local a=setmetatable({state={settings=settings,update_status="checked"}},{__index=App})
local writes,refreshes=0,0
function a:save_setting(k,v) settings[k]=v;writes=writes+1 end
function a:refresh() refreshes=refreshes+1 end
function a:_schedule_update_check() error("Automatic checks disabled") end
a:choose_update_channel()
assert(shown.title=="KOTavern updates")
assert(shown.actions[1].label=="Stable releases" and shown.actions[1].checked)
assert(shown.actions[2].label=="Latest commits" and not shown.actions[2].checked)
assert(settings.update_channel==nil and writes==0 and refreshes==0)
settings.update_channel="dev"
a:choose_update_channel()
assert(not shown.actions[1].checked and shown.actions[2].checked)
assert(a:update_channel_label()=="Commits" and settings.update_channel=="dev" and writes==0)
shown.actions[1].on_tap()
assert(settings.update_channel=="stable" and writes==1 and refreshes==1 and a.state.update_status==nil)
a:choose_update_channel()
assert(shown.actions[1].checked and not shown.actions[2].checked)
print("Update channel: default and legacy selections, explicit save, no automatic installation passed")
