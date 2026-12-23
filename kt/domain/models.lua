-- Data models and message processing utilities.

local _ = require("kt/core/i18n").t

local Models = {}

-- Approximate token count for a string (chars/4 heuristic, same as WI budget).
local function approx_tokens(s)
    return math.ceil(#tostring(s or "") / 4)
end

-- Depth that means "top of the history" in the @depth injection list: the
-- insert position is #history - depth, so anything >= #history lands first.
local PROMPT_TOP_DEPTH = 100000

local ROLE_BY_NUMBER = { [1] = "user", [2] = "assistant" }

-- The Memory extension's summary as an @depth injection, or nil when there is
-- none. Shared by the presets path and the legacy path so both layouts place
-- it identically: "prompt" = top of the history, "depth" = @depth in-chat.
local function memory_injection(ctx)
    local text = ctx and ctx.memory_prompt
    if type(text) ~= "string" or text == "" then return nil end
    if ctx.memory_position == "none" then return nil end
    local depth = PROMPT_TOP_DEPTH
    if ctx.memory_position == "depth" then
        depth = tonumber(ctx.memory_depth) or 2
    end
    return {
        content = text,
        depth = depth,
        role = ROLE_BY_NUMBER[tonumber(ctx.memory_role)] or "system",
    }
end

-- Extract reasoning wrapped in configurable tags (ST auto-parse): returns
-- clean_content, reasoning_or_nil. Unterminated tags (mid-stream) put the
-- whole tail into reasoning so the live view stays correct while streaming.
function Models.extract_reasoning(content, prefix, suffix)
    content = tostring(content or "")
    prefix = tostring(prefix or "<think>")
    suffix = tostring(suffix or "</think>")
    if prefix == "" or suffix == "" or not content:find(prefix, 1, true) then
        return content, nil
    end
    local s = content:find(prefix, 1, true)
    local cs = s + #prefix
    local ce = content:find(suffix, cs, true)
    local reasoning
    if ce then
        reasoning = tostring(content:sub(cs, ce - 1)):match("^%s*(.-)%s*$")
        content = content:sub(1, s - 1) .. content:sub(ce + #suffix)
    else
        reasoning = tostring(content:sub(cs)):match("^%s*(.-)%s*$")
        content = content:sub(1, s - 1)
    end
    return content, (reasoning ~= "" and reasoning or nil)
end

-- === Variable macros (SillyTavern) ===
-- {{setvar::name::value}} {{getvar::name}} {{addvar::name::value}}
-- {{incvar::name}} {{decvar::name}}, and the *globalvar forms. vars =
-- { ["local"] = {...}, global = {...} }: the chat's and the app's.
local VAR_OPS = {}
for _i, scope in ipairs({ { "var", "local" }, { "globalvar", "global" } }) do
    for _j, op in ipairs({ "set", "get", "add", "inc", "dec" }) do
        VAR_OPS[op .. scope[1]] = { op = op, scope = scope[2] }
    end
end

local function run_var(vars, spec, rest)
    local store = vars[spec.scope]
    if not store then
        store = {}
        vars[spec.scope] = store
    end
    local name, value = rest:match("^(.-)::(.*)$")
    name = (name or rest):match("^%s*(.-)%s*$")
    local current = store[name]
    if spec.op == "get" then return tostring(current or "") end
    if spec.op == "set" then
        store[name] = value or ""
    elseif spec.op == "add" then
        local a, b = tonumber(current == nil and 0 or current), tonumber(value)
        store[name] = (a and b) and tostring(a + b) or (tostring(current or "") .. (value or ""))
    else
        store[name] = tostring((tonumber(current) or 0) + (spec.op == "inc" and 1 or -1))
        return store[name]
    end
    return ""
end

-- Left to right, inner macros first.
local function expand_vars(text, vars)
    return (text:gsub("%b{}", function(block)
        if block:sub(1, 2) ~= "{{" or block:sub(-2) ~= "}}" then
            return "{" .. expand_vars(block:sub(2, -2), vars) .. "}"
        end
        local inner = expand_vars(block:sub(3, -3), vars)
        local op, rest = inner:match("^%s*(%a+)%s*::(.*)$")
        local spec = op and VAR_OPS[op]
        if not spec then return "{{" .. inner .. "}}" end
        return run_var(vars, spec, rest)
    end))
end

-- === Macros (SillyTavern core subset) ===
-- Supported: {{char}} {{user}} {{persona}} <BOT> <USER> <CHAR>,
-- {{time}} {{date}} {{weekday}} {{idle_duration}}? no - time family only,
-- {{random: a::b::c}}, {{pick: a::b}} (deterministic per seed),
-- {{roll: 1d20}} / {{roll: d6}}.
local canonical_macro = {}
for name in ("char user persona description personality scenario charIfNotGroup group time date isodate isotime weekday model summary memory newline trim noop lastUserMessage"):gmatch("%S+") do
    canonical_macro[name:lower()] = name
end

local preview_fields = { char=true, user=true, persona=true, model=true,
                description=true, personality=true, scenario=true, group=true }

function Models.expand_macros(text, mctx)
    text = tostring(text or "")
    if not text:find("{{", 1, true) and not text:find("<", 1, true) then return text end
    mctx = mctx or {}
    if mctx.static_preview then
        -- Only expand known text fields. Never run a variable, random roll,
        -- extension or time-dependent macro while inspecting a conversation.
        return (text:gsub("%b{}", function(block)
            if block:sub(1,2) ~= "{{" then return block end
            local name = block:match("^{{%s*([%a]+)%s*}}$")
            return name and preview_fields[name] and tostring(mctx[name] or "") or ""
        end))
    end
    local char = mctx.char or ""
    local user = mctx.user or ""

    -- {{// comment}} (may nest braces), then the card fields, so macros inside
    -- them expand below.
    local function lit(value)
        return function() return tostring(value or "") end
    end
    if text:find("{{", 1, true) then
        text = text:gsub("{{%s*([%a][%w_]*)%s*}}", function(name)
            local canonical = canonical_macro[name:lower()]
            if canonical then return "{{" .. canonical .. "}}" end
        end)
        text = text:gsub("{{%s*[Oo][Uu][Tt][Ll][Ee][Tt]%s*::%s*([^{}]-)%s*}}", function(name)
            return mctx.outlets and mctx.outlets[name] or ""
        end)
    end
    text = text:gsub("%b{}", function(block)
        if block:match("^{{%s*//") then return "" end
    end)
    text = text:gsub("{{%s*description%s*}}", lit(mctx.description))
        :gsub("{{%s*personality%s*}}", lit(mctx.personality))
        :gsub("{{%s*scenario%s*}}", lit(mctx.scenario))
        :gsub("[\r\n]*{{%s*trim%s*}}[\r\n]*", "")
        :gsub("{{%s*newline%s*}}", "\n")
        :gsub("{{%s*noop%s*}}", "")

    local function split_list(argstr)
        local out, args = {}, tostring(argstr or "")
        if args:find("::", 1, true) then
            local start = 1
            while true do
                local at = args:find("::", start, true)
                out[#out+1] = args:sub(start, at and at-1 or -1)
                if not at then break end
                start = at + 2
            end
        else
            local part, i = {}, 1
            while i <= #args do
                local c = args:sub(i,i)
                if c == "\\" and args:sub(i+1,i+1) == "," then
                    part[#part+1] = ","; i = i + 1
                elseif c == "," then
                    out[#out+1] = table.concat(part):match("^%s*(.-)%s*$"); part = {}
                else part[#part+1] = c end
                i = i + 1
            end
            out[#out+1] = table.concat(part):match("^%s*(.-)%s*$")
        end
        return out
    end

    -- {{random: a::b::c}} - re-rolled every expansion
    text = text:gsub("{{%s*[Rr][Aa][Nn][Dd][Oo][Mm]%s*::?%s*([^}]*)}}", function(args)
        local list = split_list(args)
        if #list == 0 then return "" end
        return list[math.random(1, #list)]
    end)

    -- {{pick: a::b}} - deterministic per pick_seed + args
    local seed_text = text
    text = text:gsub("(){{%s*[Pp][Ii][Cc][Kk]%s*::?%s*([^}]*)}}", function(offset, args)
        local list = split_list(args)
        if #list == 0 then return "" end
        local seed = tostring(mctx.pick_seed or "") .. "|" .. seed_text .. "|" .. offset
        local h = 5381
        for i = 1, #seed do
            h = (h * 33 + seed:byte(i)) % 2147483647
        end
        return list[(h % #list) + 1]
    end)

    -- {{roll: 1d20}} / {{roll: d6}}
    text = text:gsub("{{%s*roll%s*:%s*([^}]*)}}", function(expr)
        local count, sides = tostring(expr):match("(%d*)%s*[dD]%s*(%d+)")
        count = tonumber(count) or 1
        sides = tonumber(sides)
        if not sides or sides <= 0 or count <= 0 or count > 100 then return "" end
        local total = 0
        for _ = 1, count do
            total = total + math.random(1, sides)
        end
        return tostring(total)
    end)

    -- Static substitutions
    local now = os.time()
    local macros = type(mctx.macros) == "table" and mctx.macros or nil
    -- {{summary}} (and its {{memory}} alias): the raw summary, from the
    -- extension macro first (api.prompt.add_macro), then the legacy slot.
    local summary = mctx.summary
    local extension_summary = false
    if (summary == nil or summary == "") and macros and macros.summary ~= nil then
        summary = tostring(macros.summary)
        extension_summary = true
    end
    local function mark_macro(name)
        if mctx.inspection then
            local used = mctx.inspection.expanded_macros
            if used then used[name] = true end
        end
    end
    text = text:gsub("{{%s*char%s*}}", lit(char))
        :gsub("{{%s*charIfNotGroup%s*}}", lit(mctx.group or char))
        :gsub("{{%s*group%s*}}", lit(mctx.group or char))
        :gsub("{{%s*user%s*}}", lit(user))
        :gsub("{{%s*persona%s*}}", lit(mctx.persona))
        :gsub("<BOT>", lit(char))
        :gsub("<USER>", lit(user))
        :gsub("<CHAR>", lit(char))
        :gsub("<CHARIFNOTGROUP>", lit(mctx.group or char))
        :gsub("{{%s*time%s*}}", os.date("%H:%M", now))
        :gsub("{{%s*isotime%s*}}", os.date("%H:%M:%S", now))
        :gsub("{{%s*date%s*}}", os.date("%Y-%m-%d", now))
        :gsub("{{%s*weekday%s*}}", os.date("%A", now))
        :gsub("{{%s*isodate%s*}}", os.date("%Y-%m-%d", now))
        :gsub("{{%s*lastUserMessage%s*}}", lit(mctx.last_user_message))
        :gsub("{{%s*model%s*}}", lit(mctx.model))
        :gsub("{{%s*summary%s*}}", function()
            if extension_summary then mark_macro("summary") end
            return summary or ""
        end)
        :gsub("{{%s*memory%s*}}", function()
            if extension_summary then mark_macro("summary") end
            return summary or ""
        end)
    if text:find("var::", 1, true) then
        text = expand_vars(text, mctx.vars or {})
    end
    -- Extension macros (kt/platform/extensions): {{name}} for anything a prompt_context
    -- hook registered. A name nobody registered stays literal.
    if macros then
        text = text:gsub("{{%s*([%w_]+)%s*}}", function(name)
            local value = macros[name]
            if value == nil then return nil end
            mark_macro(name)
            return tostring(value)
        end)
    end
    return text
end

-- The configured window belongs to the active preset. Extension sessions have
-- their own documented fallback; ordinary conversations may be unbounded.
function Models.context_limits(preset, connection, extension_session)
    preset, connection = preset or {}, connection or {}
    local limit = tonumber(preset.openai_max_context or (extension_session and 8192))
    local reserve = tonumber(preset.max_tokens or (extension_session and (connection.max_tokens or 1024)))
    return limit, reserve
end

-- Enforce the model context window: drop OLDEST history entries until the
-- estimated prompt fits (max_context - max_tokens). Leading system messages and
-- everything marked _keep (preset prompts, card, @depth injections) stay, as do
-- the newest history entry. Returns messages (without the marks), trimmed_flag.
function Models.enforce_context_budget(messages, ctx)
    ctx = ctx or {}
    if ctx.final_user_control then
        messages[#messages+1] = {role="user", content=ctx.final_user_control, _keep=true}
    end
    local trimmed = false
    local removed = 0
    local max_ctx = tonumber(ctx.openai_max_context)
    local budget = max_ctx and max_ctx > 0 and max_ctx - (tonumber(ctx.openai_max_tokens) or 0) or 0
    local total = 0
    if max_ctx and max_ctx > 0 then
        budget = math.max(0, budget)
        for _, m in ipairs(messages) do
            total = total + approx_tokens(m.content)
        end
        local head = 1
        while head <= #messages and messages[head].role == "system" do
            head = head + 1
        end
        local history = 0
        for i = head, #messages do
            if not messages[i]._keep then history = history + 1 end
        end
        local i = head
        while total > budget and history > 1 and i <= #messages do
            if messages[i]._keep then
                i = i + 1
            else
                total = total - approx_tokens(table.remove(messages, i).content)
                history = history - 1
                removed = removed + 1
                trimmed = true
            end
        end
        if total > budget then
            local i = 1
            while total > budget and i <= #messages do
                if messages[i]._example then
                    total = total - approx_tokens(table.remove(messages, i).content)
                    trimmed = true
                else i = i + 1 end
            end
        end
    end
    local continuation
    if ctx.continuation_prefill then
        -- Only an actual history turn can be continued; assistant-role
        -- preset blocks and depth injections must not become the prefill.
        for i = #messages, 1, -1 do
            if messages[i].role == "assistant" and not messages[i]._keep then
                continuation = table.remove(messages, i)
                messages[#messages + 1] = continuation
                break
            end
        end
    end
    for _i, m in ipairs(messages) do
        m._keep, m._example = nil, nil
    end
    if ctx.inspection then
        ctx.inspection.window = max_ctx and max_ctx > 0 and max_ctx or nil
        ctx.inspection.response_reserve = ctx.inspection.window and (tonumber(ctx.openai_max_tokens) or 0) or nil
        ctx.inspection.trimmed = removed
        ctx.inspection.budget = max_ctx and max_ctx > 0 and budget or nil
        ctx.inspection.estimated = total
        ctx.inspection.budget_exceeded = ctx.inspection.budget ~= nil and total > budget
    end
    return messages, trimmed, continuation
end

-- A card's own text for one of the preset's slots; {{original}} keeps the
-- slot's content inside it (SillyTavern card overrides).
local function card_override(card_text, original)
    if type(card_text) ~= "string" or card_text == "" then return nil end
    return (card_text:gsub("{{original}}", function() return original or "" end))
end

local OVERRIDES = { main = "system_prompt", jailbreak = "post_history_instructions" }

-- Build the system prompt for a character (story_string style, ST-compatible)
function Models.build_system_prompt(character, persona_desc)
    local parts = {}

    -- 1. The character's system prompt
    local sys = card_override(character.system_prompt) or ""
    if sys ~= "" then
        table.insert(parts, sys)
    end

    -- 2. Character description
    if character.description and character.description ~= "" then
        table.insert(parts, character.description)
    end

    -- 3. Personality
    if character.personality and character.personality ~= "" then
        table.insert(parts, character.personality)
    end

    -- 4. Scenario
    if character.scenario and character.scenario ~= "" then
        table.insert(parts, character.scenario)
    end

    -- 5. The user's persona
    if persona_desc and persona_desc ~= "" then
        table.insert(parts, "[User Persona: " .. persona_desc .. "]")
    end

    return table.concat(parts, "\n\n")
end

-- Build messages array for the API call.
-- ctx (all optional):
--   note_prompt/note_depth/note_interval/note_position/note_role - Author's Note
--     (SillyTavern chat_metadata keys; position: 0 in-prompt, 1 in-chat @ depth,
--      2 before scenario; role: 0 system, 1 user, 2 assistant)
--   depth_prompt/depth_prompt_depth/depth_prompt_role - character note @ depth
--   lorebook_entries - world info entries to activate (see world_info.lua)
-- === Prompt Manager (ST prompts/prompt_order in presets) ===

-- Card example dialogue as it is sent: one marked block per <START>.
function Models.example_dialogue(text, header)
    header = (type(header) == "string" and header ~= "") and header or "[Example Chat]"
    local blocks = {}
    local source = tostring(text or ""):gsub("<[sS][tT][aA][rR][tT]>", "\1")
    for block in source:gmatch("[^\1]+") do
        block = block:match("^%s*(.-)%s*$")
        if block ~= "" then blocks[#blocks + 1] = header .. "\n" .. block end
    end
    return table.concat(blocks, "\n\n")
end

local function setting(preset, key)
    if type(preset) ~= "table" then return nil end
    if preset[key] ~= nil then return preset[key] end
    return type(preset.st_fields) == "table" and preset.st_fields[key] or nil
end

-- Imported ST examples are named system messages. Preserve an unlabelled
-- block rather than silently dropping a free-form example from an old card.
local function example_messages(character, ctx, mctx)
    local result, slots = {}, ctx.wi_slots or {}
    local function add(content, name)
        if content ~= "" then result[#result+1] = {role="system", content=content, name=name, _example=true} end
    end
    local source = table.concat({slots.example_before or "", character and character.mes_example or "",
        slots.example_after or ""}, "\n<START>\n")
    local groups = source:gsub("<[sS][tT][aA][rR][tT]>", "\1")
    for block in groups:gmatch("[^\1]+") do
        block = Models.expand_macros(block, mctx):match("^%s*(.-)%s*$")
        if block ~= "" then
            local header = setting(ctx.preset, "new_example_chat_prompt")
            add(Models.expand_macros(header == nil and "[Example Chat]" or header, mctx))
            local name, lines
            for line in (block.."\n"):gmatch("(.-)\n") do
                local label, rest = line:match("^([^:]+):%s*(.*)$")
                local next_name = label and ((label == mctx.user and "example_user")
                    or (label == mctx.char and "example_assistant"))
                if next_name then
                    if lines then add(table.concat(lines,"\n"), name) end
                    name, lines = next_name, {mctx.group and line or rest}
                else
                    lines = lines or {}; lines[#lines+1] = line
                end
            end
            if lines then add(table.concat(lines,"\n"), name) end
        end
    end
    return result
end

local function triggered(prompt, trigger)
    local list = prompt.injection_trigger
    if type(list) ~= "table" or #list == 0 then return true end
    for _, kind in ipairs(list) do if kind == trigger then return true end end
    return false
end

local MARKER_CONTENT = {
    chatHistory = true,
    charDescription = function(character) return character and character.description or "" end,
    charPersonality = function(character) return character and character.personality or "" end,
    scenario = function(character) return character and character.scenario or "" end,
    dialogueExamples = function(character, persona_desc, ctx)
        local preset = ctx and ctx.preset
        local header = preset and (preset.new_example_chat_prompt
            or (type(preset.st_fields) == "table" and preset.st_fields.new_example_chat_prompt))
        return Models.example_dialogue(character and character.mes_example, header)
    end,
    personaDescription = function(character, persona_desc) return persona_desc or "" end,
    worldInfoBefore = function(character, persona_desc, ctx) return (ctx and ctx.wi_before) or "" end,
    worldInfoAfter = function(character, persona_desc, ctx) return (ctx and ctx.wi_after) or "" end,
}
Models.MARKERS = MARKER_CONTENT

-- Character Card V3: {{char}} is the nickname when the card has one.
function Models.macro_name(character, fallback)
    if type(character) == "table" then
        if type(character.nickname) == "string" and character.nickname ~= "" then
            return character.nickname
        end
        return character.name or fallback or ""
    end
    return fallback or ""
end

-- Macro expansion context ({{char}}/{{user}}/{{random}}...). Applied to prompt
-- scaffolding only - never to the user's own history.
local function macro_context(character, persona_desc, ctx)
    ctx = ctx or {}
    -- One store per build, so a preset's prompts see each other's variables.
    ctx.variables = ctx.variables or {}
    return {
        static_preview = ctx.static_preview,
        vars = ctx.variables,
        outlets = ctx.wi_slots and ctx.wi_slots.outlets,
        last_user_message = ctx.last_user_message,
        char = Models.macro_name(character),
        user = ctx.user_name or "",
        -- Kept even when the description is placed elsewhere or not sent.
        persona = (ctx and ctx.persona_text) or persona_desc or "",
        group = ctx.group,
        description = type(character) == "table" and character.description or "",
        personality = type(character) == "table" and character.personality or "",
        scenario = type(character) == "table" and character.scenario or "",
        model = ctx.model or (ctx.preset and ctx.preset.model_id) or "",
        pick_seed = tostring(ctx.pick_seed or ""),
        -- {{summary}}: legacy slot for the memory summary. Extensions use
        -- api.prompt.add_macro("summary", ...), which lands in mctx.macros.
        summary = ctx.memory_text or "",
        -- Extension macros (kt/platform/extensions): name -> value, expanded after the
        -- built-ins so a registered name always wins over a literal.
        macros = type(ctx.macros) == "table" and ctx.macros or nil,
        inspection = ctx.inspection,
    }
end

-- Resolve the preset's prompt_order into a message sequence.
-- Returns sequence = { {role, content} | {marker="chatHistory"} }, injections.
function Models.resolve_prompt_order(preset, character, persona_desc, ctx)
    if type(preset) ~= "table" or type(preset.prompts) ~= "table" then
        return nil
    end
    local order_list
    if type(preset.prompt_order) == "table" then
        for _, po in ipairs(preset.prompt_order) do
            if tonumber(po.character_id) == 100001 and type(po.order) == "table" then
                order_list = po.order
                break
            end
        end
        if not order_list then
            for _, po in ipairs(preset.prompt_order) do
                if tonumber(po.character_id) == 100000 and type(po.order) == "table" then
                    order_list = po.order
                    break
                end
            end
        end
    end
    if not order_list then
        return nil
    end

    local by_id = {}
    for _, p in ipairs(preset.prompts) do
        if type(p) == "table" and type(p.identifier) == "string" then
            by_id[p.identifier] = p
        end
    end

    local mctx = macro_context(character, persona_desc, ctx)
    local sequence = {}
    local injections = {}
    for _, item in ipairs(order_list) do
        if item.enabled ~= false then
            local p = by_id[item.identifier]
            if p and triggered(p, ctx and ctx.trigger or "normal") then
                local id = item.identifier
                if id == "chatHistory" and p.marker then
                    sequence[#sequence + 1] = { marker = id }
                elseif id == "dialogueExamples" and p.marker and tonumber(p.injection_position) ~= 1 then
                    for _, example in ipairs(example_messages(character, ctx or {}, mctx)) do
                        sequence[#sequence+1] = example
                    end
                else
                    local text = type(p.content) == "string" and p.content or ""
                    if p.marker and MARKER_CONTENT[id] then
                        text = MARKER_CONTENT[id](character, persona_desc, ctx)
                        if text ~= "" then
                            if id == "scenario" or id == "charPersonality" then
                                local format = setting(preset, id == "scenario" and "scenario_format" or "personality_format")
                                if format and format ~= "" then text = format end
                            elseif id == "worldInfoBefore" or id == "worldInfoAfter" then
                                local format = setting(preset, "wi_format")
                                if format and format:match("%S") then
                                    text = format:gsub("{0}", function() return text end)
                                end
                            end
                        end
                    else
                        local field = OVERRIDES[id]
                        if field and not p.forbid_overrides then
                            text = card_override(character and character[field], text) or text
                        end
                    end
                    local content = Models.expand_macros(text, mctx)
                    if content ~= "" then
                        local entry = { role = p.role or "system", content = content }
                        if tonumber(p.injection_position) == 1 then
                            entry.depth = tonumber(p.injection_depth) or 4
                            entry.order = tonumber(p.injection_order) or 100
                            injections[#injections + 1] = entry
                        else
                            sequence[#sequence + 1] = entry
                        end
                    end
                end
            end
        end
    end
    return sequence, injections
end

-- The visible history as it is sent: prompt-side regex scripts applied, each
-- message by its role and its distance from the newest one.
local function prompt_history(character, persona_desc, chat_messages, ctx)
    local history = {}
    for _i, msg in ipairs(chat_messages or {}) do
        if msg.role ~= "system" and msg.hidden ~= true then
            history[#history + 1] = {
                role = msg.role or "user",
                content = msg.content or "",
                name = type(msg.name) == "string" and msg.name ~= "" and msg.name or nil,
                image = msg.image,
            }
        end
    end
    if ctx.regex_scripts and #ctx.regex_scripts > 0 then
        local RE = require("kt/domain/regex_engine")
        local mctx = macro_context(character, persona_desc, ctx)
        local function macros(text) return Models.expand_macros(text, mctx) end
        for i, entry in ipairs(history) do
            entry.content = RE.apply(entry.content, ctx.regex_scripts, "prompt",
                { role = entry.role, depth = #history - i, macros = macros })
        end
    end
    return history
end

-- All depths refer to the original history. Never measure subsequent
-- insertions against an array already containing the previous ones.
local function inject_history(history, injections)
    local groups, roles = {}, { assistant = 1, user = 2, system = 3 }
    for i, inj in ipairs(injections) do
        inj._index = i
        inj.order = inj.order or 100
        inj.depth = math.max(0, math.floor(inj.depth or 4))
    end
    table.sort(injections, function(a, b)
        if a.depth ~= b.depth then return a.depth > b.depth end
        if a.order ~= b.order then return a.order < b.order end
        if a.role ~= b.role then return (roles[a.role] or 3) < (roles[b.role] or 3) end
        return a._index < b._index
    end)
    for _, inj in ipairs(injections) do
        local last = groups[#groups]
        if last and last.depth == inj.depth and last.order == inj.order and last.role == inj.role then
            last.content = last.content .. "\n" .. inj.content
        else
            groups[#groups + 1] = { depth = inj.depth, order = inj.order,
                role = inj.role, content = inj.content }
        end
    end
    for i, group in ipairs(groups) do
        local pos = math.max(0, #history - (i - 1) - group.depth) + i
        table.insert(history, pos, { role = group.role, content = group.content, _keep = true })
    end
end

Models.inject_history = inject_history

local function author_note(ctx, chat, mctx)
    local interval = tonumber(ctx.note_interval) or 1
    if interval <= 0 then return "" end
    if interval ~= 1 then
        local users = 0
        for _, m in ipairs(chat or {}) do
            if m.role == "user" and not m.hidden then users = users + 1 end
        end
        if users == 0 or users % interval ~= 0 then return "" end
    end
    local slots, parts = ctx.wi_slots or {}, {}
    for _, text in ipairs({slots.note_before or "", ctx.note_prompt or "", slots.note_after or ""}) do
        if text ~= "" then parts[#parts+1] = text end
    end
    return Models.expand_macros(table.concat(parts, "\n"), mctx)
end

function Models.build_messages(character, persona_desc, chat_messages, ctx)
    ctx = ctx or {}
    local messages = {}
    ctx.last_user_message = nil
    for i = #(chat_messages or {}), 1, -1 do
        local m = chat_messages[i]
        if m.role == "user" and not m.hidden then ctx.last_user_message = m.content; break end
    end
    local mctx = macro_context(character, persona_desc, ctx)

    -- Accept ST numeric roles (0/1/2) or plain strings
    local function norm_role(r, default)
        if r == "user" or r == "assistant" or r == "system" then return r end
        if r == 1 then return "user" end
        if r == 2 then return "assistant" end
        return default or "system"
    end

    -- Prompt Manager path: the preset's prompts/prompt_order defines the layout
    if ctx.preset then
        local sequence, prompt_injections = Models.resolve_prompt_order(ctx.preset, character, persona_desc, ctx)
        if sequence then
            local history = prompt_history(character, persona_desc, chat_messages, ctx)
            if ctx.new_chat_starter and not setting(ctx.preset, ctx.group and "new_group_chat_prompt" or "new_chat_prompt") then
                table.insert(history, { role = "user", content = "[Start a new Chat]" })
            end

            -- @depth injections: prompt manager + Author's Note + depth prompt + WI
            local injections = {}
            for _, inj in ipairs(prompt_injections or {}) do
                table.insert(injections, inj)
            end
            local note = author_note(ctx, chat_messages, mctx)
            local note_position = tonumber(ctx.note_position) or 1
            if note ~= "" and note_position == 2 then
                table.insert(sequence, 1, { role = "system", content = "[Author's Note: " .. note .. "]" })
            elseif note ~= "" and note_position == 0 then
                -- "In prompt": the last thing before the history.
                local at = #sequence + 1
                for i, item in ipairs(sequence) do
                    if item.marker == "chatHistory" then at = i break end
                end
                table.insert(sequence, at, { role = "system", content = note })
            end
            if note ~= "" and note_position == 1 then
                table.insert(injections, {
                    content = note, depth = tonumber(ctx.note_depth) or 4,
                    role = norm_role(tonumber(ctx.note_role), "system"),
                })
            end
            if ctx.depth_prompt and ctx.depth_prompt ~= "" then
                table.insert(injections, {
                    content = Models.expand_macros(ctx.depth_prompt, mctx),
                    depth = tonumber(ctx.depth_prompt_depth) or 4,
                    role = norm_role(ctx.depth_prompt_role, "system"),
                })
            end
            for i, inj in ipairs(type(ctx.wi_injections) == "table" and ctx.wi_injections or {}) do
                if type(inj.content) == "string" and inj.content ~= "" then
                    table.insert(injections, {
                        content = Models.expand_macros(inj.content, mctx),
                        depth = tonumber(inj.depth) or 4,
                        role = norm_role(inj.role, "system"),
                        _ord = i,
                    })
                end
            end
            -- Memory summary: "prompt" rides at the top of the
            -- history (right after the prompt block - ST's IN_PROMPT), "depth"
            -- is an ordinary @depth injection. The helper is shared with the
            -- legacy path below so both layouts behave the same.
            local mem_inj = memory_injection(ctx)
            if mem_inj then table.insert(injections, mem_inj) end
            -- Extension prompt blocks (kt/platform/extensions): "prompt" rides at the
            -- top of the history (right after the prompt block), anything
            -- else is an ordinary @depth injection.
            for ext_i, block in ipairs(type(ctx.injections) == "table" and ctx.injections or {}) do
                if type(block.content) == "string" and block.content ~= "" then
                    table.insert(injections, {
                        content = block.content,
                        depth = block.position == "prompt" and PROMPT_TOP_DEPTH
                            or (tonumber(block.depth) or 4),
                        role = norm_role(tonumber(block.role), "system"),
                        _ord = ext_i,
                    })
                end
            end

            local history_done = false
            for _, item in ipairs(sequence) do
                if item.marker == "chatHistory" and not history_done then
                    history_done = true
                    inject_history(history, injections)
                    local header = setting(ctx.preset, ctx.group and "new_group_chat_prompt" or "new_chat_prompt")
                    if type(header) == "string" and header ~= "" then
                        messages[#messages + 1] = { role = "system", content = Models.expand_macros(header, mctx), _keep = true }
                    end
                    for _, h in ipairs(history) do
                        table.insert(messages, h)
                    end
                elseif not item.marker then
                    table.insert(messages, { role = item.role, content = item.content, name = item.name, _example = item._example, _keep = true })
                end
            end
            return Models.enforce_context_budget(messages, ctx)
        end
    end

    -- System prompt (story_string style, ST-compatible)
    local sys_prompt = Models.expand_macros(Models.build_system_prompt(character, persona_desc), mctx)

    -- Author's Note with position "in prompt" (0) / "before scenario" (2):
    -- folded into the system message. Position 1 (default) is injected in-chat.
    local note_in_chat = true
    local note_text = author_note(ctx, chat_messages, mctx)
    if note_text and note_text ~= "" then
        local pos = tonumber(ctx.note_position) or 1
        if pos == 0 then
            sys_prompt = sys_prompt ~= "" and (sys_prompt .. "\n\n" .. note_text) or note_text
            note_in_chat = false
        elseif pos == 2 then
            local prefix = "[Author's Note: " .. note_text .. "]"
            sys_prompt = sys_prompt ~= "" and (prefix .. "\n\n" .. sys_prompt) or prefix
            note_in_chat = false
        end
    end

    -- Memory summary: "prompt" folds into the system block (the
    -- summary belongs with the story string), "depth" goes in-chat below.
    local mem_inj = memory_injection(ctx)
    if mem_inj and mem_inj.depth >= PROMPT_TOP_DEPTH then
        sys_prompt = (sys_prompt ~= "" and (sys_prompt .. "\n\n" .. mem_inj.content))
            or mem_inj.content
        mem_inj = nil
    end

    -- Extension prompt blocks (kt/platform/extensions): the same layout as the preset
    -- path above - "prompt" = top of the history, "depth" = @depth.
    local ext_injections = {}
    for ext_i, block in ipairs(type(ctx.injections) == "table" and ctx.injections or {}) do
        if type(block.content) == "string" and block.content ~= "" then
            ext_injections[#ext_injections + 1] = {
                depth = block.position == "prompt" and PROMPT_TOP_DEPTH
                    or (tonumber(block.depth) or 4),
                role = norm_role(tonumber(block.role), "system"),
                content = block.content,
                _ord = ext_i,
            }
        end
    end

    if sys_prompt ~= "" then
        table.insert(messages, { role = "system", content = sys_prompt })
    end
    for _, example in ipairs(example_messages(character, ctx, mctx)) do
        table.insert(messages, example)
    end

    -- In-chat injections (@ depth from the end of history)
    local injections = {}
    if mem_inj then
        table.insert(injections, mem_inj)
    end
    for _i, inj in ipairs(ext_injections) do
        table.insert(injections, inj)
    end
    if note_in_chat and note_text and note_text ~= "" then
        table.insert(injections, {
            depth = tonumber(ctx.note_depth) or 4,
            role = norm_role(tonumber(ctx.note_role), "system"),
            content = note_text,
        })
    end
    if ctx.depth_prompt and ctx.depth_prompt ~= "" then
        table.insert(injections, {
            depth = tonumber(ctx.depth_prompt_depth) or 4,
            role = norm_role(ctx.depth_prompt_role, "system"),
            content = Models.expand_macros(ctx.depth_prompt, mctx),
        })
    end
    -- World Info @depth injections (already scanned by world_info.lua)
    for _, inj in ipairs(type(ctx.wi_injections) == "table" and ctx.wi_injections or {}) do
        if type(inj.content) == "string" and inj.content ~= "" then
            table.insert(injections, {
                depth = tonumber(inj.depth) or 4,
                role = norm_role(inj.role, "system"),
                content = Models.expand_macros(inj.content, mctx),
            })
        end
    end

    -- World Info entries (activated by world_info.scan) - before/after the
    -- system prompt and @depth injections are already resolved by the scanner.
    if type(ctx.wi_before) == "string" and ctx.wi_before ~= "" then
        table.insert(messages, { role = "system", content = Models.expand_macros(ctx.wi_before, mctx) })
    end
    if type(ctx.wi_after) == "string" and ctx.wi_after ~= "" then
        table.insert(messages, { role = "system", content = Models.expand_macros(ctx.wi_after, mctx) })
    end

    -- Chat history (hidden/system messages are skipped - SillyTavern is_system)
    local history = prompt_history(character, persona_desc, chat_messages, ctx)
    if ctx.new_chat_starter then
        table.insert(history, { role = "user", content = "[Start a new Chat]" })
    end

    inject_history(history, injections)

    for _, entry in ipairs(history) do
        table.insert(messages, entry)
    end
    local after = card_override(character.post_history_instructions)
    if after then
        table.insert(messages, { role = "system",
            content = Models.expand_macros(after, mctx), _keep = true })
    end

    return Models.enforce_context_budget(messages, ctx)
end

-- Shape a copy of the prompt for endpoints with restricted roles. Merging
-- removes message names, so preserve them in the text. When a merged turn
-- contains attachments, keep its individual text/image boundaries as well.
function Models.post_process_messages(messages, mode)
    local single = mode == "single_user"
    local strict = mode == "semi_strict" or mode == "strict"
    if not single and not strict and mode ~= "merge" then return messages end
    local out = {}
    for _, m in ipairs(messages or {}) do
        local role, text = m.role or "user", m.content or ""
        if type(text) ~= "string" then text = "" end
        if role ~= "system" and m.name and m.name ~= "" then
            local prefix = m.name .. ": "
            if text:sub(1, #prefix) ~= prefix then text = prefix .. text end
        end
        if single or (strict and role == "system" and #out > 0 and out[#out].role ~= "system") then role = "user" end
        local last = out[#out]
        if last and last.role == role then
            if last.images or m.images then
                last.media_turns = last.media_turns or { { content = last.content, images = last.images } }
                last.media_turns[#last.media_turns + 1] = { content = text, images = m.images }
            end
            if m.images then
                local images = {}
                for _, img in ipairs(last.images or {}) do images[#images + 1] = img end
                for _, img in ipairs(m.images) do images[#images + 1] = img end
                last.images = images
            end
            if text ~= "" then last.content = last.content == "" and text or last.content .. "\n\n" .. text end
        else
            out[#out + 1] = { role = role, content = text, images = m.images }
        end
    end
    if #out == 0 then out[1] = { role = "user", content = "[Start a new chat]" } end
    if mode == "strict" then
        local at = out[1].role == "system" and 2 or 1
        if not out[at] or out[at].role ~= "user" then
            table.insert(out, at, { role = "user", content = "[Start a new chat]" })
        end
    end
    return out
end

-- Normalize a message for the swipes data model (SillyTavern-compatible).
-- Assistant messages carry:
--   swipes[]  → all alternate responses (including the active one)
--   swipe_id  → 1-based index of the active response
-- Legacy messages (no swipes) are upgraded in place.
-- Older internal-format JSONL masked a hidden turn as a system message.
-- A recorded pre-hide role is authoritative; never guess a narrator's role.
local function stored_role(msg)
    if msg.role == "system" and msg.hidden == true
        and (msg._orig_role == "user" or msg._orig_role == "assistant") then
        return msg._orig_role
    end
    return msg.role
end

function Models.normalize_message(msg)
    if type(msg) ~= "table" then
        return msg
    end
    -- SillyTavern schema detection (mes/is_user present) → convert
    if msg.mes ~= nil or msg.is_user ~= nil then
        return Models.from_st_message(msg)
    end
    msg.role = stored_role(msg)
    if msg.role ~= "assistant" then
        return msg
    end
    if type(msg.swipes) ~= "table" then
        msg.swipes = {}
    end
    if #msg.swipes == 0 and type(msg.content) == "string" and msg.content ~= "" then
        msg.swipes = { msg.content }
    end
    if not msg.swipe_id or msg.swipe_id < 1 or msg.swipe_id > #msg.swipes then
        msg.swipe_id = #msg.swipes > 0 and 1 or 0
    end
    if #msg.swipes > 0 then
        msg.content = msg.swipes[msg.swipe_id] or msg.swipes[1]
    end
    return msg
end

-- === SillyTavern on-disk schema (chats) ===
--
-- The .jsonl files we write are byte-compatible with SillyTavern:
--   line 1  → header: { chat_metadata: {...}, user_name: "unused", character_name: "unused" }
--   lines 2+ → messages: { name, mes, is_user, is_system, send_date, swipes[],
--              swipe_id (0-based), swipe_info[], extra, gen_started/gen_finished }
-- This lets chats be exchanged 1:1 with SillyTavern (export = raw file copy).

-- Convert an internal message to the ST on-disk schema. Only ST fields are
-- emitted (never role/content). Unknown ST fields from an imported message are
-- preserved via the `_st` snapshot.
function Models.to_st_message(msg)
    if type(msg) ~= "table" then
        return msg
    end
    local st = {}
    if type(msg._st) == "table" then
        for k, v in pairs(msg._st) do
            st[k] = v
        end
    end

    -- Canonical fields are always recomputed from the internal model.
    -- ST uses is_system as the hidden flag, so is_user must keep reflecting
    -- the REAL role even while hidden; kt_orig_role (private, tolerated by
    -- ST as an unknown key) preserves the exact pre-hide role losslessly.
    st.mes = msg.content or ""
    if msg.hidden == true then
        local role = stored_role(msg)
        st.is_user = role == "user"
        st.is_system = true
        st.kt_orig_role = role
    else
        st.is_user = (msg.role == "user")
        st.is_system = (msg.role == "system")
        st.kt_orig_role = nil
    end
    if type(msg.name) == "string" and msg.name ~= "" then
        st.name = msg.name
    end
    if type(msg.send_date) == "number" then
        st.send_date = msg.send_date
    end

    -- extra: unknown keys come from the snapshot; reasoning and the message
    -- id are owned by the internal model. Copied, so the snapshot stays as read.
    local extra = {}
    -- Once decoded, msg.extra is the editable copy of ST's extras. Use it
    -- as a whole (including deletions), not a merge with a stale snapshot.
    local source_extra = type(msg.extra) == "table" and msg.extra or st.extra
    if type(source_extra) == "table" then
        for k, v in pairs(source_extra) do extra[k] = v end
    end
    extra.reasoning = (type(msg.reasoning) == "string" and msg.reasoning ~= "") and msg.reasoning or nil
    msg.id = msg.id or require("kt/files/chat_repo").new_id()
    extra.kt_id = msg.id
    extra.kt_gen_ms, extra.kt_completion_tokens = msg.gen_ms, msg.completion_tokens
    extra.image = msg.image
    st.extra = extra
    -- Who spoke, in the fields SillyTavern uses for group chats.
    if msg.speaker_id then
        st.original_avatar = msg.speaker_id
    end

    if type(msg.swipes) == "table" and #msg.swipes > 0 then
        st.swipes = msg.swipes
        st.swipe_id = (tonumber(msg.swipe_id) or 1) - 1
        if st.swipe_id < 0 then
            st.swipe_id = 0
        end
        -- `content` mirrors the active swipe; if an edit changed only content,
        -- content wins. A reply being regenerated is the exception: its
        -- content is the half-written text and the swipes are the originals.
        local active = st.swipe_id + 1
        if not (msg.is_streaming or msg._streaming_reuse) and type(msg.content) == "string"
            and st.swipes[active] and st.swipes[active] ~= msg.content then
            st.swipes[active] = msg.content
        end
    else
        st.swipes = nil
        st.swipe_id = nil
    end

    -- Keep swipe_info aligned with the swipe count WITHOUT discarding the
    -- existing per-swipe metadata (gen_started/gen_finished snapshots from ST).
    -- Sources, in order: the disk snapshot, then a live msg.swipe_info field.
    if type(st.swipes) == "table" then
        local src
        if type(st.swipe_info) == "table" then
            src = st.swipe_info
        elseif type(msg.swipe_info) == "table" then
            src = msg.swipe_info
        end
        local info = type(src) == "table" and src or {}
        for i = #info + 1, #st.swipes do
            info[i] = { send_date = st.send_date or os.time() }
        end
        for i = #st.swipes + 1, #info do
            info[i] = nil
        end
        local own = {}
        for i, entry in ipairs(info) do
            local copy, entry_extra = {}, {}
            for k, v in pairs(type(entry) == "table" and entry or {}) do copy[k] = v end
            for k, v in pairs(type(copy.extra) == "table" and copy.extra or {}) do entry_extra[k] = v end
            local reasoning = msg.swipe_reasoning and msg.swipe_reasoning[i]
            if i == st.swipe_id + 1 and not (msg.is_streaming or msg._streaming_reuse) then
                reasoning = extra.reasoning
                entry_extra.reasoning = reasoning
            elseif msg.swipe_reasoning then
                entry_extra.reasoning = reasoning
            end
            -- ST restores these fields from each swipe's extra table. Keep
            -- the active snapshot in sync, including explicit removal.
            if i == st.swipe_id + 1 and not (msg.is_streaming or msg._streaming_reuse) then
                entry_extra.kt_gen_ms, entry_extra.kt_completion_tokens = msg.gen_ms, msg.completion_tokens
                entry_extra.display_text = extra.display_text
                entry_extra.reasoning_display_text = extra.reasoning_display_text
            end
            if next(entry_extra) or copy.extra then copy.extra = entry_extra end
            own[i] = copy
        end
        st.swipe_info = own
    end

    return st
end

-- Move a message to another of its swipes' reasoning: `from` is the swipe the
-- current msg.reasoning belongs to, `to` the one being shown.
function Models.switch_reasoning(msg, from, to)
    msg.swipe_reasoning = msg.swipe_reasoning or {}
    if from then msg.swipe_reasoning[from] = msg.reasoning end
    msg.reasoning = msg.swipe_reasoning[to]
end

-- ST's display-only text is scoped to the source of the current swipe.
-- This belongs to the message model, even when the Translator is disabled.
local display_fields = { "display_text", "reasoning_display_text" }

function Models.clear_display_text(msg)
    if type(msg.extra) ~= "table" then return end
    for _, key in ipairs(display_fields) do msg.extra[key] = nil end
end

-- A swipe's stored metadata. The active message also has top-level extra.
function Models.swipe_extra(msg, index)
    if type(msg) ~= "table" then return end
    local info = type(msg._st) == "table" and msg._st.swipe_info or msg.swipe_info
    local entry = type(info) == "table" and info[index]
    if type(entry) == "table" and type(entry.extra) == "table" then return entry.extra end
end

function Models.switch_display_text(msg, from, to)
    if from == to then return end
    msg.extra = type(msg.extra) == "table" and msg.extra or {}
    msg._st = type(msg._st) == "table" and msg._st or {}
    local info = msg._st.swipe_info or msg.swipe_info
    if type(info) ~= "table" then info = {} end
    msg._st.swipe_info = info
    if from and from >= 1 then
        for i = 1, from - 1 do
            if type(info[i]) ~= "table" then info[i] = {} end
        end
        info[from] = type(info[from]) == "table" and info[from] or {}
        local item = info[from]
        item.extra = type(item.extra) == "table" and item.extra or {}
        item.extra.kt_gen_ms, item.extra.kt_completion_tokens = msg.gen_ms, msg.completion_tokens
        for _, key in ipairs(display_fields) do item.extra[key] = msg.extra[key] end
    end
    local target = type(info[to]) == "table" and info[to].extra
    msg.gen_ms = type(target) == "table" and tonumber(target.kt_gen_ms) or nil
    msg.completion_tokens = type(target) == "table" and tonumber(target.kt_completion_tokens) or nil
    for _, key in ipairs(display_fields) do
        msg.extra[key] = type(target) == "table" and target[key] or nil
    end
end

-- Convert an ST message to the internal model (role/content, 1-based swipe_id).
-- A `_st` snapshot keeps the original ST fields so unknown keys survive a round-trip.
function Models.from_st_message(st)
    if type(st) ~= "table" then
        return st
    end
    -- Internal/legacy message (no ST markers) → just normalize
    if st.mes == nil and st.is_user == nil then
        return Models.normalize_message(st)
    end

    local swipes = {}
    if type(st.swipes) == "table" then
        for _, s in ipairs(st.swipes) do
            if type(s) == "string" then
                table.insert(swipes, s)
            end
        end
    end
    local content = st.mes or ""
    if #swipes == 0 and content ~= "" then
        swipes = { content }
    end

    local hidden = st.is_system == true
    local role
    if hidden and type(st.kt_orig_role) == "string" then
        -- Our own marker: exact pre-hide role.
        role = st.kt_orig_role
    elseif st.is_user == true then
        role = "user"
    elseif hidden then
        -- Imported ST file (no kt_orig_role): a hidden assistant/user keeps
        -- its character name; genuine system/narrator lines have none or
        -- "System". Legacy KOTavern files masked is_user on hidden messages,
        -- so the name heuristic is the best available signal.
        role = (type(st.name) == "string" and st.name ~= "" and st.name ~= "System") and "assistant" or "system"
    else
        role = "assistant"
    end
    local swipe_id = (tonumber(st.swipe_id) or 0) + 1
    if swipe_id < 1 or swipe_id > #swipes then
        swipe_id = #swipes > 0 and 1 or 0
    end

    local msg = {
        role = role,
        content = (#swipes > 0 and (swipes[swipe_id] or swipes[1])) or content,
        name = type(st.name) == "string" and st.name or nil,
        send_date = type(st.send_date) == "number" and st.send_date or nil,
        swipes = swipes,
        swipe_id = swipe_id,
    }
    if hidden then
        msg.hidden = true
    end
    if type(st.original_avatar) == "string" then
        msg.speaker_id = st.original_avatar
    end

    -- Snapshot for round-trip: everything except the canonical ST fields
    local _st = {}
    for k, v in pairs(st) do
        if k ~= "mes" and k ~= "is_user" and k ~= "is_system"
            and k ~= "swipes" and k ~= "swipe_id" then
            _st[k] = v
        end
    end
    msg._st = _st
    if type(_st.swipe_info) == "table" then
        for i, entry in ipairs(_st.swipe_info) do
            local reasoning = type(entry) == "table" and type(entry.extra) == "table" and entry.extra.reasoning
            if type(reasoning) == "string" and reasoning ~= "" then
                msg.swipe_reasoning = msg.swipe_reasoning or {}
                msg.swipe_reasoning[i] = reasoning
            end
        end
    end
    -- Surface the stored reasoning and id; both are rewritten from `msg`.
    local snap_extra = type(_st.extra) == "table" and _st.extra or nil
    if snap_extra then
        msg.gen_ms = tonumber(snap_extra.kt_gen_ms)
        msg.completion_tokens = tonumber(snap_extra.kt_completion_tokens)
        msg.extra = {}
        -- The public extras and private import snapshot need not share a
        -- table. Canonical fields below remain owned by the message model.
        for k, v in pairs(snap_extra) do
            if k ~= "reasoning" and k ~= "kt_id" and k ~= "image" then
                msg.extra[k] = v
            end
        end
        if type(snap_extra.reasoning) == "string" and snap_extra.reasoning ~= "" then
            msg.reasoning = snap_extra.reasoning
        end
        if type(snap_extra.image) == "string" then
            msg.image = snap_extra.image
        end
        if type(snap_extra.kt_id) == "string" then
            msg.id = snap_extra.kt_id
        end
        -- A malformed/imported line can disagree with its active swipe.
        -- Top-level display text then has ambiguous provenance; only a
        -- display field explicitly attached to the selected swipe is safe.
        if msg.content ~= content then
            local info = type(_st.swipe_info) == "table" and _st.swipe_info[swipe_id]
            local active_extra = type(info) == "table" and info.extra
            for _, key in ipairs(display_fields) do
                msg.extra[key] = type(active_extra) == "table" and active_extra[key] or nil
            end
        end
    end
    return msg
end

-- Wrap chat metadata into the ST header line. ST writes user_name/character_name
-- as fixed "unused" for backward compatibility.
function Models.to_st_header(chat_metadata)
    return {
        chat_metadata = chat_metadata or {},
        user_name = "unused",
        character_name = "unused",
    }
end

-- Extract chat metadata from a header (ST or legacy).
function Models.from_st_header(header)
    if type(header) ~= "table" then
        return {}
    end
    if type(header.chat_metadata) == "table" then
        return header.chat_metadata
    end
    return header
end

-- === Search ===
-- A message as the reader sees it, on one line.
function Models.visible_text(text)
    text = tostring(text or ""):gsub("<!%-%-.-%-%->", " ")
    for _i, block in ipairs({ "<br[^<>]->", "</p>", "</div>", "</li>", "</tr>" }) do
        text = text:gsub(block, " ")
    end
    text = text:gsub("</?%a[^<>]->", ""):gsub("%*+", "")
    return (text:gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))
end

-- Lower case for ASCII and the accented Latin-1 letters (É → é); the byte
-- length does not change, so offsets still apply to the original.
local function fold(text)
    return (text:lower():gsub("\195([\128-\158])", function(c)
        if c ~= "\151" then return "\195" .. string.char(c:byte() + 32) end
    end))
end

-- Moves a cut position back to the first byte of its character.
local function char_start(text, at)
    while at > 1 and (text:byte(at) or 0) >= 128 and text:byte(at) < 192 do at = at - 1 end
    return at
end

-- Messages containing `query`, newest first: { index, name, role, snippet }.
function Models.search(messages, query, limit)
    local needle = fold(Models.visible_text(query))
    local found = {}
    if needle == "" then return found end
    for i = #(messages or {}), 1, -1 do
        local msg = messages[i]
        local text = Models.visible_text(msg.content)
        local from, to = fold(text):find(needle, 1, true)
        if from then
            -- A little context before the match, from a word boundary.
            local first = char_start(text, math.max(1, from - 18))
            if first > 1 then
                local space = text:find(" ", first - 1, true)
                if space and space < from then first = space + 1 end
            end
            local after = char_start(text, math.min(#text + 1, to + 50))
            found[#found + 1] = { index = i, name = msg.name, role = msg.role,
                snippet = (first > 1 and "…" or "") .. text:sub(first, after - 1)
                    .. (after <= #text and "…" or "") }
            if #found >= (limit or 40) then break end
        end
    end
    return found
end

return Models
