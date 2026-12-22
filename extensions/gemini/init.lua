-- Google Gemini API (generateContent).
return function(api)
    local function model_of(connection, preset)
        local model = preset and preset.model_id or connection.model_id or connection.model
        if type(model) ~= "string" or model == "" then model = "gemini-2.5-flash" end
        return (model:gsub("^models/", ""))
    end

    local FINISH = { STOP = "stop", MAX_TOKENS = "length" }

    local function contents(messages)
        local system, out = {}, {}
        for _i, message in ipairs(messages) do
            local role, text = message.role, tostring(message.content or "")
            if text ~= "" then
                if role == "system" and #out == 0 then
                    system[#system + 1] = text
                else
                    role = role == "assistant" and "model" or "user"
                    local last = out[#out]
                    if last and last.role == role then
                        last.parts[1].text = last.parts[1].text .. "\n\n" .. text
                    else
                        last = { role = role, parts = { { text = text } } }
                        out[#out + 1] = last
                    end
                    for _j, image in ipairs(message.images or {}) do
                        last.parts[#last.parts + 1] = { inlineData = { mimeType = image.mime, data = image.data } }
                    end
                end
            end
        end
        if not out[1] or out[1].role ~= "user" then
            table.insert(out, 1, { role = "user", parts = { { text = "[Start]" } } })
        end
        return table.concat(system, "\n\n"), out
    end

    local function stop_list(value)
        local out = {}
        if type(value) == "string" then
            for part in value:gmatch("[^,]+") do
                part = part:match("^%s*(.-)%s*$")
                if part ~= "" and #out < 5 then out[#out + 1] = part end
            end
        elseif type(value) == "table" then
            for _i, part in ipairs(value) do
                if type(part) == "string" and part ~= "" and #out < 5 then out[#out + 1] = part end
            end
        end
        return #out > 0 and out or nil
    end

    -- One response or stream chunk: they have the same shape.
    local function read(data)
        if type(data.error) == "table" then return { error = data.error.message or "API error" } end
        local feedback = data.promptFeedback
        if type(feedback) == "table" and feedback.blockReason then
            return { error = api.t("Gemini blocked this request: %s"):format(tostring(feedback.blockReason)) }
        end
        local out = {}
        local candidate = type(data.candidates) == "table" and data.candidates[1]
        if candidate then
            local text, thoughts = {}, {}
            local parts = type(candidate.content) == "table" and candidate.content.parts
            for _i, part in ipairs(type(parts) == "table" and parts or {}) do
                if type(part.text) == "string" then
                    local into = part.thought and thoughts or text
                    into[#into + 1] = part.text
                end
            end
            if #text > 0 then out.text = table.concat(text) end
            if #thoughts > 0 then out.reasoning = table.concat(thoughts) end
            local reason = candidate.finishReason
            if type(reason) == "string" then out.finish = FINISH[reason] or "content_filter" end
        end
        local usage = data.usageMetadata
        if type(usage) == "table" and tonumber(usage.candidatesTokenCount) then
            out.usage = { completion_tokens = tonumber(usage.candidatesTokenCount) }
        end
        return out
    end

    api.providers.register{
        supports_tools = false,
        id = "generate",
        title = "Gemini (Google)",
        base_url = "https://generativelanguage.googleapis.com/v1beta",
        chat_url = function(connection, preset, stream)
            local base = tostring(connection.base_url or ""):gsub("/+$", "")
            return base .. "/models/" .. model_of(connection, preset)
                .. (stream and ":streamGenerateContent?alt=sse" or ":generateContent")
        end,
        headers = function(connection)
            local headers = { ["Content-Type"] = "application/json" }
            if connection.api_key and connection.api_key ~= "" then
                headers["x-goog-api-key"] = connection.api_key
            end
            return headers
        end,
        payload = function(messages, connection, preset)
            preset = preset or {}
            local system, list = contents(messages)
            local function number(key)
                return tonumber(preset[key] or connection[key])
            end
            local top_k = number("top_k")
            local config = {
                temperature = number("temperature"),
                topP = number("top_p"),
                topK = top_k and top_k > 0 and top_k or nil,
                maxOutputTokens = number("max_tokens"),
                stopSequences = stop_list(preset.stop or connection.stop),
            }
            local model = model_of(connection, preset)
            if model:find("gemini%-2%.5") or model:find("gemini%-[3-9]") then
                config.thinkingConfig = { includeThoughts = true }
            end
            local body = { contents = list, generationConfig = config }
            if system ~= "" then body.systemInstruction = { parts = { { text = system } } } end
            return body
        end,
        parse_response = function(data)
            local out = read(data)
            out.content, out.text = out.text, nil
            return out
        end,
        parse_event = read,
    }
end
