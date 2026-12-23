-- The Book's native parts (action bar, generation panel) as recorded
-- surfaces. The host owns what each slot MEANS (an action, the status line,
-- the live preview); a theme places and skins them through the same Surface
-- the List messages use, as data (a region spec) or as a Lua callback.
--
-- Only active with the experimental themes on AND a Book theme that defines
-- the part; otherwise the original painters in bar.lua / ui.lua run untouched.
local Canvas = require("ktui/canvas")
local Events = require("kt/platform/events")
local Grid = require("kt/platform/theme_grid")
local Surface = require("ktui/surface")
local Theme = require("ktui/theme")

local Chrome = {}

-- The native bar written as data lives with the grid (Grid.DEFAULT_BAR): the
-- same geometry as bar.lua. Chrome.default hands out a copy to start from.
function Chrome.default(kind)
    return Grid.default(kind)
end

-- The reader is white paper: "ink"/"paper" are black/white here, not the
-- plugin palette (which may be dark while the book is not).
function Chrome.token(name)
    local Blitbuffer = require("ffi/blitbuffer")
    if name == "ink" then return Blitbuffer.COLOR_BLACK end
    if name == "paper" then return Blitbuffer.COLOR_WHITE end
    if name == "soft" then return Blitbuffer.COLOR_LIGHT_GRAY end
    if name == "muted" then return Blitbuffer.COLOR_DARK_GRAY end
    return Canvas.token(name)
end

-- The registered holder ({ fn, height, dir, failures, owner }) of the active
-- Book theme for a part, or nil: flag off, no theme, part not defined, or the
-- theme was disabled after repeated failures.
function Chrome.holder(kind)
    local ok, Session = pcall(require, "kt/modes/book/session")
    local app = ok and Session and Session.app and Session.app() or nil
    local settings = app and app.state and app.state.settings
    if not settings then return nil end
    local renderer = require("kt/platform/ext_api").theme(settings, "book")
    local holder = renderer and renderer[kind]
    if holder and not Events.disabled(holder) then return holder end
end

-- What the host knows about the conversation, for a part that wants to show it
-- (a status strip): the connection and model in use (never its key) and the
-- tokens of the last reply. Plain read-only values.
function Chrome.facts(app)
    local state = app and app.state or {}
    local connection = state.current_connection or {}
    local messages = state.messages or {}
    local tokens
    for i = #messages, 1, -1 do
        if messages[i].role == "assistant" then
            tokens = tonumber(messages[i].completion_tokens)
            break
        end
    end
    return { connection = connection.name, model = connection.model, tokens = tokens, messages = #messages }
end

function Chrome.bar_height_units(collapsed)
    local holder = Chrome.holder("bar")
    if collapsed then return holder and holder.collapsed_height or 24 end
    return holder and holder.height or nil
end

local function text_h(role, scale)
    return math.ceil(Theme.line_h(role) / scale)
end
-- Offset that centres a line in a slot, never above its top edge.
local function centred(h, role, scale)
    return math.max(0, math.floor((h - text_h(role, scale)) / 2))
end

-- An action button: the host's meaning (a hit region while it is enabled), the
-- theme's skin (fill, edge, colour, label, role).
local function button(b, name, x, y, w, h, st)
    local scale = b._scale
    local enabled = b.enabled(name)
    if st.fill then b.rect(x, y, w, h, st.fill) end
    local edge, line = st.edge, 1
    if edge == "left" then b.rect(x, y, line, h, "ink")
    elseif edge == "right" then b.rect(x + w - line, y, line, h, "ink")
    elseif edge == "top" then b.rect(x, y, w, line, "ink")
    elseif edge == "bottom" then b.rect(x, y + h - line, w, line, "ink")
    elseif edge == "frame" then b.frame(x, y, w, h, "ink") end
    local role = st.role or "default"
    local inset = st.inset or 0
    local color = enabled and (st.color or "ink") or "muted"
    local icon_drawn = st.icon and not st.label and b._icon
        and b._icon(st.icon, x + inset, y, w - 2 * inset, h, color)
    if not icon_drawn then
        b.text(st.label or b.label(name), x + inset, y + centred(h, role, scale), w - 2 * inset,
            role, st.align or "center", color, st.bold)
    end
    b.action(name, x, y, w, h)
end

-- One native slot drawn in a rect. Static text (the bar's status) is a plain
-- text op; the HUD's status line and preview are LIVE: the host paints them
-- from the current generation, so the recording is built once and a tick
-- only changes strings.
local function slot(kind, b, name, x, y, w, h, st)
    st = st or {}
    local scale = b._scale
    if kind == "bar" and (name == "status_left" or name == "status_right") then
        local text = b[name]
        if text == nil or text == "" then return end
        local role = st.role or "small"
        local inset = st.inset or 0
        b.text(text, x + inset, y + centred(h, role, scale), w - 2 * inset, role,
            st.align or (name == "status_right" and "right" or "left"), st.color, st.bold)
    elseif kind == "hud" and (name == "status" or name == "preview") then
        if st.fill then b.rect(x, y, w, h, st.fill) end
        local inset = st.inset or 0
        local live = b._live(name == "status" and "live_status" or "live_preview", x + inset, y, w - 2 * inset, h)
        live.role, live.align, live.color, live.bold = st.role or "tiny", st.align, st.color or "ink", st.bold
        live.fill = st.fill
    elseif not (b.hidden and b.hidden(name)) then
        button(b, name, x, y, w, h, st)
    end
end

-- Record one part. `spec` = { w, h (pixels), landscape, fields..., enabled(id),
-- label(id), hidden(id)? }; fields (status_left, page, swipe...) are copied
-- into the context. Returns { ops, actions, w, h } or nil when the theme failed
-- or left out an action the host requires (the caller then draws the native
-- part).
function Chrome.record(kind, holder, spec)
    local scale = Canvas.units()
    local S = Surface.new{ width = spec.w, height = spec.h, dir = holder.dir }
    local b = { _scale = scale, w = math.floor(spec.w / scale), h = math.floor(spec.h / scale) }
    for k, v in pairs(spec) do
        if k ~= "w" and k ~= "h" then b[k] = v end
    end
    for name, verb in pairs(S.verbs) do b[name] = verb end
    local actions, has = {}, {}
    function b.action(id, x, y, w, h)
        assert(Grid.VOCAB[kind].names[id], "unknown action")
        if not b.enabled(id) then return end
        local px = S.px
        local l, t = math.max(0, px(x)), math.max(0, px(y))
        local r, bot = math.min(spec.w, px(x + w)), math.min(spec.h, px(y + h))
        if r <= l or bot <= t then return end
        actions[#actions + 1] = { id = id, x = l, y = t, w = r - l, h = bot - t }
        has[id] = true
    end
    if kind == "bar" then
        function b._icon(name, x, y, w, h, color)
            if not require("ktui/icons").known(name) then return false end
            S.add("icon", x, y, S.px(w), S.px(h), color)
            S.ops[#S.ops].name = name
            return true
        end
    end
    function b._live(op_kind, x, y, w, h)
        S.add(op_kind, x, y, S.px(w), S.px(h))
        return S.ops[#S.ops]
    end
    function b.slot(name, x, y, w, h, st)
        assert(Grid.VOCAB[kind].names[name], "unknown slot")
        slot(kind, b, name, x, y, w, h, st)
    end
    local ok = Events.guard(holder, kind .. ".draw", b)
    if not ok then return nil end
    -- The host's way out must stay in the theme: write and menu on the bar,
    -- stop on the panel (unless the user turned its buttons off).
    local needed = kind == "bar" and (spec.collapsed and { "bar_toggle" } or { "write", "menu" }) or { "stop" }
    for _i, id in ipairs(needed) do
        if not has[id] and not (b.hidden and b.hidden(id)) then
            holder.failures = holder.failures + 1
            return nil
        end
    end
    return { ops = S.ops, actions = actions, has_toggle = has.bar_toggle, w = spec.w, h = spec.h }
end

function Chrome.paint(bb, rec, x, y)
    local ctx = { ink = Chrome.token("ink"), token = Chrome.token }
    for _i, op in ipairs(rec.ops) do
        if op.kind == "icon" then
            local size = math.min(Theme.scale(14), math.floor(math.min(op.w, op.h) / 2))
            if size > 0 then
                require("ktui/icons").center(bb, op.name, x + op.x, y + op.y, op.w, op.h, size,
                    { color = op.color == "muted" and Theme.muted or Chrome.token(op.color), invert = op.color == "paper" })
            end
        else
            Surface.paint(bb, op, x + op.x, y + op.y, ctx)
        end
    end
end

function Chrome.hit(rec, px_x, px_y)
    for _i, a in ipairs(rec.actions) do
        if px_x >= a.x and px_x < a.x + a.w and px_y >= a.y and px_y < a.y + a.h then return a.id end
    end
end

return Chrome
