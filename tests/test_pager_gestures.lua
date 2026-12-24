-- AppView routes native swipe and timed pan releases to the existing pager.
local boxes = {}
local function contains(b, x, y)
    return x >= b.x and x <= b.x + b.w and y >= b.y and y <= b.y + b.h
end
package.loaded["ktui/primitives"] = {
    text_size = function(s) return { w = #s * 8 } end,
    center_text_box = function() end,
    vcenter_text = function() end,
    contains = contains,
    hit = function(_, x, y, w, h, cb, id) boxes[id] = { x = x, y = y, w = w, h = h, cb = cb } end,
}
package.loaded["ktui/theme"] = { scale = function(n) return n end, line_h = function() return 20 end }
package.loaded["device"] = { screen = { getHeight = function() return 800 end } }
package.loaded["ui/widget/container/inputcontainer"] = { extend = function(_, t) return t end }
for _, path in ipairs({
    "device/input", "ui/geometry", "ui/gesturerange", "ui/uimanager",
    "ktui/header", "ktui/nav", "ktui/layout", "ktui/screens/chat_pane",
    "ktui/pages", "ktui/scroll", "ktui/widgets",
}) do
    package.loaded[path] = {}
end
local sheet
package.loaded["ktui/sheets"] = { active = function() return sheet end, scroll_by = function() end }
local View = require("ktui/app_view")
local Kit = require("ktui/kit")
local view = setmetatable({ app = { state = { page = "dashboard" } }, hitboxes = {} }, { __index = View })
local bounds = { x = 20, y = 100, w = 500, h = 500 }
local selected, changes = 0, 0
local function show(page, count, context)
    boxes = {}
    view.content_pager = nil
    Kit.pager(view, {}, { x = bounds.x, y = 600, w = bounds.w, bounds = bounds,
        page = page, pages = count, context = context, label = ("page %d of %d"):format(page, count),
        on_page = function(index) selected = index; changes = changes + 1 end })
end
show(9, 12)
local x1, x2 = boxes["pager:prev"].x, boxes["pager:next"].x
show(10, 12)
assert(boxes["pager:prev"].x == x1 and boxes["pager:next"].x == x2)
boxes["pager:next"].cb()
assert(selected == 11 and changes == 1)

local start = { x = 450, y = 200 }
local finish = { x = 65, y = 210 }
local fast = { pos = start, direction = "west", end_pos = finish }
local pan = { start_pos = start, pos = finish, direction = "west" }
local ending = { pos = finish }
local dragged, scroll_steps = 0, 0
view.max_scroll = 1500
view.list_bounds = bounds
view.app.scroll_key = function() return "home" end
view.app.state.scroll = { home = 500 }
view._drag_list_to = function() dragged = dragged + 1 end
view._end_list_drag = function(self) self._list_dragging = nil end
view._scroll_list = function(_, step) scroll_steps = scroll_steps + step end

view:onPanKotavern(nil, pan)
assert(dragged == 0 and not view._list_dragging)
view:onSwipeKotavern(nil, fast)
assert(selected == 11 and changes == 2)
view:onPanReleaseKotavern(nil, ending)
assert(changes == 2, "fast swipe must turn only once")
view:onPanKotavern(nil, pan)
view:onPanReleaseKotavern(nil, ending)
assert(selected == 11 and changes == 3)

view:onPanKotavern(nil, pan)
view:onPanReleaseKotavern(nil, { pos = { x = 65, y = 550 } })
view:onPanKotavern(nil, pan)
view:onPanReleaseKotavern(nil, { pos = { x = 439, y = 201 } })
view:onSwipeKotavern(nil, { pos = { x = 450, y = 95 }, end_pos = finish, direction = "west" })
view:onSwipeKotavern(nil, { pos = { x = 450, y = 600 }, end_pos = finish, direction = "west" })
assert(changes == 3, "diagonal, short, header and footer gestures must not turn")

view:onPanKotavern(nil, pan)
show(10, 12)
view:onPanReleaseKotavern(nil, ending)
assert(changes == 4 and selected == 11, "repainting the same page must not swallow the gesture")
changes = 3

view:onPanKotavern(nil, pan)
show(11, 12)
view:onPanReleaseKotavern(nil, ending)
assert(changes == 3, "old page's gesture must not activate a different page")
show(10, 12)
view:onPanKotavern(nil, pan)
view.app.state.page = "chat"
view.app.state.messages = { { role = "assistant", swipes = { "a", "b" } } }
view.app.cycle_swipe = function() error("old route's gesture must not switch chat alternatives") end
view:onSwipeKotavern(nil, fast)
assert(changes == 3, "old route's gesture must not activate a different route")
view.app.state.page = "dashboard"
show(10, 12, "gallery:all")
view:onPanKotavern(nil, pan)
show(10, 12, "gallery:built-in")
view:onSwipeKotavern(nil, fast)
assert(changes == 3, "old filter's gesture must not activate a different filter")
view:onKotavernScroll(-1)
assert(selected == 9 and changes == 4)
sheet = true
view:onSwipeKotavern(nil, fast)
view:onKotavernScroll(1)
sheet = nil
view.ext_canvas = { swipe = function() return true end }
view.refresh = function() end
view:onSwipeKotavern(nil, fast)
view.ext_canvas = nil
view.app.state.book_active = true
assert(view:onSwipeKotavern(nil, fast) == false)
view.app.state.book_active = nil
assert(changes == 4, "sheet, canvas and reader own their input")
view:onPanKotavern(nil, { pos = finish, start_pos = start, direction = "north" })
assert(dragged == 1)
view:onSwipeKotavern(nil, { pos = start, direction = "north" })
assert(scroll_steps == 1 and changes == 4)

show(12, 12)
view:onSwipeKotavern(nil, fast)
show(1, 1)
assert(not view.content_pager)
view:onSwipeKotavern(nil, fast)
assert(changes == 4, "last or single page must stay in range")
print("Pager: shared arrows/keys/fast and slow gestures, geometry, precedence and boundaries passed")
