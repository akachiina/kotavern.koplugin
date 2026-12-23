-- KtBookUI: the native UI that sits on top of the book reader.
--
-- Everything here is a stock KOReader widget (ButtonDialog via ktui/modals,
-- InfoMessage, TextBoxWidget). There is NO canvas painting on purpose: the
-- reader owns the page, and the actions must look and behave like the rest of
-- KOReader.
--
-- Two surfaces:
--   * menus/dialogs - message actions, compose, persona/preset/connection
--     pickers, end-of-book, reader menu entries
--   * the streaming HUD - a toast widget pinned above the footer. Because it
--     is a toast, events pass through it: page turns, taps and links keep
--     working while the reply streams.

local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local Device = require("device")
local logger = require("logger")
local _ = require("kt/core/i18n").t

local Modals = require("ktui/modals")
local Storage = require("kt/files/storage")

local BookUI = {}

local Screen = Device.screen

local function session()
    return require("kt/modes/book/session")
end

local function toast(text, timeout)
    UIManager:show(InfoMessage:new{ text = text, timeout = timeout or 3 })
end

-- The theme's labels: the user can rename every text of the book (the
-- in-book links, the speaker names and the native menus). An empty override
-- keeps the translated default.
local function label(app, key, default)
    local ok, BookTheme = pcall(require, "kt/modes/book/theme")
    if not ok or not BookTheme then return default end
    local settings = app and app.state and app.state.settings or {}
    return BookTheme.label(BookTheme.from_settings(settings), key, default)
end

-- === Small text helpers (no canvas deps) ===

-- Last `max_bytes` of a string without cutting a UTF-8 sequence.
local function utf8_tail(text, max_bytes)
    text = tostring(text or "")
    if #text <= max_bytes then return text end
    local start = #text - max_bytes + 1
    while start <= #text do
        local byte = text:byte(start)
        if not byte then return "" end
        if byte < 0x80 or byte >= 0xC0 then break end
        start = start + 1
    end
    return text:sub(start)
end

local function preview_text(text)
    local s = tostring(text or "")
    s = s:gsub("<[^>]->", " ")
    s = s:gsub("```[%w]*", " ")
    s = s:gsub("!%[([^%]]*)%]%([^%)]*%)", "%1")
    s = s:gsub("%[([^%]]*)%]%([^%)]*%)", "%1")
    s = s:gsub("[*_`#>~|]+", "")
    s = s:gsub("%s+", " ")
    s = s:gsub("^%s+", ""):gsub("%s+$", "")
    return utf8_tail(s, 180)
end

-- Plain text for the full preview: markdown noise out, line breaks kept
-- (the expanded dialog scrolls the whole reply).
local function readable_text(text)
    local s = tostring(text or "")
    s = s:gsub("<[^>]->", "")
    s = s:gsub("```[%w]*", "")
    s = s:gsub("!%[([^%]]*)%]%([^%)]*%)", "%1")
    s = s:gsub("%[([^%]]*)%]%([^%)]*%)", "%1")
    s = s:gsub("[*_`#>|]+", "")
    s = s:gsub("\r\n", "\n")
    s = s:gsub("[ \t]+\n", "\n")
    s = s:gsub("\n\n\n+", "\n\n")
    s = s:gsub("^%s+", "")
    return s
end

-- A live reply can run to hundreds of KB. Re-laying the whole thing out every
-- second is what turns a weak device into an out-of-memory crash, so the
-- expanded view keeps the tail: the part still growing, and the part being
-- written when Expand is tapped during streaming.
local PREVIEW_MAX_CHARS = 20000

local function preview_tail(s)
    if #s <= PREVIEW_MAX_CHARS then return s end
    local cut = #s - PREVIEW_MAX_CHARS
    -- Do not start in the middle of a UTF-8 sequence.
    while cut < #s do
        local b = s:byte(cut + 1)
        if not b or b < 0x80 or b >= 0xC0 then break end
        cut = cut + 1
    end
    return s:sub(cut + 1)
end

-- The look of the streaming panel is a book-theme section, read from the
-- settings every time (the HUD is never painted from the theme editor).
local function hud_app()
    local ok, Session = pcall(require, "kt/modes/book/session")
    return ok and Session and Session.app and Session.app() or nil
end

local function hud_settings()
    local ok, Session = pcall(require, "kt/modes/book/session")
    if not ok or not Session or not Session.app then return nil end
    local app = Session.app()
    return app and app.state and app.state.settings or nil
end

local function hud_theme()
    local ok, BookTheme = pcall(require, "kt/modes/book/theme")
    if not ok or not BookTheme then return nil end
    return BookTheme.from_settings(hud_settings() or {})
end

local function hud_label(key, default)
    local ok, BookTheme = pcall(require, "kt/modes/book/theme")
    if not ok or not BookTheme then return default end
    return BookTheme.label(BookTheme.from_settings(hud_settings() or {}), key, default)
end

local function hud_status_text(status)
    if status == "thinking" then
        return hud_label("hud_thinking", _("Thinking…"))
    end
    return hud_label("hud_generating", _("Generating…"))
end

-- === Streaming HUD ===
--
-- The panel pinned over the reader while the model answers. It is NOT a toast
-- anymore: Stop and Expand need taps, so the frame is a regular widget that
-- consumes only the taps landing on its buttons and lets every other event
-- (page turns, swipes, links) reach the reader underneath.

local hud = {
    frame = nil,
    status_widget = nil,
    preview_widget = nil,
    ui = nil,
    x = 0,
    y = 0,
    region = nil,
    status = nil,
    text = nil,
    reasoning = "",
    chars = 0,
    t0 = nil,
    timer = nil,
    disabled = nil,
}

local function footer_height(ui)
    return require("kt/modes/book/bar").footer_height(ui)
end

-- The status line: custom label, then "12s" and "340 chars" when the user
-- keeps them on.
local function hud_line(theme, status, chars)
    local parts = { hud_status_text(status) }
    if theme == nil or theme.hud_elapsed ~= false then
        local secs = 0
        if hud.t0 then
            secs = math.max(0, os.time() - hud.t0)
        end
        parts[#parts + 1] = string.format("%ds", secs)
    end
    if theme == nil or theme.hud_counter ~= false then
        parts[#parts + 1] = string.format(_("%d chars"), tonumber(chars) or 0)
    end
    return table.concat(parts, "  ·  ")
end

-- What the panel previews: the reply once it starts, the reasoning channel
-- while the model is still thinking (that used to render an empty box).
local function hud_body(theme, text, reasoning)
    local body = tostring(text or "")
    if body == "" and (theme == nil or theme.hud_reasoning ~= false) then
        body = tostring(reasoning or "")
    end
    return preview_text(body)
end

-- The status bar of the reader is above the page: a panel pinned on top must
-- clear it or it would be painted behind it.
local function header_height(ui)
    local ok, height = pcall(function()
        if ui and ui.status and ui.status.getHeight then
            return ui.status:getHeight()
        end
    end)
    return (ok and tonumber(height)) or 0
end

-- Where the panel sits: centred, at the bottom above the bar or at the top
-- under the reader's status bar (shared by the native and the themed panel).
local function place_hud(ui, theme, w, h, margin)
    local x = math.floor((Screen:getWidth() - w) / 2)
    if x < margin then x = margin end
    local y
    if theme and theme.hud_position == "top" then
        y = header_height(ui) + margin
        if y + h > Screen:getHeight() then
            y = math.max(0, Screen:getHeight() - h)
        end
    else
        local bar = (not theme or theme.bar ~= false) and require("kt/modes/book/bar").height() or 0
        y = Screen:getHeight() - footer_height(ui) - bar - h - margin
        if y < 0 then y = 0 end
    end
    return x, y
end

-- The panel when a theme composes it (see chrome.lua / hud_widget.lua). nil
-- keeps the native panel: the theme failed or left out the Stop action.
local function build_themed_hud(ui, status, text, reasoning, holder, theme)
    local Geom = require("ui/geometry")
    local Chrome = require("kt/modes/book/chrome")
    local margin = Screen:scaleBySize(8)
    local w = Screen:getWidth() - 2 * margin
    local h = Screen:scaleBySize(holder.height)
    local buttons = theme == nil or theme.hud_buttons ~= false
    local status_text = hud_line(theme, status, hud.chars)
    local rec = Chrome.record("hud", holder, {
        w = w, h = h, landscape = Screen:getWidth() > Screen:getHeight(),
        state = status, chars = hud.chars, buttons = buttons, status_text = status_text,
        facts = Chrome.facts(hud_app()),
        enabled = function() return buttons end,
        hidden = function() return not buttons end,
        label = function(id)
            if id == "stop" then return hud_label("hud_stop", _("Stop")) end
            return hud_label("hud_expand", _("Expand"))
        end,
    })
    if not rec then return nil end
    local widget = require("kt/modes/book/hud_widget"):new{
        rec = rec, status_text = status_text, preview_text = hud_body(theme, text, reasoning),
        on_action = function(id)
            if id == "stop" then BookUI.hud_stop() elseif id == "expand" then BookUI.preview_open() end
        end,
    }
    local x, y = place_hud(ui, theme, w, h, margin)
    return { frame = widget, status_widget = widget.status_widget, preview_widget = widget.preview_widget,
        x = x, y = y, region = Geom:new{ x = x, y = y, w = w, h = h } }
end

local function build_hud(ui, status, text, reasoning)
    local theme = hud_theme()
    if theme and theme.hud == false then return nil end

    local themed = require("kt/modes/book/chrome").holder("hud")
    if themed then
        local built = build_themed_hud(ui, status, text, reasoning, themed, theme)
        if built then return built end
    end

    local Blitbuffer = require("ffi/blitbuffer")
    local FrameContainer = require("ui/widget/container/framecontainer")
    local VerticalGroup = require("ui/widget/verticalgroup")
    local HorizontalGroup = require("ui/widget/horizontalgroup")
    local HorizontalSpan = require("ui/widget/horizontalspan")
    local TextWidget = require("ui/widget/textwidget")
    local TextBoxWidget = require("ui/widget/textboxwidget")
    local Font = require("ui/font")
    local Size = require("ui/size")
    local Geom = require("ui/geometry")

    local face = Font:getFace("smallinfofont")
    local margin = Screen:scaleBySize(8)
    -- The frame adds its borders and padding on both sides: keep the text
    -- width inside the screen or the HUD would overflow.
    local chrome = 2 * (Size.border.window + Size.padding.small)
    local width = math.max(40, Screen:getWidth() - 2 * margin - chrome)
    local lines = math.max(1, math.min(8, tonumber(theme and theme.hud_lines) or 2))

    local status_widget = TextWidget:new{
        text = hud_line(theme, status, hud.chars),
        face = face,
        bold = true,
        max_width = width,
        fgcolor = Blitbuffer.COLOR_BLACK,
        bgcolor = Blitbuffer.COLOR_WHITE,
    }
    local preview_widget = TextBoxWidget:new{
        text = hud_body(theme, text, reasoning),
        face = face,
        width = width,
        height = math.max(1, math.floor(face.size * 1.3 * lines)),
        alignment = "left",
        fgcolor = Blitbuffer.COLOR_BLACK,
        bgcolor = Blitbuffer.COLOR_WHITE,
    }
    local children = { status_widget, preview_widget }
    if theme == nil or theme.hud_buttons ~= false then
        local Button = require("ui/widget/button")
        local stop_button = Button:new{
            text = hud_label("hud_stop", _("Stop")),
            max_width = math.floor(width / 2),
            callback = function() BookUI.hud_stop() end,
        }
        local expand_button = Button:new{
            text = hud_label("hud_expand", _("Expand")),
            max_width = math.floor(width / 2),
            callback = function() BookUI.preview_open() end,
        }
        children[#children + 1] = HorizontalGroup:new{
            align = "center",
            stop_button,
            HorizontalSpan:new{ width = Screen:scaleBySize(8) },
            expand_button,
        }
    end
    local frame = FrameContainer:new{
        name = "kotavern_book_hud",
        covers_fullscreen = false,
        background = Blitbuffer.COLOR_WHITE,
        color = Blitbuffer.COLOR_BLACK,
        bordersize = Size.border.window,
        padding = Size.padding.small,
        margin = 0,
        VerticalGroup:new(children),
    }
    local frame_size = frame:getSize()
    local x, y = place_hud(ui, theme, frame_size.w, frame_size.h, margin)
    return {
        frame = frame,
        status_widget = status_widget,
        preview_widget = preview_widget,
        x = x,
        y = y,
        region = Geom:new{ x = x, y = y, w = frame_size.w, h = frame_size.h },
    }
end

-- === Expanded preview ===
--
-- The Expand button opens the live stream full screen: a native KOReader
-- viewer over the reader, dragged to scroll, closed from the title bar, by
-- tapping outside or with Back. While the reply keeps arriving the text grows
-- and the view follows the tail unless the user scrolled up.

local preview = {
    widget = nil,
    titlebar = nil,
    scroll = nil,
    text = "",
    reasoning = "",
    status = nil,
    last = nil,
    pending = false,
    shown = nil,
}

local function preview_body(theme)
    local body = readable_text(preview.text)
    if body == "" and (theme == nil or theme.hud_reasoning ~= false) then
        body = readable_text(preview.reasoning)
    end
    return preview_tail(body)
end

local function preview_apply()
    if not preview.widget then return end
    local textw = preview.scroll and preview.scroll.text_widget
    if not textw then return end
    local body = preview_body(hud_theme())
    if body == preview.shown then
        preview.last = os.time()
        preview.pending = false
        return
    end
    local ok_ratio, _low, high = pcall(function()
        return textw:getVisibleHeightRatios()
    end)
    local follow = (not ok_ratio) or high == nil or high >= 0.999
    local ok, err = pcall(function()
        textw:setText(body)
        if follow and body ~= "" then
            preview.scroll:scrollToBottom()
        end
        preview.scroll:updateScrollBar(true)
        UIManager:setDirty(preview.widget, "ui")
    end)
    if not ok then
        logger.warn("kotavern/book: preview update failed:", tostring(err))
    else
        preview.shown = body
    end
    preview.last = os.time()
    preview.pending = false
end

function BookUI.preview_update(text, reasoning, status)
    if not preview.widget then return end
    text = text or ""
    reasoning = reasoning or ""
    if preview.text == text and preview.reasoning == reasoning
        and preview.status == status then
        return
    end
    local status_changed = (preview.status ~= status)
    preview.text = text
    preview.reasoning = reasoning
    preview.status = status
    preview.pending = true
    -- The title only changes with the phase (thinking -> generating): asking
    -- it to repaint on every chunk would flash the header for nothing.
    if status_changed and preview.titlebar then
        pcall(function()
            preview.titlebar:setTitle(hud_label("hud_preview_title", _("Live preview"))
                .. " · " .. hud_status_text(status))
        end)
    end
    -- On e-ink a full re-layout per chunk is felt: at most one per second
    -- (the panel's own tick applies whatever is pending right after).
    if not preview.last or os.time() - preview.last >= 1 then
        preview_apply()
    end
end

function BookUI.preview_is_open()
    return preview.widget ~= nil
end

-- Test hook: the live preview state (widget, scroll, text).
function BookUI._preview_state() return preview end

function BookUI.preview_close()
    if not preview.widget then return end
    local widget = preview.widget
    preview.widget = nil
    preview.titlebar = nil
    preview.scroll = nil
    preview.text = ""
    preview.reasoning = ""
    preview.status = nil
    preview.pending = false
    preview.shown = nil
    pcall(function() UIManager:close(widget, "ui") end)
end

function BookUI.preview_open()
    if preview.widget then return end
    preview.text = hud.text or ""
    preview.reasoning = hud.reasoning or ""
    preview.status = hud.status
    -- The panel must FIT the screen: KOReader sizes are exact, so a frame that
    -- grows past the viewport (titlebar + text + padding + borders counted
    -- twice) is clipped by the graphics backend, and on a device with a tight
    -- blitbuffer path (Kindle) that overflow crashed the reader on Expand.
    -- Everything below is derived from the room the frame leaves.
    local ok, err = pcall(function()
        local Blitbuffer = require("ffi/blitbuffer")
        local FrameContainer = require("ui/widget/container/framecontainer")
        local InputContainer = require("ui/widget/container/inputcontainer")
        local CenterContainer = require("ui/widget/container/centercontainer")
        local VerticalGroup = require("ui/widget/verticalgroup")
        local TitleBar = require("ui/widget/titlebar")
        local ScrollTextWidget = require("ui/widget/scrolltextwidget")
        local GestureRange = require("ui/gesturerange")
        local Font = require("ui/font")
        local Size = require("ui/size")
        local Geom = require("ui/geometry")

        local margin = Screen:scaleBySize(8)
        local padding = Size.padding.large
        local border = Size.border.window
        -- Room left for the frame's CONTENT (titlebar + text).
        local width = math.max(1, Screen:getWidth() - 2 * margin - 2 * padding - 2 * border)
        local height = math.max(1, Screen:getHeight() - 2 * margin - 2 * padding - 2 * border)
        local face = Font:getFace("x_smallinfofont")

        local overlay = InputContainer:new{
            covers_fullscreen = true,
            dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() },
        }
        local titlebar = TitleBar:new{
            width = width,
            title = hud_label("hud_preview_title", _("Live preview")),
            with_bottom_line = true,
            close_callback = function() BookUI.preview_close() end,
            show_parent = overlay,
        }
        local text_height = math.max(1, height - titlebar:getHeight())
        local scroll = ScrollTextWidget:new{
            text = preview_body(hud_theme()),
            face = face,
            width = width,
            height = text_height,
            alignment = "left",
            scroll_by_pan = true,
        }
        -- ScrollTextWidget refreshes through `dialog` when the text moves; with
        -- none it raised inside updateScrollBar (a touch scroll killed KOReader
        -- on a Kindle). The target must be the widget on the window stack, or
        -- UIManager:setDirty flags nothing and the scroll never repaints.
        scroll.dialog = overlay
        local frame = FrameContainer:new{
            background = Blitbuffer.COLOR_WHITE,
            color = Blitbuffer.COLOR_BLACK,
            bordersize = border,
            padding = padding,
            margin = 0,
            VerticalGroup:new{ titlebar, scroll },
        }
        overlay[1] = CenterContainer:new{
            dimen = overlay.dimen,
            frame,
        }
        -- Taps on the text never reach here (the text widget takes them), so
        -- the margins close the panel like a modal dialog; swipes outside are
        -- swallowed so they cannot turn the page underneath.
        overlay.ges_events = {
            Tap = { GestureRange:new{ ges = "tap", range = overlay.dimen } },
            Swipe = { GestureRange:new{ ges = "swipe", range = overlay.dimen } },
        }
        function overlay:onTap() return true end
        function overlay:onSwipe() return true end
        if Device:hasKeys() then
            overlay.key_events = {
                Close = { { Device.input.group.Back } },
            }
            function overlay:onClose()
                BookUI.preview_close()
                return true
            end
        end

        preview.widget = overlay
        preview.titlebar = titlebar
        preview.scroll = scroll
        -- Paint the first tick immediately: otherwise the first second of the
        -- reply was missing from the view until the next refresh.
        preview.last = 0
        preview.pending = false
        UIManager:show(overlay, "ui")
        UIManager:setDirty(overlay, "ui")
    end)
    if not ok then
        -- Whatever the device could not build, the reply is still readable:
        -- fall back to KOReader's plain dialog instead of letting the error
        -- reach the reader.
        logger.warn("kotavern/book: expanded preview failed:", tostring(err))
        BookUI.preview_close()
        local body = preview_body(hud_theme())
        Modals.info(body ~= "" and body or _("(empty)"))
    end
end

-- === HUD lifecycle ===

function BookUI.hud_stop()
    local ok, Session = pcall(require, "kt/modes/book/session")
    local app = ok and Session and Session.app and Session.app() or nil
    if not app or not app.stop_generation then return end
    pcall(function() app:stop_generation() end)
end

function BookUI.hud_refresh_meta()
    if not hud.frame then return end
    if preview.pending then preview_apply() end
    -- While the expanded view is open it covers the panel: repainting a widget
    -- nobody can see is pure work on a slow device (and the HUD is the one
    -- thing still being rebuilt under a fullscreen overlay).
    if preview.widget then return end
    local theme = hud_theme()
    local ok = pcall(function()
        hud.status_widget:setText(hud_line(theme, hud.status, hud.chars))
        UIManager:setDirty(hud.frame, "ui", hud.region)
    end)
    if not ok then
        logger.warn("kotavern/book: hud meta refresh failed")
    end
end

local function hud_timer_tick()
    hud.timer = nil
    if not hud.frame then return end
    BookUI.hud_refresh_meta()
    if hud.frame then
        hud.timer = UIManager:scheduleIn(1, hud_timer_tick)
    end
end

local function hud_start_timer()
    if hud.timer or not hud.frame then return end
    hud.timer = UIManager:scheduleIn(1, hud_timer_tick)
end

function BookUI.hud_show(ui, status, text, reasoning)
    BookUI.hud_hide()
    hud.status = status
    hud.text = text or ""
    hud.reasoning = reasoning or ""
    hud.chars = (#hud.text > 0) and #hud.text or #hud.reasoning
    local built = build_hud(ui, status, hud.text, hud.reasoning)
    if not built then
        -- The panel is off in the book look: remember it so a tick per chunk
        -- does not rebuild the widget over and over.
        hud.disabled = true
        hud.status, hud.text, hud.reasoning = nil, nil, ""
        return
    end
    hud.disabled = nil
    hud.ui = ui
    hud.t0 = os.time()
    -- Let the native container position the same live HUD child on reflow.
    -- Its stack entry, expanded preview and generation timer stay untouched.
    hud.frame = require("ui/widget/container/widgetcontainer"):new{
        name = "kotavern_book_hud", covers_fullscreen = false, dimen = built.region, built.frame,
        onGesture = function(_self, ges)
            -- A normal overlay is the sole input target in UIManager. While
            -- it is on top, pass taps on the visible bar back to the reader.
            if ges.ges == "tap" and require("kt/modes/book/bar").region(ui):contains(ges.pos)
                and ui.view.view_modules.kotavern_book_bar then
                return ui:handleEvent(require("ui/event"):new("Gesture", ges))
            end
        end,
    }
    hud.screen_w = Screen:getWidth()
    hud.status_widget = built.status_widget
    hud.preview_widget = built.preview_widget
    hud.x, hud.y = built.x, built.y
    hud.region = built.region
    UIManager:show(hud.frame, "ui", hud.region)
    hud_start_timer()
end

function BookUI.hud_reposition(ui)
    if not hud.frame or hud.ui ~= ui then return end
    local old = hud.region
    local region
    if hud.screen_w ~= Screen:getWidth() then
        local built = build_hud(ui, hud.status, hud.text, hud.reasoning)
        if not built then return end
        hud.frame[1]:handleEvent(require("ui/event"):new("CloseWidget"))
        hud.frame[1] = built.frame
        hud.status_widget, hud.preview_widget = built.status_widget, built.preview_widget
        hud.screen_w, region = Screen:getWidth(), built.region
    else
        local x, y = place_hud(ui, hud_theme(), old.w, old.h, Screen:scaleBySize(8))
        if x == old.x and y == old.y then return end
        region = old:copy()
        region.x, region.y = x, y
    end
    hud.x, hud.y = region.x, region.y
    hud.frame.dimen, hud.region = region, region
    UIManager:setDirty(ui, "ui", old)
    UIManager:setDirty(hud.frame, "ui", region)
end

function BookUI.hud_update(ui, status, text, reasoning)
    if hud.disabled then return end
    if not hud.frame or (ui and hud.ui and ui ~= hud.ui) then
        BookUI.hud_show(ui, status, text, reasoning)
        return
    end
    text = text or ""
    reasoning = reasoning or ""
    if hud.status == status and hud.text == text and hud.reasoning == reasoning then
        BookUI.preview_update(text, reasoning, status)
        return
    end
    hud.status = status
    hud.text = text
    hud.reasoning = reasoning
    hud.chars = (#text > 0) and #text or #reasoning
    local theme = hud_theme()
    if theme and theme.hud == false then
        BookUI.hud_hide()
        return
    end
    local ok, err = pcall(function()
        hud.status_widget:setText(hud_line(theme, status, hud.chars))
        local body = hud_body(theme, text, reasoning)
        hud.preview_widget:setText(body)
        if body ~= "" then hud.preview_widget:scrollToBottom() end
        UIManager:setDirty(hud.frame, "ui", hud.region)
    end)
    if not ok then
        logger.warn("kotavern/book: hud update failed:", tostring(err))
    end
    BookUI.preview_update(text, reasoning, status)
end

function BookUI.hud_hide()
    if hud.timer then
        local timer = hud.timer
        hud.timer = nil
        pcall(function() UIManager:unschedule(timer) end)
    end
    BookUI.preview_close()
    if hud.frame then
        local frame = hud.frame
        hud.frame = nil
        hud.status_widget = nil
        hud.preview_widget = nil
        hud.region = nil
        pcall(function() UIManager:close(frame, "ui") end)
    end
    hud.ui = nil
    hud.status = nil
    hud.text = nil
    hud.reasoning = ""
    hud.chars = 0
    hud.t0 = nil
    hud.disabled = nil
end

function BookUI.hud_is_shown()
    return hud.frame ~= nil
end

-- === Message actions ===

function BookUI.message_actions(app, index)
    local st = app and app.state or {}
    local msgs = st.messages or {}
    local msg = msgs[index]
    if not msg then return end
    local is_last = (index == #msgs)
    local busy = st.is_generating

    local rows = {}

    if msg.role == "assistant" and type(msg.swipes) == "table" and #msg.swipes > 1 then
        rows[#rows + 1] = {
            text = _("Previous swipe") .. " (" .. tostring(msg.swipe_id) .. "/"
                .. tostring(#msg.swipes) .. ")",
            icon = "chev-left",
            callback = function() app:cycle_swipe(index, -1) end,
        }
        rows[#rows + 1] = {
            text = _("Next swipe") .. " (" .. tostring(msg.swipe_id) .. "/"
                .. tostring(#msg.swipes) .. ")",
            icon = "chev-right",
            callback = function() app:cycle_swipe(index, 1) end,
        }
    end

    if msg.role == "assistant" and is_last and not busy then
        rows[#rows + 1] = {
            text = _("Regenerate"),
            icon = "refresh",
            callback = function() app:regenerate_last() end,
        }
        rows[#rows + 1] = {
            text = _("New swipe"),
            icon = "random",
            callback = function() app:regenerate_last() end,
        }
        rows[#rows + 1] = {
            text = _("Continue"),
            icon = "forward",
            callback = function() app:continue_message(index) end,
        }
    end

    rows[#rows + 1] = {
        text = _("View Full"),
        icon = "eye",
        callback = function() Modals.info(msg.content or "") end,
    }
    if type(msg.reasoning) == "string" and msg.reasoning ~= "" then
        rows[#rows + 1] = {
            text = _("View Reasoning"),
            icon = "magic",
            callback = function() Modals.info(msg.reasoning) end,
        }
    end
    rows[#rows + 1] = {
        text = _("Message info"),
        icon = "info-circle",
        callback = function()
            local chars = #(msg.content or "")
            local info = string.format("%s · %s\n%d chars · ~%d tokens",
                msg.name or (msg.role == "user" and _("You") or _("Assistant")),
                msg.role or "?", chars, math.ceil(chars / 4))
            UIManager:show(InfoMessage:new{ text = info, timeout = 6 })
        end,
    }

    if index > 1 and not busy then
        rows[#rows + 1] = {
            text = _("Move Up"),
            icon = "chev-up",
            callback = function() app:move_message(index, -1) end,
        }
    end
    if index < #msgs and not busy then
        rows[#rows + 1] = {
            text = _("Move Down"),
            icon = "chev-down",
            callback = function() app:move_message(index, 1) end,
        }
    end

    rows[#rows + 1] = {
        text = _("Copy"),
        icon = "copy",
        callback = function()
            if Device.input and Device.input.setClipboardText then
                Device.input.setClipboardText(msg.content or "")
                toast(_("Copied!"), 2)
            end
        end,
    }
    rows[#rows + 1] = {
        text = _("Edit"),
        icon = "edit",
        callback = function() app:edit_message(index) end,
    }

    if msg.role ~= "system" and not busy then
        if msg.hidden == true then
            table.insert(rows, 1, {text = _("Unhide"), icon = "eye",
                callback = function() app:unhide_message(index) end})
        else
            rows[#rows + 1] = {text = _("Hide"), icon = "ban",
                callback = function() app:hide_message(index) end}
        end
    end

    rows[#rows + 1] = {
        text = _("Branch from here"),
        icon = "random",
        callback = function() app:branch_from(index) end,
    }
    if app.session and #app:session():linked_chats(msg) > 0 then
        rows[#rows + 1] = {
            text = _("Open branch"),
            icon = "random",
            callback = function() app:open_linked_chat(msg) end,
        }
    end

    if msg.role == "user" and is_last and not busy then
        rows[#rows + 1] = {
            text = _("Edit & send"),
            icon = "forward",
            callback = function() app:edit_and_resend(index) end,
        }
    end

    rows[#rows + 1] = {
        text = _("Delete"),
        icon = "trash",
        callback = function() app:delete_message(index, false) end,
    }
    rows[#rows + 1] = {
        text = _("Delete from here"),
        icon = "trash",
        callback = function() app:delete_message(index, true) end,
    }

    Modals.actions(_("Message Actions"), rows)
end

-- === Compose ===

function BookUI.continue_last(app)
    local msgs = app and app.state and app.state.messages or {}
    if #msgs == 0 then
        app:send_message()
        return
    end
    local last = msgs[#msgs]
    if last.role == "assistant" then
        app:continue_message(#msgs)
    else
        app:generate_reply()
    end
end

function BookUI.write_next(app)
    if app and app.state and app.state.is_generating then
        toast(_("Already generating. Stop the current response first."))
        return
    end
    app:send_message()
end

function BookUI.regenerate_last(app)
    if app and app.state and app.state.is_generating then
        toast(_("Already generating. Stop the current response first."))
        return
    end
    app:regenerate_last()
end

function BookUI.quick_replies(app)
    if not app then return end
    if app.state.is_generating then
        toast(_("Already generating. Stop the current response first."))
        return
    end
    local replies = (app.state.settings and app.state.settings.quick_replies) or {}
    if #replies == 0 then
        toast(_("No quick replies. Manage them in Library → Quick Replies."), 3)
        return
    end

    local rows = {}
    for index = 1, #replies do
        local reply = replies[index]
        rows[#rows + 1] = {
            text = reply.label or "?",
            icon = "bolt",
            callback = function()
                if app.state.current_chat_path and not app.state.is_generating then
                    app:send_quick_reply(reply.text)
                end
            end,
        }
    end
    Modals.actions(_("Quick Reply"), rows)
end

function BookUI.stop_generation(app)
    if not (app and app.state and app.state.is_generating) then
        toast(_("Nothing is being generated."), 2)
        return
    end
    app:stop_generation()
end

-- Native counterpart of the canvas Author's Note sheet. The storage writer is
-- shared with list mode; only the menus differ because Sheets cannot sit over
-- ReaderUI.
function BookUI.authors_note(app)
    local path = app and app.state and app.state.current_chat_path
    if not path then return end
    local chat_data = Storage.load_chat(path)
    local meta = (chat_data and chat_data.header and chat_data.header.chat_metadata) or {}
    local note = meta.note_prompt
    local depth = tonumber(meta.note_depth) or 4
    local interval = tonumber(meta.note_interval) or 1
    local position = tonumber(meta.note_position) or 1
    local role = tonumber(meta.note_role) or 0

    local rows = {
        {
            text = _("Edit Note"),
            icon = "edit",
            callback = function()
                Modals.input(_("Author's Note"), note or "",
                    _("Injected into the AI context"), _("Save"), function(text)
                        app:set_authors_note_field("note_prompt",
                            (text and text ~= "") and text or nil)
                    end, nil, true)
            end,
        },
        {
            text = _("Depth"),
            icon = "sliders",
            callback = function()
                local choices = {}
                for value = 0, 8 do
                    choices[#choices + 1] = {
                        text = tostring(value),
                        checked_func = function() return depth == value end,
                        callback = function() app:set_authors_note_field("note_depth", value) end,
                    }
                end
                Modals.actions(_("Insert at depth"), choices)
            end,
        },
        {
            text = _("Interval"),
            icon = "refresh",
            callback = function()
                local choices = {}
                for value = 1, 10 do
                    choices[#choices + 1] = {
                        text = tostring(value),
                        checked_func = function() return interval == value end,
                        callback = function() app:set_authors_note_field("note_interval", value) end,
                    }
                end
                Modals.actions(_("Every N user messages"), choices)
            end,
        },
        {
            text = _("Position"),
            icon = "list",
            callback = function()
                local choices = {
                    { text = _("In-chat @ depth"), value = 1 },
                    { text = _("In prompt"), value = 0 },
                    { text = _("Before scenario"), value = 2 },
                }
                for index = 1, #choices do
                    local choice = choices[index]
                    choice.checked_func = function() return position == choice.value end
                    choice.callback = function()
                        app:set_authors_note_field("note_position", choice.value)
                    end
                end
                Modals.actions(_("Note position"), choices)
            end,
        },
        {
            text = _("Role"),
            icon = "user",
            callback = function()
                local choices = {
                    { text = "system", value = 0 },
                    { text = "user", value = 1 },
                    { text = "assistant", value = 2 },
                }
                for index = 1, #choices do
                    local choice = choices[index]
                    choice.checked_func = function() return role == choice.value end
                    choice.callback = function()
                        app:set_authors_note_field("note_role", choice.value)
                    end
                end
                Modals.actions(_("Note role"), choices)
            end,
        },
        {
            text = _("Clear Note"),
            icon = "trash",
            callback = function() app:set_authors_note_field("note_prompt", nil) end,
        },
    }
    Modals.actions(_("Author's Note"), rows)
end

-- Memory (book mode): the native twin of the canvas Memory page. The reader
-- cannot host a canvas page over itself, so the panel carries the same rows
-- the settings page does, numbers included (KOReader's SpinWidget). The panel
-- belongs to the bundled Memory extension: the reader only renders it (the
-- extension owns policy, storage and requests).
function BookUI.memory(app)
    local service = require("kt/platform/extensions").service("memory", 1)
    if not service then return end
    local function mem(name, ...)
        return service[name](...)
    end
    local cfg = mem("cfg")
    if not cfg then return end
    local rec = mem("record") or { text = "", at = 0, history = {} }
    local word_count = mem("words", rec.text) or 0

    local position_labels = {
        prompt = _("In the prompt"),
        depth = _("At depth"),
        none = _("None"),
    }
    local role_labels = { [0] = "system", [1] = "user", [2] = "assistant" }

    local function choose(title, options, current, apply)
        local items = {}
        for oi = 1, #options do
            local option = options[oi]
            items[#items + 1] = {
                text = option.label,
                checked_func = function() return current == option.value end,
                callback = function() apply(option.value) end,
            }
        end
        Modals.actions(title, items)
    end

    -- This dialog has no value column: the current number travels in the row
    -- label, which is also the only feedback on the spinner's effect.
    local function number_row(text, value, key, min, max, step, note)
        local label = text .. ": " .. tostring(value)
        if note and note ~= "" then label = label .. "  (" .. note .. ")" end
        return {
            text = label,
            callback = function()
                Modals.number{
                    title = text,
                    value = value,
                    min = min,
                    max = max,
                    step = step,
                    callback = function(new_value)
                        mem("set", key, new_value)
                    end,
                }
            end,
        }
    end

    local rows = {
        {
            text = _("Current summary") .. " (" .. (rec.text ~= ""
                and (tostring(word_count) .. " / " .. tostring(cfg.words))
                or _("Empty")) .. ")",
            icon = "edit",
            callback = function()
                Modals.input(_("Summary"), rec.text or "",
                    _("Edit the summary by hand"), _("Save"), function(text)
                        mem("set_text", text)
                    end, nil, true)
            end,
        },
        {
            text = _("Summarize now"),
            icon = "bookmark",
            callback = function() mem("summarize", false) end,
        },
    }
    -- Only offered when there is something to go back to (this dialog has no
    -- disabled rows: every row shown is tappable).
    if #(rec.history or {}) > 0 then
        rows[#rows + 1] = {
            text = _("Restore previous"),
            icon = "refresh",
            callback = function() mem("restore") end,
        }
    end
    rows[#rows + 1] = {
        text = _("Clear summary"),
        icon = "trash",
        callback = function()
            Modals.confirm(_("The summary is removed from this chat."), _("Clear"),
                function() mem("clear") end)
        end,
    }

    rows[#rows + 1] = {
        text = _("Enabled"),
        checked_func = function() return (mem("cfg") or cfg).enabled end,
        callback = function()
            local now = mem("cfg") or cfg
            mem("set", "enabled", not now.enabled)
        end,
    }
    rows[#rows + 1] = {
        text = _("Paused"),
        checked_func = function()
            local now = mem("record")
            return now ~= nil and now.paused == true
        end,
        callback = function()
            local now = mem("record")
            if now then mem("set_paused", not now.paused) end
        end,
    }
    rows[#rows + 1] = number_row(_("Summarize every N messages"), cfg.interval,
        "interval", 0, 100, 1, cfg.interval == 0 and _("0 = off") or nil)
    rows[#rows + 1] = number_row(_("Summarize after N words"), cfg.force_words,
        "force_words", 0, 20000, 50, cfg.force_words == 0 and _("0 = off") or nil)
    rows[#rows + 1] = {
        text = _("Where") .. ": " .. (position_labels[cfg.position] or _("None")),
        callback = function()
            choose(_("Where"), {
                { label = position_labels.prompt, value = "prompt" },
                { label = position_labels.depth, value = "depth" },
                { label = position_labels.none, value = "none" },
            }, cfg.position, function(value)
                mem("set", "position", value)
            end)
        end,
    }
    if cfg.position == "depth" then
        rows[#rows + 1] = number_row(_("Depth"), cfg.depth, "depth", 0, 20, 1)
        rows[#rows + 1] = {
            text = _("Role") .. ": " .. (role_labels[cfg.role] or "system"),
            callback = function()
                choose(_("Role"), {
                    { label = role_labels[0], value = 0 },
                    { label = role_labels[1], value = 1 },
                    { label = role_labels[2], value = 2 },
                }, cfg.role, function(value)
                    mem("set", "role", value)
                end)
            end,
        }
    end
    rows[#rows + 1] = number_row(_("Target length"), cfg.words, "words",
        50, 2000, 50, _("Words in the summary"))
    rows[#rows + 1] = {
        text = _("Template") .. ": " .. (cfg.template ~= "" and cfg.template or _("None")),
        callback = function()
            Modals.input(_("Template"), cfg.template, "", _("Save"),
                function(text)
                    mem("set", "template", tostring(text or ""))
                end, nil, true)
        end,
    }
    rows[#rows + 1] = {
        text = _("Summary prompt"),
        callback = function()
            Modals.input(_("Summary prompt"), cfg.prompt, "", _("Save"),
                function(text)
                    mem("set", "prompt", tostring(text or ""))
                end, nil, true)
        end,
    }
    rows[#rows + 1] = {
        text = _("Restore default prompt"),
        icon = "refresh",
        callback = function()
            Modals.confirm(_("The summary prompt goes back to the default text."),
                _("Restore"), function()
                    mem("set", "prompt", mem("default_prompt") or "")
                end)
        end,
    }

    local title = _("Memory")
    if rec.text ~= "" then
        title = title .. " (" .. tostring(word_count) .. ")"
    end
    Modals.actions(title, rows)
end

function BookUI.rename_chat(app)
    local path = app and app.state and app.state.current_chat_path
    if not path then return end
    app:rename_chat(path, function()
        session().on_chat_changed(path, { kind = "mutation" })
    end)
end

-- === Pickers (native; the canvas sheets cannot be used over the reader) ===

function BookUI.choose_persona(app)
    local current = app.state.current_chat_persona_id
    local rows = {
        {
            text = _("None"),
            checked_func = function() return current == nil end,
            -- set_chat_persona already refreshes the book.
            callback = function() app:set_chat_persona(nil) end,
        },
    }
    local data = Storage.list_personas() or {}
    for _, p in ipairs(data.list or {}) do
        rows[#rows + 1] = {
            text = p.name or "?",
            checked_func = function() return current == p.id end,
            callback = function() app:set_chat_persona(p.id) end,
        }
    end
    Modals.actions(_("Select Persona"), rows)
end

function BookUI.choose_preset(app)
    local current = app.state.current_chat_preset_id
    local rows = {
        {
            text = _("None (connection defaults)"),
            checked_func = function() return current == nil end,
            -- set_chat_preset already refreshes the book.
            callback = function() app:set_chat_preset(nil) end,
        },
    }
    for _, p in ipairs(Storage.list_presets() or {}) do
        rows[#rows + 1] = {
            text = p.name or "?",
            checked_func = function() return current == p.id end,
            callback = function() app:set_chat_preset(p.id) end,
        }
    end
    Modals.actions(_("Select Preset"), rows)
end

function BookUI.choose_connection(app)
    local current = app.state.current_connection
    local rows = {}
    for _, conn in ipairs(Storage.list_connections() or {}) do
        rows[#rows + 1] = {
            text = conn.name .. " (" .. (conn.model_id or "?") .. ")",
            checked_func = function()
                return current and current.id == conn.id
            end,
            callback = function()
                if app.set_chat_connection then
                    app:set_chat_connection(conn)
                end
                session().on_chat_changed(app.state.current_chat_path, { kind = "mutation" })
            end,
        }
    end
    if #rows == 0 then
        toast(_("No API connections available."), 2)
        return
    end
    Modals.actions(_("Select API"), rows)
end

function BookUI.toggle_reasoning(app)
    -- The theme owns the flag (one writer, one setting). The app API also
    -- refreshes the open book, so no extra refresh is needed here.
    local value = not app:book_theme().show_reasoning
    app:set_book_theme_key("show_reasoning", value)
    toast(value and _("Reasoning shown in the book.") or _("Reasoning hidden in the book."), 2)
end

function BookUI.go_to_last(app)
    local ui = session().ui()
    if not ui or not ui.document then return end
    local Event = require("ui/event")
    pcall(function()
        ui:handleEvent(Event:new("GotoPage", ui.document:getPageCount()))
    end)
end

-- The cover is page 1 of the generated document, and the reader opens the
-- book at the last message (by design). Without this action the cover would
-- only exist for chats with no messages.
function BookUI.go_to_cover(app)
    local ui = session().ui()
    if not ui or not ui.document then return end
    local Event = require("ui/event")
    pcall(function()
        ui:handleEvent(Event:new("GotoPage", 1))
    end)
end

function BookUI.open_in_list(app)
    session().open_in_list()
end

-- The quick appearance dialog: the knobs that matter most, reachable while
-- the reader is on top (the canvas pages are not).
function BookUI.book_appearance(app)
    local Modals = require("ktui/modals")
    local _ = require("kt/core/i18n").t
    local theme = app:book_theme()
    local function pick(title, current, options, on_pick)
        local rows = {}
        for _oi, option in ipairs(options) do
            rows[#rows + 1] = {
                text = option.label,
                checked_func = function() return option.value == current end,
                callback = function() on_pick(option.value) end,
            }
        end
        Modals.actions(title, rows)
    end
    Modals.actions(_("Book appearance"), {
        {
            text = _("Theme"),
            callback = function()
                -- The looks of this chat (the per-chat override).
                local Storage = require("kt/files/storage")
                local BookTheme = require("kt/modes/book/theme")
                local rows = {
                    {
                        text = _("Follow the default"),
                        checked_func = function()
                            return not app.state.current_chat_book_theme_id
                                or app.state.current_chat_book_theme_id == ""
                        end,
                        callback = function() app:set_chat_book_theme("") end,
                    },
                }
                for _bi, builtin in ipairs(BookTheme.BUILTINS()) do
                    local id = builtin.id
                    rows[#rows + 1] = {
                        text = builtin.name,
                        checked_func = function() return app.state.current_chat_book_theme_id == id end,
                        callback = function() app:set_chat_book_theme(id) end,
                    }
                end
                for _ti, entry in ipairs(Storage.list_book_themes() or {}) do
                    local id = entry.id
                    rows[#rows + 1] = {
                        text = entry.name or "?",
                        checked_func = function() return app.state.current_chat_book_theme_id == id end,
                        callback = function() app:set_chat_book_theme(id) end,
                    }
                end
                Modals.actions(_("Theme"), rows)
            end,
        },
        {
            text = _("Font size"),
            callback = function()
                pick(_("Font size"), theme.font_size, {
                    { label = _("Follow the reader"), value = 0 },
                    { label = "20", value = 20 },
                    { label = "22", value = 22 },
                    { label = "24", value = 24 },
                    { label = "28", value = 28 },
                }, function(value) app:set_book_theme_key("font_size", value) end)
            end,
        },
        {
            text = _("Line spacing"),
            callback = function()
                pick(_("Line spacing"), theme.line_spacing, {
                    { label = _("Follow the reader"), value = 0 },
                    { label = "90", value = 90 },
                    { label = "100", value = 100 },
                    { label = "115", value = 115 },
                    { label = "130", value = 130 },
                }, function(value) app:set_book_theme_key("line_spacing", value) end)
            end,
        },
        {
            text = _("Margins"),
            callback = function()
                pick(_("Margins"), theme.margin, {
                    { label = _("Narrow"), value = "narrow" },
                    { label = _("Normal"), value = "normal" },
                    { label = _("Wide"), value = "wide" },
                }, function(value) app:set_book_theme_key("margin", value) end)
            end,
        },
        {
            text = _("Message titles"),
            callback = function()
                pick(_("Message titles"), theme.message_title, {
                    { label = _("Speaker"), value = "speaker" },
                    { label = _("Speaker and time"), value = "speaker_time" },
                    { label = _("Time"), value = "time" },
                    { label = _("Number"), value = "number" },
                    { label = _("None"), value = "none" },
                }, function(value) app:set_book_theme_key("message_title", value) end)
            end,
        },
        {
            text = _("Cover model"),
            callback = function()
                pick(_("Cover model"), theme.cover_model, {
                    { label = _("None"), value = "none" },
                    { label = _("Simple"), value = "simple" },
                    { label = _("Page"), value = "page" },
                    { label = _("Poster"), value = "poster" },
                    { label = _("Minimal"), value = "minimal" },
                }, function(value) app:set_book_theme_key("cover_model", value) end)
            end,
        },
        {
            text = _("Cover image"),
            callback = function()
                pick(_("Cover image"), theme.cover_image, {
                    { label = _("None"), value = "none" },
                    { label = _("Character"), value = "character" },
                    { label = _("Persona"), value = "persona" },
                    { label = _("Both"), value = "both" },
                    { label = _("Custom"), value = "custom" },
                }, function(value) app:set_book_theme_key("cover_image", value) end)
            end,
        },
        {
            text = _("Choose cover image…"),
            callback = function() app:choose_cover_image() end,
        },
        {
            text = _("Avatars"),
            callback = function()
                pick(_("Avatars"), theme.avatars, {
                    { label = _("None"), value = "none" },
                    { label = _("Small"), value = "small" },
                    { label = _("Large"), value = "large" },
                }, function(value) app:set_book_theme_key("avatars", value) end)
            end,
        },
        {
            text = theme.show_reasoning and label(app, "hide_reasoning", _("Hide reasoning"))
                or label(app, "show_reasoning", _("Show reasoning")),
            callback = function()
                app:set_book_theme_key("show_reasoning", not theme.show_reasoning)
            end,
        },

        {
            text = theme.colophon and _("Hide colophon") or _("Show colophon"),
            callback = function()
                app:set_book_theme_key("colophon", not theme.colophon)
            end,
        },
        {
            text = _("Full settings"),
            callback = function()
                -- The canvas pages live under the reader: close the book first.
                app:close_book_reader()
                app:navigate("settings_appearance", { appearance_tab = "book",
                    in_chat_context = app.state.current_chat_path ~= nil })
            end,
        },
    })
end

-- === Global actions dialog (the "Menu do livro" link / colophon) ===

-- The Memory row is the bundled extension's: no extension, no row (the same
-- rule the canvas Chat Options list follows, which only lists loaded ones).
local function memory_available()
    return require("kt/platform/extensions").service("memory", 1) ~= nil
end

-- Leave the reader for a screen only the canvas has, then open it.
local function in_list(open)
    session().open_in_list(open)
end

-- The conversation menu over the reader, laid out like the one in the list
-- view: five quick actions, who and how, what belongs to this conversation,
-- and the rest one level down.
function BookUI.global_actions(app)
    if not app then return end
    local st = app.state or {}
    local title = label(app, "book_actions_title", _("Book actions"))

    local function submenu(text, icon, items)
        return { text = text .. " ›", icon = icon, submenu = items,
            callback = function() Modals.actions(text, items) end }
    end
    local function row(key, default, icon, callback)
        return { text = label(app, key, default), icon = icon, callback = callback }
    end

    local rows = {}
    if st.is_generating then
        rows[#rows + 1] = { text = _("Stop generating"), icon = "times",
            callback = function() BookUI.stop_generation(app) end }
    end
    -- Without the action bar the writing actions live here.
    if app:book_theme().bar == false or session().bar_collapsed() then
        rows[#rows + 1] = row("write_next", _("Write next message"), "edit",
            function() BookUI.write_next(app) end)
        rows[#rows + 1] = row("continue_last", _("Continue last reply"), "forward",
            function() BookUI.continue_last(app) end)
        rows[#rows + 1] = row("regenerate", _("Regenerate last reply"), "refresh",
            function() BookUI.regenerate_last(app) end)
    end
    rows[#rows + 1] = { buttons = {
        { text = _("New"), callback = function()
            in_list(function()
                -- Same rule as the list menu: a group starts its own chat.
                if st.current_group then
                    require("kt/app/groups").new_chat(app, st.current_group)
                    return
                end
                app:start_new_chat(st.current_character_file, st.current_character)
            end)
        end },
        { text = _("History"), callback = function()
            in_list(function() app:show_past_chats() end)
        end },
        { text = _("Context"), callback = function() app:show_context_inspector() end },
        { text = _("Branch"), enabled = #(st.messages or {}) > 0, callback = function()
            app:branch_from(#(st.messages or {}))
        end },
        { text = label(app, "impersonate", _("Impersonate")), callback = function() app:impersonate() end },
    } }

    local function named(text, value)
        return value and value ~= "" and (text .. ": " .. value) or text
    end
    local connection = st.current_connection
    local persona = app._active_persona and app:_active_persona()
    local preset = app.active_preset and app:active_preset()
    rows[#rows + 1] = { text = named(label(app, "api", _("API connection")),
        connection and (connection.name or connection.model_id)), icon = "plug",
        callback = function() BookUI.choose_connection(app) end }
    rows[#rows + 1] = { text = named(label(app, "persona", _("Persona")), persona and persona.name),
        icon = "user", callback = function() BookUI.choose_persona(app) end }
    rows[#rows + 1] = { text = named(label(app, "preset", _("Preset")), preset and preset.name),
        icon = "sliders", callback = function() BookUI.choose_preset(app) end }

    local Extensions = require("kt/platform/extensions")
    local extension_rows = {}
    for _i, action in ipairs(Extensions.actions("chat_menu", { path = st.current_chat_path })) do
        -- Memory has a native dialog in the notes below.
        if action.owner ~= "memory" then
            local item = { text = action.label, callback = action.on_tap }
            if action.section == "top" then rows[#rows + 1] = item
            else extension_rows[#extension_rows + 1] = item end
        end
    end
    for _i, screen in ipairs(Extensions.screens("chat_menu")) do
        if screen.owner ~= "memory" then
            extension_rows[#extension_rows + 1] = { text = screen.title,
                callback = function() app:show_extension_screen(screen.id) end }
        end
    end

    local notes = {
        row("authors_note", _("Author's Note"), "edit", function() BookUI.authors_note(app) end),
        row("system_note", _("Add System Note"), "info-circle", function() app:add_system_note() end),
        row("quick_reply", _("Quick Reply"), "bolt", function() BookUI.quick_replies(app) end),
    }
    if memory_available() then
        notes[#notes + 1] = row("memory", _("Memory"), "bookmark", function() BookUI.memory(app) end)
    end
    if #(st.messages or {}) > 0 then
        rows[#rows + 1] = { text = _("Find in this chat"), icon = "search",
            callback = function() app:search_chat() end }
    end
    rows[#rows + 1] = { icon = "image", callback = function() app:toggle_attachment() end,
        text = st.pending_image and _("Remove the attached picture") or _("Attach a picture") }
    if st.current_group then
        rows[#rows + 1] = { text = _("Who speaks now"), icon = "user",
            callback = function() require("kt/app/groups").choose_speaker(app) end }
    end
    local main_chat = st.current_chat_path and app.session and app:session():main_chat_path()
    if main_chat then
        rows[#rows + 1] = { text = _("Back to the main chat"), icon = "back",
            callback = function() app:switch_chat(main_chat) end }
    end
    rows[#rows + 1] = submenu(_("Notes and replies"), "edit", notes)

    local show_reasoning = app:book_theme().show_reasoning
    rows[#rows + 1] = submenu(_("Appearance and reading"), "eye", {
        row("book_appearance", _("Book appearance"), "sliders", function() BookUI.book_appearance(app) end),
        { text = show_reasoning and label(app, "hide_reasoning", _("Hide reasoning"))
              or label(app, "show_reasoning", _("Show reasoning")),
          icon = "eye", callback = function() BookUI.toggle_reasoning(app) end },
        row("go_last", _("Go to last message"), "arrow-down", function() BookUI.go_to_last(app) end),
        row("go_cover", _("Go to the cover"), "chev-up", function() BookUI.go_to_cover(app) end),
        row("open_list", _("Open in list view"), "list", function() BookUI.open_in_list(app) end),
    })
    if #extension_rows > 0 then
        rows[#rows + 1] = submenu(_("Extensions"), "plug", extension_rows)
    end
    rows[#rows + 1] = submenu(_("More…"), "file", {
        row("rename", _("Rename Chat"), "edit", function() BookUI.rename_chat(app) end),
        row("export_chat", _("Export Chat"), "upload", function() app:export_chat() end),
        row("export_txt", _("Export TXT"), "file", function() app:export_chat_txt() end),
        row("close_book", _("Close book"), "back", function() session().close() end),
    })
    Modals.actions(title, rows, { wrap_shortcuts = true })
end

-- === End of book ===

function BookUI.end_of_book(app)
    local rows = {
        {
            text = label(app, "write_next", _("Write next message")),
            icon = "edit",
            callback = function() BookUI.write_next(app) end,
        },
        {
            text = label(app, "quick_reply", _("Quick Reply")),
            icon = "bolt",
            callback = function() BookUI.quick_replies(app) end,
        },
        {
            text = label(app, "continue_last", _("Continue last reply")),
            icon = "forward",
            callback = function() BookUI.continue_last(app) end,
        },
        {
            text = label(app, "close_book", _("Close book")),
            icon = "back",
            callback = function() session().close() end,
        },
    }
    Modals.actions(label(app, "end_of_chat", _("End of chat")), rows)
end

-- === Reader main menu ===

local function menu_item(text, callback, icon)
    return {
        text = text,
        keep_menu_open = false,
        callback = function()
            UIManager:nextTick(callback)
        end,
    }
end

function BookUI.add_to_main_menu(menu_items)
    local app = session().app()
    if not app then return end

    menu_items.kotavern_book = {
        text = _("KOTavern"),
        sorting_hint = "tools",
        sub_item_table_func = function()
            local busy = app.state and app.state.is_generating
            local items = {
                menu_item(_("Write next message"), function() BookUI.write_next(app) end),
                menu_item(_("Quick Reply"), function() BookUI.quick_replies(app) end),
                menu_item(_("Continue last reply"), function() BookUI.continue_last(app) end),
                menu_item(_("Regenerate last reply"), function() BookUI.regenerate_last(app) end),
            }
            if app:book_theme().bar ~= false then
                items[#items + 1] = menu_item(session().bar_collapsed() and _("Show action bar") or _("Hide action bar"),
                    session().toggle_bar)
            end
            if busy then
                items[#items + 1] = menu_item(_("Stop generating"),
                    function() BookUI.stop_generation(app) end)
            end
            items[#items + 1] = menu_item(_("Go to last message"),
                function() BookUI.go_to_last(app) end)
            items[#items + 1] = {
                text = label(app, "show_reasoning", _("Show reasoning")),
                checked_func = function()
                    return app:book_theme().show_reasoning
                end,
                keep_menu_open = false,
                callback = function()
                    UIManager:nextTick(function()
                        BookUI.toggle_reasoning(app)
                    end)
                end,
            }
            items[#items + 1] = menu_item(_("Book appearance"), function()
                BookUI.book_appearance(app)
            end)
            items[#items + 1] = menu_item(_("Context Inspector"),
                function() app:show_context_inspector() end)
            items[#items + 1] = menu_item(_("Author's Note"),
                function() BookUI.authors_note(app) end)
            if memory_available() then
                items[#items + 1] = menu_item(_("Memory"),
                    function() BookUI.memory(app) end)
            end
            items[#items + 1] = menu_item(_("Add System Note"),
                function() app:add_system_note() end)
            items[#items + 1] = menu_item(_("Impersonate"),
                function() app:impersonate() end)
            items[#items + 1] = menu_item(_("Persona"),
                function() BookUI.choose_persona(app) end)
            items[#items + 1] = menu_item(_("Preset"),
                function() BookUI.choose_preset(app) end)
            items[#items + 1] = menu_item(_("API connection"),
                function() BookUI.choose_connection(app) end)
            items[#items + 1] = menu_item(_("Rename Chat"),
                function() BookUI.rename_chat(app) end)
            items[#items + 1] = menu_item(_("Export Chat"),
                function() app:export_chat() end)
            items[#items + 1] = menu_item(_("Export TXT"),
                function() app:export_chat_txt() end)
            items[#items + 1] = menu_item(_("Open in list view"),
                function() BookUI.open_in_list(app) end)
            items[#items + 1] = menu_item(_("Close book"),
                function() session().close() end)
            return items
        end,
    }
end

return BookUI
