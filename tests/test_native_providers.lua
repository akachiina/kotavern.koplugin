-- Deterministic request/response fixtures and the actual Client SSE polling.
-- Run from the project root with LuaJIT (no network or KOReader required).
local fixtures = {}
package.loaded.socket = { gettime = function() return 0 end }
package.loaded["socket.http"] = {}
package.loaded.ltn12 = {}
package.loaded["ssl.https"] = {}
package.loaded.socketutil = {}
package.loaded.json = {
    encode = function(value)
        if value.city == "Tokyo" then return '{"city":"Tokyo"}' end
        return "{}"
    end,
    decode = function(value)
        if value == '{"city":"Tokyo"}' then return { city = "Tokyo" } end
        if value == "{}" then return {} end
        error("invalid fixture JSON")
    end,
}
package.loaded["kt/core/util"] = {
    decode_json = function(raw) return assert(fixtures[raw], "unknown fixture") end,
    clean_json = function(data) return data end,
}

local timer
package.loaded["ui/uimanager"] = {
    scheduleIn = function(_, _, fn) timer = fn; return fn end,
    unschedule = function(_, fn) if timer == fn then timer = nil end end,
}
local Client = require("kt/providers/client")
local Providers = require("kt/providers/registry")
local count = 0
local function check(condition, message)
    assert(condition, message)
    count = count + 1
end
local function adapter(name)
    local out
    require("extensions/" .. name .. "/init") {
        t = function(s) return s end,
        providers = { register = function(spec) out = spec end },
    }
    Providers.register(name, out, "fixture")
    return out
end
local Claude, Gemini = adapter("claude"), adapter("gemini")
local image_a = { mime = "image/png", data = "AAA=" }
local image_b = { mime = "image/jpeg", data = "BBB=" }
local messages = {
    { role = "system", content = "system prompt" },
    { role = "user", content = "", images = { image_a } },
    { role = "user", content = "before", images = { image_b } },
    { role = "user", content = "after" },
    { role = "assistant", content = "assistant reply" },
}
local function connection(provider, model)
    return { provider = provider, base_url = "http://localhost", model_id = model,
        max_tokens = 4096, temperature = 0.7, top_p = 0.8, top_k = 20 }
end

for _, streaming in ipairs { false, true } do
    local c = Claude.payload(messages, connection("claude", "claude-opus-5"), { reasoning_effort = "minimal" }, streaming)
    check(c.stream == streaming and c.system == "system prompt", "Claude request and system prompt")
    check(c.temperature == nil and c.top_p == nil and c.top_k == nil, "Claude rejects legacy sampling")
    check(c.thinking.type == "adaptive" and c.output_config.effort == "low", "Claude adaptive effort")
    local blocks = c.messages[1].content
    check(#blocks == 4 and blocks[1].source.data == "AAA=" and blocks[2].text == "before"
        and blocks[3].source.media_type == "image/jpeg" and blocks[4].text == "after", "Claude attachment order")
    check(c.messages[2].content == "assistant reply" and c.messages[3].content == "[Continue]", "Claude plain turns")
end
local image_only = { { role = "user", images = { image_a } } }
check(Claude.payload(image_only, connection("claude", "claude-opus-5")).messages[1].content[1].type == "image",
    "Claude image-only is a valid turn")
check(Gemini.payload(image_only, connection("gemini", "gemini-4-carbon")).contents[1].parts[1].inlineData.data == "AAA=",
    "Gemini image-only is a valid turn")

local g = Gemini.payload(messages, connection("gemini", "models/gemini-4-carbon"), { reasoning_effort = "minimal" })
local parts = g.contents[1].parts
check(g.systemInstruction.parts[1].text == "system prompt", "Gemini system")
check(#parts == 4 and parts[1].inlineData.data == "AAA=" and parts[2].text == "before"
    and parts[3].inlineData.mimeType == "image/jpeg" and parts[4].text == "after", "Gemini attachment order")
check(g.generationConfig.thinkingConfig.thinkingLevel == "LOW", "Gemini Carbon low")
for _, model in ipairs { "gemini-4-carbon", "gemini-helium", "gemini-3.8-flash", "gemini-3.5-flash-lite" } do
    local config = Gemini.payload(messages, connection("gemini", model)).generationConfig
    check(config.temperature == nil and config.topP == nil and config.topK == nil, model .. " sampling omitted")
    check(config.thinkingConfig.includeThoughts and config.thinkingConfig.thinkingLevel == nil, model .. " default effort")
end
local flash = Gemini.payload(messages, connection("gemini", "gemini-2.5-flash"), { reasoning_effort = "medium" }).generationConfig
check(flash.temperature == 0.7 and flash.topP == 0.8 and flash.topK == 20, "older model supports sampling")
check(flash.thinkingConfig.thinkingBudget == 1024, "2.5 budget")
local helium = Gemini.payload(messages, connection("gemini", "gemini-helium"), { reasoning_effort = "max" }).generationConfig
check(helium.thinkingConfig.thinkingLevel == "XHIGH", "Helium max")
local pro = Gemini.payload(messages, connection("gemini", "gemini-3-pro"), { reasoning_effort = "medium" }).generationConfig
check(pro.thinkingConfig.thinkingLevel == "LOW", "Gemini 3 Pro has no medium")
local old = Gemini.payload(messages, connection("gemini", "gemini-2.0-flash")).generationConfig
check(old.thinkingConfig == nil, "nonthinking model")
check(Providers.supports_tools(connection("claude", "claude-opus-5"))
    and Providers.supports_tools(connection("gemini", "gemini-4-carbon")), "native tool support is advertised")

fixtures.claude_response = {
    content = { { type = "thinking", thinking = "reason" }, { type = "text", text = "OK" } },
    stop_reason = "end_turn", usage = { input_tokens = 10, cache_creation_input_tokens = 20,
        cache_read_input_tokens = 30, output_tokens = 7 },
}
fixtures.gemini_response = {
    candidates = { { content = { parts = { { thought = true, text = "reason" }, { text = "OK" } } },
        finishReason = "STOP" } },
    usageMetadata = { promptTokenCount = 60, candidatesTokenCount = 7, thoughtsTokenCount = 3,
        cachedContentTokenCount = 30, totalTokenCount = 70 },
}
for _, provider in ipairs { "claude", "gemini" } do
    local spec = Providers.get(provider)
    local text, err, reasoning, usage, finish = Client.handle_http_response(provider .. "_response", 200, nil, spec)
    check(text == "OK" and err == nil and reasoning == "reason" and finish == "stop", provider .. " response")
    check(usage.prompt_tokens == 60 and usage.completion_tokens == 7, provider .. " prompt and completion usage")
    if provider == "claude" then
        check(usage.input_tokens == 10 and usage.cache_read_input_tokens == 30, "Claude cache usage")
    else
        check(usage.reasoning_tokens == 3 and usage.cached_tokens == 30 and usage.total_tokens == 70, "Gemini usage breakdown")
    end
end

-- Each event is dispatched on a separate poll; metadata may arrive before
-- content, after finish, or in cumulative updates rather than one final object.
fixtures.c_start = { type = "message_start", message = { usage = { input_tokens = 10,
    cache_creation_input_tokens = 20, cache_read_input_tokens = 30, output_tokens = 1 } } }
fixtures.c_thought = { type = "content_block_delta", delta = { type = "thinking_delta", thinking = "reason" } }
fixtures.c_text_start = { type = "content_block_start", content_block = { type = "text", text = "O" } }
fixtures.c_text = { type = "content_block_delta", delta = { type = "text_delta", text = "K" } }
fixtures.c_delta = { type = "message_delta", delta = {}, usage = { output_tokens = 4 } }
fixtures.c_finish = { type = "message_delta", delta = { stop_reason = "end_turn" }, usage = { output_tokens = 7 } }
fixtures.g_start = { usageMetadata = { promptTokenCount = 60, cachedContentTokenCount = 30 } }
fixtures.g_thought = { candidates = { { content = { parts = { { thought = true, text = "reason" } } } } } }
fixtures.g_text = { candidates = { { content = { parts = { { text = "OK" } } }, finishReason = "STOP" } } }
fixtures.g_usage = { usageMetadata = { candidatesTokenCount = 7, thoughtsTokenCount = 3, totalTokenCount = 70 } }

local real_popen, real_execute = io.popen, os.execute
local output, status
io.popen = function(cmd)
    output = assert(cmd:match("-o '([^']+)'"))
    status = assert(cmd:match("> '([^']+)'"))
    return { read = function() return "12345" end, close = function() end }
end
os.execute = function() return 0 end
local function write(path, data)
    local f = assert(io.open(path, "a"))
    f:write(data); f:close()
end
local function tick()
    local fn = assert(timer)
    timer = nil
    fn()
end
for _, item in ipairs {
    { "claude", "claude-opus-5", { "c_start", "c_thought", "c_text_start", "c_text", "c_delta", "c_finish" } },
    { "gemini", "gemini-4-carbon", { "g_start", "g_thought", "g_text", "g_usage" } },
} do
    local result
    local id = Client:new():start_stream(messages, connection(item[1], item[2]), {}, nil, function(...)
        check(result == nil, "settled exactly once")
        result = { ... }
    end, function(err) error(err) end)
    check(id ~= nil, item[1] .. " stream started")
    for _, event in ipairs(item[3]) do
        write(output, "data: " .. event .. "\n\n")
        tick()
        check(result == nil, "wait for transport end")
    end
    write(status, "200")
    tick()
    check(result[1] == "OK" and result[2] == "reason" and result[4] == "stop", item[1] .. " stream text")
    check(result[3].prompt_tokens == 60 and result[3].completion_tokens == 7, item[1] .. " merged cumulative usage")
    if item[1] == "gemini" then check(result[3].reasoning_tokens == 3, "Gemini late reasoning usage") end
    check(timer == nil and io.open(output) == nil and io.open(status) == nil, item[1] .. " stream cleanup")
end
local tools = { { name = "weather", description = "Get weather", parameters = {
    type = "object", properties = { city = { type = "string" } }, required = { "city" },
} } }
local c_conn = connection("claude", "claude-opus-5")
local g_conn = connection("gemini", "gemini-4-carbon")
local base = { { role = "user", content = "Weather in Tokyo?" } }
local c_request = Claude.payload(base, c_conn, {}, false, tools)
check(c_request.tools[1].input_schema.properties.city.type == "string", "Claude native tool declaration")
local g_request = Gemini.payload(base, g_conn, {}, false, tools)
check(g_request.tools[1].functionDeclarations[1].parametersJsonSchema.properties.city.type == "string",
    "Gemini native tool declaration")

fixtures.c_tool = {
    stop_reason = "tool_use", content = {
        { type = "thinking", thinking = "reason", signature = "C-SIGN" },
        { type = "redacted_thinking", data = "OPAQUE" },
        { type = "text", text = "One moment." },
        { type = "tool_use", id = "c1", name = "weather", input = { city = "Tokyo" } },
        { type = "tool_use", id = "c2", name = "weather", input = {} },
    },
}
fixtures.g_tool = {
    candidates = { { finishReason = "STOP", content = { parts = {
        { thought = true, text = "reason", thoughtSignature = "G-THOUGHT" },
        { text = "One moment." },
        { functionCall = { id = "g1", name = "weather", args = { city = "Tokyo" } }, thoughtSignature = "G-SIGN" },
        { functionCall = { name = "weather", args = {} } },
    } } } },
}
local function assert_tool_round(provider, calls, native)
    check(#calls == 2 and calls[1].arguments == '{"city":"Tokyo"}' and calls[2].arguments == "{}",
        "native parallel calls")
    check(type(native) == "table", "opaque assistant turn retained")
    local exchange = { base[1], { role = "assistant", content = "One moment.", tool_calls = calls,
        native_turn = native, native_tools = tools } }
    for _, call in ipairs(calls) do
        exchange[#exchange + 1] = { role = "tool", name = call.name, tool_call_id = call.id,
            native_call_id = call.native_id, content = "Sunny" }
    end
    if provider == "claude" then
        local request = Claude.payload(exchange, c_conn, {}, true, tools)
        check(request.messages[2].content[1].signature == "C-SIGN"
            and request.messages[2].content[2].data == "OPAQUE", "Claude signed reasoning preserved")
        check(request.messages[2].content[4].input.city == "Tokyo", "Claude native input replayed")
        local res = request.messages[3].content
        check(res[1].tool_use_id == "c1" and res[2].tool_use_id == "c2" and res[1].content == "Sunny",
            "Claude tool results in one user turn")
        check(Claude.payload(exchange, c_conn, {}, true).tool_choice.type == "none", "Claude round limit")
    else
        local request = Gemini.payload(exchange, g_conn, {}, true, tools)
        local parts = request.contents[2].parts
        check(parts[1].thoughtSignature == "G-THOUGHT" and parts[3].thoughtSignature == "G-SIGN",
            "Gemini preserves signature on exact part")
        check(parts[3].functionCall.args.city == "Tokyo", "Gemini native input replayed")
        local res = request.contents[3].parts
        check(res[1].functionResponse.name == "weather" and res[1].functionResponse.id == "g1"
            and res[2].functionResponse.id == nil and res[1].functionResponse.response.result == "Sunny",
            "Gemini result IDs only when provided")
        check(Gemini.payload(exchange, g_conn, {}, true).toolConfig.functionCallingConfig.mode == "NONE",
            "Gemini round limit")
    end
end
for _, item in ipairs { { "claude", "c_tool" }, { "gemini", "g_tool" } } do
    Client.handle_http_response(item[2], 200, function(content, err, _, _, _, _, calls, native)
        check(content == "One moment." and err == nil, "native unary reply")
        assert_tool_round(item[1], calls, native)
    end, Providers.get(item[1]))
end

-- Real transport accumulation, including fragmented signed Claude blocks.
local function block_start(index, block)
    return { type = "content_block_start", index = index, content_block = block }
end
local function block_delta(index, delta)
    return { type = "content_block_delta", index = index, delta = delta }
end
local function block_stop(index)
    return { type = "content_block_stop", index = index }
end
fixtures.cs1 = block_start(0, { type = "thinking", thinking = "", signature = "" })
fixtures.cs2 = block_delta(0, { type = "thinking_delta", thinking = "reason" })
fixtures.cs3 = block_delta(0, { type = "signature_delta", signature = "C-SIGN" })
fixtures.cs4 = block_stop(0)
fixtures.cs5 = block_start(1, { type = "redacted_thinking", data = "OPAQUE" })
fixtures.cs6 = block_stop(1)
fixtures.cs7 = block_start(2, { type = "text", text = "" })
fixtures.cs8 = block_delta(2, { type = "text_delta", text = "One moment." })
fixtures.cs9 = block_stop(2)
fixtures.cs10 = block_start(3, { type = "tool_use", id = "c1", name = "weather", input = {} })
fixtures.cs11 = block_delta(3, { type = "input_json_delta", partial_json = '{"city":' })
fixtures.cs12 = block_delta(3, { type = "input_json_delta", partial_json = '"Tokyo"}' })
fixtures.cs13 = block_stop(3)
fixtures.cs14 = block_start(4, { type = "tool_use", id = "c2", name = "weather", input = {} })
fixtures.cs15 = block_stop(4)
fixtures.cs16 = { type = "message_delta", delta = { stop_reason = "tool_use" } }
for i, part in ipairs(fixtures.g_tool.candidates[1].content.parts) do
    fixtures["gs" .. i] = { candidates = { { content = { parts = { part } }, finishReason = i == 4 and "STOP" or nil } } }
end
for _, item in ipairs { { "claude", c_conn, "cs", 16 }, { "gemini", g_conn, "gs", 4 } } do
    local done
    local id = Client:new():start_stream(base, item[2], {}, nil, function(content, _, _, _, calls, native)
        check(content == "One moment.", "native streamed reply")
        assert_tool_round(item[1], calls, native)
        done = true
    end, function(err) error(err) end, tools)
    check(id ~= nil, "native tool stream started")
    for i = 1, item[4] do
        write(output, "data: " .. item[3] .. i .. "\n\n")
        tick()
    end
    check(not done, "wait for EOF before running tools")
    write(status, "200")
    tick()
    check(done and not timer, "native tool stream settled")
end
io.popen, os.execute = real_popen, real_execute
-- The real Generation controller receives the adapter turn and keeps it
-- solely in the request exchange; the committed message contains only text.
package.loaded["kt/files/chat_repo"] = {}
package.loaded["kt/domain/models"] = {}
local Generation = require("kt/domain/generation")
for _, item in ipairs { { "claude", c_conn, "c_tool" }, { "gemini", g_conn, "g_tool" } } do
    local provider, conn, fixture = item[1], item[2], item[3]
    local client, session, stored = {}, {}, {}
    local requests, runs = 0, 0
    function session:add(msg) stored[#stored + 1] = msg; return msg end
    function client:chat_completion(messages, c, preset, callback, _, offered)
        requests = requests + 1
        if requests == 1 then
            check(offered == tools, "tools offered through host")
            Client.handle_http_response(fixture, 200, callback, Providers.get(provider))
        else
            check(#messages == 4 and messages[2].native_turn and messages[3].role == "tool",
                "native exchange passed through Generation")
            local request = Providers.get(provider).payload(messages, c, preset, false, offered)
            check((request.messages or request.contents)[3].role == "user", "native results serialized")
            callback("Final reply.", nil, nil, nil, nil, "stop")
        end
        return nil, nil, function() end
    end
    local gen = Generation.new()
    gen:start({ kind = "reply", session = session, client = client, connection = conn,
        messages = base, preset = {}, speaker = "Test",
        tools = { list = tools, run = function(call)
            runs = runs + 1
            check(call.name == "weather" and type(call.arguments) == "string", "tool executed by host")
            return "Sunny"
        end }, on_finish = function(_, result)
            check(result.status == "done", "generation completed")
        end })
    check(not gen:busy() and runs == 2 and requests == 2, "one tool round")
    check(#stored == 1 and stored[1].content == "One moment.\n\nFinal reply."
        and stored[1].native_turn == nil and stored[1].tool_calls == nil, "native metadata not persisted")
end
-- Adapter protocol and endpoint location are independent, as is authentication.
for _,url in ipairs({"HTTP://LOCALHOST:8080/v1","https://localhost./v1","http://127.15.0.2:6000",
    "http://[::1]:5001/v1","http://[0:0:0:0:0:0:0:1]/v1"}) do
    check(Client.is_loopback(url) and not Client.requires_api_key(url), "local address: "..url)
end
for _,url in ipairs({"http://127.999.0.1","https://localhost.example/v1","https://example.org/127.0.0.1",
    "http://192.168.4.1/v1","http://[::2]:5001/v1","https://localhost@remote.example/v1"}) do
    check(not Client.is_loopback(url), "not the same device: "..url)
end
check(Client.requires_api_key("https://api.anthropic.com/v1")
    and Client.requires_api_key("https://generativelanguage.googleapis.com/v1beta"), "known remote services require a key")
print("Native providers:", count, "checks passed")
