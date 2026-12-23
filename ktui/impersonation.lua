-- An unsent Persona reply is an editor, not a chat message. Keep this native
-- modal above either AppView or ReaderUI; no Book reload or hidden chat send.
local U = require("ui/uimanager")
local Device = require("device")
local Screen = Device.screen
local Geom = require("ui/geometry")
local Range = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local InputDialog = require("ui/widget/inputdialog")
local Kit = require("ktui/kit")
local Theme = require("ktui/theme")
local P = require("ktui/primitives")
local Widgets = require("ktui/widgets")
local Icons = require("ktui/icons")
local _ = require("kt/core/i18n").t

local M = {}
local Editor = InputContainer:extend{modal=true, stop_events_propagation=true}
local u = Kit.u
local function count(n) return math.max(1, math.min(5, math.floor(tonumber(n) or 1))) end

function Editor:init()
    self.dimen=Geom:new{x=0,y=0,w=Screen:getWidth(),h=Screen:getHeight()}
    self.ges_events={
        TapPersona={Range:new{ges="tap",range=self.dimen}},
        SwipePersona={Range:new{ges="swipe",range=self.dimen}},
    }
    if Device:hasKeys() then self.key_events={PersonaBack={{require("device/input").group.Back}}} end
    self.hitboxes={}
end

function Editor:current()
    return self.app._impersonation_ui==self and self.fx.valid()
end

function Editor:redraw()
    -- Partial stages show the live chat underneath. Dirty the underlying reader
    -- too: redimming an old framebuffer would darken it on every repaint.
    self.covers_fullscreen=self.stage=="review"
    self.alpha=not self.covers_fullscreen and .18 or nil
    self.msg_scroll=0
    U:setDirty(self,"ui")
end

function Editor:set_stage(stage)
    self.stage=stage
    self:redraw()
end

function Editor:edit(field)
    if not self:current() then return end
    local card=self.draft
    local at=card.index
    local is_note=field=="guidance"
    local dialog
    local function finish(save)
        if save and self:current() then
            local v=dialog:getInputText()
            if is_note then card.guidance=v else card.replies[at]=v end
        end
        self.child=nil
        U:close(dialog)
        if self:current() then self:redraw() end
    end
    dialog=InputDialog:new{
        title=_(is_note and "Guidance (optional)" or "Message"),
        input=is_note and card.guidance or card.replies[at],allow_newline=true,
        text_height=math.max(u(100),math.min(u(210),math.floor(Screen:getHeight()*.23))),
        buttons={{{text=_("Cancel"),callback=function() finish(false) end},
                  {text=_("Save"),is_enter_default=true,callback=function() finish(true) end}}},
        close_callback=function() if self.child==dialog then self.child=nil end end,
    }
    self.child=dialog
    U:show(dialog)
    if not Device:isAndroid() then dialog:onShowKeyboard() end
end

function Editor:choose_count()
    if not self:current() then return end
    self.child=require("ktui/modals").number{
        title=_("Initial alternatives"),min=1,max=5,value=self.draft.count,
        callback=function(v) self.child=nil;if self:current() then self.draft.count=count(v);self:redraw() end end,
    }
end

function Editor:generate(n)
    if self.stage=="busy" or not self:current() then return end
    self.sequence=(self.sequence or 0)+1
    local sequence=self.sequence
    local left=count(n)
    self:set_stage("busy")
    local function settled(status,text)
        if self.sequence~=sequence or not self:current() then return end
        if status=="done" and type(text)=="string" and text:find("%S") then
            local d=self.draft
            d.replies[#d.replies+1]=text;d.index=#d.replies;left=left-1
            if left>0 then U:nextTick(function()
                if self.sequence==sequence and self:current() and self.stage=="busy" then self:request(settled) end
            end);return end
        elseif status=="failed" or status=="empty" then
            local reason=_(status=="empty" and "The reply came back empty" or "Could not generate a draft.")
            if status=="failed" and type(text)=="string" and text~="" then reason=reason.."\n"..text end
            require("ktui/notify").toast(reason,"notice")
        end
        self:set_stage(#self.draft.replies>0 and "review" or "setup")
    end
    self:request(settled)
end

function Editor:request(settled)
    local once=false
    local function done(status,text)
        if once then return end
        once=true;settled(status,text)
    end
    if not self.fx.generate(self.draft.guidance,done,self.draft.replies) then done("failed") end
end

function Editor:cancel()
    if self.stage=="busy" then
        self.sequence=self.sequence+1
        self.fx.stop()
        if self:current() then self:set_stage(#self.draft.replies>0 and "review" or "setup") end
    else M.close(self.app) end
end

function Editor:send()
    if not self:current() or self.stage~="review" then return end
    local value=self.draft.replies[self.draft.index]
    if type(value)~="string" or not value:find("%S") then return end
    if self.fx.send(value) then
        self.app._impersonation_drafts[self.fx.path]=nil
        if self.app._impersonation_ui==self then M.close(self.app) end
    end
end

function Editor:getSize()
    self.dimen.w,self.dimen.h=Screen:getWidth(),Screen:getHeight()
    return self.dimen
end
function Editor:onScreenResize() self:getSize();self:redraw() end
function Editor:onSetRotationMode() U:nextTick(function() if self:current() then self:onScreenResize() end end) end
function Editor:onPersonaBack() self:cancel();return true end
function Editor:onTapPersona(_,g)
    for i=#self.hitboxes,1,-1 do local b=self.hitboxes[i]
        if P.contains(b,g.pos.x,g.pos.y) then if self:current() then b.callback() end;return true end
    end
    return true
end
function Editor:onSwipePersona(_,g)
    local b=self.message_box
    if not self:current() or not b or not P.contains(b,g.pos.x,g.pos.y) then return true end
    if g.direction=="north" or g.direction=="south" then
        self.msg_scroll=math.max(0,math.min(self.msg_max or 0,(self.msg_scroll or 0)+(g.direction=="north" and 1 or -1)*math.max(1,b.h-u(24))))
        U:setDirty(self,"ui")
    end
    return true
end

function Editor:paintTo(bb,x,y)
    self:getSize()
    local w,h=self.dimen.w,self.dimen.h
    local d,stage=self.draft,self.stage
    local review=stage=="review"
    local pad=Kit.pad()
    local inner=w-pad*2
    local gap=u(12)
    local bh=Theme.btn_h()
    local title_h=Theme.metrics().titlebar_h
    local row=Kit.row_h(false)
    local compact=h<w or h<u(610)
    local bottom=y+h-(compact and gap or pad)
    local foot=bottom-bh
    local cy=review and y or math.max(y,y+h-(stage=="busy" and title_h+bh+row+pad*3 or title_h+bh+row*(compact and 3 or 4)+pad*4))
    self.hitboxes={};self.message_box=nil
    if not review then P.scrim(bb,x,y,w,h,.18) end
    P.rect(bb,x,cy,w,y+h-cy,Theme.bg)
    if not review then Kit.double_rule(bb,x,cy,w) end
    local xx=x+pad
    local function hit(id,bx,by,bw,hh,cb) P.hit(self,bx,by,bw,hh,cb,"personify:"..id) end
    local function button(id,label,bx,by,bw,hh,cb,primary,enabled)
        Kit.button(self,bb,{x=bx,y=by,w=bw,h=hh,kind=primary and "primary" or "secondary",label=label,
            enabled=enabled~=false,on_tap=cb,id="personify:"..id})
    end
    if review then
        Icons.center(bb,"back",xx,cy,u(30),title_h,u(18))
        hit("back",x,cy,pad+u(36),title_h,function() self:cancel() end)
    end
    local title_x=review and xx+u(40) or xx
    P.vcenter_text(bb,_("Impersonate"),title_x,cy,w-(title_x-x)-pad*2,title_h,"title")
    if stage=="setup" then
        Icons.center(bb,"times",x+w-pad-u(40),cy,u(40),title_h,u(12))
        hit("close",x+w-pad-u(48),cy,u(52),title_h,function() self:cancel() end)
    end
    cy=cy+title_h
    Kit.rule(bb,xx,cy,inner)
    local avatar_h=(compact and u(50) or u(78))
    local size=math.min(u(64),avatar_h-u(8))
    local name=self.fx.name
    local lead=(name:match("^%s*([%z\1-\127\194-\244][\128-\191]*)") or "?")
    P.border(bb,xx,cy+math.floor((avatar_h-size)/2),size,size,1,Theme.ink,nil,Theme.panel)
    P.center_text_box(bb,lead,xx,cy,size,avatar_h,"heading")
    local label=stage=="busy" and string.format(_("Writing as %s…"),name) or name
    local role=compact and "control_bold" or "name"
    local room=inner-size-gap
    local name_y=cy+math.floor((avatar_h-Theme.line_h(role)-Theme.line_h("support"))/2)
    P.text(bb,Widgets.fit_text(label,room,role),xx+size+gap,name_y,room,role)
    local caption=stage=="busy" and _("The message has not been sent.") or (review and _("Draft · not sent") or _("Active Persona"))
    P.text(bb,Widgets.fit_text(caption,room,"support"),xx+size+gap,name_y+Theme.line_h(role),room,"support",{color=Theme.muted})
    cy=cy+avatar_h
    local function footer(left,right,act,enabled)
        local lw=math.floor(inner*.31)
        button("back",left,xx,foot,lw,bh,function() self:cancel() end)
        button("submit",right,xx+lw+gap,foot,inner-lw-gap,bh,act,true,enabled)
    end
    if stage=="busy" then
        button("cancel",_("Cancel"),xx,foot,inner,bh,function() self:cancel() end);return
    end
    Kit.rule(bb,xx,cy,inner)
    if stage=="setup" and not compact then
        cy=cy+gap
        P.text(bb,_("Guidance (optional)"),xx,cy,inner,"control_bold")
        cy=cy+Theme.line_h("control_bold")+gap
        local gh=math.max(row,foot-row-cy-gap*3)
        P.border(bb,xx,cy,inner,gh,1,Theme.ink,0,Theme.bg)
        P.paragraph(bb,d.guidance~="" and d.guidance or _("Tap to add guidance"),xx+gap,cy+gap,
            inner-gap*2,gh-gap*2,"default")
        hit("guidance",xx,cy,inner,gh,function()self:edit("guidance")end)
        cy=cy+gh+gap
    else
        local gh=compact and row or row+u(10)
        Kit.row(self,bb,{x=xx,y=cy,w=inner,h=gh,title=_(review and "Guidance" or "Guidance (optional)"),
            subtitle=d.guidance~="" and d.guidance or _("Tap to add guidance"),
            value=review and _("Edit") or nil,chevron=true,id="personify:guidance",on_tap=function() self:edit("guidance") end})
        cy=cy+gh
    end
    if stage=="setup" then
        Kit.row(self,bb,{x=xx,y=cy,w=inner,h=row,title=_("Initial alternatives"),value=tostring(d.count),
            chevron=true,id="personify:count",on_tap=function() self:choose_count() end})
        footer(_("Cancel"),_("Generate"),function() self:generate(d.count) end);return
    end
    cy=cy+gap
    local nav_h=math.min(row,bh)
    local arrow=math.min(math.floor(inner*.12),u(76))
    local cwidth=math.min(math.floor(inner*.20),u(108))
    local function move(step) d.index=d.index+step;self:redraw() end
    button("prev","‹",xx,cy,arrow,nav_h,function()move(-1)end,false,d.index>1)
    P.center_text_box(bb,d.index.." / "..#d.replies,xx+arrow,cy,cwidth,nav_h,"control_bold")
    button("next","›",xx+arrow+cwidth,cy,arrow,nav_h,function()move(1)end,false,d.index<#d.replies)
    local other_w=math.min(math.floor(inner*.35),u(220))
    button("another",_("Another"),xx+inner-other_w,cy,other_w,nav_h,function()self:generate(1)end)
    cy=cy+nav_h+gap
    local line=Theme.line_h("support")
    if not compact then
        P.text(bb,_("Message"),xx,cy,inner,"control_bold");cy=cy+Theme.line_h("control_bold")+gap
    end
    local help=compact and 0 or line+gap
    local box_h=math.max(1,foot-cy-help-gap*2)
    P.border(bb,xx,cy,inner,box_h,1,Theme.ink,nil,Theme.bg)
    local msg=d.replies[d.index] or ""
    if box_h>=Theme.line_h("default")+gap then
        self.msg_max=P.scrollable_paragraph(bb,msg,xx+gap,cy+math.floor(gap/2),inner-2*gap,box_h-gap,"default",self.msg_scroll)
    end
    self.message_box={x=xx,y=cy,w=inner,h=box_h}
    hit("message",xx,cy,inner,box_h,function()self:edit("message")end)
    if help>0 then P.text(bb,_("Tap the text to edit."),xx,cy+box_h+u(5),inner,"support",{color=Theme.muted}) end
    footer(_("Back"),_("Send"),function()self:send()end,msg:find("%S")~=nil)
end

function M.close(app)
    local ui=app._impersonation_ui
    if not ui then return end
    app._impersonation_ui=nil;ui.sequence=(ui.sequence or 0)+1
    if ui.child then U:close(ui.child);ui.child=nil end
    if ui.stage=="busy" then ui.fx.stop() end
    U:close(ui)
    U:setDirty(nil,"ui")
end

function M.show(app,fx)
    M.close(app)
    app._impersonation_drafts=app._impersonation_drafts or {}
    local drafts=app._impersonation_drafts
    local defaults=app.state.settings or {}
    local d=drafts[fx.path]
    if not d or d.name~=fx.name or d.persona_id~=fx.persona_id then
        d={name=fx.name,persona_id=fx.persona_id,guidance="",count=count(defaults.impersonation_initial_alternatives),replies={},index=0}
        drafts[fx.path]=d
    end
    local review=#d.replies>0
    local ui=Editor:new{app=app,fx=fx,draft=d,stage=review and "review" or "setup",covers_fullscreen=review,alpha=not review and .18 or nil}
    app._impersonation_ui=ui
    U:show(ui)
    if not review and defaults.impersonation_ask_guidance==false then ui:generate(d.count) end
    return ui
end
return M
