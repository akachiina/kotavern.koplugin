-- Library: everything the user collects and reuses across conversations.

local P = require("ktui/primitives")
local Theme = require("ktui/theme")
local Kit = require("ktui/kit")
local Icons = require("ktui/icons")
local Scroll = require("ktui/scroll")
local _ = require("kt/core/i18n").t

local Library = {}

local u = Kit.u

local function rows(app)
    local Storage = require("kt/files/storage")
    local function count(list, ...)
        local ok, result = pcall(list, ...)
        return ok and result and #result or 0
    end
    local characters = Storage.list_character_files()
    local favorites = 0
    for _i, path in ipairs(characters) do
        if Storage.is_favorite(path) then favorites = favorites + 1 end
    end
    local personas = Storage.list_personas() or {}
    local persona_name = _("None")
    for _i, persona in ipairs(personas.list or {}) do
        if persona.id == personas.active then persona_name = persona.name or "?" end
    end
    local out = {
        { icon = "user", id = "characters", title = _("Characters"),
          subtitle = _("%d · %d favorites"):format(#characters, favorites),
          on_tap = function() app:show_characters() end },
        { icon = "list", id = "groups", title = _("Groups"),
          subtitle = _("%d groups"):format(count(Storage.list_groups)),
          on_tap = function() app:show_groups() end },
        { icon = "eye", id = "personas", title = _("Personas"),
          subtitle = _("Default: %s"):format(persona_name),
          on_tap = function() app:navigate("personas") end },
        { icon = "book", id = "lorebooks", title = _("Lorebooks"),
          subtitle = _("%d books"):format(count(Storage.list_worlds)),
          on_tap = function() app:navigate("lorebooks") end },
        { icon = "bolt", id = "quick_replies", title = _("Quick Replies"),
          subtitle = (function()
              local n = #(app.state.settings.quick_replies or {})
              return n == 0 and _("No saved replies") or _("Replies: %d"):format(n)
          end)(),
          on_tap = function() app:manage_quick_replies() end },
        { icon = "sliders", id = "presets", title = _("Presets"),
          subtitle = _("%d presets"):format(count(Storage.list_presets)),
          on_tap = function() app:navigate("presets") end },
        { icon = "bolt", id = "regex", title = _("Regex Scripts"),
          subtitle = _("%d scripts"):format(app.regex_count and app:regex_count() or #(app.state.settings.regex_scripts or {})),
          on_tap = function() app:navigate("regex_scripts") end },
    }
    local Extensions = require("kt/platform/extensions")
    for _i, screen in ipairs(Extensions.screens("library")) do
        out[#out + 1] = { icon = "plug", id = screen.id, title = screen.title, subtitle = _("Extension"),
            on_tap = function() app:show_extension_screen(screen.id) end }
    end
    return out
end

function Library.draw(view, bb, x, y, w, h, scroll)
    local items = rows(view.app)
    local row_h = Kit.row_h(true)
    return Scroll.scrolled_list(view, bb, items, x, y, w, h, scroll, row_h, 0, function(item, cy)
        Kit.row(view, bb, {
            x = x + Kit.pad(), y = cy, w = w - Kit.pad() * 2, h = row_h,
            title = item.title, subtitle = item.subtitle, chevron = true,
            id = "library:" .. item.id, on_tap = item.on_tap,
            leading = function(target, lx, ly, size)
                Icons.center(target, item.icon, lx, ly, size, size, u(12), { color = Theme.ink })
            end,
        })
    end)
end

return Library
