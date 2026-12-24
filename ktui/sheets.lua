-- Canvas action sheets: bottom-sheet menus, pickers and confirmations.
-- Replaces the KOReader stock ButtonDialog/ConfirmBox so every menu in the
-- app shares the canvas look. Text input keeps using KOReader widgets
-- (the keyboard comes for free).
--
-- Sheet state lives in app.state.sheet; AppView.paintTo draws it LAST (over
-- header/nav) and its hitboxes are registered last, so they win every tap.

local P = require("ktui/primitives")
local Theme = require("ktui/theme")
local Icons = require("ktui/icons")
local Geom = require("ktui/geom")
local Widgets = require("ktui/widgets")
local Kit = require("ktui/kit")
local Thumbs = require("ktui/thumbs")
local UIManager = require("ui/uimanager")
local Device = require("device")
local Blitbuffer = require("ffi/blitbuffer")
local _ = require("kt/core/i18n").t

local Sheets = {}

-- Compositor snapshot for open/close without repainting the page: opening a
-- sheet used to run a full paintTo (every message/card re-measured) plus a
-- full-screen EPDC wave, which is the "takes a while on e-ink" report. The
-- page pixels are already composed on Screen.bb, so show() photographs them,
-- paints scrim+panel over, and close() blits back - zero Lua paint, zero
-- flash, one EPDC wave each way. ~1 screen BB transient (~1.5MB BB8).
local snap_bb = nil

local function free_snap()
    if snap_bb then
        pcall(function() snap_bb:free() end)
        snap_bb = nil
    end
end

-- Drop the snapshot: any full paint makes it stale (action taps repaint,
-- scroll repaints, navigation). Called from AppView:paintTo and App:close.
function Sheets.drop_snapshot()
    free_snap()
end

-- True when our view is the topmost window: only then is Screen.bb known to
-- hold exactly our last paint (a dialog/modal on top would be photographed
-- instead and restored as a ghost later - those cases use the repaint path).
local function top_is_view(app)
    local view = app and app.view
    if not view then return false end
    local stack = UIManager._window_stack
    if type(stack) ~= "table" or #stack == 0 then return false end
    for i = #stack, 1, -1 do
        local w = stack[i] and stack[i].widget
        if w == view then return true end
        if w then return false end
    end
    return false
end

function Sheets.active(app)
    return app.state.sheet ~= nil
end

-- opts: title, text (optional message), on_close,
--   header = { title, subtitle, image } (a card instead of the plain title),
--   quick = { { label, icon, on_tap, enabled } } (a row of up to five),
--   actions = { { label, sublabel, value, chevron, on_tap, enabled, danger,
--   checked } | { header = true, label } }
-- Page scroll invariant: show() saves the current page scroll and zeroes it
-- (the sheet paints over a scrubbed screen); close() restores the exact
-- saved position when still on the same page (ST parity: menus never move
-- the reading position). confirm() never touches the page scroll.
function Sheets.show(app, opts, no_snapshot)
    local view = app.view
    local saved = nil
    if view and view.app and view.app.state then
        local key = view.app:scroll_key()
        saved = { key = key, value = view.app.state.scroll[key] or 0 }
        -- Nested sheet (Options -> Select Persona): the page scroll is
        -- ALREADY zeroed by the outer sheet, so saving "current" here would
        -- snapshot 0 and close() would restore top-of-page. Carry the outer
        -- sheet's position instead (same page key only).
        local prev = app.state.sheet
        if prev and prev._saved_scroll and prev._saved_scroll.key == key then
            saved = prev._saved_scroll
        end
    end
    app.state.sheet = {
        title = opts.title,
        header = opts.header,
        quick = opts.quick,
        text = opts.text,
        actions = opts.actions or {},
        on_close = opts.on_close,
        scroll = 0,
        _saved_scroll = saved,
    }
    -- Drop the page scroll offset: the sheet opens over a scrubbed screen
    -- (no ghost content under the scrim).
    if saved then
        view.app.state.scroll[saved.key] = 0
    end
    -- Fast path: photograph the composed page and paint over it (no page
    -- repaint at all). Falls back to a full refresh when anything covers us.
    if not no_snapshot and top_is_view(app) then
        free_snap()
        local m = Theme.metrics()
        local ok, shot = pcall(function()
            local bb = Blitbuffer.new(m.screen_w, m.screen_h, Blitbuffer.TYPE_BB8)
            bb:blitFrom(Device.screen.bb, 0, 0, 0, 0, m.screen_w, m.screen_h)
            return bb
        end)
        if ok and shot then
            snap_bb = shot
            Sheets.draw(view, Device.screen.bb)
            UIManager:setDirty(nil, "ui")
            return
        end
        free_snap()
    end
    if view then view:refresh() end
end

-- opts: title, text, ok_label (default "Confirm"), cancel_label,
--       danger (ok button emphasized), on_ok
function Sheets.confirm(app, opts)
    app.state.sheet = {
        title = opts.title,
        text = opts.text,
        confirm = true,
        ok_label = opts.ok_label or _("Confirm"),
        cancel_label = opts.cancel_label or _("Cancel"),
        danger = opts.danger,
        on_ok = opts.on_ok,
        scroll = 0,
    }
    app.view:refresh()
end

function Sheets.close(app)
    local sheet = app.state.sheet
    app.state.sheet = nil
    -- Restore the exact pre-sheet scroll position, but only when still on
    -- the same page (an action may have navigated elsewhere - each page owns
    -- its scroll key). The next paint clamps stale values to max_scroll.
    local saved = sheet and sheet._saved_scroll
    if saved and app.state and app.state.scroll
        and type(app.scroll_key) == "function"
        and app:scroll_key() == saved.key then
        app.state.scroll[saved.key] = saved.value
    end
    if sheet and sheet.on_close then
        sheet.on_close()
    end
    -- ALWAYS repaint the view on close. The old fast path blitted the
    -- pre-sheet snapshot straight into Screen.bb and only queued a waveform
    -- (UIManager:setDirty(nil, ...) marks NO widget dirty and queues just
    -- the wave): the view kept the sheet's hitboxes ("tapping Cancel left
    -- ghost menu actions alive") and the blit silently misaligned on real
    -- devices (snapshot BB type/rotation vs Screen.bb - pcall swallows it),
    -- leaving the scrim ghost the dashboard reported. One full "ui"
    -- repaint owns both: the page repaints at its restored scroll and the
    -- sheet's hits die with the paint that erased them. The snapshot still
    -- pays off on open (one wave, no page repaint).
    app.view:refresh()
end

-- Scroll the sheet's action list (kept separate from page scroll).
function Sheets.scroll_by(app, delta)
    local sheet = app.state.sheet
    if not sheet then return false end
    local max = sheet._max_scroll or 0
    local new = math.max(0, math.min((sheet.scroll or 0) + delta, max))
    if new == (sheet.scroll or 0) then return false end
    sheet.scroll = new
    -- Regional repaint: only the panel's rows moved; the page and scrim are
    -- untouched, so a full-dim refresh would repaint identical pixels.
    local rect = Sheets.panel_rect(app)
    if rect then
        app.view:refresh(nil, rect)
    else
        app.view:refresh()
    end
    return true
end

local function head_h(sheet)
    if sheet and sheet.header then
        return math.max(Kit.u(100), Theme.line_h("name") + Theme.line_h("support") + Kit.u(30))
    end
    return math.max(Kit.u(60), Theme.line_h("heading") + Kit.u(24))
end

local function quick_h(sheet)
    if sheet and sheet.quick and #sheet.quick > 0 then
        return math.max(Kit.u(92), Theme.line_h("support") + Kit.u(58))
    end
    return 0
end

-- Compute panel geometry (shared by draw and gesture handlers).
local function panel_geom(view)
    local m = Theme.metrics()
    local sw, sh = m.screen_w, m.screen_h
    local sheet = view.app.state.sheet
    -- Two-line rows (label + sublabel) need a taller slot: a single-line
    -- row_h makes every sublabel overflow into the next row.
    local has_sublabel = false
    if sheet and type(sheet.actions) == "table" then
        for _i, a in ipairs(sheet.actions) do
            if a.sublabel then has_sublabel = true break end
        end
    end
    local row_h
    if has_sublabel then
        row_h = math.max(Kit.u(60), Theme.line_h("control_bold")
            + Theme.line_h("support") + Kit.u(14))
    else
        row_h = math.max(Kit.u(54), Theme.line_h("control_bold") + Kit.u(20))
    end
    local pad = Kit.pad()
    local max_h = sh - m.titlebar_h - Kit.u(10)

    local body_h = Kit.double_rule_h() + head_h(sheet)
    if sheet and sheet.confirm then
        -- Reserve the REAL painted height (TextBoxWidget paints ~1px/line
        -- taller than the nominal lines*line_h): the nominal budget let long
        -- confirm text creep into the Cancel/OK row.
        local text_h = (sheet.text and sheet.text ~= "")
            and P.paragraph_height(sheet.text, sw - pad * 2, "default") or 0
        body_h = body_h + (text_h > 0 and (text_h + Kit.u(12)) or 0)
            + Theme.btn_h() + Kit.u(18)
    else
        body_h = body_h + quick_h(sheet) + (sheet and #sheet.actions or 0) * row_h + Kit.u(10)
    end

    local ph = math.min(body_h, max_h)
    return 0, sh - ph, sw, ph, row_h, head_h(sheet), pad, max_h
end

-- Top edge of the sheet panel (for the swipe-down-to-close gesture).
function Sheets.panel_top(app)
    local view = app.view
    if not view then return nil end
    local _, py = panel_geom(view)
    return py
end

-- Full panel rectangle: the modal tap policy in AppView:onTapKotavern only
-- lets taps inside this rect reach sheet controls, and scroll_by scopes its
-- regional repaint to it.
function Sheets.panel_rect(app)
    local view = app.view
    if not view then return nil end
    local px, py, pw, ph = panel_geom(view)
    return { x = px, y = py, w = pw, h = ph }
end

-- Mini scrollbar affordance (display-only; swipe/wheel already scroll): slim
-- track at the panel's right edge with a proportional thumb, so cut content
-- reads as "more below". Shared by all sheet action lists.
local function paint_scrollbar(bb, px, pw, pad, list_top, list_bottom,
    scroll, max_scroll)
    if max_scroll <= 0 then return end
    local band_h = list_bottom - list_top
    if band_h <= 0 then return end
    -- In the right margin, clear of the rows.
    local track_x = px + pw - pad + Kit.u(9)
    local track_w = Theme.scale(7)
    P.rect(bb, track_x, list_top, track_w, band_h, Theme.soft)
    local total = max_scroll + band_h
    local thumb_h = math.max(Theme.scale(12),
        math.floor(band_h * band_h / math.max(1, total)))
    thumb_h = math.min(band_h, thumb_h)
    local travel = band_h - thumb_h
    local thumb_y = list_top
        + (travel > 0 and math.floor(travel * scroll / max_scroll) or 0)
    P.rect(bb, track_x, thumb_y, track_w, thumb_h, Theme.ink)
end

function Sheets.draw(view, bb)
    local app = view.app
    local sheet = app.state.sheet
    if not sheet then return end

    local m = Theme.metrics()
    local px, py, pw, ph, row_h, title_h, pad = panel_geom(view)

    -- Scrim the whole screen (page + chrome are already painted underneath).
    P.scrim(bb, 0, 0, m.screen_w, m.screen_h, 0.3)

    -- Tap-anywhere-to-dismiss (registered FIRST inside the sheet, so panel
    -- hits registered after it are checked before it).
    P.hit(view, 0, 0, m.screen_w, m.screen_h, function() Sheets.close(app) end, "sheet:dismiss")

    -- Panel: a double rule separates it from the page.
    P.rect(bb, px, py, pw, ph, Theme.bg)
    local cy = py + Kit.double_rule(bb, px, py, pw)

    local close_w = sheet.confirm and 0 or Kit.u(56)
    local text_w = pw - pad * 2 - close_w
    if sheet.header then
        local head = sheet.header
        local iw, ih = Kit.u(56), math.min(Kit.u(68), title_h - Kit.u(20))
        local tx = px + pad
        local iy = cy + math.floor((title_h - ih) / 2)
        local drawn = false
        if head.image and head.image:lower():match("%.png$") then
            local thumb = Thumbs.ensure(head.image, app)
            drawn = thumb and P.image(bb, thumb, tx, iy, iw, ih, { cover = true })
        end
        if not drawn then
            P.rect(bb, tx, iy, iw, ih, Theme.soft)
            P.center_text_box(bb, Widgets.first_glyph(head.title or "?"):upper(), tx, iy, iw, ih, "name")
        end
        P.stroke(bb, tx, iy, iw, ih, math.max(1, Kit.u(1)), Theme.ink)
        tx = tx + iw + Kit.u(18)
        local w = px + pw - pad - close_w - tx
        local block = Theme.line_h("name") + Theme.line_h("support")
        local top = cy + math.floor((title_h - block) / 2)
        P.text(bb, Widgets.fit_text(Widgets.sanitize(head.title or ""), w, "name"), tx, top, w, "name")
        P.text(bb, Widgets.fit_text(head.subtitle or "", w, "support"), tx, top + Theme.line_h("name"),
            w, "support")
        Kit.rule(bb, px + pad, cy + title_h - math.max(1, Kit.u(1)), pw - pad * 2, Theme.ink)
    elseif sheet.title and sheet.title ~= "" then
        P.vcenter_text(bb, Widgets.fit_text(Widgets.sanitize(sheet.title), text_w, "heading"),
            px + pad, cy, text_w, title_h, "heading")
        Kit.rule(bb, px + pad, cy + title_h - math.max(1, Kit.u(1)), pw - pad * 2, Theme.ink)
    end
    if not sheet.confirm then
        local size = Kit.u(52)
        local bx = px + pw - pad - size + Kit.u(14)
        local by = cy + math.floor((title_h - size) / 2)
        Icons.center(bb, "times", bx, by, size, size, Kit.u(11), { color = Theme.ink })
        P.hit(view, bx, by, size, size, function() Sheets.close(app) end, "sheet:cancel")
    end
    cy = cy + title_h

    if sheet.confirm then
        -- Message
        if sheet.text and sheet.text ~= "" then
            local text_h = P.paragraph_height(sheet.text, pw - pad * 2, "default")
            P.paragraph(bb, sheet.text, px + pad, cy, pw - pad * 2, text_h, "default")
            cy = cy + text_h + Theme.scale(12)
        end
        -- Cancel / OK
        local gap = Theme.scale(8)
        local bw = math.floor((pw - pad * 2 - gap) / 2)
        Widgets.button(view, bb, {
            x = px + pad, y = cy, w = bw, h = Theme.btn_h(),
            label = sheet.cancel_label, kind = "secondary",
            hit_label = "sheet:cancel",
            on_tap = function() Sheets.close(app) end,
        })
        Widgets.button(view, bb, {
            x = px + pad + bw + gap, y = cy, w = bw, h = Theme.btn_h(),
            label = sheet.ok_label, icon = sheet.danger and "trash" or "check",
            kind = "primary", hit_label = "sheet:ok", on_tap = function()
                app.state.sheet = nil
                if sheet.on_ok then sheet.on_ok() end
                app.view:refresh()
            end,
        })
    else
        -- Content band geometry: rows size the band by row count. list_bottom
        -- matches the Cancel button top exactly, and body_h reserves the same
        -- band, so content fits the panel with zero slack (no culling when
        -- it fits).
        local qh = quick_h(sheet)
        if qh > 0 then
            local widths = Geom.distribute_remainder(pw - pad * 2, #sheet.quick)
            local qx = px + pad
            for i, action in ipairs(sheet.quick) do
                local w = widths[i]
                local enabled = action.enabled ~= false
                local color = enabled and Theme.ink or Theme.muted
                local icon_h = qh - Theme.line_h("support") - Kit.u(20)
                if action.icon then
                    Icons.center(bb, action.icon, qx, cy + Kit.u(6), w, icon_h, Kit.u(11), { color = color })
                end
                local label = Widgets.fit_text(action.label, w - Kit.u(4), "support")
                P.center_text_box(bb, label, qx, cy + icon_h + Kit.u(4), w,
                    Theme.line_h("support") + Kit.u(8), "support", { color = color })
                if enabled then
                    P.hit(view, qx, cy, w, qh, function()
                        Sheets.close(app)
                        if action.on_tap then action.on_tap() end
                    end, "sheet:" .. tostring(action.label))
                end
                qx = qx + w
            end
            cy = cy + qh
            Kit.rule(bb, px + pad, cy - math.max(1, Kit.u(1)), pw - pad * 2, Theme.ink)
        end

        local list_top = cy
        local list_bottom = py + ph - Kit.u(10)
        local list_h = math.max(row_h, list_bottom - list_top)
        local total_h = #(sheet.actions or {}) * row_h
        local max_scroll = math.max(0, total_h - list_h)
        sheet._max_scroll = max_scroll
        local scroll = math.min(sheet.scroll or 0, max_scroll)
        -- Clip region: paint a bg rect then rows offset by -scroll. Rows that
        -- don't fit are skipped (same culling rule as scrolled_list).
        P.rect(bb, px + 1, list_top - (scroll > 0 and Theme.scale(6) or 0), pw - 2, list_h + (scroll > 0 and Theme.scale(6) or 0), Theme.panel)
        local ay = list_top - scroll
        for i, action in ipairs(sheet.actions or {}) do
            -- Strict culling: rows never bleed over the title or Cancel
            if action.header then
                -- Section label: same row slot as an action (the scroll math
                -- stays uniform) and NO hit - it is not a button.
                if ay >= list_top and ay + row_h <= list_bottom + 1 then
                    Kit.caps(bb, Widgets.sanitize(action.label), px + pad,
                        ay + row_h - Theme.line_h("label") - Kit.u(8), pw - pad * 2)
                end
            elseif ay >= list_top and ay + row_h <= list_bottom + 1 then
                local enabled = action.enabled ~= false
                local color = enabled and Theme.ink or Theme.muted
                local tx = px + pad
                local right = px + pw - pad
                if action.chevron then
                    local cw = P.text_size("›", nil, "name").w
                    P.vcenter_text(bb, "›", right - cw, ay, cw, row_h, "name", { color = color })
                    right = right - cw - Kit.u(10)
                end
                if action.toggle ~= nil then
                    local sw,sh=Kit.u(52),Kit.u(26)
                    P.zen_toggle(bb,right-sw,ay+math.floor((row_h-sh)/2),sw,sh,action.toggle==true)
                    right=right-sw-Kit.u(12)
                elseif action.checked then
                    local isz = Icons.text_size("check", Kit.u(12))
                    Icons.draw(bb, "check", right - isz.w, ay + math.floor((row_h - isz.h) / 2),
                        Kit.u(12), { color = Theme.ink })
                    right = right - isz.w - Kit.u(10)
                end
                if action.value and action.value ~= "" then
                    local value = Widgets.fit_text(Widgets.sanitize(action.value),
                        math.floor(pw * 0.5), "control")
                    local vw = P.text_size(value, nil, "control").w
                    P.vcenter_text(bb, value, right - vw, ay, vw, row_h, "control", { color = color })
                    right = right - vw - Kit.u(12)
                end
                local label_w = right - tx
                local label = Widgets.fit_text(Widgets.sanitize(action.label), label_w, "control_bold")
                if action.sublabel then
                    local tlh, slh = Theme.line_h("control_bold"), Theme.line_h("support")
                    local top = ay + math.floor((row_h - tlh - slh) / 2)
                    P.text(bb, label, tx, top, label_w, "control_bold", { color = color })
                    P.text(bb, Widgets.fit_text(action.sublabel, label_w, "support"), tx, top + tlh,
                        label_w, "support", { color = color })
                else
                    P.vcenter_text(bb, label, tx, ay, label_w, row_h, "control_bold", { color = color })
                    if action.danger and enabled then
                        -- No red on e-ink: a rule under the label is what
                        -- makes destructive rows distinguishable.
                        local tsz = P.text_size(label, label_w, "control_bold")
                        local uy = ay + Geom.center_offset(row_h, tsz.h) + tsz.h + Kit.u(2)
                        P.rect(bb, tx, uy, math.min(tsz.w, label_w), math.max(1, Kit.u(1)), color)
                    end
                end
                Kit.rule(bb, tx, ay + row_h - math.max(1, Kit.u(1)), pw - pad * 2)
                local idx = i
                -- Disabled rows paint muted and register NO hit (same contract
                -- as W.button / header pills): a visibly disabled row must not
                -- tear down the sheet on tap.
                if enabled then
                    P.hit(view, px + 1, ay, pw - 2, row_h, function()
                        local act = sheet.actions[idx]
                        -- Close through Sheets.close (never bare nil): it
                        -- restores the pre-sheet page scroll on the same page.
                        -- Bare nil skipped the restore, so a row that opened
                        -- a nested sheet (Options -> Select Persona) snapshotted
                        -- the already-zeroed offset and close() put the page
                        -- back at the top. No on_close side effects exist.
                        Sheets.close(app)
                        if act and act.on_tap then
                            act.on_tap()
                        end
                    end, "sheet:" .. tostring(action.label))
                end
            end
            ay = ay + row_h
        end

        paint_scrollbar(bb, px, pw, pad, list_top, list_bottom, scroll,
            max_scroll)

    end
end

return Sheets
