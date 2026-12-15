-- Home: continue the latest conversation, then the characters, one page at a
-- time (design system: lists and grids paginate, only the chat scrolls).

local P = require("ktui/primitives")
local Theme = require("ktui/theme")
local Kit = require("ktui/kit")
local Widgets = require("ktui/widgets")
local Cards = require("ktui/cards")
local Thumbs = require("ktui/thumbs")
local Scroll = require("ktui/scroll")
local Util = require("kt/core/util")
local _ = require("gettext")

local Home = {}

local u = Kit.u

function Home.age_text(seconds)
    local unit, n = Util.age(seconds)
    if unit == "minutes" then return _("%d min ago"):format(n) end
    if unit == "hours" then return _("%d h ago"):format(n) end
    if unit == "days" then
        if n == 1 then return _("yesterday") end
        return _("%d days ago"):format(n)
    end
    return _("just now")
end

-- Framed portrait: the card image, or the initial.
local function portrait(view, bb, x, y, w, h, path, name)
    local drawn = false
    local settings = view.app.state.settings or {}
    if settings.show_covers ~= false and path and path:lower():match("%.png$") then
        local thumb = Thumbs.ensure(path, view.app)
        if thumb then
            drawn = P.image(bb, thumb, x, y, w, h, { cover = true })
            view.dithered = true
        end
    end
    if not drawn then
        P.rect(bb, x, y, w, h, Theme.soft)
        P.center_text_box(bb, Widgets.first_glyph(name or "?"):upper(), x, y, w, h,
            h > u(100) and "display" or "name")
    end
    P.stroke(bb, x, y, w, h, math.max(1, u(1)), Theme.ink)
end

local function connect_step(view, bb, x, y, w)
    local pad = Kit.pad()
    local inner = w - pad * 2
    local top = y + u(18)
    P.text(bb, _("Connect a model"), x + pad, top, inner, "title")
    top = top + Theme.line_h("title") + u(4)
    local text = _("Talking needs a model. Add a connection to start.")
    local text_h = P.paragraph_height(text, inner, "support")
    P.paragraph(bb, text, x + pad, top, inner, text_h, "support")
    top = top + text_h + u(14)
    local label = _("New Connection")
    Kit.button(view, bb, { x = x + pad, y = top, w = Kit.button_w(label), label = label,
        kind = "primary", id = "home:connect", on_tap = function() view.app:edit_connection(nil) end })
    local height = top + Theme.btn_h() + u(18) - y
    Kit.rule(bb, x, y + height - math.max(1, u(1)), w, Theme.ink)
    return height
end

-- The latest conversation, one tap from being resumed. `compact` is the short
-- form used above the grid and on short screens.
local function continue_block(view, bb, x, y, w, chat, compact)
    local app = view.app
    local pad = Kit.pad()
    local pw = compact and u(66) or u(130)
    local ph = compact and u(86) or u(173)
    local name = chat.character_name or chat.text or "?"
    local top = y + u(18)
    portrait(view, bb, x + pad, top, pw, ph, chat.character_path, name)

    local tx = x + pad + pw + u(20)
    local tw = x + w - pad - tx
    local label = _("Continue") .. " · " .. Home.age_text(os.time() - (chat.modified or os.time()))
    Kit.caps(bb, label, tx, top, tw)
    local cy = top + Theme.line_h("label") + u(6)
    local role = compact and "name" or "title"
    P.text(bb, Widgets.fit_text(Widgets.sanitize(name), tw, role), tx, cy, tw, role)
    cy = cy + Theme.line_h(role) + u(4)

    local button = _("Resume") .. " →"
    local bw = Kit.button_w(button)
    local by = top + ph - Theme.btn_h()
    if not compact then
        local preview = require("kt/files/storage").chat_preview(chat.path) or ""
        preview = Widgets.sanitize((preview:gsub("[%*_`#]", "")))
        local space = by - cy - u(6)
        local lines = math.min(2, math.floor(space / Theme.line_h("quote")))
        if preview ~= "" and lines > 0 then
            P.paragraph(bb, "“" .. preview .. "”", tx, cy, tw, lines * Theme.line_h("quote"), "quote")
        end
    end
    local bx = compact and (x + w - pad - bw) or tx
    Kit.button(view, bb, { x = bx, y = by, w = bw, label = button, kind = "primary",
        id = "home:resume", on_tap = chat.callback })

    local height = ph + u(36)
    Kit.rule(bb, x, y + height - math.max(1, u(1)), w, Theme.ink)
    return height
end

local function show_view_options(app)
    local Sheets = require("ktui/sheets")
    local list = app.state.settings.dashboard_view ~= "grid"
    Sheets.show(app, { title = _("View"), actions = {
        { label = _("Sort"), icon = "sort", on_tap = function() app:show_dashboard_sort() end },
        { label = _("Filter"), icon = "filter", on_tap = function() app:show_dashboard_filter() end },
        { label = list and _("Grid") or _("List"), icon = list and "grid" or "list",
          on_tap = function() app:toggle_dashboard_view() end },
        { label = _("Import character"), icon = "plus", on_tap = function() app:show_import() end },
        { label = _("Dashboard settings"), icon = "cog",
          on_tap = function() app:navigate("settings_dashboard") end },
    } })
end

local function tabs(view, bb, x, y, w)
    local app = view.app
    local filter = app.state.dashboard_filter or "all"
    local recent = app.state.dashboard_recent
    return Kit.tabs(view, bb, { x = x, y = y, w = w,
        items = {
            { label = _("All"), id = "home:all", active = not recent and filter ~= "fav",
              on_tap = function() app:set_dashboard_filter("all") end },
            { label = _("Favorites"), id = "home:fav", active = filter == "fav",
              on_tap = function() app:set_dashboard_filter("fav") end },
            { label = _("Recent"), id = "home:recent", active = recent == true,
              on_tap = function() app:set_dashboard_recent() end },
        },
        actions = {
            { label = _("Search"), id = "home:search", on_tap = function() app:show_dashboard_search() end },
            { label = _("View"), id = "home:view", on_tap = function() show_view_options(app) end },
        },
    })
end

local function subtitle(app, item)
    local settings = app.state.settings or {}
    local parts = {}
    if settings.dashboard_show_tags ~= false then
        for i = 1, math.min(3, #(item.tags or {})) do parts[#parts + 1] = tostring(item.tags[i]) end
    end
    if (item.chats or 0) == 0 then
        parts[#parts + 1] = _("no chats")
    elseif item.chats == 1 then
        parts[#parts + 1] = _("1 chat")
    else
        parts[#parts + 1] = _("%d chats"):format(item.chats)
    end
    if settings.dashboard_show_meta ~= false and item.creator and item.creator ~= "" then
        parts[#parts + 1] = item.creator
    end
    return table.concat(parts, " · ")
end

local function draw_row(view, bb, item, x, y, w, h)
    local app = view.app
    if app.apply_card_meta then app:apply_card_meta(item) end
    local name = item.display_name or item.name or "?"
    local star = app.state.settings.dashboard_star
    local show_star = star ~= "none" and (star ~= "fav" or item.fav)
    local portrait_w, portrait_h = u(58), h - u(18)
    portrait(view, bb, x, y + u(9), portrait_w, portrait_h, item.path, name)
    local tx = x + portrait_w + u(18)
    Kit.row(view, bb, { x = tx, y = y, w = x + w - tx, h = h, title = name,
        subtitle = subtitle(app, item), separator = false, id = "char:" .. tostring(item.path),
        trailing = show_star and { text = item.fav and "★" or "☆",
            on_tap = function() app:toggle_favorite(item) end } or nil,
        on_tap = function() app:open_character(item) end,
        on_hold = function() app:show_character_actions(item) end })
    -- The portrait belongs to the row's tap target too.
    P.hit(view, x, y, tx - x, h, function() app:open_character(item) end, "portrait:" .. tostring(item.path))
    view.hitboxes[#view.hitboxes].on_hold = function() app:show_character_actions(item) end
    Kit.rule(bb, x, y + h - math.max(1, u(1)), w)
end

-- The full character list (Library > Characters): tabs, search, view options,
-- one page at a time.
function Home.draw_list(view, bb, x, y, w, h, scroll)
    P.rect(bb, x, y, w, h, Theme.bg)
    local app = view.app
    local pad = Kit.pad()
    local grid = app.state.settings.dashboard_view == "grid"
    local items = app:dashboard_items()
    local query = app.state.dashboard_query or ""
    local filter = app.state.dashboard_filter or "all"

    local top = y
    top = top + tabs(view, bb, x, top, w)

    -- What is being shown, when a search or a tag narrows the list.
    if query ~= "" or filter:match("^tag:") then
        local what = query ~= "" and ("“" .. query .. "”") or ("#" .. filter:sub(5))
        Kit.row(view, bb, { x = x + pad, y = top, w = w - pad * 2,
            title = what .. " · " .. tostring(#items) .. " " .. _("characters"), value = _("Clear"),
            id = "home:clear", on_tap = function()
                app:set_dashboard_query("")
                app:set_dashboard_filter("all")
            end })
        top = top + Kit.row_h()
    end

    local body_h = y + h - top
    if #items == 0 then
        local empty
        if query ~= "" or filter ~= "all" or app.state.dashboard_recent then
            empty = { icon = "search", text = _("No characters match.") }
        else
            empty = { icon = "user",
                text = _("The tavern is empty") .. "\n" .. _("Import a character card or create one."),
                action = { label = _("Import card"), icon = "plus", on_tap = function() app:show_import() end },
                secondary = { label = _("Create"), icon = "edit", on_tap = function() app:create_character() end } }
        end
        empty.x, empty.y, empty.w, empty.h = x, top, w, body_h
        Widgets.empty_state(view, bb, empty)
        Scroll.set_list_bounds(view, x, top, w, body_h, body_h)
        return 0
    end

    local list_h = math.max(1, body_h - Kit.pager_h())
    local cols, rows, item_w, item_h, gap = 1, 1, w - pad * 2, 0, 0
    if grid then
        cols = app:dashboard_columns() or 3
        gap = Theme.metrics().card_gap
        item_w = math.floor((w - pad * 2 - (cols - 1) * gap) / cols)
        local space = list_h - gap * 2
        rows = math.max(1, math.floor((space + gap) / (math.floor(item_w * 1.15) + gap)))
        item_h = math.min(app:dashboard_card_h(), math.floor((space - gap * (rows - 1)) / rows))
    else
        item_h = Kit.row_h(true)
        rows = math.max(1, math.floor(list_h / item_h))
        item_h = math.min(math.floor(item_h * 1.15), math.floor(list_h / rows))
    end

    local per_page = cols * rows
    local pages = math.ceil(#items / per_page)
    -- The scroll offset is the page number in list heights, so swipes and the
    -- page keys turn pages without knowing about them.
    local page = math.max(1, math.min(pages, math.floor((scroll or 0) / list_h + 0.5) + 1))
    local slot = app:scroll_key()
    app.state.scroll[slot] = (page - 1) * list_h

    for index = (page - 1) * per_page + 1, math.min(#items, page * per_page) do
        local n = index - (page - 1) * per_page - 1
        local col, row = n % cols, math.floor(n / cols)
        if grid then
            Cards.character(view, bb, items[index], x + pad + col * (item_w + gap),
                top + gap + row * (item_h + gap), item_w, item_h)
        else
            draw_row(view, bb, items[index], x + pad, top + row * item_h, item_w, item_h)
        end
    end

    Kit.pager(view, bb, { x = x, y = top + list_h, w = w, page = page, pages = pages,
        label = _("page %d of %d"):format(page, pages),
        on_page = function(n)
            app.state.scroll[slot] = (n - 1) * list_h
            app:refresh()
        end })
    Scroll.set_list_bounds(view, x, top, w, body_h, list_h)
    view.paged = true
    return (pages - 1) * list_h
end

-- === Home: pick up where you left off ======================================
-- Continue, the latest conversations, the favorites. The full character list
-- lives in Library > Characters; Home only points to it.

local RECENT_MAX = 3

local function connect_h(w)
    local pad = Kit.pad()
    local text = _("Talking needs a model. Add a connection to start.")
    return u(18) + Theme.line_h("title") + u(4) + P.paragraph_height(text, w - pad * 2, "support")
        + u(14) + Theme.btn_h() + u(18)
end

local function continue_h(compact)
    return (compact and u(86) or u(173)) + u(36)
end

local function section_h() return Theme.line_h("label") + u(20) end

-- Characters for the Home blocks, without the list page's search or filters.
local function home_characters(app)
    return app:dashboard_items(true)
end

local function chat_row(view, bb, chat, x, y, w, h)
    local name = chat.character_name or chat.text or "?"
    local portrait_w, portrait_h = u(58), h - u(18)
    portrait(view, bb, x, y + u(9), portrait_w, portrait_h, chat.character_path, name)
    local tx = x + portrait_w + u(18)
    local preview = require("kt/files/storage").chat_preview(chat.path) or ""
    preview = Widgets.sanitize((preview:gsub("[%*_`#]", "")))
    Kit.row(view, bb, { x = tx, y = y, w = x + w - tx, h = h, title = name, subtitle = preview,
        value = Home.age_text(os.time() - (chat.modified or os.time())), separator = false,
        id = "home:chat:" .. tostring(chat.path), on_tap = chat.callback })
    P.hit(view, x, y, tx - x, h, chat.callback, "home:chatp:" .. tostring(chat.path))
    Kit.rule(bb, x, y + h - math.max(1, u(1)), w)
end

local function link_row(view, bb, x, y, w, h, left, right)
    local pad = Kit.pad()
    for _i, link in ipairs({ left, right }) do
        if link then
            local label = link.label .. " ›"
            local lw = P.text_size(label, nil, "control_bold").w
            local lx = (link == left) and (x + pad) or (x + w - pad - lw)
            P.vcenter_text(bb, label, lx, y, lw, h, "control_bold", { bold = true })
            P.hit(view, lx - u(8), y, lw + u(16), h, link.on_tap, link.id)
        end
    end
end

local function favorites_strip(view, bb, x, y, w, h, favorites)
    local app = view.app
    local pad = Kit.pad()
    local pw, gap = u(56), u(14)
    local ph = h - u(28) - Theme.line_h("tiny")
    local cols = math.max(1, math.floor((w - pad * 2 + gap) / (pw + gap)))
    for index = 1, math.min(#favorites, cols) do
        local item = favorites[index]
        local cx = x + pad + (index - 1) * (pw + gap)
        portrait(view, bb, cx, y + u(8), pw, ph, item.path, item.name)
        P.text(bb, Widgets.fit_text(Widgets.sanitize(item.name), pw + gap, "tiny"), cx, y + u(8) + ph + u(4),
            pw + gap, "tiny")
        P.hit(view, cx, y, pw + gap, h, function() app:open_character(item) end, "home:fav:" .. tostring(item.path))
    end
end

function Home.draw(view, bb, x, y, w, h, scroll)
    P.rect(bb, x, y, w, h, Theme.bg)
    local app = view.app
    local pad = Kit.pad()
    local chats = app.state.chats_index or {}
    local characters = home_characters(app)
    local connected = not (app.default_connection and not app:default_connection())

    -- A brand-new install: nothing to resume and nothing to start with.
    if #characters == 0 and #chats == 0 then
        local top = y
        if not connected then top = top + connect_step(view, bb, x, top, w) end
        Widgets.empty_state(view, bb, { x = x, y = top, w = w, h = y + h - top, icon = "user",
            text = _("The tavern is empty") .. "\n" .. _("Import a character card or create one."),
            action = { label = _("Import card"), icon = "plus", on_tap = function() app:show_import() end },
            secondary = { label = _("Create"), icon = "edit", on_tap = function() app:create_character() end } })
        Scroll.set_list_bounds(view, x, top, w, y + h - top, y + h - top)
        return 0
    end

    local compact = h < u(600) or w > h
    local row_h = math.floor(Kit.row_h(true) * 1.15)
    local items = {}
    if not connected then items[#items + 1] = { kind = "connect", h = connect_h(w) } end
    if connected and chats[1] then items[#items + 1] = { kind = "continue", h = continue_h(compact) } end
    local recent = {}
    for index = 2, math.min(#chats, RECENT_MAX + 1) do recent[#recent + 1] = chats[index] end
    if #recent > 0 then
        items[#items + 1] = { kind = "caps", text = _("Recent conversations"), h = section_h() }
        for _i, chat in ipairs(recent) do items[#items + 1] = { kind = "chat", chat = chat, h = row_h } end
    end
    if #chats > 0 then
        items[#items + 1] = { kind = "links", h = Kit.row_h() }
    end
    local favorites = {}
    for _i, item in ipairs(characters) do if item.fav then favorites[#favorites + 1] = item end end
    if #chats == 0 then
        -- Nothing to resume yet: say so and make starting one a tap away.
        items[#items + 1] = { kind = "none", h = u(150) }
        items[#items + 1] = { kind = "caps", text = _("Start with"), h = section_h() }
        for index = 1, math.min(3, #characters) do
            items[#items + 1] = { kind = "char", item = characters[index], h = row_h }
        end
    elseif #favorites > 0 then
        items[#items + 1] = { kind = "caps", text = _("Favorites"), h = section_h() }
        items[#items + 1] = { kind = "favs", h = u(56) * 1.3 + u(28) + Theme.line_h("tiny") }
    end

    return Scroll.scrolled_list_var(view, bb, items, x, y, w, h, scroll, 0, function(item, cy)
        if item.kind == "connect" then
            connect_step(view, bb, x, cy, w)
        elseif item.kind == "continue" then
            continue_block(view, bb, x, cy, w, chats[1], compact)
        elseif item.kind == "caps" then
            Kit.caps(bb, item.text, x + pad, cy + u(12), w - pad * 2)
        elseif item.kind == "chat" then
            chat_row(view, bb, item.chat, x + pad, cy, w - pad * 2, item.h)
        elseif item.kind == "links" then
            link_row(view, bb, x, cy, w, item.h,
                { label = _("New chat"), id = "home:new_chat", on_tap = function() app:show_characters() end },
                { label = _("All chats"), id = "home:all_chats", on_tap = function() app:show_chats() end })
        elseif item.kind == "favs" then
            favorites_strip(view, bb, x, cy, w, item.h, favorites)
        elseif item.kind == "none" then
            P.text(bb, _("No conversations yet"), x + pad, cy + u(18), w - pad * 2, "title")
            local text = _("Pick a character to start the first one.")
            local ty = cy + u(18) + Theme.line_h("title") + u(4)
            local th = P.paragraph_height(text, w - pad * 2, "support")
            P.paragraph(bb, text, x + pad, ty, w - pad * 2, th, "support")
            local label = _("Choose a character")
            Kit.button(view, bb, { x = x + pad, y = ty + th + u(12), w = Kit.button_w(label), label = label,
                kind = "primary", id = "home:choose", on_tap = function() app:show_characters() end })
        elseif item.kind == "char" then
            draw_row(view, bb, item.item, x + pad, cy, w - pad * 2, item.h)
        end
    end)
end

return Home
