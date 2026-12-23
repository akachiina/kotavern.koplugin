-- Title bar and contextual toolbar rendering for AppView.
-- ZenPM-parity chrome: per-page titles with live counts (filtered pages show
-- "n/total"), a drawn 3-dot actions kebab opening a native anchored
-- ButtonDialog (KOReader widget, hangs below the dots), a 46px back chevron
-- on detail pages, and - on every list page - a contextual toolbar of solid
-- black pills (Sort/Search/page actions) drawn in the header, so page bodies
-- are all content. List pages with more pills than fit the row fall back to
-- icon-only pills (same measure, no labels).
-- The header also records view.koreader_menu_zone (the title bar) so AppView
-- can pass taps/swipes through to KOReader's own menu.

local P = require("ktui/primitives")
local Theme = require("ktui/theme")
local Icons = require("ktui/icons")
local Widgets = require("ktui/widgets")
local Kit = require("ktui/kit")
local Constants = require("kt/core/constants")
local _ = require("kt/core/i18n").t

local Header = {}

-- Pages reached from the bottom bar: no back button.
local ROOT_PAGES = { dashboard = true, chats = true, library = true, settings = true }

function Header.is_root(page)
    return ROOT_PAGES[page] == true
end

-- Pill geometry (ZenPM header metrics): icon slot 24, gaps 6. Pill height is
-- Theme.btn_h() (single source of truth - no unscaled duplicates here).
local PILL_ICON = 24
local PILL_GAP = 6

local function toolbar_h()
    return Theme.btn_h() + Theme.scale(16)
end

-- Total header height for the current page (AppView sizes its content with
-- this; keep it in sync with Header.draw).
function Header.height(view)
    local m = Theme.metrics()
    if view and view.app and Header.toolbar_spec(view) then
        return m.titlebar_h + toolbar_h()
    end
    return m.titlebar_h
end

-- ---------------------------------------------------------------------------
-- Page titles (with live counts; filtered pages show "n/total")
-- ---------------------------------------------------------------------------

local function page_title(view)
    local state = view.app.state
    local page = state.page
    local Storage = require("kt/files/storage")
    if page == "dashboard" then
        return "KoTavern"
    elseif page == "library" then
        return _("Library")
    elseif page == "characters" then
        return _("Characters")
    elseif page == "chats" then
        local visible = view.app:chats_visible()
        local total = tostring(#(state.chats_index or {}))
        if (state.chats_query or "") ~= "" then
            return _("Chats") .. " (" .. tostring(#visible) .. "/" .. total .. ")"
        end
        return _("Chats") .. " (" .. total .. ")"
    elseif page == "connections" then
        return _("API Connections") .. " (" .. tostring(#(Storage.list_connections() or {})) .. ")"
    elseif page == "personas" then
        local data = Storage.list_personas()
        return _("Personas") .. " (" .. tostring(#(data and data.list or {})) .. ")"
    elseif page == "presets" then
        return _("Presets") .. " (" .. tostring(#(Storage.list_presets() or {})) .. ")"
    elseif page == "lorebooks" then
        local ok, worlds = pcall(Storage.list_worlds)
        return _("Lorebooks") .. " (" .. tostring(ok and #worlds or 0) .. ")"
    elseif page == "preset_editor" then
        return _("Edit Preset")
    elseif page == "prompt_manager" then
        return _("Prompt Manager")
    elseif page == "regex_scripts" then
        return _("Regex Scripts") .. " (" .. tostring(view.app.regex_count and view.app:regex_count() or #(state.settings.regex_scripts or {})) .. ")"
    elseif page == "extension_screen" then
        return require("ktui/screens/extension").title(view.app)
    elseif page == "settings" or page:sub(1, 9) == "settings_"
        or page:sub(1, 11) == "appearance_" then
        local names = {
            settings = _("Settings"),
            settings_appearance = _("Appearance"),
            appearance_gallery = _("Themes"),
            appearance_details = _("Theme"),
            settings_appearance_chat = _("Chat themes"),
            appearance_chat_edit = _("Edit theme"),
            appearance_book_edit = _("Edit theme"),
            settings_bubble_themes = _("Themes"),
            settings_book = _("Book appearance"),
            settings_book_themes = _("Themes"),
            settings_book_edit = _("Book look"),
            settings_book_cover = _("Cover"),
            settings_book_labels = _("Text labels"),
            settings_dashboard = _("Dashboard"),
            settings_behavior = _("Behavior"),
            settings_extensions = _("Extensions"),
            settings_network = _("Network"),
            settings_language = _("Language"),
            settings_data = _("Data"),
            settings_debug = _("Debug"),
            settings_updates = _("Updates"),
        }
        return names[page] or _("Settings")
    elseif page == "release_notes" then
        return _("What's new")
    elseif page == "theme_edit" then
        -- The editor's title = the theme being edited (the B6 design
        -- promised it; the header never had the branch).
        if state.editing_theme_id and view.app.find_chat_theme then
            local _, name = view.app:find_chat_theme(state.editing_theme_id)
            if name then return name end
        end
        return _("Themes")
    elseif page == "data_storage" then
        return _("Data")
    elseif page == "model_picker" then
        return _("Model")
    elseif page == "connection_editor" then
        return (state.editing_connection and state.editing_connection.name)
            or _("API Connections")
    elseif page == "character_editor" then
        return _("Edit Character")
    elseif page == "character_view" then
        return (state.viewing_character and state.viewing_character.name) or _("Character")
    elseif page == "character_greetings" then
        return _("Alternate Greetings")
    elseif page == "lorebook_editor" then
        return (state.editing_world and state.editing_world.name) or _("Lorebook")
    elseif page == "lorebook_entry" then
        return _("Edit Entry")
    elseif page == "chat" then
        return state.extension_session and state.extension_session.title
            or state.current_group and state.current_group.name
            or state.current_character or _("Chat")
    elseif page == "chat_history" then
        return _("Past Chats") .. " (" .. tostring(#(state.past_chats or {})) .. ")"
    end
    return _("KOTavern")
end

-- The chat's title: who you are talking to, and under it the model (tap to
-- switch) and the persona you speak as.
local function draw_chat_title(view, bb, x, y, w, h, name, ink)
    local app = view.app
    local conn = app.state.current_connection
    local label = conn and (conn.name or conn.model_id or conn.model) or _("Connect a model")
    local line = Widgets.sanitize(label) .. " ▾"
    local persona = app._active_persona_name and app:_active_persona_name()
    if persona and persona ~= "" and persona ~= "You" then
        line = line .. " · " .. _("as %s"):format(Widgets.sanitize(persona))
    end
    local name_h, sub_h = Theme.line_h("heading"), Theme.line_h("support")
    local top = y + math.max(0, math.floor((h - name_h - sub_h) / 2) - Theme.scale(2))
    P.text(bb, Widgets.fit_text(name, w, "heading"), x, top, w, "heading", { color = ink })
    local activity = require("kt/platform/ext_tasks").indicator(app.state.current_chat_path)
    if activity then
        local status = Widgets.fit_text(activity, math.floor(w * 0.65), "support")
        P.text(bb, status, x, top + name_h, w, "support", { color = ink })
        local sw = math.min(w, P.text_size(status, nil, "support").w + Theme.scale(12))
        x, w = x + sw, w - sw
    end
    line = Widgets.fit_text(line, w, "support")
    P.text(bb, line, x, top + name_h, w, "support", { color = ink })
    local lw = P.text_size(line, nil, "support").w
    P.hit(view, x, top + name_h - Theme.scale(6), math.min(w, lw + Theme.scale(16)), sub_h + Theme.scale(12),
        function() app:choose_connection() end, "header_model")
end

-- ---------------------------------------------------------------------------
-- Global actions kebab (3 drawn dots -> native anchored menu)
-- ---------------------------------------------------------------------------

local function show_global_actions(view, anchor_box)
    local Modals = require("ktui/modals")
    local Geom = require("ui/geometry")
    local app = view.app
    Modals.actions(_("KOTavern"), {
        { text = _("Import character"), icon = "plus", callback = function()
            app:show_import()
        end },
        { text = _("Import chat"), icon = "upload", callback = function()
            app:show_import_chat()
        end },
        { text = _("New persona"), icon = "user", callback = function()
            app:edit_persona(nil)
        end },
        { text = _("New preset"), icon = "sliders", callback = function()
            app:edit_preset(nil)
        end },
        { text = _("New connection"), icon = "plug", callback = function()
            app:edit_connection(nil)
        end },
        { text = _("Check for updates"), icon = "download", callback = function()
            app:check_updates_now()
        end },
        { text = _("About / version"), icon = "info-circle", callback = function()
            local Update = require("kt/update/update")
            local build = Update.installed_build(
                app.state and app.state.settings and app.state.settings.installed_build)
            Modals.info(Update.about_title(build)
                .. "\nSillyTavern-compatible AI chat for KOReader."
                .. "\n" .. _("Developed by akachiina · GitHub"))
        end },
        { text = _("Quit"), icon = "times", callback = function()
            view:onClose()
        end },
    }, {
        align = "left",
        anchor = Geom:new{ x = anchor_box.x, y = anchor_box.y, w = anchor_box.w, h = anchor_box.h },
        anchor_right = true,
        compact = true,
        compact_min_width = 220,
        show_cancel = false,
        title_icon = Constants.PLUGIN_DIR .. "/assets/logo.svg",
    })
end

-- Three ink dots, ZenPM-style: no glyph, no asset - plain circles on a 42px
-- invisible hit square (dot 6, first row vertically centered in a 24 band).
local function draw_kebab(view, bb, x, y, s, ink_color)
    local dot = Theme.scale(6)
    local cx = x + math.floor((s - dot) / 2)
    local first_y = y + math.floor((s - Theme.scale(24)) / 2)
    for i = 0, 2 do
        P.box(bb, cx, first_y + i * Theme.scale(9), dot, dot, {
            border = false,
            background = ink_color or Theme.ink,
            radius = math.floor(dot / 2),
        })
    end
    P.hit(view, x, y, s, s, function()
        show_global_actions(view, { x = x, y = y, w = s, h = s })
    end, "header_kebab")
    return s
end

-- ---------------------------------------------------------------------------
-- Toolbar buttons (square; the primary one is solid black)
-- ---------------------------------------------------------------------------

-- One pill: icon slot + label, both measured. width = 10 + icon + 6 + text + 14.
local function pill_width(label, icon)
    local w = Theme.scale(10) + Theme.scale(14)
    local text_w = 0
    if label and label ~= "" then
        -- Unbounded measure: clamping here (e.g. 256px) builds the pill for
        -- the TRUNCATED width and the paint pass ellipsizes a second time,
        -- so long labels get narrower pills than their text needs.
        text_w = P.text_size(label, nil, "small", { bold = true }).w
        w = w + text_w + (icon and Theme.scale(PILL_GAP) or 0)
    end
    if icon then
        w = w + Theme.scale(PILL_ICON)
    end
    return w
end

-- opts: x, y, icon, label, enabled (default true), on_tap, hit_id
-- Returns the drawn width.
local function draw_pill(view, bb, o)
    local h = Theme.btn_h()
    local w = o.w or pill_width(o.label, o.icon)
    local enabled = o.enabled ~= false
    local filled = enabled and o.primary
    P.box(bb, o.x, o.y, w, h, {
        border = not filled,
        border_size = math.max(1, Theme.scale(1)),
        border_color = enabled and Theme.ink or Theme.hairline,
        background = filled and Theme.ink or Theme.bg,
        radius = 0,
    })
    local color = filled and Theme.button_text or (enabled and Theme.ink or Theme.muted)
    local cx = o.x + Theme.scale(10)
    if o.icon then
        -- The solid pill is Theme.ink (black on light, WHITE on inverted):
        -- invert the SVG so its strokes read as button_text on the pill.
        -- Disabled pills sit on the page background: no invert, muted glyph.
        -- NOTE: build the opts table explicitly - `enabled and nil or muted`
        -- ALWAYS yields muted (Lua and/or trap) and dimmed the icon box into
        -- a gray square on the black pill.
        local icon_opts
        if filled then
            icon_opts = { invert = (Theme.get_theme() ~= "inverted") }
        else
            icon_opts = { color = color }
        end
        Icons.center(bb, o.icon, cx, o.y, Theme.scale(PILL_ICON), h, Theme.scale(12), icon_opts)
        cx = cx + Theme.scale(PILL_ICON) + (o.label and o.label ~= "" and Theme.scale(PILL_GAP) or 0)
    end
    if o.label and o.label ~= "" then
        P.vcenter_text(bb, o.label, cx, o.y, w - (cx - o.x) - Theme.scale(14), h, "small",
            { bold = true, color = color })
    end
    if enabled then
        P.hit(view, o.x, o.y, w, h, o.on_tap, o.hit_id or "pill:" .. tostring(o.label or o.icon))
    end
    return w
end

-- ---------------------------------------------------------------------------
-- Contextual toolbar spec (which pills each list page gets)
-- ---------------------------------------------------------------------------

-- Returns { left = {...}, right = {...} } or nil. Right pills are drawn
-- right-to-left (last entry = rightmost, matching ZenPM's page-action slot).
function Header.toolbar_spec(view)
    local app = view.app
    local state = app.state
    local page = state.page

    if page == "chats" then
        return {
            left = {
                { icon = "sort", label = _("Sort"), on_tap = function() app:show_chats_sort() end },
            },
            right = {
                { icon = "search", label = _("Search"), on_tap = function() app:show_chats_search() end },
            },
        }
    elseif page == "connections" then
        return {
            right = {
                { icon = "plus", label = _("New Connection"), primary = true, on_tap = function() app:edit_connection(nil) end },
            },
        }
    elseif page == "personas" then
        return {
            right = {
                { icon = "plus", label = _("New Persona"), primary = true, on_tap = function() app:edit_persona(nil) end },
            },
        }
    elseif page == "presets" then
        return {
            right = {
                { icon = "download", label = _("Import"), on_tap = function() app:import_preset() end },
                { icon = "plus", label = _("New Preset"), primary = true, on_tap = function() app:edit_preset(nil) end },
            },
        }
    elseif page == "lorebooks" then
        return {
            right = {
                { icon = "download", label = _("Import"), on_tap = function() app:import_lorebook() end },
                { icon = "plus", label = _("New Lorebook"), primary = true, on_tap = function() app:new_lorebook() end },
            },
        }
    elseif page == "regex_scripts" then
        return {
            right = {
                { icon = "download", label = _("Import"), on_tap = function() app:import_regex() end },
                { icon = "plus", label = _("New Script"), primary = true, on_tap = function() app:new_regex_script() end },
            },
        }
    end
    return nil
end

-- Left pills then right pills; when they would collide, every pill falls back
-- to icon-only (labels dropped, same hit targets) - narrow screens keep all
-- actions reachable.
local function draw_toolbar(view, bb, x, y, w)
    local spec = Header.toolbar_spec(view)
    if not spec then
        return 0
    end
    local m = Theme.metrics()
    local gap = Theme.scale(PILL_GAP)
    local left, right = spec.left or {}, spec.right or {}

    local function widths(pills, labeled)
        local total = gap * math.max(0, #pills - 1)
        for i, b in ipairs(pills) do
            if labeled then
                total = total + pill_width(b.label, b.icon)
            else
                total = total + (b.icon and Theme.scale(PILL_ICON) + Theme.scale(20) or Theme.scale(34))
            end
        end
        return total
    end

    local pad = Kit.pad()
    local labeled = widths(left, true) + widths(right, true) + gap <= w - pad * 2

    -- ZenPM centers the controls in the toolbar band (toolbar_y), never
    -- top-sticks them: pill row is vertically balanced with equal margins.
    local py = y + math.floor((toolbar_h() - Theme.btn_h()) / 2)
    local cx = x + pad
    for _, b in ipairs(left) do
        -- NOTE: `labeled and nil or X` would ALWAYS yield X (Lua and/or trap);
        -- build the opts explicitly.
        local opts = { x = cx, y = py, icon = b.icon, on_tap = b.on_tap, primary = b.primary }
        if labeled then
            opts.label = b.label
        else
            opts.w = Theme.scale(PILL_ICON) + Theme.scale(20)
        end
        cx = cx + draw_pill(view, bb, opts) + gap
    end
    -- Right cluster: right-to-left so the LAST spec entry is rightmost.
    local rx = x + w - pad
    for i = #right, 1, -1 do
        local b = right[i]
        local bw = labeled and pill_width(b.label, b.icon) or Theme.scale(PILL_ICON) + Theme.scale(20)
        rx = rx - bw
        draw_pill(view, bb, {
            x = rx, y = py, icon = b.icon,
            label = labeled and b.label or nil,
            w = bw,
            on_tap = b.on_tap,
            primary = b.primary,
        })
        rx = rx - gap
    end
    return toolbar_h()
end

-- ---------------------------------------------------------------------------
-- Title bar + header entry point
-- ---------------------------------------------------------------------------

function Header.draw(view, bb, x, y, w)
    local m = Theme.metrics()
    local h = m.titlebar_h
    local pad = m.pad
    local state = view.app.state
    local page = state.page

    -- Background. Chat theme chrome: on the chat page a theme that owns
    -- the ink repaints the header band in its own colors (white chrome
    -- around a dark chat read as broken); every other page stays on the
    -- app palette.
    local chrome = (page == "chat") and Theme.chat_chrome or nil
    local h_bg = (chrome and chrome.bg) or Theme.panel
    local h_ink = (chrome and chrome.ink) or Theme.ink
    local h_soft = (chrome and chrome.muted) or Theme.soft
    P.box(bb, x, y, w, h, { border = false, background = h_bg })
    -- Double rule between chrome and content (design system). A chat theme
    -- that owns the chrome gets one line in its own muted color.
    if chrome then
        P.rect(bb, x, y + h - Theme.scale(1), w, Theme.scale(1), h_soft)
    else
        Kit.double_rule(bb, x, y + h - Kit.double_rule_h(), w)
    end

    -- Right side: kebab dots only (the X/close button was removed; exiting
    -- is via kebab -> Quit). Registered after the title swallow below so it
    -- wins its own zone (hitboxes are checked in reverse order).
    local kebab_s = Theme.scale(42)
    local kebab_x = x + w - pad - kebab_s

    -- Debug stats (Debug > "Show RAM and CPU in the header"): compact
    -- plugin+device usage right before the kebab. Sample lives in
    -- ktui/debug_stats (throttled, /proc + paint-CPU accounting); the title
    -- zone below yields it the room.
    local stats_text, stats_w = nil, 0
    if state.settings and state.settings.debug_header_stats then
        stats_text = require("ktui/debug_stats").text(view.app)
        if stats_text and stats_text ~= "" then
            stats_w = P.text_size(stats_text, nil, "tiny").w + Theme.scale(10)
        else
            stats_text = nil
        end
    end

    -- Title. Section roots (the bottom bar's tabs) have no back button. The
    -- swallow hit covers ONLY the text zone: taps on the bare title area must
    -- still reach AppView's KOReader-menu passthrough.
    local title_x = x + Kit.pad()
    local right = kebab_x - Theme.scale(6) - stats_w
    if not Header.is_root(page) then
        local back_s = Theme.scale(46)
        local by = y + math.floor((h - back_s) / 2)
        Icons.center(bb, "chev-left", x + pad, by, back_s, back_s, Theme.scale(16), { color = h_ink })
        P.hit(view, x + pad, by, back_s, back_s, function() view.app:go_back() end, "back")
        title_x = x + pad + back_s + Theme.scale(6)
    end
    local title_text = Widgets.sanitize(page_title(view))
    if title_text == "" then title_text = _("Untitled") end
    local role = Header.is_root(page) and "title" or "heading"
    local title_w = math.max(0, right - title_x)

    -- Some pages keep one action in the title bar itself.
    local action
    if page == "library" then
        action = { label = "＋ " .. _("Import"), id = "header_import",
            on_tap = function() view.app:show_import_menu() end }
    elseif page == "settings_extensions" then
        action = { label = "＋ " .. _("Install"), id = "header_install",
            on_tap = function() require("ktui/screens/extensions").install_menu(view.app) end }
    end
    if action then
        local bw = Kit.button_w(action.label)
        local bh = Theme.btn_h()
        right = right - bw
        Kit.button(view, bb, { x = right, y = y + math.floor((h - bh) / 2), w = bw, h = bh,
            label = action.label, kind = "secondary", id = action.id, on_tap = action.on_tap })
        right = right - Theme.scale(10)
        title_w = math.max(0, right - title_x)
    end

    -- Home: the active model, in italics, opens the connections.
    if page == "dashboard" then
        local conn = view.app.default_connection and view.app:default_connection()
        local label = conn and (conn.name or conn.model) or _("Connect a model")
        local name_w = math.max(0, title_w - P.text_size(title_text, nil, role).w - Theme.scale(20))
        label = Widgets.fit_text(Widgets.sanitize(label), name_w, "quote")
        local lw = P.text_size(label, nil, "quote").w
        if lw > 0 and name_w > Theme.scale(60) then
            local lx = right - lw
            P.vcenter_text(bb, label, lx, y, lw, h, "quote", { color = h_ink })
            P.hit(view, lx - Theme.scale(10), y, lw + Theme.scale(10), h, function()
                view.app:show_connections()
            end, "header_model")
            right = lx - Theme.scale(10)
            title_w = math.max(0, right - title_x)
        end
    end
    if page ~= "chat" then
        P.vcenter_text(bb, Widgets.fit_text(title_text, title_w, role), title_x, y, title_w, h, role,
            { color = h_ink })
    end

    -- Title-zone swallow (see comment above).
    if right > title_x then
        P.hit(view, title_x, y, right - title_x, h, function() end, "header_title")
    end
    if page == "chat" then
        draw_chat_title(view, bb, title_x, y, title_w, h, title_text, h_ink)
    end

    -- Stats readout + tap-through for the details modal. Registered after
    -- the title swallow so it wins its own zone (hits check in reverse).
    if stats_text then
        local sx = kebab_x - Theme.scale(6) - stats_w + Theme.scale(5)
        P.vcenter_text(bb, stats_text, sx, y, stats_w - Theme.scale(10), h, "tiny", { color = h_soft })
        P.hit(view, sx - Theme.scale(5), y, stats_w, h, function()
            local Modals = require("ktui/modals")
            Modals.info(require("ktui/debug_stats").details(view.app))
        end, "header_stats")
    end

    -- Kebab (3 drawn dots). No background box: it sits directly on the
    -- uniform titlebar (a full-height box here ERASED the hairline - the
    -- white notch the user reported).
    if page == "chat" then
        -- The conversation menu takes the kebab's place.
        local ky = y + math.floor((h - kebab_s) / 2)
        Icons.center(bb, "bars", kebab_x, ky, kebab_s, kebab_s, Theme.scale(16), { color = h_ink })
        P.hit(view, kebab_x, ky, kebab_s, kebab_s, function() view.app:show_chat_options() end,
            "header_chat_menu")
    else
        draw_kebab(view, bb, kebab_x, y + math.floor((h - kebab_s) / 2), kebab_s, h_ink)
    end

    -- KOReader menu passthrough zone: the whole title bar.
    view.koreader_menu_zone = { x = x, y = y, w = w, h = h }

    -- Contextual pill toolbar under the title bar (list pages only).
    local bar_h = draw_toolbar(view, bb, x, y + h, w)
    if bar_h > 0 then
        return y + h + toolbar_h()
    end
    return y + h
end

return Header
