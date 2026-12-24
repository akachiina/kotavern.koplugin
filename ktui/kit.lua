-- Design-system components (docs/design-system.md). Screens compose these
-- instead of drawing primitives. Sizes are given in design units (u), which are
-- DPI-independent; every interactive component registers its own hit area, and
-- a disabled one registers none.

local P = require("ktui/primitives")
local Theme = require("ktui/theme")
local Widgets = require("ktui/widgets")

local Kit = {}

local function u(n)
    return Theme.scale(n)
end
Kit.u = u

Kit.space = { xs = 4, s = 8, m = 12, l = 16, xl = 24 }

-- Side margin of every screen.
function Kit.pad()
    return u(26)
end

local function px()
    return math.max(1, u(1))
end

function Kit.rule(bb, x, y, w, color)
    P.rect(bb, x, y, w, px(), color or Theme.hairline)
    return px()
end

-- The mark that separates chrome from content.
function Kit.double_rule(bb, x, y, w)
    local line = px()
    P.rect(bb, x, y, w, line, Theme.ink)
    P.rect(bb, x, y + line * 3, w, line, Theme.ink)
    return line * 4
end

function Kit.double_rule_h()
    return px() * 4
end

-- Spaced capitals for section and speaker labels. ASCII and Latin-1 letters are
-- upper-cased; other scripts keep their form, only spaced out.
function Kit.caps_text(text)
    text = tostring(text or "")
    text = text:upper():gsub("\195([\160-\182\184-\190])", function(c)
        return "\195" .. string.char(c:byte() - 32)
    end)
    local out = {}
    for ch in text:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
        out[#out + 1] = ch
    end
    return table.concat(out, "\226\128\138")
end

function Kit.caps(bb, text, x, y, w, color)
    return P.text(bb, Widgets.fit_text(Kit.caps_text(text), w, "label"), x, y, w, "label",
        { color = color or Theme.ink })
end

function Kit.section_h()
    return Theme.line_h("label") + u(18)
end

function Kit.section(bb, x, y, w, text)
    Kit.caps(bb, text, x, y + Kit.section_h() - Theme.line_h("label") - u(4), w)
    return Kit.section_h()
end

-- o = { x, y, w, h, label, kind = "primary"|"secondary", on_tap, enabled, id }
function Kit.button(view, bb, o)
    return Widgets.button(view, bb, {
        x = o.x, y = o.y, w = o.w, h = o.h, label = o.label, kind = o.kind,
        enabled = o.enabled, on_tap = o.on_tap, hit_label = o.id,
    })
end

function Kit.button_w(label)
    return (Widgets.button_width(label))
end

function Kit.tabs_h()
    return math.max(u(54), Theme.line_h("control_bold") + u(26))
end

-- The compact row keeps the active destination visible, and the existing
-- checked action sheet can expose every destination without shrinking text.
local function tabs_sheet(view, bb, o, x, right, h, included_actions)
    local label, selected
    for _, item in ipairs(o.items) do
        if item.active then selected = item.label break end
    end
    local title = o.sheet_title
    label = Widgets.fit_text(selected or title, math.max(0, right - x - u(20)), "control_bold")
    P.vcenter_text(bb, label, x, o.y, math.max(1, right - x - u(20)), h, "control_bold")
    P.vcenter_text(bb, "▾", right - u(16), o.y, u(16), h, "control")
    P.hit(view, x, o.y, right - x, h, function()
        local choices = {}
        for _, item in ipairs(o.items) do
            choices[#choices + 1] = {label = item.label, checked = item.active, on_tap = item.on_tap}
        end
        if included_actions then
            for _, action in ipairs(o.actions or {}) do choices[#choices + 1] = action end
        end
        require("ktui/sheets").show(view.app, {title = title, actions = choices})
    end, "tabs:choices")
end

-- o = { x, y, w, items = { { label, active, on_tap, id } }, actions = { { label, on_tap, id } } }
-- keep_all opts in to equal-width targets when ordinary labels cannot fit.
-- sheet_title opts an internal consumer into the checked sheet at overflow.
function Kit.tabs(view, bb, o)
    local h = Kit.tabs_h()
    local x = o.x + Kit.pad()
    local right = o.x + o.w - Kit.pad()
    local measured, available = {}, right
    -- Measure first so a narrow fallback never registers clipped action hits.
    for i = #(o.actions or {}), 1, -1 do
        local action = o.actions[i]
        local width = P.text_size(action.label, nil, "control").w
        local ax = available - width
        measured[i] = { x = ax, w = width }
        available = ax - u(18)
    end
    local gap, slot = u(28), nil
    local total, count = 0, #o.items
    for _, item in ipairs(o.items) do
        local role = (o.keep_all or item.active) and "control_bold" or "control"
        total = total + P.text_size(Kit.caps_text(item.label), nil, role).w
    end
    local room = available - x
    local needs_compact = count > 0 and total + u(12) * (count - 1) > room
    local use_sheet = o.sheet_title and needs_compact
    local include_actions = use_sheet and room < u(64)
    if not include_actions then
        for i = #measured, 1, -1 do
            local action, m = o.actions[i], measured[i]
            P.vcenter_text(bb, action.label, m.x, o.y, m.w, h, "control")
            P.hit(view, m.x - u(8), o.y, m.w + u(16), h, action.on_tap, action.id or ("tabs:" .. action.label))
        end
        right = available
    end
    if use_sheet then
        tabs_sheet(view, bb, o, x, right, h, include_actions)
        Kit.rule(bb, o.x, o.y + h - px(), o.w, Theme.ink)
        return h
    end
    if o.keep_all and needs_compact then slot = math.floor(room / count) end
    if total + gap * (count - 1) > room and count > 1 then
        gap = math.max(u(12), math.floor((room - total) / (count - 1)))
    end
    for _i, item in ipairs(o.items) do
        local role = item.active and "control_bold" or "control"
        local text = slot and (item.compact_label or item.label) or Kit.caps_text(item.label)
        local width = slot or P.text_size(text, nil, role).w
        if x + width > right then break end
        if slot then
            P.center_text_box(bb, text, x, o.y, width, h, role)
        else
            P.vcenter_text(bb, text, x, o.y, width, h, role)
        end
        if item.active then
            P.rect(bb, x, o.y + h - u(4), width, u(4), Theme.ink)
        end
        local extra = slot and 0 or u(10)
        P.hit(view, x - extra, o.y, slot and width - 1 or width + extra * 2, h, item.on_tap, item.id or ("tab:" .. item.label))
        x = x + width + (slot and 0 or gap)
    end
    Kit.rule(bb, o.x, o.y + h - px(), o.w, Theme.ink)
    return h
end

function Kit.row_h(two_lines)
    if two_lines then
        return math.max(u(78), Theme.line_h("name") + Theme.line_h("support") + u(24))
    end
    return math.max(u(60), Theme.line_h("control_bold") + u(30))
end

-- A line of a list. With `subtitle` the title is a serif name; without it the
-- row is a setting: bold label left, `value` right.
-- o = { x, y, w, h, title, subtitle, value, chevron, leading(bb,x,y,size),
--       trailing = { text, on_tap }, toggle (optional boolean), on_tap, on_hold, enabled, separator, id }
function Kit.row(view, bb, o)
    local h = o.h or Kit.row_h(o.subtitle ~= nil)
    local enabled = o.enabled ~= false
    local ink = enabled and Theme.ink or Theme.muted
    local x = o.x
    local right = o.x + o.w
    if o.leading then
        local size = (o.leading_cell_h or h) - u(18)
        o.leading(bb, x, o.y + math.floor((h - size) / 2), size)
        x = x + size + u(18)
    end
    local trailing_x
    if o.trailing then
        local size = math.max(u(48), P.text_size(o.trailing.text, nil, "name").w + u(20))
        trailing_x = right - size
        P.center_text_box(bb, o.trailing.text, trailing_x, o.y, size, h, "name", { color = ink })
        right = trailing_x
    end
    if o.toggle ~= nil then
        local switch_w, switch_h = u(52), u(26)
        P.zen_toggle(bb, right - switch_w, o.y + math.floor((h - switch_h) / 2),
            switch_w, switch_h, o.toggle == true)
        right = right - switch_w - u(12)
    end
    if o.chevron then
        local size = P.text_size("›", nil, "name").w
        P.vcenter_text(bb, "›", right - size, o.y, size, h, "name", { color = ink })
        right = right - size - u(10)
    end
    if o.value and o.value ~= "" then
        local max = math.floor(o.w * 0.55)
        local value = Widgets.fit_text(Widgets.sanitize(o.value), max, "control")
        local width = P.text_size(value, nil, "control").w
        P.vcenter_text(bb, value, right - width, o.y, width, h, "control", { color = ink })
        right = right - width - u(12)
    end
    local width = math.max(0, right - x)
    local role = o.subtitle ~= nil and "name" or "control_bold"
    local title = Widgets.fit_text(Widgets.sanitize(o.title or ""), width, role)
    if o.subtitle ~= nil then
        local title_h, sub_h = Theme.line_h("name"), Theme.line_h("support")
        local top = o.y + math.floor((h - title_h - sub_h) / 2)
        P.text(bb, title, x, top, width, role, { color = ink })
        P.text(bb, Widgets.fit_text(Widgets.sanitize(o.subtitle), width, "support"), x, top + title_h,
            width, "support", { color = ink })
    else
        P.vcenter_text(bb, title, x, o.y, width, h, role, { color = ink })
    end
    if o.separator ~= false then
        Kit.rule(bb, o.x, o.y + h - px(), o.w)
    end
    if enabled and (o.on_tap or o.on_hold) then
        P.hit(view, o.x, o.y, o.w, h, o.on_tap or function() end, o.id or ("row:" .. tostring(o.title)))
        view.hitboxes[#view.hitboxes].on_hold = o.on_hold
        if trailing_x and o.trailing.on_tap then
            -- Registered after the row, so it wins its own zone.
            P.hit(view, trailing_x, o.y, o.x + o.w - trailing_x, h, o.trailing.on_tap,
                (o.id or ("row:" .. tostring(o.title))) .. ":trailing")
        end
    end
    return h
end

function Kit.pager_h()
    return math.max(u(54), Theme.line_h("quote") + u(24))
end

-- "‹ page 1 of 4 ›". Optional bounds registers the content (not chrome)
-- for AppView swipes and page keys. They use the same action as the arrows.
function Kit.pager(view, bb, o)
    local h = Kit.pager_h()
    if (o.pages or 1) <= 1 then return h end
    local function turn(step)
        local target = o.page + step
        if target >= 1 and target <= o.pages then o.on_page(target) end
    end
    if o.bounds then
        view.content_pager = {
            bounds = o.bounds, turn = turn, page = o.page, pages = o.pages, context = o.context,
        }
    end
    -- Reserve the total's number of digits for both numbers: arrow locations
    -- should not jump when the current page passes 9, 99, etc.
    local digits = ("8"):rep(#tostring(o.pages))
    local width = P.text_size((o.label:gsub("%d+", digits)), nil, "quote").w
    local side = math.min(u(70), math.floor(o.w / 3))
    width = math.max(0, math.min(width, o.w - side * 2))
    local cx = o.x + math.floor((o.w - width) / 2)
    P.center_text_box(bb, o.label, cx, o.y, width, h, "quote")
    for _i, step in ipairs({ { "‹", -1, cx - side, "pager:prev" }, { "›", 1, cx + width, "pager:next" } }) do
        local target = o.page + step[2]
        local enabled = target >= 1 and target <= o.pages
        P.center_text_box(bb, step[1], step[3], o.y, side, h, "heading",
            { color = enabled and Theme.ink or Theme.hairline })
        if enabled then
            P.hit(view, step[3], o.y, side, h, function() turn(step[2]) end, step[4])
        end
    end
    return h
end

function Kit.chip_h()
    return math.max(u(40), Theme.line_h("control") + u(16))
end

-- Short choices that wrap onto as many lines as they need. The chosen one is
-- drawn with a heavy ink border and bold text (state as shape + text, never
-- colour). o = { x, y, w, items = { { label, active, on_tap, id } } } -> height
function Kit.chips(view, bb, o)
    local h, gap = Kit.chip_h(), u(8)
    local cx, cy = o.x, o.y
    for _i, item in ipairs(o.items) do
        local role = item.active and "control_bold" or "control"
        local width = P.text_size(item.label, nil, role).w + u(28)
        if cx > o.x and cx + width > o.x + o.w then cx, cy = o.x, cy + h + gap end
        P.box(bb, cx, cy, width, h, { border = true, border_size = item.active and u(3) or px(),
            border_color = Theme.ink, background = Theme.bg, radius = u(6) })
        P.center_text_box(bb, item.label, cx, cy, width, h, role, { color = Theme.ink })
        P.hit(view, cx, cy, width, h, item.on_tap, item.id or ("chip:" .. item.label))
        cx = cx + width + gap
    end
    return cy + h - o.y
end

function Kit.chips_h(w, items)
    local h, gap = Kit.chip_h(), u(8)
    local cx, rows = 0, 1
    for _i, item in ipairs(items) do
        local width = P.text_size(item.label, nil, item.active and "control_bold" or "control").w + u(28)
        if cx > 0 and cx + width > w then cx, rows = 0, rows + 1 end
        cx = cx + width + gap
    end
    return rows * h + (rows - 1) * gap
end

-- Split items into pages that fit `list_h`. An item is as tall as its own `h`
-- (default `row_h`). A `keep_next` item (a group header) never ends a page, and
-- an item of a group (`group` = its header) that starts a page gets the header
-- again, flagged `continued`, so a group keeps its context across pages.
-- Pure: returns a list of pages, each a list of { item, index, continued }.
function Kit.paginate(items, list_h, row_h)
    local pages, page, used = {}, nil, 0
    local function height(item) return item.h or row_h end
    local function new_page(item)
        local carry
        if page and #page > 1 and page[#page].item.keep_next then
            carry = page[#page]
            page[#page] = nil
        end
        page, used = {}, 0
        pages[#pages + 1] = page
        if carry then
            page[1] = carry
            used = height(carry.item)
        elseif item.group then
            page[1] = { item = item.group, continued = true }
            used = height(item.group)
        end
    end
    for index, item in ipairs(items) do
        if not page or (#page > 0 and used + height(item) > list_h) then new_page(item) end
        page[#page + 1] = { item = item, index = index }
        used = used + height(item)
    end
    if #pages == 0 then pages[1] = {} end
    return pages
end

-- A paged list: as many items as fit, then "page X of Y". The scroll offset
-- is the page number in list heights (swipes and page keys turn pages without
-- knowing about them), exactly as Home does it. Items may be uneven (see
-- Kit.paginate); `draw(item, cy, index, continued)` paints one.
-- o = { x, y, w, h, items, row_h, scroll, slot, app, draw }
-- Returns the max scroll. Also registers the list bounds.
function Kit.paged_list(view, bb, o)
    local Scroll = require("ktui/scroll")
    local list_h = math.max(1, o.h - Kit.pager_h())
    local pages = Kit.paginate(o.items, list_h, o.row_h)
    local count = #pages
    local page = math.max(1, math.min(count, math.floor((o.scroll or 0) / list_h + 0.5) + 1))
    o.app.state.scroll[o.slot] = (page - 1) * list_h
    local cy = o.y
    for _i, entry in ipairs(pages[page]) do
        o.draw(entry.item, cy, entry.index, entry.continued)
        cy = cy + (entry.item.h or o.row_h)
    end
    Kit.pager(view, bb, { x = o.x, y = o.y + list_h, w = o.w, page = page, pages = count,
        label = o.label_fn and o.label_fn(page, count) or ("%d / %d"):format(page, count),
        bounds = { x = o.x, y = o.y, w = o.w, h = list_h }, context = o.context or o.slot,
        on_page = function(n)
            o.app.state.scroll[o.slot] = (n - 1) * list_h
            o.app:refresh()
        end })
    Scroll.set_list_bounds(view, o.x, o.y, o.w, o.h, list_h)
    view.paged = true
    return (count - 1) * list_h
end

return Kit
