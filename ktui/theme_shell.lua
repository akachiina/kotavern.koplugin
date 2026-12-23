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
    local scale, px = Canvas.units()
    local Grid = require("kt/platform/theme_grid")
    if type(spec) == "function" then
        -- Lua door: the callback returns the same data a table would hold.
        if (renderer.shell_failures or 0) >= 3 then return nil end
        local ok, out = pcall(spec, { w = math.floor(w / scale), h = math.floor(h / scale),
            landscape = w > h, dir = renderer.dir,
            name = view.app.state.current_character or "" })
        if not ok or Grid.validate_shell(out) then
            renderer.shell_failures = (renderer.shell_failures or 0) + 1
            return nil
        end
        spec = out
    end
    local ok, rects, decor = pcall(Grid.shell, spec, w, h, px, { landscape = w > h })
    if not ok or not rects then return nil end
    for _name, r in pairs(rects) do
        r.x, r.y = r.x + x, r.y + y
    end
    for _i, item in ipairs(decor or {}) do
        item.x, item.y = item.x + x, item.y + y
        if item.file then item.file = renderer.dir .. "/" .. item.file end
    end
    return { rects = rects, decor = decor, style = spec.style }
end

-- Decorations of the shell (rects, images, text), painted behind the list.
function Shell.paint_decor(view, bb, shell)
    for _i, item in ipairs(shell.decor or {}) do
        if item.kind == "rect" then
            P.rect(bb, item.x, item.y, item.w, item.h, Canvas.token(item.color))
        elseif item.kind == "frame" then
            Canvas.frame(bb, item.x, item.y, item.w, item.h, Canvas.token(item.color))
        elseif item.kind == "image" then
            if P.image(bb, item.file, item.x, item.y, item.w, item.h, { cover = true }) then
                view.dithered = true
            end
        else
            Canvas.text(bb, item.text, item.x, item.y, item.w, item.role, item.align,
                item.color and Canvas.token(item.color) or Theme.chat_ink)
        end
    end
end

-- The character portrait region: the card image, cropped to fill, tappable.
function Shell.paint_portrait(view, bb, shell)
    local r = shell.rects.portrait
    if not r then return end
    local state = view.app.state
    local image = (state.current_character_data and state.current_character_data.png_path)
        or state.current_character_file
    P.rect(bb, r.x, r.y, r.w, r.h, Theme.chat_bg)
    if not image or image == "" then
        local size = math.min(r.w, r.h) - Theme.scale(16)
        if size > 0 then
            require("ktui/widgets").avatar(bb, r.x + math.floor((r.w - size) / 2),
                r.y + math.floor((r.h - size) / 2), size, nil,
                view.app.state.current_character or "?", Theme.chat_bg, "square")
        end
    end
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
