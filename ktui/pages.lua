-- Per-page content renderers for AppView.
-- Pattern: ZenPM canvas-based rendering. All rows/buttons/bars come from
-- ui/widgets.lua so every page shares the same visual language.

local P = require("ktui/primitives")
local Theme = require("ktui/theme")
local Scroll = require("ktui/scroll")
local Cards = require("ktui/cards")
local Icons = require("ktui/icons")
local Geom = require("ktui/geom")
local Widgets = require("ktui/widgets")
local Sheets = require("ktui/sheets")
local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local TextBoxWidget = require("ui/widget/textboxwidget")
local Blitbuffer = require("ffi/blitbuffer")
local Util = require("kotaven_util")
local Constants = require("kt_constants")
local _ = require("gettext")

local Pages = {}

-- === Error page ===
-- ZenPM-style: message at the top, two solid ink pills pinned to the bottom
-- (Retry / Quit). No dead ends: the user can always leave the plugin.
function Pages.error(view, bb, x, y, w, h, message)
    P.rect(bb, x, y, w, h, Theme.bg)
    local m = Theme.metrics()
    local pad = m.pad
    local pill_h = Theme.btn_h()
    local gap = Theme.scale(10)
    local pill_w = math.floor((w - pad * 2 - gap) / 2)
    local pill_y = y + h - pill_h - Theme.scale(18)

    P.paragraph(bb, message or _("Error"), x + pad, y + Theme.scale(16),
        w - pad * 2, math.max(pill_y - y - Theme.scale(24), Theme.line_h("default")),
        "default", { color = Theme.muted })

    local function draw_pill(px, label, on_tap)
        P.box(bb, px, pill_y, pill_w, pill_h, {
            border = false, background = Theme.ink, radius = math.floor(pill_h / 2),
        })
        P.center_text_box(bb, label, px, pill_y, pill_w, pill_h, "small",
            { bold = true, color = Theme.button_text })
        P.hit(view, px, pill_y, pill_w, pill_h, on_tap, "error:" .. tostring(label))
    end
    draw_pill(x + pad, _("Retry"), function()
        view.app.state.error = nil
        view:refresh(true)
    end)
    draw_pill(x + pad + pill_w + gap, _("Quit"), function()
        view:onClose()
    end)
    Scroll.set_list_bounds(view, x, y, w, h, h)
end

-- === Dashboard ===
-- (The Search/Sort/Filter/View/Import toolbar moved into the header as
-- contextual pills - see ui/header.lua. The page body is now all content.)

-- Deck-fitted TEXT rows (round 4): natural content height, stretch to close
-- the viewport exactly but at a SOFTER cap (1.25×, down from 1.6×) - the
-- 1.6× balloon was the "rows look bloated on tall screens" complaint.
-- Touch floor preserved. Delegates to ktui/deck for the fitted math.
local function fit_row_h(list_h, natural_h, gap)
    gap = gap or Theme.metrics().card_gap -- some callers pass no gap
    local rows = math.max(1, math.floor((list_h + gap) / (natural_h + gap)))
    local fitted = math.floor((list_h - gap * (rows - 1)) / rows)
    local Deck = require("ktui/deck")
    return math.max(natural_h,
        math.min(math.floor(natural_h * Deck.ROW_STRETCH_CAP + 0.5), fitted))
end

-- Sandbox data-action steppers (the html_test sandbox):
-- bounds come from the BUTTON's data-min/data-max (same attrs as bind
-- buttons), so authors tune range in HTML instead of Lua. Refresh is
-- regional over the list area: paintTo repaints as usual (new layout
-- included), but the EPDC updates one band instead of reflashing the
-- whole screen per tap (bind taps already worked this way).
-- TAP-STORM SCOPE (device report: rapid -1/+1 taps repainted a large band,
-- EPDC queue lagged): the page-wide list box repaints the toolbar, every
-- sibling and the scrollbar band per tap. Minimum honest region instead:
-- the tapped node's own last paint band (_paint_region, recorded by
-- UiDSL.paint / KtHTML paint loops). Anything outside it - siblings that
-- could have grown (rare: counter digits are fixed-width) - is caught by
-- the NEXT full paint or scroll; the value digit itself always repaints.
local function sandbox_step(app, view, list_box, key, id, node, dflt_min, dflt_max)
    app.state.sandbox = app.state.sandbox or {}
    local mn = (node and node.bind_min) or dflt_min
    local mx = (node and node.bind_max) or dflt_max
    if mn > mx then mn, mx = mx, mn end
    local n = tonumber(app.state.sandbox[key]) or 0
    n = math.max(mn, math.min(mx, n + (tonumber(id) or 0)))
    app.state.sandbox[key] = n
    local r = (node and node._parent and node._parent._paint_region)
        or (node and node._paint_region)
    if r and (r.w or 0) > 0 and (r.h or 0) > 0
        and r.y >= list_box.y and r.y + r.h <= list_box.y + list_box.h + 1 then
        -- Sanity: the region must sit INSIDE the list band (sheet tokens
        -- painted elsewhere keep the page-band scoping). Grow the band by a
        -- small pad so centering shifts (font change) still repaint.
        app:refresh(nil, { x = list_box.x, y = r.y - 2,
            w = list_box.w, h = r.h + 4 })
    else
        app:refresh(nil, list_box)
    end
end

function Pages.dashboard(view, bb, x, y, w, h, scroll)
    P.rect(bb, x, y, w, h, Theme.bg)

    local app = view.app
    local m = Theme.metrics()
    local pad = m.pad
    local card_gap = m.card_gap
    local gutter = Theme.scrollbar_w()
    local cols = app:dashboard_columns() or 3
    local card_w = math.floor((w - pad * 2 - (cols - 1) * card_gap - gutter) / cols)
    local desired_card_h = app:dashboard_card_h()
    -- Rich 3-line row: name + tags + meta. Grows with the measured lines so
    -- nothing ever overflows at any DPI/font size.
    local list_row_h = math.max(Theme.scale(84),
        Theme.line_h("small") + Theme.line_h("chip") + Theme.line_h("tiny") + Theme.scale(8))

    local items = app:dashboard_items()
    local view_mode = app.state.settings.dashboard_view == "list" and "list" or "grid"
    local query_active = (app.state.dashboard_query or "") ~= ""
    local filter_active = (app.state.dashboard_filter or "all") ~= "all"

    -- Content starts right under the header (the toolbar lives there now).
    local list_top = y + Theme.scale(6)

    -- Item count line when filtering/searching (measured height)
    if query_active or filter_active then
        P.text(bb, tostring(#items) .. " " .. _("characters"), x + pad, list_top + Theme.scale(2), w - pad * 2, "tiny", { color = Theme.muted })
        list_top = list_top + Theme.line_h("tiny") + Theme.scale(8)
    end

    if #items == 0 then
        local remaining = h - (list_top - y)
        if query_active or filter_active then
            Widgets.empty_state(view, bb, {
                x = x, y = list_top, w = w, h = math.max(remaining, Theme.scale(200)),
                icon = "search",
                text = _("No characters match."),
                action = { label = _("Clear"), on_tap = function()
                    app:set_dashboard_query("")
                    app:set_dashboard_filter("all")
                end },
            })
        else
            Widgets.empty_state(view, bb, {
                x = x, y = list_top, w = w, h = math.max(remaining, Theme.scale(200)),
                icon = "user",
                text = _("No characters yet. Import a character card to start."),
                action = { label = _("Import"), icon = "plus", on_tap = function()
                    app:show_import()
                end },
            })
        end
        Scroll.set_list_bounds(view, x, list_top, w, h - (list_top - y), h - (list_top - y))
        return 0
    end

    local list_h = h - (list_top - y)
    -- Fixed card heights (ST-style): the desired height from Settings →
    -- Dashboard, CAPPED at what fills exactly 2 rows - so 6 cards always fit
    -- with zero scroll. The row count still comes from the content and the
    -- overflow SCROLLS at the same height. (Cap depends only on the
    -- viewport, never on the count: sizes stay identical across 6/7/8+.)
    local card_h = Geom.cap_two_rows(list_h, card_gap, desired_card_h,
        math.floor(card_w * 0.9))
    if os.getenv("KT_DEBUG_GRID") then
        print("DBG grid: rows=" .. math.max(1, math.ceil(#items / cols))
            .. " card_h=" .. card_h
            .. " list_h=" .. list_h .. " desired=" .. desired_card_h
            .. " card_w=" .. card_w)
    end
    -- NOTE: scrolled_list takes the ITEM height (it adds the gap itself):
    -- grid rows pass card_h, list rows list_row_h. Passing step (h + gap)
    -- double-counts the gap and inflates max_scroll by N*gaps.
    local max_scroll
    if view_mode == "grid" then
        -- scrolled_list advances cy per item, so group cards into rows: each
        -- drawn row contains up to `cols` cards side by side.
        local rows = {}
        for i = 1, #items, cols do
            local row = {}
            for c = 0, cols - 1 do
                row[c + 1] = items[i + c]
            end
            table.insert(rows, row)
        end
        max_scroll = Scroll.scrolled_list(view, bb, rows, x, list_top, w, list_h, scroll, card_h, card_gap, function(row, cy, scrollable)
            for c = 0, cols - 1 do
                local card = row[c + 1]
                if card then
                    local cx = x + pad + c * (card_w + card_gap)
                    Cards.character(view, bb, card, cx, cy, card_w, card_h)
                end
            end
        end)
    else
        max_scroll = Scroll.scrolled_list(view, bb, items, x, list_top, w, list_h, scroll, list_row_h, card_gap, function(item, cy, scrollable)
            local row_gutter = scrollable and gutter or 0
            -- Lazy card metadata (the list mode shows the same name/tags).
            if app.apply_card_meta then app:apply_card_meta(item) end
            Cards.list_item(view, bb, item, x + pad, cy, w - pad * 2 - row_gutter, list_row_h)
        end)
    end

    return max_scroll
end

-- === Settings ===
-- Generic settings page: rows (with compact section headers, toggles, values
-- and chevrons) in a variable-height scrolled list.
function Pages.settings_section(view, bb, x, y, w, h, scroll, rows)
    local m = Theme.metrics()
    local pad = m.pad
    local gap = m.card_gap
    local small_lh = Theme.line_h("small")
    local header_h = small_lh + Theme.scale(12)
    local row_h = math.max(m.touch_min, small_lh + Theme.scale(14))
    local gutter = Theme.scrollbar_w()

    -- Expand the row spec into variable-height items. Deck rule (round 4,
    -- item 1): when the WHOLE list fits in the viewport, rows absorb the
    -- leftover evenly (settings rows breathe; sections keep their size +
    -- breathing share) - when it doesn't, measured heights keep scrolling.
    local items = {}
    local n_sections, n_rows = 0, 0
    for _, row in ipairs(rows) do
        if row.section then
            n_sections = n_sections + 1
            table.insert(items, { h = header_h, section = true, text = row.text })
        else
            n_rows = n_rows + 1
            table.insert(items, {
                h = row.subtext
                    and math.max(row_h, Theme.line_h("small") * 2 + Theme.scale(14))
                    or row_h,
                icon = row.icon,
                title = row.text,
                subtitle = row.subtext,
                value_fn = row.value,
                swatch_fn = row.swatch,
                toggle = row.toggle,
                callback = row.callback,
                enabled = row.enabled,
            })
        end
    end
    -- Tail breathing: a scrolling list ends with a spacer so the last row
    -- never sits flush against the viewport edge (the "item cortado" prints).
    local declared_pre = 0
    for _pi, _it in ipairs(items) do declared_pre = declared_pre + _it.h end
    if declared_pre + (#items - 1) * gap > h - Theme.scale(8) then
        items[#items + 1] = { h = Theme.scale(16), spacer = true }
    end
    local list_y = y + Theme.scale(4)
    local list_h = h - Theme.scale(8)
    -- Deck grow (round 4, item 1) WITH A CEILING: rows may grow to at most
    -- 1.35x their natural height (comfortable tap targets, not the
    -- comically tall panels the unbounded grow painted when a page has few
    -- rows - Language with ONE row became a full-screen button). The
    -- remaining leftover stays as breathing room AFTER the last row
    -- (e-ink friendly, matches ZenPM's fixed-row look).
    local declared = 0
    for _, it in ipairs(items) do declared = declared + it.h end
    local grow_extra = list_h - (declared + (#items - 1) * gap)
    if grow_extra > 0 and n_rows > 0 then
        local per_item = math.floor(grow_extra / #items)
        for _, it in ipairs(items) do
            if not it.section then
                -- Cap: at most 1.35x natural height per row (tap targets,
                -- not full-screen buttons). Unused leftover becomes tail
                -- breathing room (nothing paints there; no stretched panel).
                local max_add = math.floor(it.h * 0.35 + 0.5)
                it.h = it.h + math.min(per_item, max_add)
            end
        end
    end
    return Scroll.scrolled_list_var(view, bb, items, x, list_y, w, list_h, scroll, gap, function(item, item_y, scrollable)
        local row_x = x + pad
        local row_w = w - pad * 2 - (scrollable and gutter or 0)

        if item.section then
            Widgets.section_header(view, bb, row_x, item_y, row_w, item.text)
            return
        end
        if item.spacer then
            return
        end

        local raw = item.value_fn and item.value_fn() or nil
        -- Boolean values drive the toggle only; passing them through would
        -- paint tostring(true)/tostring(false) in the value text slot
        -- (W.row paints any truthy non-"" value). Normalize to nil here
        -- (W.row also guards with a type check as a second line of defense).
        local value = (type(raw) == "boolean") and nil or raw
        local toggled = raw == true
        -- Swatch rows (the color editor): a hex chip replaces the value
        -- text when a color is set; unset keeps the "Default" label.
        local swatch = nil
        if item.swatch_fn and type(raw) == "string" and raw:match("^#%x%x%x%x%x%x$") then
            local okc, sc = pcall(function()
                return require("ffi/blitbuffer").colorFromString(raw)
            end)
            if okc and sc then swatch = sc end
        end
        Widgets.row(view, bb, {
            x = row_x, y = item_y, w = row_w, h = item.h,
            icon = item.icon,
            title = item.title,
            subtitle = item.subtitle,
            -- NOTE: truthiness, never ~= nil: a cdata color would route
            -- through ColorRGB32 __eq and crash (the AGENTS.md gotcha).
            value = swatch and nil or value,
            swatch = swatch,
            chevron = not item.toggle and value == nil,
            toggle = item.toggle,
            toggle_value = item.toggle and toggled,
            on_toggle = item.callback,
            on_tap = item.callback,
            enabled = item.enabled,
        })
    end)
end

-- Settings main menu: categories that open submenus (SillyTavern-style).
function Pages.settings(view, bb, x, y, w, h, scroll)
    local app = view.app
    local Storage = require("kt_storage")
    local rows = {
        {
            text = _("Personas"), icon = "user",
            value = function()
                local data = Storage.list_personas()
                local active_id = data.active
                local count = #(data.list or {})
                for _, p in ipairs(data.list or {}) do
                    if p.id == active_id then
                        return (p.name or "?") .. " (" .. tostring(count) .. ")"
                    end
                end
                return count == 0 and _("None") or tostring(count)
            end,
            callback = function()
                app:navigate("personas")
            end,
        },
        { text = _("Appearance"), icon = "magic", callback = function() app:navigate("settings_appearance") end },
        { text = _("Behavior"), icon = "wrench", callback = function() app:navigate("settings_behavior") end },
        -- SillyTavern's split: Settings holds the app's own options, extension
        -- panels live behind their own entry (Memory is the only one today).
        { text = _("Extensions"), icon = "bookmark", callback = function() app:navigate("settings_extensions") end },
        { text = _("Network"), icon = "bolt", callback = function() app:navigate("settings_network") end },
        { text = _("Language"), icon = "comments", callback = function() app:navigate("settings_language") end },
        { text = _("Presets"), icon = "sliders", callback = function() app:navigate("presets") end },
        { text = _("Data"), icon = "folder", callback = function() app:navigate("settings_data") end },
        { text = _("Updates"), icon = "download", callback = function() app:navigate("settings_updates") end },
    }
    -- Debug Mode category: only exists while the mode is armed (triple-tap
    -- "Installed" on Updates). Holds the experimental/dangerous options.
    if app.state.settings.debug_mode then
        rows[#rows + 1] = {
            text = _("Debug"), icon = "wrench",
            callback = function() app:navigate("settings_debug") end,
        }
    end

    -- Easter egg (debug builds): animated memento pinned under the
    -- settings categories. Its band is an ABSOLUTE px band so the list
    -- never slides beneath the GIF (kept from the round-2 fix).
    local band_h = 0
    local banner = nil
    if app.state.settings.debug_mode then
        local m0 = Theme.metrics()
        local pad0 = m0.pad
        local img_s0 = Theme.scale(150)
        local gap0 = Theme.scale(12)
        local tiny_lh0 = Theme.line_h("tiny")
        local t1 = _("You are in Debug Mode!")
        local t2 = _("Debug Mode active - experimental features enabled.")
        local note_w0 = math.max(8, w - pad0 * 2 - img_s0 - gap0)
        local fit1 = Widgets.fit_text(t1, note_w0, "tiny", { bold = true })
        local sub_lines = math.max(1, P.paragraph_line_count(t2, note_w0, "tiny"))
        local text_h0 = tiny_lh0 + Theme.scale(3) + sub_lines * tiny_lh0
        local block_h = math.max(img_s0, text_h0)
        band_h = block_h + pad0 * 2
        banner = { img_s = img_s0, gap = gap0, tiny_lh = tiny_lh0,
            fit1 = fit1, sub_lines = sub_lines, t2 = t2,
            note_w = note_w0, text_h = text_h0, block_h = block_h }
    end

    -- Deck bands (round 4, item 1): the page DECLARES bands, the deck
    -- distributes pixels. List band grows (leftover space goes to rows,
    -- never to a stray gap); the GIF banner (when armed) is an absolute
    -- px band at the bottom.
    local Deck = require("ktui/deck")
    local band_defs = {
        Deck.card("rows", { grow = true, max = h }),
    }
    if banner then band_defs[#band_defs + 1] = Deck.px("banner", band_h) end
    local rects = Deck.layout(view, band_defs, { x = x, y = y, w = w, h = h })

    -- Rows: same painter as before, but fed by the deck's rect.
    local rrows = rects.rows
    local max_scroll = Pages.settings_section(view, bb, x, rrows.y, w,
        rrows.h, scroll, rows)

    if banner then
        local GifAnim = require("ktui/gifanim")
        local m = Theme.metrics()
        local pad = m.pad
        local img_s = banner.img_s
        local gap = banner.gap
        local tiny_lh = banner.tiny_lh
        local col_w = banner.note_w
        local block_w = img_s + gap + col_w
        local block_h = banner.block_h
        -- The deck pinned this band at the bottom of the body (rects.banner).
        local band_y = rects.banner.y
        local bx = x + math.max(pad, math.floor((w - block_w) / 2))
        local by = band_y + pad
        -- Pre-composited full frames (tools/gen_debug_banner.py): the raw
        -- GIF's delta sub-rects cannot play through KOReader's giflib (only
        -- frame 0 shows the body, the rest render as white boxes).
        local gif_dir = Constants.PLUGIN_DIR .. "/assets/debug_banner"
        local player = GifAnim.ensure(app, view, "debug_banner", gif_dir,
            { w = img_s, h = img_s, rect = { x = bx, y = by, w = img_s, h = img_s } })
        -- The GIF paints through the shared frame painter (bg clear kills
        -- the trail the raw blit used to leave between frames) and marks the
        -- view for a dithered refresh - bitmaps under a no-dither waveform
        -- are the classic gray-ghosting source.
        if not (player and GifAnim.draw(player, bb, bx, by, img_s, img_s)) then
            P.image(bb, gif_dir .. "/frame_1.png", bx, by, img_s, img_s, { cover = true })
        end
        view.dithered = true
        local text_h = banner.text_h
        local ty = by + math.floor((block_h - text_h) / 2)
        P.text(bb, banner.fit1, bx + img_s + gap, ty, col_w + 2, "tiny", { bold = true })
        P.paragraph(bb, banner.t2, bx + img_s + gap, ty + tiny_lh + Theme.scale(3), col_w,
            banner.sub_lines * tiny_lh, "tiny", { color = Theme.muted })
    end
    return max_scroll
end

-- Settings > Appearance: ONE hub for the app chrome and the two chat looks.
-- The scope is always explicit ("this chat" vs the default): the rows show
-- where the current look comes from, and "Adjust" opens the Essential editor
-- already targeted at that scope. Density stays an internal metric (no UI
-- row, author call).
--
-- Flat tree: this hub and the two editors are the only PAGES. Picking a look
-- opens a sheet over whatever page asked for it (Pages.appearance_look_sheet),
-- so there is no chooser page between the hub and the look.
function Pages.settings_appearance(view, bb, x, y, w, h, scroll)
    local app = view.app
    local s = app.state.settings or {}
    local has_chat = app.state.current_chat_path ~= nil

    local function summary(kind)
        local ok, value = pcall(function() return app:appearance_summary(kind) end)
        if ok and type(value) == "table" then return value end
        return { name = _("Default look"), scope = "global" }
    end
    local chat = summary("chat")
    local book = summary("book")

    local function scope_of(info)
        return (has_chat and info.scope == "chat") and "chat" or "global"
    end

    local function scope_note(info)
        if not has_chat then return _("No chat open") end
        return info.scope == "chat" and _("defined in this chat")
            or _("follows the default")
    end

    local function look_row(kind, info, icon, title)
        return {
            text = title,
            icon = icon,
            subtext = scope_note(info),
            value = function() return info.name end,
            callback = function()
                app.state.appearance_scope = scope_of(info)
                Pages.appearance_look_sheet(app, kind)
            end,
        }
    end

    local function adjust_row(kind, info, subtext)
        return {
            text = _("Adjust"),
            icon = "sliders",
            subtext = subtext,
            callback = function()
                app:appearance_open_editor(kind, scope_of(info))
            end,
        }
    end

    local rows = {
        { section = true, text = _("App") },
        {
            text = _("Theme"),
            value = function()
                return s.theme == "inverted" and _("Inverted") or _("Light")
            end,
            callback = function()
                app:choose_setting("theme", _("Theme"), {
                    { label = _("Light"), value = "light" },
                    { label = _("Inverted"), value = "inverted" },
                })
            end,
        },
        {
            text = _("Font size"),
            value = function() return tostring(s.base_font_size) end,
            callback = function() app:prompt_base_font_size() end,
        },
        {
            text = _("Chat mode"),
            icon = "comments",
            subtext = _("List (SillyTavern) or Book (native reader)"),
            value = function()
                return s.chat_mode == "book" and _("Book") or _("List")
            end,
            callback = function()
                local Sheets = require("ktui/sheets")
                local current = s.chat_mode
                Sheets.show(app, {
                    title = _("Chat mode"),
                    actions = {
                        { label = _("List"), icon = "list",
                          checked = (current ~= "book"),
                          on_tap = function() app:set_chat_mode("list") end },
                        { label = _("Book"), icon = "book",
                          checked = (current == "book"),
                          on_tap = function() app:set_chat_mode("book") end },
                    },
                })
            end,
        },
        { section = true, text = _("Chat (List)") },
        look_row("chat", chat, "comments", _("Chat theme")),
        adjust_row("chat", chat, _("Width, font and colors")),
        { section = true, text = _("Book") },
        look_row("book", book, "book", _("Book look")),
        adjust_row("book", book, _("Font, margins and cover")),
        {
            text = _("See in book"),
            icon = "forward",
            subtext = _("Open the generated book"),
            callback = function()
                if app.state.current_chat_path then
                    app:open_book(app.state.current_chat_path)
                else
                    UIManager:show(InfoMessage:new{
                        text = _("Open a chat first"), timeout = 2 })
                end
            end,
        },
        { section = true, text = _("Other") },
        {
            text = _("Dashboard"),
            callback = function() app:navigate("settings_dashboard") end,
        },
    }
    return Pages.settings_section(view, bb, x, y, w, h, scroll, rows)
end

-- === Appearance: pick a look (a sheet, never a page) ======================
-- One sheet lists the looks of a scope and applies them; the scope switch
-- sits at its top, so "apply to this chat" vs "apply to the default" is
-- explicit without another screen. The hub and both editors open this sheet;
-- opts.after runs once a look is applied (the editors return to the hub, the
-- hub itself just repaints).
function Pages.appearance_look_sheet(app, kind, opts)
    local Sheets = require("ktui/sheets")
    local Storage = require("kt_storage")
    local has_chat = app.state.current_chat_path ~= nil
    local after = opts and opts.after
    local scope = app.state.appearance_scope
    if scope ~= "chat" and scope ~= "global" then
        scope = has_chat and "chat" or "global"
    end
    if scope == "chat" and not has_chat then scope = "global" end

    local style_labels = { bubbles = _("Bubbles"), flat = _("Flat") }
    local preset_labels = {
        default = _("Default"), novel = _("Novel"),
        compact = _("Compact"), minimal = _("Minimal"),
    }

    local function active_id()
        if kind == "book" then
            if scope == "chat" then return app.state.current_chat_book_theme_id end
            return app.state.settings.book_theme_id
        end
        if scope == "chat" then return app.state.current_chat_bubble_theme_id end
        return app.state.settings.bubble_theme_id
    end

    local function finish()
        if after then after() else app:refresh(true) end
    end

    local function show()
        app.state.appearance_scope = scope
        local active = active_id() or ""
        local actions = {
            {
                label = _("This chat"), icon = "comments",
                checked = (scope == "chat"), enabled = has_chat,
                on_tap = function() scope = "chat"; show() end,
            },
            {
                label = _("Default"), icon = "star",
                checked = (scope == "global"),
                on_tap = function() scope = "global"; show() end,
            },
        }
        if scope == "chat" then
            actions[#actions + 1] = {
                label = _("Follow the default"), icon = "chev-left",
                on_tap = function()
                    app:appearance_follow_default(kind)
                    finish()
                end,
            }
        end
        local user_themes = kind == "book"
            and (Storage.list_book_themes() or {})
            or (Storage.list_chat_themes() or {})
        if #user_themes == 0 then
            actions[#actions + 1] = {
                label = _("No looks yet."),
                sublabel = _("Create one from the look you already like"),
                on_tap = function() app:appearance_new(kind, scope) end,
            }
        end
        for ti = 1, #user_themes do
            local entry = user_themes[ti]
            local id = entry.id
            local sublabel
            if kind == "book" then
                sublabel = preset_labels[entry.theme and entry.theme.preset]
                    or _("Custom")
            else
                local th = entry.theme or {}
                sublabel = style_labels[th.style] or _("Bubbles")
            end
            actions[#actions + 1] = {
                label = entry.name or "?",
                sublabel = sublabel,
                checked = (id == active),
                on_tap = function()
                    app:appearance_apply(kind, id, scope)
                    finish()
                end,
            }
        end
        local builtins = kind == "book"
            and require("kt_book_theme").BUILTINS()
            or require("ktui/chat_theme").BUILTINS()
        for bi = 1, #builtins do
            local entry = builtins[bi]
            local id = entry.id
            actions[#actions + 1] = {
                label = entry.name or "?",
                checked = (id == active),
                on_tap = function()
                    app:appearance_apply(kind, id, scope)
                    finish()
                end,
            }
        end
        actions[#actions + 1] = {
            label = _("New theme…"), icon = "plus",
            sublabel = _("Start from the look you already like"),
            on_tap = function() app:appearance_new(kind, scope) end,
        }
        actions[#actions + 1] = {
            label = _("Manage themes…"), icon = "sliders",
            on_tap = function()
                app:navigate(kind == "book" and "settings_book_themes"
                    or "settings_bubble_themes")
            end,
        }
        Sheets.show(app, { title = _("Themes"), actions = actions })
    end
    show()
end

-- === Appearance: Essential chat editor ====================================
-- One short screen (~10 knobs). Everything else lives behind "All settings…"
-- (the full editor), and every picker ends with a per-knob reset.
function Pages.appearance_chat_edit(view, bb, x, y, w, h, scroll)
    local app = view.app
    local ChatTheme = require("ktui/chat_theme")
    local scope = app.state.appearance_scope
    local has_chat = app.state.current_chat_path ~= nil
    if scope ~= "chat" and scope ~= "global" then
        scope = has_chat and "chat" or "global"
    end
    if scope == "chat" and not has_chat then scope = "global" end
    if not app.state.editing_theme_id then
        app:appearance_open_editor("chat", scope)
        return 0
    end

    local theme = app:chat_look()
    local theme_name = _("Custom")
    local ok_name, _t, name = pcall(function()
        return app:find_chat_theme(app.state.editing_theme_id)
    end)
    if ok_name and name then theme_name = name end

    local width_labels = {
        ["100"] = _("Full"), ["85"] = _("Wide"),
        ["70"] = _("Medium"), ["50"] = _("Narrow"),
    }
    local spacing_labels = {
        ["85"] = _("Compact"), ["100"] = _("Normal"),
        ["115"] = _("Airy"), ["130"] = _("Relaxed"),
    }
    local style_labels = { bubbles = _("Bubbles"), flat = _("Flat") }

    local function pick(text, current, options, key, display)
        return {
            text = text,
            value = function() return display or tostring(current) end,
            callback = function()
                local Sheets = require("ktui/sheets")
                local actions = {}
                for oi = 1, #options do
                    local opt = options[oi]
                    actions[#actions + 1] = {
                        label = opt.label,
                        checked = (tostring(opt.value) == tostring(current)),
                        on_tap = function()
                            app:edit_chat_theme_key(key, opt.value)
                            app:refresh(true)
                        end,
                    }
                end
                actions[#actions + 1] = {
                    label = _("Back to default"), icon = "refresh",
                    on_tap = function() app:appearance_reset_key("chat", key) end,
                }
                Sheets.show(app, { title = text, actions = actions })
            end,
        }
    end

    local function color_row(title, key)
        return {
            text = title,
            swatch = true,
            value = function()
                return (theme.colors[key] ~= "") and theme.colors[key] or _("Default")
            end,
            callback = function() app:prompt_theme_color(key, title) end,
        }
    end

    local rows = {
        {
            text = _("Apply to"),
            value = function() return scope == "chat" and _("This chat") or _("Default") end,
            callback = function()
                local Sheets = require("ktui/sheets")
                Sheets.show(app, {
                    title = _("Apply to"),
                    actions = {
                        { label = _("This chat"), icon = "comments",
                          checked = scope == "chat", enabled = has_chat,
                          on_tap = function() app:appearance_open_editor("chat", "chat") end },
                        { label = _("Default"), icon = "star",
                          checked = scope == "global",
                          on_tap = function() app:appearance_open_editor("chat", "global") end },
                    },
                })
            end,
        },
        {
            text = _("Theme"),
            value = function() return theme_name end,
            callback = function()
                -- Same look sheet as the hub (no chooser page); applying one
                -- ends this edit, so land back on the hub.
                Pages.appearance_look_sheet(app, "chat", {
                    after = function() app:navigate("settings_appearance") end,
                })
            end,
        },
        { section = true, text = _("Essential") },
        pick(_("Chat style"), theme.style, {
            { label = _("Bubbles"), value = "bubbles" },
            { label = _("Flat"), value = "flat" },
        }, "style", style_labels[theme.style] or theme.style),
        pick(_("Chat width"), theme.chat_width, {
            { label = _("Full"), value = 100 },
            { label = _("Wide"), value = 85 },
            { label = _("Medium"), value = 70 },
            { label = _("Narrow"), value = 50 },
        }, "chat_width", width_labels[tostring(theme.chat_width)] or tostring(theme.chat_width)),
        {
            text = _("Chat font"),
            value = function()
                local f = theme.font_file or ""
                return (f ~= "") and (f:match("[^/]+$") or f) or _("System default")
            end,
            callback = function() app:choose_chat_font() end,
        },
        {
            text = _("Chat font size"),
            value = function()
                return (theme.font_size > 0) and tostring(theme.font_size)
                    or _("Follow base size")
            end,
            callback = function() app:prompt_chat_font_size() end,
        },
        pick(_("Line spacing"), theme.line_spacing, {
            { label = _("Compact"), value = 85 },
            { label = _("Normal"), value = 100 },
            { label = _("Airy"), value = 115 },
            { label = _("Relaxed"), value = 130 },
        }, "line_spacing", spacing_labels[tostring(theme.line_spacing)] or tostring(theme.line_spacing)),
        color_row(_("Text"), "text"),
        color_row(_("Chat surface"), "surface"),
        color_row(_("AI messages"), "ai_panel"),
        color_row(_("User messages"), "user_panel"),
        {
            text = _("Show avatars"),
            toggle = true,
            value = function() return theme.show_avatars end,
            callback = function()
                app:edit_chat_theme_key("show_avatars", not theme.show_avatars)
                app:refresh(true)
            end,
        },
        { section = true, text = _("More") },
        {
            text = _("All settings…"),
            icon = "sliders",
            subtext = _("Borders, avatars, details and CSS"),
            callback = function()
                app:navigate("theme_edit", {
                    editing_theme_id = app.state.editing_theme_id,
                })
            end,
        },
        {
            text = _("Restore defaults"),
            icon = "refresh",
            callback = function()
                local Sheets = require("ktui/sheets")
                Sheets.confirm(app, {
                    title = _("Restore defaults"),
                    text = _("The look goes back to the default preset."),
                    ok_label = _("Restore"),
                    on_ok = function() app:appearance_reset("chat") end,
                })
            end,
        },
    }
    return Pages.settings_section(view, bb, x, y, w, h, scroll, rows)
end

-- === Appearance: Essential book editor ====================================
function Pages.appearance_book_edit(view, bb, x, y, w, h, scroll)
    local app = view.app
    local scope = app.state.appearance_scope
    local has_chat = app.state.current_chat_path ~= nil
    if scope ~= "chat" and scope ~= "global" then
        scope = has_chat and "chat" or "global"
    end
    if scope == "chat" and not has_chat then scope = "global" end
    if not app.state.editing_book_theme_id then
        app:appearance_open_editor("book", scope)
        return 0
    end

    local theme = app:book_theme()
    local theme_name = _("Custom")
    local ok_name, entry = pcall(function()
        return app:find_book_theme(app.state.editing_book_theme_id)
    end)
    if ok_name and entry and entry.name then theme_name = entry.name end

    local margin_labels = {
        narrow = _("Narrow"), normal = _("Normal"), wide = _("Wide"),
    }
    local title_labels = {
        speaker = _("Speaker"), speaker_time = _("Speaker and time"),
        time = _("Time"), number = _("Number"), none = _("None"),
    }
    local separator_labels = {
        line = _("Line"), ornament = _("Ornament"),
        space = _("Space"), none = _("None"),
    }
    local cover_model_labels = {
        none = _("None"), simple = _("Simple"), page = _("Page"),
        poster = _("Poster"), minimal = _("Minimal"),
    }
    local cover_image_labels = {
        none = _("None"), character = _("Character"),
        persona = _("Persona"), both = _("Both"), custom = _("Custom"),
    }

    local function pick(text, current, options, key, display)
        return {
            text = text,
            value = function() return display or tostring(current) end,
            callback = function()
                local Sheets = require("ktui/sheets")
                local actions = {}
                for oi = 1, #options do
                    local opt = options[oi]
                    actions[#actions + 1] = {
                        label = opt.label,
                        checked = (tostring(opt.value) == tostring(current)),
                        on_tap = function()
                            app:set_book_theme_key(key, opt.value)
                            app:refresh(true)
                        end,
                    }
                end
                actions[#actions + 1] = {
                    label = _("Back to default"), icon = "refresh",
                    on_tap = function() app:appearance_reset_key("book", key) end,
                }
                Sheets.show(app, { title = text, actions = actions })
            end,
        }
    end

    local rows = {
        {
            text = _("Apply to"),
            value = function() return scope == "chat" and _("This chat") or _("Default") end,
            callback = function()
                local Sheets = require("ktui/sheets")
                Sheets.show(app, {
                    title = _("Apply to"),
                    actions = {
                        { label = _("This chat"), icon = "comments",
                          checked = scope == "chat", enabled = has_chat,
                          on_tap = function() app:appearance_open_editor("book", "chat") end },
                        { label = _("Default"), icon = "star",
                          checked = scope == "global",
                          on_tap = function() app:appearance_open_editor("book", "global") end },
                    },
                })
            end,
        },
        {
            text = _("Theme"),
            value = function() return theme_name end,
            callback = function()
                -- Same look sheet as the hub (no chooser page); applying one
                -- ends this edit, so land back on the hub.
                Pages.appearance_look_sheet(app, "book", {
                    after = function() app:navigate("settings_appearance") end,
                })
            end,
        },
        { section = true, text = _("Essential") },
        {
            text = _("Book font"),
            value = function()
                local face = theme.font_face or ""
                return (face ~= "") and face or _("Follow the reader")
            end,
            callback = function() app:choose_book_font() end,
        },
        pick(_("Font size"), theme.font_size, {
            { label = _("Follow the reader"), value = 0 },
            { label = "18", value = 18 }, { label = "20", value = 20 },
            { label = "22", value = 22 }, { label = "24", value = 24 },
            { label = "26", value = 26 }, { label = "28", value = 28 },
            { label = "30", value = 30 },
        }, "font_size", theme.font_size > 0 and tostring(theme.font_size)
            or _("Follow the reader")),
        pick(_("Line spacing"), theme.line_spacing, {
            { label = _("Follow the reader"), value = 0 },
            { label = "90", value = 90 }, { label = "100", value = 100 },
            { label = "110", value = 110 }, { label = "120", value = 120 },
            { label = "130", value = 130 }, { label = "150", value = 150 },
        }, "line_spacing", theme.line_spacing > 0 and tostring(theme.line_spacing)
            or _("Follow the reader")),
        pick(_("Margins"), theme.margin, {
            { label = _("Narrow"), value = "narrow" },
            { label = _("Normal"), value = "normal" },
            { label = _("Wide"), value = "wide" },
        }, "margin", margin_labels[theme.margin] or theme.margin),
        pick(_("Message titles"), theme.message_title, {
            { label = _("Speaker"), value = "speaker" },
            { label = _("Speaker and time"), value = "speaker_time" },
            { label = _("Time"), value = "time" },
            { label = _("Number"), value = "number" },
            { label = _("None"), value = "none" },
        }, "message_title", title_labels[theme.message_title] or theme.message_title),
        pick(_("Separator"), theme.separator, {
            { label = _("Line"), value = "line" },
            { label = _("Ornament"), value = "ornament" },
            { label = _("Space"), value = "space" },
            { label = _("None"), value = "none" },
        }, "separator", separator_labels[theme.separator] or theme.separator),
        pick(_("Cover model"), theme.cover_model, {
            { label = _("None"), value = "none" },
            { label = _("Simple"), value = "simple" },
            { label = _("Page"), value = "page" },
            { label = _("Poster"), value = "poster" },
            { label = _("Minimal"), value = "minimal" },
        }, "cover_model", cover_model_labels[theme.cover_model] or theme.cover_model),
        pick(_("Cover image"), theme.cover_image, {
            { label = _("None"), value = "none" },
            { label = _("Character"), value = "character" },
            { label = _("Persona"), value = "persona" },
            { label = _("Both"), value = "both" },
            { label = _("Custom"), value = "custom" },
        }, "cover_image", cover_image_labels[theme.cover_image] or theme.cover_image),
        {
            text = _("Show reasoning"),
            toggle = true,
            value = function() return theme.show_reasoning end,
            callback = function()
                app:set_book_theme_key("show_reasoning", not theme.show_reasoning)
                app:refresh(true)
            end,
        },
        { section = true, text = _("More") },
        {
            text = _("All settings…"),
            icon = "sliders",
            subtext = _("Page, structure, content and labels"),
            callback = function()
                app:navigate("settings_book_edit", {
                    editing_book_theme_id = app.state.editing_book_theme_id,
                })
            end,
        },
        {
            text = _("Cover…"),
            icon = "book",
            subtext = _("Model, title, art and dedication"),
            callback = function()
                app:navigate("settings_book_cover", {
                    editing_book_theme_id = app.state.editing_book_theme_id,
                })
            end,
        },
        {
            text = _("Text labels"),
            icon = "edit",
            callback = function()
                app:navigate("settings_book_labels", {
                    editing_book_theme_id = app.state.editing_book_theme_id,
                })
            end,
        },
        {
            text = _("Restore defaults"),
            icon = "refresh",
            callback = function()
                local Sheets = require("ktui/sheets")
                Sheets.confirm(app, {
                    title = _("Restore defaults"),
                    text = _("The book look goes back to the default preset. Labels are kept."),
                    ok_label = _("Restore"),
                    on_ok = function() app:appearance_reset("book") end,
                })
            end,
        },
    }
    return Pages.settings_section(view, bb, x, y, w, h, scroll, rows)
end

-- === Memory: rolling summary + knobs ======================================
-- One page: the summary text itself, the automatic update and where it lands
-- in the prompt. The summary is per chat (stored in the header), the knobs are
-- global; reachable from Chat Options → Memory.
function Pages.chat_memory(view, bb, x, y, w, h, scroll)
    local app = view.app
    -- Native dialogs are required INSIDE the callbacks: ktui/modals pulls
    -- KOReader widgets that a page paint must never need (the harness and the
    -- boot path would load them just to draw a row list).
    local Memory = require("kt_memory")
    local cfg = app:memory_cfg()
    local rec = (app._chat_memory and app:_chat_memory()) or { text = "", at = 0 }
    local has_chat = app.state.current_chat_path ~= nil
    local word_count = Memory.words(rec.text)

    local position_labels = {
        prompt = _("In the prompt"),
        depth = _("At depth"),
        none = _("None"),
    }
    local role_labels = { [0] = "system", [1] = "user", [2] = "assistant" }

    -- Numbers are spun with KOReader's own SpinWidget (a hardcoded list of
    -- candidate values forced the user onto somebody else's idea of "a few").
    local function number_row(text, current, key, min, max, step, subtext)
        return {
            text = text,
            subtext = subtext,
            value = function() return tostring(current) end,
            callback = function()
                local Modals = require("ktui/modals")
                Modals.number{
                    title = text,
                    value = current,
                    min = min,
                    max = max,
                    step = step,
                    callback = function(value)
                        app:set_memory_setting(key, value)
                    end,
                }
            end,
        }
    end

    local interval_row = number_row(_("Summarize every N messages"),
        cfg.interval, "interval", 0, 100, 1, _("0 = off"))
    local force_row = number_row(_("Summarize after N words"),
        cfg.force_words, "force_words", 0, 20000, 50, _("0 = off"))

    -- The panel is shared by Settings > Extensions and the chat's own Options.
    -- Without a chat open there is nothing to summarize, restore or clear: those
    -- rows belong to a chat, so they are not drawn at all (the same reason the
    -- per-chat look rows in Appearance say "no chat open" instead of lying).
    local rows = { { section = true, text = _("Summary") } }
    if has_chat then
        -- Which API the summary runs on: the chat's connection (the preset's
        -- model, falling back to the connection's). Not a separate setting.
        rows[#rows + 1] = {
            text = _("Connection"),
            icon = "plug",
            value = function()
                local conn = app.state.current_connection
                if not conn then return _("None") end
                local preset = app:active_preset() or {}
                local model = preset.model_id or conn.model_id or "?"
                return tostring(conn.name or "?") .. " (" .. tostring(model) .. ")"
            end,
            callback = function() app:choose_connection() end,
        }
        rows[#rows + 1] = {
            text = _("Current summary"),
            -- `updated_at` is stored with the summary; showing it is the only
            -- feedback that an automatic update actually ran in the background.
            subtext = rec.text ~= ""
                and (tostring(word_count) .. " / " .. tostring(cfg.words)
                    .. (rec.updated_at and
                        (" · " .. os.date("%d/%m %H:%M", rec.updated_at)) or ""))
                or _("Empty"),
            callback = function()
                local Modals = require("ktui/modals")
                Modals.input(_("Summary"), rec.text or "",
                    _("Edit the summary by hand"), _("Save"),
                    function(text) app:set_chat_memory_text(text) end, nil, true)
            end,
        }
        rows[#rows + 1] = {
            text = _("Summarize now"),
            icon = "bookmark",
            enabled = not app.state.summarizing,
            callback = function() app:memory_summarize_now(false) end,
        }
        -- Undo one update (ST's "Restore previous"): only meaningful when an
        -- earlier summary was replaced.
        rows[#rows + 1] = {
            text = _("Restore previous"),
            icon = "refresh",
            enabled = #(rec.history or {}) > 0,
            callback = function() app:restore_chat_memory() end,
        }
        rows[#rows + 1] = {
            text = _("Clear summary"),
            icon = "trash",
            enabled = rec.text ~= "",
            callback = function()
                local Sheets = require("ktui/sheets")
                Sheets.confirm(app, {
                    title = _("Clear summary"),
                    text = _("The summary is removed from this chat."),
                    ok_label = _("Clear"),
                    on_ok = function() app:clear_chat_memory() end,
                })
            end,
        }
    else
        rows[#rows + 1] = {
            text = _("Open a chat to edit its summary"),
            subtext = _("The options below are the defaults for every chat"),
        }
    end
    rows[#rows + 1] = { section = true, text = _("Automatic") }
    rows[#rows + 1] = {
        text = _("Enabled"),
        toggle = true,
        value = function() return cfg.enabled end,
        callback = function() app:set_memory_setting("enabled", not cfg.enabled) end,
    }
    if has_chat then
        rows[#rows + 1] = {
            text = _("Paused"),
            toggle = true,
            value = function() return rec.paused == true end,
            callback = function() app:set_chat_memory_paused(not rec.paused) end,
        }
    end
    rows[#rows + 1] = interval_row
    rows[#rows + 1] = force_row
    rows[#rows + 1] = { section = true, text = _("Where") }
    rows[#rows + 1] = {
            text = _("Where"),
            value = function() return position_labels[cfg.position] end,
            callback = function()
                local Sheets = require("ktui/sheets")
                local actions = {}
                local order = { "prompt", "depth", "none" }
                for oi = 1, #order do
                    local value = order[oi]
                    actions[oi] = {
                        label = position_labels[value],
                        checked = cfg.position == value,
                        on_tap = function()
                            app:set_memory_setting("position", value)
                        end,
                    }
                end
                Sheets.show(app, { title = _("Where"), actions = actions })
            end,
        }
    if cfg.position == "depth" then
        rows[#rows + 1] = number_row(_("Depth"), cfg.depth, "depth", 0, 20, 1)
        rows[#rows + 1] = {
            text = _("Role"),
            value = function() return role_labels[cfg.role] or "system" end,
            callback = function()
                local Sheets = require("ktui/sheets")
                local actions = {}
                for ri = 0, 2 do
                    local value = ri
                    actions[#actions + 1] = {
                        label = role_labels[value],
                        checked = cfg.role == value,
                        on_tap = function() app:set_memory_setting("role", value) end,
                    }
                end
                Sheets.show(app, { title = _("Role"), actions = actions })
            end,
        }
    end
    rows[#rows + 1] = { section = true, text = _("Insertion") }
    rows[#rows + 1] = number_row(_("Target length"), cfg.words, "words",
        50, 2000, 50, _("Words in the summary"))
    rows[#rows + 1] = {
        text = _("Template"),
        value = function() return cfg.template end,
        callback = function()
            local Modals = require("ktui/modals")
            Modals.input(_("Template"), cfg.template, "", _("Save"),
                function(text)
                    app:set_memory_setting("template", tostring(text or ""))
                end, nil, true)
        end,
    }
    rows[#rows + 1] = {
        text = _("Summary prompt"),
        subtext = _("The instruction sent to the model"),
        callback = function()
            local Modals = require("ktui/modals")
            Modals.input(_("Summary prompt"), cfg.prompt, "", _("Save"),
                function(text)
                    app:set_memory_setting("prompt", tostring(text or ""))
                end, nil, true)
        end,
    }
    rows[#rows + 1] = {
        text = _("Restore default prompt"),
        icon = "refresh",
        callback = function()
            local Sheets = require("ktui/sheets")
            Sheets.confirm(app, {
                title = _("Restore default prompt"),
                text = _("The summary prompt goes back to the default text."),
                ok_label = _("Restore"),
                on_ok = function()
                    app:set_memory_setting("prompt", Memory.DEFAULT_PROMPT)
                end,
            })
        end,
    }
    return Pages.settings_section(view, bb, x, y, w, h, scroll, rows)
end

-- Settings > Extensions: one row per extension panel, the same split
-- SillyTavern makes (Settings for the app, the Extensions panel for
-- extensions). Memory is the only one today; its knobs live in
-- extension_settings.memory and the chat's own summary comes from its header.
function Pages.settings_extensions(view, bb, x, y, w, h, scroll)
    local app = view.app
    local rows = {
        {
            text = _("Memory"),
            icon = "bookmark",
            callback = function() app:navigate("settings_memory") end,
        },
    }
    return Pages.settings_section(view, bb, x, y, w, h, scroll, rows)
end

-- Settings -> Memory: the SAME panel. The knobs are global (SillyTavern keeps
-- them in extension_settings.memory, not in the chat); without a chat open the
-- summary rows simply read as empty/disabled.
function Pages.settings_memory(view, bb, x, y, w, h, scroll)
    return Pages.chat_memory(view, bb, x, y, w, h, scroll)
end

-- Settings > Appearance > Chat themes: the theme launcher. The display
-- mode (List | Book) lives in Appearance and the theme knobs live in the
-- per-theme editor, so this page only routes - create, manage, and the
-- global default picker.
function Pages.settings_appearance_chat(view, bb, x, y, w, h, scroll)
    -- B6 LAUNCHER: the knobs moved into the per-theme editor
    -- (Pages.theme_edit); this page only routes - create, manage, and
    -- the global default picker.
    local app = view.app

    -- Global default (the dialog picks it): show the global name, not the
    -- chat-resolved one (the two states reading as one value was its own
    -- print report).
    local global_id = app.state.settings.bubble_theme_id
    local global_name = nil
    if type(global_id) == "string" and global_id ~= "" then
        local _, nm = app:find_chat_theme(global_id)
        global_name = nm
    end

    local rows = {
        { section = true, text = _("Themes") },
        {
            text = _("New theme"),
            icon = "plus",
            subtext = _("Start a theme from your current look"),
            callback = function() app:create_theme() end,
        },
        {
            text = _("Themes…"),
            icon = "sliders",
            subtext = _("Manage, duplicate, import"),
            callback = function() app:navigate("settings_bubble_themes") end,
        },
        {
            text = _("Default theme"),
            icon = "star",
            subtext = _("For every chat"),
            value = function() return global_name or _("Default look") end,
            callback = function() app:choose_default_bubble_theme() end,
        },
    }

    return Pages.settings_section(view, bb, x, y, w, h, scroll, rows)
end


-- === Book appearance: the launcher =======================================
-- The Book look mirrors the chat themes: a launcher (this page), a manager
-- (the list of looks) and an editor (the knobs).
function Pages.settings_book(view, bb, x, y, w, h, scroll)
    local app = view.app
    local Storage = require("kt_storage")
    local BookTheme = require("kt_book_theme")
    local _ = require("gettext")

    -- The global default (the picker shows the global name, not the
    -- chat-resolved one).
    local global_id = app.state.settings.book_theme_id
    local global_name = nil
    if type(global_id) == "string" and global_id ~= "" then
        local entry = app:find_book_theme(global_id)
        global_name = entry and entry.name
    end

    local rows = {
        { section = true, text = _("Themes") },
        {
            text = _("New theme"),
            icon = "plus",
            subtext = _("Start a look from your current one"),
            callback = function() app:create_book_theme() end,
        },
        {
            text = _("Themes…"),
            icon = "sliders",
            subtext = _("Manage, duplicate, import"),
            callback = function() app:navigate("settings_book_themes") end,
        },
        {
            text = _("Default theme"),
            icon = "star",
            subtext = _("For every chat"),
            value = function() return global_name or _("Current look") end,
            callback = function() app:choose_default_book_theme() end,
        },
    }

    return Pages.settings_section(view, bb, x, y, w, h, scroll, rows)
end

-- === Book themes: the manager ==============================================
-- The user's looks + the built-in presets. Tapping a user look opens the
-- editor (from the settings) or applies it to this chat (in a chat
-- context); the built-ins are read-only code and offer apply/duplicate.
function Pages.book_theme_rows(app)
    local Storage = require("kt_storage")
    local BookTheme = require("kt_book_theme")
    local _ = require("gettext")
    local in_chat_ctx = app.state.in_chat_context == true
    local default_id = app.state.settings.book_theme_id or ""

    local rows = {
        {
            text = _("New theme"),
            icon = "plus",
            subtext = _("Start a look from your current one"),
            callback = function() app:create_book_theme() end,
        },
        {
            text = _("Import theme"),
            icon = "download",
            callback = function() app:import_book_theme() end,
        },
        { section = true, text = _("Your looks") },
    }

    local themes = Storage.list_book_themes() or {}
    if #themes == 0 then
        rows[#rows + 1] = {
            text = _("No looks yet."),
            subtext = _("Create one from the look you already like"),
            callback = function() app:create_book_theme() end,
        }
    end
    for ti, entry in ipairs(themes) do
        local theme = entry
        local is_default = (default_id == theme.id)
        rows[#rows + 1] = {
            icon = "book",
            text = theme.name or theme.theme.name or "?",
            subtext = is_default and _("Default for every chat") or nil,
            value = is_default and (function() return "●" end) or nil,
            callback = function() app:show_book_theme_actions(theme) end,
        }
    end

    rows[#rows + 1] = { section = true, text = _("Built-in looks") }
    for bi, builtin in ipairs(BookTheme.BUILTINS()) do
        local id = builtin.id
        rows[#rows + 1] = {
            icon = "star",
            text = builtin.name,
            value = (default_id == id) and (function() return "●" end) or nil,
            callback = function() app:show_book_builtin_actions(builtin) end,
        }
    end

    return rows
end

function Pages.settings_book_themes(view, bb, x, y, w, h, scroll)
    return Pages.settings_section(view, bb, x, y, w, h, scroll,
        Pages.book_theme_rows(view.app))
end

-- === Book look: the editor ===============================================
-- The knobs of ONE look (the one being edited). The look being edited is
-- app:book_theme() (the editor screen wins over the live look).
function Pages.settings_book_edit(view, bb, x, y, w, h, scroll)
    local app = view.app
    local BookTheme = require("kt_book_theme")
    local _ = require("gettext")
    local theme = app:book_theme()
    local editing_id = app.state.editing_book_theme_id

    -- A picker row. `current` is the RAW value (the checkmark compares it
    -- with the option values); `display` is what the row shows.
    local function pick_row(text, current, options, on_pick, display)
        return {
            text = text,
            value = function() return display or current end,
            callback = function()
                local Sheets = require("ktui/sheets")
                local actions = {}
                for oi = 1, #options do
                    local opt = options[oi]
                    actions[#actions + 1] = {
                        label = opt.label,
                        checked = (tostring(opt.value) == tostring(current)),
                        on_tap = function()
                            on_pick(opt.value)
                        end,
                    }
                end
                Sheets.show(app, { title = text, actions = actions })
            end,
        }
    end

    local function toggle_row(text, current, key)
        return {
            text = text,
            toggle = true,
            value = function() return current end,
            callback = function()
                app:set_book_theme_key(key, not current)
                app:refresh(true)
            end,
        }
    end

    local preset_labels = {
        default = _("Default"), novel = _("Novel"),
        compact = _("Compact"), minimal = _("Minimal"),
    }
    local margin_labels = {
        narrow = _("Narrow"), normal = _("Normal"), wide = _("Wide"),
    }
    local paragraph_labels = {
        compact = _("Compact"), normal = _("Normal"), airy = _("Airy"),
    }
    local avatars_labels = {
        none = _("None"), small = _("Small"), large = _("Large"),
    }
    local avatar_side_labels = {
        left = _("Left"), right = _("Right"),
    }
    local message_title_labels = {
        speaker = _("Speaker"), speaker_time = _("Speaker and time"),
        time = _("Time"), number = _("Number"), none = _("None"),
    }
    local user_style_labels = {
        quote = _("Quote"), panel = _("Panel"), plain = _("Plain"), hidden = _("Hidden"),
    }
    local system_style_labels = {
        dim = _("Dimmed"), plain = _("Plain"), hidden = _("Hidden"),
    }
    local separator_labels = {
        line = _("Line"), ornament = _("Ornament"), space = _("Space"), none = _("None"),
    }
    local code_style_labels = {
        box = _("Boxed"), indent = _("Indented"), plain = _("Plain"),
    }
    local spoiler_labels = {
        mask = _("Masked"), reveal = _("Reveal"),
    }
    local emoji_size_labels = {
        small = _("Small"), normal = _("Normal"), large = _("Large"),
    }
    local inline_images_labels = {
        placeholder = _("Placeholder"), hidden = _("Hidden"),
    }

    local rows = {}

    -- The theme actions FIRST (like the chat theme editor): the destructive
    -- ones must not hide under a screen of knobs.
    if editing_id then
        local entry = app:find_book_theme(editing_id)
        rows[#rows + 1] = {
            text = _("Theme actions…"),
            icon = "sliders",
            subtext = _("Rename, default, duplicate, export, delete"),
            callback = function()
                if entry then
                    app:show_book_theme_actions(entry)
                end
            end,
        }
    end

    rows[#rows + 1] = {
        text = _("Book preset"),
        icon = "star",
        value = function()
            return preset_labels[theme.preset] or _("Custom")
        end,
        callback = function()
            local Sheets = require("ktui/sheets")
            local actions = {}
            for _, preset in ipairs(BookTheme.PRESETS()) do
                local id = preset.id
                actions[#actions + 1] = {
                    label = preset_labels[id] or preset.name,
                    checked = (theme.preset == id),
                    on_tap = function()
                        -- Keep user labels and the look's name when applying a preset.
                        local copy = BookTheme.normalize(preset.theme)
                        for key, value in pairs(copy) do
                            if key ~= "labels" and key ~= "name" and key ~= "preset" then
                                app:set_book_theme_key(key, value)
                            end
                        end
                        app:set_book_theme_key("preset", id)
                    end,
                }
            end
            actions[#actions + 1] = {
                label = _("Custom"),
                checked = (theme.preset == "custom"),
                on_tap = function() end,
            }
            Sheets.show(app, { title = _("Book preset"), actions = actions })
        end,
    }
    rows[#rows + 1] = { section = true, text = _("Page") }
    rows[#rows + 1] = {
        text = _("Book font"),
        value = function()
            local face = theme.font_face or ""
            return (face ~= "") and face or _("Follow the reader")
        end,
        callback = function() app:choose_book_font() end,
    }
    rows[#rows + 1] = pick_row(_("Font size"), theme.font_size,
        {
            { label = _("Follow the reader"), value = 0 },
            { label = "18", value = 18 },
            { label = "20", value = 20 },
            { label = "22", value = 22 },
            { label = "24", value = 24 },
            { label = "26", value = 26 },
            { label = "28", value = 28 },
            { label = "30", value = 30 },
        },
        function(value) app:set_book_theme_key("font_size", value) end,
        theme.font_size > 0 and tostring(theme.font_size) or _("Follow the reader"))
    rows[#rows + 1] = pick_row(_("Line spacing"), theme.line_spacing,
        {
            { label = _("Follow the reader"), value = 0 },
            { label = "90", value = 90 },
            { label = "100", value = 100 },
            { label = "110", value = 110 },
            { label = "120", value = 120 },
            { label = "130", value = 130 },
            { label = "150", value = 150 },
        },
        function(value) app:set_book_theme_key("line_spacing", value) end,
        theme.line_spacing > 0 and tostring(theme.line_spacing) or _("Follow the reader"))
    rows[#rows + 1] = pick_row(_("Font weight"), theme.font_weight,
        {
            { label = _("Follow the reader"), value = 0 },
            { label = _("Regular"), value = 400 },
            { label = _("Medium"), value = 600 },
            { label = _("Bold"), value = 700 },
        },
        function(value) app:set_book_theme_key("font_weight", value) end,
        theme.font_weight > 0 and tostring(theme.font_weight) or _("Follow the reader"))
    rows[#rows + 1] = pick_row(_("Margins"), theme.margin,
        {
            { label = _("Narrow"), value = "narrow" },
            { label = _("Normal"), value = "normal" },
            { label = _("Wide"), value = "wide" },
        },
        function(value) app:set_book_theme_key("margin", value) end,
        margin_labels[theme.margin] or theme.margin)
    rows[#rows + 1] = toggle_row(_("Justify text"), theme.justify, "justify")
    rows[#rows + 1] = toggle_row(_("Hyphenation"), theme.hyphenate, "hyphenate")
    rows[#rows + 1] = pick_row(_("Paragraph spacing"), theme.paragraph_spacing,
        {
            { label = _("Compact"), value = "compact" },
            { label = _("Normal"), value = "normal" },
            { label = _("Airy"), value = "airy" },
        },
        function(value) app:set_book_theme_key("paragraph_spacing", value) end,
        paragraph_labels[theme.paragraph_spacing] or theme.paragraph_spacing)
    rows[#rows + 1] = { section = true, text = _("Structure") }
    rows[#rows + 1] = {
        text = _("Cover…"),
        icon = "book",
        subtext = _("Model, title, art and dedication"),
        value = function()
            local model_labels = {
                none = _("None"), simple = _("Simple"), page = _("Page"),
                poster = _("Poster"), minimal = _("Minimal"),
            }
            return model_labels[theme.cover_model] or _("Simple")
        end,
        callback = function() app:navigate("settings_book_cover") end,
    }
    rows[#rows + 1] = pick_row(_("Avatars"), theme.avatars,
        {
            { label = _("None"), value = "none" },
            { label = _("Small"), value = "small" },
            { label = _("Large"), value = "large" },
        },
        function(value) app:set_book_theme_key("avatars", value) end,
        avatars_labels[theme.avatars] or theme.avatars)
    rows[#rows + 1] = pick_row(_("Avatar side"), theme.avatar_side,
        {
            { label = _("Left"), value = "left" },
            { label = _("Right"), value = "right" },
        },
        function(value) app:set_book_theme_key("avatar_side", value) end,
        avatar_side_labels[theme.avatar_side] or theme.avatar_side)
    rows[#rows + 1] = toggle_row(_("Table of contents"), theme.toc, "toc")
    rows[#rows + 1] = pick_row(_("Message titles"), theme.message_title,
        {
            { label = _("Speaker"), value = "speaker" },
            { label = _("Speaker and time"), value = "speaker_time" },
            { label = _("Time"), value = "time" },
            { label = _("Number"), value = "number" },
            { label = _("None"), value = "none" },
        },
        function(value) app:set_book_theme_key("message_title", value) end,
        message_title_labels[theme.message_title] or theme.message_title)
    rows[#rows + 1] = pick_row(_("User messages"), theme.user_style,
        {
            { label = _("Quote"), value = "quote" },
            { label = _("Panel"), value = "panel" },
            { label = _("Plain"), value = "plain" },
            { label = _("Hidden"), value = "hidden" },
        },
        function(value) app:set_book_theme_key("user_style", value) end,
        user_style_labels[theme.user_style] or theme.user_style)
    rows[#rows + 1] = pick_row(_("System messages"), theme.system_style,
        {
            { label = _("Dimmed"), value = "dim" },
            { label = _("Plain"), value = "plain" },
            { label = _("Hidden"), value = "hidden" },
        },
        function(value) app:set_book_theme_key("system_style", value) end,
        system_style_labels[theme.system_style] or theme.system_style)
    rows[#rows + 1] = toggle_row(_("Show reasoning"), theme.show_reasoning, "show_reasoning")
    rows[#rows + 1] = toggle_row(_("Colophon"), theme.colophon, "colophon")
    rows[#rows + 1] = toggle_row(_("Actions link per message"), theme.message_actions, "message_actions")
    rows[#rows + 1] = toggle_row(_("Compact actions link"), theme.actions_compact, "actions_compact")
    rows[#rows + 1] = pick_row(_("Separator"), theme.separator,
        {
            { label = _("Line"), value = "line" },
            { label = _("Ornament"), value = "ornament" },
            { label = _("Space"), value = "space" },
            { label = _("None"), value = "none" },
        },
        function(value) app:set_book_theme_key("separator", value) end,
        separator_labels[theme.separator] or theme.separator)
    rows[#rows + 1] = toggle_row(_("Merge same speaker"), theme.merge_speakers, "merge_speakers")
    rows[#rows + 1] = toggle_row(_("Page break per message"), theme.page_break, "page_break")
    rows[#rows + 1] = toggle_row(_("Drop cap"), theme.drop_cap, "drop_cap")
    rows[#rows + 1] = { section = true, text = _("Content") }
    rows[#rows + 1] = pick_row(_("Code blocks"), theme.code_style,
        {
            { label = _("Boxed"), value = "box" },
            { label = _("Indented"), value = "indent" },
            { label = _("Plain"), value = "plain" },
        },
        function(value) app:set_book_theme_key("code_style", value) end,
        code_style_labels[theme.code_style] or theme.code_style)
    rows[#rows + 1] = toggle_row(_("Table borders"), theme.table_border, "table_border")
    rows[#rows + 1] = pick_row(_("Spoilers"), theme.spoiler,
        {
            { label = _("Masked"), value = "mask" },
            { label = _("Reveal"), value = "reveal" },
        },
        function(value) app:set_book_theme_key("spoiler", value) end,
        spoiler_labels[theme.spoiler] or theme.spoiler)
    rows[#rows + 1] = pick_row(_("Emoji size"), theme.emoji_size,
        {
            { label = _("Small"), value = "small" },
            { label = _("Normal"), value = "normal" },
            { label = _("Large"), value = "large" },
        },
        function(value) app:set_book_theme_key("emoji_size", value) end,
        emoji_size_labels[theme.emoji_size] or theme.emoji_size)
    rows[#rows + 1] = pick_row(_("Inline images"), theme.inline_images,
        {
            { label = _("Placeholder"), value = "placeholder" },
            { label = _("Hidden"), value = "hidden" },
        },
        function(value) app:set_book_theme_key("inline_images", value) end,
        inline_images_labels[theme.inline_images] or theme.inline_images)
    rows[#rows + 1] = { section = true, text = _("While generating") }
    rows[#rows + 1] = toggle_row(_("Streaming panel"), theme.hud, "hud")
    rows[#rows + 1] = pick_row(_("Panel position"), theme.hud_position,
        {
            { label = _("Bottom"), value = "bottom" },
            { label = _("Top"), value = "top" },
        },
        function(value) app:set_book_theme_key("hud_position", value) end,
        theme.hud_position == "top" and _("Top") or _("Bottom"))
    rows[#rows + 1] = pick_row(_("Preview lines"), theme.hud_lines,
        {
            { label = "1", value = 1 },
            { label = "2", value = 2 },
            { label = "3", value = 3 },
            { label = "4", value = 4 },
            { label = "5", value = 5 },
            { label = "6", value = 6 },
            { label = "8", value = 8 },
        },
        function(value) app:set_book_theme_key("hud_lines", value) end,
        tostring(theme.hud_lines))
    rows[#rows + 1] = toggle_row(_("Panel buttons"), theme.hud_buttons, "hud_buttons")
    rows[#rows + 1] = toggle_row(_("Elapsed time"), theme.hud_elapsed, "hud_elapsed")
    rows[#rows + 1] = toggle_row(_("Character count"), theme.hud_counter, "hud_counter")
    rows[#rows + 1] = toggle_row(_("Preview reasoning"), theme.hud_reasoning, "hud_reasoning")
    rows[#rows + 1] = { section = true, text = _("Advanced") }
    rows[#rows + 1] = {
        text = _("Custom CSS"),
        value = function()
            local css = theme.custom_css or ""
            return (css ~= "") and tostring(#css) .. " chars" or _("None")
        end,
        callback = function() app:prompt_book_custom_css() end,
    }
    rows[#rows + 1] = {
        text = _("Text labels"),
        icon = "edit",
        callback = function() app:navigate("settings_book_labels") end,
    }
    rows[#rows + 1] = {
        text = _("Restore defaults"),
        icon = "refresh",
        callback = function()
            local Sheets = require("ktui/sheets")
            Sheets.confirm(app, {
                title = _("Restore defaults"),
                text = _("The book look goes back to the default preset. Labels are kept."),
                ok_label = _("Restore"),
                on_ok = function() app:reset_book_look() end,
            })
        end,
    }

    return Pages.settings_section(view, bb, x, y, w, h, scroll, rows)
end

-- === Book cover ============================================================
-- The cover is a section of the generated HTML (the book is not an EPUB), so
-- every knob here is markup/CSS: model, text, art and framing. The user's own
-- art is copied into the data dir (App:choose_cover_image), never referenced
-- in place, so a moved card cannot leave the book with a broken cover.
function Pages.settings_book_cover(view, bb, x, y, w, h, scroll)
    local app = view.app
    local theme = app:book_theme()

    local function pick_row(text, current, options, on_pick, display)
        return {
            text = text,
            value = function() return display or tostring(current) end,
            callback = function()
                local Sheets = require("ktui/sheets")
                local actions = {}
                for oi = 1, #options do
                    local opt = options[oi]
                    actions[#actions + 1] = {
                        label = opt.label,
                        checked = (tostring(opt.value) == tostring(current)),
                        on_tap = function() on_pick(opt.value) end,
                    }
                end
                Sheets.show(app, { title = text, actions = actions })
            end,
        }
    end

    local function toggle_row(text, current, key)
        return {
            text = text,
            toggle = true,
            value = function() return current end,
            callback = function()
                app:set_book_theme_key(key, not current)
                app:refresh(true)
            end,
        }
    end

    local function text_row(text, current, placeholder, on_ok)
        return {
            text = text,
            value = function()
                return (current ~= "") and current or _("None")
            end,
            callback = function()
                local Modals = require("ktui/modals")
                Modals.input(text, current, placeholder, _("Save"), on_ok)
            end,
        }
    end

    local model_labels = {
        none = _("None"), simple = _("Simple"), page = _("Page"),
        poster = _("Poster"), minimal = _("Minimal"),
    }
    local title_labels = {
        chat = _("Chat name"), character = _("Character name"),
        both = _("Both"), custom = _("Custom"),
    }
    local subtitle_labels = {
        none = _("None"), character = _("Character"),
        persona = _("Persona"), both = _("Both"),
    }
    local image_labels = {
        none = _("None"), character = _("Character"),
        persona = _("Persona"), both = _("Both"), custom = _("Custom"),
    }
    local frame_labels = {
        none = _("None"), line = _("Line"), panel = _("Panel"),
    }
    local align_labels = { center = _("Center"), left = _("Left") }
    local size_labels = {
        normal = _("Normal"), large = _("Large"), huge = _("Huge"),
    }
    local ornament_labels = {
        none = _("None"), line = _("Line"), ornament = _("Ornament"),
    }

    local image_value
    if theme.cover_image == "custom" then
        local name = theme.cover_image_custom:match("[^/]+$")
        image_value = name or _("Custom")
    else
        image_value = image_labels[theme.cover_image] or theme.cover_image
    end

    local rows = {
        { section = true, text = _("Cover") },
        pick_row(_("Cover model"), theme.cover_model,
            {
                { label = _("None"), value = "none" },
                { label = _("Simple"), value = "simple" },
                { label = _("Page"), value = "page" },
                { label = _("Poster"), value = "poster" },
                { label = _("Minimal"), value = "minimal" },
            },
            function(value) app:set_book_theme_key("cover_model", value) end,
            model_labels[theme.cover_model] or theme.cover_model),
        pick_row(_("Cover title"), theme.cover_title,
            {
                { label = _("Chat name"), value = "chat" },
                { label = _("Character name"), value = "character" },
                { label = _("Both"), value = "both" },
                { label = _("Custom"), value = "custom" },
            },
            function(value) app:set_book_theme_key("cover_title", value) end,
            title_labels[theme.cover_title] or theme.cover_title),
        text_row(_("Custom title"), theme.cover_title_text,
            _("Leave empty to use the default"),
            function(text) app:set_book_theme_key("cover_title_text", text) end),
        pick_row(_("Subtitle"), theme.cover_subtitle,
            {
                { label = _("None"), value = "none" },
                { label = _("Character"), value = "character" },
                { label = _("Persona"), value = "persona" },
                { label = _("Both"), value = "both" },
            },
            function(value) app:set_book_theme_key("cover_subtitle", value) end,
            subtitle_labels[theme.cover_subtitle] or theme.cover_subtitle),
        text_row(_("Dedication"), theme.cover_dedication,
            _("A line under the art"),
            function(text) app:set_book_theme_key("cover_dedication", text) end),
        { section = true, text = _("Art") },
        pick_row(_("Cover image"), theme.cover_image,
            {
                { label = _("None"), value = "none" },
                { label = _("Character"), value = "character" },
                { label = _("Persona"), value = "persona" },
                { label = _("Both"), value = "both" },
                { label = _("Custom"), value = "custom" },
            },
            function(value) app:set_book_theme_key("cover_image", value) end,
            image_value),
        {
            text = _("Choose image…"),
            icon = "image",
            subtext = _("The file is copied into the plugin's data folder"),
            callback = function() app:choose_cover_image() end,
        },
        pick_row(_("Art width"), theme.cover_art_width,
            {
                { label = "40%", value = 40 },
                { label = "55%", value = 55 },
                { label = "70%", value = 70 },
                { label = "85%", value = 85 },
                { label = "100%", value = 100 },
            },
            function(value) app:set_book_theme_key("cover_art_width", value) end,
            tostring(theme.cover_art_width) .. "%"),
        pick_row(_("Art frame"), theme.cover_art_frame,
            {
                { label = _("None"), value = "none" },
                { label = _("Line"), value = "line" },
                { label = _("Panel"), value = "panel" },
            },
            function(value) app:set_book_theme_key("cover_art_frame", value) end,
            frame_labels[theme.cover_art_frame] or theme.cover_art_frame),
        { section = true, text = _("Style") },
        pick_row(_("Alignment"), theme.cover_align,
            {
                { label = _("Center"), value = "center" },
                { label = _("Left"), value = "left" },
            },
            function(value) app:set_book_theme_key("cover_align", value) end,
            align_labels[theme.cover_align] or theme.cover_align),
        pick_row(_("Title size"), theme.cover_title_size,
            {
                { label = _("Normal"), value = "normal" },
                { label = _("Large"), value = "large" },
                { label = _("Huge"), value = "huge" },
            },
            function(value) app:set_book_theme_key("cover_title_size", value) end,
            size_labels[theme.cover_title_size] or theme.cover_title_size),
        toggle_row(_("Uppercase"), theme.cover_uppercase, "cover_uppercase"),
        pick_row(_("Ornament"), theme.cover_ornament,
            {
                { label = _("None"), value = "none" },
                { label = _("Line"), value = "line" },
                { label = _("Ornament"), value = "ornament" },
            },
            function(value) app:set_book_theme_key("cover_ornament", value) end,
            ornament_labels[theme.cover_ornament] or theme.cover_ornament),
        { section = true, text = _("Details") },
        toggle_row(_("Show date"), theme.cover_date, "cover_date"),
        toggle_row(_("Show message count"), theme.cover_count, "cover_count"),
        toggle_row(_("Go to the end link"), theme.cover_actions, "cover_actions"),
    }

    return Pages.settings_section(view, bb, x, y, w, h, scroll, rows)
end

-- === Book labels ============================================================
-- The renameable texts of the book: the in-book links, the speaker names and
-- the native menus. An empty value falls back to the translated default.
-- The rows are built by a PURE function so the whole list can be checked
-- without painting it.
function Pages.book_label_rows(app)
    local BookTheme = require("kt_book_theme")
    local theme = app:book_theme()
    local labels = theme.labels or {}
    local group_titles = {
        book = _("In the book"),
        speaker = _("Speakers"),
        dialog = _("Menus"),
        hud = _("While generating"),
    }
    local rows = {
        {
            text = _("Restore all labels"),
            icon = "refresh",
            callback = function()
                local Sheets = require("ktui/sheets")
                Sheets.confirm(app, {
                    title = _("Restore all labels"),
                    text = _("Every renamed text goes back to its default."),
                    ok_label = _("Restore"),
                    on_ok = function() app:reset_book_labels() end,
                })
            end,
        },
    }
    local current_group = nil
    -- NOT "_": the loop variable would shadow gettext inside this closure.
    for _li, entry in ipairs(BookTheme.LABEL_KEYS) do
        if entry.group ~= current_group then
            current_group = entry.group
            rows[#rows + 1] = {
                section = true,
                text = group_titles[entry.group] or entry.group,
            }
        end
        local key = entry.key
        local default_text = _(entry.default_text)
        rows[#rows + 1] = {
            text = default_text,
            value = function()
                local value = labels[key]
                if type(value) == "string" and value ~= "" then return value end
                return _("Default")
            end,
            callback = function()
                local Modals = require("ktui/modals")
                Modals.input(default_text, labels[key] or "",
                    _("Leave empty to use the default"), _("Save"), function(text)
                        app:set_book_label(key, text)
                    end)
            end,
        }
    end
    return rows
end

function Pages.settings_book_labels(view, bb, x, y, w, h, scroll)
    local app = view.app
    return Pages.settings_section(view, bb, x, y, w, h, scroll,
        Pages.book_label_rows(app))
end

-- Appearance > Chat > Bubble themes: manage the saved chat-look themes and
-- pick the global default. Per-theme actions live in a sheet (apply to THIS
-- chat, set default, rename, duplicate, delete); creating snapshots the
-- current look (live theme or plain settings), importing reads one JSON.
function Pages.settings_bubble_themes(view, bb, x, y, w, h, scroll)
    -- B6 Themes manager: ONE list for every context.
    --  * From the chat (in_chat_context): "Follow the default" on top;
    --    tapping ANY theme applies it to THIS chat and goes back.
    --  * From settings: user themes first (tap = the editor), CREATE
    --    (new/import), built-ins LAST (tap = sheet: default/duplicate/
    --    export). The old lying current_chat_path gate is gone.
    local app = view.app
    local Storage = require("kt_storage")
    local ChatTheme = require("ktui/chat_theme")
    local themes = Storage.list_chat_themes() or {}
    local in_chat_ctx = app.state.in_chat_context == true
    local default_id = app.state.settings.bubble_theme_id or ""

    -- Per-paint normalize memo (audit D5): the list identity is stable
    -- between saves (the storage mtime cache hands back the same table),
    -- so both summary loops below reuse this pass until a save lands.
    local memo = rawget(view, "_themes_norm_memo")
    if not memo or memo.list ~= themes then
        local norm = {}
        for ti = 1, #themes do
            norm[ti] = ChatTheme.normalize(themes[ti].theme)
        end
        memo = { list = themes, norm = norm }
        rawset(view, "_themes_norm_memo", memo)
    end

    local style_labels = {
        bubbles = _("Bubbles"), flat = _("Flat"),
    }
    local shape_labels = {
        round = _("Round"), rounded = _("Rounded"),
        square = _("Square"), rect = _("Rectangular"),
    }
    local rows = {}
    if in_chat_ctx then
        -- Per-chat mode (arrived from the chat's kebab): tap = apply
        -- override, back to the conversation.
        table.insert(rows, {
            text = _("Follow the default"),
            icon = "chev-left",
            callback = function()
                app:set_chat_bubble_theme("")
                app:navigate("chat")
            end,
        })
        for ti, entry in ipairs(themes) do
            local theme = entry
            local th = memo.norm[ti]
            local summary = (style_labels[th.style] or th.style)
                .. " · " .. (shape_labels[th.avatar_shape] or th.avatar_shape)
            local is_active = (app.state.current_chat_bubble_theme_id == theme.id)
            table.insert(rows, {
                text = theme.name or "?",
                subtext = summary,
                value = is_active and (function() return "●" end) or nil,
                callback = function()
                    app:set_chat_bubble_theme(theme.id)
                    app:navigate("chat")
                end,
            })
        end
        for _, b in ipairs(ChatTheme.BUILTINS()) do
            local builtin = b
            local th = builtin.theme
            local is_active = (app.state.current_chat_bubble_theme_id == builtin.id)
            table.insert(rows, {
                text = builtin.name,
                subtext = style_labels[th.style] or th.style,
                value = is_active and (function() return "●" end) or nil,
                callback = function()
                    app:set_chat_bubble_theme(builtin.id)
                    app:navigate("chat")
                end,
            })
        end
        return Pages.settings_section(view, bb, x, y, w, h, scroll, rows)
    end

    -- Settings mode.
    local saved_label = _("Your themes")
    local default_tag = _("Default")
    local rename_label = _("Rename")
    local duplicate_label = _("Duplicate")
    local delete_label = _("Delete")
    local export_label = _("Export theme")
    local set_default_label = _("Set as default")
    local unset_default_label = _("Unset default")
    local theme_name_label = _("Theme name")
    local save_label = _("Save")

    if #themes > 0 then
        table.insert(rows, { section = true, text = saved_label })
        for ti, t in ipairs(themes) do
            local entry = t
            local th = memo.norm[ti]
            local summary = (style_labels[th.style] or th.style)
                .. " · " .. (shape_labels[th.avatar_shape] or th.avatar_shape)
            local is_default = (entry.id == default_id)
            table.insert(rows, {
                text = entry.name or "?",
                subtext = summary,
                value = is_default and (function() return default_tag end) or nil,
                callback = function()
                    app:navigate("theme_edit", { editing_theme_id = entry.id })
                end,
            })
        end
    end
    table.insert(rows, { section = true, text = _("Create") })
    table.insert(rows, {
        text = _("New theme…"), icon = "plus",
        callback = function() app:create_theme() end,
    })
    table.insert(rows, {
        text = _("Import theme…"), icon = "download",
        callback = function() app:import_bubble_theme() end,
    })
    table.insert(rows, { section = true, text = _("Built-in themes") })
    for _, b in ipairs(ChatTheme.BUILTINS()) do
        local builtin = b
        local th = builtin.theme
        table.insert(rows, {
            text = builtin.name,
            subtext = style_labels[th.style] or th.style,
            value = (builtin.id == default_id)
                and (function() return default_tag end) or nil,
            callback = function()
                local Sheets = require("ktui/sheets")
                local self_ref = app
                local actions = {
                    { label = set_default_label, icon = "star",
                      on_tap = function()
                          self_ref:save_setting("bubble_theme_id", builtin.id)
                          self_ref:refresh_bubble_theme()
                          self_ref:refresh(true)
                      end },
                    { label = duplicate_label, icon = "copy",
                      on_tap = function()
                          local copy_id = self_ref:duplicate_bubble_theme(builtin.id)
                          if copy_id then
                              self_ref:navigate("theme_edit",
                                  { editing_theme_id = copy_id })
                          end
                      end },
                    { label = export_label, icon = "upload",
                      on_tap = function()
                          self_ref:export_bubble_theme(builtin.id)
                      end },
                }
                Sheets.show(app, { title = builtin.name, actions = actions })
            end,
        })
    end
    return Pages.settings_section(view, bb, x, y, w, h, scroll, rows)
end

function Pages.theme_edit(view, bb, x, y, w, h, scroll)
    -- B6 theme editor: ONE user theme, explicitly chosen from the manager.
    -- Rows read app:chat_look() (the EDITED theme on this page) and write
    -- through edit_chat_theme_key (explicit target - builtins never land
    -- here). No preview band (author decision); the page title carries
    -- the theme name.
    local app = view.app
    local ChatTheme = require("ktui/chat_theme")

    local editing_id = app.state.editing_theme_id
    if not editing_id then
        -- Direct entry without a target: fall back to the manager.
        app:navigate("settings_bubble_themes")
        return 0
    end
    local theme_table, theme_name = app:find_chat_theme(editing_id)
    if not theme_table then
        app:navigate("settings_bubble_themes")
        return 0
    end
    if (editing_id or ""):sub(1, 8) == "builtin:" then
        -- Builtins are read-only code; the manager sheets own them.
        app:navigate("settings_bubble_themes")
        return 0
    end

    local look = app:chat_look()
    local style_labels = {
        bubbles = _("Bubbles"), flat = _("Flat"),
    }
    local width_labels = {
        ["100"] = _("Full"), ["85"] = _("Wide"),
        ["70"] = _("Medium"), ["50"] = _("Narrow"),
    }
    local radius_labels = {
        small = _("Small"), normal = _("Normal"), large = _("Large"),
    }
    local spacing_labels = {
        ["85"] = _("Compact"), ["100"] = _("Normal"),
        ["115"] = _("Airy"), ["130"] = _("Relaxed"),
    }
    local shape_labels = {
        round = _("Round"), rounded = _("Rounded"),
        square = _("Square"), rect = _("Rectangular"),
    }
    local function pct_value(map, v)
        return map[tostring(v)] or tostring(v)
    end
    local function pick_row(text, current, options, on_pick)
        return {
            text = text,
            value = function() return current end,
            callback = function()
                local Sheets = require("ktui/sheets")
                local actions = {}
                for oi = 1, #options do
                    local opt = options[oi]
                    actions[#actions + 1] = {
                        label = opt.label,
                        checked = (tostring(opt.value) == tostring(current)),
                        on_tap = function()
                            on_pick(opt.value)
                        end,
                    }
                end
                Sheets.show(app, { title = text, actions = actions })
            end,
        }
    end
    local function toggle_row(text, current, key)
        return {
            text = text,
            toggle = true,
            value = function() return current end,
            callback = function()
                app:edit_chat_theme_key(key, not current)
                app:refresh(true)
            end,
        }
    end
    local function color_row(title, key)
        return {
            text = title,
            swatch = true,
            value = function()
                return (look.colors[key] ~= "") and look.colors[key] or _("Default")
            end,
            callback = function() app:prompt_theme_color(key, title) end,
        }
    end

    -- Theme actions FIRST (author call): rename/default/duplicate/export/delete
    -- used to be the LAST section, so a destructive tap meant scrolling past
    -- every appearance knob. The whole block now sits at the top, and Delete
    -- gets the standard confirm sheet (all other deletes have one) since it
    -- is now one tap from the top.
    local rows = {
        { section = true, text = _("Theme") },
        {
            text = _("Theme actions…"),
            icon = "sliders",
            subtext = _("Rename, default, duplicate, export, delete"),
            callback = function()
                local Sheets = require("ktui/sheets")
                local _ = require("gettext")
                local self_ref = app
                local is_default = (app.state.settings.bubble_theme_id == editing_id)
                local actions = {
                    { label = is_default and _("Unset default") or _("Set as default"),
                      icon = "star",
                      on_tap = function()
                          self_ref:save_setting("bubble_theme_id",
                              is_default and "" or editing_id)
                          self_ref:refresh_bubble_theme()
                          self_ref:refresh(true)
                      end },
                    { label = _("Rename"), icon = "edit",
                      on_tap = function()
                          local Modals = require("ktui/modals")
                          Modals.input(_("Theme name"), theme_name or "",
                              _("Theme name"), _("Save"), function(text)
                                  self_ref:rename_bubble_theme(editing_id, text)
                              end)
                      end },
                    { label = _("Duplicate"), icon = "copy",
                      on_tap = function()
                          self_ref:duplicate_bubble_theme(editing_id)
                          self_ref:refresh(true)
                      end },
                    { label = _("Export theme"), icon = "upload",
                      on_tap = function()
                          self_ref:export_bubble_theme(editing_id)
                      end },
                    { label = _("Delete"), icon = "trash", danger = true,
                      on_tap = function()
                          local Sheets2 = require("ktui/sheets")
                          Sheets2.confirm(self_ref, {
                              title = _("Delete theme"),
                              text = _("Delete this theme permanently?"),
                              ok_label = _("Delete"), danger = true,
                              on_ok = function()
                                  self_ref:delete_bubble_theme(editing_id)
                              end,
                          })
                      end },
                }
                if app.state.in_chat_context == true then
                    table.insert(actions, 1, {
                        label = _("Apply to this chat"), icon = "check",
                        on_tap = function()
                            self_ref:set_chat_bubble_theme(editing_id)
                            self_ref:navigate("chat")
                        end,
                    })
                end
                Sheets.show(app, { title = theme_name or _("Themes"), actions = actions })
            end,
        },
        { section = true, text = _("Chat") },
        pick_row(_("Chat style"), style_labels[look.style] or look.style, {
            { label = _("Bubbles"), value = "bubbles" },
            { label = _("Flat"), value = "flat" },
        }, function(v)
            app:edit_chat_theme_key("style", v)
            app:refresh(true)
        end),
        pick_row(_("Chat width"), width_labels[tostring(look.chat_width)]
            or tostring(look.chat_width), {
            { label = _("Full"), value = "100" },
            { label = _("Wide"), value = "85" },
            { label = _("Medium"), value = "70" },
            { label = _("Narrow"), value = "50" },
        }, function(v)
            app:edit_chat_theme_key("chat_width", tonumber(v))
            app:refresh(true)
        end),
        pick_row(_("Bubble radius"),
            radius_labels[look.bubble_radius] or look.bubble_radius, {
            { label = _("Small"), value = "small" },
            { label = _("Normal"), value = "normal" },
            { label = _("Large"), value = "large" },
        }, function(v)
            app:edit_chat_theme_key("bubble_radius", v)
            app:refresh(true)
        end),
        { section = true, text = _("Text") },
        {
            text = _("Chat font"),
            value = function()
                local f = look.font_file or ""
                return (f ~= "") and (f:match("[^/]+$") or f) or _("System default")
            end,
            callback = function() app:choose_chat_font() end,
        },
        {
            text = _("Chat font size"),
            value = function()
                return (look.font_size > 0) and tostring(look.font_size)
                    or _("Follow base size")
            end,
            callback = function() app:prompt_chat_font_size() end,
        },
        pick_row(_("Line spacing"),
            pct_value(spacing_labels, look.line_spacing), {
            { label = _("Compact"), value = "85" },
            { label = _("Normal"), value = "100" },
            { label = _("Airy"), value = "115" },
            { label = _("Relaxed"), value = "130" },
        }, function(v)
            app:edit_chat_theme_key("line_spacing", tonumber(v))
            app:refresh(true)
        end),
        { section = true, text = _("Colors") },
        color_row(_("Text"), "text"),
        color_row(_("Chat surface"), "surface"),
        color_row(_("AI messages"), "ai_panel"),
        color_row(_("User messages"), "user_panel"),
        color_row(_("Border"), "border"),
        color_row(_("Italics"), "italics"),
        color_row(_("Quote"), "quote"),
        { section = true, text = _("Messages") },
        toggle_row(_("Show avatars"), look.show_avatars, "show_avatars"),
        pick_row(_("Avatar shape"),
            shape_labels[look.avatar_shape] or look.avatar_shape, {
            { label = _("Round"), value = "round" },
            { label = _("Rounded"), value = "rounded" },
            { label = _("Square"), value = "square" },
            { label = _("Rectangular"), value = "rect" },
        }, function(v)
            app:edit_chat_theme_key("avatar_shape", v)
            app:refresh(true)
        end),
        pick_row(_("Avatar size"),
            (look.avatar_size == "small" and _("Small"))
            or (look.avatar_size == "large" and _("Large")) or _("Normal"), {
            { label = _("Small"), value = "small" },
            { label = _("Normal"), value = "normal" },
            { label = _("Large"), value = "large" },
        }, function(v)
            app:edit_chat_theme_key("avatar_size", v)
            app:refresh(true)
        end),
        toggle_row(_("Show timestamps"), look.show_timestamps, "show_timestamps"),
        toggle_row(_("Show token counts"), look.show_tokens, "show_tokens"),
        toggle_row(_("Show message IDs"), look.show_msg_ids, "show_msg_ids"),
        toggle_row(_("Generation timer"), look.show_gen_timer, "show_gen_timer"),
        toggle_row(_("Inline images"), look.show_inline_images, "show_inline_images"),
        toggle_row(_("Outline user bubbles"), look.outline_user_bubbles,
            "outline_user_bubbles"),
        { section = true, text = _("Advanced") },
        {
            text = _("Custom CSS"),
            subtext = _("CSS appended to the chat stylesheet (ST custom_css)"),
            value = function()
                local c = look.custom_css or ""
                return (c ~= "") and tostring(#c) .. " chars" or _("None")
            end,
            callback = function() app:prompt_custom_css() end,
        },
        {
            text = _("Chat footer"),
            subtext = _("Clock, battery and message count above the composer"),
            toggle = true,
            value = function() return look.chat_footer == true end,
            callback = function()
                app:edit_chat_theme_key("chat_footer",
                    not (look.chat_footer == true))
                app:refresh(true)
            end,
        },
    }

    return Pages.settings_section(view, bb, x, y, w, h, scroll, rows)
end



-- Dashboard customization: grid layout, card height, what to show on the
-- cards and the caption band style.
function Pages.settings_dashboard(view, bb, x, y, w, h, scroll)
    local app = view.app
    local height_labels = {
        short = _("Short"),
        normal = _("Normal"),
        tall = _("Tall"),
    }
    local view_labels = {
        grid = _("Grid"),
        list = _("List"),
    }
    local caption_labels = {
        soft = _("Semi-transparent"),
        solid = _("Solid"),
        none = _("None"),
    }
    local star_labels = {
        always = _("Always visible"),
        fav = _("Only when favorite"),
        none = _("Hidden"),
    }
    local rows = {
        { text = _("Grid"), section = true },
        {
            text = _("Columns"),
            value = function()
                return tostring(app:dashboard_columns())
            end,
            callback = function()
                app:choose_setting("dashboard_columns", _("Columns"), {
                    { label = "2", value = 2 },
                    { label = "3", value = 3 },
                    { label = "4", value = 4 },
                })
            end,
        },
        {
            text = _("Card height"),
            value = function()
                return height_labels[app.state.settings.dashboard_card_h] or app.state.settings.dashboard_card_h
            end,
            callback = function()
                app:choose_setting("dashboard_card_h", _("Card height"), {
                    { label = _("Short"), value = "short" },
                    { label = _("Normal"), value = "normal" },
                    { label = _("Tall"), value = "tall" },
                })
            end,
        },
        {
            text = _("Default view"),
            value = function()
                return view_labels[app.state.settings.dashboard_view] or app.state.settings.dashboard_view
            end,
            callback = function()
                app:choose_setting("dashboard_view", _("Default view"), {
                    { label = _("Grid"), value = "grid" },
                    { label = _("List"), value = "list" },
                })
            end,
        },
        { text = _("Show on cards"), section = true },
        {
            text = _("Covers"),
            toggle = true,
            value = function() return app.state.settings.show_covers end,
            callback = function() app:toggle_setting("show_covers") end,
        },
        {
            text = _("Name"),
            toggle = true,
            value = function() return app.state.settings.dashboard_show_name end,
            callback = function() app:toggle_setting("dashboard_show_name") end,
        },
        {
            text = _("Tags"),
            toggle = true,
            value = function() return app.state.settings.dashboard_show_tags end,
            callback = function() app:toggle_setting("dashboard_show_tags") end,
        },
        {
            text = _("Tokens & creator"),
            toggle = true,
            value = function() return app.state.settings.dashboard_show_meta end,
            callback = function() app:toggle_setting("dashboard_show_meta") end,
        },
        {
            text = _("Favorite star"),
            value = function()
                local mode = app.state.settings.dashboard_star
                    or (app.state.settings.dashboard_show_star == false and "none" or "always")
                return star_labels[mode] or mode
            end,
            callback = function()
                app:choose_setting("dashboard_star", _("Favorite star"), {
                    { label = _("Always visible"), value = "always" },
                    { label = _("Only when favorite"), value = "fav" },
                    { label = _("Hidden"), value = "none" },
                })
            end,
        },
        { text = _("Caption band"), section = true },
        {
            text = _("Style"),
            value = function()
                return caption_labels[app.state.settings.dashboard_caption] or app.state.settings.dashboard_caption
            end,
            callback = function()
                app:choose_setting("dashboard_caption", _("Caption band"), {
                    { label = _("Semi-transparent"), value = "soft" },
                    { label = _("Solid"), value = "solid" },
                    { label = _("None"), value = "none" },
                })
            end,
        },
        { text = _("Restore defaults"), callback = function() app:reset_dashboard_settings() end },
    }
    return Pages.settings_section(view, bb, x, y, w, h, scroll, rows)
end

function Pages.settings_behavior(view, bb, x, y, w, h, scroll)
    local app = view.app
    local rows = {
        {
            text = _("Streaming"),
            toggle = true,
            value = function() return app.state.settings.streaming end,
            callback = function() app:toggle_setting("streaming") end,
        },
        {
            text = _("Stream update interval"),
            value = function()
                return tostring(math.floor((tonumber(app.state.settings.stream_chunk_interval) or 0.3) * 1000)) .. " ms"
            end,
            callback = function() app:prompt_chunk_interval() end,
        },
        {
            text = _("Stream refresh"),
            subtext = _("How often the screen repaints while streaming"),
            value = function()
                return app:stream_refresh_label()
            end,
            callback = function() app:choose_stream_refresh() end,
        },
        {
            text = _("Trim incomplete sentences"),
            toggle = true,
            value = function() return app.state.settings.trim_sentences end,
            callback = function() app:toggle_setting("trim_sentences") end,
        },
        {
            text = _("Auto-continue"),
            subtext = _("Chain a Continue when the reply hits the token limit"),
            toggle = true,
            value = function() return app.state.settings.auto_continue == true end,
            callback = function() app:toggle_setting("auto_continue") end,
        },
        {
            text = _("Auto-continue target"),
            value = function()
                local n = tonumber(app.state.settings.auto_continue_length) or 200
                return n == 0 and _("Always (no limit)") or tostring(n) .. " tok"
            end,
            callback = function() app:prompt_auto_continue_length() end,
        },
        {
            text = _("Reasoning auto-parse"),
            subtext = _("Strip think tags into the collapsible reasoning block"),
            toggle = true,
            value = function() return app.state.settings.reasoning_auto_parse ~= false end,
            callback = function() app:toggle_setting("reasoning_auto_parse") end,
        },
        {
            text = _("Reasoning prefix"),
            value = function()
                return tostring(app.state.settings.reasoning_prefix or "<think>")
            end,
            callback = function()
                app:prompt_setting("reasoning_prefix", _("Reasoning prefix"), "<think>")
            end,
        },
        {
            text = _("Reasoning suffix"),
            value = function()
                return tostring(app.state.settings.reasoning_suffix or "</think>")
            end,
            callback = function()
                app:prompt_setting("reasoning_suffix", _("Reasoning suffix"), "</think>")
            end,
        },
        {
            text = _("Collapse newlines"),
            toggle = true,
            value = function() return app.state.settings.collapse_newlines end,
            callback = function() app:toggle_setting("collapse_newlines") end,
        },
        {
            text = _("Regex scripts"),
            value = function()
                local n = #(app.state.settings.regex_scripts or {})
                return n == 0 and _("None") or tostring(n)
            end,
            callback = function() app:navigate("regex_scripts") end,
        },
        {
            text = _("Send when empty"),
            subtext = _("Placeholder sent if you submit an empty message (ST send_if_empty)"),
            value = function()
                local v = app.state.settings.send_if_empty
                return (type(v) == "string" and v ~= "") and v or _("Off")
            end,
            callback = function()
                app:prompt_send_if_empty()
            end,
        },
    }
    return Pages.settings_section(view, bb, x, y, w, h, scroll, rows)
end

function Pages.settings_network(view, bb, x, y, w, h, scroll)
    local app = view.app
    local backend_labels = {
        curl_bg = _("Background (curl)"),
        curl_sync = _("Sync curl"),
        http_sync = _("Sync socket"),
    }
    local rows = {
        {
            text = _("Request backend"),
            value = function()
                return backend_labels[app.state.settings.api_backend] or app.state.settings.api_backend
            end,
            callback = function()
                app:choose_setting("api_backend", _("Request backend"), {
                    { label = _("Background (curl)"), value = "curl_bg" },
                    { label = _("Sync curl"), value = "curl_sync" },
                    { label = _("Sync socket"), value = "http_sync" },
                })
            end,
        },
        {
            text = _("Request timeout"),
            value = function()
                local t = tonumber(app.state.settings.api_timeout) or 30
                return tostring(t) .. "s"
            end,
            callback = function()
                app:choose_setting("api_timeout", _("Request timeout"), {
                    { label = "15s", value = 15 },
                    { label = "30s", value = 30 },
                    { label = "60s", value = 60 },
                    { label = "120s", value = 120 },
                })
            end,
        },
        {
            text = _("Stream idle timeout"),
            value = function()
                local t = tonumber(app.state.settings.stream_timeout) or 120
                return tostring(t) .. "s"
            end,
            callback = function()
                app:choose_setting("stream_timeout", _("Stream idle timeout"), {
                    { label = "60s", value = 60 },
                    { label = "120s", value = 120 },
                    { label = "240s", value = 240 },
                    { label = "600s", value = 600 },
                })
            end,
        },
        {
            text = _("Retries (429/5xx)"),
            value = function()
                local r = tonumber(app.state.settings.api_retries)
                if r == nil then r = 1 end
                return tostring(r)
            end,
            callback = function()
                app:choose_setting("api_retries", _("Retries (429/5xx)"), {
                    { label = _("Off"), value = 0 },
                    { label = "1", value = 1 },
                    { label = "2", value = 2 },
                    { label = "3", value = 3 },
                })
            end,
        },
    }
    return Pages.settings_section(view, bb, x, y, w, h, scroll, rows)
end

-- A face with CJK coverage for the language preview quote (ja/zh/ko render
-- as tofu in the default canvas face). KOReader bundles NotoSansCJK; find it
-- in the font list by path. Returns nil when no CJK font is installed.
local function cjk_face(size)
    local ok_font, Font = pcall(require, "ui/font")
    if not ok_font or not Font or type(Font.getFace) ~= "function" then return nil end
    local ok_fl, FontList = pcall(require, "fontlist")
    if ok_fl and FontList and type(FontList.getFontList) == "function" then
        for _i, path in ipairs(FontList:getFontList() or {}) do
            if type(path) == "string" and path:lower():find("cjk") then
                local ok, face = pcall(Font.getFace, Font, path, size)
                if ok and face then return face end
            end
        end
    end
    return nil
end

-- The demo quote shown on the Language page: translated with the selected
-- language (it is a msgid), with the author's name kept as-is. An easter
-- egg from Ninomae Ina'nis.
local function language_preview_text()
    local _ = require("gettext")
    return _("“I shouldn’t be afraid of ending up going ‘nowhere,’ since if I keep trying new things, I’ll eventually end up ‘somewhere’!”")
end

function Pages.settings_language(view, bb, x, y, w, h, scroll)
    local app = view.app
    local m = Theme.metrics()
    local pad = m.pad
    local gutter = Theme.scrollbar_w()
    P.rect(bb, x, y, w, h, Theme.bg)

    local lang_labels = {
        ["pt_BR"] = _("Portuguese (Brazil)"),
        ["pt"] = _("Portuguese (Brazil)"),
        ["es"] = _("Spanish"),
        ["en"] = _("English"),
        ["ja"] = _("Japanese"),
        ["zh_CN"] = _("Chinese (Simplified)"),
        ["zh"] = _("Chinese (Simplified)"),
        ["ko"] = _("Korean"),
        ["de"] = _("German"),
        ["fr"] = _("French"),
        ["it"] = _("Italian"),
    }
    local function lang_label()
        local lang = app:active_lang() or "en"
        local prefix = lang:match("^([a-zA-Z]+)")
        return lang_labels[lang] or lang_labels[prefix] or lang
    end

    -- The language row on top (same look as the other settings sections).
    local row_h = math.max(m.touch_min, Theme.line_h("small") + Theme.scale(14))
    local row_y = y + Theme.scale(6)
    Widgets.row(view, bb, {
        x = x + pad, y = row_y, w = w - pad * 2 - gutter,
        h = row_h, icon = "comments", title = _("Language"),
        value = lang_label(), chevron = true,
        on_tap = function() app:choose_language() end,
    })

    -- The live preview below: the quote in the selected language, centered
    -- and larger, with the author's name (never translated) under it.
    local quote = language_preview_text()
    local qx = x + pad
    local qw = w - pad * 2 - gutter
    local qy = row_y + row_h + Theme.scale(16)
    local qh = h - (qy - y)
    if qh > Theme.scale(40) then
        P.box(bb, qx, qy, qw, qh, {
            border = true, border_size = 1, border_color = Theme.soft,
            background = Theme.panel, radius = Theme.scale(8),
        })
        local inner_x = qx + Theme.scale(14)
        local inner_w = qw - Theme.scale(28)
        local cy = qy + Theme.scale(12)
        P.center_text(bb, _("Preview"), inner_x, cy, inner_w, "tiny",
            { color = Theme.muted })
        cy = cy + Theme.line_h("tiny") + Theme.scale(10)

        -- Bigger, highlighted quote. When the text carries CJK glyphs the
        -- default face lacks them: swap in a CJK font at the same size.
        local quote_size = Theme.get_base_font_size() + 5 -- the "title" size
        local face = nil
        if quote:find("[\227-\239]") then -- 3-byte UTF-8: CJK/kana/hangul
            face = cjk_face(quote_size)
        end
        local quote_h = qy + qh - Theme.scale(34) - cy
        if quote_h > Theme.line_h("title") then
            P.paragraph(bb, quote, inner_x, cy, inner_w, quote_h, "title",
                { align = "center", face = face, color = Theme.ink })
        end
        P.center_text(bb, "— Ninomae Ina'nis", inner_x, qy + qh - Theme.scale(30),
            inner_w, "small", { color = Theme.muted })
    end

    Scroll.set_list_bounds(view, x, y, w, h, h)
    return 0
end

function Pages.settings_data(view, bb, x, y, w, h, scroll)
    local app = view.app
    local Storage = require("kt_storage")
    local rows = {
        { text = _("Import Character Card"), icon = "download", callback = function() app:show_import() end },
        { text = _("Import Chat"), icon = "download", callback = function() app:show_import_chat() end },
        { text = _("Lorebooks"), icon = "book", callback = function() app:show_lorebooks() end },
        { text = _("Quick Replies"), icon = "bolt",
            value = function()
                local n = #(app.state.settings.quick_replies or {})
                return n == 0 and _("None") or tostring(n)
            end,
            callback = function() app:manage_quick_replies() end },
        { text = _("Storage usage"), icon = "save",
            value = function()
                local info = app:get_storage_info()
                return Storage.format_bytes(info.total)
            end,
            callback = function() app:navigate("data_storage") end },
    }
    return Pages.settings_section(view, bb, x, y, w, h, scroll, rows)
end

-- Storage usage: per-category bars (bytes + share + file count) plus
-- backup export/import and data-folder actions.
function Pages.data_storage(view, bb, x, y, w, h, scroll)
    local app = view.app
    local Storage = require("kt_storage")
    local m = Theme.metrics()
    local pad = m.pad
    local info = app:get_storage_info()
    local total = math.max(info.total or 0, 1)
    local ls = Theme.line_h("small")
    local lt = Theme.line_h("tiny")
    local bar_h = ls + lt + Theme.scale(8) + Theme.scale(14)
    local action_h = math.max(m.touch_min, ls + lt + Theme.scale(14))
    local gap = Theme.scale(6)

    -- Deck band heights (round 4, item 1): when the WHOLE page fits in
    -- the viewport, the 4 action rows absorb the leftover space evenly
    -- (rows breathe - the "Refresh cut by nav / scroll that doesn't move"
    -- shape dies here). When it doesn't fit, measured heights preserve the
    -- scroll behavior unchanged.
    local items = {
        { kind = "total", h = ls + lt + Theme.scale(14) },
    }
    for _, c in ipairs(info.cats or {}) do
        items[#items + 1] = { kind = "bar", cat = c, h = bar_h }
    end
    local n_actions = 4
    items[#items + 1] = { kind = "action", title = _("Export backup"), icon = "download",
        h = action_h, cb = function() app:export_backup() end }
    items[#items + 1] = { kind = "action", title = _("Import backup"), icon = "upload",
        h = action_h, cb = function() app:import_backup() end }
    items[#items + 1] = { kind = "action", title = _("Data folder"), icon = "folder",
        value = info.root, h = action_h, cb = function() app:move_data_root() end }
    items[#items + 1] = { kind = "action", title = _("Refresh"), icon = "refresh",
        h = action_h, cb = function() app:refresh_storage() end }
    local stats_h = items[1].h + #info.cats * bar_h
    local total_fit = stats_h + n_actions * action_h + (#items - 1) * gap
    local grow_extra = h - total_fit
    if grow_extra > 0 then
        local per_action = math.floor(grow_extra / n_actions)
        for i = #items - 3, #items do
            items[i].h = action_h + per_action
        end
    end

    local gutter = Theme.scrollbar_w()
    return Scroll.scrolled_list_var(view, bb, items, x, y, w, h, scroll, gap,
        function(item, cy, scrollable)
        local row_w = w - pad * 2 - (scrollable and gutter or 0)
        local rx = x + pad
        if item.kind == "total" then
            P.text(bb, Storage.format_bytes(info.total), rx, cy, row_w, "small", { bold = true })
            P.text(bb, Widgets.truncate(info.root or "", 80), rx, cy + ls + Theme.scale(2),
                row_w, "tiny", { color = Theme.muted })
        elseif item.kind == "bar" then
            local c = item.cat
            local share = math.max(0, math.min(1, (c.bytes or 0) / total))
            P.text(bb, _(c.msgid), rx, cy, row_w, "small", { bold = true })
            local bstr = Storage.format_bytes(c.bytes or 0)
            local bsz = P.text_size(bstr, row_w, "tiny")
            -- Baseline-align: title paints a small face, value a tiny one;
            -- both at cy put the tiny baseline noticeably ABOVE the bold
            -- baseline ("2 B" floated high vs "Presets" - the visible
            -- misalignment on the Data page). Tiny text baseline =
            -- baseline(small) shift + (ls - lt).
            P.text(bb, bstr, rx + row_w - math.min(bsz.w, row_w),
                cy + ls - lt, row_w, "tiny", { color = Theme.muted })
            local by = cy + ls + Theme.scale(4)
            local bw = row_w
            P.rect(bb, rx, by, bw, Theme.scale(8), Theme.soft)
            local fill = math.floor(bw * share)
            if fill > 0 then
                P.rect(bb, rx, by, fill, Theme.scale(8), Theme.ink)
            end
            local sub = tostring(math.floor(share * 100 + 0.5)) .. "% · "
                .. tostring(c.count or 0) .. " " .. _("files")
            P.text(bb, sub, rx, by + Theme.scale(8) + Theme.scale(2), row_w, "tiny",
                { color = Theme.muted })
        else
            Widgets.row(view, bb, {
                x = rx, y = cy, w = row_w, h = item.h,
                title = item.title,
                subtitle = item.value and Widgets.truncate(item.value, 60) or nil,
                chevron = true,
                on_tap = item.cb,
            })
        end
    end)
end

-- === Debug Mode ===
-- Experimental options + the CSS sandbox. Only reachable with debug_mode.
-- Debug category: the KtHTML sandbox with install/reset, pagination mode
-- and the Debug Mode master switch. Older native_test stays in code with
-- no row: frozen, not deleted.
function Pages.settings_debug(view, bb, x, y, w, h, scroll)
    local app = view.app
    local rows = {
        { section = true, text = _("Experimental") },
        { text = _("Test HTML"), icon = "eye",
          subtext = _("Sandbox page painted by MuPDF from HTML"),
          callback = function() app:navigate("html_test") end },
        { text = _("Install html_sandbox.html"), icon = "file",
          subtext = _("Write the demo page into themes/pages/ (tap again to reset)"),
          value = function()
              if require("ktui/kthtml").page_exists("html_sandbox.html") then
                  return _("Installed")
              end
              return nil
          end,
          callback = function() app:install_html_sandbox_file() end },
        { text = _("HTML pagination"), icon = "sort", toggle = true,
          subtext = _("Page-turn scroll for the HTML sandbox"),
          value = function() return app.state.settings.html_pagination == true end,
          callback = function() app:toggle_setting("html_pagination") end },
        { text = _("Show RAM and CPU in the header"), icon = "info-circle", toggle = true,
          subtext = _("Plugin and device usage beside the title dots"),
          value = function() return app.state.settings.debug_header_stats == true end,
          callback = function() app:toggle_setting("debug_header_stats") end },
        { section = true, text = _("Danger zone") },
        { text = _("Debug Mode"), icon = "wrench", toggle = true,
          subtext = _("Turning it off hides this category and the CSS overlay."),
          value = function() return app.state.settings.debug_mode == true end,
          callback = function() app:toggle_debug_mode() end },
    }
    return Pages.settings_section(view, bb, x, y, w, h, scroll, rows)
end

-- HTML sandbox: a page painted from a LITERAL html+css user file
-- (themes/pages/html_sandbox.html) through MuPDF's HtmlBoxWidget. No custom
-- parser: the file is real HTML, links use the kt: scheme (nav/back/toggle
-- /input/action) and taps re-render the doc, one refresh per tap. Dogfoods
-- the kt: router itself (Reload/Shot are page links, no native toolbar).
function Pages.html_test(view, bb, x, y, w, h, scroll)
    local app = view.app
    local KtHTML = require("ktui/kthtml")
    local max_scroll = 0
    local m = Theme.metrics()
    local pad = m.pad
    local list_y = y
    local list_h = h
    local inner_w = w - pad * 2 - Theme.scrollbar_w()
    local paginated = app.state.settings.html_pagination == true

    local actions = {
        reload = function()
            app:apply_settings()
            KtHTML.invalidate(app, "html_sandbox.html")
            app:refresh(true)
            UIManager:show(InfoMessage:new{
                text = _("HTML reloaded"), timeout = 2 })
        end,
        shot = function() app:debug_page_shot() end,
        step = function(id, node)
            KtHTML.invalidate(app, "html_sandbox.html")
            sandbox_step(app, view, { x = x, y = list_y, w = w, h = list_h },
                "conta", id, node, 0, 9)
        end,
        move = function(id, node)
            KtHTML.invalidate(app, "html_sandbox.html")
            sandbox_step(app, view, { x = x, y = list_y, w = w, h = list_h },
                "pos", id, node, 0, 40)
        end,
    }
    -- String-level prepare first (link lint), so the error strip is
    -- reserved BEFORE choosing the layout viewport.
    local src, src_errors = KtHTML.prepare(app, "html_sandbox.html", actions)
    local errors = {}
    for _, e in ipairs(src_errors or {}) do errors[#errors + 1] = e end

    local err_h = 0
    if #errors > 0 then
        err_h = Theme.line_h("tiny") + Theme.scale(8)
        list_h = list_h - err_h
    end

    local doc = src and KtHTML.ensure(app, view, "html_sandbox.html",
        src, inner_w, list_h, { paginated = paginated }) or nil
    local total_h = doc and KtHTML.content_h(doc, list_h) or 0
    max_scroll = math.max(0, total_h - list_h)
    local inner_scroll = math.max(0, math.min(scroll or 0, max_scroll))
    if app.state.scroll and app.scroll_key then
        app.state.scroll[app:scroll_key()] = inner_scroll
    end
    Scroll.set_list_bounds(view, x, list_y, w, list_h,
        (doc and doc.paginated) and list_h or nil)

    -- Clear the list background FIRST to wipe old scrolled content.
    P.rect(bb, x, list_y, w, list_h, Theme.bg)
    -- Content hitbox registered BEFORE paint on purpose: the native
    -- overlays (btn/toggle/field hitboxes registered during paint_window)
    -- must win ties over it, and the scrollbar registered later in
    -- draw_content wins over everything. Reverse-order hit test reads last
    -- registered first - this order is load-bearing, do not "fix" it.
    if doc then
        P.hit(view, x + pad, list_y, inner_w, list_h, function(tx, ty)
            local live = KtHTML.current(app, "html_sandbox.html")
            if live then
                return KtHTML.tap(live, app, "html_sandbox.html", actions,
                    x + pad, list_y, inner_scroll, tx, ty)
            end
            return false
        end, "kthtml:page")
        KtHTML.paint_window(doc, bb, x + pad, list_y, inner_w, list_h,
            inner_scroll, view, actions)
        view.dithered = true -- bitmap content, same hint as images
    end

    -- Errors in their reserved bottom strip with a solid background.
    if #errors > 0 then
        local err_y = list_y + list_h
        P.rect(bb, x, err_y, w, err_h, Theme.bg)
        P.text(bb, _("HTML problems:") .. " " .. table.concat(errors, "; "),
            x + pad, err_y + Theme.scale(4),
            w - pad * 2, "tiny", { color = Theme.muted })
    end
    return max_scroll
end

-- B-pattern demo: native layout (title + buttons) hosting one MuPDF island.
-- Proves canvas structure + HTML content compose with no hitbox conflicts:
-- the island registers its hitbox first, native buttons afterwards win ties.
function Pages.native_test(view, bb, x, y, w, h, scroll)
    local app = view.app
    local m = Theme.metrics()
    local pad = m.pad
    local btn_h = Theme.btn_h()
    local gap = Theme.scale(8)
    P.rect(bb, x, y, w, h, Theme.bg)
    P.text(bb, "Nativo + ilha HTML", x + pad, y + Theme.scale(6),
        w - pad * 2, "heading", { bold = true })
    local title_h = Theme.line_h("heading") + Theme.scale(6)
    local btn_y = y + h - btn_h - Theme.scale(6)
    local iy = y + title_h + gap
    local island_h = math.max(Theme.scale(60), btn_y - gap - iy)
    local inner_w = w - pad * 2 - Theme.scrollbar_w()
    local actions = { shot = function() app:debug_page_shot() end }
    local island_html = [[
<div class="card"><h2>Ilha HTML em pagina nativa</h2>
<p>Este bloco e um documento MuPDF dentro de layout canvas: titulo e botoes sao nativos, o resto e HTML de verdade com link funcional.</p>
<p><a class="pill" href="kt:action:shot">Capturar tela</a></p></div>]]
    Scroll.set_list_bounds(view, x, iy, w, island_h, nil)
    Widgets.html_block(view, bb, { x = x + pad, y = iy, w = inner_w,
        h = island_h, scroll = 0, html = island_html, actions = actions,
        key = "native_demo" })
    view.dithered = true
    local btn_w = math.floor((w - pad * 2 - Theme.scale(12)) / 2)
    Widgets.button(view, bb, { x = x + pad, y = btn_y, w = btn_w, h = btn_h,
        icon = "refresh", label = _("Reload"), on_tap = function()
            require("ktui/kthtml").invalidate(app, "native_demo")
            app:refresh(true)
        end })
    Widgets.button(view, bb, { x = x + pad + btn_w + Theme.scale(12),
        y = btn_y, w = btn_w, h = btn_h,
        icon = "camera", label = _("Shot"), on_tap = function()
            app:debug_page_shot()
        end })
    return 0
end

function Pages.settings_updates(view, bb, x, y, w, h, scroll)
    local app = view.app
    local Update = require("kt_update")
    local repo = Util.trim(tostring(app.state.settings.update_repo or ""))
    local shown_repo = repo ~= "" and repo or Update.default_repo()
    local installed = Update.installed_build(app.state.settings.installed_build)
    local rows = {
        { text = _("Update channel"), icon = "refresh",
            value = function() return app:update_channel_label() end,
            callback = function() app:choose_update_channel() end },
        { text = _("Repository"), icon = "plug",
            value = function() return shown_repo end,
            callback = function() app:prompt_update_repo() end },
        { text = _("Installed"), icon = "info-circle",
            value = function() return Update.about_title(installed) end,
            callback = function()
                -- Triple-tap arms Debug Mode (1.5s window, see kt_app).
                app:_debug_triple_tap()
            end },
        { text = _("Status"), icon = "bolt",
            value = function() return tostring(view.app.state.update_status or "-") end,
            callback = function() end },
        { text = _("What's new"), icon = "info-circle",
            value = function()
                -- When something newer exists the row says so: the page then
                -- shows the NEW notes (that is what "what's new" means).
                local entry = Update.last_entry(app.state.settings)
                if type(entry) == "table" and entry.tag then
                    local installed = Update.installed_build(app.state.settings.installed_build)
                    if installed.channel == "unknown" then
                        local observations = app.state.settings.unknown_build_observations
                        local channel = Update.normalize_channel(app.state.settings.update_channel)
                        local observed = type(observations) == "table" and observations[channel] or nil
                        if type(observed) == "table" and observed.repo == shown_repo
                            and observed.fingerprint == app.state.settings.build_fingerprint then
                            installed = observed.entry
                        else
                            installed = nil
                        end
                    end
                    if installed and Update.is_newer({ channel = entry.channel, version = entry.version,
                        commit = entry.commit }, installed) then
                        return _("Update available")
                    end
                end
                local installed = Update.installed_build(app.state.settings.installed_build)
                return Update.about_title(installed)
            end,
            callback = function() app:show_release_notes() end },
        { text = _("Check for updates automatically"), icon = "refresh", toggle = true,
            value = function() return app.state.settings.update_auto_check ~= false end,
            callback = function()
                local enabled = app.state.settings.update_auto_check == false
                app:save_setting("update_auto_check", enabled)
                app:refresh(true)
                if enabled then app:_schedule_update_check() end
            end },
        { text = _("Check for updates"), icon = "download",
            callback = function() app:check_updates_now() end },
    }
    return Pages.settings_section(view, bb, x, y, w, h, scroll, rows)
end

-- The pixel offset INSIDE a block that is half scrolled out: the page scroll
-- minus the block's top. It is counted ONCE (the block's own top already
-- moved with the scroll).
function Pages.release_notes_offset(scroll, entry_top)
    local offset = (tonumber(scroll) or 0) - (tonumber(entry_top) or 0)
    if offset < 0 then return 0 end
    return offset
end

-- === Release notes ("What's new") ==========================================
-- The cached release notes (stable) or recent commit history (commit channel).
-- The markdown is parsed with ktui/md and painted with the canvas
-- primitives: no MuPDF, no bitmap per block. Every text block is clipped to
-- the content area (a block scrolled half out of view must not bleed under
-- the header).
function Pages.release_notes(view, bb, x, y, w, h, scroll)
    local app = view.app
    local Md = require("ktui/md")
    P.rect(bb, x, y, w, h, Theme.bg)
    local m = Theme.metrics()
    local pad = m.pad
    local gutter = Theme.scrollbar_w()
    local settings = app.state.settings
    local cache = type(settings.update_notes_cache) == "table" and settings.update_notes_cache or {}
    local Update = require("kt_update")
    if cache.channel and Update.normalize_channel(cache.channel)
        ~= Update.normalize_channel(settings.update_channel) then
        -- Keep the old cache for offline use if its channel is selected again,
        -- but never present it as the currently selected channel's notes.
        cache = {}
    end
    local list_x = x + pad
    local list_w = w - pad * 2 - gutter
    local gap = Theme.scale(8)
    local button_h = Theme.btn_h()
    local button_y = y + Theme.scale(6)
    local measured_button_w = Widgets.button_width(_("Refresh"), "refresh")
    local button_w = math.min(list_w, measured_button_w)
    Widgets.button(view, bb, {
        x = list_x + list_w - button_w, y = button_y, w = button_w, h = button_h,
        label = _("Refresh"), icon = "refresh", kind = "secondary",
        enabled = not app.state.notes_loading,
        hit_label = "release_notes:refresh",
        on_tap = function() app:refresh_release_notes() end,
    })
    local list_y = button_y + button_h + gap
    local list_h = math.max(0, h - (list_y - y))

    local title = tostring(cache.title or "")
    local version = tostring(cache.version or "")
    local commit = tostring(cache.commit or "")
    local items = (type(cache.items) == "table") and cache.items or {}
    local body = (type(cache.body) == "string") and cache.body or ""
    local status = app.state.notes_loading and _("Loading release notes…")
        or (app.state.notes_error and _("Could not load release notes.") or nil)
    local history_truncated = cache.truncated
    if cache.channel == "commits" and cache.history_version == 1 then
        local installed = Update.installed_build(settings.installed_build)
        local anchor = installed.channel == "commits" and installed.commit or ""
        if tostring(cache.installed_commit or "") ~= tostring(anchor or "") then
            local history = Update.classify_history(items, anchor)
            items = history.items
            history_truncated = history.truncated
        end
    end

    if title == "" and version == "" and commit == "" and #items == 0 and body == "" then
        Widgets.empty_state(view, bb, {
            x = x, y = list_y, w = w, h = list_h,
            icon = "info-circle",
            text = status or _("No release notes yet."),
        })
        Scroll.set_list_bounds(view, x, y, w, h, h)
        return 0
    end
    if status then
        local status_w = math.max(0, list_w - button_w - gap)
        local fitted = Widgets.fit_text(status, status_w, "tiny")
        P.vcenter_text(bb, fitted, list_x, button_y, status_w, button_h, "tiny",
            { color = Theme.muted })
    end

    -- Inline markdown markers are stripped: the canvas renderer paints plain
    -- text, and a literal "**bold**" reads as noise.
    local function plain(text)
        local s = tostring(text or "")
        s = s:gsub("%*%*(.-)%*%*", "%1")
        s = s:gsub("`([^`]+)`", "%1")
        return s
    end

    -- Reuse wrapped-line counts while scrolling; measuring every commit on
    -- each repaint is expensive on e-ink devices. Invalidate when the cache,
    -- viewport, UI language, or font size changes.
    local gettext_table = require("gettext").translation
    local font_size = Theme.get_base_font_size()
    local measurements = view._release_notes_measurements
    if not measurements or not rawequal(measurements.cache, cache)
        or measurements.width ~= list_w or measurements.font_size ~= font_size
        or not rawequal(measurements.language, gettext_table) then
        measurements = {
            cache = cache, width = list_w, font_size = font_size,
            language = gettext_table, lines = {},
        }
        view._release_notes_measurements = measurements
    end
    local entries = {}
    local function add(text, role, bold, color)
        if text == nil or text == "" then return end
        role = role or "default"
        local key = role .. "\0" .. (bold and "1" or "0") .. "\0" .. text
        local lines = measurements.lines[key]
        if not lines then
            lines = P.paragraph_line_count(text, list_w, role, { bold = bold })
            measurements.lines[key] = lines
        end
        local lh = Theme.line_h(role)
        entries[#entries + 1] = {
            text = text, role = role, bold = bold, color = color,
            h = math.max(lh, lines * lh),
        }
    end

    -- Header: what these notes are about.
    local head = title ~= "" and title or _("Commits")
    add(head, "default", true, nil)
    if cache.channel == "commits" then
        for _ci, item in ipairs(items) do
            if item.installed then
                add(_("Installed version") .. " · " .. tostring(item.sha or ""),
                    "tiny", false, Theme.muted)
                break
            end
        end
    elseif cache.target == "new" then
        add(_("New in %s"):format(version ~= "" and version or "?"), "tiny", false, Theme.muted)
    elseif version ~= "" then
        add(_("Installed version") .. " · " .. version, "tiny", false, Theme.muted)
    end

    -- Newer commits and the installed/older history remain separate, while
    -- the complete message (including its body) stays readable.
    local new_heading, history_heading = false, false
    for _ci, item in ipairs(items) do
        if item.is_new and not new_heading then
            add(_("New since your installation"), "small", true, Theme.muted)
            new_heading = true
        elseif not item.is_new and not history_heading then
            add(_("Recent history"), "small", true, Theme.muted)
            history_heading = true
        end
        local message = plain(item.message or "")
        local subject, body = message:match("^([^\n]*)\n(.*)$")
        if not subject then
            subject, body = message, ""
        end
        body = body:gsub("^\n+", "")
        local installed_prefix = item.installed and (_("Installed") .. " · ") or ""
        add(installed_prefix .. subject, "default", true, nil)
        add(body, "default", false, nil)
        local meta_line = tostring(item.author or "")
        local date = tostring(item.date or "")
        date = date:match("^(%d%d%d%d%-%d%d%-%d%d)T") or date
        if date ~= "" then
            meta_line = (meta_line ~= "" and (meta_line .. " · ") or "") .. date
        end
        local sha = tostring(item.sha or "")
        if sha ~= "" then
            meta_line = (meta_line ~= "" and (meta_line .. " · ") or "") .. sha
        end
        if meta_line ~= "" then
            add(meta_line, "tiny", false, Theme.muted)
        end
    end
    if history_truncated then
        -- The installed commit is older than the window: the list is partial.
        add(_("Only the newest commits are shown."), "tiny", false, Theme.muted)
    end

    -- The stable channel: the release body, parsed as markdown.
    if body ~= "" then
        for _bi, block in ipairs(Md.parse(body) or {}) do
            local kind = block.kind
            if kind == "heading" then
                add(plain(block.text), "default", true, nil)
            elseif kind == "list" then
                add(plain(block.text), "default", false, nil)
            elseif kind == "quote" then
                add(plain(block.text), "default", false, Theme.muted)
            elseif kind == "code" then
                add(plain(block.text), "small", false, nil)
            elseif kind == "rule" then
                add("────────", "small", false, Theme.soft)
            elseif kind == "image" then
                add(_("[Image: %s]"):format(tostring(block.alt or "")), "default", false, Theme.muted)
            elseif kind == "table" then
                local lines = {}
                if type(block.header) == "table" then
                    lines[#lines + 1] = table.concat(block.header, " | ")
                end
                for _ri, row in ipairs(block.rows or {}) do
                    lines[#lines + 1] = table.concat(row, " | ")
                end
                add(table.concat(lines, "\n"), "small", false, nil)
            else
                add(plain(block.text), "default", false, nil)
            end
        end
    end

    -- Layout: the blocks are stacked and the page scrolls as a whole.
    local total = 0
    for _ei, entry in ipairs(entries) do
        entry.top = total
        total = total + entry.h + gap
    end
    local max_scroll = math.max(0, total - list_h)
    local sc = math.max(0, math.min(scroll or 0, max_scroll))
    for _ei, entry in ipairs(entries) do
        local top = list_y + entry.top - sc
        local bottom = top + entry.h
        if bottom > list_y and top < list_y + list_h then
            -- Clip the block to the content area: the part above the viewport
            -- is skipped (offset) and the part below is cut.
            local clipped = math.max(0, list_y - top)
            local draw_y = top + clipped
            local visible_h = math.min(entry.h - clipped, list_y + list_h - draw_y)
            local off = Pages.release_notes_offset(sc, entry.top)
            P.scrollable_paragraph(bb, entry.text, list_x, draw_y, list_w,
                math.max(Theme.line_h(entry.role), visible_h), entry.role, off,
                { bold = entry.bold, color = entry.color, bgcolor = Theme.bg })
        end
    end
    Scroll.set_list_bounds(view, x, y, w, h, list_h)
    return max_scroll
end

-- === Presets ===
function Pages.presets(view, bb, x, y, w, h, scroll)
    local Storage = require("kt_storage")
    P.rect(bb, x, y, w, h, Theme.bg)
    local m = Theme.metrics()
    local pad = m.pad
    local gutter = Theme.scrollbar_w()

    -- Import/New Preset pills moved to the header toolbar (see ui/header.lua).
    local list_top = y + Theme.scale(6)
    local presets = Storage.list_presets() or {}
    local default_id = view.app.state.settings and view.app.state.settings.default_preset_id

    if #presets == 0 then
        Widgets.empty_state(view, bb, {
            x = x, y = list_top, w = w, h = h - (list_top - y),
            icon = "sliders",
            text = _("No presets yet. Presets hold generation parameters (temperature, tokens...)."),
            action = { label = _("New Preset"), icon = "plus", on_tap = function() view.app:edit_preset(nil) end },
        })
        Scroll.set_list_bounds(view, x, y, w, h, h)
        return 0
    end

    local default_lh = Theme.line_h("default")
    local tiny_lh = Theme.line_h("tiny")
    local gap = Theme.scale(6)
    local row_h = fit_row_h(h - (list_top - y),
        math.max(Theme.metrics().touch_min, default_lh + tiny_lh + Theme.scale(14)), gap)

    local function preset_summary(preset)
        local parts = {}
        if preset.model_id and preset.model_id ~= "" then
            table.insert(parts, preset.model_id)
        end
        if preset.temperature then table.insert(parts, "T" .. tostring(preset.temperature)) end
        if preset.max_tokens then table.insert(parts, tostring(preset.max_tokens) .. " " .. _("tok")) end
        if preset.top_p then table.insert(parts, "P" .. tostring(preset.top_p)) end
        local summary = table.concat(parts, " · ")
        summary = Widgets.truncate(summary, 55)
        return summary
    end

    local function draw_item(preset, cy, scrollable)
        local row_w = w - pad * 2 - (scrollable and gutter or 0)
        Widgets.row(view, bb, {
            x = x + pad, y = cy, w = row_w, h = row_h,
            icon = "sliders",
            title = preset.name or "?",
            subtitle = preset_summary(preset),
            check = (default_id == preset.id),
            kebab = true,
            on_kebab = function() view.app:show_preset_actions(preset) end,
            on_tap = function() view.app:show_preset_actions(preset) end,
        })
    end

    local list_h = h - (list_top - y)
    return Scroll.scrolled_list(view, bb, presets, x, list_top, w, list_h, scroll, row_h, gap, draw_item)
end

-- === Personas ===
function Pages.personas(view, bb, x, y, w, h, scroll)
    P.rect(bb, x, y, w, h, Theme.bg)
    local m = Theme.metrics()
    local pad = m.pad
    local gutter = Theme.scrollbar_w()

    -- New Persona pill moved to the header toolbar (see ui/header.lua).
    local list_top = y + Theme.scale(6)
    local Storage = require("kt_storage")
    local data = Storage.list_personas()
    local personas = data.list or {}
    local active_id = data.active

    if #personas == 0 then
        Widgets.empty_state(view, bb, {
            x = x, y = list_top, w = w, h = h - (list_top - y),
            icon = "user",
            text = _("No personas yet. Personas tell the AI who you are."),
            action = { label = _("New Persona"), icon = "plus", on_tap = function() view.app:edit_persona(nil) end },
        })
        Scroll.set_list_bounds(view, x, y, w, h, h)
        return 0
    end

    local default_lh = Theme.line_h("default")
    local tiny_lh = Theme.line_h("tiny")
    local gap = Theme.scale(6)
    local row_h = fit_row_h(h - (list_top - y),
        math.max(Theme.metrics().touch_min, default_lh + tiny_lh + Theme.scale(14)), gap)

    local function draw_item(persona, cy, scrollable)
        local row_w = w - pad * 2 - (scrollable and gutter or 0)
        local row_x = x + pad
        local is_active = (persona.id == active_id)

        -- Card first (full width), then the avatar thumb INSIDE it, then the
        -- text row on top of the remaining width (no box of its own).
        P.box(bb, row_x, cy, row_w, row_h, {
            border = true, border_size = 1, border_color = Theme.soft,
            background = Theme.panel, radius = Theme.scale(6),
        })
        local thumb_size = math.max(Theme.scale(30), math.floor(row_h * 0.52))
        local tx = row_x + Theme.scale(10)
        local ty = cy + math.floor((row_h - thumb_size) / 2)
        -- Round disc like the chat (not a square photo): fallback paints the
        -- initial disc itself when there is no avatar file.
        local drawn = Widgets.avatar(bb, tx, ty, thumb_size,
            (persona.avatar ~= "" and persona.avatar or nil),
            persona.name, Theme.panel)
        if drawn then view.dithered = true end -- photo bitmap: dithered refresh

        local desc = Widgets.truncate((persona.description or ""):gsub("\n", " "), 60)
        Widgets.row(view, bb, {
            x = row_x + thumb_size + Theme.scale(14), y = cy,
            w = row_w - thumb_size - Theme.scale(14), h = row_h,
            style = "plain",
            title = persona.name or "?",
            subtitle = desc,
            check = is_active,
            kebab = true,
            on_kebab = function() view.app:show_persona_actions(persona) end,
            on_tap = function() view.app:show_persona_actions(persona) end,
        })
    end

    local list_h = h - (list_top - y)
    return Scroll.scrolled_list(view, bb, personas, x, list_top, w, list_h, scroll, row_h, gap, draw_item)
end

-- === Character Editor (ccv3 fields) ===
local function editor_field_rows(view, card, fields)
    local function field_value(key)
        local v = card[key]
        if key == "alternate_greetings" and type(v) == "table" then
            local n = #v
            return n == 1 and _("1 greeting") or tostring(n) .. " " .. _("greetings")
        elseif key == "tags" and type(v) == "table" then
            return table.concat(v, ", ")
        end
        return tostring(v or "")
    end
    local rows = {}
    for _i, field in ipairs(fields) do
        table.insert(rows, {
            title = _(field.title),
            preview = field_value(field.key),
            field = field,
        })
    end
    return rows
end

local function draw_editor_page(view, bb, x, y, w, h, scroll, opts)
    P.rect(bb, x, y, w, h, Theme.bg)
    local m = Theme.metrics()
    local pad = m.pad
    local gutter = Theme.scrollbar_w()

    local bar_h = Widgets.page_bar(view, bb, {
        x = x, y = y, w = w,
        title = opts.title,
        actions = {
            { label = _("Save"), icon = "save", kind = "primary", on_tap = opts.on_save },
        },
    })

    local list_top = y + bar_h + Theme.scale(2)
    local small_lh = Theme.line_h("small")
    local tiny_lh = Theme.line_h("tiny")
    local row_h = math.max(Theme.metrics().touch_min, small_lh + tiny_lh + Theme.scale(14))
    local gap = Theme.scale(6)

    local function draw_item(row, cy, scrollable)
        local row_w = w - pad * 2 - (scrollable and gutter or 0)
        -- Section header (preset editor): plain bold label, no card, no hit.
        if row.section then
            Widgets.row(view, bb, {
                x = x + pad, y = cy, w = row_w, h = row_h,
                title = row.title,
                style = "none",
            })
            return
        end
        local preview = Widgets.truncate((row.preview or ""):gsub("\n", " "), 48)
        if preview == "" then
            preview = _("(empty)")
        end
        Widgets.row(view, bb, {
            x = x + pad, y = cy, w = row_w, h = row_h,
            title = row.title,
            subtitle = preview,
            chevron = true,
            on_tap = row.on_tap,
        })
    end

    local list_h = h - (list_top - y)
    return Scroll.scrolled_list(view, bb, opts.rows, x, list_top, w, list_h, scroll, row_h, gap, draw_item)
end

function Pages.character_editor(view, bb, x, y, w, h, scroll)
    local editing = view.app.state.editing_character
    if not editing or not editing.card then
        P.rect(bb, x, y, w, h, Theme.bg)
        Widgets.empty_state(view, bb, {
            x = x, y = y, w = w, h = h,
            icon = "edit", text = _("Nothing to edit."),
        })
        Scroll.set_list_bounds(view, x, y, w, h, h)
        return 0
    end
    local card = editing.card
    local rows = {}
    for _, row in ipairs(editor_field_rows(view, card, view.app.CHARACTER_FIELDS)) do
        row.on_tap = function() view.app:edit_character_field(row.field.key) end
        table.insert(rows, row)
    end
    return draw_editor_page(view, bb, x, y, w, h, scroll, {
        title = _("Edit Character"),
        rows = rows,
        on_save = function() view.app:save_character_edit() end,
    })
end

-- === Preset editor (canvas page; per-field input like the character editor) ===
-- Rows: Prompt Manager on top, then the ST AI Response Configuration fields
-- grouped in sections. Between them sit the Prompt-Manager shortcut rows
-- (Continue Nudge, generation and context utility counts) - the v0.6.7 fix
-- for "editing a preset only shows the parameters": the prompt layout that
-- actually shapes the request is now reachable from the same page for EVERY
-- preset, not just ST imports that shipped a prompts table.
function Pages.preset_editor(view, bb, x, y, w, h, scroll)
    local draft = view.app.state.editing_preset
    if not draft then
        P.rect(bb, x, y, w, h, Theme.bg)
        Widgets.empty_state(view, bb, {
            x = x, y = y, w = w, h = h,
            icon = "sliders", text = _("Nothing to edit."),
        })
        Scroll.set_list_bounds(view, x, y, w, h, h)
        return 0
    end

    -- Active utility counts from the saved order (before/after chatHistory).
    local order = view.app:prompt_order_items() or {}
    local gen_n, ctx_n = 0, 0
    local seen_history = false
    for _j, it in ipairs(order) do
        if it.identifier == "chatHistory" then
            seen_history = true
        elseif it.enabled then
            local is_marker = it.prompt and it.prompt.marker
            if seen_history then
                if is_marker then ctx_n = ctx_n + 1 end
            else
                if not is_marker then gen_n = gen_n + 1 end
            end
        end
    end

    local rows = {}
    -- Prompt Manager entry: always available (edit_preset seeds the ST
    -- defaults on presets that lack prompts/prompt_order).
    table.insert(rows, {
        title = _("Prompt Manager"),
        preview = type(draft.prompts) == "table"
            and (tostring(#draft.prompts) .. " " .. _("prompts")) or _("Not configured"),
        on_tap = function() view.app:open_prompt_manager() end,
    })
    for _i, field in ipairs(view.app.PRESET_FIELDS) do
        -- Section headers are labels, not editable fields.
        if field.section then
            table.insert(rows, { section = true, title = _(field.title) })
        else
            local v = draft[field.key]
            local preview
            if field.boolean then
                preview = v == true and _("True") or (v == false and _("False") or _("Default"))
            elseif v == nil or v == "" then
                preview = ""
            else
                preview = tostring(v)
            end
            table.insert(rows, {
                title = _(field.title),
                preview = preview,
                on_tap = function() view.app:edit_preset_field(field.key) end,
            })
            -- Prompt-Manager companions, anchored to their section's last row.
            if field.key == "streaming" then
                -- End of Main: the Continue nudge is prompt scaffolding.
                local nudge = draft.continue_nudge_prompt
                table.insert(rows, {
                    title = _("Continue Nudge Prompt"),
                    preview = (type(nudge) == "string" and nudge ~= "") and nudge or "",
                    on_tap = function() view.app:edit_continue_nudge() end,
                })
            elseif field.key == "max_tokens" then
                -- End of Generation: jump into the generation-side utilities.
                table.insert(rows, {
                    title = _("Generation prompts"),
                    preview = tostring(gen_n) .. " " .. _("active"),
                    on_tap = function() view.app:open_prompt_manager() end,
                })
            elseif field.key == "openai_max_context" and ctx_n > 0 then
                -- End of Context: markers that carry context into the prompt.
                table.insert(rows, {
                    title = _("Context template prompts"),
                    preview = tostring(ctx_n) .. " " .. _("active"),
                    on_tap = function() view.app:open_prompt_manager() end,
                })
            end
        end
    end
    return draw_editor_page(view, bb, x, y, w, h, scroll, {
        title = _("Edit Preset"),
        rows = rows,
        on_save = function() view.app:save_preset_edit() end,
    })
end

-- === Regex scripts (display/prompt cleanup) ===
function Pages.regex_scripts(view, bb, x, y, w, h, scroll)
    P.rect(bb, x, y, w, h, Theme.bg)
    local m = Theme.metrics()
    local pad = m.pad
    local gutter = Theme.scrollbar_w()

    -- New Script pill moved to the header toolbar (see ui/header.lua).
    local list_top = y + Theme.scale(6)
    local scripts = view.app.state.settings.regex_scripts or {}
    if #scripts == 0 then
        Widgets.empty_state(view, bb, {
            x = x, y = list_top, w = w, h = h - (list_top - y),
            icon = "wrench",
            text = _("No regex scripts. They find/replace text in AI output or prompts (Lua patterns)."),
            action = { label = _("New Script"), icon = "plus", on_tap = function()
                view.app:new_regex_script()
            end },
        })
        Scroll.set_list_bounds(view, x, y, w, h, h)
        return 0
    end

    local small_lh = Theme.line_h("small")
    local tiny_lh = Theme.line_h("tiny")
    local row_h = fit_row_h(h - (list_top - y),
        math.max(m.touch_min, small_lh + tiny_lh + Theme.scale(14)))
    local gap = m.card_gap

    return Scroll.scrolled_list(view, bb, scripts, x, list_top, w, h - (list_top - y), scroll, row_h, gap, function(script, cy, scrollable)
        local row_w = w - pad * 2 - (scrollable and gutter or 0)
        local placement = script.placement == "prompt" and _("prompt")
            or (script.placement == "both" and _("both") or _("display"))
        Widgets.row(view, bb, {
            x = x + pad, y = cy, w = row_w, h = row_h,
            icon = script.disabled and "ban" or "wrench",
            title = script.scriptName or _("Script"),
            subtitle = placement,
            enabled = not script.disabled,
            toggle = true,
            toggle_value = not script.disabled,
            on_toggle = function()
                view.app:toggle_regex_script(script)
            end,
            kebab = true,
            on_kebab = function()
                view.app:show_regex_script_actions(script)
            end,
            on_tap = function()
                view.app:edit_regex_script(script)
            end,
        })
    end)
end

-- === Character view (profile page) ===
-- Layout: page bar (Start Chat + actions menu), large cover (tap → fullscreen
-- viewer), then the card text sections below in a variable-height band.
local _cv_scratch = nil
local _cv_scratch_w, _cv_scratch_h = 0, 0

local function cv_scratch(w, h, bb)
    local t = bb:getType()
    if not _cv_scratch or w > _cv_scratch_w or h > _cv_scratch_h or _cv_scratch:getType() ~= t then
        _cv_scratch = Blitbuffer.new(w, h, t)
        _cv_scratch_w, _cv_scratch_h = w, h
    end
    return _cv_scratch
end

-- Creator Notes rich text: markdown blocks from Md.parse laid out as paint
-- items (measure and paint share this so heights always agree). Inline bold
-- comes from Md.inline (PTF, same as chat bubbles).
local function notes_layout(text, w)
    local Md = require("ktui/md")
    local body_lh = Theme.line_h("default")
    local tiny_lh = Theme.line_h("tiny")
    local gap = Theme.scale(4)
    local items = {}
    text = tostring(text or "")
    if text:match("^%s*$") then
        return items
    end
    local function add_text(t, opts)
        opts = opts or {}
        local lines = math.max(1, P.paragraph_line_count(t, opts.w or w, "default", { bold = opts.bold }))
        items[#items + 1] = { kind = "text", text = t, w = opts.w or w,
            bold = opts.bold, color = opts.color, h = lines * body_lh }
    end
    for _, b in ipairs(Md.parse(text)) do
        if b.kind == "rule" then
            items[#items + 1] = { kind = "rule", w = w, h = Theme.scale(10) }
        elseif b.kind == "image" then
            local t = (b.alt and b.alt ~= "") and ("[" .. b.alt .. "]") or "[image]"
            items[#items + 1] = { kind = "text", text = t, w = w,
                color = Theme.muted, h = tiny_lh }
        elseif b.kind == "table" then
            local rows = {}
            if type(b.header) == "table" then
                rows[#rows + 1] = table.concat(b.header, " | ")
            end
            for _, row in ipairs(b.rows or {}) do
                rows[#rows + 1] = table.concat(row, " | ")
            end
            add_text(table.concat(rows, "\n"))
        elseif b.kind == "code" then
            items[#items + 1] = { kind = "pad", h = Theme.scale(4) }
            add_text(tostring(b.text or ""))
            items[#items + 1] = { kind = "pad", h = Theme.scale(4) }
        elseif b.kind == "heading" then
            add_text(Md.inline(tostring(b.text or "")), { bold = true })
        elseif b.kind == "quote" then
            local qw = math.max(8, w - Theme.scale(8))
            local lines = math.max(1, P.paragraph_line_count(Md.inline(tostring(b.text or "")),
                qw, "default"))
            items[#items + 1] = { kind = "quote", text = Md.inline(tostring(b.text or "")),
                w = qw, h = lines * body_lh }
        else
            add_text(Md.inline(tostring(b.text or "")))
        end
        items[#items + 1] = { kind = "pad", h = gap }
    end
    if #items > 0 and items[#items].kind == "pad" then
        items[#items] = nil
    end
    return items
end

local function notes_height(items)
    local h = 0
    for _, it in ipairs(items) do
        h = h + (it.h or 0)
    end
    if h > 0 then
        h = h + Theme.scale(10)
    end
    return h
end

-- Paint laid-out notes items at (x, oy) in the scratch buffer (already
-- filled); code blocks get a soft backdrop, quotes a left rule.
local function notes_paint(scratch, items, x, oy)
    local y = oy
    for _, it in ipairs(items) do
        if it.kind == "text" then
            P.paragraph(scratch, it.text, x, y, it.w, it.h, "default",
                { bold = it.bold, color = it.color })
        elseif it.kind == "quote" then
            P.rect(scratch, x, y, Theme.scale(2), it.h, Theme.muted)
            P.paragraph(scratch, it.text, x + Theme.scale(6), y, it.w, it.h, "default")
        elseif it.kind == "rule" then
            P.rect(scratch, x, y + math.floor(it.h / 2), it.w or 0, 1, Theme.muted)
        end
        y = y + (it.h or 0)
    end
end

function Pages.character_view(view, bb, x, y, w, h, scroll)
    P.rect(bb, x, y, w, h, Theme.bg)
    local profile = view.app.state.viewing_character
    if not profile or not profile.card then
        Widgets.empty_state(view, bb, {
            x = x, y = y, w = w, h = h,
            icon = "user", text = _("Nothing to view."),
        })
        Scroll.set_list_bounds(view, x, y, w, h, h)
        return 0
    end
    local card = profile.card
    local app = view.app
    local m = Theme.metrics()
    local pad = m.pad

    -- Page bar: Past Chats + actions menu + primary Start Chat
    local bar_h = Widgets.page_bar(view, bb, {
        x = x, y = y, w = w,
        actions = {
            { label = _("Past Chats"), icon = "clock", kind = "secondary", on_tap = function()
                app.state.current_character = card.name or profile.name
                app.state.current_character_file = profile.path
                app:show_past_chats()
            end },
            { label = _("Actions"), icon = "ellipsis-v", kind = "secondary", on_tap = function()
                local item = { path = profile.path, fav = require("kt_storage").is_favorite(profile.path) }
                app:show_character_actions(item)
            end },
            { label = _("Start Chat"), icon = "chat", kind = "primary", on_tap = function()
                app:start_new_chat(profile.path, card.name or profile.name)
            end },
        },
    })

    local top = y + bar_h
    local content_w = w - pad * 2

    -- Read view: curated fields only (prompt-technical ones live in the card
    -- editor). Labels are _() literals so the extractor covers them; open[]
    -- is keyed by stable id so switching language keeps the state.
    local sections = {}
    local function add_section(id, label, text)
        text = tostring(text or "")
        if text == "" then return end
        table.insert(sections, { id = id, label = label, text = text })
    end
    add_section("description", _("Description"), card.description)
    add_section("personality", _("Personality"), card.personality)
    add_section("scenario", _("Scenario"), card.scenario)
    add_section("first_mes", _("First Message"), card.first_mes)
    add_section("tags", _("Tags"), card.tags and #card.tags > 0 and table.concat(card.tags, ", ") or "")

    -- Measure per-section text heights (paragraph with the same face used at
    -- draw time, so measurement matches rendering).
    local label_lh = Theme.line_h("small")
    local body_lh = Theme.line_h("default")
    local section_gap = Theme.scale(12)

    -- Rich header (scrolls with the content): medium avatar + name/creator/
    -- tokens column, tag line below. Tap the avatar for fullscreen.
    local av_s = Theme.scale(120)
    local av_x = x + pad
    local av_y = top + Theme.scale(4)
    local col_x = av_x + av_s + Theme.scale(10)
    local col_w = math.max(8, x + w - pad - col_x)
    local head_text_h = label_lh
    local creator = tostring(card.creator or "")
    if creator ~= "" then
        head_text_h = head_text_h + Theme.scale(2) + Theme.line_h("tiny")
    end
    if (profile.tokens or 0) > 0 then
        head_text_h = head_text_h + Theme.scale(2) + Theme.line_h("tiny")
    end
    local header_h = math.max(av_s, head_text_h)
    local tags_line = ""
    if card.tags and #card.tags > 0 then
        tags_line = Widgets.fit_text(table.concat(card.tags, ", "), content_w, "tiny")
    end
    if tags_line ~= "" then
        header_h = header_h + Theme.scale(6) + Theme.line_h("tiny")
    end
    local view_top = av_y + header_h + Theme.scale(10)

    local avail = (y + h) - view_top
    local text_w = w - pad * 2 - Theme.scale(8)
    -- Collapsible sections (all closed per visit): open[sec.id] expands
    -- the full text; closed shows label + 1-line preview. Tap toggles.
    local open = view.app.state.character_view_open
    if type(open) ~= "table" then
        open = {}
        view.app.state.character_view_open = open
    end
    local tiny_lh = Theme.line_h("tiny")
    local block_h = {}
    local total_h = 0
    for i, sec in ipairs(sections) do
        local head = label_lh + Theme.scale(4)
        if open[sec.id] then
            local nlines = math.max(1, #(TextBoxWidget:new{
                text = sec.text,
                face = Theme.face("default"),
                width = math.max(text_w, 1),
                height = 1,
                height_adjust = true,
            }.vertical_string_list or {}))
            block_h[i] = head + nlines * body_lh
        else
            block_h[i] = head + tiny_lh + Theme.scale(2)
        end
        total_h = total_h + block_h[i] + section_gap
    end
    -- Creator Notes live at the top of the scrolling band (always visible,
    -- markdown rendered, no collapse). Laid out with the same width used at
    -- measure time; re-laid-out below once the gutter is known.
    local notes_text = tostring(card.creator_notes or "")
    local notes_items = notes_layout(notes_text, text_w)
    local notes_h = notes_height(notes_items)
    total_h = total_h + notes_h
    local max_scroll = math.max(0, total_h - avail)
    scroll = math.max(0, math.min(scroll or 0, max_scroll))
    view.app.state.scroll[view.app:scroll_key()] = scroll
    local scrollable = max_scroll > 0
    local gutter = scrollable and Theme.scrollbar_w() or 0
    content_w = w - pad * 2 - gutter
    text_w = content_w - Theme.scale(8)
    do
        local pre_h = notes_h
        notes_items = notes_layout(notes_text, text_w)
        notes_h = notes_height(notes_items)
        -- Gutter-narrowed re-layout may shift heights by a line or two
        -- (same pre-existing drift as section paragraphs); re-clamp scroll.
        total_h = total_h - pre_h + notes_h
        max_scroll = math.max(0, total_h - avail)
        scroll = math.max(0, math.min(scroll or 0, max_scroll))
        view.app.state.scroll[view.app:scroll_key()] = scroll
    end
    notes_items = notes_layout(notes_text, text_w)
    notes_h = notes_height(notes_items)

    -- Rich header, fixed above the scrolling sections: avatar + name /
    -- creator / tokens column, tag line below. Tap the avatar for fullscreen.
    if av_y <= y + h then
        P.box(bb, av_x, av_y, av_s, av_s, {
            border_color = Theme.soft, border_size = 1, radius = Theme.scale(8), background = Theme.panel,
        })
        local drawn = P.image(bb, profile.path, av_x, av_y, av_s, av_s, { cover = true })
        if drawn then view.dithered = true end -- photo bitmap: dithered refresh
        if not drawn then
            P.center_text_box(bb, Widgets.first_glyph(card.name or "?"):upper(),
                av_x, av_y, av_s, av_s, "title", { bold = true })
        end
        P.hit(view, av_x, av_y, av_s, av_s, function()
            view.app:show_character_image_fullscreen(profile.path)
        end, "cv_avatar")
        local ny = av_y
        P.text(bb, Widgets.fit_text(card.name or "?", col_w, "default", { bold = true }),
            col_x, ny, col_w, "default", { bold = true })
        ny = ny + label_lh + Theme.scale(2)
        if creator ~= "" then
            P.text(bb, Widgets.fit_text(creator, col_w, "tiny"), col_x, ny, col_w, "tiny",
                { color = Theme.muted })
            ny = ny + Theme.line_h("tiny") + Theme.scale(2)
        end
        if (profile.tokens or 0) > 0 then
            P.text(bb, "~" .. tostring(profile.tokens) .. " " .. _("tok"), col_x, ny, col_w,
                "tiny", { color = Theme.muted })
        end
        if tags_line ~= "" then
            P.text(bb, tags_line, x + pad, av_y + math.max(av_s, head_text_h) + Theme.scale(6),
                content_w, "tiny", { color = Theme.muted })
        end
    end

    -- Sections band (variable-height, scrolled). Creator Notes paint first
    -- (always visible, markdown), then the collapsible sections. Top-cut
    -- content clips through the scratch buffer exactly.
    local chev_s = Theme.scale(20)
    local cy = view_top - scroll
    local sec_x = x + pad
    if notes_h > 0 and text_w >= 8 and cy + notes_h > view_top and cy < view_top + avail then
        local scratch = cv_scratch(text_w, notes_h, bb)
        scratch:fill(Theme.bg)
        notes_paint(scratch, notes_items, 0, 0)
        local src_top = math.max(cy, view_top)
        local src_bot = math.min(cy + notes_h, view_top + avail)
        if src_bot > src_top then
            bb:blitFrom(scratch, sec_x, src_top, 0, src_top - cy, text_w, src_bot - src_top)
        end
        cy = cy + notes_h
    elseif notes_h > 0 then
        cy = cy + notes_h
    end
    for i, sec in ipairs(sections) do
        local is_open = open[sec.id] == true
        local head_h = label_lh + Theme.scale(4)
        if not is_open then
            head_h = head_h + tiny_lh + Theme.scale(2)
        end
        if cy + block_h[i] > view_top and cy < view_top + avail then
            local y_top = math.max(cy, view_top)
            local y_bot = math.min(cy + block_h[i], view_top + avail)
            -- Header hitbox first (wide): narrower hits below win their taps.
            local hy0 = math.max(cy, view_top)
            local hy1 = math.min(cy + head_h, view_top + avail)
            if hy1 > hy0 then
                P.hit(view, sec_x, hy0, content_w, hy1 - hy0, function()
                    open[sec.id] = not open[sec.id]
                    view:refresh()
                end, "cvsec:" .. tostring(sec.id))
            end
            local label_top = y_top
            P.text(bb, sec.label, sec_x, label_top, content_w - chev_s - Theme.scale(4),
                "small", { bold = true, color = Theme.muted })
            Icons.center(bb, is_open and "chev-down" or "chev-right",
                sec_x + content_w - chev_s, label_top, chev_s, label_lh, Theme.scale(8))
            if is_open then
                local para_h = block_h[i] - (label_lh + Theme.scale(4))
                local py = cy + label_lh + Theme.scale(4)
                if py + para_h <= view_top + avail and py >= view_top then
                    P.paragraph(bb, sec.text, x + pad, py, text_w, para_h, "default")
                else
                    local src_top = math.max(py, view_top)
                    local src_bot = math.min(py + para_h, view_top + avail)
                    if src_bot > src_top then
                        local scratch = cv_scratch(text_w, para_h, bb)
                        scratch:fill(Theme.bg)
                        local widget = TextBoxWidget:new{
                            text = sec.text,
                            face = Theme.face("default"),
                            fgcolor = Theme.ink,
                            width = text_w,
                            height = para_h,
                            height_adjust = true,
                            height_overflow_show_ellipsis = true,
                        }
                        widget:paintTo(scratch, 0, 0)
                        widget:free()
                        bb:blitFrom(scratch, x + pad, src_top, 0, src_top - py, text_w, src_bot - src_top)
                    end
                end
            else
                -- One-line preview, painted only when fully inside the band:
                -- a top-cut header keeps its label, never a stray line above.
                local py_prev = cy + label_lh + Theme.scale(4)
                if py_prev >= view_top then
                    local first = tostring(sec.text or ""):match("^([^\n]*)") or ""
                    local preview = Widgets.fit_text(first:gsub("%s+", " "), text_w, "tiny")
                    if preview ~= "" then
                        P.text(bb, preview, sec_x, py_prev,
                            text_w, "tiny", { color = Theme.muted })
                    end
                end
            end
        end
        cy = cy + block_h[i] + section_gap
    end

    Scroll.set_list_bounds(view, x, view_top, w, h - (view_top - y), Theme.line_h("default"))
    return max_scroll
end

-- === Alternate Greetings (sub-page of the card editor) ===
function Pages.character_greetings(view, bb, x, y, w, h, scroll)
    P.rect(bb, x, y, w, h, Theme.bg)
    local m = Theme.metrics()
    local pad = m.pad
    local gutter = Theme.scrollbar_w()
    local editing = view.app.state.editing_character
    if not editing or not editing.card then
        Widgets.empty_state(view, bb, {
            x = x, y = y, w = w, h = h,
            icon = "edit", text = _("Nothing to edit."),
        })
        Scroll.set_list_bounds(view, x, y, w, h, h)
        return 0
    end

    local bar_h = Widgets.page_bar(view, bb, {
        x = x, y = y, w = w,
        actions = {
            { label = _("New Greeting"), icon = "plus", kind = "primary", on_tap = function()
                view.app:add_character_greeting()
            end },
        },
    })

    -- Short helper: initial greeting of the card (first_mes) shown as a hint
    local first_mes = tostring(editing.card.first_mes or "")
    local hint_h = 0
    if first_mes ~= "" then
        local hint_w = w - pad * 2
        local lines = P.paragraph_line_count(_("Card first message: ") .. first_mes, hint_w, "tiny")
        hint_h = lines * Theme.line_h("tiny") + Theme.scale(8)
        P.paragraph(bb, _("Card first message: ") .. first_mes, x + pad, y + bar_h, hint_w,
            lines * Theme.line_h("tiny") + Theme.line_h("tiny"), "tiny", { color = Theme.muted })
    end

    local list_top = y + bar_h + hint_h + Theme.scale(4)
    local list_h = h - (list_top - y)
    local greetings = editing.card.alternate_greetings
    if type(greetings) ~= "table" then greetings = {} end

    if #greetings == 0 then
        Widgets.empty_state(view, bb, {
            x = x, y = list_top, w = w, h = math.max(list_h, Theme.scale(160)),
            icon = "comments",
            text = _("No alternate greetings yet. Add alternatives to the first message for new chats."),
            action = { label = _("New Greeting"), icon = "plus", on_tap = function()
                view.app:add_character_greeting()
            end },
        })
        Scroll.set_list_bounds(view, x, list_top, w, list_h, list_h)
        return 0
    end

    local tiny_lh = Theme.line_h("tiny")
    local small_lh = Theme.line_h("small")
    local row_h = math.max(Theme.metrics().touch_min, small_lh + tiny_lh + Theme.scale(14))
    local gap = Theme.scale(6)

    -- Wrap each greeting with its index so the draw callback can act on it
    local items = {}
    for i, g in ipairs(greetings) do
        table.insert(items, { text = g, index = i })
    end
    return Scroll.scrolled_list(view, bb, items, x, list_top, w, list_h, scroll, row_h, gap, function(item, cy, scrollable)
        local row_w = w - pad * 2 - (scrollable and gutter or 0)
        local row_x = x + pad
        local preview = Widgets.truncate((item.text or ""):gsub("\n", " "), 64)
        -- Row body (tap = edit) + visible trash button (delete)
        Widgets.row(view, bb, {
            x = row_x, y = cy, w = row_w - Theme.icon_btn() - Theme.scale(8), h = row_h,
            title = _("Greeting") .. " " .. item.index,
            subtitle = preview,
            chevron = true,
            on_tap = function() view.app:edit_character_greeting(item.index) end,
        })
        Widgets.icon_button(view, bb, {
            x = row_x + row_w - Theme.icon_btn(),
            y = cy + math.floor((row_h - Theme.icon_btn()) / 2),
            s = Theme.icon_btn(),
            icon = "trash",
            on_tap = function() view.app:delete_character_greeting(item.index) end,
        })
    end)
end

-- === Prompt Manager (preset prompts/prompt_order) ===
function Pages.prompt_manager(view, bb, x, y, w, h, scroll)
    P.rect(bb, x, y, w, h, Theme.bg)
    local m = Theme.metrics()
    local pad = m.pad
    local gutter = Theme.scrollbar_w()
    local preset = view.app.state.editing_preset
    local order_list = view.app:prompt_order_items()
    if not preset or not order_list then
        Widgets.empty_state(view, bb, { x = x, y = y, w = w, h = h, icon = "sliders", text = _("No prompts in this preset.") })
        Scroll.set_list_bounds(view, x, y, w, h, h)
        return 0
    end

    local bar_h = Widgets.page_bar(view, bb, {
        x = x, y = y, w = w,
        actions = {
            { label = _("New Prompt"), icon = "plus", on_tap = function()
                view.app:add_prompt_item()
            end },
            { label = _("Done"), icon = "check", kind = "primary", on_tap = function()
                view.app:go_back()
            end },
        },
    })

    local list_top = y + bar_h + Theme.scale(2)
    local small_lh = Theme.line_h("small")
    local tiny_lh = Theme.line_h("tiny")
    local row_h = math.max(m.touch_min, small_lh + tiny_lh + Theme.scale(14))
    local gap = m.card_gap
    local list_h = h - (list_top - y)

    return Scroll.scrolled_list(view, bb, order_list, x, list_top, w, list_h, scroll, row_h, gap, function(item, cy, scrollable)
        local row_w = w - pad * 2 - (scrollable and gutter or 0)
        local row_x = x + pad
        local is_marker = item.prompt and item.prompt.marker
        local subtitle
        if is_marker then
            subtitle = _("marker (dynamic content)")
        elseif item.prompt and item.prompt.content then
            subtitle = Widgets.truncate(item.prompt.content:gsub("\n", " "), 48)
        else
            subtitle = _("(empty)")
        end
        local icon = is_marker and "magic" or "comments"

        -- Row card + text + reorder buttons
        local btn_s = Theme.scale(30)
        local btn_gap = Theme.scale(2)
        local down_x = row_x + row_w - pad - btn_s
        local up_x = down_x - btn_s - btn_gap
        local toggle_w = Theme.scale(40)
        local toggle_x = up_x - toggle_w - Theme.scale(6)
        local body_right = toggle_x - Theme.scale(6)

        P.box(bb, row_x, cy, row_w, row_h, {
            border = true, border_size = 1, border_color = Theme.soft,
            background = Theme.panel, radius = Theme.scale(6),
        })

        local icon_size = Theme.scale(12)
        local isz = Icons.text_size(icon, icon_size)
        local tx = row_x + Theme.scale(10)
        Icons.draw(bb, icon, tx, cy + math.floor((row_h - isz.h) / 2), icon_size, { color = Theme.muted })
        tx = tx + isz.w + Theme.scale(8)

        local text_w = body_right - tx
        local block_h = small_lh + Theme.scale(1) + tiny_lh
        local by = cy + math.floor((row_h - block_h) / 2)
        local title_color = item.enabled and Theme.ink or Theme.muted
        P.text(bb, Widgets.sanitize(item.name or "?"), tx, by, text_w, "small", { bold = true, color = title_color })
        P.text(bb, subtitle, tx, by + small_lh + Theme.scale(1), text_w, "tiny", { color = Theme.muted })

        -- Row-wide edit hit FIRST (non-marker prompts); the narrow controls
        -- below register after and win their strips (reverse-order checking).
        -- NOTE: a kebab hit used to live here (rename/remove), but it had no
        -- painted affordance and overlapped the Up button by 22px (Up won, so
        -- only a ~2px sliver was live). Removed as dead; rename/remove belong
        -- on the edit screen if needed.
        if not is_marker then
            P.hit(view, row_x, cy, row_w, row_h, function()
                view.app:edit_prompt_item(item.index)
            end, "pm_edit_" .. item.index)
        end

        -- Toggle (enable/disable in the order)
        P.zen_toggle(bb, toggle_x, cy + math.floor((row_h - Theme.scale(22)) / 2), toggle_w, Theme.scale(22), item.enabled)
        P.hit(view, toggle_x, cy, toggle_w, row_h, function()
            view.app:toggle_prompt_item(item.index)
        end, "pm_toggle_" .. item.index)

        -- Up / Down
        local up_isz = Icons.text_size("chev-up", Theme.scale(11))
        Icons.draw(bb, "chev-up", up_x + math.floor((btn_s - up_isz.w) / 2), cy + math.floor((row_h - up_isz.h) / 2), Theme.scale(11), { color = Theme.ink })
        P.hit(view, up_x, cy, btn_s, row_h, function()
            view.app:move_prompt_item(item.index, -1)
        end, "pm_up_" .. item.index)
        local down_isz = Icons.text_size("chev-down", Theme.scale(11))
        Icons.draw(bb, "chev-down", down_x + math.floor((btn_s - down_isz.w) / 2), cy + math.floor((row_h - down_isz.h) / 2), Theme.scale(11), { color = Theme.ink })
        P.hit(view, down_x, cy, btn_s, row_h, function()
            view.app:move_prompt_item(item.index, 1)
        end, "pm_down_" .. item.index)
    end)
end

-- === Lorebooks (World Info) ===
-- lorebooks: world list; lorebook_editor: entries of one world;
-- lorebook_entry: single entry fields.

function Pages.lorebooks(view, bb, x, y, w, h, scroll)
    P.rect(bb, x, y, w, h, Theme.bg)
    local m = Theme.metrics()
    local pad = m.pad
    local gutter = Theme.scrollbar_w()

    -- Import/New Lorebook pills moved to the header toolbar (see ui/header.lua).
    local list_top = y + Theme.scale(6)
    local Storage = require("kt_storage")
    local WI = require("kt_world_info")
    local worlds = Storage.list_worlds() or {}

    -- Entry counts, memoized by mtime: parsing every world on every repaint
    -- (per row, inside the draw callback) dominated this page's frame cost.
    local lore_meta_cache = Pages._lore_meta_cache or {}
    Pages._lore_meta_cache = lore_meta_cache
    local function world_entry_count(name)
        local path = Storage.worlds_dir() .. "/" .. tostring(name) .. ".json"
        local ok_mt, mt = pcall(require("libs/libkoreader-lfs").attributes, path, "modification")
        local ent = lore_meta_cache[name]
        if ent and ent.mtime == mt then
            return ent.count
        end
        local world = Storage.load_world(name)
        local entries = world and WI.parse_world(world) or {}
        local count = #entries
        if ok_mt then
            lore_meta_cache[name] = { mtime = mt, count = count }
        end
        return count
    end

    -- Card-embedded book of the current character (import-on-activate)
    local character = nil
    if view.app._resolve_character_data then
        character = view.app:_resolve_character_data()
    end
    local card_book = type(character) == "table" and character.character_book
        and (character.name or "card") or nil

    if #worlds == 0 and not card_book then
        Widgets.empty_state(view, bb, {
            x = x, y = list_top, w = w, h = h - (list_top - y),
            icon = "book",
            text = _("No lorebooks yet. Lorebooks inject context when keywords match the conversation."),
            action = { label = _("New Lorebook"), icon = "plus", on_tap = function()
                view.app:new_lorebook()
            end },
        })
        Scroll.set_list_bounds(view, x, y, w, h, h)
        return 0
    end

    local active_name
    do
        local path = view.app.state.current_chat_path
        if path then
            -- Header-only read (mtime-cached): loading the whole chat here
            -- re-decoded every message on every repaint.
            local header = Storage.chat_header(path)
            local cfg = header and header.chat_metadata and header.chat_metadata.world_info
            active_name = type(cfg) == "table" and cfg.selected or nil
        end
    end

    local items = {}
    for _, name in ipairs(worlds) do
        table.insert(items, { kind = "world", name = name })
    end
    if card_book then
        table.insert(items, { kind = "card", name = card_book })
    end

    local default_lh = Theme.line_h("default")
    local tiny_lh = Theme.line_h("tiny")
    local row_h = fit_row_h(h - (list_top - y),
        math.max(m.touch_min, default_lh + tiny_lh + Theme.scale(14)))
    local gap = m.card_gap

    return Scroll.scrolled_list(view, bb, items, x, list_top, w, h - (list_top - y), scroll, row_h, gap, function(item, cy, scrollable)
        local row_w = w - pad * 2 - (scrollable and gutter or 0)
        local subtitle
        if item.kind == "card" then
            subtitle = _("From this character card")
        else
            local n = world_entry_count(item.name)
            subtitle = n == 1 and _("1 entry") or tostring(n) .. " " .. _("entries")
        end
        Widgets.row(view, bb, {
            x = x + pad, y = cy, w = row_w, h = row_h,
            icon = "book",
            title = (item.kind == "card" and "→ " or "") .. item.name,
            subtitle = subtitle,
            check = (active_name == item.name),
            kebab = true,
            on_kebab = function() view.app:show_lorebook_actions(item) end,
            on_tap = function() view.app:show_lorebook_actions(item) end,
        })
    end)
end

-- Entries list of the world being edited
function Pages.lorebook_editor(view, bb, x, y, w, h, scroll)
    P.rect(bb, x, y, w, h, Theme.bg)
    local m = Theme.metrics()
    local pad = m.pad
    local gutter = Theme.scrollbar_w()
    local editing = view.app.state.editing_world
    if not editing then
        Widgets.empty_state(view, bb, { x = x, y = y, w = w, h = h, icon = "book", text = _("Nothing to edit.") })
        Scroll.set_list_bounds(view, x, y, w, h, h)
        return 0
    end

    local bar_h = Widgets.page_bar(view, bb, {
        x = x, y = y, w = w,
        actions = {
            { label = _("Rename"), icon = "edit", kind = "secondary", on_tap = function()
                view.app:rename_lorebook()
            end },
            { label = _("Save"), icon = "save", kind = "primary", on_tap = function()
                view.app:save_lorebook()
            end },
        },
    })

    local list_top = y + bar_h + Theme.scale(2)
    local entries = editing.entries or {}
    if #entries == 0 then
        Widgets.empty_state(view, bb, {
            x = x, y = list_top, w = w, h = h - (list_top - y),
            icon = "book",
            text = _("No entries yet. Entries activate when their keywords match the conversation."),
            action = { label = _("New Entry"), icon = "plus", on_tap = function()
                view.app:new_world_entry()
            end },
        })
        Scroll.set_list_bounds(view, x, list_top, w, h - (list_top - y), h)
        return 0
    end

    local small_lh = Theme.line_h("small")
    local tiny_lh = Theme.line_h("tiny")
    local row_h = math.max(m.touch_min, small_lh + tiny_lh + Theme.scale(14))
    local gap = m.card_gap

    return Scroll.scrolled_list(view, bb, entries, x, list_top, w, h - (list_top - y), scroll, row_h, gap, function(entry, cy, scrollable)
        local row_w = w - pad * 2 - (scrollable and gutter or 0)
        local title = entry.comment and entry.comment ~= "" and entry.comment
            or (entry.key and entry.key[1]) or _("Entry")
        local bits = {}
        for _, k in ipairs(entry.key or {}) do
            table.insert(bits, k)
        end
        local subtitle = #bits > 0 and table.concat(bits, ", ") or _("(no keys)")
        if entry.constant then
            subtitle = subtitle .. " · " .. _("constant")
        end
        if entry.disable then
            subtitle = subtitle .. " · " .. _("disabled")
        end
        Widgets.row(view, bb, {
            x = x + pad, y = cy, w = row_w, h = row_h,
            icon = entry.disable and "ban" or "file",
            title = Widgets.truncate(title, 60),
            subtitle = Widgets.truncate(subtitle, 70),
            enabled = not entry.disable,
            chevron = true,
            on_tap = function() view.app:edit_world_entry(entry) end,
        })
    end)
end

-- Single entry editor
function Pages.lorebook_entry(view, bb, x, y, w, h, scroll)
    P.rect(bb, x, y, w, h, Theme.bg)
    local m = Theme.metrics()
    local pad = m.pad
    local entry = view.app.state.editing_entry
    if not entry then
        Widgets.empty_state(view, bb, { x = x, y = y, w = w, h = h, icon = "file", text = _("Nothing to edit.") })
        Scroll.set_list_bounds(view, x, y, w, h, h)
        return 0
    end

    local bar_h = Widgets.page_bar(view, bb, {
        x = x, y = y, w = w,
        actions = {
            { label = _("Save"), icon = "save", kind = "primary", on_tap = function()
                view.app:save_world_entry()
            end },
        },
    })

    local WI = require("kt_world_info")
    local logic_labels = { [_("AND any secondary")] = 0, [_("NOT all secondary")] = 1,
        [_("NOT any secondary")] = 2, [_("AND all secondary")] = 3 }
    local logic_label = _("AND any secondary")
    for label, v in pairs(logic_labels) do
        if v == (tonumber(entry.selectiveLogic) or 0) then logic_label = label end
    end
    local position_labels = { [_("Before character")] = 0, [_("After character")] = 1,
        [_("@ depth")] = 4 }
    local position_label = _("Before character")
    for label, v in pairs(position_labels) do
        if v == (tonumber(entry.position) or 0) then position_label = label end
    end
    local role_labels = { [_("system")] = 0, [_("user")] = 1, [_("assistant")] = 2 }
    local role_label = _("system")
    for label, v in pairs(role_labels) do
        if v == (tonumber(entry.role) or 0) then role_label = label end
    end

    local function keys_str(list)
        return type(list) == "table" and table.concat(list, ", ") or ""
    end

    local rows = {
        { title = _("Comment"), preview = entry.comment, on_tap = function() view.app:edit_world_entry_field("comment") end },
        { title = _("Keys (comma separated)"), preview = keys_str(entry.key), on_tap = function() view.app:edit_world_entry_field("key") end },
        { title = _("Secondary keys"), preview = keys_str(entry.keysecondary), on_tap = function() view.app:edit_world_entry_field("keysecondary") end },
        { title = _("Secondary logic"), preview = logic_label, on_tap = function() view.app:choose_world_entry_enum("selectiveLogic", logic_labels) end },
        { title = _("Content"), preview = entry.content, on_tap = function() view.app:edit_world_entry_field("content") end },
        { title = _("Insertion order"), preview = tostring(entry.order), on_tap = function() view.app:edit_world_entry_field("order", true) end },
        { title = _("Position"), preview = position_label, on_tap = function() view.app:choose_world_entry_enum("position", position_labels) end },
        { title = _("Depth"), preview = tostring(entry.depth), on_tap = function() view.app:edit_world_entry_field("depth", true) end },
        { title = _("Role @ depth"), preview = role_label, on_tap = function() view.app:choose_world_entry_enum("role", role_labels) end },
        { title = _("Constant (always on)"), toggle = true, value_fn = function() return entry.constant == true end,
          on_toggle = function() entry.constant = not entry.constant; view:refresh() end },
        { title = _("Probability (%)"), preview = tostring(entry.probability), on_tap = function() view.app:edit_world_entry_field("probability", true) end },
        { title = _("Case sensitive"), toggle = true, value_fn = function() return entry.caseSensitive == true end,
          on_toggle = function() entry.caseSensitive = not entry.caseSensitive; view:refresh() end },
        { title = _("Match whole words"), toggle = true, value_fn = function() return entry.matchWholeWords == true end,
          on_toggle = function() entry.matchWholeWords = not entry.matchWholeWords; view:refresh() end },
        { title = _("Prevent recursion"), toggle = true, value_fn = function() return entry.preventRecursion == true end,
          on_toggle = function() entry.preventRecursion = not entry.preventRecursion; view:refresh() end },
        { title = _("Exclude from recursion"), toggle = true, value_fn = function() return entry.excludeRecursion == true end,
          on_toggle = function() entry.excludeRecursion = not entry.excludeRecursion; view:refresh() end },
        { title = _("Delay until recursion"), toggle = true, value_fn = function() return entry.delayUntilRecursion == true end,
          on_toggle = function() entry.delayUntilRecursion = not entry.delayUntilRecursion; view:refresh() end },
        { title = _("Sticky (messages)"), preview = tostring(entry.sticky or 0), on_tap = function() view.app:edit_world_entry_field("sticky", true) end },
        { title = _("Cooldown (messages)"), preview = tostring(entry.cooldown or 0), on_tap = function() view.app:edit_world_entry_field("cooldown", true) end },
        { title = _("Delay (messages)"), preview = tostring(entry.delay or 0), on_tap = function() view.app:edit_world_entry_field("delay", true) end },
        { title = _("Disabled"), toggle = true, value_fn = function() return entry.disable == true end,
          on_toggle = function() entry.disable = not entry.disable; view:refresh() end },
    }

    local small_lh = Theme.line_h("small")
    local tiny_lh = Theme.line_h("tiny")
    local row_h = math.max(m.touch_min, small_lh + tiny_lh + Theme.scale(14))
    local gap = m.card_gap
    local gutter = Theme.scrollbar_w()
    local list_top = y + bar_h + Theme.scale(2)
    local list_h = h - (list_top - y)

    return Scroll.scrolled_list(view, bb, rows, x, list_top, w, list_h, scroll, row_h, gap, function(row, cy, scrollable)
        local row_w = w - pad * 2 - (scrollable and gutter or 0)
        local preview = Widgets.truncate((row.preview or ""):gsub("\n", " "), 48)
        if preview == "" then preview = _("(empty)") end
        Widgets.row(view, bb, {
            x = x + pad, y = cy, w = row_w, h = row_h,
            title = row.title,
            subtitle = row.toggle and "" or preview,
            toggle = row.toggle,
            toggle_value = row.toggle and row.value_fn() or nil,
            on_toggle = row.on_toggle,
            chevron = not row.toggle,
            on_tap = row.on_tap,
        })
    end)
end

-- === Chats ===
function Pages.chats(view, bb, x, y, w, h, scroll)
    P.rect(bb, x, y, w, h, Theme.bg)
    local m = Theme.metrics()
    local pad = m.pad
    local gutter = Theme.scrollbar_w()

    -- Search/Sort live in the header toolbar now (see ui/header.lua).
    local chats = view.app:chats_visible()
    local query = (view.app.state.chats_query or "")

    local list_top = y + Theme.scale(6)
    if #chats == 0 then
        Widgets.empty_state(view, bb, {
            x = x, y = list_top, w = w, h = h - (list_top - y),
            icon = "comments",
            text = query ~= "" and _("No chats match your search.")
                or _("No chats yet. Open a character card on Home and start a chat."),
        })
        Scroll.set_list_bounds(view, x, y, w, h, h)
        return 0
    end

    local items = {}
    local Storage = require("kt_storage")
    for _, chat in ipairs(chats) do
        -- Normalize to "" (never nil): list_item picks the legacy 2-line
        -- layout by key presence, so every chat row gets the same layout
        -- even with no character name and no preview yet.
        table.insert(items, {
            name = chat.text or chat.name or "Chat",
            path = chat.character_path, -- thumbnail image
            subtext = chat.character_name or "",
            meta = Storage.chat_preview(chat.path) or "",
            callback = chat.callback,
            chat_ref = chat,
        })
    end

    local gap = Theme.scale(6)
    local row_h = fit_row_h(h - (list_top - y),
        math.max(Theme.scale(58), Theme.line_h("small") + Theme.line_h("tiny") + Theme.scale(8)), gap)
    return Scroll.scrolled_list(view, bb, items, x, list_top, w, h - (list_top - y), scroll, row_h, gap, function(item, cy, scrollable)
        local row_gutter = scrollable and gutter or 0
        Cards.list_item(view, bb, item, x + pad, cy, w - pad * 2 - row_gutter, row_h, {
            { icon = "ellipsis-v", callback = function()
                    view.app:show_chat_list_actions(item.chat_ref)
                end,
            },
        })
    end)
end

-- === Connections ===
function Pages.connections(view, bb, x, y, w, h, scroll)
    P.rect(bb, x, y, w, h, Theme.bg)
    local m = Theme.metrics()
    local pad = m.pad
    local gutter = Theme.scrollbar_w()

    -- New Connection pill moved to the header toolbar (see ui/header.lua).
    local list_top = y + Theme.scale(6)
    local Storage = require("kt_storage")
    local connections = Storage.list_connections()

    if #connections == 0 then
        Widgets.empty_state(view, bb, {
            x = x, y = list_top, w = w, h = h - (list_top - y),
            icon = "plug",
            text = _("No API connections yet. Add one to start chatting!"),
            action = { label = _("New Connection"), icon = "plus", on_tap = function() view.app:edit_connection(nil) end },
        })
        Scroll.set_list_bounds(view, x, y, w, h, h)
        return 0
    end

    local default_lh = Theme.line_h("default")
    local tiny_lh = Theme.line_h("tiny")
    local gap = Theme.scale(6)
    local row_h = fit_row_h(h - (list_top - y),
        math.max(Theme.metrics().touch_min, default_lh + tiny_lh + Theme.scale(14)), gap)

    -- The test runs in the BACKGROUND (curl_bg): tapping the bolt must never
    -- freeze the plugin while the provider answers. One test at a time -
    -- the guard lives on the app state so it survives repaints.
    local function test_connection(conn)
        local Client = require("kt_client")
        local app = view.app
        if app.state.testing_conn_id ~= nil then
            UIManager:show(InfoMessage:new{ text = _("Testing connection..."), timeout = 2 })
            return
        end
        app.state.testing_conn_id = conn.id
        UIManager:show(InfoMessage:new{ text = _("Testing connection...") })
        view:refresh(true)
        local client = Client:new()
        client:test_connection_bg(conn, function(ok, result)
            if app.state.testing_conn_id == conn.id then
                app.state.testing_conn_id = nil
            end
            if not app._opened or not app.view then return end
            view:refresh(true)
            if ok then
                UIManager:show(InfoMessage:new{ text = _("Connection working!"), timeout = 2 })
            else
                UIManager:show(InfoMessage:new{
                    text = app:report_api_error{
                        prefix = _("Failed: "),
                        connection = conn,
                        model = conn.model_id,
                        backend = "curl_bg(test)",
                        message = tostring(result),
                    },
                    timeout = 4,
                })
            end
        end)
    end

    -- Connection rows are ordered by the file itself: Duplicate inserts the
    -- copy right after the source and Move Up/Down swap neighbours in the same
    -- saved list (the pickers read it in order, so the order IS the feature).
    local function connection_index(conn)
        for i, c in ipairs(Storage.list_connections()) do
            if c.id == conn.id then return i end
        end
    end

    local function deep_copy(value)
        if type(value) ~= "table" then return value end
        local out = {}
        for k, v in pairs(value) do out[k] = deep_copy(v) end
        return out
    end

    local function move_connection(conn, delta)
        local list = Storage.list_connections()
        local index = connection_index(conn)
        if not index then return end
        local target = index + delta
        if target < 1 or target > #list then return end
        table.remove(list, index)
        table.insert(list, target, conn)
        Storage.save_connections(list)
        view:refresh(true)
    end

    local function conn_actions(conn)
        local index = connection_index(conn) or 1
        local count = #Storage.list_connections()
        Sheets.show(view.app, {
            title = conn.name or _("Connection"),
            actions = {
                { label = _("Edit"), icon = "edit", on_tap = function() view.app:edit_connection(conn) end },
                { label = _("Duplicate"), icon = "copy", on_tap = function()
                    local i = connection_index(conn)
                    if not i then return end
                    local list = Storage.list_connections()
                    local dup = deep_copy(conn)
                    dup.id = Util.uuid()
                    dup.name = (conn.name or _("Connection")) .. " " .. _("(copy)")
                    table.insert(list, i + 1, dup)
                    Storage.save_connections(list)
                    view:refresh(true)
                end },
                { label = _("Move Up"), icon = "chev-up", enabled = index > 1, on_tap = function()
                    move_connection(conn, -1)
                end },
                { label = _("Move Down"), icon = "chev-down", enabled = index < count, on_tap = function()
                    move_connection(conn, 1)
                end },
                { label = _("Test"), icon = "bolt", on_tap = function() test_connection(conn) end },
                { label = _("Delete"), icon = "trash", danger = true, on_tap = function()
                    Sheets.confirm(view.app, {
                        title = _("Delete connection"),
                        text = _("Delete ") .. (conn.name or "?") .. "?",
                        ok_label = _("Delete"), danger = true,
                        on_ok = function()
                            local new_list = {}
                            for _, c in ipairs(Storage.list_connections()) do
                                if c.id ~= conn.id then table.insert(new_list, c) end
                            end
                            Storage.save_connections(new_list)
                            view:refresh(true)
                        end,
                    })
                end },
            },
        })
    end

    local function draw_item(conn, cy, scrollable)
        local row_w = w - pad * 2 - (scrollable and gutter or 0)
        local row_x = x + pad

        -- Two visible icon buttons on the right (test + menu)
        local btn_s = Theme.icon_btn() - Theme.scale(4)
        local menu_x = row_x + row_w - pad - btn_s
        local test_x = menu_x - btn_s - Theme.scale(6)
        local body_right = test_x - Theme.scale(8)

        -- Row card
        P.box(bb, row_x, cy, row_w, row_h, {
            border = true, border_size = 1, border_color = Theme.soft,
            background = Theme.panel, radius = Theme.scale(6),
        })

        -- Plug icon
        local icon_size = Theme.scale(14)
        local isz = Icons.text_size("plug", icon_size)
        local tx = row_x + Theme.scale(12)
        Icons.draw(bb, "plug", tx, cy + math.floor((row_h - isz.h) / 2), icon_size, { color = Theme.muted })
        tx = tx + isz.w + Theme.scale(10)

        local text_w = body_right - tx
        local block_h = default_lh + Theme.scale(2) + tiny_lh
        local by = cy + math.floor((row_h - block_h) / 2)
        P.text(bb, Widgets.sanitize(conn.name or "?"), tx, by, text_w, "default", { bold = true })
        P.text(bb, conn.model_id or "?", tx, by + default_lh + Theme.scale(2), text_w, "tiny", { color = Theme.muted })

        -- Row hit FIRST; the two icon buttons below register after and win
        -- their squares (hitboxes are checked in reverse order).
        P.hit(view, row_x, cy, row_w, row_h, function() conn_actions(conn) end, "conn:" .. tostring(conn.id))
        -- While this connection is being tested the bolt is disabled (no hit)
        -- and dimmed: the request is in flight in the background.
        local testing = view.app.state.testing_conn_id == conn.id
        Widgets.icon_button(view, bb, {
            x = test_x, y = cy + math.floor((row_h - btn_s) / 2), s = btn_s,
            icon = "bolt", enabled = not testing,
            on_tap = function() test_connection(conn) end,
        })
        Widgets.icon_button(view, bb, {
            x = menu_x, y = cy + math.floor((row_h - btn_s) / 2), s = btn_s,
            icon = "ellipsis-v", on_tap = function() conn_actions(conn) end,
        })
    end

    local list_h = h - (list_top - y)
    return Scroll.scrolled_list(view, bb, connections, x, list_top, w, list_h, scroll, row_h, gap, draw_item)
end

-- Connection editor (canvas page, mirrors preset_editor): field rows + a
-- "Search Model" row that hits the endpoint's GET /models (SillyTavern parity:
-- dropdown when available, manual ID otherwise).
function Pages.connection_editor(view, bb, x, y, w, h, scroll)
    local draft = view.app.state.editing_connection
    if not draft then
        P.rect(bb, x, y, w, h, Theme.bg)
        Widgets.empty_state(view, bb, {
            x = x, y = y, w = w, h = h,
            icon = "plug", text = _("Nothing to edit."),
        })
        Scroll.set_list_bounds(view, x, y, w, h, h)
        return 0
    end

    local rows = {}
    -- Provider quick-add: one tap fills the URL (SillyTavern source list).
    -- The preview names the matched preset (or the custom URL), so the row
    -- never reads "(empty)" with a provider configured.
    do
        local Client = require("kt_client")
        local pname = Client.provider_name(draft.base_url)
        table.insert(rows, {
            title = _("Provider"),
            preview = pname or draft.base_url or "",
            on_tap = function() view.app:pick_provider() end,
        })
    end
    -- Model search: the endpoint list is the fast path on e-ink; the
    -- manual ID row below stays available for endpoints without /models.
    table.insert(rows, {
        title = _("Search Model"),
        preview = (draft.model_id and draft.model_id ~= "") and draft.model_id or "",
        on_tap = function() view.app:search_connection_model() end,
    })
    local fields = view.app.CONNECTION_FIELDS
    if not fields then
        -- The App class owns the field list; fall back for callers without it
        -- (headless harness fake apps).
        local ok_app, App = pcall(require, "kt_app")
        fields = (ok_app and App.CONNECTION_FIELDS) or {}
    end
    for _i, field in ipairs(fields) do
        local v = draft[field.key]
        local preview
        if field.boolean then
            preview = v == true and _("True") or (v == false and _("False") or _("Default"))
        elseif v == nil or v == "" then
            preview = ""
        elseif field.key == "api_key" then
            -- Mask the key in the row preview (still editable in the dialog).
            preview = "***" .. tostring(v):sub(-4)
        else
            preview = tostring(v)
        end
        table.insert(rows, {
            title = _(field.title),
            preview = preview,
            on_tap = function() view.app:edit_connection_field(field.key) end,
        })
    end
    return draw_editor_page(view, bb, x, y, w, h, scroll, {
        title = _("Edit Connection"),
        rows = rows,
        on_save = function() view.app:save_connection_edit() end,
    })
end

-- Model picker (full page): header count + filter value, rows for every
-- model matching the live query, current selection check-marked. Rows come
-- from state.model_picker (filled by Client:list_models via the editor).
function Pages.model_picker(view, bb, x, y, w, h, scroll)
    local app = view.app
    local st = app.state.model_picker
    if not st then
        P.rect(bb, x, y, w, h, Theme.bg)
        Widgets.empty_state(view, bb, {
            x = x, y = y, w = w, h = h,
            icon = "search", text = _("No model list. Use Search Model."),
        })
        Scroll.set_list_bounds(view, x, y, w, h, h)
        return 0
    end

    local q = (st.query or ""):lower()
    local rows = {}
    for _, m in ipairs(st.models or {}) do
        if q == "" or m:lower():find(q, 1, true) then
            table.insert(rows, {
                label = m,
                checked = st.selected == m,
            })
        end
    end

    local m = Theme.metrics()
    local pad = m.pad
    P.rect(bb, x, y, w, h, Theme.bg)
    local row_h = math.max(Theme.metrics().touch_min, Theme.line_h("default") + Theme.scale(14))
    local gap = Theme.scale(6)

    local bar_h = Widgets.page_bar(view, bb, {
        x = x, y = y, w = w,
        title = _("Select Model"),
        actions = {
            { label = (st.query and st.query ~= "") and ("\"" .. st.query .. "\"") or _("Filter"),
              icon = "search", on_tap = function() app:show_model_search() end },
        },
    })
    local list_top = y + bar_h + Theme.scale(2)

    local count_line = tostring(#rows) .. " / " .. tostring(#(st.models or {}))
    P.text(bb, count_line, x + pad, list_top + Theme.scale(2), w - pad * 2, "tiny", { color = Theme.muted })
    list_top = list_top + Theme.line_h("tiny") + Theme.scale(6)

    if #rows == 0 then
        Widgets.empty_state(view, bb, {
            x = x, y = list_top, w = w, h = math.max(h - (list_top - y), Theme.scale(120)),
            icon = "search", text = _("No models match."),
        })
        Scroll.set_list_bounds(view, x, y, w, h, h)
        return 0
    end

    local list_h = h - (list_top - y)
    local function draw_item(row, cy, scrollable)
        local row_w = w - pad * 2 - (scrollable and Theme.scrollbar_w() or 0)
        Widgets.row(view, bb, {
            x = x + pad, y = cy, w = row_w, h = row_h,
            title = row.label,
            check = row.checked,
            on_tap = function() app:pick_model(row.label) end,
        })
    end
    return Scroll.scrolled_list(view, bb, rows, x, list_top, w, list_h, scroll, row_h, gap, draw_item)
end

-- === Past Chats (ST "Manage chat files") ===
-- Per-character chat list for swapping chats: current chat excluded, each row
-- shows name + date + message count/preview; actions per row.
function Pages.chat_history(view, bb, x, y, w, h, scroll)
    P.rect(bb, x, y, w, h, Theme.bg)
    local m = Theme.metrics()
    local pad = m.pad
    local gutter = Theme.scrollbar_w()

    local chats = view.app.state.past_chats or {}
    local list_top = y + Theme.scale(6)

    if #chats == 0 then
        Widgets.empty_state(view, bb, {
            x = x, y = list_top, w = w, h = h - (list_top - y),
            icon = "clock",
            text = _("No other chats for this character. Use Chat Options → Start new chat to begin one."),
        })
        Scroll.set_list_bounds(view, x, y, w, h, h)
        return 0
    end

    local small_lh = Theme.line_h("small")
    local tiny_lh = Theme.line_h("tiny")
    local row_h = fit_row_h(h - (list_top - y),
        math.max(m.touch_min, small_lh + tiny_lh + Theme.scale(14)))
    local gap = m.card_gap

    local function fmt_date(ts)
        if not ts or ts <= 0 then return "" end
        return os.date("%d/%m %H:%M", ts)
    end

    return Scroll.scrolled_list(view, bb, chats, x, list_top, w, h - (list_top - y), scroll, row_h, gap,
        function(chat, cy, scrollable)
            local row_w = w - pad * 2 - (scrollable and gutter or 0)
            Widgets.row(view, bb, {
                x = x + pad, y = cy, w = row_w, h = row_h,
                icon = "chat",
                title = Widgets.sanitize(chat.name or "Chat"),
                subtitle = fmt_date(chat.modified)
                    .. ((chat.preview and chat.preview ~= "") and (" · " .. Widgets.truncate(chat.preview, 60)) or ""),
                chevron = true,
                on_tap = function() view.app:open_past_chat(chat) end,
                kebab = true,
                on_kebab = function()
                    Sheets.show(view.app, {
                        title = chat.name or _("Chat"),
                        actions = {
                            { label = _("Open"), icon = "forward", on_tap = function()
                                view.app:open_past_chat(chat)
                            end },
                            { label = _("Rename"), icon = "edit", on_tap = function()
                                view.app:rename_chat(chat.path, function() view.app:show_past_chats() end)
                            end },
                            { label = _("Export Chat"), icon = "upload", on_tap = function()
                                view.app:export_chat(chat.path)
                            end },
                            { label = _("Export TXT"), icon = "file", on_tap = function()
                                view.app:export_chat_txt(chat.path)
                            end },
                            { label = _("Delete"), icon = "trash", danger = true, on_tap = function()
                                view.app:delete_past_chat(chat)
                            end },
                        },
                    })
                end,
            })
        end)
end

-- === Chat ===
function Pages.chat(view, bb, x, y, w, h, scroll)
    -- Chat surface tint (ST SmartThemeChatTintColor analog): paper/gray/
    -- none - set in Appearance.
    P.rect(bb, x, y, w, h, Theme.chat_bg)
    local state = view.app.state
    local messages = state.messages or {}
    local char_name = state.current_character or "?"
    local is_generating = state.is_generating

    -- Deck bands (round 4, item 1): the composer is an absolute px band
    -- pinned at the bottom; the message list takes the rest (grow). Same
    -- contract as the settings pilot - the page declares, the deck lays.
    local Deck = require("ktui/deck")
    -- Footer (KOReader readerfooter parity): a thin info band between the
    -- messages and the composer - clock, battery, message count and the
    -- active model, muted tiny. Off by default.
    -- Theme wins, plain settings seed (same model as show_avatars).
    local theme_foot = view.app.state.chat_theme_applied
    local footer_on = (theme_foot and theme_foot.chat_footer == true)
        or (view.app.state.settings.chat_footer == true)
    local footer_h = footer_on and Theme.scale(16) or 0
    local deck_rows = {
        Deck.card("messages", { grow = true }),
    }
    if footer_on then
        deck_rows[#deck_rows + 1] = Deck.px("footer", footer_h)
    end
    deck_rows[#deck_rows + 1] = Deck.px("composer", Theme.scale(54))
    local rects = Deck.layout(view, deck_rows, { x = x, y = y, w = w, h = h })
    local action_bar_h = rects.composer.h
    local content_h = rects.messages.h
    local action_y = rects.composer.y
    local pad = Theme.scale(10)
    -- Chat theme chrome: the composer follows the applied theme (the chat
    -- page is one coherent room); no theme = app palette as before.
    local chrome = Theme.chat_chrome
    local bar_bg = (chrome and chrome.bg) or Theme.panel
    local bar_ink = (chrome and chrome.ink) or Theme.ink
    local bar_muted = (chrome and chrome.muted) or Theme.muted
    -- Footer band paint (after the messages, before the composer wins the
    -- z-order anyway by painting later).
    if footer_on and rects.footer then
        local fy = rects.footer.y
        P.rect(bb, x, fy, w, footer_h, bar_bg)
        P.rect(bb, x, fy, w, Theme.scale(1), bar_muted)
        local items = {}
        local okb, cap = pcall(function()
            local Device = require("device")
            local pd = Device:getPowerDevice()
            return (pd and pd.getCapacity and pd:getCapacity()) or nil
        end)
        if okb and cap then items[#items + 1] = tostring(cap) .. "%" end
        items[#items + 1] = "#" .. tostring(#(state.messages or {}))
        local model = (state.current_connection and state.current_connection.model_id) or ""
        if model ~= "" then
            items[#items + 1] = Widgets.truncate(model, 34)
        end
        local right = os.date("%H:%M")
        local left_str = table.concat(items, " · ")
        P.text(bb, left_str, x + pad, fy + math.floor((footer_h - Theme.line_h("tiny")) / 2) + 1,
            w - pad * 2 - P.text_size(right, nil, "tiny").w - Theme.scale(6),
            "tiny", { color = bar_muted })
        local rsize = P.text_size(right, nil, "tiny")
        P.text(bb, right, x + w - pad - rsize.w,
            fy + math.floor((footer_h - rsize.h) / 2) + 1,
            rsize.w + 2, "tiny", { color = bar_muted })
    end
    -- Swipe step (a few text lines - zenpm row parity).
    local ChatBubblesHead = require("ktui/chat_bubbles")
    local line_step = ChatBubblesHead.line_step()
    view.swipe_step = line_step * 8

    -- Message area - drawn BEFORE the action bar. The blitbuffer has no
    -- clipping, so paint order is the only guarantee that long messages can
    -- never draw over the bar; and because hitboxes are checked in reverse
    -- registration order, registering the bar's hitboxes after the bubbles'
    -- makes the bar win every tap at the bottom edge.
    local max_scroll = 0
    if #messages == 0 then
        local band_y = rects.messages.y
        if state.chat_first_mes and state.chat_first_mes ~= "" then
            local preview_y = band_y + Theme.scale(12)
            local bubble_w = math.min(math.floor(w * 0.85), w - pad * 4)
            P.box(bb, x + pad, preview_y, bubble_w, Theme.scale(60), {
                border_color = bar_muted, radius = Theme.scale(6), background = bar_bg,
            })
            P.text(bb, char_name, x + pad + Theme.scale(10), preview_y + Theme.scale(4), bubble_w - Theme.scale(20), "tiny", { bold = true })
            local preview = Widgets.truncate(state.chat_first_mes, 200)
            P.paragraph(bb, preview, x + pad + Theme.scale(10), preview_y + Theme.scale(22),
                        bubble_w - Theme.scale(20), Theme.scale(32), "default")
        else
            Widgets.empty_state(view, bb, {
                x = x, y = band_y, w = w, h = content_h,
                icon = "chat",
                text = _("Starting a new conversation. Tap Write to send a message!"),
            })
        end
        Scroll.set_list_bounds(view, x, band_y, w, content_h, content_h)
    else
        local ChatBubbles = require("ktui/chat_bubbles")
        local user_name = view.app._active_persona_name and view.app:_active_persona_name() or "You"
        local char_image = (state.current_character_data and state.current_character_data.png_path)
            or state.current_character_file
        -- draw paints inside the message band; scroll included.
        local total_h = ChatBubbles.draw(view, bb, x, rects.messages.y, w,
            content_h, scroll, messages, char_name, is_generating, user_name,
            char_image, state.thinking_frame)

        -- Snap the scrollbar to whole lines so it never sits between rows
        Scroll.set_list_bounds(view, x, y, w, content_h, ChatBubbles.line_step())
        max_scroll = math.max(0, total_h - content_h)
    end

    -- Bottom action bar - drawn after the message area so it always paints
    -- on top, and its hitboxes win over the bubbles' (checked in reverse
    -- registration order). ST send-form: ☰ Options · ✎ Write · → Continue ·
    -- 🎭 Impersonate. All four cells are the SAME icon+label style (no
    -- primary pill: a solid-black pill reads as noise on e-ink and its swap
    -- to STOP painted misaligned). While generating, Write becomes ⃠ Stop
    -- and Continue/Impersonate disable.
    local btn_w = math.floor(w / 4)
    local btn_h = action_bar_h

    P.box(bb, x, action_y, w, btn_h, { border = false, background = bar_bg })
    P.rect(bb, x, action_y, w, Theme.scale(1), bar_muted)

    -- Cell helper: icon + label centered, muted when disabled.
    local function bar_cell(cell_x, icon, label, enabled, on_tap, hit_id)
        local color = enabled and bar_ink or bar_muted
        local icon_size = Theme.scale(13)
        local isz = Icons.text_size(icon, icon_size)
        local lsz = P.text_size(label, nil, "tiny", { bold = true })
        local content_w = isz.w + Theme.scale(6) + lsz.w
        local cx0 = cell_x + math.floor((btn_w - content_w) / 2)
        local cy0 = action_y + math.floor((btn_h - math.max(isz.h, lsz.h)) / 2)
        Icons.draw(bb, icon, cx0, cy0, icon_size, { color = color })
        P.text(bb, label, cx0 + isz.w + Theme.scale(6),
            action_y + math.floor((btn_h - lsz.h) / 2), lsz.w + 2, "tiny", { bold = true, color = color })
        if enabled then
            P.hit(view, cell_x, action_y, btn_w, btn_h, on_tap, hit_id)
        end
    end

    -- 1. Options
    bar_cell(x, "bars", _("Options"), true, function()
        view.app:show_chat_options()
    end, "chat_options")
    P.rect(bb, x + btn_w, action_y, Theme.scale(1), btn_h, bar_muted)

    -- 2. Write / ⃠ Stop while generating - uniform cell, same metrics as
    --    the other three (the old primary pill + STOP box swap was the
    --    "torto" the user saw).
    if is_generating then
        bar_cell(x + btn_w, "ban", _("Stop"), true, function()
            view.app:stop_generation()
        end, "stop_gen")
    else
        bar_cell(x + btn_w, "edit", _("Write"), true, function()
            view.app:send_message()
        end, "chat_write")
    end
    P.rect(bb, x + btn_w * 2, action_y, Theme.scale(1), btn_h, bar_muted)

    -- 3. Continue: nudge the last assistant reply, or - when the last
    -- message is the user's (interrupted before the reply came) - simply
    -- trigger the generation (ST resume behavior).
    local can_continue = not is_generating and #messages > 0
    bar_cell(x + btn_w * 2, "forward", _("Continue"), can_continue, function()
        local last = messages[#messages]
        if last and last.role == "assistant" then
            view.app:continue_message(#messages)
        else
            view.app:generate_reply()
        end
    end, "chat_continue")
    P.rect(bb, x + btn_w * 3, action_y, Theme.scale(1), btn_h, bar_muted)

    -- 4. Impersonate
    bar_cell(x + btn_w * 3, "user", _("Impersonate"), not is_generating, function()
        view.app:impersonate()
    end, "chat_impersonate")

    return max_scroll
end

return Pages
