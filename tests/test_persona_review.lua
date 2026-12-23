-- Exercise the native review callbacks without a screen or an AI endpoint.
local function class(v)
    v=v or {}
    function v:new(o) return setmetatable(o or {},{__index=self}) end
    function v:extend(o) return self:new(o) end
    return v
end
package.loaded["ui/widget/container/inputcontainer"]=class()
package.loaded["ui/widget/inputdialog"]=class{getInputText=function(self)return self.input end}
package.loaded["ui/widget/confirmbox"]=class()
package.loaded["ui/uimanager"]={show=function()end,close=function()end,setDirty=function()end}
package.loaded.device={screen={getHeight=function()return 640 end},isAndroid=function()return true end}
package.loaded["ktui/kit"]={u=function(n)return n end}
package.loaded["kt/core/i18n"]={t=function(s)return s end}
for _,name in ipairs({"ui/geometry","ui/gesturerange","ktui/theme","ktui/primitives","ktui/widgets","ktui/icons"}) do package.loaded[name]={} end
local Review=require("ktui/impersonation")
local requests,sent=0,{}
local app={state={settings={impersonation_ask_guidance=false}}}
local fx={valid=function()return true end,path="a",name="Lia",persona_id="lia",generate=function(_,done)
    requests=requests+1;done("done","A suggestion.");return true
end,send=function(v)sent[#sent+1]=v;return true end}
local sheet=Review.show(app,fx)
assert(requests==1 and sheet.stage=="review")
sheet:generate(1);assert(requests==2 and #sheet.draft.replies==2)
sheet.msg_scroll=225;sheet:edit("message")
local dlg=sheet.child;assert(dlg.modal and dlg.allow_newline and not dlg.buttons[1][2].is_enter_default)
dlg.input="unsaved";dlg.buttons[1][1].callback();assert(sheet.msg_scroll==225 and sheet.draft.replies[2]=="A suggestion.")
sheet:edit("message");dlg=sheet.child;dlg.input="Sim.";dlg.buttons[1][2].callback()
assert(sheet.msg_scroll==0 and sheet.draft.replies[2]=="Sim." and #sent==0)
Review.close(app);sheet=Review.show(app,fx);assert(requests==2 and sheet.draft.replies[2]=="Sim.")
sheet:discard();sheet.child.cancel_callback();assert(sheet.stage=="review" and #sheet.draft.replies==2)
sheet:discard();sheet.child.ok_callback();assert(sheet.stage=="setup" and #sheet.draft.replies==0)
Review.close(app);sheet=Review.show(app,fx);assert(requests==2 and sheet.stage=="setup" and #sent==0)
sheet:generate(1);sheet:send();assert(requests==3 and #sent==1 and not app._impersonation_drafts.a)
print("Persona review: edit, cancel, resume, discard, send and no replay passed")
