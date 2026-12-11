-- KtHTML: literal HTML+CSS rendered by MuPDF.
--
-- The old uidsl node engine is retired (kept nothing behind); this module
-- hosts REAL html/css documents through KOReader's own pipeline:
-- HtmlBoxWidget (ffi/mupdf story API) renders, we handle geometry (two
-- scroll modes), taps (own hitbox -> getLinkByPosition, never the global
-- tap_to_follow_links switch) and lifecycle (free on navigate).
--
-- Public surface (all guarded, never throws to the paint path):
--   KtHTML.chat_css()                  -> zero-margin CSS for chat bubbles
--   KtHTML.theme_css()                 -> CSS string generated from Theme
--   KtHTML.render_body(template, app)  -> state-templated HTML
--   KtHTML.page_path(name)             -> themes/pages/<name> path
--   KtHTML.page_exists(name)           -> bool (never writes)
--   KtHTML.install_sandbox(force)      -> ok, errcode (never overwrites
--                                         unless force; user-owned file)
--   KtHTML.prepare(app, page, actions)  -> src {body, css, mtime}, errors
--                                      (string-level only: lint before layout)
--   KtHTML.ensure(app, view, page, src, w, h, opts)
--                                      -> doc (cached by file mtime + theme
--                                         + mode; opts.paginated)
--   KtHTML.current(app, page)          -> cached doc or nil
--   KtHTML.paint_window(doc, bb, x, y, w, h, scroll)
--                                      -> paints the visible window
--   KtHTML.paint_anims(doc, bb, bx, by, w, h, pageno)
--                                      -> overlays current anim frames
--   KtHTML.paint_link_hits(doc, view, page, bx, by, w, h, pageno, actions)
--                                      -> touch-sized hitboxes for links
--   KtHTML.fire_link(app, page, actions, uri) -> scheme dispatch
--   KtHTML.page_links(doc, pageno) -> cached page links (no per-tap scan)
--   KtHTML.check_anim(name) / anim_dir(name) / prune_anim_players(...)
--                                      -> animation plumbing
--   KtHTML.tap(doc, app, page, actions, lx, ly)
--                                      -> true when a kt: link consumed it
--   KtHTML.invalidate(app, page)       -> drop the cached doc
--   KtHTML.free_all(app)               -> free every cached doc
--
-- State templates in the HTML (substituted per render from app.state):
--   {{s:path}}         -> html-escaped tostring(value)
--   {{c:path:class}}    -> class when the value is truthy, else ""
--   {{px:path:mult}}    -> floor(number * mult) .. "px" (margins/widths)
--   {{e:path:fallback}} -> escaped value, or fallback when nil/""
--   {{t:path:a|b}}      -> escaped a when truthy, else escaped b (split on
--                          the FIRST |; texts may hold colons, not } or |)
--
-- Link scheme (tap -> action -> full re-render, the e-ink way):
--   kt:nav:PAGE        -> app:navigate(PAGE)
--   kt:back            -> app:go_back()
--   kt:toggle:PATH     -> settings.* via App:toggle_setting (saved),
--                         anything else flips in memory + refresh
--   kt:input:PATH      -> Modals.input dialog, saves back, refreshes
--   kt:action:NAME[:ID]-> actions[NAME](ID); unknown names are visible
--                         errors, never silent dead taps
--   kt:anim:NAME       -> animated sprite overlay (GifAnim over the MuPDF
--                         bitmap, rect from the link box; tap consumes and
--                         does nothing by design). NAME is a bare frames
--                         subdir of assets/ (pre-composited full frames).
-- No press flash by design: every tap already ends in a full refresh, and
-- the app's native buttons don't flash either (extra flashes = ghosting).
--
-- Scroll modes: tall bitmap + pixel scroll (default, reuses Scroll as-is)
-- or pagination (layout at viewport height, scroll quantizes to pages).
-- Tall mode auto-falls-back to pagination when the doc paginates.

local Geom = require("ui/geometry")
local HtmlBoxWidget = require("ui/widget/htmlboxwidget")
local logger = require("logger")
local P = require("ktui/primitives")
local Theme = require("ktui/theme")
local Constants = require("kt/core/constants")

local lfs_ok, lfs = pcall(require, "libs/libkoreader-lfs")
if not lfs_ok or not lfs then
    local ok2, lfs2 = pcall(require, "lfs")
    lfs = ok2 and lfs2 or nil
end

local KtHTML = {}

-- Tall-bitmap ceiling (w x TALL_H x 1 byte). The tall height itself is
-- sized per document (N viewport pages always cover the content:
-- fragmentation only adds pages, never shrinks them), so small docs get
-- small bitmaps and fast scans; past the ceiling the doc paginates and
-- tall mode auto-falls-back to pagination for that paint.
KtHTML.TALL_H = 10000
-- Max cached tall-total shapes (body+css+font+width -> scanned total px).
-- Each entry is one number; the sandbox/chat keys are naturally few - the
-- cap only guards pathological churn (e.g. editors looping font changes).
KtHTML.TALL_CACHE_MAX = 32

-- Content height by pixel scan. Two MuPDF behaviors kill layout-based
-- measuring, both probe-verified: getUsedBBox reports the FULL page for
-- HTML, and pagination never triggers below an internal minimum page
-- height (two paragraphs still fit "one page" at h=1). So scan the
-- rendered tall bitmap itself bottom-up for the last non-background row
-- (the same bitmap paint_window blits from - already cached, no extra
-- render). ±4px precision, one-time cost per file/theme change.
-- bg: the doc's own background color (hex); defaults to Theme.bg for the
-- legacy callers. Dark chat themes must not scan against the app palette.
function KtHTML.scan_bottom(bb, w, bg)
    if not bb then return nil end
    local bw, bh = bb:getWidth(), bb:getHeight()
    if not bw or not bh or bw <= 0 or bh <= 0 then return nil end
    local br, bgc, bbq = 255, 255, 255
    pcall(function()
        local c = Theme.bg
        br, bgc, bbq = c:getR(), c:getG(), c:getB()
    end)
    if type(bg) == "string" and bg ~= "" then
        local c = tonumber(bg:sub(2, 3), 16)
        local g = tonumber(bg:sub(4, 5), 16)
        local b = tonumber(bg:sub(6, 7), 16)
        if c and g and b then
            br, bgc, bbq = c, g, b
        end
    end
    w = math.min(w or bw, bw)
    for y = bh - 1, 0, -4 do
        for x = 0, w - 1, 4 do
            local ok, px = pcall(function() return bb:getPixel(x, y) end)
            if ok and px then
                local ok2, r, g, b = pcall(function()
                    return px:getR(), px:getG(), px:getB()
                end)
                if ok2 and (r ~= br or g ~= bgc or b ~= bbq) then
                    return math.min(bh, y + 4)
                end
            end
        end
    end
    return nil
end

-- Layout-only height measurement (the chat-freeze fix). The measure pass must
-- NOT build a bitmap: it lays the body out at a tall probe page and reads the
-- content height from the used box. The transparent CSS is mandatory: with an
-- opaque body background MuPDF paints the whole page and the used box reports
-- the full probe height instead of the content height.
KtHTML.MEASURE_H = 65536
KtHTML.MEASURE_CSS = "\nhtml,body{background:transparent !important;} *{background:transparent !important;}"

-- Height of the laid-out body in CSS pixels, or nil when the content does not
-- fit a single page at the probe height (the caller then uses the canvas
-- renderer). Never renders a bitmap and always closes the MuPDF document.
function KtHTML.measure_body(body, css, base_px, width, opts)
    if type(body) ~= "string" or body == "" then return nil end
    width = tonumber(width) or 600
    local probe = (opts and tonumber(opts.probe_h)) or KtHTML.MEASURE_H
    if probe <= 0 then return nil end
    local widget = HtmlBoxWidget:new{ dimen = Geom:new{ w = width, h = probe } }
    local ok = pcall(function()
        widget:setContent(body, (css or "") .. KtHTML.MEASURE_CSS,
            base_px, false, nil, Constants.PLUGIN_DIR .. "/assets")
    end)
    local height = nil
    if ok and widget.page_count == 1 then
        local ok2, h = pcall(function() return widget:getSinglePageHeight() end)
        if ok2 and type(h) == "number" then height = h end
    end
    pcall(function() widget:free() end)
    return height
end

-- Blitbuffer color -> #rrggbb. NEVER compare colors to nil with ~= : LuaJIT
-- routes even `cdata ~= nil` through __eq and crashes ("attempt to index
-- local 'color'"). type() never triggers metamethods (same guard as icons).
function KtHTML.css_hex(color, fallback)
    if type(color) == "cdata" then
        local ok, r, g, b = pcall(function()
            return color:getR(), color:getG(), color:getB()
        end)
        if ok and r and g and b then
            return string.format("#%02x%02x%02x",
                math.max(0, math.min(255, r)),
                math.max(0, math.min(255, g)),
                math.max(0, math.min(255, b)))
        end
    end
    return fallback or "#000000"
end

-- Base stylesheet generated from the live Theme (string.format = our
-- "variables": no var() needed, MuPDF wouldn't have it anyway). The file's
-- own <style> block is appended AFTER this, so author rules win ties.
-- CSS for the experimental chat HTML renderer (ui_smoke: chat messages).
-- Unlike the sandbox pages (theme_css), chat bubbles need ZERO margins:
-- MuPDF's default @page margin is ~4.2em (probe-verified) and read as
-- unexplained dead space INSIDE a bubble; the panel band outside the text
-- must measure only the text itself. body background is set but the widget
-- bitmap box is cropped to the scanned text band, so the bubble's own
-- panel color (painted by chat_bubbles around the blit) stays visible.
local BOLD_TAGS = { b = true, strong = true, th = true, h1 = true, h2 = true,
    h3 = true, h4 = true, h5 = true, h6 = true }
local ITALIC_TAGS = { i = true, em = true, cite = true, var = true, dfn = true, address = true }

-- MuPDF loads every @font-face of a document, and a message is one document:
-- keep the bold and italic faces only when the body can use them (about 3x
-- faster to measure plain text). Author CSS may style anything.
function KtHTML.used_faces(body, css, custom_css)
    if custom_css and custom_css ~= "" then return css end
    local bold, italic = false, false
    for tag in tostring(body):gmatch("<([%a][%w]*)") do
        tag = tag:lower()
        bold = bold or BOLD_TAGS[tag] or false
        italic = italic or ITALIC_TAGS[tag] or false
    end
    return (css:gsub("@font%-face%s*%b{}", function(face)
        if face:find("font-weight: bold", 1, true) and not bold then return "" end
        if face:find("font-style: italic", 1, true) and not italic then return "" end
        return face
    end))
end

function KtHTML.chat_css(resolved)
    -- `resolved` = ChatTheme.resolved(app) output: theme colors/text knobs
    -- already merged with the plain settings and the live palette. nil
    -- (probes/legacy callers) builds straight from the Theme defaults.
    -- body bg = the chat surface (chat_bubbles blits the opaque MuPDF
    -- bitmap over the panel) and scan_bottom must compare against the
    -- SAME color, so callers pass it down.
    -- PROBE-VERIFIED limits of this MuPDF (all still true):
    -- span background paints ONLY with display:inline-block AND stretches
    -- the full line when alone on its row (fine for the spoiler mask); inline
    -- (non-block) span backgrounds are IGNORED. <s> does line-through. <a>
    -- needs !important on color - MuPDF's own blue UA rule beats a plain
    -- a{color}. Spoilers are <a class="ktspl"> (masked bar;
    -- text-decoration:none keeps the anchor underline from cutting the bar);
    -- .ktsplopen comes AFTER and re-paints the revealed span with surface +
    -- text (same inline-block box, so masked/revealed geometry is identical).
    -- PROBE-VERIFIED additions:
    -- * @font-face src accepts an ABSOLUTE file path - the user's custom
    --   chat font rides in as family 'KTUser' BEFORE 'KTMain' so
    --   it shadows every merged face (KTMain stays listed for fallback).
    -- * body{font-size: Npx} IS honored and layers on top of the
    --   default_font_size layout parameter - chat_font_size support.
    -- * body{line-height: N} IS honored (probe: 1.2 vs 2.0 spreads rows);
    --   chat line_spacing maps to 1.2 * N/100 (100 = MuPDF's default).
    -- * Emoji: MuPDF does NO per-glyph fallback across the font-family
    --   list (the KTEmoji-chain era was ALL tofu - "emoji ink" probe read
    --   the tofu box outline; the U+E000 control exposed it). The fix is
    --   assets/sans-x-*.ttf: NotoSans + NotoEmoji MERGED into one file
    --   (tools/merge_emoji_font.py), so every glyph lives in the face
    --   MuPDF picks. Probe: U+2705 ink 240 vs tofu-control 41.
    -- * rgba() is IGNORED (probe) - the theme engine composites alpha in
    --   Lua and only hex colors reach this stylesheet.
    -- custom CSS (ST custom_css parity) is appended LAST so author rules
    -- win every tie.
    local r = resolved
    if not r then
        r = {
            font_file = "", font_size = 0, font_scale = 1, line_spacing = 100,
            custom_css = "",
            colors = {
                surface = KtHTML.css_hex(Theme.chat_bg, "#ffffff"),
                text = KtHTML.css_hex(Theme.ink, "#000000"),
                ai_panel = KtHTML.css_hex(Theme.chat_panel, "#ffffff"),
                user_panel = KtHTML.css_hex(Theme.chat_panel_user, "#ffffff"),
                border = KtHTML.css_hex(Theme.soft, "#d8d8d8"),
                italics = KtHTML.css_hex(Theme.ink, "#000000"),
                quote = KtHTML.css_hex(Theme.muted, "#999999"),
                mask = KtHTML.css_hex(Theme.muted, "#999999"),
                mask_text = "#161616",
            },
        }
    end
    local c = r.colors
    local font_block = ""
    if r.font_file and r.font_file ~= "" then
        font_block = font_block .. string.format(
            "@font-face { font-family: 'KTUser'; src: url('%s'); }\n",
            r.font_file:gsub("'", ""))
    end
    local size_px = math.floor(tonumber(r.font_size) or 0)
    local size_css = size_px > 0 and string.format("font-size: %dpx;", size_px) or ""
    local lh = 1.2 * ((tonumber(r.line_spacing) or 100) / 100)
    local lh_css = string.format("line-height: %.2f;", lh)
    local user_css = tostring(r.custom_css or "")
    -- The script look reads like a page: serif speech.
    local face = Theme.get_bubble_style() == "script" and "serif" or "sans"
    return string.format([[
%s@font-face { font-family: 'KTMain'; src: url('%s-x-regular.ttf'); }
@font-face { font-family: 'KTMain'; font-weight: bold; src: url('%s-x-bold.ttf'); }
@font-face { font-family: 'KTMain'; font-style: italic; src: url('%s-x-italic.ttf'); }
@page { margin: 0; }
body { margin: 0; padding: 0; %s %s background: %s; color: %s; font-family: 'KTUser', 'KTMain', sans-serif; }
p { margin: 0; }
b { font-weight: bold; }
s { text-decoration: line-through; }
i { font-style: italic; color: %s; }
q { color: %s; }
.ktcode { font-family: monospace; }
p.ktfence { background: %s; color: %s; font-family: monospace; white-space: pre-wrap; }
.ktspl { display: inline-block; background: %s; color: %s !important; text-decoration: none !important; }
.ktsplopen { background: %s; color: %s !important; }
.ktq { color: %s; }
a { color: %s !important; text-decoration: underline; }
%s
]],
        font_block,
        face, face, face,
        size_css,
        lh_css,
        c.surface,
        c.text,
        c.italics,
        c.quote,
        c.mask,
        c.mask_text or "#161616",
        c.mask,
        c.mask,
        c.surface,
        c.text,
        c.quote,
        c.text,
        user_css)
end


function KtHTML.theme_css()
    local font_px = Theme.scale(Theme.get_base_font_size())
    local css = string.format([[
@font-face { font-family: 'KTSans'; src: url('sans-regular.ttf'); }
@font-face { font-family: 'KTSans'; font-weight: bold; src: url('sans-bold.ttf'); }
@font-face { font-family: 'KTSans'; font-style: italic; src: url('sans-italic.ttf'); }
body { margin: 0; background: %s; color: %s; font-family: 'KTSans', 'Noto Sans', sans-serif; }
h1 { font-size: %dpx; font-weight: bold; margin: 0 0 6px 0; }
h2 { font-size: %dpx; font: bold; margin: 0 0 4px 0; }
p { margin: 0 0 6px 0; }
a { color: %s !important; text-decoration: none !important; }
.ktbtnink { color: transparent !important; text-decoration: none !important; }
/* RULE: any color that must show on an <a> needs !important too - the base
   a{color} above beats MuPDF's blue UA rule, so a plain state color would
   lose to IT and paint dark-on-dark (unreadable ON pills). Specificity
   then decides among !importants correctly. */
.card { border: 1px solid %s; background: %s; padding: 10px; margin: 0 0 10px 0; }
.hero { background: %s; padding: 12px; margin: 0 0 10px 0; }
.muted { color: %s; }
.center { text-align: center; }
.right { text-align: right; }
/* PATTERN (probe-backed): a lone inline-block <a> stretches to the FULL
   line width in MuPDF - bars, not compact buttons. Compact side-by-side
   pills require the table pattern below (shrink-wrapped cells): one
   <tr> per row, one <td class=\"pcell\"> per pill. The hit layer spans
   both shapes (bar for .pill, cell for .pcell bars), so taps match
   paint in either form. */
.pill { display: inline-block; border: 1px solid %s; padding: 10px 16px; margin: 0 4px 6px 0; font-weight: bold; text-align: center; }
.pill.primary { background: %s; color: %s !important; }
/* Compact pill rows: cells shrink-wrap their text; border-spacing is the
   pill gap. Variants ride the cell class (color on the <a> needs
   !important - same UA-sheet rule as every anchor). */
table.prow { border-collapse: separate; border-spacing: 5px 0; margin: 0 0 6px 0; }
table.prow td.pcell { border: 1px solid %s; background: %s; padding: 10px 16px; text-align: center; font-weight: bold; }
table.prow td.pcell a { color: %s !important; text-decoration: none !important; }
table.prow td.pcell.primary { background: %s; }
table.prow td.pcell.primary a { color: %s !important; }
table.prow td.pcell.secondary { background: %s; }
table.prow td.pcell.ghost { border: none; }
table.prow td.plain { border: none; background: none; padding: 0 8px; vertical-align: middle; }
/* NOTE: cell class is 'chipc', NOT 'chip' - .chip carries
   display:inline-block (span chips) which, applied to a td, busts the
   table layout (cells stack full-width; probe-verified). */
table.prow td.pcell.chipc { padding: 2px 8px; font-weight: normal; color: %s; }
table.fila { width: 100%%; margin: 0 0 6px 0; }
table.fila td { vertical-align: middle; padding: 2px 6px 2px 0; }
code { background: %s; padding: 0 4px; font-family: monospace; }
pre { background: %s; padding: 8px; font-family: monospace; }
hr { border: none; border-top: 1px solid %s; margin: 8px 0; }
img { vertical-align: middle; }
]],
        KtHTML.css_hex(Theme.bg, "#ffffff"),
        KtHTML.css_hex(Theme.ink, "#000000"),
        font_px + 5, font_px + 2,
        KtHTML.css_hex(Theme.ink, "#000000"),
        KtHTML.css_hex(Theme.border, "#000000"),
        KtHTML.css_hex(Theme.panel, "#ffffff"),
        KtHTML.css_hex(Theme.soft, "#cccccc"),
        KtHTML.css_hex(Theme.muted, "#666666"),
        KtHTML.css_hex(Theme.muted, "#666666"),
        KtHTML.css_hex(Theme.button_bg, "#000000"),
        KtHTML.css_hex(Theme.button_text, "#ffffff"),
        KtHTML.css_hex(Theme.border, "#000000"),
        KtHTML.css_hex(Theme.panel, "#ffffff"),
        KtHTML.css_hex(Theme.ink, "#000000"),
        KtHTML.css_hex(Theme.button_bg, "#000000"),
        KtHTML.css_hex(Theme.button_text, "#ffffff"),
        KtHTML.css_hex(Theme.panel, "#ffffff"),
        KtHTML.css_hex(Theme.muted, "#666666"),
        KtHTML.css_hex(Theme.soft, "#cccccc"),
        KtHTML.css_hex(Theme.soft, "#cccccc"),
        KtHTML.css_hex(Theme.soft, "#cccccc"))
    -- Component library (buttons, fields, switches, chips, segmented,
    -- progress, avatars). Pure CSS over <a>/div/span/table + kt: links; the
    -- engine never changes for these. Device-verify list: border-radius,
    -- SVG <img>, table fidelity (each marked in the sandbox demos).
    css = css .. string.format([[
.pill.secondary { background: %s; color: %s; }
.pill.ghost { border: none; background: %s; }
.pill.on { background: %s; color: %s !important; }
a.field { display: block; border: 1px solid %s; background: %s; color: %s !important; padding: 8px 10px; margin: 0 0 6px 0; }
.field .hint { color: %s !important; }
.switchstate { font-weight: bold; }
.chip { display: inline-block; border: 1px solid %s; color: %s; font-size: 85%%; padding: 2px 8px; margin: 0 4px 4px 0; }
table.seg { width: 100%%; border: 1px solid %s; margin: 0 0 6px 0; }
table.seg td { text-align: center; padding: 8px 4px; }
table.seg td.on { background: %s; color: %s !important; }
.pbar { border: 1px solid %s; padding: 2px; margin: 0 0 6px 0; }
.pfill { background: %s; height: 10px; }
img.avatar { width: 48px; height: 48px; }
.round { border-radius: 50%%; }
]],
        KtHTML.css_hex(Theme.panel, "#ffffff"),
        KtHTML.css_hex(Theme.ink, "#000000"),
        KtHTML.css_hex(Theme.bg, "#ffffff"),
        KtHTML.css_hex(Theme.button_bg, "#000000"),
        KtHTML.css_hex(Theme.button_text, "#ffffff"),
        KtHTML.css_hex(Theme.muted, "#666666"),
        KtHTML.css_hex(Theme.soft, "#cccccc"),
        KtHTML.css_hex(Theme.muted, "#666666"),
        KtHTML.css_hex(Theme.panel, "#ffffff"),
        KtHTML.css_hex(Theme.ink, "#000000"),
        KtHTML.css_hex(Theme.muted, "#666666"),
        KtHTML.css_hex(Theme.soft, "#cccccc"),
        KtHTML.css_hex(Theme.muted, "#666666"),
        KtHTML.css_hex(Theme.muted, "#666666"),
        KtHTML.css_hex(Theme.button_bg, "#000000"),
        KtHTML.css_hex(Theme.button_text, "#ffffff"),
        KtHTML.css_hex(Theme.muted, "#666666"),
        KtHTML.css_hex(Theme.ink, "#000000"))
    return css
end

-- <style> blocks are extracted (concatenated) and never rendered as nodes;
-- <script> blocks are discarded so code can't leak onto the page as text.
function KtHTML.extract_style(html)
    local styles = {}
    local function strip(tag, keep)
        local open_p = "<%s*" .. tag .. "[^>]*>"
        local close_p = "<%s*/%s*" .. tag .. "%s*>"
        return (html:gsub(open_p .. "([%s%S]-)" .. close_p, function(body)
            if keep then table.insert(styles, body) end
            return " "
        end))
    end
    html = strip("[sS][tT][yY][lL][eE]", true)
    html = strip("[sS][cC][rR][iI][pP][tT]", false)
    return html, table.concat(styles, "\n")
end

local function html_escape(s)
    return tostring(s or ""):gsub("&", "&amp;"):gsub("<", "&lt;")
        :gsub(">", "&gt;"):gsub('"', "&quot;")
end

-- Dotted path read from app.state (no creation on read).
local function state_lookup(app, path)
    if not path or path == "" then return nil end
    local t = app and app.state
    if type(t) ~= "table" then return nil end
    for seg in tostring(path):gmatch("[^%.]+") do
        if type(t) ~= "table" then return nil end
        t = t[seg]
    end
    return t
end

-- Dotted path write, creating intermediate tables (fresh sandbox.* paths
-- materialize on first tap/save instead of vanishing silently).
local function state_ensure(app, path)
    local t = app and app.state
    if type(t) ~= "table" or not path or path == "" then return nil, nil end
    local parent, key = nil, nil
    for seg in tostring(path):gmatch("[^%.]+") do
        if type(t) ~= "table" then return nil, nil end
        parent, key = t, seg
        if t[seg] == nil then t[seg] = {} end
        t = t[seg]
    end
    return parent, key
end

-- Substitute {{s:}}, {{c:}}, {{px:}} templates from live app.state.
function KtHTML.render_body(template, app)
    template = tostring(template or "")
    template = template:gsub("{{px:([^}:]+):([^}:]+)}}", function(path, mult)
        local n = tonumber(state_lookup(app, path)) or 0
        return math.floor(n * (tonumber(mult) or 1)) .. "px"
    end)
    template = template:gsub("{{c:([^}:]+):([^}:]+)}}", function(path, cls)
        if state_lookup(app, path) then return cls end
        return ""
    end)
    template = template:gsub("{{e:([^}:]+):([^}]*)}}", function(path, fb)
        -- Hint semantics (data-empty value fallback): the fallback shows
        -- ONLY when the value is missing, so <span>{{s:p}}</span><span
        -- class="hint">{{e:p:hint}}</span> never doubles the text.
        local v = state_lookup(app, path)
        if v == nil or v == "" then return fb end
        return ""
    end)
    template = template:gsub("{{t:([^}:]+):([^}]*)}}", function(path, rest)
        local a, b = rest:match("^([^|]*)|(.*)$")
        if a == nil then a, b = rest, "" end
        if state_lookup(app, path) then return html_escape(a) end
        return html_escape(b)
    end)
    template = template:gsub("{{s:([^}:]+)}}", function(path)
        local v = state_lookup(app, path)
        if v == nil then return "" end
        return html_escape(v)
    end)
    return template
end

function KtHTML.page_path(name)
    local Storage = require("kt/files/storage")
    if not name or name == "" then return nil end
    if not name:match("%.html$") then name = name .. ".html" end
    if name:find("/", 1, true) or name:find("\\", 1, true) then return nil end
    return Storage.data_dir() .. "/themes/pages/" .. name
end

function KtHTML.page_exists(name)
    local path = KtHTML.page_path(name)
    if not path then return false end
    local f = io.open(path, "r")
    if f then f:close() return true end
    return false
end

function KtHTML.mtime(path)
    if lfs and path then
        local ok, a = pcall(lfs.attributes, path, "modification")
        if ok then return a end
    end
    return nil
end

-- Write the skeleton file. Never overwrites unless force=true (user-owned).
function KtHTML.install_sandbox(force)
    local path = KtHTML.page_path("html_sandbox.html")
    if not force and KtHTML.page_exists("html_sandbox.html") then
        return false, "exists"
    end
    local dir = path:match("^(.*)/[^/]+$")
    local parent = dir and dir:match("^(.*)/[^/]+$")
    pcall(function()
        if lfs and lfs.mkdir then
            if parent then lfs.mkdir(parent) end
            lfs.mkdir(dir)
        end
    end)
    local f = io.open(path, "w")
    if not f then return false, "write" end
    f:write(KtHTML.HTML_SKELETON)
    f:close()
    return true, path
end

-- Read + template + lint a page WITHOUT laying out (string-level only, so
-- the caller can reserve the error strip before choosing the layout
-- viewport). Returns src { body, css, mtime } plus errors, or nil + errors.
function KtHTML.prepare(app, page, actions)
    local path = KtHTML.page_path(page)
    if not path then
        return nil, { "bad page name: " .. tostring(page) }
    end
    local f = io.open(path, "r")
    local raw = f and f:read("*a")
    if f then f:close() end
    if not raw then
        return nil, { "page not found: " .. tostring(path) }
    end
    local errors = {}
    local stripped, inline_css = KtHTML.extract_style(raw)
    local body = KtHTML.render_body(stripped, app)
    -- Lint hrefs up front: unknown kt: actions/schemes surface here (MuPDF
    -- itself stays silent on everything, by design of this sandbox).
    for uri in body:gmatch('href%s*=%s*"([^"]+)"') do
        if uri:find("^kt:", 1) then
            local scheme, rest = uri:match("^kt:([^:]+):?(.*)$")
            if scheme == "action" then
                local aname = (rest or ""):match("^([^:]+)")
                if not aname or aname == "" or not (actions or {})[aname] then
                    errors[#errors + 1] = "unknown action: "
                        .. tostring(aname ~= "" and aname or rest)
                end
            elseif scheme == "anim" then
                local anerr = KtHTML.check_anim(rest)
                if anerr then errors[#errors + 1] = anerr end
            elseif scheme == "btn" then
                -- Validated at ensure/paint time (the anchor becomes a
                -- native canvas pill; unknown names just sit there dead).
            elseif scheme ~= "nav" and scheme ~= "back"
                and scheme ~= "toggle" and scheme ~= "input" then
                errors[#errors + 1] = "unknown link: " .. tostring(uri)
            end
        end
    end
    return {
        body = body,
        css = KtHTML.theme_css() .. "\n" .. (inline_css or ""),
        mtime = KtHTML.mtime(path),
    }, errors
end

-- Validate an animation name (kt:anim:NAME): a bare subdirectory of assets/
-- holding 2+ frame PNGs. Returns an error string or nil. The raw .gif is
-- never used: KOReader's giflib misdecodes delta frames (frame 0 + white
-- boxes), so animations ship as pre-composited full frames (see
-- tools/gen_debug_banner.py + ktui/gifanim.lua).
function KtHTML.check_anim(name)
    if not name or name == "" or name:find("[/\\]", 1) then
        return "bad anim name: " .. tostring(name)
    end
    if not name:match("^[%w_%-]+$") then
        return "bad anim name: " .. tostring(name)
    end
    local Constants = require("kt/core/constants")
    local dir = Constants.PLUGIN_DIR .. "/assets/" .. name
    local pngs = 0
    if lfs then
        pcall(function()
            for entry in lfs.dir(dir) do
                if entry:sub(-4):lower() == ".png" then
                    pngs = pngs + 1
                end
            end
        end)
    end
    if pngs < 2 then
        return "anim without frames: " .. tostring(name)
    end
    return nil
end

function KtHTML.anim_dir(name)
    local Constants = require("kt/core/constants")
    return Constants.PLUGIN_DIR .. "/assets/" .. tostring(name)
end

-- Build (or reuse) the MuPDF doc for prepared source. Returns doc where doc
-- is { widget, total_h, page_count, paginated, viewport_h, anims }. Cached
-- by file mtime + theme + mode; tall mode falls back to pagination when
-- MuPDF paginates the tall layout.
function KtHTML.ensure(app, view, page, src, w, h, opts)
    opts = opts or {}
    if not src then return nil end
    local theme_id = Theme.get_theme() .. "|" .. tostring(Theme.get_base_font_size())
    local want_paginated = opts.paginated and true or false
    local key = page .. "\0" .. tostring(src.mtime) .. "\0" .. theme_id
        .. "\0" .. (want_paginated and "p" or "t")
    app.state.kthtml_docs = app.state.kthtml_docs or {}
    local cached = app.state.kthtml_docs[page]
    if cached and cached.key == key and cached.widget then
        return cached
    end
    if cached then KtHTML.free_doc(cached) end
    logger.dbg("KtHTML: rebuild start", page)
    local Constants = require("kt/core/constants")
    local widget = HtmlBoxWidget:new{
        dimen = Geom:new{ w = w, h = h },
    }
    local ok = pcall(function()
        widget:setContent(src.body, src.css,
            Theme.scale(Theme.get_base_font_size()),
            false, nil, Constants.PLUGIN_DIR .. "/assets")
    end)
    if not ok or not widget.document then
        pcall(function() widget:free() end)
        return nil
    end
    -- setContent only swaps self.document; the previous one would wait for
    -- the GC finalizer holding its fz_context + font cache (the same leak
    -- closed in the chat's html_widget_for). Close explicitly before relayouts.
    local function close_probe_doc()
        pcall(function() if widget.document then widget.document:close() end end)
        widget.document = nil
    end
    local doc = {
        key = key, widget = widget, viewport_h = h, page = page,
        page_count = widget.page_count or 1, paginated = want_paginated,
        view_app = app, view = view,
    }
    if not want_paginated then
        -- Tall bitmap sized per document: N viewport pages always cover the
        -- content (fragmentation only adds pages), so relayout at N*h and
        -- scan the exact bottom. Small docs get small bitmaps and instant
        -- scans; past TALL_H the doc paginates (fallback below). Neither
        -- getUsedBBox (full page) nor pagination probing (minimum page
        -- height) measures small docs - both probe-verified dead ends.
        --
        -- PERF: the probe was EVERY ensure's work (measured 22.1ms in SDL,
        -- 11x the paginated 1.9ms: three setContent passes + a tall bitmap
        -- render per tap). The tall-height RESULT, though, only depends on
        -- (body, css, font-size, width) - not on which template values sit
        -- inside. Cache it at module level and skip the probe on every
        -- subsequent ensure: one direct setContent at the known tall height,
        -- then the exact-bottom scan alone (rebuilds after invalidate taps,
        -- the sandbox-stepper case, pay 1 pass instead of 3).
        local total_key = table.concat({ src.body, "\0", src.css, "\0",
            theme_id, "\0", w }, "")
        local cached_total = KtHTML._tall_cache and KtHTML._tall_cache[total_key]
        local want_h = math.max(h, (widget.page_count or 1) * h)
        if want_h > KtHTML.TALL_H then
            doc.paginated = true
            doc.total_h = h
        elseif cached_total then
            -- Known shape: size the widget straight at the cached total
            -- (approximately always >= h; below-TALL_H guard held at probe
            -- time under identical body/css/font/width, so it holds here).
            close_probe_doc()
            pcall(function()
                widget.dimen = Geom:new{ w = w, h = cached_total }
                widget:setContent(src.body, src.css,
                    Theme.scale(Theme.get_base_font_size()),
                    false, nil, Constants.PLUGIN_DIR .. "/assets")
            end)
            doc.page_count = 1
            widget:_render()
            doc.total_h = KtHTML.scan_bottom(widget.bb, w) or cached_total
            -- Shape changed by drift (font fallback substitutions): refresh
            -- the cache so the next ensure doesn't repeat the drift.
            if KtHTML._tall_cache then
                KtHTML._tall_cache[total_key] = doc.total_h
            end
        else
            local pages_at_tall = 1
            close_probe_doc()
            pcall(function()
                widget.dimen = Geom:new{ w = w, h = want_h }
                widget:setContent(src.body, src.css,
                    Theme.scale(Theme.get_base_font_size()),
                    false, nil, Constants.PLUGIN_DIR .. "/assets")
                pages_at_tall = widget.page_count or 1
            end)
            doc.page_count = pages_at_tall
            if pages_at_tall > 1 then
                doc.paginated = true
                close_probe_doc()
                pcall(function()
                    widget.dimen = Geom:new{ w = w, h = h }
                    widget:setContent(src.body, src.css,
                        Theme.scale(Theme.get_base_font_size()),
                        false, nil, Constants.PLUGIN_DIR .. "/assets")
                end)
                doc.page_count = widget.page_count or 1
                doc.total_h = h
            else
                widget:_render()
                doc.total_h = KtHTML.scan_bottom(widget.bb, w) or h
                -- First probe of this shape: remember the tall height so
                -- later ensures skip the probe entirely.
                KtHTML._tall_cache = KtHTML._tall_cache or {}
                local n_entries = 0
                for _ in pairs(KtHTML._tall_cache) do n_entries = n_entries + 1 end
                if n_entries >= KtHTML.TALL_CACHE_MAX then
                    KtHTML._tall_cache = {} -- crude reset; shapes are few
                end
                KtHTML._tall_cache[total_key] = doc.total_h
            end
        end
    else
        doc.total_h = h
    end
    -- Animation rects come from the LINK boxes (kt:anim:NAME wraps the
    -- static <img>): getPageLinks is per laid-out page, so rects are
    -- page-local and paint offsets them by scroll (tall) or page (paged).
    -- Keys are stable across rebuilds (page:name:index), so players are
    -- reused instead of leaking timers.
    -- Two MuPDF quirks handled here, both measured against the real engine:
    -- image-only anchors collapse to zero-width boxes, and one anchor may
    -- surface several overlapping entries. So anchors REQUIRE an explicit
    -- CSS box (display:inline-block + width/height), sub-8px boxes are
    -- dropped, and near-identical boxes for the same animation merge
    -- (largest wins). Distinct positions stay distinct instances.
    doc.anims = {}
    doc.btns = {}
    for pno = 1, doc.page_count do
        local links = {}
        pcall(function()
            local pg = widget.document:openPage(pno)
            links = pg:getPageLinks() or {}
            pg:close()
        end)
        for _, link in ipairs(links) do
            local uri = link.uri or link.url or ""
            local bname, bid = uri:match("^kt:btn:([^:]+):?(.*)$")
            if bname and link.x0 and link.x1 and link.y0 and link.y1
                and (link.x1 - link.x0) > 1 then
                -- Native-canvas button anchored by href="kt:btn:NAME[:ID]":
                -- the MuPDF box is only the anchor slot; the VISIBLE pill is
                -- painted by our Widgets.button (pressed state, hit test,
                -- regional refresh) over the bitmap. The anchor text stays
                -- as the label fallback so the HTML still reads well raw.
                -- MuPDF ALSO surfaces one anchor as 2 stacked link entries
                -- (same width, ~26px apart band pairs; probe-verified). Keep
                -- only the TOP band (y0 smaller) per (page,name): the second
                -- is the same anchor's second line box, not another button.
                local dup = nil
                for _, prev in ipairs(doc.btns) do
                    if prev.name == bname and prev.page == pno
                        and math.abs(prev.x0 - link.x0) < 4
                        and math.abs((prev.x1 - prev.x0)
                            - (link.x1 - link.x0)) < 3 then
                        dup = prev
                        break
                    end
                end
                if dup then
                    if link.y0 < dup.y0 then
                        dup.y0, dup.y1 = link.y0, link.y1
                        dup.id = bid ~= "" and bid or nil
                    end
                else
                    doc.btns[#doc.btns + 1] = {
                        name = bname, id = bid ~= "" and bid or nil,
                        page = pno,
                        x0 = link.x0, y0 = link.y0,
                        x1 = link.x1, y1 = link.y1,
                    }
                end
            end
            local aname = uri:match("^kt:anim:([^:]+)$")
            if aname and link.x0 and link.x1 and link.y0 and link.y1
                and KtHTML.check_anim(aname) == nil then
        local lw, lh = link.x1 - link.x0, link.y1 - link.y0
                if lw >= 8 and lh >= 8 then
                    local dup = false
                    for _, prev in ipairs(doc.anims) do
                        if prev.name == aname and prev.page == pno
                            and math.abs(prev.x0 - link.x0) < 3
                            and math.abs(prev.y0 - link.y0) < 3
                            and math.abs((prev.x1 - prev.x0) - lw) < 3
                            and math.abs((prev.y1 - prev.y0) - lh) < 3 then
                            dup = true
                            local pa = (prev.x1 - prev.x0)
                                * (prev.y1 - prev.y0)
                            if lw * lh > pa then
                                prev.x0, prev.y0 = link.x0, link.y0
                                prev.x1, prev.y1 = link.x1, link.y1
                            end
                            break
                        end
                    end
                    if not dup then
                        doc.anims[#doc.anims + 1] = {
                            name = aname, page = pno,
                            x0 = link.x0, y0 = link.y0,
                            x1 = link.x1, y1 = link.y1,
                            key = "kthtml:anim:" .. page .. ":" .. aname
                                .. ":" .. tostring(#doc.anims + 1),
                        }
                    end
                end
            end
        end
    end
    -- NOTE (probe-verified, do not "simplify" back): MuPDF link boxes hug
    -- anchor TEXT and ignore the anchor's own CSS box, and whitespace-only
    -- anchors produce no link at all. So overlays are ONLY built where
    -- geometry is exact: kt:btn (grown pill metrics) and kt:anim (explicit
    -- box + image content). Toggles/fields stay re-rendered link pills
    -- (router handles them) - an overlay would have to guess geometry, and
    -- guessing is what this engine no longer does.
    -- Anchor classes per URI (first match wins; same href = same classes by
    -- author convention). Pills/fields paint FULL content width in MuPDF
    -- (inline-block stretches) while their links hug text - the hitbox
    -- layer below uses the class to span the painted bar.
    doc.link_classes = {}
    for attrs in src.body:gmatch("<a([^>]*)>") do
        local uri = attrs:match('href%s*=%s*"([^"]+)"')
        if uri and uri:find("^kt:", 1) and not doc.link_classes[uri] then
            doc.link_classes[uri] = attrs:match('class%s*=%s*"([^"]*)"') or ""
        end
    end
    KtHTML.prune_anim_players(app, page, doc.anims)
    app.state.kthtml_docs[page] = doc
    logger.dbg("KtHTML: rebuild done", page, "total_h=" .. tostring(doc.total_h))
    return doc
end

-- Stop players of animations that vanished from the rebuilt HTML (their
-- timers would otherwise paint stale rects until a page change).
function KtHTML.prune_anim_players(app, page, anims)
    if not app or not app.state then return end
    local players = app.state.gif_players
    if type(players) ~= "table" then return end
    local live = {}
    for _, a in ipairs(anims or {}) do live[a.key] = true end
    local prefix = "kthtml:anim:" .. tostring(page) .. ":"
    local GifAnim = require("ktui/gifanim")
    for key, player in pairs(players) do
        if tostring(key):sub(1, #prefix) == prefix and not live[key] then
            pcall(function() GifAnim.stop(player) end)
            players[key] = nil
        end
    end
end

-- Currently cached doc for a page (tap closures re-fetch through this so a
-- tap that invalidates never operates on a freed widget).
function KtHTML.current(app, page)
    if app and app.state and app.state.kthtml_docs then
        return app.state.kthtml_docs[page]
    end
    return nil
end

-- Paint the visible window. Tall mode blits the scroll subrect; paginated
-- mode syncs the widget page from the scroll offset and paints it whole.
-- After the bitmap, kt:btn anchors are OVERPAINTED by native canvas pills
-- (Widgets.button): visible pressed state + own hitboxes. view is needed
-- to register hitboxes; without one (tests painting raw) buttons only
-- draw. Screen-coords offset (bx, by) = content origin in the blitbuffer.
function KtHTML.paint_btns(doc, bb, bx, by, w, h, pageno, view, actions)
    if not doc or not doc.btns or #doc.btns == 0 then return end
    local W = require("ktui/widgets")
    for _, b in ipairs(doc.btns) do
        if b.page == pageno then
            local rx, ry = bx + b.x0, by + b.y0
            local rw, rh = b.x1 - b.x0, b.y1 - b.y0
            if rw > 8 and rh > 8 and rx < bx + w and ry < by + h
                and rx + rw > bx and ry + rh > by then
                -- MuPDF link boxes hug the anchor TEXT (h ~ one text line).
                -- Grow to the theme pill height, KEEPING the anchor's left
                -- edge (matches where the HTML pill would start) and center
                -- vertically on the text band. Paint AFTER the bitmap so the
                -- (already transparent) anchor text can't leak around edges.
                -- Contract: kt:btn anchors stay UNSTYLED (ktbtnink text) -
                -- the native pill IS the entire visual. A bordered .pill
                -- class here would double-print (bitmap bar + native pill).
                local pw = math.max(math.floor(rw) + Theme.scale(28),
                    W.button_width(tostring(b.name)) or Theme.scale(60))
                local ph = Theme.btn_h()
                local px = math.floor(bx + b.x0)
                if px + pw > bx + w then px = math.floor(bx + w - pw) end
                if px < bx then px = bx end
                local py = math.floor(by + b.y0 + (rh - ph) / 2)
                local label = tostring(b.name)
                local on_tap = nil
                if actions and actions[b.name] then
                    on_tap = function()
                        actions[b.name](b.id)
                    end
                end
                W.button(view or { hitboxes = {} }, bb, {
                    x = px, y = py, w = pw, h = ph,
                    label = label, id = b.id,
                    on_tap = on_tap,
                })
            end
        end
    end
end

-- Paint the visible window. Tall mode blits the scroll subrect; paginated
-- mode syncs the widget page from the scroll offset and paints it whole.
-- view/actions (optional) drive the kt:btn native-pill overlay: pass the
-- SAME view the page paint uses so buttons register their hitboxes there.
function KtHTML.paint_window(doc, bb, x, y, w, h, scroll, view, actions)
    if not doc or not doc.widget then return end
    local widget = doc.widget
    if doc.paginated then
        local count = math.max(1, doc.page_count)
        local vh = math.max(1, doc.viewport_h or h)
        local pno = math.floor((scroll or 0) / vh) + 1
        pno = math.max(1, math.min(count, pno))
        if widget.page_number ~= pno then
            widget:setPageNumber(pno)
            widget:freeBb()
        end
        widget:paintTo(bb, x, y)
        -- MuPDF bitmap content: mark for a dithered refresh (KOReader honors
        -- view.dithered on the next refresh; without it bitmaps gray-ghost).
        if view then view.dithered = true end
        KtHTML.paint_anims(doc, bb, x, y, w, h, pno)
        KtHTML.paint_link_hits(doc, view, doc.page, x, y, w, h, pno,
            actions)
        KtHTML.paint_btns(doc, bb, x, y, w, h, pno, view, actions)
        return
    end
    widget:_render()
    local src = widget.bb
    if not src then return end
    local total = doc.total_h or h
    local sy = math.max(0, math.min(scroll or 0, math.max(0, total - h)))
    local vh = math.min(h, total - sy)
    if vh <= 0 then return end
    pcall(function()
        bb:blitFrom(src, x, y, 0, sy, w, vh)
    end)
    -- MuPDF bitmap content: mark for a dithered refresh (see above).
    if view then view.dithered = true end
    KtHTML.paint_anims(doc, bb, x, y - sy, w, h, 1)
    KtHTML.paint_link_hits(doc, view, doc.page, x, y - sy, w, h, 1,
        actions)
    KtHTML.paint_btns(doc, bb, x, y - sy, w, h, 1, view, actions)
end

-- Link hitboxes, independent of overpaint. Link rects hug anchor text
-- (~30x20px: miserable finger targets). Two shapes, from the anchor's
-- class (doc.link_classes): .pill/.field bars span the FULL painted width
-- (MuPDF stretches inline-block full-width - probe-verified), everything
-- else grows to touch size centered on its rect. The value is the target,
-- not the pixels - no double paint, no font-metric guessing. btn excluded
-- (native hitboxes already exist); anim excluded (tap is a no-op). Call
-- AFTER paint_btns so registration order stays: page (caller, first) <
-- grown links < native buttons < scrollbar (last). (bx, by) = page origin
-- in screen coords (tall callers pre-offset scroll).
function KtHTML.paint_link_hits(doc, view, page, bx, by, w, h, pageno, actions)
    if not doc or not doc.widget or not view or not view.app then return end
    local app = view.app
    local links = KtHTML.page_links(doc, pageno)
    local min_t = Theme.scale(44)
    local classes = doc.link_classes or {}
    for _, link in ipairs(links) do
        local uri = link.uri or link.url or ""
        local scheme = uri:match("^kt:([^:]+):?")
        if (scheme == "toggle" or scheme == "input" or scheme == "action"
            or scheme == "nav" or scheme == "back")
            and link.x0 and link.x1 and link.y0 and link.y1 then
            local rw, rh = link.x1 - link.x0, link.y1 - link.y0
            if rw > 0 and rh > 0 then
                local gx, gy, gw, gh
                local cls = " " .. tostring(classes[uri] or "") .. " "
                if cls:find(" pill ", 1, true) or cls:find(" field ", 1, true) then
                    -- Bar pattern (probe-verified): .pill/.field paint FULL
                    -- content width while the link hugs text, so the hit
                    -- spans the painted bar; height stays band-grown.
                    -- Convention: pills are bars (own line), never mid-text.
                    gx, gw = bx, w
                    gy = by + link.y0 - math.max(0, (min_t - rh) / 2)
                    gh = math.max(rh, min_t)
                else
                    gx = bx + link.x0 - math.max(0, (min_t - rw) / 2)
                    gy = by + link.y0 - math.max(0, (min_t - rh) / 2)
                    gw, gh = math.max(rw, min_t), math.max(rh, min_t)
                end
                -- Viewport-clipped (a grown hit for scrolled-away content
                -- must never catch taps meant for visible content).
                if gx < bx + w and gy < by + h and gx + gw > bx
                    and gy + gh > by then
                    P.hit(view, gx, gy, gw, gh, function()
                        KtHTML.fire_link(app, page, actions, uri)
                    end, "ktlink:" .. tostring(uri))
                end
            end
        end
    end
end

-- Overlay the current frame of every animation intersecting the viewport.
-- (bx, by) is the content origin in screen coords; pageno selects which
-- laid-out page's rects apply (tall mode: always page 1).
function KtHTML.paint_anims(doc, bb, bx, by, w, h, pageno)
    if not doc or not doc.anims or #doc.anims == 0 then return end
    if not doc.view_app then return end
    local ok, GifAnim = pcall(require, "ktui/gifanim")
    if not ok or not GifAnim then return end
    for _, a in ipairs(doc.anims) do
        if a.page == pageno then
            local rx, ry = bx + a.x0, by + a.y0
            local rw, rh = a.x1 - a.x0, a.y1 - a.y0
            if rw > 0 and rh > 0 and rx < bx + w and ry < by + h
                and rx + rw > bx and ry + rh > by then
                local player = GifAnim.ensure(doc.view_app, doc.view,
                    a.key, KtHTML.anim_dir(a.name), {
                        w = math.floor(rw), h = math.floor(rh),
                        rect = { x = rx, y = ry, w = rw, h = rh },
                    })
                if player then
                    GifAnim.draw(player, bb, rx, ry, rw, rh)
                end
            end
        end
    end
end

-- Total content height (for max_scroll).
function KtHTML.content_h(doc, h)
    if not doc then return h end
    if doc.paginated then
        return math.max(1, doc.page_count) * math.max(1, doc.viewport_h or h)
    end
    return doc.total_h or h
end

-- Route a tap at page-local coords (bx, by = content origin on screen).
-- scroll offsets into the tall bitmap; paginated links are page-local.
-- Returns true when a kt: link consumed it. No pre-action feedback by
-- design: the action's own refresh IS the feedback, and a phantom refresh
-- before it only adds e-ink latency for zero visible effect.
function KtHTML.tap(doc, app, page, actions, bx, by, scroll, tx, ty)
    if not doc or not doc.widget then return false end
    local widget = doc.widget
    local lx, ly = tx - bx, ty - by
    if not doc.paginated then
        ly = ly + (scroll or 0)
    end
    if lx < 0 or ly < 0 then return false end
    local link = nil
    -- Page-local hit test over the cached links (bypasses the global
    -- tap_to_follow_links switch: our pages always want their own links
    -- live). Cached per doc: taps are pure math after the first one.
    for _, l in ipairs(KtHTML.page_links(doc, widget.page_number or 1)) do
        if l.x0 and lx >= l.x0 and lx < l.x1 and ly >= l.y0 and ly < l.y1 then
            link = l
            break
        end
    end
    if not link then return false end
    local uri = link.uri or link.url or ""
    if not uri:find("^kt:", 1) then
        return false -- external links: ignored, like the dictionary popup
    end
    return KtHTML.fire_link(app, page, actions, uri)
end

-- Page links, cached per doc (openPage + enumeration once, not per tap;
-- the cache dies with the doc on invalidate/free). Tall docs are single
-- page; paginated docs cache per page number.
function KtHTML.page_links(doc, pageno)
    if not doc or not doc.widget then return {} end
    doc.link_cache = doc.link_cache or {}
    if doc.link_cache[pageno] then return doc.link_cache[pageno] end
    local links = {}
    pcall(function()
        local pg = doc.widget.document:openPage(pageno)
        links = pg:getPageLinks() or {}
        pg:close()
    end)
    doc.link_cache[pageno] = links
    return links
end

-- Fire a kt: URI (shared by the tap router and the grown link hitboxes).
function KtHTML.fire_link(app, page, actions, uri)
    local scheme, rest = tostring(uri or ""):match("^kt:([^:]+):?(.*)$")
    rest = rest or ""
    if scheme == "nav" and rest ~= "" then
        app:navigate(rest)
        return true
    elseif scheme == "back" then
        app:go_back()
        return true
    elseif scheme == "toggle" and rest ~= "" then
        KtHTML.do_toggle(app, page, rest)
        return true
    elseif scheme == "input" and rest ~= "" then
        KtHTML.do_input(app, page, rest)
        return true
    elseif scheme == "action" then
        local aname, aid = rest:match("^([^:]+):?(.*)$")
        if aid == "" then aid = nil end
        if KtHTML.do_action(app, page, actions, aname, aid) then
            return true
        end
        return false
    elseif scheme == "btn" then
        -- The anchor was overpainted by a native canvas button with its
        -- own hitbox (paint_btns); a tap reaching the router anyway means
        -- no button was painted (unmapped action name): consume it so it
        -- does not fall through to anything underneath.
        return true
    elseif scheme == "anim" then
        -- Tap does nothing by design (the sprite just plays); consume so
        -- the tap doesn't fall through to anything underneath.
        return true
    end
    return false
end

-- Shared mutation handlers: the tap router AND the native overlay hitboxes
-- call these, so link fallback and overlay agree by construction (one
-- behavior, two entries). Every mutation invalidates the cached doc
-- because state templates render into the body at prepare time.
function KtHTML.do_toggle(app, page, path)
    if not path or path == "" then return end
    KtHTML.invalidate(app, page)
    if path:find("^settings%.") then
        app:toggle_setting(path:sub(10))
    else
        local parent, key = state_ensure(app, path)
        if parent and key then
            parent[key] = not (parent[key] == true)
        end
        app:refresh(true)
    end
end

function KtHTML.do_input(app, page, path)
    if not path or path == "" then return end
    local cur = state_lookup(app, path)
    local title = path:match("[^%.]+$") or path
    local Modals = require("ktui/modals")
    Modals.input(title, tostring(cur == nil and "" or cur), "", nil,
        function(text)
            local parent, key = state_ensure(app, path)
            if parent and key then parent[key] = tostring(text or "") end
            KtHTML.invalidate(app, page)
            app:refresh(true)
        end)
end

function KtHTML.do_action(app, page, actions, name, id)
    local fn = actions and name and actions[name]
    if not fn then return false end
    -- NOTE: no blanket invalidate here (a past version had one and every
    -- read-only action tap paid a full doc rebuild - parse + 2 MuPDF
    -- layouts + tall raster + pixel scan - inside the same repaint cycle
    -- as the action's own dialog). Actions that mutate state invalidate
    -- explicitly (reload/step/move do; toggle/input always do above).
    logger.dbg("KtHTML: action start", name)
    fn(id)
    logger.dbg("KtHTML: action done", name)
    return true
end

function KtHTML.free_doc(doc)
    if doc and doc.widget then
        pcall(function() doc.widget:free() end)
        doc.widget = nil
    end
end

function KtHTML.invalidate(app, page)
    if app and app.state and app.state.kthtml_docs then
        local doc = app.state.kthtml_docs[page]
        if doc then
            KtHTML.free_doc(doc)
            app.state.kthtml_docs[page] = nil
        end
    end
end

function KtHTML.free_all(app)
    if app and app.state and app.state.kthtml_docs then
        for _, doc in pairs(app.state.kthtml_docs) do
            KtHTML.free_doc(doc)
        end
        app.state.kthtml_docs = nil
    end
end

-- ======================================================== sandbox skeleton ===
-- HTML_SKELETON is written to themes/pages/html_sandbox.html on demand
-- (never overwritten: the file is user-owned). The debug sandbox page:
-- LITERAL html+css rendered by MuPDF, no custom parser anywhere.
-- Templates {{s:}}/{{c:}}/{{px:}} read live app.state; links use the kt:
-- scheme (nav/back/toggle/input/action). English (debug page, NOT gettext).

KtHTML.HTML_SKELETON = [[
<style>
/* Authored: wins over the base generated from the Theme (it comes after). */
.hero { background: #e8e8e8; padding: 12px; margin: 0 0 10px 0; }
.card { border: 1px solid #333333; background: #ffffff; padding: 10px; margin: 0 0 10px 0; }
.muted { color: #666666; }
.center { text-align: center; }
.right { text-align: right; }
.tinta { color: #b41e1e; font-size: 20px; }
.miolo { color: #888888; }
.metade { width: 50%; }
/* ON PURPOSE: the fly action + the unknown scheme show up in "HTML problems:" */
</style>
<div class="hero">
  <h1>Real HTML + CSS (MuPDF)</h1>
  <p class="muted">This file is themes/pages/html_sandbox.html - edit it, save, tap Reload. Real tags: div p span h1 h2 h3 img table a br hr. Entities: &amp; &lt; &gt; &quot;.</p>
</div>
<div class="card">
  <h2>Typography</h2>
  <h3>small bold h3</h3>
  <p>Paragraph with <b>bold</b>, <i>italic</i> and real inline <code>code</code>.</p>
  <p><span class="tinta">span with colour and a 20px font</span></p>
  <p class="miolo">combined class</p>
</div>
<div class="card">
  <h2>Alignment (p and span)</h2>
  <p class="center">centred paragraph</p>
  <p class="right muted">right-aligned paragraph</p>
  <p class="center"><span>centred span</span></p>
</div>
<div class="card">
  <h2>Image (animated Sonic in several sizes)</h2>
  <table><tr>
    <td style="vertical-align: bottom;"><a class="anim" style="display: inline-block; width: 24px; height: 24px;" href="kt:anim:debug_banner"><img src="debug_banner/frame_1.png" style="width: 24px;"/></a></td>
    <td style="vertical-align: bottom;"><a class="anim" style="display: inline-block; width: 32px; height: 32px;" href="kt:anim:debug_banner"><img src="debug_banner/frame_1.png" style="width: 32px;"/></a></td>
    <td style="vertical-align: bottom;"><a class="anim" style="display: inline-block; width: 48px; height: 48px;" href="kt:anim:debug_banner"><img src="debug_banner/frame_1.png" style="width: 48px;"/></a></td>
    <td style="vertical-align: bottom;"><a class="anim" style="display: inline-block; width: 64px; height: 64px;" href="kt:anim:debug_banner"><img src="debug_banner/frame_1.png" style="width: 64px;"/></a></td>
    <td style="vertical-align: bottom;"><a class="anim" style="display: inline-block; width: 80px; height: 80px;" href="kt:anim:debug_banner"><img src="debug_banner/frame_1.png" style="width: 80px;"/></a></td>
  </tr></table>
  <p class="muted">5 animated Sonics side by side (~8fps, aligned base). MuPDF paints frame 1 still; GifAnim draws the frames on top, in the link's rectangle (the explicit box on the &lt;a&gt; is required: a link with only an image collapses). Tapping does nothing, on purpose.</p>
  <p><img src="sonic_debug.gif" style="width: 200px; height: 60px;"/></p>
  <p class="muted">Cover: with width and height together MuPDF stretches (it does not crop like the canvas). Note the difference.</p>
  <p><img src="nao_existe.png" style="width: 60px;"/></p>
  <p class="muted">A missing file becomes [image] (MuPDF's own marker).</p>
</div>
<div class="card">
  <h2>Horizontal row (table)</h2>
  <table class="fila"><tr><td class="metade"><p class="center muted">fixed 50%</p></td><td><p class="center muted">the rest is shared</p></td></tr></table>
  <table class="fila"><tr><td><p>no flexbox: a table, side by side</p></td></tr></table>
</div>
<div class="card">
  <h2>Components (kt: pills)</h2>
  <table class="prow"><tr><td class="pcell primary"><a href="kt:action:shot">Take screenshot</a></td><td class="pcell"><a href="kt:action:reload">Reload</a></td></tr></table>
  <p class="muted">All the buttons above are plain CSS pills, on purpose. MuPDF ignores border-radius (proved by a probe), so corners are square here, like KOReader's native dialogs. A native overlay (kt:btn) with a real capsule existed; it was retired because it cost a timer, a hitbox and geometry for no gain in behaviour.</p>
  <p><a class="pill {{c:settings.debug_mode:on}}" href="kt:toggle:settings.debug_mode">debug: {{s:settings.debug_mode}}</a></p>
  <p class="muted">Real toggle (switches and saves). Avatar: <img src="sonic_debug.gif" style="width: 48px;"/></p>
</div>
<div class="card">
  <h2>Buttons (variants)</h2>
  <table class="prow"><tr><td class="pcell primary"><a href="kt:action:shot">Primary</a></td><td class="pcell secondary"><a href="kt:action:reload">Secondary</a></td><td class="pcell ghost"><a href="kt:action:reload">Ghost</a></td><td class="pcell muted">Disabled</td></tr></table>
  <p><a class="pill" href="kt:action:shot"><img src="camera.svg" style="width: 14px;"/> Capture</a></p>
  <p class="muted">Disabled has no href: no link, untouchable by construction. Embedded SVG icon: to be confirmed on the device.</p>
</div>
<div class="card">
  <h2>Field and switch</h2>
  <p><a class="field" href="kt:input:sandbox.nome"><span>{{s:sandbox.nome}}</span><span class="hint">{{e:sandbox.nome:type your name}}</span></a></p>
  <p><a class="pill {{c:sandbox.sw:on}}" href="kt:toggle:sandbox.sw"><span class="switchstate">{{t:sandbox.sw:ON|off}}</span></a></p>
  <p class="muted">A field that looks like a field (border + dimmed hint). The switch is a pill with a state text.</p>
</div>
<div class="card">
  <h2>Chips, segments, progress, avatar</h2>
  <table class="prow"><tr><td class="pcell chipc">human</td><td class="pcell chipc">mage</td><td class="pcell chipc">1234 tok</td></tr></table>
  <table class="seg"><tr><td class="{{c:sandbox.segA:on}}"><a href="kt:toggle:sandbox.segA">A</a></td><td class="{{c:sandbox.segB:on}}"><a href="kt:toggle:sandbox.segB">B</a></td><td class="{{c:sandbox.segC:on}}"><a href="kt:toggle:sandbox.segC">C</a></td></tr></table>
  <div class="pbar"><div class="pfill" style="width: {{px:sandbox.conta:10}};"></div></div>
  <p class="muted">Bar bound to the Playground counter (0..9 becomes 0..90%). Avatar: <img class="avatar round" src="sonic_debug.gif"/> (a circle if MuPDF honours border-radius).</p>
</div>
<div class="card">
  <h2>Controls (pills + router)</h2>
  <p><a class="pill {{c:sandbox.sw2:on}}" href="kt:toggle:sandbox.sw2">{{t:sandbox.sw2:ON|off}}</a></p>
  <p><a class="field" href="kt:input:sandbox.campo"><span>{{s:sandbox.campo}}</span><span class="hint">{{e:sandbox.campo:type something}}</span></a></p>
  <p class="muted">Switch and field are pills with a re-render: no overlay, because the link's box hugs the text (proved by a probe) and an anchor with only a space does not even make a link. Overlays exist only where the geometry is exact: buttons (grown pill) and animations (declared box + image).</p>
</div>
<div class="card">
  <h2>Playground (live state)</h2>
  <p><a class="pill {{c:sandbox.ligado:on}}" href="kt:toggle:sandbox.ligado">Lamp (changes colour on tap)</a></p>
  <p class="muted">Off = outline, on = solid.</p>
  <table class="prow"><tr><td class="pcell"><a href="kt:action:step:-1">-1</a></td><td class="plain"><b>{{s:sandbox.conta}}</b></td><td class="pcell"><a href="kt:action:step:1">+1</a></td></tr></table>
  <p class="muted">Counter clamped to 0..9.</p>
  <table class="prow"><tr><td class="pcell"><a href="kt:action:move:-1">left</a></td><td class="pcell"><a href="kt:action:move:1">right</a></td></tr></table>
  <p><img src="sonic_debug.gif" style="width: 40px; margin-left: {{px:sandbox.pos:24}};"/></p>
  <p class="muted">left/right move the Sonic (margin-left computed in Lua). No animation here: a discrete state per tap.</p>
</div>
<div class="card">
  <h2>Text input (input + echo)</h2>
  <p><a class="pill" href="kt:input:sandbox.nome">type your name</a></p>
  <p class="muted">You typed:</p>
  <p><b>{{s:sandbox.nome}}</b></p>
  <p class="muted">MuPDF has no native input: the link opens the keyboard and the echo shows it at once.</p>
</div>
<hr/>
<div class="card">
  <h2>Actions (kt:action)</h2>
  <table class="prow"><tr><td class="pcell"><a href="kt:action:reload">Reload</a></td><td class="pcell"><a href="kt:action:shot">Take screenshot</a></td><td class="pcell"><a href="kt:action:voar">Error (becomes an error)</a></td></tr></table>
  <p><a class="pill" href="kt:unknown:coisa">Unknown scheme (becomes an error)</a></p>
</div>
<br/>
<div class="card">
  <h2>Visible errors</h2>
  <p>The fly action and the unknown scheme appear under "HTML problems:" (MuPDF silences everything; the lint is Lua).</p>
</div>
<p class="center muted">html_sandbox.html - <a href="kt:action:reload">reload</a></p>
]]

return KtHTML
