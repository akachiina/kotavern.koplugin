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
local _ = require("kt/core/i18n").t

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
    P.paragraph(bb, text, x + pad, top, inner, text_h, "support", { bgcolor = Theme.bg })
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
    local cy = top + Theme.line_h("label") + u(6)
    local role = compact and "name" or "title"
    local title = Widgets.sanitize(name)
    local button = _("Resume") .. " →"
    local bh, bw = Theme.btn_h(), math.min(tw, Kit.button_w(button))
    local by = top + ph - bh
    local bx = compact and (x + w - pad - bw) or tx
    local title_bottom = cy + Theme.line_h(role)
    local label_w, name_w = tw, tw
    if compact then
        local available = bx - tx - u(12)
        local hits_label = by < top + Theme.line_h("label")
        local hits_name = by < title_bottom
        if (hits_label and available < P.text_size(Kit.caps_text(label), nil, "label").w)
            or (hits_name and available < math.min(u(100), P.text_size(title, nil, role).w)) then
            -- A narrow lane leaves no useful room for the title or recency.
            -- Move only this button to the next line, keeping the portrait.
            bx, by = tx, math.max(by, title_bottom + u(6))
        else
            if hits_label then label_w = available end
            if hits_name then name_w = available end
        end
    else
        by = math.max(by, title_bottom + u(4))
    end
    Kit.caps(bb, label, tx, top, label_w)
    P.text(bb, Widgets.fit_text(title, name_w, role), tx, cy, name_w, role)
    cy = title_bottom + u(4)
    if not compact then
        local preview = require("kt/files/storage").chat_preview(chat.path) or ""
        preview = Widgets.sanitize((preview:gsub("[%*_`#]", "")))
        local space = by - cy - u(6)
        local lines = math.min(2, math.floor(space / Theme.line_h("quote")))
        if preview ~= "" and lines > 0 then
            P.paragraph(bb, "“" .. preview .. "”", tx, cy, tw, lines * Theme.line_h("quote"), "quote")
        end
    end
    Kit.button(view, bb, { x = bx, y = by, w = bw, label = button, kind = "primary",
        id = "home:resume", on_tap = chat.callback })

    local height = math.max(top + ph, by + bh, title_bottom) - y + u(18)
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
    return Kit.tabs(view, bb, { x = x, y = y, w = w, sheet_title = _("Filter"),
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

-- `list_only` drops the Continue block: Library > Characters is the list alone.
local function draw(view, bb, x, y, w, h, scroll, list_only)
    P.rect(bb, x, y, w, h, Theme.bg)
    local app = view.app
    local pad = Kit.pad()
    local grid = app.state.settings.dashboard_view == "grid"
    local items = app:dashboard_items()
    local query = app.state.dashboard_query or ""
    local filter = app.state.dashboard_filter or "all"
    local plain = query == "" and filter == "all" and not app.state.dashboard_recent

    local top = y
    if plain and not list_only then
        local chat = app.state.chats_index and app.state.chats_index[1]
        if app.default_connection and not app:default_connection() then
            top = top + connect_step(view, bb, x, top, w)
        elseif chat then
            top = top + continue_block(view, bb, x, top, w, chat, grid or h < u(600))
        end
    end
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
        empty.bgcolor = Theme.bg
        if body_h <= 0 then return 0 end
        empty.fit_actions, empty.scroll = empty.action ~= nil, scroll
        local overflow = Widgets.empty_state(view, bb, empty)
        Scroll.set_list_bounds(view, x, top, w, body_h)
        return overflow or 0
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
        bounds = { x = x, y = top, w = w, h = list_h },
        context = table.concat({ filter, query, grid and "grid" or "list",
            app.state.dashboard_recent and "recent" or "", app.state.settings.dashboard_sort or "" }, "\0"),
        on_page = function(n)
            app.state.scroll[slot] = (n - 1) * list_h
            app:refresh()
        end })
    Scroll.set_list_bounds(view, x, top, w, body_h, list_h)
    view.paged = true
    return (pages - 1) * list_h
end

function Home.draw(view, bb, x, y, w, h, scroll)
    return draw(view, bb, x, y, w, h, scroll, false)
end

function Home.draw_list(view, bb, x, y, w, h, scroll)
    return draw(view, bb, x, y, w, h, scroll, true)
end

return Home
