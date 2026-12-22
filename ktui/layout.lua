-- Where the chrome and the page go, from the screen's shape. Portrait: the
-- navigation is a bottom bar (the chat has none). Landscape: it is a rail on
-- the left, and a wide enough chat keeps the conversation list beside it.

local Layout = {}

local LIST_SHARE = 0.34

-- o = { header_h, nav_h, rail_w, pane_min, page } -> { content, bar?, rail?, list? }
function Layout.compute(w, h, o)
    local top = o.header_h
    local body_h = h - top
    if o.immersive then return {content={x=0,y=top,w=w,h=body_h}} end
    if w <= h then
        if o.page == "chat" then
            return { content = { x = 0, y = top, w = w, h = body_h } }
        end
        return {
            content = { x = 0, y = top, w = w, h = body_h - o.nav_h },
            bar = { x = 0, y = h - o.nav_h, w = w, h = o.nav_h },
        }
    end
    local out = {
        rail = { x = 0, y = top, w = o.rail_w, h = body_h },
        content = { x = o.rail_w, y = top, w = w - o.rail_w, h = body_h },
    }
    local list_w = math.floor((w - o.rail_w) * LIST_SHARE)
    if o.page == "chat" and list_w >= (o.pane_min or math.huge) then
        out.list = { x = o.rail_w, y = top, w = list_w, h = body_h }
        out.content = { x = o.rail_w + list_w, y = top, w = w - o.rail_w - list_w, h = body_h }
    end
    return out
end

return Layout
