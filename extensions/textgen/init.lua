-- Text completion (/completions): the conversation becomes one prompt, written
-- with the chosen instruct template.
return function(api)
    local function wrap(open, close)
        return function(messages)
            local out = {}
            for i, message in ipairs(messages) do
                local continued = i == #messages and message.role == "assistant"
                out[#out + 1] = open(message.role) .. message.content .. (continued and "" or close)
            end
            if not messages[#messages] or messages[#messages].role ~= "assistant" then
                out[#out + 1] = open("assistant")
            end
            return table.concat(out)
        end
    end

    local TEMPLATES = {
        chatml = {
            stop = "<|im_end|>",
            build = wrap(function(role) return "<|im_start|>" .. role .. "\n" end, "<|im_end|>\n"),
        },
        llama3 = {
            stop = "<|eot_id|>",
            build = function(messages)
                return "<|begin_of_text|>" .. wrap(function(role)
                    return "<|start_header_id|>" .. role .. "<|end_header_id|>\n\n"
                end, "<|eot_id|>")(messages)
            end,
        },
        mistral = {
            stop = "</s>",
            build = function(messages)
                local out, pending, asked = { "<s>" }, {}, false
                for i, message in ipairs(messages) do
                    if message.role == "assistant" then
                        -- A greeting comes before any instruction: what is
                        -- pending then waits for the first user turn.
                        if asked then
                            out[#out + 1] = "[INST] " .. table.concat(pending, "\n\n") .. " [/INST]"
                            pending, asked = {}, false
                        end
                        out[#out + 1] = message.content .. (i == #messages and "" or "</s>")
                    else
                        -- No system role: it travels with the next instruction.
                        pending[#pending + 1] = message.content
                        if message.role == "user" then asked = true end
                    end
                end
                if #pending > 0 then
                    out[#out + 1] = "[INST] " .. table.concat(pending, "\n\n") .. " [/INST]"
                end
                return table.concat(out)
            end,
        },
        alpaca = {
            stop = "### Instruction:",
            build = wrap(function(role)
                if role == "user" then return "### Instruction:\n" end
                if role == "assistant" then return "### Response:\n" end
                return ""
            end, "\n\n"),
        },
        plain = {
            stop = "\nUser:",
            build = function(messages)
                local out = {}
                for i, message in ipairs(messages) do
                    local name = message.role == "user" and "User: "
                        or message.role == "assistant" and "Assistant: " or ""
                    local gap = name == "" and "\n\n" or "\n"
                    out[#out + 1] = name .. message.content .. (i == #messages and "" or gap)
                end
                if not messages[#messages] or messages[#messages].role ~= "assistant" then
                    out[#out + 1] = "\nAssistant:"
                end
                return table.concat(out)
            end,
        },
    }

    local function stops(own, value)
        local out = { own }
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
        return out
    end

    local function read(data)
        if type(data.error) == "table" then return { error = data.error.message or "API error" } end
        local choice = type(data.choices) == "table" and data.choices[1]
        local out = {}
        if choice then
            if type(choice.text) == "string" and choice.text ~= "" then out.text = choice.text end
            if type(choice.finish_reason) == "string" then out.finish = choice.finish_reason end
        end
        if type(data.usage) == "table" then out.usage = data.usage end
        return out
    end

    api.providers.register{
        supports_tools = false,
        id = "completions",
        title = "Text completion (local)",
        base_url = "http://127.0.0.1:5001/v1",
        chat_url = function(connection)
            return (tostring(connection.base_url or ""):gsub("/+$", "")) .. "/completions"
        end,
        payload = function(messages, connection, preset, stream)
            preset = preset or {}
            local template = TEMPLATES[api.store.get("template")] or TEMPLATES.chatml
            local list = {}
            for _i, message in ipairs(messages) do
                local text = tostring(message.content or "")
                if text ~= "" then list[#list + 1] = { role = message.role, content = text } end
            end
            local body = {
                model = preset.model_id or connection.model_id,
                prompt = template.build(list),
                stop = stops(template.stop, preset.stop or connection.stop),
                stream = stream == true,
            }
            -- Servers default to very short completions.
            body.max_tokens = tonumber(preset.max_tokens or connection.max_tokens) or 1024
            for key, neutral in pairs({ temperature = false, top_p = 1, top_k = 0, min_p = 0,
                repetition_penalty = 1, frequency_penalty = 0, presence_penalty = 0 }) do
                local value = tonumber(preset[key] or connection[key])
                if value and value ~= neutral then body[key] = value end
            end
            return body
        end,
        parse_response = function(data)
            local out = read(data)
            -- The prompt ends where the reply begins; models often open with a space.
            if out.text then out.content, out.text = out.text:gsub("^%s+", ""), nil end
            return out
        end,
        parse_event = read,
    }
end
