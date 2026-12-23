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
    local own, global
    if kind == "book" then
        own, global = s.current_chat_book_theme_id, s.settings.book_theme_id
    else
        own, global = s.current_chat_bubble_theme_id, s.settings.bubble_theme_id
    end
    if s.current_chat_path and type(own) == "string" and own ~= "" then return own, "chat" end
    return global, "global"
end

-- Render the selected look on an isolated sample, through the same rendering
-- engines as the live List and Book. Never paint a guessed representation.
local function preview(app, bb, x, y, w, h, kind, theme)
    local mode = kind == "chat" and "list" or "book"
    local renderer = require("kt/platform/ext_api").theme(app.state.settings, mode)
    local caption
    if kind == "book" then
        caption = renderer and _("Experimental Book preview · reader controls omitted")
            or _("Book content preview · reader controls omitted")
    else
        caption = renderer and _("Experimental theme · message preview") or _("Message content preview")
    end
    local cap_h = caption and (Theme.line_h("support") + u(5)) or 0
    if cap_h > 0 then
        P.center_text_box(bb, caption, x, y+h-cap_h, w, cap_h, "support", { color=Theme.muted })
    end
    local path = kind == "chat" and "ktui/chat_preview" or "ktui/book_preview"
    local ok, result = pcall(function()
        return require(path).render(app, bb, x, y, w, h-cap_h, theme, renderer)
    end)
    if not ok or not result then
        P.rect(bb, x, y, w, h-cap_h, Theme.panel)
        P.center_text_box(bb, _("Preview unavailable"), x, y, w, h-cap_h, "support", { color=Theme.muted })
    end
    -- A frame is UI chrome, not part of the sample document.
    P.stroke(bb, x, y, w, h-cap_h, math.max(1, u(1)), Theme.hairline)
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
    if entry and (draft or (current and current ~= "")) then
        local module = kind == "book" and require("kt/modes/book/theme") or require("ktui/chat_theme")
        theme = module.normalize(entry.theme)
    else
        -- No explicit stored choice: the Book's settings still define its
        -- effective look; List falls back to the normalized script look.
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

function Appearance.clear(app)
    for _, path in ipairs({"ktui/chat_preview", "ktui/book_preview"}) do
        local module = package.loaded[path]
        if type(module) == "table" and module.clear then module.clear(app) end
    end
end

return Appearance
