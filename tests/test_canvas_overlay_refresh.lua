-- These windows paint the entire visible display, even when only a native
-- menu's rectangle has already been queued for refresh. UIManager doesn't
-- infer the full damage area when a regional refresh is already pending.
local function class(v)
    v=v or {}
    function v:new(o)
        local obj=setmetatable(o or {},{__index=self})
        if obj.init then obj:init() end
        return obj
    end
    function v:extend(o) return setmetatable(o or {},{__index=self}) end
    return v
end
package.loaded["ui/widget/container/inputcontainer"]=class()
package.loaded["ui/widget/inputdialog"]=class()
package.loaded["ui/geometry"]=class()
package.loaded["ui/gesturerange"]=class()
package.loaded.device={screen={getWidth=function()return 480 end,getHeight=function()return 640 end},hasKeys=function()return false end}
package.loaded["ktui/kit"]={u=function(n)return n end}
package.loaded["kt/core/i18n"]={t=function(s)return s end}
for _,name in ipairs({"ktui/theme","ktui/primitives","ktui/widgets","ktui/icons"}) do package.loaded[name]={} end
local shows={}
package.loaded["ui/uimanager"]={
    show=function(_,widget,mode,region) shows[#shows+1]={widget=widget,mode=mode,region=region} end,
    close=function()end,setDirty=function()end,
}
local function check(widget)
    local actual=assert(shows[#shows])
    assert(actual.widget==widget and actual.mode=="ui", "canvas window must explicitly refresh on show")
    local r=actual.region
    assert(r and r.x==0 and r.y==0 and r.w==480 and r.h==640,"refresh must cover the entire painted viewport")
end
local app={state={settings={},current_chat_path="a"},_opened=true}
local Review=require("ktui/impersonation")
local fx={valid=function()return true end,path="a",name="Persona",generate=function(_,done)done("done","reply");return true end}
local editor=Review.show(app,fx);check(editor)
editor:generate(1);assert(editor.stage=="review")
Review.close(app)
editor=Review.show(app,fx);check(editor);assert(editor.stage=="review")
Review.close(app)
local Inspector=require("ktui/context_inspector")
function app:_preview_context()return {preview=true,meta={}}end
Inspector.show(app);check(app._context_dialog)
app._context_inspection={path="a",meta={time=1,estimate=1,round=1},bytes=2,status="done"}
Inspector.show(app);check(app._context_dialog)
app._context_dialog.switch(true);check(app._context_dialog)
assert(app._context_dialog.record==app._context_inspection)
app._context_dialog.switch(false);check(app._context_dialog)
assert(app._context_dialog.record.preview)
print("Canvas overlay opening: explicit UI refresh covers Persona and Inspector in each state")
