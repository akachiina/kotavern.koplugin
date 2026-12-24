-- A compact, monochrome overview using the same typography, rules and rows
-- as KOTavern's other screens. A modal surface keeps ReaderUI in place.
local Device = require("device")
local Screen = Device.screen
local U = require("ui/uimanager")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local P = require("ktui/primitives")
local Kit = require("ktui/kit")
local Theme = require("ktui/theme")
local Icons = require("ktui/icons")
local _ = require("kt/core/i18n").t

local Dashboard = InputContainer:extend{
    modal = true, covers_fullscreen = true, stop_events_propagation = true,
}

function Dashboard:init()
    self.dimen = Geom:new{ x=0, y=0, w=Screen:getWidth(), h=Screen:getHeight() }
    self.ges_events = { TapContext = { GestureRange:new{ ges="tap", range=self.dimen } } }
    if Device:hasKeys() then
        local Input = require("device/input")
        self.key_events = { ContextBack = { { Input.group.Back } } }
    end
    self.title = _("Context Inspector")
end

function Dashboard:getSize()
    self.dimen.w, self.dimen.h = Screen:getWidth(), Screen:getHeight()
    return self.dimen
end

function Dashboard:onContextBack()
    if self.on_close then self.on_close() end
    U:close(self)
    return true
end

function Dashboard:onTapContext(_, ges)
    for i=#self.hitboxes,1,-1 do
        local hit=self.hitboxes[i]
        if P.contains(hit,ges.pos.x,ges.pos.y) then hit.callback();return true end
    end
    return true
end

function Dashboard:onScreenResize()
    self:getSize()
    U:setDirty(self,"ui")
end

function Dashboard:onSetRotationMode()
    U:nextTick(function() self:onScreenResize() end)
end

local function role_chart(bb, x, y, w, h, counts)
    local roles = {
        { "system", _("System"), Theme.ink },
        { "user", _("User"), Theme.muted },
        { "assistant", _("Assistant"), Theme.soft },
        { "other", _("Other"), Theme.panel },
    }
    local live, total = {}, 0
    for _, role in ipairs(roles) do
        local count = counts[role[1]] or 0
        if count > 0 then
            total = total + count
            live[#live+1] = { label=role[2], color=role[3], count=count }
        end
    end
    if total == 0 then return end
    local u = Kit.u
    local line = Theme.line_h("support")
    local rows = math.ceil(#live/2)
    local bh = math.min(u(24), math.max(u(12), math.floor(h/5)), h-u(10)-rows*line-(rows-1)*u(8))
    P.border(bb,x,y,w,bh,1,Theme.ink,nil,Theme.panel)
    local pos=x+1
    local available=w-2
    for i,role in ipairs(live) do
        local width=i==#live and x+w-1-pos or math.floor(available*role.count/total)
        if width>0 then
            P.rect(bb,pos,y+1,width,bh-2,role.color)
            if i>1 then P.rect(bb,pos,y+1,1,bh-2,Theme.ink) end
            pos=pos+width
        end
    end
    local ly=y+bh+u(10)
    local col=math.floor(w/2)
    for i,role in ipairs(live) do
        local lx=x+((i-1)%2)*col
        local yy=ly+math.floor((i-1)/2)*(line+u(8))
        local size=math.max(8,math.floor(line*.65))
        P.border(bb,lx,yy+math.floor((line-size)/2),size,size,1,Theme.ink,nil,role.color)
        local label_w=(i==#live and i%2==1) and w or col
        P.text(bb,role.label.." · ~"..role.count,lx+size+u(7),yy,label_w-size-u(12),"support")
    end
end

function Dashboard:paintTo(bb, x, y)
    self:getSize()
    local w,h=self.dimen.w,self.dimen.h
    self.hitboxes={}
    local u=Kit.u
    local pad=Kit.pad()
    local top=Theme.metrics().titlebar_h
    P.rect(bb,x,y,w,h,Theme.bg)
    Icons.center(bb,"back",x+pad,y,u(36),top,u(18))
    P.hit(self,x,y,u(64),top,function()self:onContextBack()end,"context:back")
    P.vcenter_text(bb,self.title,x+pad+u(48),y,w-pad*2-u(48),top,"title")
    Kit.double_rule(bb,x,y+top,w)

    local r=self.record
    local m=r.meta
    local src=m.sources or {}
    local inner=w-pad*2
    local tabs={{label=_("Current estimate"),compact_label=_("Preview"),active=r.preview,on_tap=function() if not r.preview then self.switch(false) end end,id="context:current"}}
    if self.has_last then tabs[#tabs+1]={label=_("Last request"),compact_label=_("Request"),active=not r.preview,on_tap=function() if r.preview then self.switch(true) end end,id="context:last"} end
    local tabs_h=Kit.tabs(self,bb,{x=x,y=y+top,w=w,items=tabs,keep_all=true})
    local start=y+top+tabs_h+u(9)
    local landscape=w>h
    local gap=u(22)
    local left_w=landscape and math.floor((inner-gap)/2) or inner
    local tx=x+pad
    local right_x=landscape and tx+left_w+gap or tx
    local right_w=landscape and inner-left_w-gap or inner
    local line=Theme.line_h("support")
    local yy=start
    local function text(label,role,color)
        P.text(bb,label,tx,yy,left_w,role,{color=color or Theme.ink})
        yy=yy+Theme.line_h(role)+u(3)
    end
    text(m.model or _("No model selected"),"heading")
    if r.preview then
        text(r.session and _("Visible history only") or
            (r.group and _("Partial estimate · current speaker only") or _("Before trimming · dynamic content excluded")),"support")
        text(_("Preset")..": "..(m.preset or _("None")),"support",Theme.muted)
    else
        text((self.status or "").." · "..os.date("%Y-%m-%d %H:%M",m.time),"support",Theme.muted)
    end
    local rows
    if r.preview then
        rows={{title=_("About this estimate"),subtitle=_("What is included before sending"),run=self.on_details}}
    else
        rows={
            {title=_("Sources"),subtitle=_("Lorebook entries")..": "..(src.lore_count or 0).." · ".._("Prompt blocks")..": "..(src.blocks or 0), run=self.on_sources},
            {title=_("Request body"),value=string.format("%.1f KiB",r.bytes/1024),run=self.on_body},
            {title=_("Request details"),subtitle=_("History messages removed")..": "..(src.trimmed or 0),run=self.on_details},
        }
    end
    local row_min=math.max(u(39),Theme.line_h("control_bold")+u(8))
    local bottom=y+h-u(9)
    local limit=bottom-(landscape and 0 or (#rows*row_min+u(6)))
    local window=src.window
    local has_window=window and window>0
    local heading
    if r.input_tokens then heading=has_window and _("Reported input / limit") or _("Reported input")
    else heading=has_window and _("Estimated input / limit") or _("Estimated input") end
    yy=yy+Kit.section(bb,tx,yy,left_w,heading)
    local amount=r.input_tokens or m.estimate or 0
    local used=(r.input_tokens and "" or "~")..amount
    if has_window then
        local percent=amount*100/window
        text(used.." / "..window.." ".._("Tokens").."  ·  "..string.format("%.0f%%",percent),"control_bold")
        local bh=u(16)
        P.border(bb,tx,yy,left_w,bh,1,Theme.ink,nil,Theme.bg)
        local width=left_w-2
        local reserve=math.max(0,src.response_reserve or 0)
        local used_w=math.min(width,math.floor(width*amount/window+.5))
        local reserve_w=math.min(width,math.floor(width*reserve/window+.5))
        if reserve_w>0 then P.rect(bb,tx+left_w-1-reserve_w,yy+1,reserve_w,bh-2,Theme.soft) end
        if used_w>0 then P.rect(bb,tx+1,yy+1,used_w,bh-2,Theme.ink) end
        yy=yy+bh+u(6)
        local output=_("Reply reserve")..": "..reserve
        local input=_("Input budget")..": "..math.max(0,window-reserve)
        local budget_line=output.." · "..input
        if P.text_size(budget_line,nil,"support").w<=left_w then
            text(budget_line,"support")
        else
            text(output,"support")
            text(input,"support")
        end
        if amount+reserve>window then text(_("Over the input budget")..": +"..(amount+reserve-window),"control_bold") end
    else
        text(used.." ".._("Tokens"),"control_bold")
        text(_("No context limit configured"),"support")
    end
    local counts=m.role_tokens or {}
    local live=0
    for _,n in pairs(counts) do if n>0 then live=live+1 end end
    local full_chart=u(12)+u(10)+2*(line+u(8))
    local room=limit-yy
    -- Keep the ordinary composition when it fits. Under a large font, reserve
    -- only the rows actually needed; prefer the labeled chart to an empty title.
    local rows_needed=math.ceil(live/2)
    local compact_chart=u(12)+u(10)+rows_needed*line+math.max(0,rows_needed-1)*u(8)
    if live>0 and room>=compact_chart then
        local with_title=room>=Kit.section_h()+compact_chart
        if with_title then yy=yy+Kit.section(bb,tx,yy,left_w,_("Estimated tokens by role")) end
        local chart_h=limit-yy>=full_chart and full_chart or compact_chart
        role_chart(bb,tx,yy,left_w,chart_h,counts)
        yy=yy+chart_h+u(5)
    end
    if r.preview and not self.has_last and yy+line+u(12)<=limit then
        yy=yy+u(10)
        text(_("No request captured for this chat"),"support",Theme.muted)
    end
    local ry=landscape and start or math.min(yy+u(10),limit)
    Kit.rule(bb,right_x,ry,right_w)
    local rh=math.min(Kit.row_h(true),math.floor((bottom-ry)/#rows))
    for i,row in ipairs(rows) do
        Kit.row(self,bb,{x=right_x,y=ry,w=right_w,h=rh,title=row.title,
            subtitle=rh>=Kit.row_h(true) and row.subtitle or nil, value=row.value,
            chevron=true,on_tap=row.run,id="context:row:"..i})
        ry=ry+rh
    end
end

function Dashboard:onCloseWidget()
    self.hitboxes={}
    U:setDirty(nil,"ui")
end

return Dashboard
