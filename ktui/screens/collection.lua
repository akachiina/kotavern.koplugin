-- One list for everything the user collects (presets, personas, lorebooks,
-- regex scripts): a row per item with its state as text, the item's actions on
-- tap, an empty state that says what the collection is for.
--
-- spec = { items, empty = { icon, text, action }, row = function(item, view) ->
--   { title, subtitle, value, leading(bb,x,y,size), on_tap, on_hold, trailing, id } }

local P = require("ktui/primitives")
local Theme = require("ktui/theme")
local Kit = require("ktui/kit")
local Scroll = require("ktui/scroll")
local Widgets = require("ktui/widgets")

local Collection = {}

function Collection.draw(view, bb, x, y, w, h, scroll, spec)
    P.rect(bb, x, y, w, h, Theme.bg)
    if #spec.items == 0 then
        Widgets.empty_state(view, bb, {
            x = x, y = y, w = w, h = h, icon = spec.empty.icon,
            -- No button: the page's header already carries the "New" pill.
            text = spec.empty.text, bgcolor = Theme.bg,
        })
        Scroll.set_list_bounds(view, x, y, w, h, h)
        return 0
    end
    local row_h = Kit.row_h(true)
    return Scroll.scrolled_list(view, bb, spec.items, x, y, w, h, scroll, row_h, 0, function(item, cy, scrollable)
        local r = spec.row(item, view)
        Kit.row(view, bb, {
            x = x + Kit.pad(), y = cy, w = w - Kit.pad() * 2 - (scrollable and Theme.scrollbar_w() or 0), h = row_h,
            title = Widgets.sanitize(r.title or "?"), subtitle = Widgets.sanitize(r.subtitle or ""),
            value = r.value, leading = r.leading, trailing = r.trailing,
            on_tap = r.on_tap, on_hold = r.on_hold, id = r.id,
        })
    end)
end

return Collection
