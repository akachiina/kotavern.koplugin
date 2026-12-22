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

    local EFFORT = { min = "low", low = "low", medium = "medium", high = "high", xhigh = "xhigh", max = "max" }
    local STOP = { end_turn = "stop", stop_sequence = "stop", max_tokens = "length",
        model_context_window_exceeded = "length" }

    -- The system text goes apart; the rest must be user/assistant turns that
    -- begin and end with the user.
    local function turns(messages)
        local system, out = {}, {}
        for _i, message in ipairs(messages) do
            local role, text = message.role, tostring(message.content or "")
            if text ~= "" then
                if role == "system" and #out == 0 then
                    system[#system + 1] = text
                else
                    if role ~= "assistant" then role = "user" end
                    local last = out[#out]
                    if last and last.role == role then
                        last.content = last.content .. "\n\n" .. text
                    else
                        last = { role = role, content = text }
                        out[#out + 1] = last
                    end
                    for _j, image in ipairs(message.images or {}) do
                        last.images = last.images or {}
                        last.images[#last.images + 1] = { type = "image",
                            source = { type = "base64", media_type = image.mime, data = image.data } }
                    end
                end
            end
        end
        if not out[1] or out[1].role ~= "user" then
            table.insert(out, 1, { role = "user", content = "[Start]" })
        end
        if out[#out].role == "assistant" then
            out[#out + 1] = { role = "user", content = "[Continue]" }
        end
        -- A turn with pictures is a list of blocks, the pictures first.
        for _i, turn in ipairs(out) do
            if turn.images then
                local blocks = turn.images
                blocks[#blocks + 1] = { type = "text", text = turn.content }
                turn.content, turn.images = blocks, nil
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
        if type(usage) == "table" and tonumber(usage.output_tokens) then
            return { completion_tokens = tonumber(usage.output_tokens) }
        end
    end

    api.providers.register{
        supports_tools = false,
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
        payload = function(messages, connection, preset, stream)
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
                return { error = api.t("Claude declined to answer this request.") }
            end
            local reasoning = table.concat(thinking)
            return {
                content = #text > 0 and table.concat(text) or nil,
                reasoning = reasoning ~= "" and reasoning or nil,
                finish = STOP[data.stop_reason] or data.stop_reason,
                usage = usage_of(data.usage),
            }
        end,
        parse_event = function(data)
            local delta = type(data.delta) == "table" and data.delta or {}
            if data.type == "error" then
                return { error = type(data.error) == "table" and data.error.message or "API error" }
            elseif data.type == "content_block_delta" then
                if delta.type == "text_delta" then return { text = delta.text } end
                if delta.type == "thinking_delta" and delta.thinking ~= "" then
                    return { reasoning = delta.thinking }
                end
            elseif data.type == "message_delta" then
                if delta.stop_reason == "refusal" then
                    return { error = api.t("Claude declined to answer this request.") }
                end
                local reason = type(delta.stop_reason) == "string" and delta.stop_reason or nil
                return { finish = reason and (STOP[reason] or reason), usage = usage_of(data.usage) }
            end
            return {}
        end,
    }
end
