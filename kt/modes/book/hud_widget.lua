-- The generation panel when a theme composes it: one widget on the
-- UIManager stack (like the native panel), painting a recorded surface.
-- Static parts are recorded once; the status line and the preview are real
-- TextWidget / TextBoxWidget, so a streaming tick is a setText plus a dirty
-- region, exactly the cost of the native panel.
local Chrome = require("kt/modes/book/chrome")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local Surface = require("ktui/surface")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local Theme = require("ktui/theme")

local HudWidget = InputContainer:extend{
    name = "kotavern_book_hud",
    covers_fullscreen = false,
    rec = nil,              -- the recording (Chrome.record)
    on_action = nil,        -- function(id)
    status_text = "",
    preview_text = "",
}

local NOOP = {
    setText = function() end,
    scrollToBottom = function() end,
}

function HudWidget:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = self.rec.w, h = self.rec.h }
    self.live = {}
    -- The same handles the native panel exposes, so the update path in ui.lua
    -- does not care which one is on screen. A theme without the slot gets a
    -- no-op instead of an error per streamed chunk.
    self.status_widget, self.preview_widget = NOOP, NOOP
    for _i, op in ipairs(self.rec.ops) do
        if op.kind == "live_status" then
            local widget = TextWidget:new{
                text = self.status_text, face = Theme.face(op.role), bold = op.bold,
                fgcolor = Chrome.token(op.color), bgcolor = Chrome.token(op.fill or "paper"), max_width = op.w,
            }
            self.live[#self.live + 1] = { op = op, widget = widget }
            self.status_widget = widget
        elseif op.kind == "live_preview" then
            local widget = TextBoxWidget:new{
                text = self.preview_text, face = Theme.face(op.role), width = op.w, height = op.h,
                alignment = "left", fgcolor = Chrome.token(op.color),
                bgcolor = Chrome.token(op.fill or "paper"),
            }
            self.live[#self.live + 1] = { op = op, widget = widget }
            self.preview_widget = widget
        end
    end
    self.ges_events = {
        TapHud = { GestureRange:new{ ges = "tap", range = function() return self.dimen end } },
    }
end

function HudWidget:getSize() return self.dimen end

function HudWidget:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    bb:paintRect(x, y, self.dimen.w, self.dimen.h, require("ffi/blitbuffer").COLOR_WHITE)
    Chrome.paint(bb, self.rec, x, y)
    for _i, item in ipairs(self.live) do
        local op, widget = item.op, item.widget
        local dx = 0
        if op.kind == "live_status" and (op.align == "center" or op.align == "right") then
            local w = widget:getSize().w
            dx = op.align == "center" and math.floor((op.w - w) / 2) or math.max(0, op.w - w)
        end
        widget:paintTo(bb, x + op.x + dx, y + op.y)
    end
end

-- Only taps that land on an action are consumed: page turns, swipes and links
-- keep reaching the reader underneath.
function HudWidget:onTapHud(_arg, ges)
    local id = Chrome.hit(self.rec, ges.pos.x - self.dimen.x, ges.pos.y - self.dimen.y)
    if not id then return false end
    if self.on_action then self.on_action(id) end
    return true
end

function HudWidget:onCloseWidget()
    for _i, item in ipairs(self.live) do
        if item.widget.free then pcall(item.widget.free, item.widget) end
    end
    self.live = {}
end

return HudWidget
