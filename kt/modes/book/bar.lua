-- The action bar of the Book mode: a strip above the reader's footer with
-- Write · ‹ Another › · Continue · Menu and a status line. It is drawn as a
-- ReaderView module and takes its taps through touch zones, so everything else
-- of the reader keeps working. Only the live book reserves its height.

local _ = require("kt/core/i18n").t

local Bar = {}

local MODULE = "kotavern_book_bar"
local ZONE = "kotavern_book_bar_tap"
-- Reader zones the bar wins over, only inside its own area.
local OVERRIDES = {
    "kotavern_book_tap", "tap_link", "tap_forward", "tap_backward", "readerfooter_tap",
    "readermenu_tap", "readermenu_ext_tap", "readerhighlight_tap", "readerconfigmenu_tap", "readerconfigmenu_ext_tap",
}

-- Heights in design units (scaled by the screen).
local STATUS, CELLS, RULE = 26, 56, 6

local function collapsed() return require("kt/modes/book/session").bar_collapsed() end

function Bar.height()
    local Screen = require("device").screen
    -- An experimental theme may size its own bar (see chrome.lua).
    local units = require("kt/modes/book/chrome").bar_height_units(collapsed())
    return Screen:scaleBySize(units or (STATUS + CELLS + RULE))
end

-- Horizontal cells for a bar `w` wide: four quarters, the second one split in
-- previous / another / next.
function Bar.layout(w, h)
    local quarter = math.floor(w / 4)
    local side = math.floor(quarter * 0.28)
    local cells = {}
    local function add(id, x, cw) cells[#cells + 1] = { id = id, x = x, w = cw } end
    add("write", 0, quarter)
    add("previous", quarter, side)
    add("another", quarter + side, quarter - side * 2)
    add("next", quarter * 2 - side, side)
    add("continue", quarter * 2, quarter)
    add("menu", quarter * 3, w - quarter * 3)
    return { w = w, h = h, cells = cells }
end

local function last_message(app)
    local messages = app.state.messages or {}
    return messages[#messages], #messages
end

-- Left: which version of the reply is shown. Right: the page.
function Bar.status(app, page, pages)
    local msg = last_message(app)
    local left = ""
    if msg and msg.role == "assistant" and type(msg.swipes) == "table" and #msg.swipes > 1 then
        left = _("reply %d of %d"):format(tonumber(msg.swipe_id) or 1, #msg.swipes)
    end
    return require("kt/platform/ext_tasks").indicator(app.state.current_chat_path) or left, _("page %d of %d"):format(page or 1, pages or 1)
end

function Bar.run(app, id)
    local busy = app.state.is_generating
    if id == "bar_toggle" then
        return require("kt/modes/book/session").toggle_bar()
    end
    if id == "menu" then
        require("kt/modes/book/ui").global_actions(app)
        return
    end
    if id == "write" then
        if busy then app:stop_generation() else app:send_message() end
        return
    end
    if busy then return end
    if id == "impersonate" then
        if not app.state.extension_session then app:impersonate() end
        return
    end
    local msg, index = last_message(app)
    if id == "previous" then
        if msg then app:cycle_swipe(index, -1) end
    elseif id == "next" then
        if msg then app:cycle_swipe(index, 1) end
    elseif id == "another" then
        app:regenerate_last()
    elseif id == "continue" then
        if not msg then
            app:send_message()
        elseif msg.role == "assistant" then
            app:continue_message(index)
        else
            app:generate_reply()
        end
    end
end

function Bar.footer_height(ui)
    local view = ui and ui.view
    local footer = view and view.footer
    return view and view.footer_visible and footer and footer:getHeight() or 0
end

-- Screen rectangle of the bar.
function Bar.region(ui)
    local Geom = require("ui/geometry")
    local Screen = require("device").screen
    local h = Bar.height()
    return Geom:new{ x = 0, y = Screen:getHeight() - Bar.footer_height(ui) - h,
        w = Screen:getWidth(), h = h }
end

-- The translated default label of an action (what the native bar shows).
local function default_label(id, busy)
    local labels = {
        bar_toggle = collapsed() and "▴" or "▾",
        write = busy and ("■ " .. _("Stop")) or _("Write"),
        previous = "‹", another = _("Another"), next = "›",
        impersonate = _("Impersonate"), continue = _("Continue"), menu = _("Menu") .. " ≡",
    }
    return labels[id]
end

-- A theme's own bar: record it and keep the recording for the taps. Returns
-- true when it painted; false keeps the native bar for this paint.
local function paint_themed(ui, app, bb)
    local Chrome = require("kt/modes/book/chrome")
    local holder = Chrome.holder("bar")
    ui._kt_bar_rec = nil
    if not holder or (collapsed() and not holder.collapsible) then return false end
    local Screen = require("device").screen
    local r = Bar.region(ui)
    local page, pages = ui.document:getCurrentPage(), ui.document:getPageCount()
    local left, right = Bar.status(app, page, pages)
    local msg = last_message(app)
    local swipe
    if msg and msg.role == "assistant" and type(msg.swipes) == "table" and #msg.swipes > 1 then
        swipe = { n = tonumber(msg.swipe_id) or 1, of = #msg.swipes }
    end
    local busy = app.state.is_generating == true
    -- Give older themes a small host-owned toggle beside their layout.
    local compact = collapsed()
    local gutter = not compact and holder.needs_gutter and Screen:scaleBySize(40) or 0
    local spec = {
        collapsed = compact, w = r.w - gutter, h = r.h, landscape = Screen:getWidth() > Screen:getHeight(),
        busy = busy, page = page, pages = pages, swipe = swipe,
        status_left = left, status_right = right, facts = Chrome.facts(app),
        enabled = function(id)
            if id == "impersonate" and app.state.extension_session then return false end
            return not busy or id == "write" or id == "menu" or id == "bar_toggle"
        end,
        label = function(id) return default_label(id, busy) end,
    }
    local rec = Chrome.record("bar", holder, spec)
    if not rec then return false end
    if not compact then
        -- Old themes may start from defaults then replace all their areas.
        -- Only allocate the fallback gutter if the actual layout has no toggle.
        local needed = not rec.has_toggle
        if needed ~= (gutter > 0) then
            holder.needs_gutter = needed
            gutter = needed and Screen:scaleBySize(40) or 0
            spec.w = r.w - gutter
            rec = Chrome.record("bar", holder, spec)
            if not rec then return false end
        end
    end
    ui._kt_bar_rec = rec
    bb:paintRect(r.x, r.y, r.w, r.h, require("ffi/blitbuffer").COLOR_WHITE)
    Chrome.paint(bb, rec, r.x, r.y)
    if gutter > 0 and not rec.has_toggle then
        local w = rec.w
        local widget = require("ui/widget/textwidget"):new{
            text = default_label("bar_toggle"), face = require("ui/font"):getFace("cfont", 18) }
        local size = widget:getSize()
        widget:paintTo(bb, r.x + w + math.floor((gutter - size.w)/2), r.y + math.floor((r.h - size.h)/2))
        widget:free()
        rec.actions[#rec.actions + 1] = { id = "bar_toggle", x = w, y = 0, w = gutter, h = r.h }
    end
    return true
end

local function paint(ui, app, bb)
    if Bar.height() <= 0 then ui._kt_bar_rec = nil; return end
    if paint_themed(ui, app, bb) then return end
    local Blitbuffer = require("ffi/blitbuffer")
    local TextWidget = require("ui/widget/textwidget")
    local Font = require("ui/font")
    local Screen = require("device").screen
    local black, white = Blitbuffer.COLOR_BLACK, Blitbuffer.COLOR_WHITE
    local r = Bar.region(ui)
    local line = math.max(1, Screen:scaleBySize(1))
    local small, face = Font:getFace("cfont", 15), Font:getFace("cfont", 18)

    local function text(str, f, bold, color, x, y, w, h, align)
        local widget = TextWidget:new{ text = str, face = f, bold = bold, fgcolor = color, max_width = w }
        local size = widget:getSize()
        local tx = x
        if align == "center" then tx = x + math.floor((w - size.w) / 2)
        elseif align == "right" then tx = x + w - size.w end
        widget:paintTo(bb, tx, y + math.floor((h - size.h) / 2))
        widget:free()
    end

    bb:paintRect(r.x, r.y, r.w, r.h, white)
    bb:paintRect(r.x, r.y, r.w, line, black)
    if collapsed() then
        local activity = require("kt/platform/ext_tasks").indicator(app.state.current_chat_path)
        if activity then
            local pad = Screen:scaleBySize(20)
            text(activity, small, false, black, r.x + pad, r.y, math.max(1, r.w/2 - 2*pad), r.h)
        end
        text(default_label("bar_toggle"), face, true, black, r.x, r.y, r.w, r.h, "center")
        return
    end
    bb:paintRect(r.x, r.y + line * 3, r.w, line, black)

    local pad = Screen:scaleBySize(20)
    local status_y = r.y + Screen:scaleBySize(RULE)
    local status_h = Screen:scaleBySize(STATUS)
    text(default_label("bar_toggle"), small, true, black, r.x, status_y, r.w, status_h, "center")
    local page = ui.document:getCurrentPage()
    local left, right = Bar.status(app, page, ui.document:getPageCount())
    if left ~= "" then text(left, small, false, black, r.x + pad, status_y, r.w / 2, status_h) end
    text(right, small, false, black, r.x + r.w / 2, status_y, math.floor(r.w / 2) - pad, status_h, "right")

    local cy = status_y + status_h
    local ch = r.y + r.h - cy
    bb:paintRect(r.x, cy, r.w, line, black)
    local busy = app.state.is_generating
    local labels = {
        write = busy and ("■ " .. _("Stop")) or _("Write"),
        previous = "‹", another = _("Another"), next = "›",
        continue = _("Continue"), menu = _("Menu") .. " ≡",
    }
    for _i, cell in ipairs(Bar.layout(r.w, r.h).cells) do
        local primary = cell.id == "write"
        local enabled = not busy or cell.id == "write" or cell.id == "menu"
        if primary then bb:paintRect(r.x + cell.x, cy, cell.w, ch, black) end
        if cell.id == "previous" or cell.id == "continue" or cell.id == "menu" then
            bb:paintRect(r.x + cell.x, cy, line, ch, black)
        end
        text(labels[cell.id], face, primary,
            primary and white or (enabled and black or Blitbuffer.COLOR_DARK_GRAY),
            r.x + cell.x, cy, cell.w, ch, "center")
    end
end

-- Attach to a reader showing the generated book.
function Bar.install(ui, app)
    if not (ui and ui.view and ui.view.registerViewModule and ui.registerTouchZones) then return end
    ui.view:registerViewModule(MODULE, { paintTo = function(_self, bb) paint(ui, app, bb) end })
    -- Keep a single zone across rotations and reflows. Outside the currently
    -- painted strip it declines the gesture, including native footer taps.
    ui:registerTouchZones({ {
        id = ZONE, ges = "tap", overrides = OVERRIDES,
        screen_zone = { ratio_x = 0, ratio_y = 0, ratio_w = 1, ratio_h = 1 },
        handler = function(ges)
            local r = Bar.region(ui)
            local x, y = ges.pos.x - r.x, ges.pos.y - r.y
            if x < 0 or y < 0 or x >= r.w or y >= r.h then return false end
            local rec = ui._kt_bar_rec
            if rec then
                local id = require("kt/modes/book/chrome").hit(rec, x, y)
                if id then Bar.run(app, id) end
            elseif collapsed() then
                Bar.run(app, "bar_toggle")
            elseif y < require("device").screen:scaleBySize(STATUS + RULE) then
                if x >= r.w / 3 and x < r.w * 2 / 3 then Bar.run(app, "bar_toggle") end
            else
                for _, cell in ipairs(Bar.layout(r.w, r.h).cells) do
                    if x >= cell.x and x < cell.x + cell.w then Bar.run(app, cell.id); break end
                end
            end
            return true
        end,
    } })
    -- The native bottom margin and the footer are computed by ReaderTypeset.
    -- Add our strip at that final pixel boundary, not to its configurable
    -- margins (the latter are shown by the menus and persisted by KOReader).
    local doc = ui.document
    local original = doc.setPageMargins
    ui._kt_document_margin = rawget(doc, "setPageMargins")
    local function with_reserve(document, left, top, right, bottom)
        if not ui._kt_bar_margin then return original(document, left, top, right, bottom) end
        local reserve = Bar.height()
        if reserve > 0 then
            reserve = reserve + require("device").screen:scaleBySize(4)
            if ui.view.footer and ui.view.footer.reclaim_height then
                reserve = reserve + Bar.footer_height(ui)
            end
        end
        return original(document, left, top, right, bottom + reserve)
    end
    ui._kt_bar_margin = with_reserve
    doc.setPageMargins = with_reserve
    Bar.reflow(ui)
end

-- ReaderUI releases its document before CloseWidget. Restore the instance
-- method on CloseDocument, including when the registry still holds the book.
function Bar.detach_margin(ui)
    if not ui._kt_bar_margin then return end
    if ui.document and rawget(ui.document, "setPageMargins") == ui._kt_bar_margin then
        ui.document.setPageMargins = ui._kt_document_margin
    end
    ui._kt_bar_margin, ui._kt_document_margin = nil, nil
end

-- SetPageMargins invokes ReaderRolling's anchored reflow; no HTML rebuild,
-- reader reopen, doc-settings mutation, or conversion from a page number.
function Bar.reflow(ui)
    ui._kt_bar_rec = nil
    if ui.typeset and ui.typeset.unscaled_margins then
        ui.typeset:onSetPageMargins(ui.typeset.unscaled_margins)
    end
    require("kt/modes/book/ui").hud_reposition(ui)
    require("ui/uimanager"):setDirty(ui, "partial")
end

function Bar.uninstall(ui)
    if not ui then return end
    if ui.view and ui.view.view_modules and ui.view.view_modules[MODULE] then
        ui.view.view_modules[MODULE] = nil
        Bar.detach_margin(ui)
    end
    if ui.unRegisterTouchZones then
        pcall(ui.unRegisterTouchZones, ui, { { id = ZONE, overrides = OVERRIDES } })
    end
end

-- Repaint after the conversation or the generation state changed.
function Bar.refresh(ui)
    if not ui or not ui.view or not ui.view.view_modules or not ui.view.view_modules[MODULE] then return end
    require("ui/uimanager"):setDirty(ui, "ui", Bar.region(ui))
end

return Bar
