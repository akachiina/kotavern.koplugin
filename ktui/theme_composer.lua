-- Experimental List composition. Only geometry lives in the layout cache;
-- documents, links, holds and reply controls remain owned by ChatBubbles.
local Canvas = require("ktui/canvas")
local Events = require("kt/platform/events")
local P = require("ktui/primitives")
local Theme = require("ktui/theme")
local Widgets = require("ktui/widgets")

local Composer = {}

function Composer.record(renderer, l, width, show_avatars, time, measure)
    local scale, px = Canvas.units()
    local label_h = Theme.line_h("small")
    local m = { w = math.floor(width / scale), label_h = math.ceil(label_h / scale),
        is_user = l.is_user, time = time, show_avatars = show_avatars,
        is_last = l.is_last, is_streaming = l.is_streaming == true,
        name = l.display_name or "", index = l.idx,
        -- "user" | "assistant" | "system" (narrator and hidden lines), the
        -- raw send date, and the neighbours as small read-only summaries.
        role = l.role or (l.is_user and "user" or "assistant"), date = l.send_date_raw,
        prev = l.prev, next = l.next,
        landscape = require("device").screen:getWidth() > require("device").screen:getHeight(),
        avatar_size = 40 }
    function m.text_width(str, role)
        return math.ceil(P.text_size(Widgets.sanitize(tostring(str)), nil, role or "default").w / scale)
    end
    local ops, bottom = {}, 0
    local entries, body_w, body_h, placed

    local function add(kind, x, y, w, h, color)
        x, y = px(x), px(y)
        assert(#ops < 32 and x >= 0 and y >= 0 and w > 0 and h > 0
            and x + w <= width + 1 and y + h <= 131072, "invalid theme geometry")
        ops[#ops + 1] = { kind = kind, x = x, y = y, w = w, h = h, color = color }
        bottom = math.max(bottom, y + h)
        return math.ceil(h / scale)
    end
    function m.measure_body(w)
        local size = px(w)
        assert(size >= 8 and size <= width and (not body_w or body_w == size), "invalid body width")
        if not entries then
            body_w = size
            entries, body_h = measure(size)
        end
        return math.ceil(body_h / scale)
    end
    function m.body(x, y, w)
        assert(not placed, "one body per message")
        m.measure_body(w)
        placed = true
        return add("body", x, y, body_w, body_h)
    end
    function m.speaker(x, y, w) return add("speaker", x, y, px(w), label_h) end
    function m.text(str, x, y, w, role, align)
        role = role or "default"
        local height = add("text", x, y, px(w), Theme.line_h(role))
        local op = ops[#ops]
        op.text, op.role, op.align = tostring(str), role, align
        return height
    end
    function m.timestamp(x, y, w)
        if not time then return 0 end
        return add("timestamp", x, y, px(w), label_h)
    end
    function m.avatar(x, y, size)
        if not show_avatars then return 0 end
        local n = px(size)
        assert(n >= 8 and n <= width, "invalid avatar size")
        return add("avatar", x, y, n, n)
    end
    function m.frame(x, y, w, h, color)
        return add("frame", x, y, px(w), px(h), color)
    end
    -- Filled rectangle (a band behind the speaker, a plate, a rule). Drawn in
    -- call order, so put it BEFORE what sits on it. The message body is an
    -- opaque bitmap on the chat surface: a fill cannot show through it.
    function m.rect(x, y, w, h, color)
        return add("rect", x, y, px(w), px(h), color)
    end
    -- An image file of the theme's own folder (relative path, no "..").
    function m.image(rel, x, y, w, h)
        rel = tostring(rel or "")
        assert(renderer.dir and rel ~= "" and not rel:find("..", 1, true)
            and rel:sub(1, 1) ~= "/" and not rel:find("\\", 1, true), "bad image path")
        add("image", x, y, px(w), px(h))
        ops[#ops].file = renderer.dir .. "/" .. rel
        return h
    end
    local ok, height = Events.guard(renderer, "list.message", m)
    if not ok or not placed or type(height) ~= "number" or not (height > 0 and px(height) <= 131072) then
        return
    end
    l.ops, l.entries, l.content_h = ops, entries, body_h
    l.text_w, l.time = body_w, time
    return math.max(bottom, px(height))
end

function Composer.paint(view, bb, l, top, first, last, image, draw_blocks)
    for i = 1, #l.ops do
        local op = l.ops[i]
        local x, y = l.cx + op.x, top + op.y
        local stop = y + op.h
        if stop > first and y < last then
            if op.kind == "body" then
                draw_blocks(view, bb, l.entries, x, y, op.w, Theme.chat_ink, Theme.chat_bg,
                    math.max(first, y), math.min(last, stop), { msg_key = l.msg_key })
            elseif op.kind == "text" then
                Canvas.text(bb, op.text, x, y, op.w, op.role, op.align, Theme.chat_ink)
            elseif op.kind == "rect" then
                P.rect(bb, x, y, op.w, op.h, Canvas.token(op.color))
            elseif op.kind == "image" then
                if P.image(bb, op.file, x, y, op.w, op.h, { cover = true }) then view.dithered = true end
            elseif op.kind == "frame" then
                local ink = op.color == "ink" and Theme.chat_ink or Canvas.token(op.color)
                Canvas.frame(bb, x, y, op.w, op.h, ink)
            elseif op.kind == "avatar" then
                if Widgets.avatar(bb, x, y, op.w, image, l.display_name, Theme.chat_bg, "round") then
                    view.dithered = true
                end
                if image and image ~= "" and view.app.show_character_image_fullscreen then
                    local start = math.max(first, y)
                    P.hit(view, x, start, op.w, math.min(last, stop) - start, function()
                        view.app:show_character_image_fullscreen(image)
                    end, "chat_avatar_" .. l.idx)
                end
            else
                local speaker = op.kind == "speaker"
                Canvas.text(bb, speaker and l.display_name or l.time, x, y, op.w,
                    speaker and "small" or "tiny", nil, speaker and Theme.chat_ink or Theme.chat_muted)
            end
        end
    end
end

return Composer
