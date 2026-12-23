-- Settings > Appearance: one screen with three tabs (App, Chat, Book). The
-- chat and book tabs preview a look before applying it to this chat or to
-- every chat.

local P = require("ktui/primitives")
local Theme = require("ktui/theme")
local Kit = require("ktui/kit")
local _ = require("kt/core/i18n").t

local Appearance = {}

local u = Kit.u
local SHOWN_LOOKS = 3

local function looks(kind)
    local Storage = require("kt/files/storage")
    local builtins = kind == "book" and require("kt/modes/book/theme").BUILTINS()
        or require("ktui/chat_theme").BUILTINS()
    local mine = (kind == "book" and Storage.list_book_themes() or Storage.list_chat_themes()) or {}
    local book_names = { ["builtin:default"] = _("Default"), ["builtin:novel"] = _("Novel"),
        ["builtin:compact"] = _("Compact") }
    local out = {}
    for _i, entry in ipairs(builtins) do
        out[#out + 1] = { id = entry.id, theme = entry.theme,
            name = kind == "book" and book_names[entry.id] or entry.name }
    end
    if kind == "chat" then
        for _i, entry in ipairs(require("ktui/theme_pack").list()) do out[#out + 1] = entry end
    end
    for _i, entry in ipairs(mine) do out[#out + 1] = entry end
    return out
end

local function find_look(list, id)
    for _i, entry in ipairs(list) do
        if entry.id == id then return entry end
    end
end

-- The id in effect here: the chat's own look, else the default one.
local function active_id(app, kind)
    local s = app.state
    local own = kind == "book" and s.current_chat_book_theme_id or s.current_chat_bubble_theme_id
    if s.current_chat_path and type(own) == "string" and own ~= "" then return own, "chat" end
    local global = kind == "book" and s.settings.book_theme_id or s.settings.bubble_theme_id
    return global, "global"
end

-- Transparent word-wrapped text (a TextBoxWidget with a colored bgcolor
-- flattens to gray, so the colored panels of a look get plain lines).
local function wrapped(bb, value, x, y, w, role, color, max_lines)
    local lines, current = {}, ""
    for word in tostring(value):gmatch("%S+") do
        local try = current == "" and word or (current .. " " .. word)
        if current ~= "" and P.text_size(try, w * 2, role).w > w then
            lines[#lines + 1] = current
            current = word
        else
            current = try
        end
    end
    if current ~= "" then lines[#lines + 1] = current end
    local line_h = Theme.line_h(role)
    local shown = math.min(#lines, max_lines or #lines)
    for i = 1, shown do
        P.text(bb, lines[i], x, y + (i - 1) * line_h, w, role, { color = color })
    end
    return shown * line_h
end

-- A small page drawn with the look's choices: layout of the speakers for the
-- chat, structure and margins for the book.
local function preview(app, bb, x, y, w, h, kind, theme)
    -- The look's own colors (chat themes only): surface, text and the panels.
    local colors = (kind == "chat" and theme.colors) or {}
    local function tint(hex, fallback)
        if type(hex) ~= "string" or hex == "" then return fallback end
        -- Translucent panels (rgba) are flattened over the surface first.
        local ChatTheme = require("ktui/chat_theme")
        local parsed = ChatTheme.parse_color(hex)
        if parsed and parsed.a and parsed.a < 1 then
            hex = ChatTheme.composite(parsed, colors.surface ~= "" and colors.surface or "#ffffff")
        end
        local okc, c = pcall(require("ffi/blitbuffer").colorFromString, hex)
        return okc and c or fallback
    end
    local ink = tint(colors.text, Theme.ink)
    local palette = kind == "chat" and Theme.chat_palette(theme.style)
    local surface = tint(colors.surface, palette and palette.bg or Theme.panel)
    P.border(bb, x, y, w, h, math.max(1, u(1)), Theme.ink, nil, surface)
    local pad = u(16)
    local inner_x, inner_w = x + pad, w - pad * 2
    local line = Theme.line_h("serif")
    local cy = y + pad
    local bottom = y + h - pad
    local function fits(height) return cy + height <= bottom end
    local function text(value, tx, tw, role, opts)
        local height = line * 2
        if not fits(line) then return end
        opts = opts or {}
        if kind == "chat" then
            cy = cy + wrapped(bb, value, tx, cy, tw, role, ink, 2)
            return
        end
        opts.color = opts.color or ink
        local size = P.paragraph(bb, value, tx, cy, tw, math.min(height, bottom - cy), role, opts)
        cy = cy + size.h
    end
    local name = app.state.current_character or "Seraphina"
    local reply = _("The rain has not let up all evening. Sit by the fire.")
    local mine = _("Is there anything warm?")

    if kind == "book" then
        local margin = ({ narrow = 0, normal = u(16), wide = u(40) })[theme.margin] or u(16)
        inner_x, inner_w = inner_x + margin, inner_w - margin * 2
        if theme.message_title ~= "none" and fits(Theme.line_h("heading")) then
            P.center_text(bb, name, inner_x, cy, inner_w, "heading")
            cy = cy + Theme.line_h("heading") + u(6)
        end
        text(reply, inner_x, inner_w, "serif", { align = theme.justify and "justify" or "left" })
        if theme.separator == "ornament" and fits(line) then
            P.center_text(bb, "❧", inner_x, cy, inner_w, "serif")
            cy = cy + line
        elseif theme.separator == "line" then
            Kit.rule(bb, inner_x, cy + u(6), inner_w)
            cy = cy + u(14)
        else
            cy = cy + u(10)
        end
        if theme.user_style ~= "hidden" then
            local indent = theme.user_style == "plain" and 0 or u(24)
            text(mine, inner_x + indent, inner_w - indent, theme.user_style == "quote" and "quote" or "serif")
        end
        return
    end

    local function speaker(label, sx, sw)
        if not fits(Theme.line_h("label")) then return end
        Kit.caps(bb, label, sx, cy, sw, ink)
        cy = cy + Theme.line_h("label") + u(4)
    end
    if theme.style == "balloons" or theme.style == "bubbles" then
        local alternating = theme.style == "balloons"
        local col_w = math.floor(inner_w * (theme.chat_width or 100) / 100)
        local left = inner_x + math.floor((inner_w - col_w) / 2)
        local persona = app._active_persona and app:_active_persona()
        local rows = { { reply, name }, { mine, persona and persona.name or _("You") } }
        for index, row in ipairs(rows) do
            local user = index == 2
            local bx, width = left, col_w
            if alternating then bx, width = require("ktui/chat_theme").balloon_bounds(left, col_w, user) end
            local height = line * 2 + u(16)
            if not fits(height) then break end
            local panel = user and colors.user_panel or colors.ai_panel
            P.border(bb, bx, cy, width, height, math.max(1, u(alternating and 2 or 1)),
                tint(colors.border, alternating and ink or Theme.muted), Theme.bubble_radius_px(theme.bubble_radius),
                tint(panel, user and palette.panel_user or palette.panel))
            local tx = bx + u(10)
            local ty = cy + u(8)
            if not alternating then
                if theme.show_avatars then
                    local size = math.min(line + u(6), math.floor(width * 0.16))
                    require("ktui/widgets").avatar(bb, tx, ty, size, nil, row[2],
                        tint(panel, user and palette.panel_user or palette.panel), theme.avatar_shape)
                    tx = tx + size + u(8)
                end
                P.text(bb, row[2], tx, ty, bx + width - tx - u(8), "tiny", { bold = true, color = ink })
                ty = ty + Theme.line_h("tiny")
            end
            wrapped(bb, row[1], tx, ty, math.max(1, bx + width - tx - u(8)), "body", ink, alternating and 2 or 1)
            cy = cy + height + u(10)
        end
        return
    end
    speaker(name, inner_x, inner_w)
    text(reply, inner_x, inner_w, "serif")
    cy = cy + u(10)
    local indent = theme.style == "script" and u(43) or 0
    local top = cy
    local persona = app._active_persona and app:_active_persona()
    speaker(persona and persona.name or _("You"), inner_x + indent, inner_w - indent)
    text(mine, inner_x + indent, inner_w - indent, "serif")
    if indent > 0 and cy > top then P.rect(bb, inner_x + indent - u(14), top, u(4), cy - top, Theme.ink) end
end

local function app_tab(view, bb, x, y, w)
    local app = view.app
    local s = app.state.settings
    local row_h = Kit.row_h()
    local cy = y
    local function row(id, title, value, on_tap)
        Kit.row(view, bb, { x = x, y = cy, w = w, title = title, value = value, chevron = true,
            id = "appearance:" .. id, on_tap = on_tap })
        cy = cy + row_h
    end
    row("theme", _("Theme"), s.theme == "inverted" and _("Inverted") or _("Light"), function()
        app:choose_setting("theme", _("Theme"), {
            { label = _("Light"), value = "light" },
            { label = _("Inverted"), value = "inverted" },
        })
    end)

    -- Font size: stepped in place so the effect is seen at once.
    P.vcenter_text(bb, _("Font size"), x, cy, w, row_h, "control_bold")
    local side = u(56)
    local function step(id, glyph, bx, delta)
        P.center_text_box(bb, glyph, bx, cy, side, row_h, "heading")
        P.hit(view, bx, cy, side, row_h, function()
            local size = (tonumber(s.base_font_size) or 18) + delta
            size = math.max(Theme.MIN_BASE_FONT_SIZE, math.min(Theme.MAX_BASE_FONT_SIZE, size))
            app:save_setting("base_font_size", size)
            app:refresh(true)
        end, "appearance:" .. id)
    end
    step("font_plus", "+", x + w - side, 1)
    P.center_text_box(bb, tostring(s.base_font_size), x + w - side * 2, cy, side, row_h, "control")
    step("font_minus", "−", x + w - side * 3, -1)
    Kit.rule(bb, x, cy + row_h - math.max(1, u(1)), w)
    cy = cy + row_h

    local Pages = require("ktui/pages")
    local choices = Pages.chat_mode_choices()
    local mode_title = _("List")
    for _i, mode in ipairs(choices) do
        if mode.id == s.chat_mode then mode_title = mode.title end
    end
    row("chat_mode", _("Chat mode"), mode_title, function()
        local actions = {}
        for _i, mode in ipairs(choices) do
            actions[#actions + 1] = { label = mode.title, icon = mode.icon,
                checked = s.chat_mode == mode.id,
                on_tap = function() app:set_chat_mode(mode.id) end }
        end
        require("ktui/sheets").show(app, { title = _("Chat mode"), actions = actions })
    end)
    row("dashboard", _("Dashboard"), nil, function() app:navigate("settings_dashboard") end)
end

local function look_tab(view, bb, x, y, w, h, kind)
    local app = view.app
    local has_chat = app.state.current_chat_path ~= nil
    local list = looks(kind)
    local current, scope = active_id(app, kind)
    app.state.appearance_draft = app.state.appearance_draft or {}
    local draft = app.state.appearance_draft[kind]
    if draft and not find_look(list, draft) then draft = nil end
    -- No stored choice means the plain look of the mode.
    local plain = kind == "book" and "builtin:default" or "builtin:script"
    local picked = draft or ((current and current ~= "") and current or plain)

    local entry = find_look(list, picked)
    local theme
    if entry then
        local module = kind == "book" and require("kt/modes/book/theme") or require("ktui/chat_theme")
        theme = module.normalize(entry.theme)
    else
        theme = kind == "book" and app:book_theme() or app:chat_look()
    end

    local row_h, button_h = Kit.row_h(), Theme.btn_h()
    local summary = app:appearance_summary(kind)
    local rows = {
        { id = "adjust", title = kind == "book" and _("Font, margins and cover")
              or _("Width, font and colors"),
          on_tap = function()
              -- Edit the look that is picked, not the one still in effect:
              -- a pending pick is applied first so the editor opens on it.
              local pending = app.state.appearance_draft[kind]
              if pending then
                  app:appearance_apply(kind, pending, scope)
                  app.state.appearance_draft[kind] = nil
              end
              app:appearance_open_editor(kind, scope)
          end },
        { id = "all_looks", title = _("All themes"), value = summary.name, on_tap = function()
              app.state.appearance_scope = scope
              require("ktui/pages").appearance_look_sheet(app, kind)
          end },
    }
    if kind == "book" and has_chat then
        rows[#rows + 1] = { id = "see_book", title = _("See in book"),
            on_tap = function() app:open_book(app.state.current_chat_path) end }
    end

    local gap = u(10)
    local rows_h = #rows * row_h
    local fixed = rows_h + button_h * 2 + gap * 4
    local preview_h = math.min(u(260), h - fixed)
    local cy = y + gap
    if preview_h >= u(90) then
        preview(app, bb, x, cy, w, preview_h, kind, theme)
        cy = cy + preview_h + gap
    end

    -- The looks at hand: the first ones, with the picked one always among them.
    local shown = {}
    for i = 1, math.min(SHOWN_LOOKS, #list) do shown[i] = list[i] end
    if entry and not find_look(shown, picked) then shown[#shown] = entry end
    local count = #shown + 1
    local chip_w = math.floor((w - gap * (count - 1)) / count)
    local cx = x
    local function chip(label, selected, on_tap, id)
        Kit.button(view, bb, { x = cx, y = cy, w = chip_w, h = button_h, label = label,
            kind = selected and "primary" or "secondary", on_tap = on_tap, id = id })
        cx = cx + chip_w + gap
    end
    for _i, look in ipairs(shown) do
        chip(look.name or "?", look.id == picked, function()
            app.state.appearance_draft[kind] = look.id
            app:refresh(true)
        end, "appearance_look:" .. look.id)
    end
    chip(_("+ Mine"), false, function() app:appearance_new(kind, scope) end, "appearance:new")
    cy = cy + button_h + gap

    for _i, item in ipairs(rows) do
        Kit.row(view, bb, { x = x, y = cy, w = w, title = item.title, value = item.value,
            chevron = true, id = "appearance:" .. item.id, on_tap = item.on_tap })
        cy = cy + row_h
    end

    -- Apply: nothing to do until a look other than the one in effect is picked.
    local by = y + h - button_h - gap
    if not draft then
        local note = not has_chat and _("No chat open")
            or (scope == "chat" and _("defined in this chat") or _("follows the default"))
        P.center_text_box(bb, note, x, by, w, button_h, "support")
        return
    end
    local function apply(target)
        app:appearance_apply(kind, draft, target)
        app.state.appearance_draft[kind] = nil
        app:refresh(true)
    end
    local half = math.floor((w - gap) / 2)
    if has_chat then
        Kit.button(view, bb, { x = x, y = by, w = half, h = button_h, label = _("Only this chat"),
            kind = "secondary", on_tap = function() apply("chat") end, id = "appearance:apply_chat" })
    end
    Kit.button(view, bb, { x = has_chat and (x + half + gap) or x, y = by,
        w = has_chat and half or w, h = button_h, label = _("Apply to all"), kind = "primary",
        on_tap = function() apply("global") end, id = "appearance:apply_all" })
end

function Appearance.draw(view, bb, x, y, w, h)
    local app = view.app
    local tab = app.state.appearance_tab or "app"
    local items = {}
    for _i, item in ipairs({ { "app", _("App") }, { "chat", _("Chat") }, { "book", _("Book") } }) do
        items[#items + 1] = { label = item[2], active = tab == item[1], id = "appearance_tab:" .. item[1],
            on_tap = function()
                app.state.appearance_tab = item[1]
                app:refresh(true)
            end }
    end
    local tabs_h = Kit.tabs(view, bb, { x = x, y = y, w = w, items = items })
    local bx, bw = x + Kit.pad(), w - Kit.pad() * 2
    if tab == "app" then
        app_tab(view, bb, bx, y + tabs_h, bw)
    else
        look_tab(view, bb, bx, y + tabs_h, bw, h - tabs_h, tab)
    end
    return 0
end

return Appearance
