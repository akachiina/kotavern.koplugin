-- Experimental page shell for the chat: a theme (grid data from an extension)
-- places the regions of the page. The host keeps ownership of what each
-- region does (scroll, composer, hits); the theme only says where.
local Canvas = require("ktui/canvas")
local P = require("ktui/primitives")
local Theme = require("ktui/theme")

local Shell = {}

-- { rects = { messages, composer?, portrait? } } in page coordinates, or nil
-- (flag off, no shell, unusable geometry): the default page stays.
function Shell.resolve(view, x, y, w, h)
    local settings = view.app.state.settings
    if not settings.experimental_lua_themes then return nil end
    local ExtApi = require("kt/platform/ext_api")
    local renderer = ExtApi.theme(settings, "list")
    local spec = renderer and renderer.shell
    if not spec then return nil end
    local _scale, px = Canvas.units()
    local ok, rects = pcall(require("kt/platform/theme_grid").shell, spec, w, h, px,
        { landscape = w > h })
    if not ok or not rects then return nil end
    for _name, r in pairs(rects) do
        r.x, r.y = r.x + x, r.y + y
    end
    return { rects = rects }
end

-- The character portrait region: the card image, cropped to fill, tappable.
function Shell.paint_portrait(view, bb, shell)
    local r = shell.rects.portrait
    if not r then return end
    local state = view.app.state
    local image = (state.current_character_data and state.current_character_data.png_path)
        or state.current_character_file
    P.rect(bb, r.x, r.y, r.w, r.h, Theme.chat_bg)
    if image and image ~= "" and P.image(bb, image, r.x, r.y, r.w, r.h, { cover = true }) then
        view.dithered = true
        if view.app.show_character_image_fullscreen then
            P.hit(view, r.x, r.y, r.w, r.h, function()
                view.app:show_character_image_fullscreen(image)
            end, "chat_portrait")
        end
    end
    P.stroke(bb, r.x, r.y, r.w, r.h, math.max(1, Theme.scale(1)), Theme.chat_ink or Theme.ink)
end

return Shell
