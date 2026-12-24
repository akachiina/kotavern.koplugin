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

    -- ST exports role delimiters as plain JSON fields. Consume only this data
    -- format: KOTavern still owns construction and budgeting of the messages.
    local sequence_fields = {
        "input_sequence", "output_sequence", "system_sequence", "input_suffix",
        "output_suffix", "system_suffix", "first_input_sequence", "first_output_sequence",
        "last_input_sequence", "last_output_sequence", "last_system_sequence", "stop_sequence",
        "story_string_prefix", "story_string_suffix",
    }
    local function normalize(raw)
        if type(raw) ~= "table" or type(raw.name) ~= "string" or raw.name == "" or #raw.name > 120 then
            return nil, "Expected a named SillyTavern template."
        end
        local out = { name = raw.name }
        if type(raw.input_sequence) == "string" and type(raw.output_sequence) == "string" then
            out.kind = "instruct"
            for _, key in ipairs(sequence_fields) do
                local value = raw[key]
                if value ~= nil and (type(value) ~= "string" or #value > 8192) then
                    return nil, "Invalid sequence: " .. key
                end
                out[key] = value or ""
                if key == "story_string_prefix" or key == "story_string_suffix" then
                    out[key .. "_defined"] = value ~= nil
                end
            end
            for _, key in ipairs({ "wrap", "macro", "system_same_as_user", "sequences_as_stop_strings" }) do
                out[key] = raw[key] == true
            end
            out.names_behavior = raw.names_behavior == "always" and "always"
                or raw.names_behavior == "force" and "force" or "none"
        elseif type(raw.story_string) == "string" and (raw.chat_start == nil or type(raw.chat_start) == "string") then
            out.kind = "context"
            if #(raw.chat_start or "") > 8192 then return nil, "Invalid chat start." end
            out.chat_start = raw.chat_start or ""
            if type(raw.example_separator) == "string" and #raw.example_separator <= 8192 then
                out.example_separator = raw.example_separator
            end
            out.use_stop_strings = raw.use_stop_strings == true
            out.names_as_stop_strings = raw.names_as_stop_strings == true
        else
            return nil, "Unsupported SillyTavern template."
        end
        return out
    end

    local function imported_prompt(template, context, messages)
        local out, seen, role_names, name_count = {}, {}, {}, 0
        local last_user
        for i, message in ipairs(messages) do
            if message.role == "user" then last_user = i end
            if message.name and message.name ~= "" and message.role ~= "system" then
                role_names[message.role] = message.name
                if message.role == "assistant" and not seen[message.name] then
                    seen[message.name], name_count = true, name_count + 1
                end
            end
        end
        local function expand(value, role, name)
            if not template.macro then return value end
            return (value:gsub("{{([%a]+)}}", function(key)
                key = key:lower()
                if key == "name" then return name or role_names[role] or (role == "system" and "System" or "") end
                if key == "user" then return role_names.user or "" end
                if key == "char" then return role_names.assistant or "" end
                return "{{" .. key .. "}}"
            end))
        end
        local separator = template.wrap and "\n" or ""
        local function use_name(role, name)
            return role ~= "system" and name and name ~= ""
                and (template.names_behavior == "always" or (template.names_behavior == "force" and name_count > 1))
        end
        local function prefix(role, name, first, final)
            local key = role == "assistant" and "output" or role == "user" and "input"
                or template.system_same_as_user and "input" or "system"
            local sequence = template[key .. "_sequence"]
            if final and template["last_" .. key .. "_sequence"] ~= "" then
                sequence = template["last_" .. key .. "_sequence"] or sequence
            elseif first and template["first_" .. key .. "_sequence"] ~= "" then
                sequence = template["first_" .. key .. "_sequence"] or sequence
            end
            return expand(sequence, role, name), key
        end
        local start_added, first_seen = false, {}
        for i, message in ipairs(messages) do
            local role, name = message.role, message.name
            if role ~= "system" and not start_added then
                if context then out[#out + 1] = context.chat_start end
                start_added = true
            end
            local continued = i == #messages and role == "assistant"
            local pre, key = prefix(role, name, not first_seen[role], continued or i == last_user)
            local story = i == 1 and role == "system"
            if story and template.story_string_prefix_defined then
                pre = expand(template.story_string_prefix, role, name)
            end
            first_seen[role] = true
            local suffix = continued and "" or expand(template[key .. "_suffix"], role, name)
            if story and template.story_string_suffix_defined then suffix = expand(template.story_string_suffix, role, name) end
            if not continued and suffix == "" and not (story and template.story_string_suffix_defined) then suffix = separator end
            local label = use_name(role, name) and name .. ": " or ""
            out[#out + 1] = pre .. (pre ~= "" and separator or "") .. label .. message.content .. suffix
        end
        if not messages[#messages] or messages[#messages].role ~= "assistant" then
            if context and not start_added then out[#out + 1] = context.chat_start end
            local name = role_names.assistant
            local pre = prefix("assistant", name, false, true)
            out[#out + 1] = pre .. (pre ~= "" and separator or "") .. (use_name("assistant", name) and name .. ":" or "")
        end
        local stop = {}
        stop[#stop + 1] = expand(template.stop_sequence, "assistant")
        if template.sequences_as_stop_strings then
            stop[#stop + 1] = expand(template.input_sequence, "user")
            stop[#stop + 1] = expand(template.system_sequence, "system")
        end
        if context and context.use_stop_strings then
            stop[#stop + 1] = context.chat_start
            if context.example_separator then stop[#stop + 1] = context.example_separator end
        end
        if context and context.names_as_stop_strings and role_names.user then stop[#stop + 1] = "\n" .. role_names.user .. ":" end
        return table.concat(out), stop
    end

    local function stops(own, value)
        local out, seen = {}, {}
        local function add(part)
            if type(part) == "string" and part ~= "" and not seen[part] then
                seen[part], out[#out + 1] = true, part
            end
        end
        if type(own) == "table" then for _, part in ipairs(own) do add(part) end else add(own) end
        if type(value) == "string" then
            for part in value:gmatch("[^,]+") do add(part:match("^%s*(.-)%s*$")) end
        elseif type(value) == "table" then
            for _i, part in ipairs(value) do add(part) end
        end
        return out
    end

    local function selected(key, connection, preset, default)
        local map = api.store.get(key .. "_presets", {})
        local choice = preset.id and map[preset.id]
        if choice then return choice end
        map = api.store.get(key .. "_connections", {})
        return connection.id and map[connection.id] or api.store.get(key, default)
    end

    local function read(data)
        if type(data) ~= "table" then return { error = "Invalid completion response" } end
        if type(data.error) == "table" then return { error = data.error.message or "API error" } end
        if type(data.error) == "string" then return { error = data.error } end
        local choice = type(data.choices) == "table" and data.choices[1]
        local out = {}
        if type(choice) == "table" then
            if type(choice.text) == "string" and choice.text ~= "" then out.text = choice.text end
            if type(choice.finish_reason) == "string" then out.finish = choice.finish_reason end
        end
        if type(data.usage) == "table" then out.usage = data.usage end
        return out
    end

    api.providers.register{
        supports_tools = false,
        continuation_prefill = true,
        id = "completions",
        title = "Text completion", translate_title = true,
        base_url = "http://127.0.0.1:5001/v1",
        chat_url = function(connection)
            return (tostring(connection.base_url or ""):gsub("/+$", ""):gsub("/completions$", "")) .. "/completions"
        end,
        payload = function(messages, connection, preset, stream)
            preset = preset or {}
            local key = selected("template", connection, preset, "chatml")
            local template = TEMPLATES[key] or TEMPLATES.chatml
            local imported = api.store.get("imports", {})
            local custom = imported[key]
            local context = imported[selected("context", connection, preset, "none")]
            if context and context.kind ~= "context" then context = nil end
            local list = {}
            for _i, message in ipairs(messages) do
                local content = message.content
                if type(content) == "table" then
                    local parts = {}
                    for _, part in ipairs(content) do
                        if type(part) == "table" and part.type == "text" and type(part.text) == "string" then
                            parts[#parts + 1] = part.text
                        end
                    end
                    content = table.concat(parts, "\n")
                end
                if type(content) == "string" and content ~= "" then
                    list[#list + 1] = { role = message.role, content = content, name = message.name }
                end
            end
            local prompt, stop
            if custom and custom.kind == "instruct" then
                prompt, stop = imported_prompt(custom, context, list)
            else
                prompt, stop = template.build(list), template.stop
            end
            local body = {
                model = preset.model_id or connection.model_id,
                prompt = prompt,
                stop = stops(stop, preset.stop or connection.stop),
                stream = stream == true,
            }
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
            -- Preserve whitespace exactly as streaming does; the host merges
            -- continuation chunks and handles output cleanup consistently.
            if out.text then out.content, out.text = out.text, nil end
            return out
        end,
        parse_event = read,
    }

    local function template_options(key, imports, inherit)
        local options = {}
        if inherit then options[#options + 1] = { value = "", label = api.t("Inherit") } end
        if key == "context" then
            options[#options + 1] = { value = "none", label = api.t("None") }
        else
            for _, item in ipairs({
                {"chatml", "ChatML"}, {"llama3", "Llama 3"}, {"mistral", "Mistral"},
                {"alpaca", "Alpaca"}, {"plain", "User: / Assistant:"},
            }) do options[#options + 1] = { value = item[1], label = item[2] } end
        end
        local custom = {}
        for id, item in pairs(imports) do
            if item.kind == (key == "template" and "instruct" or "context") then
                custom[#custom + 1] = { value = id, label = item.name }
            end
        end
        table.sort(custom, function(a, b) return a.label < b.label end)
        for _, item in ipairs(custom) do options[#options + 1] = item end
        return options
    end

    local function import_template()
        api.ui.pick_file(function(path)
            local f = io.open(path, "rb")
            if not f then api.ui.toast(api.t("Could not read template.")); return end
            local content = f:read(262145)
            f:close()
            if not content or #content > 262144 then api.ui.toast(api.t("Invalid template.")); return end
            local ok, raw = pcall(function() return require("json").decode(content) end)
            local item, err
            if ok then item, err = normalize(raw) end
            if not item then api.ui.toast(api.t(err or "Invalid template.")); return end
            local imports = api.store.get("imports", {})
            local id = item.kind .. ":" .. item.name
            local function save()
                imports[id] = item
                if api.store.set("imports", imports) then api.ui.reload()
                else api.ui.toast(api.t("Could not save template.")) end
            end
            if imports[id] then
                api.ui.confirm{ title = api.t("Replace template?"), text = item.name, on_ok = save }
            else save() end
        end)
    end

    if api.screens then
        local function connection()
            local c = api.connections and api.connections.current()
            return c and c.provider == "textgen.completions" and c or nil
        end
        if api.actions then
            api.actions.add{id="templates", label="Text completion templates", translate_label=true,
                where={"chat_menu"}, available=function() return connection() ~= nil end,
                run=function() if connection() then api.screens.open("templates") end end}
        end
        api.screens.register{
            id = "templates", title = "Text completion templates", translate_title=true, where = {"settings"},
            build = function()
                local imports = api.store.get("imports", {})
                local sections = {}
                local function section(title, suffix, id)
                    local rows = {}
                    for _, key in ipairs({ "template", "context" }) do
                        local store_key = key .. (suffix or "")
                        local fallback = key == "template" and "chatml" or "none"
                        rows[#rows + 1] = {
                            kind = "choice", text = api.t(key == "template" and "Instruct template" or "Context template"),
                            options = template_options(key, imports, id ~= nil),
                            get = function()
                                if id then return api.store.get(store_key, {})[id] or "" end
                                return api.store.get(store_key, fallback)
                            end,
                            set = function(value)
                                if id then
                                    local map = api.store.get(store_key, {})
                                    map[id] = value ~= "" and value or nil
                                    return api.store.set(store_key, map)
                                end
                                return api.store.set(store_key, value)
                            end,
                        }
                    end
                    sections[#sections + 1] = { text = title, rows = rows }
                end
                section(api.t("Default"), nil)
                local conn = connection()
                if conn and conn.id then section(api.t("Current connection") .. ": " .. conn.name, "_connections", conn.id) end
                local preset = conn and api.chat.preset()
                if preset and preset.id then section(api.t("Current preset") .. ": " .. preset.name, "_presets", preset.id) end
                sections[#sections + 1] = { rows = {
                    { kind = "action", text = api.t("Import SillyTavern template"), on_tap = import_template },
                    { kind = "text", wrap=true, text = api.t("The Preset takes priority over the connection, then the default. Imported context templates need an imported instruct template.") },
                } }
                return api.ui.page{ sections = sections }
            end,
        }
    end
end
