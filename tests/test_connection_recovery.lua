-- The new-chat decision, status text and privacy boundary need no network.
-- Run from the repository root with LuaJIT.
for _, name in ipairs({"device","ui/uimanager","ui/event","ui/geometry","ui/widget/infomessage",
    "ktui/app_view","kt/files/storage","kt/files/chat_repo","kt/platform/events","kt/platform/extensions",
    "kt/domain/chat_session","kt/platform/ext_sessions","kt/domain/generation","kt/modes/registry",
    "kt/core/constants","kt/core/util","kt/app/groups","ktui/notify","ktui/chat_theme","ktui/sheets","ktui/modals",
    "socket","socket.http","socketutil","ssl.https","ltn12","json","ktui/primitives","ktui/theme","ktui/kit",
    "ktui/icons","ktui/scroll","ktui/widgets"}) do package.loaded[name] = {} end
package.loaded["kt/core/i18n"] = { t = function(s) return s end }
package.loaded["kt/core/util"].trim = function(s) return s:match("^%s*(.-)%s*$") end
local App = require("kt/app/app")
local Client = require("kt/providers/client")
local Connections = require("ktui/screens/connections")
local rows, sheet, started, edited, notice
package.loaded["kt/files/storage"].list_connections = function() return rows end
package.loaded["ktui/sheets"].show = function(_, s) sheet = s end
package.loaded["ktui/notify"].toast = function(t) notice = t end
local app = setmetatable({}, {__index = App})
app.edit_connection = function(_, conn) edited = conn or "new" end
app._finalize_new_chat = function(_, path, name, conn)
    assert(path == "fixture" and name == "Fixture"); started = conn
end
local function start(list)
    sheet, started, edited, notice, rows = nil, nil, nil, nil, list
    app:start_new_chat("fixture", "Fixture")
end
start({}); assert(sheet and #sheet.actions == 1 and not edited and not started)
sheet.actions[1].on_tap(); assert(edited == "new" and not started)
local a = {id="first", name="First", base_url="http://localhost"}
local b = {id="second", name="Second", base_url="http://localhost:12345/v1"}
start({a}); assert(started == a and not sheet and not edited)
start({a,b}); assert(sheet and #sheet.actions == 2 and not started)
sheet.actions[2].on_tap(); assert(started == b)
a.provider="not.installed"; start({a}); assert(not started and notice)
a.provider=nil; a.enabled=false; start({a}); assert(not started and notice)
a.enabled=true; a.model_id=" "; start({a}); assert(not started and edited == a)
a.model_id=nil; a.model="legacy"; start({a}); assert(started == a and not edited)
a.base_url=""; start({a}); assert(not started and edited == a)
a.base_url="https://api.openai.com/v1"; start({a}); assert(not started and edited == a)

for code, kind in pairs({[401]="key",[403]="forbidden",[404]="notfound",[429]="quota",[503]="provider"}) do
    assert(Connections.reason_kind("untrusted body", code) == kind)
    local text = Client.describe_error(nil, nil, code, "HTTP " .. code)
    assert(text == "HTTP " .. code)
end
local _, msg = Client.handle_http_response("", 0)
assert(not Client.last_http.status and Connections.reason_kind(msg) == "unreachable")
assert(not Client.describe_error(nil,nil,0,msg):find("HTTP"))
assert(Connections.reason_kind("Request timed out") == "timeout")
assert(Connections.reason_kind("Could not resolve host") == "resolve")
assert(Connections.reason_kind("Could not connect to server") == "connect")
assert(Connections.reason_kind("Invalid response") == "invalid")
local conn = {name="Local", base_url="https://fixture:secret@[::1]:80/private?key=test_key",api_key="abc"}
for _,code in ipairs({200,400,401,503}) do
    local _, why = Client.handle_http_response("PRIVATE CONTENT", code)
    assert(why and not why:find("PRIVATE") and not Client.last_http.body
        and Client.last_http.body_bytes == #"PRIVATE CONTENT")
end
local debug = Client.debug_entry{connection=conn, status=403, body_bytes=99, backend='test'}
package.loaded["kt/core/util"].decode_json = function()
    return {error={code="context_length_exceeded", message="PRIVATE CONTENT"}}
end
local _, why = Client.handle_http_response("stub", 400)
assert(why:find("context_length_exceeded",1,true) and not why:find("PRIVATE"))
local _, forbidden = Client.handle_http_response("stub",403)
assert(not forbidden:find("check the API key",1,true))
for _, case in ipairs({
    {"gemini", {promptFeedback={blockReason="SAFETY"}}, "blocked"},
    {"claude", {stop_reason="refusal"}, "refusal"},
}) do
    local adapter
    require("extensions/" .. case[1] .. "/init")({
        t=function(s) return s end, providers={register=function(spec) adapter=spec end},
    })
    package.loaded["kt/core/util"].decode_json = function() return case[2] end
    package.loaded["kt/core/util"].clean_json = function(value) return value end
    local _, msg = Client.handle_http_response("stub", 200, nil, adapter)
    assert(Connections.reason_kind(msg, 200) == case[3], msg)
    assert(not Client.describe_error(nil,nil,200,msg):find("HTTP 200"))
end
local detail = Client.describe_error(conn,nil,403,"key rejected")
for _,text in ipairs({debug,detail}) do
    assert(text:find("[::1]:80",1,true))
    for _,value in ipairs({"secret","private","test_key","abc","PRIVATE CONTENT","fixture"}) do
        assert(not text:find(value,1,true), "diagnostic leaked: " .. value)
    end
end
print("Connection recovery: navigation, provider availability, transport errors and redaction passed")
