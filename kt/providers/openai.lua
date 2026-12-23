-- OpenAI Chat Completions and the many services that speak it.
local json = require("json")

local OpenAI = { name = "OpenAI-compatible", order = 10, supports_tools = true }

local function to_number(value, default)
    local n = tonumber(value)
    return (n ~= nil) and n or default
end

-- Detect reasoning models whose API rejects legacy sampling fields
-- (SillyTavern parity): o1/o3/o4* and gpt-5* use max_completion_tokens
-- instead of max_tokens and reject temperature/top_p/top_k overrides.
local function is_reasoning_model(model)
    local m = tostring(model or ""):lower()
    -- Match anywhere so vendor prefixes work ("openrouter/o3-mini"), and a
    -- bare "o1"/"o3"/"o4" too. "gpt-4o" does NOT match ("o" has no digit).
    if m:match("o[134][%-.:]") or m:match("o[134]$") then return true end
    if m:find("gpt%-5", 1, false) then return true end
    return false
end

local function chat_url(base)
    base = tostring(base or ""):gsub("/+$", "")
    if base:match("/chat/completions$") then
        return base
    end
    return base .. "/chat/completions"
end

local function build_headers(connection)
    local headers = { ["Content-Type"] = "application/json" }
    if connection.api_key and connection.api_key ~= "" then
        headers["Authorization"] = "Bearer " .. connection.api_key
    end
    -- Per-connection custom headers (SillyTavern custom-endpoint parity):
    -- connection.extra_headers is a JSON map string, e.g.
    --   {"HTTP-Referer": "https://mysite", "X-Title": "KOTavern"}
    -- Content-Type/Authorization set above are never overridden.
    local raw = connection.extra_headers
    local map = raw
    if type(raw) == "string" and raw ~= "" then
        local ok_dec, decoded = pcall(require("kt/core/util").decode_json, raw)
        map = (ok_dec and type(decoded) == "table") and decoded or nil
    end
    if type(map) == "table" then
        for k, v in pairs(map) do
            local lk = type(k) == "string" and k:lower() or nil
            if lk and lk ~= "content-type" and lk ~= "authorization"
                and type(v) == "string" and v ~= "" then
                headers[k] = v
            end
        end
    end
    return headers
end

function OpenAI.extended_sampler_caps(base_url)
    local url = tostring(base_url or ""):lower()
    if url:find("openrouter", 1, true) then
        return true, true
    end
    if url:find("//localhost", 1, true) or url:find("127%.0%.0%.1")
        or url:find("0%.0%.0%.0")
        or url:find("192%.168%.") or url:find("//10%.")
        or url:find("//172%.1[6-9]%.") or url:find("//172%.2%d%.") or url:find("//172%.3[01]%.") then
        return true, false
    end
    return false, false
end

-- reasoning_effort / verbosity worth sending: "auto" means "provider default",
-- and an untouched imported value only applies to reasoning models.
local EFFORT_ALIASES = { auto = "", min = "minimal", max = "high" }
local function reasoning_option(value, imported, model)
    if type(value) ~= "string" then return nil end
    if value == imported and not is_reasoning_model(model) then return nil end
    value = EFFORT_ALIASES[value] or value
    return value ~= "" and value or nil
end

-- Pictures become content parts; tool calls and results take the API's shape.
local function wire_messages(messages)
    local out = {}
    for i, message in ipairs(messages) do
        out[i] = message
        if message.tool_calls then
            local calls = {}
            for j, call in ipairs(message.tool_calls) do
                calls[j] = { id = call.id, type = "function",
                    ["function"] = { name = call.name, arguments = call.arguments } }
            end
            out[i] = { role = message.role, content = message.content, tool_calls = calls }
        elseif message.role == "tool" then
            out[i] = { role = "tool", tool_call_id = message.tool_call_id, content = message.content }
        elseif message.images then
            local parts = {}
            for _, turn in ipairs(message.media_turns or { message }) do
                if turn.content and turn.content ~= "" then
                    parts[#parts + 1] = { type = "text", text = turn.content }
                end
                for _, image in ipairs(turn.images or {}) do
                    parts[#parts + 1] = { type = "image_url",
                        image_url = { url = "data:" .. image.mime .. ";base64," .. image.data } }
                end
            end
            out[i] = { role = message.role, content = parts, name = message.name }
        end
    end
    return out
end

function OpenAI.payload(messages, connection, preset, stream, tools)
    preset = preset or {}
    local model = preset.model_id or connection.model_id or connection.model or "gpt-4o-mini"
    local payload = {
        model = model,
        messages = wire_messages(messages),
        stream = not not stream,
    }
    if tools then
        payload.tools = {}
        for i, tool in ipairs(tools) do payload.tools[i] = { type = "function", ["function"] = tool } end
    end

    -- Optional sampling parameters (only sent when set) - shared helper for
    -- both branches below (seed/n apply to reasoning models too).
    local function maybe(key, preset_v, conn_v)
        local v = to_number(preset_v, conn_v)
        if v ~= nil then
            payload[key] = v
        end
    end

    local effort = reasoning_option(preset.reasoning_effort, preset.imported_effort, model)
    local verbosity = reasoning_option(preset.verbosity, preset.imported_verbosity, model)

    -- A chosen effort marks models this list does not know about.
    if effort or is_reasoning_model(model) then
        -- Reasoning models: max_completion_tokens only, no sampling overrides.
        local mt = to_number(preset.max_tokens or connection.max_tokens, 1024)
        if mt then payload.max_completion_tokens = mt end
        payload.reasoning_effort = effort
        payload.verbosity = verbosity
    else
        payload.temperature = to_number(preset.temperature or connection.temperature, 0.8)
        payload.max_tokens = to_number(preset.max_tokens or connection.max_tokens, 1024)
        payload.top_p = to_number(preset.top_p or connection.top_p, 1.0)
        -- Extended samplers are source-gated (SillyTavern parity): top_k/
        -- top_a/min_p/repetition_penalty only go where they are supported.
        local allow_ext, allow_top_a = OpenAI.extended_sampler_caps(connection.base_url)
        local mode = tostring(connection.extended_samplers or "auto"):lower()
        if mode == "on" then
            allow_ext, allow_top_a = true, true
        elseif mode == "off" then
            allow_ext, allow_top_a = false, false
        end
        -- Neutral values are no-ops on every backend, and some strict ones
        -- validate the bare KEY, so imported ST defaults (top_k: 0,
        -- min_p: 0, top_a: 0, repetition_penalty: 1) never go out.
        local function ext(key, preset_v, conn_v, neutral)
            if not allow_ext then return end
            local v = to_number(preset_v, conn_v)
            if v == nil or math.abs(v - neutral) < 1e-9 then return end
            payload[key] = v
        end
        ext("top_k", preset.top_k, connection.top_k, 0)
        ext("min_p", preset.min_p, connection.min_p, 0)
        ext("repetition_penalty", preset.repetition_penalty, connection.repetition_penalty, 1)
        if allow_top_a then
            local ta = to_number(preset.top_a, connection.top_a)
            if ta and ta > 0 then payload.top_a = ta end
        end
        maybe("frequency_penalty", preset.frequency_penalty, connection.frequency_penalty)
        maybe("presence_penalty", preset.presence_penalty, connection.presence_penalty)
        payload.verbosity = verbosity
    end

    -- Shared controls (both model families)
    -- ST's defaults (seed -1, n 1) mean "unset"; some endpoints reject them.
    local seed = to_number(preset.seed, connection.seed)
    if seed and seed >= 0 then payload.seed = seed end
    local n = to_number(preset.n or connection.n, nil)
    if n and n > 1 then payload.n = n end

    -- Stop strings (SillyTavern "Custom Stopping Strings" parity): stored
    -- comma-separated in the editors, sent as an array. Max 32 (ST cap).
    local stop_src = preset.stop or connection.stop
    local stop_arr = {}
    if type(stop_src) == "string" and stop_src ~= "" then
        for raw_part in stop_src:gmatch("[^,]+") do
            local part = raw_part:match("^%s*(.-)%s*$")
            if part ~= "" then table.insert(stop_arr, part) end
        end
    elseif type(stop_src) == "table" then
        for _, s in ipairs(stop_src) do
            if type(s) == "string" and s ~= "" then table.insert(stop_arr, s) end
        end
    end
    if #stop_arr > 0 then
        while #stop_arr > 32 do table.remove(stop_arr) end
        payload.stop = stop_arr
    end

    return payload
end

-- Extract the native reasoning channel from a delta/message object
-- (SillyTavern "Request model reasoning" parity):
--   DeepSeek / OpenAI-compatible: reasoning_content
--   OpenRouter / xAI / others:   reasoning
-- LuaJSON null decodes as a sentinel FUNCTION, so only real strings count.
-- Returns the reasoning text or nil.
function OpenAI.parse_reasoning_delta(obj)
    if type(obj) ~= "table" then
        return nil
    end
    if type(obj.reasoning_content) == "string" and obj.reasoning_content ~= "" then
        return obj.reasoning_content
    end
    if type(obj.reasoning) == "string" and obj.reasoning ~= "" then
        return obj.reasoning
    end
    return nil
end

-- A completion's text: a plain string on most providers, or an ARRAY of
-- content parts on multimodal endpoints (NVIDIA NIM's vision models, OpenAI
-- responses: { type = "text", text = "..." }). A non-streaming request (the
-- memory summary) used to fail with "Unexpected API response format" on those
-- even though the connection streamed normal replies fine.
local function content_text(content)
    if type(content) == "string" then return content end
    if type(content) ~= "table" then return nil end
    local parts = {}
    for part_index, part in ipairs(content) do
        if type(part) == "table" then
            local text = part.text
            if type(text) ~= "string" then text = part.content end
            if type(text) == "string" and text ~= "" then
                parts[#parts + 1] = text
            end
        elseif type(part) == "string" then
            parts[#parts + 1] = part
        end
    end
    if #parts == 0 then return nil end
    return table.concat(parts, "")
end
OpenAI.content_text = content_text

-- `tool_calls` of a message or a stream delta, flattened; nil when absent.
local function tool_calls(from)
    if type(from) ~= "table" or type(from.tool_calls) ~= "table" then return nil end
    local out = {}
    for _i, call in ipairs(from.tool_calls) do
        local fn = type(call) == "table" and type(call["function"]) == "table" and call["function"]
        if fn then
            out[#out + 1] = {
                index = type(call.index) == "number" and call.index or nil,
                id = type(call.id) == "string" and call.id or nil,
                name = type(fn.name) == "string" and fn.name or nil,
                arguments = type(fn.arguments) == "string" and fn.arguments or nil,
            }
        end
    end
    return out[1] and out or nil
end

function OpenAI.chat_url(connection)
    return chat_url(connection.base_url)
end

OpenAI.headers = build_headers

-- A decoded 2xx body. `content` is nil when there is no text to use.
function OpenAI.parse_response(data)
    if data.error then
        return { error = data.error.message or json.encode(data.error) }
    end
    local first = data.choices and data.choices[1]
    local out = {}
    if type(first) == "table" then
        out.content = first.message and content_text(first.message.content)
        -- Legacy completions shape (choices[].text), still served by some
        -- OpenAI-compatible endpoints.
        if not out.content and type(first.text) == "string" then out.content = first.text end
        out.reasoning = OpenAI.parse_reasoning_delta(first.message)
        out.tool_calls = tool_calls(first.message)
        if type(first.finish_reason) == "string" and first.finish_reason ~= "" then
            out.finish = first.finish_reason
        end
    end
    -- Multi-choice (preset `n > 1`): every choice's text, for swipes.
    if type(data.choices) == "table" and #data.choices > 1 then
        out.choices = {}
        for _i, choice in ipairs(data.choices) do
            local text = type(choice) == "table" and choice.message
                and content_text(choice.message.content)
            if type(text) == "string" then table.insert(out.choices, text) end
        end
    end
    if type(data.usage) == "table" then out.usage = data.usage end
    return out
end

-- One decoded stream event.
function OpenAI.parse_event(data)
    -- Mid-stream error (overload), also as flat {"message", "code"}.
    if (type(data.error) == "table" or (type(data.message) == "string"
            and type(data.code) == "number")) and not data.choices then
        return {
            error = (type(data.error) == "table" and data.error.message) or data.message or "API error",
            code = type(data.code) == "number" and data.code or nil,
        }
    end
    local out = {}
    if type(data.usage) == "table" then out.usage = data.usage end
    local choice
    for position, part in ipairs(data.choices or {}) do
        local index = part.index or (position - 1)
        if index == 0 then
            choice = part
        elseif type(index) == "number" and index > 0 then
            local text = type(part.delta) == "table" and content_text(part.delta.content)
            if text and text ~= "" then
                out.alternatives = out.alternatives or {}
                out.alternatives[index] = text
            end
        end
    end
    if choice then
        local delta = choice.delta
        -- delta.content may decode as JSON.null, not nil, and multimodal
        -- endpoints send content parts there too.
        local piece = type(delta) == "table" and content_text(delta.content) or nil
        if type(piece) == "string" and piece ~= "" then out.text = piece end
        out.reasoning = OpenAI.parse_reasoning_delta(delta)
        out.tool_calls = tool_calls(delta)
        if type(choice.finish_reason) == "string" and choice.finish_reason ~= "" then
            out.finish = choice.finish_reason
        end
    end
    return out
end

return OpenAI
