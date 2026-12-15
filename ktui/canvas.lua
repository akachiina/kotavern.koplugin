-- Design units and drawing shared by API v3 canvases and recorded messages.
local P = require("ktui/primitives")
local Theme = require("ktui/theme")
local Widgets = require("ktui/widgets")
local Canvas = {}

function Canvas.token(name)
    -- "#rgb" / "#rrggbb" are accepted too (theme decorations).
    if type(name) == "string" and name:match("^#%x%x%x$") or type(name) == "string" and name:match("^#%x%x%x%x%x%x$") then
        local ok, color = pcall(require("ffi/blitbuffer").colorFromString, name)
        if ok and color then return color end
    end
    if name == "paper" then return Theme.bg end
    if name == "soft" then return Theme.soft end
    if name == "muted" then return Theme.muted end
    return Theme.ink
end

function Canvas.units()
    local scale = Theme.scale(100) / 100
    return scale, function(n) return math.floor(n * scale + 0.5) end
end

function Canvas.frame(bb, x, y, w, h, color)
    P.stroke(bb, x, y, w, h, math.max(1, Theme.scale(1)), color)
end

function Canvas.text(bb, str, x, y, w, role, align, color, bold)
    local text = Widgets.fit_text(Widgets.sanitize(tostring(str)), w, role or "default")
    local width = P.text_size(text, nil, role or "default", { bold = bold }).w
    local shift = 0
    if align == "center" then shift = math.floor((w - width) / 2)
    elseif align == "right" then shift = math.max(0, w - width) end
    P.text(bb, text, x + shift, y, w - shift, role or "default", { color = color, bold = bold })
end

return Canvas
