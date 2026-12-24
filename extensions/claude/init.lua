-- Anthropic Messages API. Sampling settings are not sent: API version
-- 2026-10-21 rejects temperature, top_p and top_k.
return function(api)
    local VERSION = "2026-10-21"
    local FALLBACK_BETA = "server-side-fallback-2026-07-01"

    local function model_of(connection, preset)
        local model = preset and preset.model_id or connection.model_id or connection.model
        if type(model) ~= "string" or model == "" then return "claude-opus-5-5" end
        return model
    end

    local function official(connection)
        return tostring(connection.base_url or ""):find("//api.anthropic.com", 1, true) ~= nil
    end

    -- Models that retry a declined request on another one when asked to.
    local function has_fallback(model)
        for _i, prefix in ipairs({ "claude-fable-5", "claude-opus-5", "claude-sonnet-5-5" }) do
            if model:find(prefix, 1, true) then return true end
        end
        return false
    end

    local function adaptive(model)
        return model:find("claude%-%a+%-5") ~= nil or model:find("%-4%-[678]") ~= nil
    end

    local EFFORT = { min = "low", minimal = "low", low = "low", medium = "medium", high = "high", xhigh = "xhigh", max = "max" }
    local STOP = { end_turn = "stop", stop_sequence = "stop", max_tokens = "length",
        model_context_window_exceeded = "length" }

    -- Preserve each message's text followed by its attachments, including
    -- image-only messages. Only adjacent text blocks can be combined.
    local function turns(messages)
        local system, out = {}, {}
        for _i, message in ipairs(messages) do
            local role, text = message.role, tostring(message.content or "")
            local images = message.images or {}
            if role == "assistant" and message.native_turn then
                out[#out + 1] = { role = role, content = message.native_turn }
            elseif role == "tool" then
                local last = out[#out]
                if not last or last.role ~= "user" then
                    last = { role = "user", content = {} }
                    out[#out + 1] = last
                end
                last.content[#last.content + 1] = { type = "tool_result",
                    tool_use_id = message.tool_call_id, content = text }
            elseif text ~= "" or #images > 0 then
                if role == "system" and #out == 0 and #images == 0 then
                    system[#system + 1] = text
                else
                    role = role == "assistant" and "assistant" or "user"
                    local last = out[#out]
                    if not last or last.role ~= role then
                        last = { role = role, content = {} }
                        out[#out + 1] = last
                    end
                    local blocks = last.content
                    for _, segment in ipairs(message.media_turns or { message }) do
                        local text = segment.content or ""
                        if text ~= "" then
                            local previous = blocks[#blocks]
                            if previous and previous.type == "text" then
                                previous.text = previous.text .. "\n\n" .. text
                            else
                                blocks[#blocks + 1] = { type = "text", text = text }
                            end
                        end
                        for _j, image in ipairs(segment.images or {}) do
                            blocks[#blocks + 1] = { type = "image",
                                source = { type = "base64", media_type = image.mime, data = image.data } }
                        end
                    end
                end
            end
        end
        if not out[1] or out[1].role ~= "user" then
            table.insert(out, 1, { role = "user", content = { { type = "text", text = "[Start]" } } })
        end
        if out[#out].role == "assistant" then
            out[#out + 1] = { role = "user", content = { { type = "text", text = "[Continue]" } } }
        end
        -- Keep the existing plain-string representation for text-only turns.
        for _i, turn in ipairs(out) do
            if #turn.content == 1 and turn.content[1].type == "text" then
                turn.content = turn.content[1].text
            end
        end
        return table.concat(system, "\n\n"), out
    end

    local function stop_list(value)
        local out = {}
        if type(value) == "string" then
            for part in value:gmatch("[^,]+") do
                part = part:match("^%s*(.-)%s*$")
                if part ~= "" then out[#out + 1] = part end
            end
        elseif type(value) == "table" then
            for _i, part in ipairs(value) do
                if type(part) == "string" and part ~= "" then out[#out + 1] = part end
            end
        end
        return #out > 0 and out or nil
    end

    local function usage_of(usage)
        if type(usage) ~= "table" then return end
        local out = {
            input_tokens = tonumber(usage.input_tokens),
            completion_tokens = tonumber(usage.output_tokens),
            cache_creation_input_tokens = tonumber(usage.cache_creation_input_tokens),
            cache_read_input_tokens = tonumber(usage.cache_read_input_tokens),
        }
        if out.input_tokens then
            out.prompt_tokens = out.input_tokens + (out.cache_creation_input_tokens or 0)
                + (out.cache_read_input_tokens or 0)
        end
        return next(out) and out or nil
    end

    local function tool_calls(blocks)
        local calls, seen = {}, {}
        for _i, block in ipairs(blocks) do
            if block.type == "tool_use" then
                assert(type(block.id) == "string" and type(block.name) == "string"
                    and type(block.input) == "table", "Invalid Claude tool call")
                assert(block.id ~= "" and block.name ~= "" and not seen[block.id], "Duplicate or empty Claude tool ID")
                seen[block.id] = true
                local arguments = next(block.input) and require("json").encode(block.input) or "{}"
                assert(arguments:match("^%s*{"), "Claude tool input must be an object")
                calls[#calls + 1] = { id = block.id, name = block.name, arguments = arguments }
            end
        end
        return calls[1] and calls or nil
    end

    -- Build the exact assistant content blocks from SSE. Signatures and
    -- redacted reasoning must be replayed unchanged, not rebuilt from text.
    local function finish_stream(fragments, finish)
        if finish ~= "tool_use" then return {} end
        local blocks, pending, closed = {}, {}, {}
        for _i, event in ipairs(fragments) do
            local index = assert(event.index) + 1
            if event.type == "content_block_start" then
                assert(not blocks[index], "Duplicate Claude content block")
                blocks[index] = event.content_block
            elseif event.type == "content_block_delta" then
                local block, delta = assert(blocks[index]), event.delta
                if delta.type == "text_delta" then block.text = (block.text or "") .. delta.text
                elseif delta.type == "thinking_delta" then block.thinking = (block.thinking or "") .. delta.thinking
                elseif delta.type == "signature_delta" then block.signature = (block.signature or "") .. delta.signature
                elseif delta.type == "input_json_delta" then pending[index] = (pending[index] or "") .. delta.partial_json
                elseif delta.type == "citations_delta" then
                    block.citations = block.citations or {}
                    block.citations[#block.citations + 1] = delta.citation
                else
                    error("Unsupported Claude content block delta")
                end
            elseif event.type == "content_block_stop" then
                assert(blocks[index], "Missing Claude content block")
                closed[index] = true
                if pending[index] then
                    assert(pending[index]:match("^%s*{"), "Invalid Claude tool arguments")
                    blocks[index].input = require("json").decode(pending[index])
                    pending[index] = nil
                end
            end
        end
        assert(next(pending) == nil, "Incomplete Claude tool arguments")
        for index in pairs(blocks) do assert(closed[index], "Incomplete Claude content block") end
        local calls = tool_calls(blocks)
        return { native_turn = calls and blocks or nil, tool_calls = calls }
    end

    api.providers.register{
        supports_tools = true,
        finish_stream = finish_stream,
        id = "messages",
        title = "Claude (Anthropic)",
        base_url = "https://api.anthropic.com/v1",
        chat_url = function(connection)
            local base = tostring(connection.base_url or ""):gsub("/+$", ""):gsub("/messages$", "")
            return base .. "/messages"
        end,
        headers = function(connection)
            local headers = { ["Content-Type"] = "application/json", ["anthropic-version"] = VERSION }
            if connection.api_key and connection.api_key ~= "" then
                headers["x-api-key"] = connection.api_key
            end
            -- Harmless without the `fallbacks` field, which depends on the
            -- model actually sent (a preset may change it).
            if official(connection) then
                headers["anthropic-beta"] = FALLBACK_BETA
            end
            return headers
        end,
        payload = function(messages, connection, preset, stream, tools)
            preset = preset or {}
            local model = model_of(connection, preset)
            local system, list = turns(messages)
            local body = {
                model = model,
                max_tokens = tonumber(preset.max_tokens or connection.max_tokens) or 16000,
                messages = list,
                stream = not not stream,
                stop_sequences = stop_list(preset.stop or connection.stop),
            }
            if system ~= "" then body.system = system end
            if adaptive(model) then
                body.thinking = { type = "adaptive", display = "summarized" }
                local effort = EFFORT[preset.reasoning_effort or connection.reasoning_effort or ""]
                if effort then body.output_config = { effort = effort } end
            end
            if official(connection) and has_fallback(model) then body.fallbacks = "default" end
            local previous_tools
            for _i, message in ipairs(messages) do
                previous_tools = message.native_tools or previous_tools
            end
            if tools or previous_tools then
                body.tools = {}
                for _i, tool in ipairs(tools or previous_tools) do
                    body.tools[#body.tools + 1] = {
                        name = tool.name, description = tool.description, input_schema = tool.parameters,
                    }
                end
                if not tools then body.tool_choice = { type = "none" } end
            end
            return body
        end,
        parse_response = function(data)
            if type(data.error) == "table" then return { error = data.error.message or "API error" } end
            local text, thinking = {}, {}
            for _i, block in ipairs(type(data.content) == "table" and data.content or {}) do
                if block.type == "text" then text[#text + 1] = block.text
                elseif block.type == "thinking" then thinking[#thinking + 1] = block.thinking end
            end
            if data.stop_reason == "refusal" then
                return { error = api.t("Claude declined to answer this request."), finish = "refusal" }
            end
            local reasoning = table.concat(thinking)
            local calls = data.stop_reason == "tool_use" and tool_calls(data.content or {}) or nil
            return {
                content = #text > 0 and table.concat(text) or nil,
                reasoning = reasoning ~= "" and reasoning or nil,
                finish = STOP[data.stop_reason] or data.stop_reason,
                usage = usage_of(data.usage),
                native_turn = calls and data.content or nil,
                tool_calls = calls,
            }
        end,
        parse_event = function(data)
            local delta = type(data.delta) == "table" and data.delta or {}
            if data.type == "error" then
                return { error = type(data.error) == "table" and data.error.message or "API error" }
            elseif data.type == "message_start" then
                return { usage = type(data.message) == "table" and usage_of(data.message.usage) or nil }
            elseif data.type == "content_block_start" then
                local block = type(data.content_block) == "table" and data.content_block or {}
                if block.type == "text" and type(block.text) == "string" and block.text ~= "" then
                    return { text = block.text, native_fragment = data }
                end
                if block.type == "thinking" and type(block.thinking) == "string" and block.thinking ~= "" then
                    return { reasoning = block.thinking, native_fragment = data }
                end
                return { native_fragment = data }
            elseif data.type == "content_block_delta" then
                if delta.type == "text_delta" then return { text = delta.text, native_fragment = data } end
                if delta.type == "thinking_delta" and delta.thinking ~= "" then
                    return { reasoning = delta.thinking, native_fragment = data }
                end
                return { native_fragment = data }
            elseif data.type == "content_block_stop" then
                return { native_fragment = data }
            elseif data.type == "message_delta" then
                if delta.stop_reason == "refusal" then
                    return { error = api.t("Claude declined to answer this request."), finish = "refusal" }
                end
                local reason = type(delta.stop_reason) == "string" and delta.stop_reason or nil
                return { finish = reason and (STOP[reason] or reason), usage = usage_of(data.usage) }
            end
            return {}
        end,
    }
end
