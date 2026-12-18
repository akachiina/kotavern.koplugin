-- The conversation list beside the chat on a wide screen: the most recent
-- ones that fit, and a way to the full list.

local P = require("ktui/primitives")
local Theme = require("ktui/theme")
local Kit = require("ktui/kit")
local _ = require("kt/core/i18n").t

local Pane = {}

local u = Kit.u

function Pane.draw(view, bb, x, y, w, h)
    local app = view.app
    P.rect(bb, x, y, w, h, Theme.bg)
    local line = math.max(1, u(1))
    P.rect(bb, x + w - line, y, line, h, Theme.ink)
    local pad = u(14)
    local row_h, more_h = Kit.row_h(true), Kit.row_h()
    local cy = y
    local chats = app.state.chats_index or {}
    for _i, chat in ipairs(chats) do
        if cy + row_h > y + h - more_h then break end
        local current = chat.path == app.state.current_chat_path
        Kit.row(view, bb, {
            x = x + pad, y = cy, w = w - pad * 2, h = row_h,
            title = chat.character_name or "?",
            subtitle = chat.text or chat.name or "",
            id = "chat_pane:" .. tostring(chat.path),
            on_tap = not current and chat.callback or nil,
        })
        if current then P.rect(bb, x, cy + u(8), u(4), row_h - u(16), Theme.ink) end
        cy = cy + row_h
    end
    Kit.row(view, bb, {
        x = x + pad, y = y + h - more_h, w = w - pad * 2, h = more_h,
        title = _("All chats"), chevron = true, separator = false,
        id = "chat_pane:all", on_tap = function() app:show_chats() end,
    })
end

return Pane
