-- Run from the project root with LuaJIT. No KOReader or network required:
-- the actual Client is exercised with controlled decoded values and curl
-- output, with the second SSE chunk arriving on a different UI poll.
local fixtures = {}
package.loaded.socket = { gettime = function() return 0 end }
package.loaded["socket.http"] = {}
package.loaded.ltn12 = {}
package.loaded["ssl.https"] = {}
package.loaded.socketutil = {}
package.loaded.json = { encode = function() return "{}" end }
package.loaded["kt/core/util"] = {
    decode_json = function(raw)
        if fixtures[raw] == nil then error("invalid fixture") end
        return fixtures[raw]
    end,
    clean_json = function(data) return data end,
}

local timer
package.loaded["ui/uimanager"] = {
    scheduleIn = function(_, _, fn) timer = fn end,
    unschedule = function(_, fn) if timer == fn then timer = nil end end,
}
local Client = require("kt/providers/client")
local Providers = require("kt/providers/registry")
local count = 0
local function check(value, label)
    assert(value, label)
    count = count + 1
end
local function failed(body, status, expected, provider)
    local callbacks = 0
    local content, err = Client.handle_http_response(body, status, function(reply, why)
        check(reply == nil and type(why) == "string", "error callback contract")
        callbacks = callbacks + 1
    end, provider)
    check(content == nil and err:find(expected, 1, true) and callbacks == 1, "contained HTTP failure")
end

fixtures.scalar = true
fixtures.nested = { choices = true }
fixtures.good = { choices = { { message = { content = "OK" }, finish_reason = "stop" } } }
failed("scalar", 200, "Invalid API response format")
failed("scalar", 400, "HTTP 400")
failed("nested", 200, "parse_response")
failed("good", 200, "parse_response", { parse_response = function() error("broken adapter") end })
failed("good", 200, "parse_response", { parse_response = function() return false end })
failed("good", 200, "choices", { parse_response = function() return { content = "OK", choices = { true } } end })
check(Client.handle_http_response("good", 200, nil) == "OK", "valid result unchanged")

local connection = { provider = "fixture", base_url = "http://localhost", model_id = "fixture" }
local client = Client:new()
Providers.register("fixture", {
    supports_tools = false,
    chat_url = function() return "http://localhost" end,
    payload = function() error("broken payload") end,
    headers = function() return {} end,
}, "fixture")
check(not Providers.supports_tools(connection), "explicit tool capability")
check(Providers.supports_tools({}), "OpenAI capability")
local _, err = client:chat_completion({}, connection, {})
check(err and err:find("payload", 1, true), "request callback contained before IO")
check(client:start_stream({}, connection, {}, nil, nil, function(msg)
    check(msg:find("payload", 1, true), "stream request error")
end) == nil, "no stream starts on request error")
Providers.remove_owner("fixture")
check(not Providers.supports_tools(connection), "unavailable provider")
Providers.register("fixture", {}, "fixture")
check(Providers.supports_tools(connection), "legacy capability preserved")
Providers.remove_owner("fixture")

-- Simulate independent writes from curl and real Client poll/cleanup behavior.
local real_popen, real_execute = io.popen, os.execute
local output, status, starts
starts = 0
io.popen = function(cmd)
    starts = starts + 1
    output = assert(cmd:match("-o '([^']+)'"))
    status = assert(cmd:match("> '([^']+)'"))
    return { read = function() return "12345" end, close = function() end }
end
os.execute = function() return 0 end -- process still alive until status recorded
local function write(path, data)
    local f = assert(io.open(path, "a"))
    f:write(data); f:close()
end
local function tick()
    local fn = assert(timer)
    timer = nil
    fn()
end
fixtures.finish = { choices = { { delta = { content = "OK" }, finish_reason = "stop" } } }
fixtures.usage = { choices = {}, usage = { completion_tokens = 7 } }
local function stream()
    local result = { done = 0, errors = 0 }
    local id = client:start_stream({}, {}, {}, nil, nil, nil)
    check(id == nil, "missing URL guarded")
    id = client:start_stream({}, { base_url = "http://localhost" }, {}, nil, function(text, _, usage, finish, _, _, choices)
        result.choices = choices
        result.done = result.done + 1
        result.text, result.usage, result.finish = text, usage, finish
    end, function(message) result.errors = result.errors + 1; result.error = message end)
    check(id ~= nil, "stream starts")
    return result
end
local function finish_and_check(done_marker)
    local result = stream()
    write(output, "data: finish\r\n\r\n")
    tick()
    check(result.done == 0 and result.errors == 0, "finish does not prematurely settle")
    write(output, "data: usage\r\n\r\n")
    tick()
    if done_marker then write(output, "data: [DONE]\n\n")
    else write(status, "200") end
    tick()
    check(result.done == 1 and result.errors == 0 and result.text == "OK"
        and result.usage.completion_tokens == 7 and result.finish == "stop", "late usage and finish preserved")
    check(timer == nil and io.open(output) == nil and io.open(status) == nil, "stream files cleaned")
end
finish_and_check(true)
finish_and_check(false)
local result = stream()
write(output, "data: nested\n\n")
tick()
check(result.done == 0 and result.errors == 1 and result.error:find("parse_event", 1, true),
    "malformed event settles safely")
check(timer == nil and io.open(output) == nil and io.open(status) == nil, "malformed event files cleaned")
-- Independent choices may share an event arriving after a delayed UI poll.
fixtures["multi\npart"] = { choices = {
    { index = 1, delta = { content = "alternative" } },
    { index = 0, delta = { content = "primary" }, finish_reason = "stop" },
} }
result = stream()
write(output, "data: multi\r\ndata: part\r\n\r\ndata: [DONE]\n\n")
package.loaded.socket.gettime = function() return 1000 end
tick()
check(result.done == 1 and result.text == "primary" and #result.choices == 2
    and result.choices[2] == "alternative", "multi-line SSE, distinct swipes and delayed wake")

check(Client.requires_api_key("https://api.openai.com/v1"), "known public service preflight")
check(not Client.requires_api_key("http://[::1]:8080/v1")
    and not Client.requires_api_key("http://llama.local/v1"), "custom keyless endpoints")

-- The default non-streaming transport honors retries; aborting in backoff
-- must not spawn a process or re-enter a settled callback.
local function background()
    local r = { count = 0 }
    local _, why, abort = client:chat_completion({}, {base_url="http://localhost"}, {}, function(text, err)
        r.count, r.text, r.err = r.count + 1, text, err
    end, "curl_bg")
    check(why == "background" and type(abort) == "function", "background request started")
    return r, abort
end
local r, abort = background()
write(status, "503"); tick()
local waiting, attempts = timer, starts
abort(); waiting()
check(not timer and starts == attempts and r.count == 0, "cancelled backoff never sends")
r = background()
write(status, "429"); tick(); tick()
write(output, "good"); write(status, "200"); tick()
check(r.count == 1 and r.text == "OK" and not r.err, "background retry settles once")
client:set_retries(0)
r = background()
write(status, "503"); tick()
check(r.count == 1 and not r.text and not timer, "retry off means one response")
io.popen, os.execute = real_popen, real_execute
print("Provider boundary:", count, "checks passed")
