-- Connection editor: the three things that make a connection work (provider,
-- key, model) first, a test right there, and the technical options folded
-- under "Advanced". Temperature and max tokens belong to the preset; a
-- connection that already carries its own keeps them (still applied as a
-- fallback) and shows them here, new connections do not offer them.

local P = require("ktui/primitives")
local Theme = require("ktui/theme")
local Kit = require("ktui/kit")
local Scroll = require("ktui/scroll")
local Widgets = require("ktui/widgets")
local _ = require("gettext")

local Editor = {}

local ADVANCED = {
    "model_id", "stop", "extra_headers", "start_reply_with", "post_processing",
    "extended_samplers", "function_calling", "streaming",
}
local LEGACY = { "temperature", "max_tokens" }

local function field_value(draft, field)
    local v = draft[field.key]
    if field.boolean then
        return v == true and _("True") or (v == false and _("False") or _("Default"))
    end
    if v == nil or v == "" then return "" end
    if field.key == "api_key" then return "***" .. tostring(v):sub(-4) end
    return tostring(v)
end

-- The rows of the page, in order. Pure data so the layout is testable.
function Editor.rows(app, draft, adv_open)
    local fields = {}
    local by_key = {}
    local list = app.CONNECTION_FIELDS
    if not list then
        -- Callers without the App (the headless harness' fake app).
        local ok_app, App = pcall(require, "kt/app/app")
        list = (ok_app and App.CONNECTION_FIELDS) or {}
    end
    for _i, f in ipairs(list) do
        fields[#fields + 1] = f
        by_key[f.key] = f
    end
    local rows = {}
    local function field_row(key, title)
        local f = by_key[key]
        if not f then return end
        rows[#rows + 1] = { field = key, title = title or _(f.title),
            value = field_value(draft, f) }
    end
    rows[#rows + 1] = { section = _("Connection") }
    local Client = require("kt/providers/client")
    rows[#rows + 1] = { title = _("All providers"), id = "provider", action = "provider",
        value = Client.provider_name(draft.base_url) or draft.base_url or "" }
    field_row("name", _("Name"))
    field_row("base_url", _("API URL"))
    field_row("api_key", _("API Key"))
    rows[#rows + 1] = { section = _("Model") }
    rows[#rows + 1] = { title = _("Model"), id = "model", action = "model",
        value = draft.model_id or "" }
    local Providers = require("kt/providers/registry")
    if #Providers.list() > 1 then
        rows[#rows + 1] = { title = _("API type"), id = "api_type", action = "api_type",
            value = Providers.for_connection(draft).title or _("OpenAI-compatible") }
    end
    -- Only connections that already carry them (older versions stored them here).
    for _i, key in ipairs(LEGACY) do
        if draft[key] ~= nil and draft[key] ~= "" then
            field_row(key, _(by_key[key].title) .. " · " .. _("fallback when the preset has none"))
        end
    end
    rows[#rows + 1] = { section = _("Advanced"), id = "advanced", toggle = true, open = adv_open }
    if adv_open then
        for _i, key in ipairs(ADVANCED) do field_row(key) end
    end
    return rows
end

function Editor.draw(view, bb, x, y, w, h, scroll)
    local app = view.app
    local draft = app.state.editing_connection
    P.rect(bb, x, y, w, h, Theme.bg)
    if not draft then
        Widgets.empty_state(view, bb, { x = x, y = y, w = w, h = h, icon = "plug", text = _("Nothing to edit.") })
        Scroll.set_list_bounds(view, x, y, w, h, h)
        return 0
    end
    local Connections = require("ktui/screens/connections")
    local bar_h = Widgets.page_bar(view, bb, {
        x = x, y = y, w = w, title = _("Edit Connection"),
        actions = {
            draft.id ~= nil and app.state.testing_conn_id == draft.id
                and { label = _("Cancel test"), icon = "ban", on_tap = function() Connections.cancel_test(view) end }
                or { label = _("Test"), icon = "bolt", enabled = draft.base_url and draft.base_url ~= "",
                    on_tap = function() Connections.test(view, draft) end },
            { label = _("Save"), icon = "save", kind = "primary", on_tap = function() app:save_connection_edit() end },
        },
    })
    local top = y + bar_h
    -- The common providers are one tap: they fill address and name.
    local Client = require("kt/providers/client")
    local current = Client.provider_name(draft.base_url)
    local chips = {}
    for _i, p in ipairs(app.PROVIDER_PRESETS or require("kt/providers/presets")) do
        if #chips < 4 then
            chips[#chips + 1] = { label = p.name:gsub(" %(.-%)", ""), active = current == p.name,
                id = "conn_editor:chip:" .. p.name, on_tap = function() app:apply_provider_preset(p) end }
        end
    end
    local chips_h = Kit.chips(view, bb, { x = x + Kit.pad(), y = top + Kit.u(6), w = w - Kit.pad() * 2, items = chips })
    top = top + chips_h + Kit.u(14)
    -- The verdict of the last test sits under the bar, not in a popup.
    local status_h = Theme.line_h("control_bold") + Kit.u(10)
    -- Prominent while a test runs or after it failed; quiet when nothing happened.
    local verdict = Connections.status_text(app, draft)
    local loud = app.state.testing_conn_id == draft.id
        or (app.state.conn_tests and app.state.conn_tests[draft.id] ~= nil)
    P.text(bb, Widgets.fit_text(verdict, w - Kit.pad() * 2, loud and "control_bold" or "support", { bold = loud }),
        x + Kit.pad(), top + Kit.u(4), w - Kit.pad() * 2, loud and "control_bold" or "support",
        { color = loud and Theme.ink or Theme.muted, bold = loud })
    top = top + status_h

    local rows = Editor.rows(app, draft, app.state.conn_advanced_open == true)
    local row_h = Kit.row_h(false)
    return Scroll.scrolled_list(view, bb, rows, x, top, w, h - (top - y), scroll, row_h, 0,
        function(row, cy, scrollable)
            local rw = w - Kit.pad() * 2 - (scrollable and Theme.scrollbar_w() or 0)
            local rx = x + Kit.pad()
            if row.section then
                Kit.caps(bb, row.section .. (row.toggle and (row.open and "  ▾" or "  ▸") or ""),
                    rx, cy + row_h - Theme.line_h("label") - Kit.u(8), rw)
                if row.toggle then
                    P.hit(view, rx, cy, rw, row_h, function()
                        app.state.conn_advanced_open = not row.open
                        view:refresh(true)
                    end, "conn_editor:advanced")
                end
                return
            end
            local function tap()
                if row.action == "provider" then app:pick_provider()
                elseif row.action == "model" then app:search_connection_model()
                elseif row.action == "api_type" then app:pick_api_type()
                else app:edit_connection_field(row.field) end
            end
            local missing = (row.field == "name" or row.field == "base_url") and row.value == ""
            Kit.row(view, bb, {
                x = rx, y = cy, w = rw, h = row_h, title = row.title,
                value = missing and _("(required)") or row.value, chevron = true,
                on_tap = tap, id = "conn_editor:" .. tostring(row.id or row.field),
            })
        end)
end

return Editor
