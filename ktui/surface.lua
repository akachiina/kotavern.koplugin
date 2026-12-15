-- A recorded surface: the drawing core shared by everything a theme can
-- compose (a List message, the Book's action bar and generation panel).
--
-- A callback receives a context with the verbs below, in design units
-- (Canvas.units). Each verb records one operation; geometry is validated at
-- record time, so a broken theme cannot paint outside its rectangle. The
-- host adds its OWN verbs on top with `add` (a message body, a bar action):
-- those carry the host's meaning, the theme only places and skins them.
--
--   Surface.new{ width, height?, dir, max_ops } -> S   (height bounds the drawing
--       when the surface is a fixed rectangle, e.g. the Book's action bar)
--   S.add(kind, x, y, w_px, h_px, color) -> height in design units
--   S.verbs   rect / frame / text / image (copy them into the context)
--   S.ops, S.bottom()   what was recorded and how far down it reaches
--   Surface.paint(bb, op, x, y, ctx) -> true when `op` is one of the shared
--       kinds; ctx = { ink, view, token(name) -> color }
local Canvas = require("ktui/canvas")
local P = require("ktui/primitives")
local Theme = require("ktui/theme")

local Surface = {}

Surface.MAX_OPS = 32
Surface.MAX_H = 131072

function Surface.new(spec)
    local scale, px = Canvas.units()
    local max_ops = spec.max_ops or Surface.MAX_OPS
    local S = { ops = {}, scale = scale, px = px }
    local bottom = 0

    function S.add(kind, x, y, w, h, color)
        x, y = px(x), px(y)
        assert(#S.ops < max_ops and x >= 0 and y >= 0 and w > 0 and h > 0
            and x + w <= spec.width + 1 and y + h <= (spec.height and spec.height + 1 or Surface.MAX_H),
            "invalid theme geometry")
        S.ops[#S.ops + 1] = { kind = kind, x = x, y = y, w = w, h = h, color = color }
        bottom = math.max(bottom, y + h)
        return math.ceil(h / scale)
    end
    function S.bottom() return bottom end

    local v = {}
    function v.frame(x, y, w, h, color) return S.add("frame", x, y, px(w), px(h), color) end
    -- Filled rectangle, drawn in call order: put it BEFORE what sits on it.
    function v.rect(x, y, w, h, color) return S.add("rect", x, y, px(w), px(h), color) end
    function v.text(str, x, y, w, role, align, color, bold)
        role = role or "default"
        local height = S.add("text", x, y, px(w), Theme.line_h(role))
        local op = S.ops[#S.ops]
        op.text, op.role, op.align, op.color, op.bold = tostring(str), role, align, color, bold == true
        return height
    end
    -- An image file of the theme's own folder (relative path, no "..").
    function v.image(rel, x, y, w, h)
        rel = tostring(rel or "")
        assert(spec.dir and rel ~= "" and not rel:find("..", 1, true)
            and rel:sub(1, 1) ~= "/" and not rel:find("\\", 1, true), "bad image path")
        S.add("image", x, y, px(w), px(h))
        S.ops[#S.ops].file = spec.dir .. "/" .. rel
        return h
    end
    S.verbs = v
    return S
end

function Surface.paint(bb, op, x, y, ctx)
    local kind = op.kind
    local token = ctx.token or Canvas.token
    if kind == "text" then
        Canvas.text(bb, op.text, x, y, op.w, op.role, op.align,
            op.color and token(op.color) or ctx.ink, op.bold)
    elseif kind == "rect" then
        P.rect(bb, x, y, op.w, op.h, token(op.color))
    elseif kind == "image" then
        if P.image(bb, op.file, x, y, op.w, op.h, { cover = true }) and ctx.view then
            ctx.view.dithered = true
        end
    elseif kind == "frame" then
        Canvas.frame(bb, x, y, op.w, op.h, op.color == "ink" and ctx.ink or token(op.color))
    else
        return false
    end
    return true
end

return Surface
