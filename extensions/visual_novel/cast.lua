-- A reading-position-specific cast built only from public participant and
-- message snapshots. No asset lookups, persistence, or host state here.
local Cast = {}

local function valid(participant)
    return type(participant) == "table" and type(participant.id) == "string"
        and participant.id ~= "" and (participant.role == "user" or participant.role == "assistant")
end

-- Stable speaker identity wins. A unique name supports older imported
-- messages, but never guess between two characters with the same name.
function Cast.speaker(participants, message)
    if type(message) ~= "table" then
        return nil
    end
    if message.role == "user" then
        for _, member in ipairs(participants or {}) do
            if valid(member) and member.role == "user" then return member.id end
        end
        return nil
    end
    if message.role ~= "assistant" then return nil end
    local exact, only, active, count, names, actives
    count, names, actives = 0, 0, 0
    for _, member in ipairs(participants or {}) do
        if valid(member) and member.role == "assistant" then
            if message.speaker_id and message.speaker_id == member.id then return member.id end
            count, only = count + 1, member.id
            if type(message.name) == "string" and message.name ~= "" and message.name == member.name then
                names, exact = names + 1, member.id
            end
            if member.active then actives, active = actives + 1, member.id end
        end
    end
    if message.speaker_id then return nil end -- explicitly unknown/deleted card
    if names == 1 then return exact end
    if count == 1 then return only end
    if message.is_streaming and actives == 1 then return active end
end

-- Update a caller-owned last-spoke map from a chronological batch. The
-- caller chooses the reading position and batch size, avoiding whole-chat
-- copies on each paint. Older batches never overwrite a newer occurrence.
function Cast.recency(participants, messages, first_index, into)
    into = into or {}
    first_index = tonumber(first_index) or 1
    for offset, message in ipairs(messages or {}) do
        local id = Cast.speaker(participants, message)
        local index = first_index + offset - 1
        if id and index > (tonumber(into[id]) or 0) then into[id] = index end
    end
    return into
end

-- Return fresh actor records in the original stage order. Explicit hidden
-- actors never occupy slots; otherwise favor the current speaker, then
-- pinned actors, then recent speakers when the display cap is reached.
-- The configurable group cap only applies with auto-hide enabled. A hard
-- six-sprite limit protects lower-memory e-ink devices in either case.
function Cast.select(participants, message, opts, recency, visibility)
    opts, recency, visibility = opts or {}, recency or {}, visibility or {}
    local speaker = Cast.speaker(participants, message)
    local assistants, candidates, seen = 0, {}, {}
    for _, member in ipairs(participants or {}) do
        if valid(member) and not seen[member.id] then
            seen[member.id] = true
            if member.role == "assistant" then assistants = assistants + 1 end
        end
    end
    seen = {}
    for order, member in ipairs(participants or {}) do
        if valid(member) and not seen[member.id] then
            seen[member.id] = true
            local visible = visibility[member.id] ~= false and (not opts.hide_muted or not member.muted or visibility[member.id] == true)
            local selected_speaker = speaker == member.id
            if member.role == "user" then
                visible = visible and opts.persona_visible ~= false
                -- Preserve the original single-character Persona behavior.
                if opts.auto_hide and assistants <= 1 and not selected_speaker and visibility[member.id] ~= true then
                    visible = false
                end
            end
            if visible then
                local actor = {}
                for key, value in pairs(member) do actor[key] = value end
                actor.active = selected_speaker
                candidates[#candidates + 1] = {
                    actor = actor, order = order, pinned = visibility[member.id] == true,
                    last = tonumber(recency[member.id]) or 0,
                }
            end
        end
    end
    local cap = 6
    if opts.auto_hide and assistants > 1 then
        cap = math.floor(math.max(1, math.min(6, tonumber(opts.max_actors) or 5)))
    end
    if #candidates > cap then
        -- Native participant order breaks ties deterministically, including
        -- a short/empty conversation which has not introduced everyone.
        table.sort(candidates, function(a, b)
            if a.actor.active ~= b.actor.active then return a.actor.active end
            if a.pinned ~= b.pinned then return a.pinned end
            if a.last ~= b.last then return a.last > b.last end
            return a.order < b.order
        end)
        while #candidates > cap do candidates[#candidates] = nil end
        table.sort(candidates, function(a, b) return a.order < b.order end)
    end
    local result = {}
    for _, candidate in ipairs(candidates) do result[#result + 1] = candidate.actor end
    return result
end

return Cast
