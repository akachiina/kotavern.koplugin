-- Turns what the app gathered into the request the model sees. Pure: no screen,
-- no disk. `spec` fields:
--   character          card of whoever speaks now
--   cast               participants, when there is more than the speaker
--   persona            persona description
--   history            messages up to the reply being asked for
--   context            note, lorebook, preset... (see kt/domain/models)
--   transform(messages) interceptor over the finished request
--   start_reply_with   text the model should continue from
--   instruction        final system line (continue nudge, impersonation)
--   continuation_prefill   preserve final history assistant turn as partial text
-- Returns messages, trimmed (history was cut to fit the context).
local Models = require("kt/domain/models")

local PromptBuilder = {}

local function group_names(cast)
    local names = {}
    for _i, p in ipairs(cast or {}) do
        if p.kind ~= "user" and p.name then names[#names + 1] = p.name end
    end
    return #names > 1 and table.concat(names, ", ") or nil
end

local function prefill(messages, text)
    local last = messages[#messages]
    if last.role == "assistant" and type(last.content) == "string" then
        if last.content:sub(-#text) ~= text then last.content = last.content .. text end
    else
        messages[#messages + 1] = { role = "assistant", content = text }
    end
end

function PromptBuilder.build(spec)
    local context = spec.context or {}
    context.group = group_names(spec.cast)
    context.continuation_prefill = spec.continuation_prefill
    local messages, trimmed, continuation = Models.build_messages(spec.character, spec.persona, spec.history, context)

    -- Interceptor: may add, drop or rewrite entries.
    if spec.transform then
        local replaced = spec.transform(messages)
        if type(replaced) == "table" and #replaced > 0 then messages = replaced end
    end

    -- ST start_reply_with: a partial assistant turn the model continues from
    -- (local OpenAI-compatible servers; the official API ignores it).
    local srw = spec.start_reply_with
    if not spec.continuation_prefill and type(srw) == "string" and srw ~= "" and #messages > 0 then
        -- The last entry may be the history's own table: copy before editing.
        local last = messages[#messages]
        local copy = {}
        for k, v in pairs(last) do copy[k] = v end
        messages[#messages] = copy
        prefill(messages, srw)
    end
    if type(spec.instruction) == "string" and spec.instruction ~= "" then
        local name = Models.macro_name(spec.character)
        messages[#messages + 1] = { role = "system", content = Models.expand_macros(spec.instruction, {
            char = name,
            user = context.user_name or "You",
            model = context.model or context.preset and context.preset.model_id or spec.model or "",
            pick_seed = context.pick_seed,
            group = context.group,
            vars = context.variables,
            persona = context.persona_text or spec.persona or "",
        }) }
    end

    if continuation then
        -- Post-history constraints must precede the unfinished assistant
        -- turn so a completion adapter can resume the original text.
        for i = #messages, 1, -1 do
            if messages[i] == continuation then
                local partial = table.remove(messages, i)
                messages[#messages + 1] = partial
                break
            end
        end
    end

    local trace = context.inspection
    if trace and trace.budget then
        local estimate = 0
        for _, message in ipairs(messages) do
            estimate = estimate + math.ceil(#tostring(message.content or "") / 4)
        end
        trace.estimated, trace.budget_exceeded = estimate, estimate > trace.budget
    end
    return messages, trimmed
end

return PromptBuilder
