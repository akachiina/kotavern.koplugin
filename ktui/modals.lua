-- Dialog/popup wrappers for KOTavern.
-- Adapted from ZenPM (zenpm.koplugin/ui/modals.lua)

local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local UIManager = require("ui/uimanager")
local _ = require("kt/core/i18n").t

local Icons = require("ktui/icons")

local Modals = {}
local status_modal = nil
local ok_android = pcall(require, "android")

local function show_input_dialog(dialog)
    UIManager:show(dialog)
    if not ok_android then
        dialog:onShowKeyboard()
    end
end

function Modals.info(text)
    UIManager:show(InfoMessage:new{ text = text })
    Modals.close_status()
end

function Modals.show_update_notice(text, on_close, on_history)
    local TextViewer = require("ui/widget/textviewer")
    local dialog
    dialog = TextViewer:new{
        title = _("What's new"),
        text = text,
        buttons_table = { {
            { text = _("Recent history"), callback = function()
                dialog:onClose()
                if on_history then UIManager:nextTick(on_history) end
            end },
            { text = _("OK"), callback = function() dialog:onClose() end },
        } },
        close_callback = on_close,
    }
    UIManager:show(dialog)
    return dialog
end



function Modals.status(text)
    Modals.close_status()
    status_modal = InfoMessage:new{
        text = text,
        dismissable = false,
        timeout = 60,
        flush_events_on_show = true,
    }
    UIManager:show(status_modal)
    return status_modal
end

function Modals.close_status()
    if status_modal then
        UIManager:close(status_modal)
        status_modal = nil
    end
end

-- Close before a deferred callback when it may open another dialog.
function Modals.confirm(text, ok_text, ok_callback, close_before_callback, options)
    local dialog
    dialog = ConfirmBox:new{
        text = text,
        ok_text = ok_text or _("OK"),
        cancel_text = options and (options.cancel_label or _("Cancel")) or nil,
        icon = options and options.danger and "notice-warning" or nil,
        keep_dialog_open = close_before_callback,
        ok_callback = function()
            if close_before_callback then
                UIManager:close(dialog)
                if ok_callback then UIManager:nextTick(ok_callback) end
            elseif ok_callback then
                ok_callback()
            end
        end,
    }
    UIManager:show(dialog)
    Modals.close_status()
    return dialog
end

-- Native read-only text viewer: no input widget or keyboard. Context actions
-- close the viewer before running so subsequent dialogs keep the right layer.
function Modals.read(spec, modal)
    local TextViewer = require("ui/widget/textviewer")
    local viewer, rows = nil, {}
    for _,action in ipairs(spec.actions or {}) do
        rows[#rows+1] = {{text=action.label, callback=function()
            viewer:onClose()
            UIManager:nextTick(action.on_tap)
        end}}
    end
    rows[#rows+1] = {{text=_("Close"), callback=function() viewer:onClose() end}}
    viewer = TextViewer:new{
        title=spec.title, text=spec.text, force_txt=true, modal=modal, show_menu=false,
        buttons_table=rows, close_callback=spec.on_close,
        title_multilines=true,
    }
    UIManager:show(viewer)
    return viewer
end

-- Single-line input. clear_callback adds a leading Clear button (ZenPM
-- pattern: used by search prompts so the user can wipe the filter inline).
-- multiline adds allow_newline (Enter inserts a line break instead of firing
-- the OK button - KOReader's own tradeoff; scrolling stays swipe N/S).
-- "auto" keeps native content/keyboard-aware sizing for an existing message.
function Modals.input(title, input, hint, ok_text, callback, clear_callback, multiline, clear_label, options, track, modal)
    local dialog
    local buttons = {
        {
            {
                text = _("Cancel"),
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = ok_text or _("OK"),
                is_enter_default = true,
                callback = function()
                    local text = dialog:getInputText()
                    if options and options.required_hint and not text:find("%S") then
                        require("ktui/notify").toast(options.required_hint, "notice")
                        return
                    end
                    UIManager:close(dialog)
                    callback(text)
                end,
            },
        },
    }
    if clear_callback then
        table.insert(buttons, 1, {
            {
                text = clear_label or _("Clear"),
                callback = function()
                    UIManager:close(dialog)
                    clear_callback()
                end,
            },
        })
    end
    local context = options and options.context
    local description, context_width
    if type(context)=="string" and context~="" then
        -- Only a short, single-line excerpt occupies the editor. The entire
        -- text remains available on demand, including original newlines.
        local Widgets = require("ktui/widgets")
        local excerpt = context:gsub("%s+", " ")
        local Device = require("device")
        local screen_w,screen_h=Device.screen:getWidth(),Device.screen:getHeight()
        context_width = math.floor(screen_w*0.85)
        description = Widgets.fit_text(Widgets.truncate(excerpt, 160),
            math.floor(context_width * 0.80), "support")
        local context_button={text=_("View context"), callback=function()
            local visible = dialog:isKeyboardVisible()
            if visible then dialog:onCloseKeyboard() end
            local viewer = Modals.read({title=_("Context"),text=context,on_close=function()
                if UIManager:isWidgetShown(dialog) and visible then dialog:onShowKeyboard() end
            end}, modal)
            if track then track(viewer) end
        end}
        if screen_w>screen_h and context_width>=Device.screen:scaleBySize(420) then
            table.insert(buttons[#buttons],2,context_button)
        else
            table.insert(buttons,1,{context_button})
        end
    end
    dialog = InputDialog:new{
        title = title,
        modal = modal,
        width = context_width,
        description = description,
        input = input or "",
        input_hint = hint,
        input_type = "text",
        allow_newline = multiline and true or false,
        -- Without text_height the dialog sizes the box by its CONTENT, so an
        -- empty multiline input still paints one row (allow_newline alone is
        -- not enough). 160 scaled px ~= 5 lines: KOReader core precedent
        -- (filemanagerbookinfo.lua).
        text_height = not description and multiline and multiline ~= "auto" and require("device").screen:scaleBySize(160) or nil,
        use_available_height = description ~= nil or (options and options.fit_height == true),
        keyboard_visible = not ok_android,
        buttons = buttons,
    }
    show_input_dialog(dialog)
    return dialog
end

function Modals.multi_input(title, fields, ok_text, callback)
    local dialog
    local buttons = {
        {
            {
                text = _("Cancel"),
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = ok_text or _("OK"),
                is_enter_default = true,
                callback = function()
                    local values = dialog:getFields()
                    UIManager:close(dialog)
                    if callback then callback(values) end
                end,
            },
        },
    }
    dialog = MultiInputDialog:new{
        title = title,
        fields = fields,
        keyboard_visible = not ok_android,
        buttons = buttons,
    }
    show_input_dialog(dialog)
end

-- Search input with a close icon in the title bar and tap-outside-to-close.
function Modals.search(title, input, hint, callback)
    local dialog
    dialog = InputDialog:new{
        title = title,
        input = input or "",
        input_hint = hint,
        keyboard_visible = not ok_android,
        title_bar_left_icon = "close",
        title_bar_left_icon_tap_callback = function()
            UIManager:close(dialog)
        end,
        buttons = {
            {
                {
                    text = Icons.inline_label("search", _("Search")),
                    is_enter_default = true,
                    callback = function()
                        local text = dialog:getInputText()
                        UIManager:close(dialog)
                        callback(text)
                    end,
                },
            },
        },
    }
    function dialog:onTap(arg, ges)
        if ges.pos:notIntersectWith(self.dialog_frame.dimen) then
            UIManager:close(self)
            return true
        end
        return InputDialog.onTap(self, arg, ges)
    end
    show_input_dialog(dialog)
end

-- The update prompt's three actions, as ButtonDialog button rows. Pure (no
-- widget), so the headless harness can assert the actions and their order.
function Modals.update_prompt_rows(tag, on_update, on_later, on_cancel)
    local rows = {}
    local function row(text, callback)
        return { { text = text, callback = callback } }
    end
    rows[1] = row(_("Update now"), on_update)
    rows[2] = row(_("Remind me later"), on_later)
    rows[3] = row(_("Cancel"), on_cancel)
    return rows
end

-- The native update prompt: three stacked buttons (now / later / cancel).
-- Built separately from the show call so the headless harness can inspect
-- the construction without putting a real dialog on the screen.
function Modals.build_update_prompt(tag, on_update, on_later, on_cancel)
    local dialog
    local rows = Modals.update_prompt_rows(tag, on_update, on_later, on_cancel)
    for _ri, r in ipairs(rows) do
        for _bi, button in ipairs(r) do
            local action = button.callback
            button.callback = function()
                UIManager:close(dialog)
                if action then action() end
            end
        end
    end
    dialog = ButtonDialog:new{
        title = _("Update available") .. " " .. tostring(tag or ""),
        title_align = "center",
        buttons = rows,
    }
    return dialog
end

function Modals.update_prompt(tag, on_update, on_later, on_cancel)
    UIManager:show(Modals.build_update_prompt(tag, on_update, on_later, on_cancel))
end

-- Keep a shortcut group readable using ButtonTable's actual equal-width cells.
-- Measure only multi-action rows, with the current native button face (including
-- changes applied by the host). A very long individual label can still ellipsize.
local function fit_shortcuts(buttons, line, dialog_width)
    local Button = require("ui/widget/button")
    local ButtonTable = require("ui/widget/buttontable")
    local Font = require("ui/font")
    local Size = require("ui/size")
    local Text = require("ui/widget/textwidget")
    local width = dialog_width - 2 * (Size.border.window + Size.padding.button)
    local face = Font:getFace(Button.text_font_face, Button.text_font_size)
    local function label_width(item, at_face)
        local text = Text:new{ text = item.text, face = at_face, bold = Button.text_font_bold }
        local pad = item.align == "left" and Size.padding.large or Size.padding.button
        local w = text:getSize().w + 2 * pad
        text:free()
        return w
    end
    local need = {}
    for i, item in ipairs(line) do
        item.avoid_text_truncation = false
        need[i] = label_width(item, face)
    end
    local function fits(first, n)
        local cell = math.floor((width - (n - 1) * ButtonTable.sep_width) / n)
        for i = first, first + n - 1 do if need[i] > cell then return false end end
        return true
    end
    local first = 1
    while first <= #line do
        local remaining = #line - first + 1
        local n = remaining
        while n > 1 and not fits(first, n) do n = n - 1 end
        -- Prefer 3 + 2 to 4 + 1 when both trailing labels fit as a pair.
        if n > 2 and remaining - n == 1 and fits(#line - 1, 2) then n = n - 1 end
        local group = {}
        for i = first, first + n - 1 do group[#group + 1] = line[i] end
        buttons[#buttons + 1] = group
        first = first + n
    end
    -- At sub-unit scales, a cached synthetic bold face may report its previous
    -- size. Button's own loop then requests the same size forever. Preserve its
    -- normal fitting for every single action unless that specific loop stalls.
    if not Font:getAdjustedFace(face, Button.text_font_bold).wants_bold then return end
    return function(item)
        if label_width(item, face) <= width then return end
        local stalled = false
        for size = Button.text_font_size - 1, 8, -1 do -- Button's native lower bound
            local smaller = Font:getFace(Button.text_font_face, size)
            local adjusted = Font:getAdjustedFace(smaller, Button.text_font_bold)
            stalled = stalled or adjusted.orig_size > size
            if label_width(item, smaller) <= width then
                if stalled then item.font_size = size; item.avoid_text_truncation = false end
                return
            end
        end
        -- If not even one line at the native minimum fits, keep normal-sized
        -- ellipsized text rather than shrinking a long unbroken name to 8.
        if stalled then item.avoid_text_truncation = false end
    end
end

-- Native ButtonDialog menu (ZenPM's Modals.actions). opts:
--   rows = { { text, icon, align, checked_func, callback } }
--   anchor (Geom from the tapped hitbox), anchor_right (hang left off anchor)
--   compact + compact_min_width, align, title + title_icon (icon + title row),
--   show_cancel (default true), cancel_callback
--   wrap_shortcuts: fit grouped actions using native label widths
function Modals.actions(title, rows, options)
    options = options or {}
    local dialog
    local Screen = require("device").screen
    local width, fit_single
    if options.wrap_shortcuts then
        width = ButtonDialog.width or math.floor(math.min(Screen:getWidth(), Screen:getHeight())
            * (ButtonDialog.width_factor or 0.9))
    end
    local anchor = options.anchor
    if anchor and options.anchor_right then
        local source = anchor
        anchor = function()
            local content = dialog and dialog.movable and dialog.movable[1]
            local content_w = content and content:getSize().w or 0
            -- MovableContainer expects a Geom (reads its fields/methods).
            return require("ui/geometry"):new{
                x = source.x + source.w - content_w - require("device").screen:scaleBySize(8),
                y = source.y,
                w = source.w,
                h = source.h,
            }
        end
    end
    local buttons = {}
    local function button(row)
        return {
            text = row.icon and Icons.inline_label(row.icon, row.text) or row.text,
            align = row.align or options.align,
            checked_func = row.checked_func,
            enabled = row.enabled ~= false,
            callback = function()
                UIManager:nextTick(function()
                    UIManager:close(dialog)
                    if row.callback then row.callback() end
                end)
            end,
        }
    end
    for _i, row in ipairs(rows or {}) do
        local line = {}
        -- `buttons` puts several side by side.
        for _j, item in ipairs(row.buttons or { row }) do line[#line + 1] = button(item) end
        if width and #line > 1 then
            fit_single = fit_shortcuts(buttons, line, width)
        else
            buttons[#buttons + 1] = line
        end
    end
    if options.show_cancel ~= false then
        table.insert(buttons, {
            {
                text = _("Cancel"),
                callback = function()
                    UIManager:close(dialog)
                    if options.cancel_callback then options.cancel_callback() end
                end,
            },
        })
    end
    local dialog_title = title
    if options.title_icon then
        dialog_title = nil
    end
    if fit_single then
        for _, line in ipairs(buttons) do
            if #line == 1 and line[1].avoid_text_truncation == nil then fit_single(line[1]) end
        end
    end
    dialog = ButtonDialog:new{
        title = dialog_title,
        width = width,
        buttons = buttons,
        anchor = anchor,
        shrink_min_width = options.compact_min_width and Screen:scaleBySize(options.compact_min_width) or nil,
        shrink_unneeded_width = options.compact,
    }
    if options.title_icon then
        local icon_size = Screen:scaleBySize(28)
        local gap = Screen:scaleBySize(8)
        local HorizontalGroup = require("ui/widget/horizontalgroup")
        local HorizontalSpan = require("ui/widget/horizontalspan")
        local IconWidget = require("ui/widget/iconwidget")
        local LeftContainer = require("ui/widget/container/leftcontainer")
        local TextWidget = require("ui/widget/textwidget")
        local Font = require("ui/font")
        local Geom = require("ui/geometry")
        dialog:addWidget(LeftContainer:new{
            not_focusable = true,
            dimen = Geom:new{
                w = dialog:getAddedWidgetAvailableWidth(),
                h = icon_size,
            },
            HorizontalGroup:new{
                align = "center",
                IconWidget:new{
                    file = options.title_icon,
                    width = icon_size,
                    height = icon_size,
                },
                HorizontalSpan:new{ width = gap },
                TextWidget:new{
                    text = title,
                    face = Font:getFace("infofont"),
                },
            },
        })
    end
    UIManager:show(dialog)
end

-- A number the user spins, with KOReader's own SpinWidget (the same picker
-- the reader uses for font size, margins...). Numeric settings use this
-- instead of a hardcoded list of candidate values.
-- o = { title, info, value, min, max, step, unit, default, ok_text, callback }
function Modals.number(o)
    o = o or {}
    local SpinWidget = require("ui/widget/spinwidget")
    local step = tonumber(o.step) or 1
    if step <= 0 then step = 1 end
    local widget = SpinWidget:new{
        modal = o.modal,
        close_callback = o.on_close,
        title_text = tostring(o.title or ""),
        info_text = o.info,
        value = tonumber(o.value) or tonumber(o.min) or 0,
        value_min = tonumber(o.min) or 0,
        value_max = tonumber(o.max) or 1000,
        value_step = step,
        value_hold_step = step * 5,
        unit = o.unit,
        default_value = o.default,
        ok_text = o.ok_text,
        callback = function(spin)
            if o.callback then o.callback(spin.value) end
        end,
    }
    UIManager:show(widget)
    return widget
end

return Modals
