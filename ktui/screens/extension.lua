-- A screen contributed by an extension: the host owns layout, hit areas and
-- refresh. The page is either a settings form ({ sections }) or a list of
-- components (api.ui.*), with an optional canvas for what the kit cannot do.

local P = require("ktui/primitives")
local Theme = require("ktui/theme")
local Kit = require("ktui/kit")
local Canvas = require("ktui/canvas")
local Scroll = require("ktui/scroll")
local Extensions = require("kt/platform/extensions")
local Spec = require("ktui/ext_spec")
local _ = require("kt/core/i18n").t

local Screen = {}

local u = Kit.u

-- The page of the open screen, or nil and the reason.
local function page_of(app)
    local spec = Extensions.screen(app.state.extension_screen or "")
    if not spec then return nil, _("This extension screen is not available.") end
    local ok, page = pcall(spec.build, {
        params = app.state.extension_params or nil,
        path = app.state.current_chat_path,
    })
    if not ok or type(page) ~= "table" then
        return nil, _("The extension failed to draw this screen.") .. "\n" .. tostring(page)
    end
    return page
end

function Screen.title(app)
    local spec = Extensions.screen(app.state.extension_screen or "")
    return spec and tostring(spec.title or "") or _("Extension")
end

-- Drawing surface for ui.canvas; coordinates are design units.
local function painter(view, bb, ox, oy, w, h)
    local scale, px = Canvas.units()
    local self = { w = math.floor(w / scale), h = math.floor(h / scale) }
    function self.rect(x, y, rw, rh, color)
        P.rect(bb, ox + px(x), oy + px(y), px(rw), px(rh), Canvas.token(color))
    end
    function self.frame(x, y, rw, rh, color)
        Canvas.frame(bb, ox + px(x), oy + px(y), px(rw), px(rh), Canvas.token(color))
    end
    function self.text(str, x, y, tw, role, align)
        Canvas.text(bb, str, ox + px(x), oy + px(y), px(tw), role, align)
    end
    function self.paragraph(str, x, y, tw, th, role)
        local size=P.paragraph(bb, tostring(str), ox + px(x), oy + px(y), px(tw), px(th), role or "serif")
        return {w=math.ceil(size.w/scale),h=math.ceil(size.h/scale)}
    end
    function self.measure(str,tw,role)
        if type(tw)~="number" or tw~=tw or px(tw)<1 or tw>self.w*2 then return nil,"invalid_width" end
        local lines,line_h,extra=P.paragraph_metrics(str,px(tw),role or "serif")
        return {lines=lines,line_height=math.ceil(line_h/scale),
            height=math.ceil((lines*line_h+(lines>0 and extra or 0))/scale)}
    end
    function self.paginate(str,tw,th,role)
        if type(tw)~="number" or type(th)~="number" or tw~=tw or th~=th
            or px(tw)<1 or px(th)<1 or tw>self.w*2 or th>self.h*2 then return nil,"invalid_geometry" end
        return P.paragraph_pages(str,px(tw),px(th),role or "serif")
    end
    function self.image(path, x, y, iw, ih, opts)
        view.dithered = true
        if opts==nil then return P.image(bb,path,ox+px(x),oy+px(y),px(iw),px(ih),{cover=true}) end
        if type(opts)~="table" or iw<=0 or ih<=0 or x<0 or y<0 or x+iw>self.w or y+ih>self.h then return false,"invalid_geometry" end
        if opts.fit~=nil and opts.fit~="contain" and opts.fit~="cover" then return false,"invalid_fit" end
        local info,err=P.image_info(path)
        if not info then return false,err end
        -- Bound decoded and scaled images for low-memory devices. Existing
        -- v3 calls retain their legacy path; the new options use safe metadata.
        if not info.bytes or info.bytes>8*1024*1024 or info.width>4096 or info.height>4096
            or info.width*info.height>4*1024*1024 then return false,"image_too_large" end
        local ax=math.max(0,math.min(1,tonumber(opts.align_x) or .5))
        local ay=math.max(0,math.min(1,tonumber(opts.align_y) or .5))
        local factor=opts.fit=="contain" and math.min(px(iw)/info.width,px(ih)/info.height)
            or math.max(px(iw)/info.width,px(ih)/info.height)
        if info.width*info.height*factor*factor>4*1024*1024 then return false,"scaled_image_too_large" end
        if opts.fit=="contain" then
            local nw,nh=math.floor(info.width*factor),math.floor(info.height*factor)
            if nw<1 or nh<1 then return false,"invalid_geometry" end
            return P.image(bb,path,ox+px(x)+math.floor((px(iw)-nw)*ax),
                oy+px(y)+math.floor((px(ih)-nh)*ay),nw,nh,{cover=true})
        end
        return P.image(bb,path,ox+px(x),oy+px(y),px(iw),px(ih),{cover=true,align_x=ax,align_y=ay})
    end
    function self.overlay(x,y,rw,rh,color,opacity)
        if x<0 or y<0 or rw<=0 or rh<=0 or x+rw>self.w or y+rh>self.h then return false,"invalid_geometry" end
        return P.overlay(bb,ox+px(x),oy+px(y),px(rw),px(rh),Canvas.token(color),opacity)
    end
    function self.tap(x, y, tw, th, fn, id)
        P.hit(view, ox + px(x), oy + px(y), px(tw), px(th), fn, "ext:" .. tostring(id or "tap"))
    end
    function self.button(label, x, y, bw, bh, fn, primary)
        Kit.button(view, bb, { x = ox + px(x), y = oy + px(y), w = px(bw), h = px(bh), label = label,
            kind = primary and "primary" or "secondary", on_tap = fn, id = "ext:" .. tostring(label) })
    end
    return self
end

local function read(ref)
    if type(ref) == "function" then return ref() end
    return ref
end

local HEIGHT = {
    tabs = function() return Kit.tabs_h() end,
    hero = function() return u(190) end,
    choices = function() return u(76) end,
    row = function(item) return Kit.row_h(item.subtitle ~= nil) end,
    toggle = function() return Kit.row_h() end,
    button = function() return Theme.btn_h() + u(16) end,
    text = function(item, w)
        return P.paragraph_height(item.text or "", w, "default", { bgcolor = Theme.bg }) + u(16)
    end,
}

local DRAW = {}

local function option(item)
    if type(item)~="table" then return item,tostring(item) end
    local value=item.value
    if value==nil then value=item end
    return value,tostring(item.label or value)
end

function DRAW.tabs(view, bb, item, x, y, w)
    local tabs = {}
    for i, tab in ipairs(item.items or {}) do
        local value, label = option(tab)
        tabs[i] = { label = label, active = value == read(item.active), id = "ext:" .. label,
            on_tap = function()
                if item.on_select then item.on_select(value) end
                view.app:refresh(true)
            end }
    end
    Kit.tabs(view, bb, { x = x - Kit.pad(), y = y, w = w + Kit.pad() * 2, items = tabs })
end

function DRAW.hero(_view, bb, item, x, y, w, h)
    local value = tostring(read(item.value) or "–")
    local caption = tostring(read(item.caption) or "")
    local face = require("ui/font"):getFace("NotoSerif-Bold.ttf", 56)
    local size = P.text_size(value, nil, "display", { face = face })
    P.text(bb, value, x + math.floor((w - size.w) / 2), y + u(24), size.w, "display", { face = face })
    local width = P.text_size(caption, nil, "quote").w
    P.text(bb, caption, x + math.max(0, math.floor((w - width) / 2)), y + h - Theme.line_h("quote") - u(10),
        math.min(w, width), "quote")
end

function DRAW.choices(view, bb, item, x, y, w, h)
    local items = item.items or {}
    local gap = u(12)
    local bw = math.floor((w - gap * (#items - 1)) / math.max(1, #items))
    local current = read(item.get)
    for i, choice in ipairs(items) do
        local value, label = option(choice)
        local bx, by, bh = x + (i - 1) * (bw + gap), y + u(8), h - u(16)
        P.stroke(bb, bx, by, bw, bh, value == current and u(3) or math.max(1, u(1)), Theme.ink)
        P.center_text_box(bb, label, bx, by, bw, bh, value == current and "control_bold" or "control")
        P.hit(view, bx, by, bw, bh, function()
            if item.set then item.set(value) end
            view.app:refresh(true)
        end, "ext:" .. label)
    end
end

function DRAW.row(view, bb, item, x, y, w, h)
    Kit.row(view, bb, { x = x, y = y, w = w, h = h, title = item.title, subtitle = item.subtitle,
        value = read(item.value), chevron = item.on_tap ~= nil, on_tap = item.on_tap,
        id = "ext:" .. tostring(item.title) })
end

function DRAW.toggle(view, bb, item, x, y, w, h)
    local on = read(item.get) == true
    Kit.row(view, bb, { x = x, y = y, w = w, h = h, title = item.title,
        toggle = on, id = "ext:" .. tostring(item.title),
        on_tap = function()
            item.set(not on)
            view.app:refresh(true)
        end })
end

function DRAW.button(view, bb, item, x, y)
    Kit.button(view, bb, { x = x, y = y + u(8), w = Kit.button_w(item.label), label = item.label,
        kind = "secondary", on_tap = item.on_tap, id = "ext:" .. tostring(item.label) })
end

function DRAW.text(_view, bb, item, x, y, w, h)
    -- TextBoxWidget's native default background is white, independently of
    -- the KOTavern palette. Match the page behind the declarative paragraph.
    P.paragraph(bb, item.text or "", x, y + u(8), w, h - u(16), "default", { bgcolor = Theme.bg })
end

local function draw_components(view, bb, page, x, y, w, h, scroll)
    local pad = Kit.pad()
    local inner = w - pad * 2
    local primary, canvas
    local list = {}
    for _i, item in ipairs(page) do
        if item.kind == "primary" then
            primary = item
        elseif item.kind == "canvas" then
            canvas = item
        elseif HEIGHT[item.kind] then
            list[#list + 1] = { h = HEIGHT[item.kind](item, inner), item = item }
        end
    end

    local bottom = y + h
    local primary_h = primary and Theme.btn_h() + u(10)
    if primary then bottom = bottom - primary_h - u(16) end
    local function draw_primary()
        Kit.button(view, bb, { x = x + pad, y = bottom + u(8), w = inner, h = primary_h, label = primary.label,
            kind = "primary", on_tap = primary.on_tap, id = "ext:primary" })
    end

    if canvas then
        if primary then draw_primary() end
        local top = y
        for _i, entry in ipairs(list) do
            DRAW[entry.item.kind](view, bb, entry.item, x + pad, top, inner, entry.h)
            top = top + entry.h
        end
        view.ext_canvas = canvas
        local ok, err = pcall(canvas.paint, painter(view, bb, x, top, w, bottom - top))
        if not ok then
            P.paragraph(bb, tostring(err), x + pad, top + u(8), inner, bottom - top - u(8), "support")
        end
        return 0
    end

    local first_hit = primary and #view.hitboxes + 1
    local max_scroll = Scroll.scrolled_list_var(view, bb, list, x, y, w, bottom - y, scroll, 0, function(entry, top)
        DRAW[entry.item.kind](view, bb, entry.item, x + pad, top, inner, entry.h)
    end, primary ~= nil)
    if primary then
        -- The list paints intersecting rows at their full height. Reserve the
        -- footer for its own control, including taps on the padding around it.
        for i = #view.hitboxes, first_hit, -1 do
            local box = view.hitboxes[i]
            local top, edge = math.max(y, box.y), math.min(bottom, box.y + box.h)
            if edge <= top then table.remove(view.hitboxes, i)
            else box.y, box.h = top, edge - top end
        end
        P.rect(bb, x, bottom, w, y + h - bottom, Theme.bg)
        draw_primary()
    end
    return max_scroll
end

function Screen.draw(view, bb, x, y, w, h, scroll)
    P.rect(bb, x, y, w, h, Theme.bg)
    local page, reason = page_of(view.app)
    if not page then
        P.paragraph(bb, reason, x + Kit.pad(), y + u(20), w - Kit.pad() * 2, h - u(40), "default")
        return 0
    end
    if page.sections then
        local spec = Extensions.screen(view.app.state.extension_screen)
        local ext = Extensions.loaded_entry(spec.owner)
        local rows = Spec.build(page, ext and ext.api.ui)
        return require("ktui/pages").settings_section(view, bb, x, y, w, h, scroll, rows)
    end
    return draw_components(view, bb, page, x, y, w, h, scroll)
end

return Screen
