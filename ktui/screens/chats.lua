-- Conversations: who you were talking to and the last thing said, newest
-- first or grouped by character, with a selection mode for batch actions.

local P = require("ktui/primitives")
local Theme = require("ktui/theme")
local Kit = require("ktui/kit")
local Scroll = require("ktui/scroll")
local Widgets = require("ktui/widgets")
local Thumbs = require("ktui/thumbs")
local _ = require("kt/core/i18n").t

local Chats = {}

local u = Kit.u

-- "14:32" today, "12/12" this year, "12/12/25" before. `now` is injectable.
function Chats.when(ts, now)
    ts = tonumber(ts)
    if not ts or ts <= 0 then return "" end
    now = now or os.time()
    local a, b = os.date("*t", ts), os.date("*t", now)
    if a.year == b.year and a.yday == b.yday then return os.date("%H:%M", ts) end
    if a.year == b.year then return os.date("%d/%m", ts) end
    return os.date("%d/%m/%y", ts)
end

-- The rows of the list for a tab: chats, or character headers followed by
-- their chats. Pure, so the grouping is testable.
function Chats.rows(chats, tab)
    if tab ~= "characters" then
        local out = {}
        for _i, chat in ipairs(chats) do
            if tab ~= "favorites" or chat.favorite then out[#out + 1] = { chat = chat } end
        end
        return out
    end
    local order, groups = {}, {}
    for _i, chat in ipairs(chats) do
        local name = chat.character_name or "?"
        if not groups[name] then
            groups[name] = {}
            order[#order + 1] = name
        end
        table.insert(groups[name], chat)
    end
    table.sort(order, function(a, b) return a:lower() < b:lower() end)
    local out = {}
    for _i, name in ipairs(order) do
        local header = { header = name, count = #groups[name], keep_next = true }
        out[#out + 1] = header
        for _j, chat in ipairs(groups[name]) do out[#out + 1] = { chat = chat, group = header } end
    end
    return out
end

local function selected_count(app)
    local n = 0
    for _p in pairs(app.state.chats_selected or {}) do n = n + 1 end
    return n
end

-- The last few lines of a chat for the preview pane, cached by file time.
local function preview_lines(app, chat)
    local cache = app.state._chat_preview
    if cache and cache.path == chat.path and cache.modified == chat.modified then return cache.lines end
    local lines = {}
    local data = require("kt/files/storage").load_chat(chat.path)
    local msgs = data and data.messages or {}
    for i = math.max(1, #msgs - 3), #msgs do
        local m = msgs[i]
        if m and m.content and m.content ~= "" and not m.is_system then
            local who = m.name
            if not who and m.role ~= "user" then who = chat.character_name or "?" end
            lines[#lines + 1] = { who = who, text = (tostring(m.content):gsub("%s+", " ")) }
        end
    end
    app.state._chat_preview = { path = chat.path, modified = chat.modified, lines = lines }
    return lines
end

local function preview_button_widths()
    return Kit.button_w(_("Resume")), Kit.button_w(_("More"))
end

-- Use physical orientation, not the shape of the body after toolbars.
-- Budget for the row avatar, timestamp, a useful part of a title, and
-- both preview commands at the current font size before splitting.
local function can_split(w, h)
    local screen = Theme.metrics()
    if screen.screen_w <= screen.screen_h then return false end
    local left = math.floor(w * 0.5)
    local pad = Kit.pad() * 2
    local name_w = P.text_size("MMMMMM", nil, "name").w
    local time_w = P.text_size("00/00/00", nil, "control").w
    local resume_w, more_w = preview_button_widths()
    local list_min = pad + Kit.row_h(true) + time_w + u(12) + name_w
    local preview_min = pad + resume_w + more_w + u(10)
    local preview_h = Theme.line_h("heading") + Theme.line_h("support") + Kit.row_h() + u(40)
    return left >= list_min and w - left >= preview_min and h >= preview_h
end

local function draw_preview(view, bb, x, y, w, h, chat)
    local app = view.app
    P.rect(bb, x, y, w, h, Theme.bg)
    local line = math.max(1, u(1))
    P.rect(bb, x, y, line, h, Theme.ink)
    local pad = Kit.pad()
    local px, pw = x + pad, w - pad * 2
    if not chat then
        P.center_text_box(bb, _("Select a conversation"), x, y, w, h, "support", { color = Theme.muted })
        return
    end
    local cy = y + u(14)
    local name = Widgets.fit_text(Widgets.sanitize(chat.character_name or "?"), pw, "heading", { bold = true })
    P.text(bb, name, px, cy, pw, "heading", { bold = true })
    cy = cy + Theme.line_h("heading") + u(2)
    P.text(bb, Widgets.fit_text(Widgets.sanitize(chat.text or chat.name or "") .. "  ·  " .. Chats.when(chat.modified), pw, "support"),
        px, cy, pw, "support", { color = Theme.muted })
    cy = cy + Theme.line_h("support") + u(10)
    Kit.rule(bb, px, cy, pw)
    cy = cy + u(10)
    local btn_h = Kit.row_h() - u(4)
    local bottom = y + h - btn_h - u(14)
    for _i, l in ipairs(preview_lines(app, chat)) do
        if cy + Theme.line_h("label") + Theme.line_h("support") > bottom then break end
        Kit.caps(bb, l.who or _("You"), px, cy, pw)
        cy = cy + Theme.line_h("label") + u(4)
        local room = bottom - cy
        local lines = math.min(3, math.floor(room / Theme.line_h("support")))
        if lines < 1 then break end
        local text = Widgets.fit_text(l.text, pw * lines - u(20), "support")
        local used = P.paragraph(bb, text, px, cy, pw, lines * Theme.line_h("support"), "support")
        cy = cy + lines * Theme.line_h("support") + u(10)
    end
    local resume_w, more_w = preview_button_widths()
    local available = pw - u(10)
    local bw = math.max(resume_w, math.min(available - more_w, math.floor(available * 0.62)))
    Kit.button(view, bb, { x = px, y = bottom, w = bw, h = btn_h, label = _("Resume"), kind = "primary",
        id = "chats:resume", on_tap = function() chat.callback() end })
    Kit.button(view, bb, { x = px + bw + u(10), y = bottom, w = pw - bw - u(10), h = btn_h, label = _("More"),
        kind = "secondary", id = "chats:more", on_tap = function() app:show_chat_list_actions(chat) end })
end

function Chats.draw(view, bb, x, y, w, h, scroll)
    local app = view.app
    P.rect(bb, x, y, w, h, Theme.bg)
    local Storage = require("kt/files/storage")
    local chats = app:chats_visible()
    for _i, chat in ipairs(chats) do
        if chat.favorite == nil then
            chat.favorite = chat.character_path and Storage.is_favorite(chat.character_path) or false
        end
    end
    local query = app.state.chats_query or ""
    local tab = app.state.chats_tab or "recent"
    local rows = Chats.rows(chats, tab)

    local selecting = app.state.chats_selected ~= nil
    local tabs_h = Kit.tabs(view, bb, {
        x = x, y = y, w = w, sheet_title = _("Filter"),
        items = {
            { label = _("Recent"), active = tab == "recent", id = "chats:tab:recent",
              on_tap = function() app:set_chats_tab("recent") end },
            { label = _("Characters"), active = tab == "characters", id = "chats:tab:characters",
              on_tap = function() app:set_chats_tab("characters") end },
            { label = _("Favorites"), active = tab == "favorites", id = "chats:tab:favorites",
              on_tap = function() app:set_chats_tab("favorites") end },
        },
        actions = #chats > 0 and { { label = selecting and _("Cancel") or _("Select"), id = "chats:select",
            on_tap = function() app:toggle_chats_selection() end } } or nil,
    })
    local top, body_h = y + tabs_h, h - tabs_h

    if #rows == 0 then
        local empty
        if query ~= "" then
            empty = { icon = "search", text = _("No chats match your search."),
                action = { label = _("Clear search"), icon = "times", on_tap = function() app:set_chats_query("") end } }
        elseif tab == "favorites" and #chats > 0 then
            empty = { icon = "star", text = _("No favorite characters have chats yet.") .. "\n" .. _("Mark a character as favorite on Home.") }
        else
            empty = { icon = "comments", text = _("No chats yet.") .. "\n" .. _("Open a character card on Home and start a chat."),
                action = { label = _("Open Home"), icon = "home", on_tap = function() app:show_dashboard() end } }
        end
        empty.x, empty.y, empty.w, empty.h = x, top, w, body_h
        Widgets.empty_state(view, bb, empty)
        Scroll.set_list_bounds(view, x, top, w, body_h, body_h)
        return 0
    end

    -- Landscape: the list keeps the left part, the chosen conversation reads on the right.
    local selection_h = selecting and Kit.row_h() + u(10) or 0
    local landscape = can_split(w, body_h - selection_h)
    local list_w = landscape and math.floor(w * 0.5) or w
    local chosen
    if landscape then
        for _i, r in ipairs(rows) do
            if r.chat and r.chat.path == app.state.chats_preview then chosen = r.chat break end
        end
        if not chosen then
            for _i, r in ipairs(rows) do if r.chat then chosen = r.chat break end end
        end
    end

    local bar_h = selection_h
    if selecting then
        local n = selected_count(app)
        local by = y + h - bar_h
        P.rect(bb, x, by, w, bar_h, Theme.bg)
        Kit.rule(bb, x, by, w, Theme.ink)
        local bw = math.floor((w - Kit.pad() * 2 - u(12)) / 2)
        Kit.button(view, bb, { x = x + Kit.pad(), y = by + u(8), w = bw, h = bar_h - u(16),
            label = _("Export") .. " (" .. n .. ")", kind = "secondary", enabled = n > 0, id = "chats:export",
            on_tap = function() app:export_selected_chats() end })
        Kit.button(view, bb, { x = x + Kit.pad() + bw + u(12), y = by + u(8), w = bw, h = bar_h - u(16),
            label = _("Delete") .. " (" .. n .. ")", enabled = n > 0, id = "chats:delete",
            on_tap = function() app:delete_selected_chats() end })
    end

    local row_h = Kit.row_h(true)
    local header_h = Theme.line_h("label") + u(30)
    for _i, r in ipairs(rows) do
        if r.header then r.h = header_h end
    end
    local list_h = body_h - bar_h
    local rw = list_w - Kit.pad() * 2
    local max_scroll = Kit.paged_list(view, bb, {
        x = x, y = top, w = list_w, h = list_h, items = rows, row_h = row_h, scroll = scroll,
        slot = app:scroll_key(), app = app,
        context = table.concat({ tab, query, app.state.chats_sort or "" }, "\0"),
        label_fn = function(page, pages) return _("page %d of %d"):format(page, pages) end,
        draw = function(item, cy)
            local rx = x + Kit.pad()
            if item.header then
                Kit.caps(bb, item.header .. "  ·  " .. item.count, rx, cy + u(18), rw)
                return
            end
            local chat = item.chat
            local picked = selecting and app.state.chats_selected[chat.path] == true
            local current = landscape and not selecting and chosen and chosen.path == chat.path
            if picked or current then P.rect(bb, x, cy + u(8), u(4), row_h - u(16), Theme.ink) end
            local preview = Storage.chat_preview(chat.path) or ""
            -- Under a character header the name is already said: show the chat's own title.
            local grouped = tab == "characters"
            local title = grouped and (chat.text or chat.name or "?") or (chat.character_name or chat.text or "?")
            local subtitle = preview ~= "" and preview or (grouped and "" or (chat.text or chat.name or ""))
            Kit.row(view, bb, {
                x = rx, y = cy, w = rw, h = row_h,
                title = Widgets.sanitize(title), subtitle = Widgets.sanitize((subtitle:gsub("\n", " "))),
                value = selecting and (picked and "✓" or "") or Chats.when(chat.modified),
                id = "chat:" .. tostring(chat.path),
                on_tap = function()
                    if selecting then app:toggle_chat_selected(chat.path)
                    elseif landscape then app.state.chats_preview = chat.path app:refresh(true)
                    else chat.callback() end
                end,
                on_hold = (not selecting) and function() app:show_chat_list_actions(chat) end or nil,
                leading = function(target, lx, ly, size)
                    local tp = chat.character_path and Thumbs.ensure(chat.character_path, app)
                    local drawn = tp and Widgets.avatar(target, lx, ly, size, tp, title, Theme.panel)
                    if drawn then view.dithered = true
                    else Widgets.avatar(target, lx, ly, size, nil, title, Theme.panel) end
                end,
            })
        end,
    })
    if landscape then draw_preview(view, bb, x + list_w, top, w - list_w, list_h, chosen) end
    return max_scroll
end

return Chats
