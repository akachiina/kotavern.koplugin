-- Model picker: what the endpoint offers, filtered live, with the chosen one
-- marked. A typed filter that matches nothing can still be used as the model
-- ID (endpoints without /models, or models the list does not show).

local P = require("ktui/primitives")
local Theme = require("ktui/theme")
local Kit = require("ktui/kit")
local Widgets = require("ktui/widgets")
local Scroll = require("ktui/scroll")
local _ = require("kt/core/i18n").t

local Picker = {}

-- Rows for a model list and a query: pure, so the filtering is testable.
function Picker.rows(models, query, selected)
    local q = (query or ""):lower()
    local rows, exact = {}, false
    for _i, id in ipairs(models or {}) do
        if q == "" or id:lower():find(q, 1, true) then
            rows[#rows + 1] = { id = id, checked = selected == id }
        end
        if id:lower() == q then exact = true end
    end
    local custom = (query and query ~= "" and not exact) and query or nil
    return rows, custom
end

function Picker.draw(view, bb, x, y, w, h, scroll)
    local app = view.app
    local st = app.state.model_picker
    P.rect(bb, x, y, w, h, Theme.bg)
    if not st then
        Widgets.empty_state(view, bb, { x = x, y = y, w = w, h = h, icon = "search",
            text = _("No model list. Use Search Model.") })
        Scroll.set_list_bounds(view, x, y, w, h, h)
        return 0
    end
    local rows, custom = Picker.rows(st.models, st.query, st.selected)
    local has_query = st.query and st.query ~= ""
    local bar_h = Widgets.page_bar(view, bb, {
        x = x, y = y, w = w, title = _("Select Model"),
        actions = { { label = has_query and ("\"" .. st.query .. "\"") or _("Filter"),
            icon = "search", on_tap = function() app:show_model_search() end } },
    })
    local top = y + bar_h
    P.text(bb, tostring(#rows) .. " / " .. tostring(#(st.models or {})), x + Kit.pad(), top + Kit.u(4),
        w - Kit.pad() * 2, "support", { color = Theme.muted })
    top = top + Theme.line_h("support") + Kit.u(10)

    local items = {}
    for _i, r in ipairs(rows) do items[#items + 1] = r end
    if custom then items[#items + 1] = { custom = custom } end
    if #items == 0 then
        Widgets.empty_state(view, bb, { x = x, y = top, w = w, h = h - (top - y), icon = "search",
            text = _("No models match.") })
        Scroll.set_list_bounds(view, x, y, w, h, h)
        return 0
    end
    local row_h = Kit.row_h(false)
    return Kit.paged_list(view, bb, {
        x = x, y = top, w = w, h = h - (top - y), items = items, row_h = row_h, scroll = scroll,
        slot = app:scroll_key(), app = app,
        label_fn = function(page, pages) return _("page %d of %d"):format(page, pages) end,
        draw = function(item, cy)
            if item.custom then
                Kit.row(view, bb, { x = x + Kit.pad(), y = cy, w = w - Kit.pad() * 2, h = row_h,
                    title = _("Use as model ID") .. ": " .. item.custom, chevron = true, id = "model:custom",
                    on_tap = function() app:pick_model(item.custom) end })
                return
            end
            Kit.row(view, bb, { x = x + Kit.pad(), y = cy, w = w - Kit.pad() * 2, h = row_h,
                title = item.id, value = item.checked and "✓" or nil, id = "model:" .. item.id,
                on_tap = function() app:pick_model(item.id) end })
        end,
    })
end

return Picker
