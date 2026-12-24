-- A character card: who it is (portrait, name, numbers), one primary action,
-- and two views of the same card. Summary reads like a book jacket (the
-- creator's note and the opening lines); Definition lists every field with
-- its size in tokens, and a field opens in a reader instead of unfolding the
-- whole page.

local P = require("ktui/primitives")
local Theme = require("ktui/theme")
local Kit = require("ktui/kit")
local Widgets = require("ktui/widgets")
local Scroll = require("ktui/scroll")
local _ = require("kt/core/i18n").t

local Character = {}

local u = Kit.u

-- The fields of the definition, in reading order. Labels are _() literals so
-- the extractor covers them.
function Character.fields(card)
    local list = {}
    local function add(id, label, text)
        text = tostring(text or "")
        if text ~= "" then list[#list + 1] = { id = id, label = label, text = text, tokens = math.ceil(#text / 4) } end
    end
    add("description", _("Description"), card.description)
    add("personality", _("Personality"), card.personality)
    add("scenario", _("Scenario"), card.scenario)
    add("first_mes", _("First Message"), card.first_mes)
    -- Every alternate opening, numbered; a card may carry dozens of them.
    if type(card.alternate_greetings) == "table" then
        local n = 0
        for _i, text in ipairs(card.alternate_greetings) do
            n = n + 1
            add("greeting:" .. n, _("Alternate greeting %d"):format(n), text)
        end
    end
    add("mes_example", _("Example Dialogue"), card.mes_example)
    add("creator_notes", _("Creator Notes"), card.creator_notes)
    if card.tags and #card.tags > 0 then add("tags", _("Tags"), table.concat(card.tags, ", ")) end
    return list
end

local function read_field(app, profile, field)
    local TextViewer = require("ui/widget/textviewer")
    local UIManager = require("ui/uimanager")
    local dialog
    dialog = TextViewer:new{
        title = (profile.card.name or profile.name or "?") .. " · " .. field.label,
        text = field.text,
        buttons_table = { { { text = _("Close"), callback = function() dialog:onClose() end } } },
    }
    UIManager:show(dialog)
end

-- "This chat": the facts of the open conversation, each row leading to the
-- picker that already exists (no new editing surface).
function Character.draw_chat(view, bb, x, y, w, h, info, scroll)
    local app = view.app
    local pad = Kit.pad()
    local function day(ts) return ts and os.date("%d/%m", ts) or "-" end
    local started = day(info.first)
    if info.last and info.last ~= info.first then
        started = started .. "  ·  " .. _("last") .. " " .. os.date("%d/%m %H:%M", info.last)
    end
    local connection = app.state.current_connection
    local preset = app:active_preset()
    local persona = app:_active_persona()
    local model = connection and (connection.name or connection.model_id) or _("None")
    if preset and preset.name then model = model .. " · " .. preset.name end
    local lore = app:_active_lorebook_name()
    local rows = {
        { title = _("Messages"), value = tostring(info.total) .. (info.mine > 0 and (" (" .. info.mine .. " " .. _("yours") .. ")") or "") },
        { title = _("Started"), value = started },
        { title = _("You are"), value = persona and persona.name or _("None"), chevron = true,
            on_tap = function() app:choose_chat_persona() end },
        { title = _("Model"), value = model, chevron = true, on_tap = function() app:choose_connection() end },
        { title = _("Lorebook"), value = lore or _("None"), chevron = true, on_tap = function() app:show_lorebooks() end },
        { title = _("View the character definition"), compact_title = _("Definition"), chevron = true, on_tap = function()
            app.state.character_tab = "definition" app.state.scroll[app:scroll_key()] = 0 app:refresh(true) end },
    }
    local row_h = Kit.row_h()
    local cy = y + u(6)
    local function draw(row, row_y, index)
        local title = row.title
        if row.compact_title and P.text_size(title, nil, "control_bold").w
            > w - pad * 2 - P.text_size("›", nil, "name").w - u(10) then
            title = row.compact_title
        end
        Kit.row(view, bb, { x = x + pad, y = row_y, w = w - pad * 2, h = row_h, title = title, value = row.value,
            chevron = row.chevron, id = "cv:chat:" .. index, on_tap = row.on_tap })
    end
    if #rows * row_h > h - u(6) then
        return Kit.paged_list(view, bb, { x = x, y = cy, w = w, h = h - u(6), items = rows, row_h = row_h,
            scroll = scroll, slot = app:scroll_key(), app = app, draw = draw,
            context = "chat\0" .. tostring(app.state.current_chat_path) })
    end
    for index, row in ipairs(rows) do
        draw(row, cy, index)
        cy = cy + row_h
    end
    Scroll.set_list_bounds(view, x, y, w, h, h)
    return 0
end

function Character.draw(view, bb, x, y, w, h, scroll)
    P.rect(bb, x, y, w, h, Theme.bg)
    local app = view.app
    local profile = app.state.viewing_character
    if not profile or not profile.card then
        Widgets.empty_state(view, bb, { x = x, y = y, w = w, h = h, icon = "user", text = _("Nothing to view.") })
        Scroll.set_list_bounds(view, x, y, w, h, h)
        return 0
    end
    local card = profile.card
    local Storage = require("kt/files/storage")
    local pad = Kit.pad()
    local name = card.name or profile.name or "?"
    -- Counted once per visit: list_chats opens every chat header of the card.
    if profile.chat_count == nil then profile.chat_count = #(Storage.list_chats(name) or {}) end
    local chats = profile.chat_count

    local dimen = view.dimen
    local landscape = dimen and dimen.w > dimen.h or not dimen and w > h
    local av = u(104)
    local top = y + u(12)
    -- Landscape keeps the identity in a left column and reads on the right.
    local left_w = landscape and math.floor(w * 0.38) or w
    local function identity(ix, iy, iw, stacked)
        P.box(bb, ix, iy, av, av, { border = true, border_size = 1, border_color = Theme.soft,
            radius = u(8), background = Theme.panel })
        -- The portrait comes from the on-disk thumb (480 px), never from the
        -- original card: decoding a 768x1280 RGBA PNG on every paint was the
        -- slowness (and, on a tight device, the portrait that never showed).
        local drawn = false
        if tostring(profile.path or ""):lower():match("%.png$") then
            local Thumbs = require("ktui/thumbs")
            local thumb = Thumbs.ensure(profile.path, app)
            if thumb then drawn = P.image(bb, thumb, ix, iy, av, av, { cover = true }) end
        end
        if drawn then view.dithered = true
        else P.center_text_box(bb, Widgets.first_glyph(name):upper(), ix, iy, av, av, "title", { bold = true }) end
        P.hit(view, ix, iy, av, av, function() app:show_character_image_fullscreen(profile.path) end, "cv_avatar")
        local cx, cw, cy = ix + av + u(16), iw - av - u(16), iy
        if stacked then cx, cw, cy = ix, iw, iy + av + u(10) end
        P.text(bb, Widgets.fit_text(name, cw, "heading", { bold = true }), cx, cy, cw, "heading", { bold = true })
        cy = cy + Theme.line_h("heading") + u(2)
        local facts = {}
        if tostring(card.creator or "") ~= "" then facts[#facts + 1] = card.creator end
        if (profile.tokens or 0) > 0 then facts[#facts + 1] = "~" .. profile.tokens .. " " .. _("tok") end
        facts[#facts + 1] = chats == 1 and _("1 chat") or (tostring(chats) .. " " .. _("chats"))
        P.text(bb, Widgets.fit_text(table.concat(facts, "  ·  "), cw, "support"), cx, cy, cw, "support", { color = Theme.muted })
        cy = cy + Theme.line_h("support") + u(4)
        if card.tags and #card.tags > 0 then
            P.text(bb, Widgets.fit_text(table.concat(card.tags, ", "), cw, "support"), cx, cy, cw, "support",
                { color = Theme.muted })
            cy = cy + Theme.line_h("support") + u(4)
        end
        return math.max(cy, iy + av)
    end
    local bh = Kit.row_h() - u(8)
    local chats_label = _("Chats") .. " (" .. chats .. ")"
    local info = profile.chat_info
    local start_label = info and _("Back to the chat") or _("Start Chat")
    local function start()
        if info then app:go_back() else app:start_new_chat(profile.path, name) end
    end
    local function open_chats()
        app.state.current_character = name
        app.state.current_character_file = profile.path
        app:show_past_chats()
    end
    local function actions() app:show_character_actions({ path = profile.path, fav = Storage.is_favorite(profile.path) }) end

    local gap = u(8)
    local more_w = Kit.button_w("⋯") + u(10)
    local chats_w = Kit.button_w(chats_label)
    local start_min = Kit.button_w(start_label)
    local function draw_action(label, id, fn, ax, ay, width, primary, enabled)
        Kit.button(view, bb, { x = ax, y = ay, w = width, h = bh, id = id,
            label = Widgets.fit_text(label, width - u(16), "control_bold"),
            kind = primary and "primary" or "secondary", on_tap = fn, enabled = enabled })
    end

    local body_x, body_w, body_top
    if landscape then
        -- Give localized action labels room without squeezing the reading column.
        left_w = math.max(left_w, math.min(math.floor(w / 2), math.max(start_min, chats_w) + pad * 2))
        local aw = left_w - pad * 2
        local coords = x + pad
        local text_h = Theme.line_h("heading") + u(2) + Theme.line_h("support") + u(4)
        if card.tags and #card.tags > 0 then text_h = text_h + Theme.line_h("support") + u(4) end
        local pair = aw >= chats_w + more_w + gap and top - y + av + u(10) + text_h + gap + 3 * bh + 2 * gap > h
        local actions_h = pair and (2 * bh + gap) or (3 * bh + 2 * gap)
        -- Keep the side layout, but budget the portrait after its measured
        -- text and controls when the screen height is tight.
        av = math.max(u(24), math.min(av, h - (top - y) - u(10) - text_h - gap - actions_h))
        local iy = identity(coords, top, aw, true) + gap
        draw_action(start_label, "cv:start", start, coords, iy, aw, true)
        iy = iy + bh + gap
        draw_action(chats_label, "cv:chats", open_chats, coords, iy, pair and (aw - more_w - gap) or aw, false, chats > 0)
        draw_action("⋯", "cv:actions", actions, pair and (coords + aw - more_w) or coords,
            iy + (pair and 0 or (bh + gap)), pair and more_w or aw)
        P.rect(bb, x + left_w - math.max(1, u(1)), y, math.max(1, u(1)), h, Theme.ink)
        body_x, body_w, body_top = x + left_w, w - left_w, y
    else
        top = identity(x + pad, top, w - pad * 2, false) + u(14)
        local aw = w - pad * 2
        local start_w = aw - chats_w - more_w - 2 * gap
        local stacked = start_w < start_min
        draw_action(start_label, "cv:start", start, x + pad, top, stacked and aw or start_w, true)
        local actions_y = top + (stacked and (bh + gap) or 0)
        local actions_x = x + pad + (stacked and 0 or (start_w + gap))
        local available = x + w - pad - more_w - gap - actions_x
        draw_action(chats_label, "cv:chats", open_chats, actions_x, actions_y, math.min(chats_w, available), false, chats > 0)
        draw_action("⋯", "cv:actions", actions, x + w - pad - more_w, actions_y, more_w)
        body_x, body_w, body_top = x, w, actions_y + bh + u(10)
    end

    local tab = app.state.character_tab
    if tab ~= "definition" and not (tab == "chat" and info) then tab = "summary" end
    local function open_tab(id)
        return function() app.state.character_tab = id app.state.scroll[app:scroll_key()] = 0 app:refresh(true) end
    end
    local tab_items = {
        { label = _("Summary"), active = tab == "summary", id = "cv:tab:summary",
          on_tap = function() app.state.character_tab = "summary" app.state.scroll[app:scroll_key()] = 0 app:refresh(true) end },
        { label = _("Definition"), active = tab == "definition", id = "cv:tab:definition",
          on_tap = function() app.state.character_tab = "definition" app.state.scroll[app:scroll_key()] = 0 app:refresh(true) end },
    }
    if info then
        table.insert(tab_items, 1, { label = _("This chat"), active = tab == "chat", id = "cv:tab:chat", on_tap = open_tab("chat") })
        tab_items[2].active = tab == "summary"
    end
    local tabs_h = Kit.tabs(view, bb, { x = body_x, y = body_top, w = body_w, items = tab_items, sheet_title = _("View") })
    top = body_top + tabs_h
    local body_h = y + h - top
    -- From here on the content lives in the body column.
    x, w = body_x, body_w

    local fields = Character.fields(card)
    if tab == "chat" then
        return Character.draw_chat(view, bb, x, top, w, body_h, info, scroll)
    end
    if tab == "definition" then
        if #fields == 0 then
            Widgets.empty_state(view, bb, { x = x, y = top, w = w, h = body_h, icon = "edit",
                text = _("This card has no text fields yet.") })
            Scroll.set_list_bounds(view, x, top, w, body_h, body_h)
            return 0
        end
        local row_h = Kit.row_h(true)
        return Kit.paged_list(view, bb, { x = x, y = top, w = w, h = body_h, items = fields, row_h = row_h,
            scroll = scroll, slot = app:scroll_key(), app = app, context = "definition\0" .. profile.path,
            label_fn = function(page, pages) return _("page %d of %d"):format(page, pages) end,
            draw = function(f, cy)
                Kit.row(view, bb, { x = x + pad, y = cy, w = w - pad * 2, h = row_h, title = f.label,
                    subtitle = (f.text:match("^[^\n]*") or ""):gsub("%s+", " "), value = "~" .. f.tokens .. " " .. _("tok"),
                    chevron = true, id = "cv:field:" .. f.id, on_tap = function() read_field(app, profile, f) end })
            end })
    end

    -- Summary: the creator's note (or the description) and the opening line.
    local blocks = {}
    local function pick(id) for _i, f in ipairs(fields) do if f.id == id then return f end end end
    local lead = pick("creator_notes") or pick("description")
    if lead then blocks[#blocks + 1] = lead end
    for _i, id in ipairs({ "description", "first_mes" }) do
        local f = pick(id)
        if f and f ~= lead then blocks[#blocks + 1] = f end
    end
    if #blocks == 0 then
        Widgets.empty_state(view, bb, { x = x, y = top, w = w, h = body_h, icon = "edit",
            text = _("This card has no text fields yet.") })
        Scroll.set_list_bounds(view, x, top, w, body_h, body_h)
        return 0
    end
    local cy2 = top + u(12)
    local lh = Theme.line_h("default")
    -- Every block gets a share of the room: as many lines as fit (2 to 4),
    -- so a short screen shows all of them instead of dropping the last one.
    local overhead = Theme.line_h("label") + u(6) + u(10)
    local share = (y + h - cy2) / #blocks
    local lines = math.max(2, math.min(4, math.floor((share - overhead) / lh)))
    local function draw(f, row_y)
        local block_h = overhead + lines * lh
        Kit.caps(bb, f.label, x + pad, row_y, w - pad * 2)
        local text = (f.text:gsub("[#*>_`]", ""):gsub("%s+", " "):gsub("^ ", ""))
        P.paragraph(bb, Widgets.fit_text(text, (w - pad * 2) * lines - u(30), "default"), x + pad,
            row_y + Theme.line_h("label") + u(6), w - pad * 2, lines * lh, "default")
        P.hit(view, x + pad, row_y, w - pad * 2, block_h, function() read_field(app, profile, f) end, "cv:read:" .. f.id)
        Kit.rule(bb, x + pad, row_y + block_h - u(5), w - pad * 2)
    end
    if #blocks * (overhead + lines * lh) > y + h - cy2 then
        local content_h = y + h - cy2
        lines = math.max(1, math.min(lines, math.floor((content_h - Kit.pager_h() - overhead) / lh)))
        return Kit.paged_list(view, bb, { x = x, y = cy2, w = w, h = content_h, items = blocks,
            row_h = overhead + lines * lh, scroll = scroll, slot = app:scroll_key(), app = app, draw = draw,
            context = "summary\0" .. profile.path })
    end
    for _i, f in ipairs(blocks) do
        draw(f, cy2)
        cy2 = cy2 + overhead + lines * lh
    end
    Scroll.set_list_bounds(view, x, top, w, body_h, body_h)
    return 0
end

return Character
