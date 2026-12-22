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
    local bh = math.min(u(24), math.max(u(12), math.floor(h/5)))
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
        P.text(bb,role.label.." · "..role.count,lx+size+u(7),yy,col-size-u(12),"support")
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
    local meta=r.meta
    local sources=meta.sources or {}
    local inner=w-pad*2
    local lower=h-u(16)
    local landscape=w>h
    local gap=u(20)
    local left_w=landscape and math.floor((inner-gap)/2) or inner
    local right_x=landscape and x+pad+left_w+gap or x+pad
    local right_w=landscape and inner-left_w-gap or inner
    local action_min=math.max(u(44),Theme.line_h("control_bold")+u(12))
    local action_space=3*action_min+Kit.section_h()+u(8)
    local portrait_limit=y+lower-action_space
    local line=Theme.line_h("support")
    local heading=Theme.line_h("heading")
    local graph_h=u(24)+u(10)+2*(line+u(8))
    local expected=top+u(75)+2*heading+4*line+2*Kit.section_h()+graph_h
        + (sources.budget and line or 0)+3*action_min
    local compact=not landscape and expected>lower
    local yy=y+top+u(compact and 10 or 18)
    local tx=x+pad
    local function text(s, at, width, role, color)
        local height=Theme.line_h(role)
        P.text(bb,s,tx,at,width,role,{color=color or Theme.ink})
        return height
    end
    yy=yy+text(tostring(meta.model or "?"),yy,left_w,"heading")+u(4)
    yy=yy+text(tostring(meta.provider).." · "..self.status,yy,left_w,"support",Theme.muted)+u(3)
    if not compact then
        yy=yy+text(os.date("%Y-%m-%d %H:%M",meta.time).." · ".._("Request round").." "..meta.round,
            yy,left_w,"support",Theme.muted)+u(9)
    end
    Kit.rule(bb,tx,yy,left_w)
    yy=yy+Kit.section(bb,tx,yy,left_w,_("Context composition"))
    local count=r.input_tokens and tostring(r.input_tokens) or ("~"..tostring(meta.estimate))
    yy=yy+text(count.." ".._("Tokens"),yy,left_w,"heading")+u(3)
    yy=yy+text(r.input_tokens and _("Reported by provider") or _("Estimated text tokens"),
        yy,left_w,"support",Theme.muted)+u(4)
    if r.input_tokens then
        yy=yy+text(_("Estimated text tokens")..": ~"..meta.estimate,
            yy,left_w,"support",Theme.muted)+u(5)
    end
    local limit=landscape and y+lower or portrait_limit
    -- Always reserve space for the three inspection actions. On small or
    -- large-font screens, the detail reader still exposes all metrics.
    local room=limit-yy-u(5)
    local minimum_graph=u(12)+u(10)+2*(line+u(8))
    if room>=minimum_graph then
        local actual=math.min(graph_h,room)
        role_chart(bb,tx,yy,left_w,actual,meta.role_tokens or {})
        yy=yy+actual+u(4)
    end
    if sources.budget and yy+line+u(4)<=limit then
        yy=yy+text(_("Context budget")..": "..tostring(sources.budget),yy,left_w,"support",Theme.muted)+u(4)
    end
    local ry=landscape and y+top+u(18) or math.min(yy,portrait_limit)
    Kit.rule(bb,right_x,ry,right_w)
    ry=ry+Kit.section(bb,right_x,ry,right_w,_("Inspect"))
    local rows={
        { title=_("Sources"), subtitle=_("Lorebook entries")..": "..(sources.lore_count or 0)
            .." · ".._("Prompt blocks")..": "..(sources.blocks or 0), run=self.on_sources },
        { title=_("Request body"), subtitle=string.format("%.1f KiB",r.bytes/1024),
            value=string.format("%.1f KiB",r.bytes/1024), run=self.on_body },
        { title=_("Request details"), subtitle=_("History messages removed")..": "..(sources.trimmed or 0),
            run=self.on_details },
    }
    local rh=math.min(Kit.row_h(true),math.floor((y+lower-ry)/3))
    -- Short displays keep every action reachable; use single-line rows when
    -- the normal two-line presentation would not fit.
    local min_h=action_min
    if rh<min_h then rh=math.max(1,math.floor((y+lower-ry)/3)) end
    for i,row in ipairs(rows) do
        if ry+rh>y+h then break end
        Kit.row(self,bb,{x=right_x,y=ry,w=right_w,h=rh,title=row.title,
            subtitle=rh>=Kit.row_h(true) and row.subtitle or nil,
            value=rh<Kit.row_h(true) and row.value or nil,
            chevron=true,on_tap=row.run,id="context:row:"..i})
        ry=ry+rh
    end
end

function Dashboard:onCloseWidget()
    self.hitboxes={}
    U:setDirty(nil,"ui")
end

return Dashboard
