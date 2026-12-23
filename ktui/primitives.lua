-- Drawing primitives for canvas-based UI.
-- Adapted from ZenPM (zenpm.koplugin/ui/primitives.lua)

local Geom = require("ui/geometry")
local ImageWidget = require("ui/widget/imagewidget")
local TextWidget = require("ui/widget/textwidget")
local TextBoxWidget = require("ui/widget/textboxwidget")

local Theme = require("ktui/theme")

local ok_ffi, ffi = pcall(require, "ffi")
if not ok_ffi then ffi = nil end

-- Hoisted once at load (audit D1): these were resolved per fill/row
-- before - the hot path paid a require + ffi.typeof on every scanline.
local BB_LIB = ok_ffi and require("ffi/blitbuffer") or nil
local PX_T = ok_ffi and ffi.typeof("ColorRGB32*") or nil

local P = {}

-- ============================================================ color fill ====
--
-- KOReader v2026.07's paintRect takes the C blitbuffer shortcut
-- (`canUseCbb()`) and paints `value:getColor8().a` - the LUMINANCE BYTE.
-- On a color (TYPE_BBRGB32) buffer every themed fill comes out GRAY while
-- the MuPDF docs/images/text keep their true colors: the gray-balloon vs
-- navy-text-stripe mismatch reported on the color emulator (invisible on
-- grayscale e-ink, where BB8 flattening is a no-op). We replicate
-- KOReader's own non-CBB RGB32 scanline fill (same code path its `else`
-- branch uses - v:getColorRGB32() copied per scanline) for RGB32 targets;
-- every other target keeps bb:paintRect exactly as before.
local TYPE_RGB32 = BB_LIB and BB_LIB.TYPE_BBRGB32 or nil

-- Per-buffer RGB32 decision, memoized (weak keys: dead buffers drop out
-- with the GC). ~130 fills per paint paid the pcall+getType probe before,
-- including on BB8 e-ink where the fast path never runs at all.
local rgb32_cache = setmetatable({}, { __mode = "k" })
local function bb_is_rgb32(bb)
    local cached = rgb32_cache[bb]
    if cached ~= nil then return cached end
    local is = false
    if TYPE_RGB32 then
        local ok_t = pcall(function()
            is = bb:getType() == TYPE_RGB32
        end)
        if not ok_t then is = false end
    end
    rgb32_cache[bb] = is
    return is
end

-- x/y/w/h are already clamped (getBoundedRect+getPhysicalRect done by the
-- caller); fills h scanlines from (x, y). The cast math is hoisted.
local function rgb32_fill_rows(bb, x, y, w, h, src)
    local data = ffi.cast("uint8_t*", bb.data)
    for j = y, y + h - 1 do
        local p = ffi.cast(PX_T, data + bb.stride * j) + x
        for i = 0, w - 1 do
            p[0] = src
            p = p + 1
        end
    end
end

-- Clamp a rect against the buffer like KOReader's scanline fill does.
local function rgb32_clamp(bb, x, y, w, h)
    local bounded = { bb:getBoundedRect(x, y, w, h) }
    x, y, w, h = bounded[1], bounded[2], bounded[3], bounded[4]
    if w <= 0 or h <= 0 then return nil end
    local rect = { bb:getPhysicalRect(x, y, w, h) }
    x, y, w, h = rect[1], rect[2], rect[3], rect[4]
    if w <= 0 or h <= 0 then return nil end
    return x, y, w, h
end

-- The guarded fast path (clamps + fills); separate so paint_fill can
-- pcall it WITHOUT allocating a closure per fill.
local function rgb32_fast_fill(bb, x, y, w, h, target)
    local cx, cy, cw, ch = rgb32_clamp(bb, x, y, w, h)
    if cx then
        rgb32_fill_rows(bb, cx, cy, cw, ch, target:getColorRGB32())
    end
end

-- True-color fill: routes RGB32 buffers through our scanline fill (the
-- CBB shortcut would flatten to gray); everything else via paintRect.
local function paint_fill(bb, x, y, w, h, color)
    local target = color or Theme.bg
    if bb_is_rgb32(bb) and type(target) == "cdata" and target.getColorRGB32 then
        local ok_f = pcall(rgb32_fast_fill, bb, x, y, w, h, target)
        if ok_f then return end
    end
    bb:paintRect(x, y, w, h, target)
end

function P.rect(bb, x, y, w, h, color)
    if w <= 0 or h <= 0 then
        return
    end
    paint_fill(bb, x, y, w, h, color or Theme.bg)
end

function P.rounded_rect(bb, x, y, w, h, color, radius)
    if w <= 0 or h <= 0 then
        return
    end
    radius = radius or Theme.metrics().radius
    -- Color targets must NOT use paintRoundedRect: its center fill runs the
    -- CBB shortcut and flattens to the luminance byte (the gray-balloon
    -- bug). Compose: true-color RING via bb:paintBorder (its C path keeps
    -- the color - verified: panel edge rings paint true) + our scanline
    -- fill for the center.
    local target = color or Theme.bg
    if bb_is_rgb32(bb) and type(target) == "cdata" and target.getColorRGB32 then
        local r = math.min(radius, math.floor(w / 2), math.floor(h / 2))
        if r <= 0 then
            paint_fill(bb, x, y, w, h, target)
            return
        end
        -- Row-scan rounded rect (paintBorder strips would flatten through
        -- the same CBB shortcut; the arcs keep color but the strips do
        -- not). Circle-math insets per row; ONE clamp covers every row
        -- (all rows sit inside the same rect - the audit's per-row
        -- getBoundedRect/getPhysicalRect pair is gone).
        local ok_scan = pcall(function()
            local cx, cy, cw, ch = rgb32_clamp(bb, x, y, w, h)
            if not cx then return end
            local src = target:getColorRGB32()
            local data = ffi.cast("uint8_t*", bb.data)
            for row = 0, ch - 1 do
                local from_edge = row
                if row >= ch - r then from_edge = ch - 1 - row end
                local inset = 0
                if from_edge < r then
                    local dy = (from_edge + 0.5) - r
                    inset = math.max(0, r - math.floor(math.sqrt(math.max(0, r * r - dy * dy)) + 0.5))
                end
                if inset * 2 < cw then
                    local row_y = cy + row
                    local p = ffi.cast(PX_T, data + bb.stride * row_y) + cx + inset
                    for i = 0, cw - inset * 2 - 1 do
                        p[0] = src
                        p = p + 1
                    end
                end
            end
        end)
        if ok_scan then
            return
        end
    end
    if bb.paintRoundedRect then
        local ok = pcall(function()
            bb:paintRoundedRect(x, y, w, h, color or Theme.bg, radius)
        end)
        if ok then
            return
        end
        ok = pcall(function()
            bb:paintRoundedRect(x, y, w, h, radius, color or Theme.bg)
        end)
        if ok then
            return
        end
    end
    P.rect(bb, x, y, w, h, color or Theme.bg)
end

function P.border(bb, x, y, w, h, size, color, radius, background)
    if w <= 0 or h <= 0 then
        return
    end
    size = size or 2
    radius = radius or Theme.metrics().radius
    color = color or Theme.border
    if bb.paintRoundedRect then
        P.rounded_rect(bb, x, y, w, h, color, radius)
        if w > size * 2 and h > size * 2 then
            P.rounded_rect(bb, x + size, y + size, w - size * 2, h - size * 2, background or Theme.panel, math.max(0, radius - size))
        end
    else
        bb:paintBorder(x, y, w, h, size, color, nil, true)
    end
end

function P.box(bb, x, y, w, h, opts)
    opts = opts or {}
    local background = opts.background or Theme.panel
    local radius = opts.radius
    if opts.border ~= false then
        P.border(bb, x, y, w, h, opts.border_size or 2, opts.border_color or Theme.border, radius, background)
    elseif radius ~= false then
        P.rounded_rect(bb, x, y, w, h, background, radius)
    else
        P.rect(bb, x, y, w, h, background)
    end
end

function P.stroke(bb, x, y, w, h, size, color)
    if w <= 0 or h <= 0 then
        return
    end
    -- paintBorder's strips flatten through the CBB shortcut on color
    -- targets (same gray-fill bug); four true-color fills instead.
    local target = color or Theme.border
    local is_rgb32 = false
    if TYPE_RGB32 then
        local ok_t = pcall(function()
            is_rgb32 = bb:getType() == TYPE_RGB32
        end)
        if not ok_t then is_rgb32 = false end
    end
    if is_rgb32 and type(target) == "cdata" and target.getColorRGB32 then
        local s = size or 2
        local ok_f = pcall(function()
            paint_fill(bb, x, y, w, s, target)
            paint_fill(bb, x, y + h - s, w, s, target)
            paint_fill(bb, x, y + s, s, h - s * 2, target)
            paint_fill(bb, x + w - s, y + s, s, h - s * 2, target)
        end)
        if ok_f then return end
    end
    bb:paintBorder(x, y, w, h, size or 2, target, nil, true)
end

-- Zen-style pill toggle (copied from ZenPM)
local function paint_zen_pill(bb, x, y, w, h, color)
    local radius = math.min(w, h) / 2
    for row = 0, h - 1 do
        local offset = (row + 0.5) - h * 0.5
        local inset = 0
        if math.abs(offset) < radius then
            inset = math.ceil(radius - math.sqrt(radius * radius - offset * offset))
        end
        local row_w = w - inset * 2
        if row_w > 0 then
            paint_fill(bb, x + inset, y + row, row_w, 1, color)
        end
    end
end

local function paint_zen_circle(bb, x, y, radius, color)
    for row = -radius, radius do
        local half = math.floor(math.sqrt(radius * radius - row * row) + 0.5)
        if half > 0 then
            paint_fill(bb, x - half, y + row, half * 2, 1, color)
        end
    end
end

-- Circular avatar helpers (ST round avatars, e-ink friendly): paint the
-- square image, then carve the 4 corners back to the background and lay a
-- 1px ring on top - no alpha compositing needed.

-- Paint the corner area of a size×size box outside its incircle with color.
function P.circle_carve(bb, x, y, size, color)
    if size <= 0 then return end
    local r = size / 2
    for row = 0, size - 1 do
        local dy = (row + 0.5) - r
        local half = math.sqrt(math.max(0, r * r - dy * dy))
        local inset = math.floor(r - half + 0.5)
        if inset > 0 then
            paint_fill(bb, x, y + row, inset, 1, color)
            paint_fill(bb, x + size - inset, y + row, inset, 1, color)
        end
    end
end

-- Corner cutout for square/rounded avatar shapes (ST avatar_styles):
-- paints the 4 corners back to the surface color with `radius` px cuts
-- (radius 0 = no-op, sharp square; size/2 = the circle carve equivalent).
-- Optional explicit box (w, h): square `size` when omitted. The landscape
-- avatar ("rect", 4:3) needs non-square corner carving.
function P.corner_carve(bb, x, y, size, radius, color, w, h)
    w = w or size
    h = h or size
    radius = math.floor(radius or 0)
    if radius <= 0 or w <= 0 or h <= 0 then return end
    radius = math.min(radius, math.floor(math.min(w, h) / 2))
    for row = 0, radius - 1 do
        local inset = radius - math.floor(math.sqrt(radius * radius - (radius - row - 0.5) ^ 2) + 0.5)
        if inset > 0 then
            local y_top = y + row
            local y_bot = y + h - 1 - row
            paint_fill(bb, x, y_top, inset, 1, color)
            paint_fill(bb, x + w - inset, y_top, inset, 1, color)
            bb:paintRect(x, y_bot, inset, 1, color)
            bb:paintRect(x + w - inset, y_bot, inset, 1, color)
        end
    end
end

-- 1px (or 2px) circle outline centered at (cx, cy).
function P.circle_ring(bb, cx, cy, r, color, thickness)
    r = math.floor(r)
    if r <= 0 then return end
    thickness = thickness or 1
    for row = -r, r do
        local half = math.floor(math.sqrt(math.max(0, r * r - row * row)) + 0.5)
        if half > 0 then
            local y = cy + row
            bb:paintRect(cx - half, y, thickness, 1, color)
            bb:paintRect(cx + half - thickness, y, thickness, 1, color)
        end
    end
end

-- Filled disc centered at (cx, cy) (kebab dots, avatars fallbacks).
function P.circle(bb, cx, cy, r, color)
    r = math.max(1, math.floor(r))
    for row = -r, r do
        local half = math.floor(math.sqrt(math.max(0, r * r - row * row)) + 0.5)
        if half > 0 then
            bb:paintRect(cx - half, cy + row, half * 2, 1, color)
        end
    end
end

-- High-contrast pill toggle, theme-aware
function P.zen_toggle(bb, x, y, w, h, enabled)
    local border = Theme.scale(2)
    local pad = Theme.scale(3)
    local knob_radius = math.max(1, math.floor(h / 2) - pad)
    local center_y = y + math.floor(h / 2)
    if enabled then
        paint_zen_pill(bb, x, y, w, h, Theme.ink)
        paint_zen_circle(bb, x + w - pad - knob_radius, center_y, knob_radius, Theme.panel)
    else
        paint_zen_pill(bb, x, y, w, h, Theme.ink)
        paint_zen_pill(bb, x + border, y + border, w - border * 2, h - border * 2, Theme.panel)
        paint_zen_circle(bb, x + border + pad + knob_radius, center_y, knob_radius, Theme.ink)
    end
end

function P.text(bb, text, x, y, width, role, opts)
    opts = opts or {}
    local widget = TextWidget:new{
        text = tostring(text or ""),
        face = opts.face or Theme.face(role),
        bold = opts.bold,
        fgcolor = opts.color or Theme.ink,
        max_width = width,
    }
    widget:paintTo(bb, x, y)
    local size = widget:getSize()
    widget:free()
    return size
end

function P.text_size(text, width, role, opts)
    opts = opts or {}
    local widget = TextWidget:new{
        text = tostring(text or ""),
        face = opts.face or Theme.face(role),
        bold = opts.bold,
        fgcolor = opts.color or Theme.ink,
        max_width = width,
    }
    local size = widget:getSize()
    widget:free()
    return size
end

function P.paragraph(bb, text, x, y, width, height, role, opts)
    opts = opts or {}
    local widget = TextBoxWidget:new{
        text = tostring(text or ""),
        face = opts.face or Theme.face(role),
        bold = opts.bold,
        fgcolor = opts.color or Theme.ink,
        bgcolor = opts.bgcolor,
        alignment = opts.align or opts.alignment or "left",
        width = width,
        height = height,
        height_adjust = true,
        height_overflow_show_ellipsis = true,
        line_height = opts.line_height,
    }
    widget:paintTo(bb, x, y)
    local size = widget:getSize()
    widget:free()
    return size
end

-- Paragraph scrolled by whole lines (no torn glyphs). Returns
-- (max_scroll_px, line_height_px) so callers can drive a scrollbar.
function P.scrollable_paragraph(bb, text, x, y, width, height, role, scroll, opts)
    opts = opts or {}
    local face = opts.face or Theme.face(role)
    local line_height = math.floor((1 + (opts.line_height or 0.3)) * face.size + 0.5)
    local top_line = math.floor((scroll or 0) / math.max(1, line_height)) + 1
    local widget = TextBoxWidget:new{
        text = tostring(text or ""),
        face = face,
        bold = opts.bold,
        fgcolor = opts.color or Theme.ink,
        bgcolor = opts.bgcolor,
        width = width,
        height = height,
        height_adjust = true,
        line_height = opts.line_height,
        virtual_line_num = top_line,
    }
    widget:paintTo(bb, x, y)
    local total_lines = #(widget.vertical_string_list or {})
    local visible_lines = widget.lines_per_page or total_lines
    line_height = widget.line_height_px or line_height
    widget:free()
    return math.max(0, total_lines - visible_lines) * line_height, line_height
end

function P.paragraph_line_count(text, width, role, opts)
    opts = opts or {}
    local widget = TextBoxWidget:new{
        text = tostring(text or ""),
        face = opts.face or Theme.face(role),
        bold = opts.bold,
        fgcolor = opts.color or Theme.ink,
        width = width,
        height = 1,
        height_adjust = true,
        line_height = opts.line_height,
    }
    local lines = #(widget.vertical_string_list or {})
    widget:free()
    return lines
end

function P.paragraph_metrics(text, width, role, opts)
    opts = opts or {}
    local widget = TextBoxWidget:new{
        text = tostring(text or ""),
        face = opts.face or Theme.face(role),
        bold = opts.bold,
        fgcolor = opts.color or Theme.ink,
        alignment = opts.align or opts.alignment or "left",
        width = width,
        height = 1,
        height_adjust = true,
        line_height = opts.line_height,
    }
    local lines = #(widget.vertical_string_list or {})
    local line_height = widget.line_height_px or 1
    local extra=widget.line_glyph_extra_height or 0
    widget:free()
    return lines, line_height, extra
end

-- Paginator uses the same native line layout as paragraph(). The strings
-- are presentation-only; soft-wrap whitespace may be omitted at line seams.
function P.paragraph_pages(text,width,height,role,opts)
    if width<=0 or height<=0 then return nil,"invalid_geometry" end
    opts=opts or {}
    local widget=TextBoxWidget:new{
        text=tostring(text or ""),face=opts.face or Theme.face(role),
        bold=opts.bold,width=width,height=1,
        height_adjust=false,line_height=opts.line_height,
    }
    local result={}
    local line_height=widget:getLineHeight()
    local per=math.floor((height-(widget.line_glyph_extra_height or 0))/line_height)
    if per<1 then widget:free();return nil,"insufficient_height" end
    local lines=widget.vertical_string_list or {}
    local chars=widget.charlist or {}
    for i=1,#lines,per do
        local page={}
        for j=i,math.min(#lines,i+per-1) do
            local line=lines[j]
            local text_line=""
            if line.end_offset and line.end_offset>=line.offset then
                if widget.use_xtext then text_line=widget._xtext:getText(line.offset,line.end_offset)
                else text_line=table.concat(chars,"",line.offset,line.end_offset) end
            end
            page[#page+1]=text_line or ""
        end
        result[#result+1]=table.concat(page,"\n")
    end
    widget:free()
    if #result==0 then result[1]="" end
    return result
end

-- Height paint WILL occupy (not the nominal lines*line_h): the widget
-- lays lines out at rounded positions, so lines*line_h drifts ~1px/line
-- short of reality (probe: 261 nominal vs 262 painted, ink ending 254).
-- Constructs the widget with paint-identical params and reads back its
-- adjusted size, so measure and paint agree by construction. Trial height
-- is one line of headroom over the metrics count (bounded buffer, no
-- 100000px allocations); empty text keeps the old metrics path so
-- zero-height empties are preserved.
function P.paragraph_height(text, width, role, opts)
    opts = opts or {}
    local str = tostring(text or "")
    if str:gsub("%s+", "") == "" then
        local lines, line_h = P.paragraph_metrics(str, width, role, opts)
        return lines * line_h
    end
    local lines, line_h = P.paragraph_metrics(str, width, role, opts)
    local widget = TextBoxWidget:new{
        text = str,
        face = opts.face or Theme.face(role),
        bold = opts.bold,
        fgcolor = opts.color or Theme.ink,
        bgcolor = opts.bgcolor,
        alignment = opts.align or opts.alignment or "left",
        width = width,
        height = lines * line_h + line_h,
        height_adjust = true,
        height_overflow_show_ellipsis = true,
        line_height = opts.line_height,
    }
    local h = widget:getSize().h
    widget:free()
    return h
end

function P.center_text(bb, text, x, y, w, role, opts)
    opts = opts or {}
    local widget = TextWidget:new{
        text = tostring(text or ""),
        face = opts.face or Theme.face(role),
        bold = opts.bold,
        fgcolor = opts.color or Theme.ink,
        max_width = w,
    }
    local size = widget:getSize()
    widget:paintTo(bb, x + math.max(0, math.floor((w - size.w) / 2)), y)
    widget:free()
    return size
end

function P.vcenter_text(bb, text, x, y, w, h, role, opts)
    opts = opts or {}
    local widget = TextWidget:new{
        text = tostring(text or ""),
        face = opts.face or Theme.face(role),
        bold = opts.bold,
        fgcolor = opts.color or Theme.ink,
        max_width = w,
    }
    local size = widget:getSize()
    widget:paintTo(bb, x, y + math.max(0, math.floor((h - size.h) / 2)))
    widget:free()
    return size
end

function P.center_text_box(bb, text, x, y, w, h, role, opts)
    opts = opts or {}
    local widget = TextWidget:new{
        text = tostring(text or ""),
        face = opts.face or Theme.face(role),
        bold = opts.bold,
        fgcolor = opts.color or Theme.ink,
        max_width = w,
    }
    local size = widget:getSize()
    widget:paintTo(
        bb,
        x + math.max(0, math.floor((w - size.w) / 2)),
        y + math.max(0, math.floor((h - size.h) / 2))
    )
    widget:free()
    return size
end


-- PNG dimensions from the IHDR chunk (pure io, no decoding). Used by
-- P.image's cover-fit mode to fill a container without stretching.
local function png_dims(file)
    local f = io.open(file, "rb")
    if not f then
        return nil
    end
    local sig = f:read(8)
    if sig ~= "\137PNG\r\n\26\n" then
        f:close()
        return nil
    end
    local ctype = f:read(8)
    local w = f:read(4)
    local h = f:read(4)
    f:close()
    if not ctype or ctype:sub(5) ~= "IHDR" or not w or not h then
        return nil
    end
    local function be32(s)
        local a, b, c, d = s:byte(1, 4)
        return (a * 16777216) + (b * 65536) + (c * 256) + d
    end
    local iw, ih = be32(w), be32(h)
    if iw and ih and iw > 0 and ih > 0 then
        return iw, ih
    end
    return nil
end

-- GIF dimensions from the logical screen descriptor (pure io, no
-- decoding): 6-byte signature, then little-endian u16 width/height.
local function gif_dims(file)
    local f = io.open(file, "rb")
    if not f then
        return nil
    end
    local head = f:read(10)
    f:close()
    if not head or #head < 10 or head:sub(1, 3) ~= "GIF" then
        return nil
    end
    local function le16(s)
        local a, b = s:byte(1, 2)
        return a + b * 256
    end
    local iw, ih = le16(head:sub(7, 8)), le16(head:sub(9, 10))
    if iw > 0 and ih > 0 then
        return iw, ih
    end
    return nil
end

-- SVG icons render at the exact requested size only when ImageWidget gets NO
-- scale_factor (nil lets renderSVGImageFile map the viewBox onto w×h); any
-- numeric scale_factor makes it aspect-keep instead.
local function exact_size_svg_icon(file, opts)
    return opts
        and opts.is_icon
        and tostring(file):lower():match("%.svg$") ~= nil
end

function P.image(bb, file, x, y, w, h, opts)
    if not file or file == "" then
        return false
    end
    opts = opts or {}
    -- Cover mode: fill the box, cropping the overflow (like CSS object-fit:
    -- cover). Built from primitives we verified, NOT ImageWidget paint modes:
    -- a paint with scale_factor ignores our box (it paints the full scaled
    -- bitmap from (x,y) with no clip) and center_x/y_ratio only apply to some
    -- render branches - the mix produced oversized/zoomed crops. Instead:
    -- decode at NATIVE size (the decoded buffer, not image_dims, is the truth
    -- for delta-encoded GIFs whose frame 0 differs from the canvas), scale it
    -- EXACTLY to the cover dims via ImageWidget{image=bb, width, height}
    -- (verified: scales to exactly WxH), then blit the CENTER w×h window onto
    -- the target ourselves. Nothing can overflow the box.
    if opts.cover and w > 0 and h > 0 then
        local ok1, base = pcall(function()
            return ImageWidget:new{ file = file, alpha = opts.alpha ~= false,
                file_do_cache = true }
        end)
        if ok1 and base then
            local success = false
            pcall(function()
                local size = base:getSize()
                local src = base._bb
                if size and size.w > 0 and size.h > 0 and src then
                    local scale = math.max(w / size.w, h / size.h)
                    local sw = math.max(w, math.ceil(size.w * scale))
                    local sh = math.max(h, math.ceil(size.h * scale))
                    local scaled = ImageWidget:new{
                        image = src, image_disposable = false,
                        width = sw, height = sh,
                        alpha = opts.alpha ~= false,
                    }
                    pcall(function()
                        local ss = scaled:getSize()
                        local sbb = scaled._bb
                        if ss and sbb then
                            local bw, bh = sbb:getWidth(), sbb:getHeight()
                            if bw > 0 and bh > 0 then
                                local fw = math.min(w, bw)
                                local fh = math.min(h, bh)
                                local ax=math.max(0,math.min(1,tonumber(opts.align_x) or .5))
                                local ay=math.max(0,math.min(1,tonumber(opts.align_y) or .5))
                                local sx = math.floor((bw - fw) * ax)
                                local sy = math.floor((bh - fh) * ay)
                                -- Alpha-carrying sources blend; raw blit as
                                -- the fallback (opaque covers look identical).
                                local okb = pcall(function()
                                    bb:alphablitFrom(sbb, x, y, sx, sy, fw, fh)
                                end)
                                if not okb then
                                    bb:blitFrom(sbb, x, y, sx, sy, fw, fh)
                                end
                                -- Carve rounded corners over the blit
                                -- (page background over the corner overflow).
                                if opts.radius and opts.radius > 0 then
                                    local r = math.min(opts.radius,
                                        math.floor(math.min(fw, fh) / 2))
                                    local corner_bg = opts.corner_color or Theme.bg
                                    for row = 0, r - 1 do
                                        local dy = (row + 0.5) - r
                                        local half = math.sqrt(math.max(0, r * r - dy * dy))
                                        local inset = math.floor(r - half + 0.5)
                                        if inset > 0 then
                                            bb:paintRect(x, y + row, inset, 1, corner_bg)
                                            bb:paintRect(x + fw - inset, y + row, inset, 1, corner_bg)
                                            bb:paintRect(x, y + fh - r + row, inset, 1, corner_bg)
                                            bb:paintRect(x + fw - inset, y + fh - r + row, inset, 1, corner_bg)
                                        end
                                    end
                                end
                                success = true
                            end
                        end
                    end)
                    if scaled.free then scaled:free() end
                end
            end)
            if base.free then base:free() end
            if success then return true end
        end
        -- Decode failed: fall through to contain mode
    end
    -- Contain / icon mode (scale_factor=0 auto-fits within bounds).
    local ok, widget = pcall(function()
        local image_opts = {
            file = file,
            width = w,
            height = h,
            alpha = opts.alpha ~= false,
            is_icon = opts.is_icon,
            file_do_cache = true,
        }
        if not exact_size_svg_icon(file, opts) then
            image_opts.scale_factor = opts.scale_factor or 0
        end
        return ImageWidget:new(image_opts)
    end)
    if not ok or not widget then
        return false
    end
    -- Invert the rasterized ink (black <-> white) for icons on dark surfaces
    -- (filled pills, inverted theme). Alpha is preserved, so the silhouette
    -- stays clean; the double invert restores the cached bb afterwards.
    if opts.invert then
        pcall(function() widget:getSize() end)
    end
    if opts.invert and widget._bb then
        widget._bb:invert()
    end
    local painted = pcall(function()
        widget:paintTo(bb, x, y)
    end)
    if opts.invert and widget._bb then
        widget._bb:invert()
    end
    if widget.free then
        widget:free()
    end
    -- Rounded corners (cover path carves them too, see above): paint the
    -- page background over the corner overflow. Cheap, deterministic.
    if opts.radius and opts.radius > 0 and painted then
        local r = math.min(opts.radius, math.floor(math.min(w, h) / 2))
        if r > 0 then
            pcall(function()
                local corner_bg = opts.corner_color or Theme.bg
                for row = 0, r - 1 do
                    local dy = (row + 0.5) - r
                    local half = math.sqrt(math.max(0, r * r - dy * dy))
                    local inset = math.floor(r - half + 0.5)
                    if inset > 0 then
                        bb:paintRect(x, y + row, inset, 1, corner_bg)
                        bb:paintRect(x + w - inset, y + row, inset, 1, corner_bg)
                        bb:paintRect(x, y + h - r + row, inset, 1, corner_bg)
                        bb:paintRect(x + w - inset, y + h - r + row, inset, 1, corner_bg)
                    end
                end
            end)
        end
    end
    return painted
end

-- webp_dims parses the WebP container header (RIFF/VP8, VP8L or VP8X)
-- and returns width, height - used by image_dims for the cover crop
-- (remote thumbnails are typically WebP; png_dims cannot read them).
local function webp_dims(file)
    local f = io.open(file, "rb")
    if not f then
        return nil
    end
    local head = f:read(30)
    f:close()
    if not head or #head < 16 or head:sub(1, 4) ~= "RIFF" or head:sub(9, 12) ~= "WEBP" then
        return nil
    end
    local chunk = head:sub(13, 16)
    local function u16(s)
        local a, b = s:byte(1, 2)
        return a + b * 256
    end
    local function u24(s)
        local a, b, c = s:byte(1, 3)
        return a + b * 256 + c * 65536
    end
    if chunk == "VP8 " and #head >= 30 then
        -- lossy: frame tag (3) + sync 0x9D012A (3) then 14-bit dims
        if head:byte(24) == 0x9D and head:byte(25) == 0x01 and head:byte(26) == 0x2A then
            local w = head:byte(27) + head:byte(28) * 256
            local h = head:byte(29) + head:byte(30) * 256
            w = w % 16384
            h = h % 16384
            if w > 0 and h > 0 then return w, h end
        end
    elseif chunk == "VP8L" and #head >= 25 then
        -- lossless: signature 0x2F then 14-bit packed dims
        if head:byte(21) == 0x2F then
            local b1, b2, b3, b4 = head:byte(22, 25)
            local w = 1 + ((b1 % 64) + b2 * 64) % 16384
            local h = 1 + (b2 / 64 + (b3 % 16) * 4) % 16384
            w = math.floor(w)
            h = math.floor(h)
            if w > 0 and h > 0 then return w, h end
        end
    elseif chunk == "VP8X" and #head >= 30 then
        -- extended: 24-bit minus-one dims at offset 24 (canvas width/height)
        local w = u24(head:sub(25, 27)) + 1
        local h = u24(head:sub(28, 30)) + 1
        if w > 0 and h > 0 then return w, h end
    end
    return nil
end

local function jpeg_dims(file)
    local f=io.open(file,"rb")
    if not f then return nil end
    local function read()
        if f:read(2)~="\255\216" then return nil end
        for _=1,512 do
            local marker=f:read(1)
            if marker~="\255" then return nil end
            repeat marker=f:read(1) until marker~="\255"
            if not marker then return nil end
            local n=marker:byte()
            if n==0xd9 or n==0xda then return nil end
            local len=f:read(2)
            if not len or #len~=2 then return nil end
            local size=len:byte(1)*256+len:byte(2)
            if size<2 then return nil end
            if n>=0xc0 and n<=0xcf and n~=0xc4 and n~=0xc8 and n~=0xcc then
                local d=f:read(5)
                if not d or #d~=5 then return nil end
                local h,w=d:byte(2)*256+d:byte(3),d:byte(4)*256+d:byte(5)
                if w>0 and h>0 then return w,h end
                return nil
            end
            if not f:seek("cur",size-2) then return nil end
        end
    end
    local w,h=read();f:close();return w,h
end

-- image_dims returns the intrinsic pixel size of PNG or WebP files
-- (remote thumbnails are typically WebP; png_dims cannot read them).
function P.image_dims(file)
    if not file or file == "" then return nil end
    if file:lower():match("%.jpe?g$") then return jpeg_dims(file) end
    if file:lower():match("%.png$") then
        return png_dims(file)
    end
    if file:lower():match("%.webp$") then
        return webp_dims(file)
    end
    if file:lower():match("%.gif$") then
        return gif_dims(file)
    end
    local w, h = png_dims(file)
    if w then return w, h end
    return webp_dims(file)
end

-- Metadata without decoding an image. Header dimensions are encoded pixels
-- (EXIF orientation may change the decoder's presentation).
function P.image_info(file, decode)
    if type(file)~="string" then return nil,"invalid_path" end
    local f=io.open(file,"rb")
    if not f then return nil,"file_not_found" end
    local bytes=f:seek("end");f:close()
    local ok,w,h=pcall(P.image_dims,file)
    if not ok or not w or not h then return nil,"unsupported_image" end
    if decode == true then
        local rendered, bb = pcall(function()
            return require("ui/renderimage"):renderImageFile(file, false, 1, 1)
        end)
        if not rendered or not bb then return nil,"unsupported_image" end
        bb:free()
    end
    return {width=w,height=h,bytes=bytes}
end

function P.overlay(bb,x,y,w,h,color,opacity)
    local c=color:getColorRGB32()
    local alpha=math.floor(math.max(0,math.min(1,tonumber(opacity) or 1))*255+.5)
    if alpha==0 then return true end
    bb:blendRectRGB32(x,y,w,h,BB_LIB.ColorRGB32(c.r,c.g,c.b,alpha))
    return true
end

function P.image_dimensions(file, max_width, max_height)
    if not file or file == "" or not max_width or max_width <= 0 then
        return nil
    end
    local ok, widget = pcall(function()
        return ImageWidget:new{
            file = file,
            width = max_width,
            height = max_height or max_width,
            scale_factor = 0,
            alpha = true,
            file_do_cache = true,
        }
    end)
    if not ok or not widget then
        return nil
    end
    local width, height
    local measured = pcall(function()
        local size = widget:getSize()
        local image = widget._bb
        if image then
            local image_width, image_height = image:getWidth(), image:getHeight()
            if image_width > 0 and image_height > 0 then
                width = math.min(max_width, image_width)
                height = math.max(1, math.floor(image_height * width / image_width + 0.5))
                if max_height and height > max_height then
                    height = max_height
                    width = math.max(1, math.floor(image_width * height / image_height + 0.5))
                end
            end
        end
        if not width and size and size.w and size.h and size.w > 0 and size.h > 0 then
            width = math.min(max_width, size.w)
            height = math.max(1, math.floor(size.h * width / size.w + 0.5))
            if max_height and height > max_height then
                height = max_height
                width = math.max(1, math.floor(size.w * height / size.h + 0.5))
            end
        end
    end)
    widget:free()
    if not measured then
        return nil
    end
    return width, height
end



function P.dim(bb, x, y, w, h, by)
    if w <= 0 or h <= 0 or not bb.lightenRect then
        return
    end
    pcall(function()
        bb:lightenRect(x, y, w, h, by or 0.5)
    end)
end

-- Theme-aware scrim behind modal surfaces: darkens the page on the light
-- theme, lightens it on the inverted one (P.dim only lightens, which is
-- invisible over a white background).
function P.scrim(bb, x, y, w, h, by)
    if w <= 0 or h <= 0 then
        return
    end
    by = by or 0.25
    if Theme.get_theme() == "inverted" then
        P.dim(bb, x, y, w, h, by)
    elseif bb.darkenRect then
        pcall(function()
            bb:darkenRect(x, y, w, h, by)
        end)
    else
        P.dim(bb, x, y, w, h, by)
    end
end

function P.hit(app, x, y, w, h, callback, label)
    table.insert(app.hitboxes, {
        x = x, y = y, w = w, h = h,
        callback = callback,
        label = label,
    })
end


-- Long-press hitbox: taps are consumed by an explicit no-op (same sweep
-- semantics as a tap callback); AppView:onHoldKotavern fires on_hold for
-- the topmost match. Never leave callback nil: onTapKotavern calls it.
function P.hit_hold(app, x, y, w, h, on_hold, label)
    table.insert(app.hitboxes, {
        x = x, y = y, w = w, h = h,
        callback = function() end,
        on_hold = on_hold,
        label = label,
    })
end

function P.contains(box, x, y)
    return x >= box.x and x <= box.x + box.w and y >= box.y and y <= box.y + box.h
end

function P.geom(x, y, w, h)
    return Geom:new{ x = x, y = y, w = w, h = h }
end

return P
