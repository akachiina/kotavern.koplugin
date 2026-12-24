-- AppView is the root InputContainer for KOTavern.
-- Handles: gestures, paint pipeline, hitbox detection.
-- Pattern: ZenPM canvas-based rendering.

local Device = require("device")
local Input = require("device/input")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local UIManager = require("ui/uimanager")

local Header = require("ktui/header")
local Nav = require("ktui/nav")
local Layout = require("ktui/layout")
local ChatPane = require("ktui/screens/chat_pane")
local P = require("ktui/primitives")
local Pages = require("ktui/pages")
local Scroll = require("ktui/scroll")
local Sheets = require("ktui/sheets")
local Theme = require("ktui/theme")

local Screen = Device.screen

local AppView = InputContainer:extend{
    modal = false,
    stop_events_propagation = true,
}

function AppView:init()
    self.hitboxes = {}
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.ges_events = {
        TapKotavern = {
            GestureRange:new{
                ges = "tap",
                range = self.dimen,
            },
        },
        SwipeKotavern = {
            GestureRange:new{
                ges = "swipe",
                range = self.dimen,
            },
        },
        PanKotavern = {
            GestureRange:new{
                ges = "pan",
                range = self.dimen,
            },
        },
        PanReleaseKotavern = {
            GestureRange:new{
                ges = "pan_release",
                range = self.dimen,
            },
        },
        HoldKotavern = {
            GestureRange:new{
                ges = "hold",
                range = self.dimen,
            },
        },
    }
    if Device:hasKeys() then
        self.key_events = {
            KotavernPageForward = { { Input.group.PgFwd }, event = "KotavernScroll", args = 1 },
            KotavernPageBack = { { Input.group.PgBack }, event = "KotavernScroll", args = -1 },
            KotavernBack = { { Input.group.Back }, event = "KotavernBack" },
        }
    end
end

-- The gesture ranges hold self.dimen itself: keep the table, update it.
function AppView:getSize()
    self.dimen.w, self.dimen.h = Screen:getWidth(), Screen:getHeight()
    return self.dimen
end

function AppView:onScreenResize()
    self:getSize()
    self:refresh(true)
end

function AppView:onSetRotationMode()
    UIManager:nextTick(function() self:onScreenResize() end)
end

-- === Gesture handlers ===

local function book_owns_input(self)
    return self.app and self.app.state and self.app.state.book_active
end

function AppView:onTapKotavern(_, ges)
    if book_owns_input(self) then return false end
    self._page_pan = nil
    local x, y = ges.pos.x, ges.pos.y
    -- Sheets are modal: only the sheet's own panel content is tappable while
    -- one is open. Sheet hits must be filtered BEFORE the generic hitbox loop
    -- because page hitboxes are still registered from the last paint; without
    -- this, a tap on dimmed page content under the sheet fired that stale
    -- page action and left the sheet open on top of the changed page.
    if Sheets.active(self.app) then
        local panel = Sheets.panel_rect(self.app)
        if panel and P.contains(panel, x, y) then
            -- Sheet-owned hits register with "sheet:*" labels (rows, the
            -- dismiss backdrop and confirm buttons), so they are the only
            -- ones allowed through the panel.
            for i = #self.hitboxes, 1, -1 do
                local box = self.hitboxes[i]
                if box.label and box.label:sub(1, 6) == "sheet:"
                    and P.contains(box, x, y) then
                    box.callback(x, y)
                    return true
                end
            end
            -- Inside the panel but off any control (title, padding): same
            -- outcome the full-screen dismiss hitbox always had.
            Sheets.close(self.app)
            return true
        end
        -- Tap-anywhere-to-dismiss (outside the panel).
        Sheets.close(self.app)
        return true
    end
    for i = #self.hitboxes, 1, -1 do
        local box = self.hitboxes[i]
        if P.contains(box, x, y) then
            if self.app.state.page=="extension_screen" and type(box.label)=="string"
                and box.label:sub(1,4)=="ext:" and box.label~="ext:host_back" then
                local spec=require("kt/platform/extensions").screen(self.app.state.extension_screen or "")
                if spec then
                    spec.ui_callbacks=spec.ui_callbacks or {}
                    local entry=spec.ui_callbacks[box.label]
                    if not entry then entry={owner=spec.owner,failures=0} end
                    entry.fn=box.callback
                    require("kt/platform/events").guard(entry,"screen.action",x,y)
                    entry.fn=nil
                    if entry.failures>0 and not spec.ui_callbacks[box.label] then
                        local count=spec.ui_callback_count or 0
                        if count<64 then spec.ui_callbacks[box.label]=entry;spec.ui_callback_count=count+1 end
                    end
                end
            else box.callback(x,y) end
            return true
        end
    end
    -- Sheets sit on top of everything: a tap on their dimmed backdrop that
    -- misses the panel must close the sheet, NOT pass through to KOReader's
    -- menu (the backdrop hit above only covers the panel's own area).
    if Sheets.active(self.app) then
        Sheets.close(self.app)
        return true
    end
    if self:tap_should_pass_to_koreader_menu(ges) then
        return self:show_koreader_menu_from_gesture(ges, "tap")
    end
    return true
end

-- Long-press: only hitboxes that declare on_hold react (message bubbles);
-- everything else keeps today's fallthrough behavior (return false).
-- While a sheet is open nothing underneath reacts (modal).
function AppView:onHoldKotavern(_, ges)
    if book_owns_input(self) then return false end
    self._page_pan = nil
    if Sheets.active(self.app) then
        return true
    end
    local x, y = ges.pos.x, ges.pos.y
    for i = #self.hitboxes, 1, -1 do
        local box = self.hitboxes[i]
        if box.on_hold and P.contains(box, x, y) then
            box.on_hold(x, y)
            return true
        end
    end
    return false
end

-- KOReader menu passthrough (ported from ZenPM): taps/swipes in the title-bar
-- zone that miss every hitbox open KOReader's own menu, when the user's
-- activate_menu setting allows that gesture kind. The header registers its
-- rectangle as view.koreader_menu_zone.
function AppView:tap_menu_enabled()
    local activation = G_reader_settings
        and G_reader_settings.readSetting
        and G_reader_settings:readSetting("activate_menu")
        or "swipe_tap"
    return activation == "tap" or activation == "swipe_tap"
        or activation == "tap_swipe" or activation == "both"
end

function AppView:tap_in_koreader_menu_zone(ges)
    local pos = ges and ges.pos
    return pos and self.koreader_menu_zone and P.contains(self.koreader_menu_zone, pos.x, pos.y)
end

function AppView:tap_should_pass_to_koreader_menu(ges)
    return self:tap_menu_enabled() and self:tap_in_koreader_menu_zone(ges)
end

function AppView:gesture_in_menu_zone(ges)
    local pos = ges and ges.pos
    return pos and self.koreader_menu_zone and P.contains(self.koreader_menu_zone, pos.x, pos.y)
end

function AppView:show_koreader_menu_from_gesture(ges, kind)
    if kind == "tap" then
        if not self:tap_menu_enabled() or not self:tap_in_koreader_menu_zone(ges) then
            return false
        end
    elseif not self:gesture_in_menu_zone(ges) then
        return false
    else
        local activation = G_reader_settings
            and G_reader_settings.readSetting
            and G_reader_settings:readSetting("activate_menu")
            or "swipe_tap"
        if activation ~= "swipe_tap" and activation ~= "tap_swipe"
            and activation ~= "both" and activation ~= kind then
            return false
        end
    end
    local plugin = self.app and self.app.plugin
    local ui = plugin and plugin.ui
    local menu = ui and ui.menu
    if not menu then
        return false
    end
    if kind == "swipe" and menu.onSwipeShowMenu then
        local ok = pcall(function() menu:onSwipeShowMenu(ges) end)
        return ok
    elseif kind == "tap" and menu.onTapShowMenu then
        local ok = pcall(function() menu:onTapShowMenu(ges) end)
        return ok
    elseif menu.onShowMenu then
        local ok = pcall(function() menu:onShowMenu() end)
        return ok
    end
    return false
end

local function horizontal(direction)
    return direction == "west" or direction == "east"
end

local function pager_at(self, pos)
    local pager = self.content_pager
    if pager and pos and pos.y < pager.bounds.y + pager.bounds.h
        and P.contains(pager.bounds, pos.x, pos.y) then
        return pager
    end
end

local function same_pager(self, pan, pager)
    -- A paint rebuilds hitboxes even if the route and page did not change.
    -- Use the current callback, but never carry a gesture to another page.
    if not pager or pan.route ~= self.app.state.page then return false end
    local previous = pan.pager
    local a, b = previous.bounds, pager.bounds
    return previous.page == pager.page and previous.pages == pager.pages and previous.context == pager.context
        and a.x == b.x and a.y == b.y and a.w == b.w and a.h == b.h
end

function AppView:onSwipeKotavern(_, ges)
    if book_owns_input(self) then return false end
    local page_pan = self._page_pan
    self._page_pan = nil
    -- A fast list drag can terminate as a swipe rather than pan_release
    -- (release inside the swipe interval). Finalize it first: the drag is a
    -- flick, so its partial offset is reverted and the normal one-step
    -- paging below applies cleanly, without double-scrolling.
    if self._list_dragging then
        self:_end_list_drag(ges and ges.time, true)
        if ges.direction ~= "north" and ges.direction ~= "south" then
            return true
        end
        -- Fall through: the flick applies its normal one-step scroll.
    end
    local direction = ges.direction
    if self._scroll_dragging then
        self:_end_scroll_drag(nil)
        return true
    end
    if Sheets.active(self.app) then
        -- Modal sheet: vertical swipes scroll the sheet, a swipe DOWN that
        -- started above the panel closes it (bottom-sheet affordance), and
        -- anything else is consumed so the page underneath never reacts.
        if direction == "north" then
            Sheets.scroll_by(self.app, self.swipe_step or math.floor(Screen:getHeight() * 0.3))
        elseif direction == "south" then
            local panel_top = Sheets.panel_top(self.app)
            if panel_top and ges.start_pos and ges.start_pos.y < panel_top then
                Sheets.close(self.app)
            else
                Sheets.scroll_by(self.app, -(self.swipe_step or math.floor(Screen:getHeight() * 0.3)))
            end
        end
        return true
    end
    if page_pan and horizontal(direction) and not same_pager(self, page_pan, self.content_pager) then
        return true
    end
    -- An extension canvas gets the swipes made over it.
    if self.ext_canvas and self.ext_canvas.swipe then
        local ok, used = pcall(self.ext_canvas.swipe, direction)
        if ok and used then
            self:refresh()
            return true
        end
    end
    if horizontal(direction) then
        -- KOReader's Swipe pos is the contact point, not the release.
        local pager = pager_at(self, ges.start_pos or ges.pos)
        if pager then
            pager.turn(direction == "west" and 1 or -1)
            return true
        end
        -- Horizontal swipe on the chat page cycles swipes of the last
        -- assistant message (SillyTavern-style). (The UIDSL-era
        -- node-scoped swipe capture died with the engine: nothing has
        -- registered on_swipe_west/east since.)
        if self.app.state.page == "chat" and not self.app.state.is_generating then
            local msgs = self.app.state.messages
            for i = #msgs, 1, -1 do
                local msg = msgs[i]
                if msg.role == "assistant" and msg.swipes and #msg.swipes > 1 then
                    self.app:cycle_swipe(i, direction == "west" and 1 or -1)
                    break
                end
            end
        end
        return true
    end
    if direction ~= "north" and direction ~= "south" then
        return true
    end
    -- Swipe down over the title bar may open KOReader's menu (gated by the
    -- activate_menu setting); otherwise it scrolls the page up.
    if direction == "south" and self:show_koreader_menu_from_gesture(ges, "swipe") then
        return true
    end
    if self.list_bounds and not P.contains(self.list_bounds, ges.pos.x, ges.pos.y) then
        return true
    end
    -- Fixed single step per flick (zenpm parity): every list owns a small
    -- row-sized step (chat: a few text lines). Distance-scaled jumps were
    -- tried and reverted - on e-ink they read as uncontrolled leaps.
    self:_scroll_list(direction == "north" and 1 or -1)
    return true
end

function AppView:onPanKotavern(_, ges)
    if book_owns_input(self) then return false end
    -- Mouse wheel (SDL / some e-readers): scroll by line steps. Without this
    -- the wheel events fall through to the scrollbar-zone check below and die,
    -- so wheel scrolling would do nothing on every page.
    if ges.mousewheel_direction then
        self._mousewheel_handled = true
        if Sheets.active(self.app) then
            if ges.direction == "north" then
                Sheets.scroll_by(self.app, Theme.scale(60))
            elseif ges.direction == "south" then
                Sheets.scroll_by(self.app, -Theme.scale(60))
            end
            return true
        end
        if ges.direction == "north" then
            self:_scroll_list(1)
        elseif ges.direction == "south" then
            self:_scroll_list(-1)
        end
        return true
    end

    if Sheets.active(self.app) then
        return true
    end

    if not self._scroll_dragging then
        local sb = self.scrollbar
        -- Grab decision uses the gesture START position: testing the current
        -- finger position made any pan crossing the ~28px gutter jump into
        -- absolute thumb-mapping mid-gesture (violent scroll jump).
        if sb and sb.travel > 0 and ges.start_pos
            and P.contains(sb.zone, ges.start_pos.x, ges.start_pos.y) then
            self._scroll_dragging = true
        end
    end
    if self._scroll_dragging then
        local rects = Scroll.paint_drag_thumb(self, ges.pos.y)
        if rects then
            for _i = 1, #rects do
                UIManager:setDirty(nil, "fast", Geom:new(rects[_i]))
            end
        end

        if Scroll.apply_y(self, ges.pos.y) then
            self:_note_manual_scroll()
            self:_schedule_drag_render()
        end
        return true
    end

    -- Claim a horizontal pan before the vertical list drag can consume its
    -- ending swipe. Slow gestures end as pan_release instead.
    local pan, start = self._page_pan, ges.start_pos
    if pan and start and pan.start.x == start.x and pan.start.y == start.y then return true end
    self._page_pan = nil
    if not self._list_dragging and horizontal(ges.direction) and not (self.ext_canvas and self.ext_canvas.swipe) then
        local pager = pager_at(self, ges.start_pos)
        if pager then
            self._page_pan = { pager = pager, start = ges.start_pos, route = self.app.state.page }
            return true
        end
    end

    -- Finger-following list drag (phone-style): while the finger is down the
    -- content tracks the pan delta 1:1 (GestureDetector emits a pan per move
    -- with `relative` accumulated from the contact start). The repaint is
    -- debounced like the scrollbar thumb's; there is no inertia - on e-ink a
    -- coasting viewport reads as an uncontrolled leap. Scrollbar grabs above
    -- keep priority.
    if not self._list_dragging then
        local bounds = self.list_bounds
        if bounds and (self.max_scroll or 0) > 0 and ges.start_pos
            and P.contains(bounds, ges.start_pos.x, ges.start_pos.y) then
            self._list_dragging = true
            local key = self.app:scroll_key()
            self._list_drag_start_scroll = self.app.state.scroll[key] or 0
            self._list_drag_start_y = ges.start_pos.y
        end
    end
    if self._list_dragging then
        self:_drag_list_to(ges.pos.y)
        return true
    end
    return false
end

function AppView:onPanReleaseKotavern(_, ges)
    if book_owns_input(self) then return false end
    local pan = self._page_pan
    self._page_pan = nil
    if pan and not self._scroll_dragging then
        local pos = ges and ges.pos
        local pager = self.content_pager
        if pos and same_pager(self, pan, pager) and not Sheets.active(self.app) then
            local dx, dy = pos.x - pan.start.x, pos.y - pan.start.y
            -- Match KOReader's distinction between horizontal and diagonal.
            if math.abs(dx) >= Theme.scale(30) and math.abs(dy) <= 0.577 * math.abs(dx) then
                pager.turn(dx < 0 and 1 or -1)
            end
        end
        return true
    end
    if self._list_dragging then
        self:_end_list_drag(ges and ges.time)
        return true
    end
    if ges and ges.from_mousewheel then
        if self._mousewheel_handled then
            self._mousewheel_handled = false
            return true
        end
        local relative_y = ges.relative and ges.relative.y
        if relative_y and relative_y < 0 then
            self:_scroll_list(1)
        elseif relative_y and relative_y > 0 then
            self:_scroll_list(-1)
        end
        return true
    end
    if not self._scroll_dragging then
        return false
    end
    self:_end_scroll_drag(ges and ges.pos and ges.pos.y)
    return true
end

-- Finalize a scrollbar drag: drop the pending debounced render, commit the
-- final offset and do one immediate clean repaint of the list.
function AppView:_end_scroll_drag(pos_y)
    self._scroll_dragging = false
    if self._scroll_list_render then
        UIManager:unschedule(self._scroll_list_render)
    end
    if pos_y then
        Scroll.apply_y(self, pos_y)
    end
    self:_render_scroll_list()
end

-- Shared debounced repaint for drag scrolling (scrollbar thumb and list
-- drag): coalesces the pan-event storm into one list repaint per interval,
-- the same pacing the scrollbar thumb already used.
function AppView:_schedule_drag_render()
    self._scroll_list_render = self._scroll_list_render or function()
        self:_render_scroll_list()
    end
    UIManager:unschedule(self._scroll_list_render)
    UIManager:scheduleIn(0.18, self._scroll_list_render)
end

-- List drag (phone-style), move step: content tracks the finger 1:1 from the
-- drag's start offset, clamped to the list.
function AppView:_drag_list_to(pos_y)
    local delta = pos_y - (self._list_drag_start_y or pos_y)
    local key = self.app:scroll_key()
    local want = math.max(0, math.min((self._list_drag_start_scroll or 0) - delta,
        self.max_scroll or 0))
    if want == (self.app.state.scroll[key] or 0) then
        return
    end
    self.app.state.scroll[key] = want
    self:_note_manual_scroll()
    self:_schedule_drag_render()
end

-- List drag release. The GestureDetector already separates the two cases:
-- a release inside the swipe interval arrives here as a SWIPE (was_flick),
-- anything slower arrives as pan_release. A flick reverts its partial drag
-- offset and lets the swipe apply the normal one-step scroll (on e-ink the
-- debounced render rarely painted the intermediate position, so there is no
-- visible jump); a slow release commits where the finger left the list.
function AppView:_end_list_drag(_, was_flick)
    self._list_dragging = false
    if self._scroll_list_render then
        UIManager:unschedule(self._scroll_list_render)
    end
    if was_flick then
        local key = self.app:scroll_key()
        self.app.state.scroll[key] = self._list_drag_start_scroll or 0
        -- The intermediate positions never happened as far as the view is
        -- concerned: re-evaluate the follow flag against the restored offset
        -- (back at the bottom mid-generation -> follow resumes).
        self:_note_manual_scroll()
    end
    self._list_drag_start_scroll = nil
    self._list_drag_start_y = nil

    -- Commit repaint: only the list area changed.
    self:_render_scroll_list()
end

function AppView:onKotavernScroll(steps)
    if book_owns_input(self) then return false end
    if Sheets.active(self.app) then
        Sheets.scroll_by(self.app, steps * math.floor(Screen:getHeight() * 0.4))
    elseif self.content_pager then
        self.content_pager.turn(steps)
    else
        self:_scroll_list(steps, true)
    end
    return true
end

-- Hardware Back: close the sheet, else go back one page, else quit.
function AppView:onKotavernBack()
    if book_owns_input(self) then return false end
    if Sheets.active(self.app) then
        Sheets.close(self.app)
    elseif self.app:can_go_back() then
        self.app:go_back()
    else
        self:onClose()
    end
    return true
end

function AppView:_scroll_list(steps, page_sized)
    local key = self.app:scroll_key()
    local old = self.app.state.scroll[key] or 0
    local delta = self.scroll_step or math.floor(Screen:getHeight() * 0.45)
    if page_sized and self.list_bounds then
        delta = math.floor(self.list_bounds.h * 0.9)
    elseif self.swipe_step then
        -- Chat swipe unit (a few text lines); other pages use scroll_step.
        delta = self.swipe_step
    end
    local new = math.max(0, math.min(old + steps * delta, self.max_scroll or 0))
    if new == old then
        return false
    end
    self.app.state.scroll[key] = new
    self:_note_manual_scroll()
    if self.paged then
        -- The pager label and arrows sit below the list: repaint the page.
        self.app:refresh()
        return true
    end
    -- Regional repaint: a scroll step only changes pixels inside the list, so
    -- the e-ink waveform covers just that area instead of the whole panel.
    self:_render_scroll_list()
    return true
end

function AppView:_render_scroll_list()
    -- Scope to the list itself; the scrollbar region and the page's list
    -- bounds are the same rectangle. self.dimen is the last-resort fallback.
    local region = (self.scrollbar and self.scrollbar.region)
        or self.list_bounds or self.dimen
    -- A repaint is on its way: the idle chat prefetch must not build in
    -- front of it (the build would delay the screen update).
    self._chat_repaint_pending = true
    UIManager:setDirty(self, "ui", Geom:new(region))
end

-- === Paint pipeline ===

function AppView:refresh(full, region)
    local app = self.app
    if app and app.refresh_flash then
        -- Shared flash policy (App:refresh): routine "full" requests ride on
        -- no-flash "partial" refreshes; visual identity changes flash once.
        app:refresh(full, region)
        return
    end
    -- A repaint is on its way: the idle chat prefetch must not build in
    -- front of it (the build would delay the screen update).
    self._chat_repaint_pending = true
    UIManager:setDirty(self, full and "full" or "ui",
        region and Geom:new(region) or self.dimen)
end

-- Track manual scrolling while a generation is running: once the user scrolls
-- up to read, chunk-driven auto-follow must stop yanking the view down until
-- they return to the bottom.
function AppView:_note_manual_scroll()
    local app = self.app
    if app.state.is_generating and app.state.page == "chat" then
        local key = app:scroll_key()
        local cur = app.state.scroll[key] or 0
        if cur < (self.max_scroll or 0) then
            app.state.user_scrolled_up = true
        else
            app.state.user_scrolled_up = nil
        end
    end
end

function AppView:onCloseWidget()
    UIManager:setDirty("all", "flashui", self.dimen)
end

function AppView:onClose()
    -- Quit: the launcher drops the app instance, so the next open starts
    -- clean - the old one kept the chat caches (a MuPDF document + a tall
    -- bitmap per live message) alive for the whole session.
    require("kt/app/launcher").close(self.app)
    return true
end

function AppView:paintTo(bb, x, y)
    local t0 = os.clock()
    self.hitboxes = {}
    -- The pending repaint is here now: the idle chat prefetch may build
    -- again (a build in front of a repaint would delay the screen).
    self._chat_repaint_pending = nil
    -- Any full paint invalidates the sheet snapshot (it holds pre-sheet
    -- pixels; see ktui/sheets.lua).
    require("ktui/sheets").drop_snapshot()
    self.list_bounds = nil
    self.scroll_step = nil
    self.swipe_step = nil
    self.scrollbar = nil
    self.paged = nil
    self.content_pager = nil
    self.ext_canvas = nil
    -- Reset per-paint: pages that paint bitmaps (cards, avatars, the GIF
    -- banner, MuPDF pages) set this back to true so the next refresh carries
    -- the dither hint (KOReader core honors view.dithered automatically on
    -- plain "ui" refreshes - uimanager.lua dirty-stack handling; without it
    -- bitmaps gray-ghost on e-ink, and on Kaleido they lose saturation).
    self.dithered = nil
    -- GIF players re-register their on-screen rects every paint (a full
    -- paintTo means the old rects are stale: the page scrolled, moved or
    -- changed). Without the invalidation a drag would accumulate every
    -- passed position and the tick would keep blitting frames into ALL of
    -- them - the "sonic multiplies" bug.
    require("ktui/gifanim").invalidate_rects(self)
    -- A page may paint fixed chrome OVER the scrolling content: the
    -- html_test sandbox toolbar. content_region still includes that band,
    -- so DIRECT animation ticks must also stay out of it. The page declares
    -- what it painted over; the region from the previous paint stays valid
    -- until this paint replaces it.
    self.chrome_region = nil

    local m = Theme.metrics()
    self.dimen.x, self.dimen.y, self.dimen.w, self.dimen.h = x, y, m.screen_w, m.screen_h

    -- Background
    P.rect(bb, x, y, m.screen_w, m.screen_h, Theme.bg)

    -- Content area metrics. The header is drawn LAST (see below): it is an
    -- opaque full-width bar, so it covers any content bleed and its hitboxes
    -- (back/close) win over the pages' (hitboxes are checked in reverse
    -- registration order). This mirrors the chat's bottom action bar.
    -- Header.height accounts for the dashboard's contextual pill toolbar.
    local spec=self.app.state.page=="extension_screen"
        and require("kt/platform/extensions").screen(self.app.state.extension_screen or "")
    local immersive=spec and spec.chrome=="immersive"
    local escape_h=immersive and math.max(Theme.scale(48),Theme.line_h("control_bold")+Theme.scale(12)) or 0
    local content_top = y + (immersive and escape_h or Header.height(self))

    -- Everything under the header (content + nav). Async repaints — the
    -- thumbnail queue and image decoders — scope their refresh to this region
    -- instead of repainting the full screen over unchanged chrome.
    self.content_region = Geom:new{
        x = x, y = content_top,
        w = m.screen_w, h = m.screen_h - (content_top - y),
    }

    local is_chat = self.app.state.page == "chat"
    local wide = m.screen_w > m.screen_h
    local layout = Layout.compute(m.screen_w, m.screen_h, {
        header_h = content_top - y, nav_h = m.nav_h, page = self.app.state.page,
        rail_w = wide and Nav.rail_w() or 0, pane_min = self.app.state.extension_session and math.huge or Theme.scale(200), immersive=immersive,
    })
    local c = layout.content
    -- Content-only region for async content repaints (thumbnails, image
    -- loads) and, in the chat, the streaming/pulse partial repaints: chrome
    -- never changes from those, so it stays out of the e-ink waveform.
    self.content_region = Geom:new{ x = x + c.x, y = y + c.y, w = c.w, h = c.h }
    if is_chat then
        self.chat_region = self.content_region
    end
    self:draw_content(bb, x + c.x, y + c.y, c.w, c.h)
    if layout.list then
        local r = layout.list
        ChatPane.draw(self, bb, x + r.x, y + r.y, r.w, r.h)
    end
    if layout.rail then
        local r = layout.rail
        Nav.draw_rail(self, bb, x + r.x, y + r.y, r.w, r.h)
    end
    if layout.bar then
        local r = layout.bar
        Nav.draw(self, bb, x + r.x, y + r.y, r.w, r.h)
    end

    -- A custom screen can reclaim navigation space, never the host escape.
    if immersive then
        self.koreader_menu_zone=nil
        P.rect(bb,x,y,m.screen_w,escape_h,Theme.bg)
        local back_w=math.min(m.screen_w,Theme.scale(100))
        P.center_text_box(bb,"‹ "..require("kt/core/i18n").t("Back"),x,y,back_w,escape_h,"control_bold")
        P.hit(self,x,y,back_w,escape_h,function() self.app:go_back(true) end,"ext:host_back")
        P.text(bb,tostring(spec.title or ""),x+back_w+Theme.scale(8),y+Theme.scale(10),
            math.max(1,m.screen_w-back_w-Theme.scale(16)),"control_bold")
        P.rect(bb,x,y+escape_h-1,m.screen_w,1,Theme.ink)
    else
        Header.draw(self, bb, x, y, m.screen_w)
    end

    -- Modal action sheet on top of everything (hits registered last win).
    if self.app.state.sheet then
        Sheets.draw(self, bb)
    end

    -- Plugin CPU accounting for the debug header stats (ktui/debug_stats).
    require("ktui/debug_stats").note_paint(t0)
    -- A paint that takes noticeably long leaves a trace for the Session
    -- report (the numbers of a real device, where the PC cannot predict them).
    local took = (os.clock() - t0) * 1000
    if took > 250 then
        require("kt/platform/diag").note(string.format("slow paint %s %d ms", tostring(self.app.state.page), took))
    end
end

function AppView:draw_content(bb, x, y, w, h)
    local state = self.app.state
    local page = state.page
    local scroll_key = self.app:scroll_key()
    local scroll = state.scroll[scroll_key] or 0
    local max_scroll = 0

    if state.loading then
        P.rect(bb, x, y, w, h, Theme.bg)
        P.text(bb, state.loading, x + Theme.scale(16), y + Theme.scale(10), w - Theme.scale(32), "default")
        Scroll.set_list_bounds(self, x, y, w, h, h)
        self.max_scroll = 0
        return
    end

    if state.error then
        Pages.error(self, bb, x, y, w, h, state.error)
        self.max_scroll = 0
        return
    end

    if page == "dashboard" then
        max_scroll = Pages.dashboard(self, bb, x, y, w, h, scroll)
    elseif page == "chats" then
        max_scroll = Pages.chats(self, bb, x, y, w, h, scroll)
    elseif page == "library" then
        max_scroll = Pages.library(self, bb, x, y, w, h, scroll)
    elseif page == "characters" then
        max_scroll = Pages.characters(self, bb, x, y, w, h, scroll)
    elseif page == "settings" then
        max_scroll = Pages.settings(self, bb, x, y, w, h, scroll)
    elseif page == "settings_appearance" then
        max_scroll = Pages.settings_appearance(self, bb, x, y, w, h, scroll)
    elseif page == "appearance_gallery" then
        max_scroll = require("ktui/screens/appearance").gallery(self, bb, x, y, w, h, scroll)
    elseif page == "appearance_details" then
        max_scroll = require("ktui/screens/appearance").details(self, bb, x, y, w, h, scroll)
    elseif page == "settings_appearance_chat" then
        max_scroll = Pages.settings_appearance_chat(self, bb, x, y, w, h, scroll)
    elseif page == "settings_extensions" then
        max_scroll = Pages.settings_extensions(self, bb, x, y, w, h, scroll)
    elseif page == "extension_screen" then
        max_scroll = Pages.extension_screen(self, bb, x, y, w, h, scroll)
    elseif page == "appearance_chat_edit" then
        max_scroll = Pages.appearance_chat_edit(self, bb, x, y, w, h, scroll)
    elseif page == "appearance_book_edit" then
        max_scroll = Pages.appearance_book_edit(self, bb, x, y, w, h, scroll)
    elseif page == "settings_bubble_themes" then
        max_scroll = Pages.settings_bubble_themes(self, bb, x, y, w, h, scroll)
    elseif page == "settings_book" then
        max_scroll = Pages.settings_book(self, bb, x, y, w, h, scroll)
    elseif page == "settings_book_themes" then
        max_scroll = Pages.settings_book_themes(self, bb, x, y, w, h, scroll)
    elseif page == "settings_book_edit" then
        max_scroll = Pages.settings_book_edit(self, bb, x, y, w, h, scroll)
    elseif page == "settings_book_cover" then
        max_scroll = Pages.settings_book_cover(self, bb, x, y, w, h, scroll)
    elseif page == "settings_book_labels" then
        max_scroll = Pages.settings_book_labels(self, bb, x, y, w, h, scroll)
    elseif page == "theme_edit" then
        max_scroll = Pages.theme_edit(self, bb, x, y, w, h, scroll)
    elseif page == "settings_dashboard" then
        max_scroll = Pages.settings_dashboard(self, bb, x, y, w, h, scroll)
    elseif page == "settings_behavior" then
        max_scroll = Pages.settings_behavior(self, bb, x, y, w, h, scroll)
    elseif page == "settings_network" then
        max_scroll = Pages.settings_network(self, bb, x, y, w, h, scroll)
    elseif page == "settings_language" then
        max_scroll = Pages.settings_language(self, bb, x, y, w, h, scroll)
    elseif page == "settings_data" then
        max_scroll = Pages.settings_data(self, bb, x, y, w, h, scroll)
    elseif page == "data_storage" then
        max_scroll = Pages.data_storage(self, bb, x, y, w, h, scroll)
    elseif page == "settings_updates" then
        max_scroll = Pages.settings_updates(self, bb, x, y, w, h, scroll)
    elseif page == "release_notes" then
        max_scroll = Pages.release_notes(self, bb, x, y, w, h, scroll)
    elseif page == "settings_debug" then
        max_scroll = Pages.settings_debug(self, bb, x, y, w, h, scroll)
    elseif page == "html_test" then
        max_scroll = Pages.html_test(self, bb, x, y, w, h, scroll)
    elseif page == "native_test" then
        max_scroll = Pages.native_test(self, bb, x, y, w, h, scroll)
    elseif page == "presets" then
        max_scroll = Pages.presets(self, bb, x, y, w, h, scroll)
    elseif page == "connections" then
        max_scroll = Pages.connections(self, bb, x, y, w, h, scroll)
    elseif page == "personas" then
        max_scroll = Pages.personas(self, bb, x, y, w, h, scroll)
    elseif page == "character_editor" then
        max_scroll = Pages.character_editor(self, bb, x, y, w, h, scroll)
    elseif page == "preset_editor" then
        max_scroll = Pages.preset_editor(self, bb, x, y, w, h, scroll)
    elseif page == "connection_editor" then
        max_scroll = Pages.connection_editor(self, bb, x, y, w, h, scroll)
    elseif page == "model_picker" then
        max_scroll = Pages.model_picker(self, bb, x, y, w, h, scroll)
    elseif page == "prompt_manager" then
        max_scroll = Pages.prompt_manager(self, bb, x, y, w, h, scroll)
    elseif page == "regex_scripts" then
        max_scroll = Pages.regex_scripts(self, bb, x, y, w, h, scroll)
    elseif page == "character_view" then
        max_scroll = Pages.character_view(self, bb, x, y, w, h, scroll)
    elseif page == "character_greetings" then
        max_scroll = Pages.character_greetings(self, bb, x, y, w, h, scroll)
    elseif page == "lorebooks" then
        max_scroll = Pages.lorebooks(self, bb, x, y, w, h, scroll)
    elseif page == "lorebook_editor" then
        max_scroll = Pages.lorebook_editor(self, bb, x, y, w, h, scroll)
    elseif page == "lorebook_entry" then
        max_scroll = Pages.lorebook_entry(self, bb, x, y, w, h, scroll)
    elseif page == "chat" then
        max_scroll = Pages.chat(self, bb, x, y, w, h, scroll)
    elseif page == "chat_history" then
        max_scroll = Pages.chat_history(self, bb, x, y, w, h, scroll)
    end

    -- Paginated screens show a pager instead.
    if not self.paged then
        Scroll.draw_scrollbar(self, bb, max_scroll, scroll)
    end
    -- Switching styles heals itself: a stale offset past max clamps back.
    if (state.scroll[scroll_key] or 0) > max_scroll then
        state.scroll[scroll_key] = max_scroll
    end
    self.max_scroll = max_scroll
end

return AppView
