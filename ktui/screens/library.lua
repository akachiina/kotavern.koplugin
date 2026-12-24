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
    if #characters > 0 then
        local marked = {}
        for _, path in ipairs(Storage.list_favorites()) do marked[path] = true end
        for _, path in ipairs(characters) do
            if marked[path] then favorites = favorites + 1 end
        end
    end
    local personas = Storage.list_personas() or {}
    local persona_name
    for _i, persona in ipairs(personas.list or {}) do
        if persona.id == personas.active then persona_name = persona.name or "?" end
    end
    local groups, presets = count(Storage.list_groups), count(Storage.list_presets)
    local scripts = app.regex_count and app:regex_count() or #(app.state.settings.regex_scripts or {})
    local out = {
        { icon = "user", id = "characters", title = _("Characters"),
          subtitle = _("Total: %d · Favorites: %d"):format(#characters, favorites),
          on_tap = function() app:show_characters() end },
        { icon = "list", id = "groups", title = _("Groups"),
          subtitle = groups == 0 and _("No groups") or (groups == 1 and _("%d group") or _("%d groups")):format(groups),
          on_tap = function() app:show_groups() end },
        { icon = "eye", id = "personas", title = _("Personas"),
          subtitle = persona_name and _("Default: %s"):format(persona_name) or _("No default Persona set"),
          on_tap = function() app:navigate("personas") end },
        { icon = "book", id = "lorebooks", title = _("Lorebooks"),
          subtitle = _("Lorebooks: %d"):format(count(Storage.list_worlds)),
          on_tap = function() app:navigate("lorebooks") end },
        { icon = "bolt", id = "quick_replies", title = _("Quick Replies"),
          subtitle = (function()
              local n = #(app.state.settings.quick_replies or {})
              return n == 0 and _("No saved replies") or _("Replies: %d"):format(n)
          end)(),
          on_tap = function() app:manage_quick_replies() end },
        { icon = "sliders", id = "presets", title = _("Presets"),
          subtitle = presets == 0 and _("No presets") or (presets == 1 and _("%d preset") or _("%d presets")):format(presets),
          on_tap = function() app:navigate("presets") end },
        { icon = "bolt", id = "regex", title = _("Regex Scripts"),
          subtitle = scripts == 0 and _("No scripts") or (scripts == 1 and _("%d script") or _("%d scripts")):format(scripts),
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
    -- Density changes the gap around the two text lines, not their font or
    -- the icon column. Use this same height for painting, hits and scrolling.
    local normal_h = Kit.row_h(true)
    local text_h = Theme.line_h("name") + Theme.line_h("support")
    local row_h = math.max(u(44), text_h + math.floor((normal_h - text_h) * Theme.get_density() + 0.5))
    return Scroll.scrolled_list(view, bb, items, x, y, w, h, scroll, row_h, 0, function(item, cy)
        Kit.row(view, bb, {
            x = x + Kit.pad(), y = cy, w = w - Kit.pad() * 2, h = row_h,
            title = item.title, subtitle = item.subtitle, chevron = true, leading_cell_h = normal_h,
            id = "library:" .. item.id, on_tap = item.on_tap,
            leading = function(target, lx, ly, size)
                Icons.center(target, item.icon, lx, ly, size, size, u(12), { color = Theme.ink })
            end,
        })
    end)
end

return Library
