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
            local images = message.images or {}
            if role == "assistant" and message.native_turn then
                out[#out + 1] = { role = "model", parts = message.native_turn }
            elseif role == "tool" then
                local last = out[#out]
                if not last or last.role ~= "user" then
                    last = { role = "user", parts = {} }
                    out[#out + 1] = last
                end
                local response = { name = message.name, response = { result = text } }
                if message.native_call_id then response.id = message.native_call_id end
                last.parts[#last.parts + 1] = { functionResponse = response }
            elseif text ~= "" or #images > 0 then
                if role == "system" and #out == 0 and #images == 0 then
                    system[#system + 1] = text
                else
                    role = role == "assistant" and "model" or "user"
                    local last = out[#out]
                    if not last or last.role ~= role then
                        last = { role = role, parts = {} }
                        out[#out + 1] = last
                    end
                    for _, segment in ipairs(message.media_turns or { message }) do
                        local text = segment.content or ""
                        if text ~= "" then
                            local previous = last.parts[#last.parts]
                            if previous and previous.text then
                                previous.text = previous.text .. "\n\n" .. text
                            else
                                last.parts[#last.parts + 1] = { text = text }
                            end
                        end
                        for _j, image in ipairs(segment.images or {}) do
                            last.parts[#last.parts + 1] = { inlineData = { mimeType = image.mime, data = image.data } }
                        end
                    end
                end
            end
        end
        if not out[1] or out[1].role ~= "user" then
            table.insert(out, 1, { role = "user", parts = { { text = "[Start]" } } })
        end
        return table.concat(system, "\n\n"), out
    end

    local function family(model, name)
        return model == name or model:sub(1, #name + 1) == name .. "-"
    end

    -- GenerateContent uses a numeric budget for 2.5 and named levels for
    -- newer reasoning models. Do not send unsupported model controls.
    local function thinking_config(model, max_tokens, effort)
        local gemini4 = family(model, "gemini-4")
        local helium = family(model, "gemini-helium")
        local pro3 = model:match("^gemini%-3[%d.]*%-pro")
        local flash3 = model:match("^gemini%-3[%d.]*%-flash")
        local flash25 = family(model, "gemini-2.5-flash")
        local pro25 = family(model, "gemini-2.5-pro")
        if model:find("-image", 1, true) then return end
        local config = { includeThoughts = true }
        if effort == "min" or effort == "minimal" then effort = "minimal" end
        if effort == "max" then effort = "xhigh" end
        if gemini4 or helium or pro3 or flash3 then
            local level
            if effort == "minimal" then
                level = (gemini4 or pro3 or model:match("^gemini%-3%.[78]%-flash")) and "low" or "minimal"
            elseif effort == "low" or effort == "medium" or effort == "high" then
                level = pro3 and effort == "medium" and "low" or effort
            elseif effort == "xhigh" then
                level = (helium or family(model, "gemini-4-hydrogen") or family(model, "gemini-4-neon"))
                    and "xhigh" or "high"
            end
            config.thinkingLevel = level and level:upper() or nil
        elseif flash25 or pro25 then
            local minimum, maximum = 0, 24576
            if pro25 then minimum, maximum = 128, 32768
            elseif family(model, "gemini-2.5-flash-lite") then minimum = 512 end
            local ratio = ({ low = 0.10, medium = 0.25, high = 0.50, xhigh = 1 })[effort]
            if effort == "minimal" then
                config.thinkingBudget = minimum
            elseif ratio and max_tokens then
                config.thinkingBudget = math.max(minimum, math.min(maximum, math.floor(max_tokens * ratio)))
            end
        else
            return nil
        end
        return config
    end

    local function no_sampling(model)
        return family(model, "gemini-4") or family(model, "gemini-helium")
            or model:match("^gemini%-3%.[678]%-flash")
            or family(model, "gemini-3.5-flash-lite")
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

    local function tool_calls(parts)
        local calls, seen = {}, {}
        for index, part in ipairs(parts) do
            local call = part.functionCall
            if call then
                assert(type(call.name) == "string" and (call.args == nil or type(call.args) == "table")
                    and not call.partialArgs and not call.willContinue,
                    "Invalid Gemini function call")
                local id = call.id or ("gemini_" .. index)
                assert(call.name ~= "" and type(id) == "string" and id ~= "" and not seen[id],
                    "Duplicate or empty Gemini tool ID")
                seen[id] = true
                local args = call.args or {}
                local arguments = next(args) and require("json").encode(args) or "{}"
                assert(arguments:match("^%s*{"), "Gemini function arguments must be an object")
                calls[#calls + 1] = {
                    id = id, native_id = call.id, name = call.name, arguments = arguments,
                }
            end
        end
        return calls[1] and calls or nil
    end

    -- Parts are kept in response order; never detach a thoughtSignature
    -- from its source part or merge it into another signed part.
    local function finish_stream(fragments, finish)
        if finish ~= "stop" then return {} end
        local parts = {}
        for _i, fragment in ipairs(fragments) do
            for _j, part in ipairs(fragment) do
                parts[#parts + 1] = part
            end
        end
        local calls = tool_calls(parts)
        return { native_turn = calls and parts or nil, tool_calls = calls }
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
            if type(parts) == "table" and parts[1] then out.native_fragment = parts end
            if #text > 0 then out.text = table.concat(text) end
            if #thoughts > 0 then out.reasoning = table.concat(thoughts) end
            local reason = candidate.finishReason
            if type(reason) == "string" then out.finish = FINISH[reason] or "content_filter" end
        end
        local usage = data.usageMetadata
        if type(usage) == "table" then
            local counts = {
                prompt_tokens = tonumber(usage.promptTokenCount),
                completion_tokens = tonumber(usage.candidatesTokenCount),
                reasoning_tokens = tonumber(usage.thoughtsTokenCount),
                cached_tokens = tonumber(usage.cachedContentTokenCount),
                total_tokens = tonumber(usage.totalTokenCount),
            }
            if next(counts) then out.usage = counts end
        end
        return out
    end

    api.providers.register{
        supports_tools = true,
        finish_stream = finish_stream,
        id = "generate",
        title = "Gemini · Google API", translate_title = true,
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
        payload = function(messages, connection, preset, _stream, tools)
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
            if no_sampling(model) then
                config.temperature, config.topP, config.topK = nil, nil, nil
            end
            config.thinkingConfig = thinking_config(model, config.maxOutputTokens,
                preset.reasoning_effort or connection.reasoning_effort)
            local body = { contents = list, generationConfig = config }
            if system ~= "" then body.systemInstruction = { parts = { { text = system } } } end
            local previous_tools
            for _i, message in ipairs(messages) do previous_tools = message.native_tools or previous_tools end
            if tools or previous_tools then
                local definitions = {}
                for _i, tool in ipairs(tools or previous_tools) do
                    definitions[#definitions + 1] = { name = tool.name, description = tool.description,
                        parametersJsonSchema = tool.parameters }
                end
                body.tools = { { functionDeclarations = definitions } }
                if not tools then body.toolConfig = { functionCallingConfig = { mode = "NONE" } } end
            end
            return body
        end,
        parse_response = function(data)
            local out = read(data)
            out.content, out.text = out.text, nil
            if out.native_fragment and out.finish == "stop" then
                out.tool_calls = tool_calls(out.native_fragment)
                out.native_turn = out.tool_calls and out.native_fragment or nil
            end
            out.native_fragment = nil
            return out
        end,
        parse_event = read,
    }
end
