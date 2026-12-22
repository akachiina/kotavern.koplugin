-- Settings > Extensions: what is installed, what is on, what failed.

local P = require("ktui/primitives")
local Theme = require("ktui/theme")
local Kit = require("ktui/kit")
local Widgets = require("ktui/widgets")
local Scroll = require("ktui/scroll")
local Extensions = require("kt/platform/extensions")
local _ = require("kt/core/i18n").t

local Manager = {}

local u = Kit.u

-- Where an extension's own settings live: its "settings" screen.
local function settings_screen(id)
    for _i, screen in ipairs(Extensions.screens("settings")) do
        if screen.owner == id then return screen end
    end
end

local function schema_form(app, entry)
    local ext = Extensions.loaded_entry(entry.id)
    local spec = ext and Extensions.schema_spec(entry, ext.api)
    if not spec then return nil end
    local rows = {}
    for _i, row in ipairs(spec.sections[1].rows) do
        local current = row.get()
        local value = row.kind == "toggle" and (current and _("on") or _("off")) or tostring(current or "")
        for _oi, option in ipairs(row.kind == "choice" and row.options or {}) do
            if option.value == current then value = option.label end
        end
        local function save(value)
            local ok=row.set(value)
            if ok==false then
                require("ktui/notify").toast(_("Could not save: ")..row.text,"problem")
            end
            app:refresh(true)
        end
        rows[#rows + 1] = { label = row.text, value = value, on_tap = function()
            if row.kind == "toggle" then
                save(not current)
                return
            end
            if row.kind == "choice" then
                local choices = {}
                for _oi, option in ipairs(row.options or {}) do
                    choices[#choices + 1] = { label = option.label, checked = option.value == current,
                        on_tap = function()
                            save(option.value)
                        end }
                end
                require("ktui/sheets").show(app, { title = row.text, actions = choices })
                return
            end
            if row.kind=="number" and row.min and row.max and row.min<=row.max then
                require("ktui/modals").number{title=row.text, value=math.max(row.min,math.min(row.max,tonumber(current) or row.min)),
                    min=row.min,max=row.max,step=row.step,unit=row.unit,ok_text=_("Save"),
                    callback=save}
                return
            end
            require("ktui/modals").input(row.text, value, row.hint or "", _("Save"), function(text)
                local result=row.kind=="number" and tonumber(text) or text
                if row.kind=="number" then
                    result=tonumber(text)
                    if not result then return end
                    if row.min then result=math.max(row.min,result) end
                    if row.max then result=math.min(row.max,result) end
                end
                save(result)
            end, nil, row.multiline)
        end }
    end
    return rows
end

function Manager.actions(app, entry, problem)
    local Sheets = require("ktui/sheets")
    local actions = {}
    local screen = settings_screen(entry.id)
    if screen then
        actions[#actions + 1] = { label = _("Settings"), chevron = true,
            on_tap = function() app:show_extension_screen(screen.id) end }
    else
        for _i, row in ipairs(schema_form(app, entry) or {}) do actions[#actions + 1] = row end
    end
    if problem then
        actions[#actions + 1] = { label = _("View details"), chevron = true, on_tap = function()
            require("ktui/modals").info(problem)
        end }
        actions[#actions + 1] = { label = _("Try again"),
            on_tap = function() app:set_extension_enabled(entry.id, true) end }
    end
    if not entry.error then
        actions[#actions + 1] = { label = entry.enabled and _("Turn off") or _("Turn on"),
            on_tap = function() app:set_extension_enabled(entry.id, not entry.enabled) end }
    end
    if entry.repo and not entry.bundled then
        actions[#actions + 1] = { label = _("Update"), value = entry.repo,
            on_tap = function() app:update_extension(entry.id) end }
    end
    if not entry.bundled then
        actions[#actions + 1] = { label = _("Remove"), danger = true, on_tap = function()
            Sheets.confirm(app, {
                title = _("Remove extension"),
                text = _("The extension and its settings are removed."),
                ok_label = _("Remove"), danger = true,
                on_ok = function() app:remove_extension(entry.id) end,
            })
        end }
    end
    Sheets.show(app, { title = entry.name, text = entry.description, actions = actions })
end

function Manager.install_menu(app)
    local safe = (app.state.settings.extensions or {}).safe_mode == true
    require("ktui/sheets").show(app, { title = _("Install extension"), actions = {
        { label = _("From GitHub or a web address"), on_tap = function() app:install_extension("url") end },
        { label = _("From a ZIP file"), on_tap = function() app:install_extension("file") end },
        { label = _("From a folder (its manifest.json)"), on_tap = function() app:install_extension("folder") end },
        { header = true, label = _("Recovery") },
        { label = _("Safe mode"), value = safe and _("on") or _("off"),
          on_tap = function() app:set_extension_safe_mode(not safe) end },
    } })
end

local function origin(entry)
    local parts = {}
    parts[1] = entry.bundled and _("included") or (entry.repo or _("installed"))
    if entry.version and entry.version ~= "" then parts[#parts + 1] = entry.version end
    return table.concat(parts, " · ")
end

function Manager.draw(view, bb, x, y, w, h, scroll)
    P.rect(bb, x, y, w, h, Theme.bg)
    local app = view.app
    local pad = Kit.pad()
    local inner = w - pad * 2
    local entries = app.state.extensions or Extensions.list(app.state.settings)
    local problems = {}
    for _i, problem in ipairs(Extensions.problems(app.state.settings)) do
        problems[problem.id] = problem.text
    end
    local safe = (app.state.settings.extensions or {}).safe_mode == true

    local warning = _("Extensions run code on your device and can read your data. Install only from people you trust.")
    if safe then warning = _("Safe mode: installed extensions are not loaded.") end
    local warning_h = P.paragraph_height(warning, inner, "quote") + u(20)
    local footer_y = y + h - warning_h
    Kit.rule(bb, x, footer_y, w, Theme.ink)
    P.paragraph(bb, warning, x + pad, footer_y + u(10), inner, warning_h - u(20), "quote")

    local row_h = Kit.row_h(true)
    local items = {}
    for _i, entry in ipairs(entries) do
        items[#items + 1] = { entry = entry, problem = problems[entry.id],
            h = problems[entry.id] and row_h + Theme.line_h("support") or row_h }
    end
    if #items == 0 then
        P.paragraph(bb, _("No extensions found."), x + pad, y + u(20), inner, footer_y - y - u(40), "default")
        return 0
    end

    return Scroll.scrolled_list_var(view, bb, items, x, y, w, footer_y - y, scroll, 0, function(item, top)
        local entry, problem = item.entry, item.problem
        local state = problem and ("! " .. _("error"))
            or entry.enabled and ("● " .. _("on")) or ("○ " .. _("off"))
        local state_w = P.text_size(state, nil, "control_bold").w
        local text_w = inner - state_w - u(16)
        local name_h, sub_h = Theme.line_h("name"), Theme.line_h("support")
        local line = top + math.floor((row_h - name_h - sub_h) / 2)
        P.text(bb, Widgets.fit_text(Widgets.sanitize(entry.name), text_w, "name"), x + pad, line, text_w, "name")
        P.text(bb, Widgets.fit_text(origin(entry), text_w, "support"), x + pad, line + name_h, text_w, "support")
        P.text(bb, state, x + w - pad - state_w, line, state_w, "control_bold")
        if problem then
            P.text(bb, Widgets.fit_text(Widgets.sanitize(problem), inner, "support"), x + pad,
                line + name_h + sub_h, inner, "support")
        end
        Kit.rule(bb, x + pad, top + item.h - math.max(1, u(1)), inner)
        P.hit(view, x, top, w, item.h, function() Manager.actions(app, entry, problem) end, "ext:" .. entry.id)
        -- The state mark is its own switch; a broken manifest has none.
        if not entry.error then
            P.hit(view, x + w - pad - state_w - u(16), top, state_w + u(16) + pad, row_h, function()
                app:set_extension_enabled(entry.id, not entry.enabled)
            end, "ext_toggle:" .. entry.id)
        end
    end)
end

return Manager
