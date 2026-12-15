-- Conversations: who you were talking to and the last thing said, newest
-- first or grouped by character, with a selection mode for batch actions.

local P = require("ktui/primitives")
local Theme = require("ktui/theme")
local Kit = require("ktui/kit")
local Scroll = require("ktui/scroll")
local Widgets = require("ktui/widgets")
local Thumbs = require("ktui/thumbs")
local _ = require("gettext")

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
        for _i, chat in ipairs(chats) do out[#out + 1] = { chat = chat } end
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
        out[#out + 1] = { header = name, count = #groups[name] }
        for _j, chat in ipairs(groups[name]) do out[#out + 1] = { chat = chat } end
    end
    return out
end

local function selected_count(app)
    local n = 0
    for _p in pairs(app.state.chats_selected or {}) do n = n + 1 end
    return n
end

function Chats.draw(view, bb, x, y, w, h, scroll)
    local app = view.app
    P.rect(bb, x, y, w, h, Theme.bg)
    local chats = app:chats_visible()
    local query = app.state.chats_query or ""
    if #chats == 0 then
        Widgets.empty_state(view, bb, {
            x = x, y = y, w = w, h = h, icon = "comments",
            text = query ~= "" and _("No chats match your search.")
                or _("No chats yet. Open a character card on Home and start a chat."),
            action = query == "" and { label = _("Open Home"), icon = "home",
                on_tap = function() app:show_dashboard() end } or nil,
        })
        Scroll.set_list_bounds(view, x, y, w, h, h)
        return 0
    end

    local tab = app.state.chats_tab or "recent"
    local selecting = app.state.chats_selected ~= nil
    local tabs_h = Kit.tabs(view, bb, {
        x = x, y = y, w = w,
        items = {
            { label = _("Recent"), active = tab == "recent", id = "chats:tab:recent",
              on_tap = function() app:set_chats_tab("recent") end },
            { label = _("By character"), active = tab == "characters", id = "chats:tab:characters",
              on_tap = function() app:set_chats_tab("characters") end },
        },
        actions = { { label = selecting and _("Cancel") or _("Select"), id = "chats:select",
            on_tap = function() app:toggle_chats_selection() end } },
    })

    local bar_h = 0
    if selecting then
        bar_h = Kit.row_h() + u(10)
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

    local rows = Chats.rows(chats, tab)
    local row_h = Kit.row_h(true)
    local Storage = require("kt/files/storage")
    local top = y + tabs_h
    return Scroll.scrolled_list(view, bb, rows, x, top, w, h - tabs_h - bar_h, scroll, row_h, 0,
        function(item, cy, scrollable)
            local rw = w - Kit.pad() * 2 - (scrollable and Theme.scrollbar_w() or 0)
            local rx = x + Kit.pad()
            if item.header then
                Kit.caps(bb, item.header .. "  ·  " .. item.count, rx, cy + row_h - Theme.line_h("label") - u(10), rw)
                return
            end
            local chat = item.chat
            local picked = selecting and app.state.chats_selected[chat.path] == true
            if picked then P.rect(bb, x, cy + u(8), u(4), row_h - u(16), Theme.ink) end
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
                    if selecting then app:toggle_chat_selected(chat.path) else chat.callback() end
                end,
                on_hold = (not selecting) and function() app:show_chat_list_actions(chat) end or nil,
                leading = function(target, lx, ly, size)
                    local tp = chat.character_path and Thumbs.ensure(chat.character_path, app)
                    local drawn = tp and Widgets.avatar(target, lx, ly, size, tp, title, Theme.panel)
                    if drawn then view.dithered = true
                    else Widgets.avatar(target, lx, ly, size, nil, title, Theme.panel) end
                end,
            })
        end)
end

return Chats
