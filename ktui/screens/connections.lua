-- API connections: one row per connection with its last test result, so the
-- list answers "does this one work?" without opening anything.

local P = require("ktui/primitives")
local Theme = require("ktui/theme")
local Kit = require("ktui/kit")
local Icons = require("ktui/icons")
local Scroll = require("ktui/scroll")
local Widgets = require("ktui/widgets")
local Sheets = require("ktui/sheets")
local Util = require("kt/core/util")
local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local _ = require("kt/core/i18n").t

local Connections = {}

local u = Kit.u

-- The list needs only the class of failure. The detail can include a safe
-- transport explanation and the HTTP status, not the provider's raw text.
function Connections.reason_kind(err, status)
    local text = tostring(err or "")
    if text == "The provider declined this request." then return "refusal" end
    if text == "The provider blocked this request." then return "blocked" end
    local code = status or tonumber(text:match("HTTP (%d+)"))
    if code == 401 then return "key" end
    if code == 403 then return "forbidden" end
    if code == 404 then return "notfound" end
    if code == 429 then return "quota" end
    if code and code >= 500 then return "provider" end
    if code and code >= 400 then return "failed" end
    local lower = text:lower()
    if lower:find("api type that is not available", 1, true) then return "unavailable" end
    if lower:find("timed out", 1, true) or lower:find("timeout", 1, true) then return "timeout" end
    if lower:find("resolve", 1, true) then return "resolve" end
    if lower:find("connect", 1, true) then return "connect" end
    if lower:find("invalid response", 1, true) or lower:find("invalid api response", 1, true)
        or lower:find("unexpected response", 1, true) then return "invalid" end
    if lower:find("no response", 1, true) or lower:find("network", 1, true) then
        return "unreachable"
    end
    return "failed"
end

function Connections.reason(err, status, detail)
    local kind = Connections.reason_kind(err, status)
    if kind == "refusal" then return _("The provider declined this request.") end
    if kind == "blocked" then return _("The provider blocked this request.") end
    if kind == "key" then return _("key rejected") end
    if kind == "forbidden" then return _("Access denied.") end
    if kind == "unavailable" then return _("This connection is unavailable.") end
    if kind == "notfound" then return _("endpoint or model not found") end
    if kind == "quota" then return _("rate limit or quota") end
    if kind == "provider" then return _("provider error") end
    if kind == "timeout" then return _("The request timed out.") end
    if kind == "invalid" then return _("The server returned an unreadable response.") end
    if kind == "unreachable" or kind == "resolve" or kind == "connect" then
        if not detail then return _("server unreachable") end
        if kind == "resolve" then return _("Could not resolve the server address.") end
        if kind == "connect" then return _("Could not connect to the server.") end
        return _("No response from the server. Check the address and whether the server is running.")
    end
    return _("request failed")
end

-- Status line of a row: what was tried last, if anything.
local function status_text(app, conn)
    if app.state.testing_conn_id == conn.id then return _("Testing...") end
    local res = app.state.conn_tests and app.state.conn_tests[conn.id]
    if not res then return _("Not tested") end
    if res.ok then return _("Working") end
    return _("Failed") .. ": " .. res.reason
end

local function index_of(conn)
    for i, c in ipairs(require("kt/files/storage").list_connections()) do
        if c.id == conn.id then return i end
    end
end

local function test_connection(view, conn)
    local app = view.app
    local Notify = require("ktui/notify")
    local Diag = require("kt/platform/diag")
    if app.state.testing_conn_id ~= nil then
        Notify.toast(_("A test is already running."), "notice")
        return
    end
    app.state.testing_conn_id = conn.id
    app.state.conn_tests = app.state.conn_tests or {}
    app.state.conn_tests[conn.id] = nil
    view:refresh(true)
    -- The start is announced: the screen otherwise shows nothing for seconds.
    Notify.toast(_("Testing connection…") .. "\n" .. string.format(_("It stops by itself after %d s."),
        require("kt/providers/client").TEST_SECONDS), "notice")
    Diag.note("conn_test:start")
    local started = os.time()
    local _r, _s, abort = require("kt/providers/client"):new():test_connection_bg(conn, function(ok, result)
        if app.state.testing_conn_id ~= conn.id then return end
        app.state.testing_conn_id, app.state.testing_abort = nil, nil
        local seconds = os.time() - started
        Diag.note(string.format("conn_test:%s %ds", ok and "ok" or "fail", seconds))
        if not app._opened or not app.view then return end
        local status = (require("kt/providers/client").last_http or {}).status
        app.state.conn_tests[conn.id] = { ok = ok, reason = (not ok) and Connections.reason(result, status) or nil,
            kind = (not ok) and Connections.reason_kind(result, status) or nil }
        view:refresh(true)
        if ok then
            Notify.toast(_("Connection works.") .. " " .. string.format(_("It answered in %d s."), math.max(1, seconds)), "done")
        else
            -- What happened (provider text, model, backend), what was kept, what to do.
            Notify.problem{
                what = app:report_api_error{
                    prefix = _("Failed: "), connection = conn, model = conn.model_id,
                    backend = "curl_bg(test)", message = Connections.reason(result, status, true),
                },
                kept = _("Your connection was not changed."),
                -- A refusal, quota or service error is not a broken setting.
                next_step = app.state.conn_tests[conn.id].kind == "failed"
                    and _("Check the address, the key and the model, then test again.") or nil,
            }
        end
    end)
    if app.state.testing_conn_id == conn.id then app.state.testing_abort = abort end
end

-- A test runs in the background and can be stopped: the request is killed and
-- the row goes back to "Not tested".
local function cancel_test(view)
    local app = view.app
    local abort = app.state.testing_abort
    app.state.testing_conn_id, app.state.testing_abort = nil, nil
    if type(abort) == "function" then pcall(abort) end
    require("kt/platform/diag").note("conn_test:cancel")
    view:refresh(true)
    require("ktui/notify").toast(_("Test cancelled."), "notice")
end
Connections.cancel_test = cancel_test

local function move(view, conn, delta)
    local Storage = require("kt/files/storage")
    local list = Storage.list_connections()
    local index = index_of(conn)
    local target = index and index + delta
    if not target or target < 1 or target > #list then return end
    table.remove(list, index)
    table.insert(list, target, conn)
    Storage.save_connections(list)
    view:refresh(true)
end

local function deep_copy(value)
    if type(value) ~= "table" then return value end
    local out = {}
    for k, v in pairs(value) do out[k] = deep_copy(v) end
    return out
end

local function actions(view, conn)
    local Storage = require("kt/files/storage")
    local app = view.app
    local index = index_of(conn) or 1
    local count = #Storage.list_connections()
    Sheets.show(app, {
        title = conn.name or _("Connection"),
        actions = {
            { label = _("Edit"), icon = "edit", on_tap = function() app:edit_connection(conn) end },
            conn.id ~= nil and app.state.testing_conn_id == conn.id
                and { label = _("Cancel test"), icon = "ban", on_tap = function() cancel_test(view) end }
                or { label = _("Test"), icon = "bolt", on_tap = function() test_connection(view, conn) end },
            { label = _("Duplicate"), icon = "copy", on_tap = function()
                local i = index_of(conn)
                if not i then return end
                local list = Storage.list_connections()
                local dup = deep_copy(conn)
                dup.id = Util.uuid()
                dup.name = (conn.name or _("Connection")) .. " " .. _("(copy)")
                table.insert(list, i + 1, dup)
                Storage.save_connections(list)
                view:refresh(true)
            end },
            { label = _("Move Up"), icon = "chev-up", enabled = index > 1, on_tap = function() move(view, conn, -1) end },
            { label = _("Move Down"), icon = "chev-down", enabled = index < count, on_tap = function() move(view, conn, 1) end },
            { label = _("Delete"), icon = "trash", danger = true, on_tap = function()
                Sheets.confirm(app, {
                    title = _("Delete connection"),
                    text = _("Delete ") .. (conn.name or "?") .. "?",
                    ok_label = _("Delete"), danger = true,
                    on_ok = function()
                        local keep = {}
                        for _i, c in ipairs(Storage.list_connections()) do
                            if c.id ~= conn.id then keep[#keep + 1] = c end
                        end
                        Storage.save_connections(keep)
                        view:refresh(true)
                    end,
                })
            end },
        },
    })
end

Connections.test = test_connection
Connections.status_text = status_text

function Connections.draw(view, bb, x, y, w, h, scroll)
    P.rect(bb, x, y, w, h, Theme.bg)
    local app = view.app
    local list = require("kt/files/storage").list_connections()
    if #list == 0 then
        Widgets.empty_state(view, bb, {
            x = x, y = y, w = w, h = h, icon = "plug",
            text = _("No API connections yet. Add one to start chatting!"),
        })
        Scroll.set_list_bounds(view, x, y, w, h, h)
        return 0
    end
    local Client = require("kt/providers/client")
    local row_h = Kit.row_h(true)
    return Scroll.scrolled_list(view, bb, list, x, y, w, h, scroll, row_h, 0, function(conn, cy, scrollable)
        local provider = Client.provider_name(conn.base_url)
        local model = (conn.model_id and conn.model_id ~= "") and conn.model_id or _("(no model)")
        local sub = model .. " · " .. status_text(app, conn)
        if provider then sub = provider .. " · " .. sub end
        local testing = app.state.testing_conn_id == conn.id
        Kit.row(view, bb, {
            x = x + Kit.pad(), y = cy, w = w - Kit.pad() * 2 - (scrollable and Theme.scrollbar_w() or 0), h = row_h,
            title = Widgets.sanitize(conn.name or "?"), subtitle = sub,
            id = "conn:" .. tostring(conn.id),
            on_tap = function() actions(view, conn) end,
            trailing = testing and { text = _("Cancel"), on_tap = function() cancel_test(view) end }
                or { text = _("Test"), on_tap = function() test_connection(view, conn) end },
            leading = function(target, lx, ly, size)
                Icons.center(target, "plug", lx, ly, size, size, u(12), { color = Theme.ink })
            end,
        })
    end)
end

return Connections
