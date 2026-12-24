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
local _ = require("kt/core/i18n").t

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
    if field.key == "api_key" then return "••••" end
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
    local known = Client.provider_name(draft.base_url) or draft.provider
    rows[#rows + 1] = { title = _("Provider"), id = "provider", action = "provider",
        value = Client.provider_name(draft.base_url) or (draft.provider and
            (require("kt/providers/registry").for_connection(draft).title)) or _("Custom address") }
    field_row("api_key", _("API Key"))
    rows[#rows + 1] = { section = _("Model") }
    rows[#rows + 1] = { title = _("Model"), id = "model", action = "model",
        value = draft.model_id or "" }
    field_row("name", _("Name"))
    -- A known provider brings its address; a custom one makes it a main field.
    local Providers = require("kt/providers/registry")
    local function api_type_row()
        if #Providers.list() > 1 then
            rows[#rows + 1] = { title = _("API type"), id = "api_type", action = "api_type",
                value = Providers.for_connection(draft).title or _("OpenAI-compatible") }
        end
    end
    if not known then
        field_row("base_url", _("API URL"))
        api_type_row()
    end
    -- Only connections that already carry them (older versions stored them here).
    for _i, key in ipairs(LEGACY) do
        if draft[key] ~= nil and draft[key] ~= "" then
            field_row(key, _(by_key[key].title) .. " · " .. _("fallback when the preset has none"))
        end
    end
    rows[#rows + 1] = { section = _("Advanced"), id = "advanced", toggle = true, open = adv_open }
    if adv_open then
        if known then
            field_row("base_url", _("API URL"))
            api_type_row()
        end
        for _i, key in ipairs(ADVANCED) do
            if key == "function_calling" and not Providers.supports_tools(draft) then
                rows[#rows + 1] = { field = key, title = _(by_key[key].title),
                    value = _("Not supported"), disabled = true }
            else
                field_row(key)
            end
        end
    end
    return rows
end

-- What the user can do about a failed test: the button that fixes it.
local function fix_for(kind)
    if kind == "key" then
        return _("Edit key"), function(app) app:edit_connection_field("api_key") end
    elseif kind == "notfound" then
        return _("Change model"), function(app) app:search_connection_model() end
    elseif kind == "unreachable" or kind == "connect" or kind == "resolve" then
        return _("Check address"), function(app) app:edit_connection_field("base_url") end
    end
end

-- Returns the band height (0 when nothing was tested yet).
function Editor.banner(view, bb, x, y, w, draft)
    local app = view.app
    local Connections = require("ktui/screens/connections")
    local running = draft.id ~= nil and app.state.testing_conn_id == draft.id
    local res = draft.id ~= nil and app.state.conn_tests and app.state.conn_tests[draft.id] or nil
    if not running and not res then return 0 end
    local pad = Kit.pad()
    local bh = Kit.row_h() - Kit.u(8)
    local band = bh + Kit.u(16)
    local text, action_label, action
    if running then
        text = "◌  " .. _("Testing…") .. " " .. string.format(_("up to %d s"), require("kt/providers/client").TEST_SECONDS)
        action_label, action = _("Cancel"), function() Connections.cancel_test(view) end
    elseif res.ok then
        text = "✓  " .. _("Working")
    else
        text = "✕  " .. Connections.status_text(app, draft)
        local label, fn = fix_for(res.kind)
        if label then action_label, action = label, function() fn(app) end end
    end
    P.rect(bb, x, y, w, band, Theme.panel)
    P.rect(bb, x, y + band - 1, w, 1, Theme.ink)
    local bw = action_label and Kit.button_w(action_label) or 0
    local tw = w - pad * 2 - (bw > 0 and bw + Kit.u(10) or 0)
    P.vcenter_text(bb, Widgets.fit_text(text, tw, "control_bold", { bold = true }), x + pad, y, tw, band,
        "control_bold", { color = Theme.ink, bold = true })
    if action_label then
        Kit.button(view, bb, { x = x + w - pad - bw, y = y + Kit.u(8), w = bw, h = bh, label = action_label,
            kind = "secondary", id = "conn_editor:banner_action", on_tap = action })
    end
    return band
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
            { label = _("Test"), icon = "bolt",
                enabled = draft.base_url and draft.base_url ~= "" and not (draft.id ~= nil and app.state.testing_conn_id == draft.id),
                on_tap = function() Connections.test(view, draft) end },
            { label = _("Save"), icon = "save", kind = "primary", on_tap = function() app:save_connection_edit() end },
        },
    })
    local top = y + bar_h
    -- The test lives in a fixed band under the header: start, progress, end.
    top = top + Editor.banner(view, bb, x, top, w, draft)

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
                value = missing and _("(required)") or row.value, chevron = not row.disabled, enabled = not row.disabled,
                on_tap = not row.disabled and tap or nil, id = "conn_editor:" .. tostring(row.id or row.field),
            })
        end)
end

return Editor
