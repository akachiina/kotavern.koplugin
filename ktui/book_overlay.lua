-- Reader-owned extension UI. The existing Canvas components and gesture
-- dispatcher run in a modal view; no navigation state of the hidden AppView
-- is changed. Sheet-only surfaces leave ReaderUI responsible for the backdrop.
local Device = require("device")
local U = require("ui/uimanager")
local AppView = require("ktui/app_view")
local P = require("ktui/primitives")
local Theme = require("ktui/theme")
local Kit = require("ktui/kit")
local Icons = require("ktui/icons")
local Sheets = require("ktui/sheets")
local Screen = require("ktui/screens/extension")
local _ = require("kt/core/i18n").t

local Overlay = AppView:extend{ modal = true, covers_fullscreen = false,
    stop_events_propagation = true }
local function reader(app)
    local s = require("kt/modes/book/session")
    if s.app() == app and s.chat_path() == app.state.current_chat_path then return s.ui() end
end

local function shown(widget)
    for _,win in ipairs(U._window_stack or {}) do
        if win.widget == widget then return true end
    end
    return false
end

function Overlay.for_app(app)
    local old = app._extension_book_overlay
    if old and shown(old) then return old end
    if not reader(app) or not shown(reader(app)) then return nil, "reader_unavailable" end
    local state = setmetatable({book_active=false, page="book_overlay", scroll={},
        extension_screen=false, extension_params=false}, {__index=function(_,key)
        if key~="sheet" then return app.state[key] end
    end})
    local proxy = {state=state}
    function proxy:scroll_key() return state.extension_screen or "book_overlay" end
    function proxy:can_go_back() return true end
    function proxy:go_back(force) return self.view:back(force) end
    function proxy:refresh() self.view:refresh() end
    function proxy:refresh_flash() self.view:refresh() end
    local view = Overlay:new{app=proxy, host=app, route_stack={}}
    proxy.view = view
    app._extension_book_overlay = view
    return view
end

function Overlay:present()
    if not shown(self) then U:show(self, "ui", self.dimen) end
    self:refresh()
end

function Overlay:show_screen(id, params)
    local state = self.app.state
    if state.extension_screen and state.extension_screen ~= id then
        if #self.route_stack >= 16 then table.remove(self.route_stack, 1) end
        self.route_stack[#self.route_stack+1] = {
            id=state.extension_screen, params=state.extension_params,
            scroll=state.scroll[self.app:scroll_key()] or 0,
        }
    end
    state.extension_screen, state.extension_params = id, params or false
    state.page, state.sheet = "extension_screen", nil
    state.scroll[self.app:scroll_key()] = 0
    self.covers_fullscreen = true
    self:present()
    return true
end

function Overlay:show_sheet(spec)
    -- Sheets.show uses a snapshot fast path on the ordinary AppView. The
    -- reader surface must be freshly composed by UIManager, not photographed
    -- while a native menu/dialog may still be in the framebuffer.
    Sheets.show(self.app, spec, true)
    self:present()
    return true
end

function Overlay:refresh(_, region)
    if self.closed then return end
    local state = self.app.state
    if not state.extension_screen and not state.sheet then
        if shown(self) then U:close(self) end
        return
    end
    if not self.covers_fullscreen then
        local ui = reader(self.host)
        if not ui then return end
        -- Repaint the reader first so the scrim never compounds and menu
        -- pixels from an earlier frame cannot appear behind the sheet.
        U:setDirty(ui, "ui", self.dimen)
        region = nil
    end
    U:setDirty(self, "ui", region or self.dimen)
end

function Overlay:_render_scroll_list()
    self:refresh(false, self.list_bounds)
end

function Overlay:show_koreader_menu_from_gesture() return false end
function Overlay:tap_should_pass_to_koreader_menu() return false end

function Overlay:back(force)
    if self.app.state.sheet then return Sheets.close(self.app) end
    local canvas = self.ext_canvas
    if not force and canvas and canvas.back then
        local ok, used = pcall(canvas.back)
        if ok and used then self:refresh();return true end
    end
    local old = table.remove(self.route_stack)
    if old then
        local s = self.app.state
        s.extension_screen, s.extension_params = old.id, old.params
        s.scroll[self.app:scroll_key()] = old.scroll
        self:refresh()
    else
        U:close(self)
    end
    return true
end

function Overlay:onClose() return self:back() end
function Overlay:onCloseWidget()
    self.closed = true
    if self._scroll_list_render then U:unschedule(self._scroll_list_render) end
    self.hitboxes = {}
    self.app.state.sheet = nil
    self.route_stack = {}
    if self.host._extension_book_overlay == self then self.host._extension_book_overlay = nil end
    U:setDirty("all", "ui", self.dimen)
end

function Overlay:paintTo(bb, x, y)
    self:getSize()
    self.hitboxes, self.list_bounds, self.scrollbar, self.content_pager = {}, nil, nil, nil
    self.ext_canvas, self.paged, self.scroll_step, self.swipe_step = nil, nil, nil, nil
    self.max_scroll, self.dithered = 0, nil
    local state = self.app.state
    if state.extension_screen then
        local w,h = self.dimen.w,self.dimen.h
        local top = Theme.metrics().titlebar_h
        P.rect(bb,x,y,w,h,Theme.bg)
        local key = self.app:scroll_key()
        self.max_scroll = Screen.draw(self,bb,x,y+top,w,h-top,state.scroll[key] or 0) or 0
        state.scroll[key] = math.min(state.scroll[key] or 0,self.max_scroll)
        P.rect(bb,x,y,w,top,Theme.bg)
        local pad=Kit.pad()
        Icons.center(bb,"back",x+pad,y,Kit.u(36),top,Kit.u(18))
        local spec=require("kt/platform/extensions").screen(state.extension_screen)
        P.hit(self,x,y,Kit.u(64),top,function()self:back(spec and spec.chrome=="immersive")end,"ext:host_back")
        P.vcenter_text(bb,Screen.title(self.app),x+pad+Kit.u(48),y,w-pad*2-Kit.u(48),top,"title")
        Kit.double_rule(bb,x,y+top,w)
    end
    if state.sheet then Sheets.draw(self,bb) end
end

-- Close only widgets opened by this API in this book session. Native input
-- & file pickers close their own keyboard and free their own resources.
function Overlay.track(app, widget)
    if widget and app.state.book_active then
        app._extension_book_dialogs = app._extension_book_dialogs or setmetatable({}, {__mode="k"})
        app._extension_book_dialogs[widget] = true
    end
    return widget
end

-- Native Library export is a dialog, not navigation to an AppView page.
-- Bind it to this ReaderUI and this lifetime of the extension host. close_all
-- invalidates even a choice that was accepted but has not yet run next tick.
function Overlay.export_guard(app)
    local ui = reader(app)
    if not ui or not shown(ui) then return nil, "reader_unavailable" end
    for i = #U._window_stack, 1, -1 do
        local widget = U._window_stack[i].widget
        if not widget.toast then
            if widget ~= ui and (widget ~= app._extension_book_overlay or
                    (widget.app and widget.app.state.sheet)) then return nil, "busy" end
            break
        end
    end
    app._extension_book_dialogs = app._extension_book_dialogs or setmetatable({}, {__mode="k"})
    local lifetime = app._extension_book_dialogs
    return function()
        return app._extension_book_dialogs == lifetime and app.state.book_active
            and reader(app) == ui and shown(ui)
    end
end

function Overlay.export_picker(app, new_chooser, path, on_pick)
    local live, reason = Overlay.export_guard(app)
    if not live then return nil, reason end
    local picker = new_chooser{
        select_directory = true, select_file = false, path = path,
        -- Folder-management dialogs belong to FileManager. In the reader
        -- keep both Home gestures inside the existing directory picker.
        showPlusMenu = function(self) self:goHome() end,
        onConfirm = function(dir)
            -- PathChooser calls us BEFORE closing both its ButtonDialog and
            -- itself. Don't open an overwrite prompt underneath either one.
            if dir and dir ~= "" then
                U:nextTick(function() if live() then on_pick(dir) end end)
            end
        end,
    }
    local canvas = app._extension_book_overlay
    if canvas and shown(canvas) then
        -- PathChooser and its child ButtonDialog are both ordinary windows.
        -- Leave the Canvas in its original stack slot, but temporarily let
        -- these native widgets stack above it. No global widget is patched.
        local priority, closed = canvas.modal, picker.onCloseWidget
        picker.onCloseWidget = function(self, ...)
            canvas.modal = priority
            if closed then return closed(self, ...) end
        end
        canvas.modal = false
    end
    Overlay.track(app, picker)
    U:show(picker)
    return true
end

function Overlay.blocks_reload(app)
    if app._extension_book_overlay and shown(app._extension_book_overlay) then return true end
    local dialogs=app._extension_book_dialogs
    if dialogs then
        for _,win in ipairs(U._window_stack or {}) do
            if dialogs[win.widget] then return true end
        end
    end
    return false
end

function Overlay.close_all(app)
    local dialogs = app._extension_book_dialogs
    app._extension_book_dialogs = nil
    if dialogs then
        -- PathChooser owns the native confirmation created on folder hold.
        -- Close the child first; do not disturb unrelated windows.
        local children = {}
        for widget in pairs(dialogs) do
            if widget.button_dialog then children[widget.button_dialog] = true end
        end
        for i = #(U._window_stack or {}), 1, -1 do
            local win = U._window_stack[i]
            if win and (dialogs[win.widget] or children[win.widget]) then U:close(win.widget) end
        end
    end
    local view = app._extension_book_overlay
    if view and shown(view) then U:close(view) end
    app._extension_book_overlay = nil
end

return Overlay
