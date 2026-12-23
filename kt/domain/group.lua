-- Group chats with SillyTavern's group fields. Pure: the app supplies the
-- members' cards and a random source.
--   activation_strategy  0 natural, 1 list, 2 manual, 3 pooled
--   generation_mode      0 swap cards, 1 join cards, 2 join muted too
local Models = require("kt/domain/models")

local Group = {}

Group.NATURAL, Group.LIST, Group.MANUAL, Group.POOLED = 0, 1, 2, 3
Group.SWAP, Group.APPEND, Group.APPEND_ALL = 0, 1, 2

Group.NUDGE = "[Write the next reply only as {{char}}.]"

function Group.muted(group, id)
    for _i, other in ipairs(group.disabled_members or {}) do
        if other == id then return true end
    end
    return false
end

local function enabled(group, cast)
    local out = {}
    for _i, member in ipairs(cast) do
        if not Group.muted(group, member.id) then out[#out + 1] = member end
    end
    return out
end

local function any(list, rand)
    return list[math.min(#list, math.floor(rand() * #list) + 1)]
end

-- Members named in `text`, in the order their names appear.
local function mentioned(members, text)
    local words, found = {}, {}
    local lower = tostring(text or ""):lower()
    for at, word in lower:gmatch("()([^%s%p]+)") do
        words[word] = words[word] or at
    end
    for _i, member in ipairs(members) do
        local first
        for part in tostring(member.name or ""):lower():gmatch("[^%s%p]+") do
            if words[part] and (not first or words[part] < first) then first = words[part] end
        end
        if first then found[#found + 1] = { member = member, at = first } end
    end
    table.sort(found, function(a, b) return a.at < b.at end)
    local out = {}
    for _i, hit in ipairs(found) do out[#out + 1] = hit.member end
    return out
end

local function natural(group, members, history, rand)
    local last = history[#history]
    local banned
    if last and last.role == "assistant" and not group.allow_self_responses and #members > 1 then
        banned = last.speaker_id
    end
    local picked, seen = {}, {}
    local function add(member)
        if member.id ~= banned and not seen[member.id] then
            seen[member.id] = true
            picked[#picked + 1] = member.id
        end
    end
    for _i, member in ipairs(mentioned(members, last and last.content)) do add(member) end
    for _i, member in ipairs(members) do
        if rand() < (tonumber(member.talkativeness) or 0.5) then add(member) end
    end
    if #picked == 0 then
        local others = {}
        for _i, member in ipairs(members) do
            if member.id ~= banned then others[#others + 1] = member end
        end
        if #others > 0 then add(any(others, rand)) end
    end
    return picked
end

-- Ids of the members who answer now, in order.
function Group.next_speakers(group, cast, history, rand)
    rand = rand or math.random
    local members = enabled(group, cast)
    local strategy = tonumber(group.activation_strategy) or Group.NATURAL
    if #members == 0 or strategy == Group.MANUAL then return {} end
    if strategy == Group.LIST then
        local out = {}
        for _i, member in ipairs(members) do out[#out + 1] = member.id end
        return out
    end
    if strategy == Group.POOLED then
        local spoke = {}
        for i = #history, 1, -1 do
            if history[i].role == "user" then break end
            if history[i].speaker_id then spoke[history[i].speaker_id] = true end
        end
        local waiting = {}
        for _i, member in ipairs(members) do
            if not spoke[member.id] then waiting[#waiting + 1] = member end
        end
        if #waiting == 0 then
            local last = history[#history]
            for _, member in ipairs(members) do
                if #members == 1 or not last or member.id ~= last.speaker_id then
                    waiting[#waiting + 1] = member
                end
            end
        end
        return { any(waiting, rand).id }
    end
    return natural(group, members, history, rand)
end

local FIELD_NAMES = {description="Description", personality="Personality", scenario="Scenario", mes_example="Example Messages"}
local JOINED = { "description", "personality", "scenario", "mes_example" }

-- The card the prompt is built from when `speaker` talks.
function Group.card(group, speaker, cards)
    local mode = tonumber(group.generation_mode) or Group.SWAP
    if mode == Group.SWAP then return speaker end
    local card = {}
    for k, v in pairs(speaker) do card[k] = v end
    for _i, field in ipairs(JOINED) do
        local parts = {}
        for _j, member in ipairs(cards) do
            local text = member[field]
            if type(text) == "string" and text ~= ""
                and (mode == Group.APPEND_ALL or member.id == speaker.id
                    or not Group.muted(group, member.id)) then
                -- Each part's {{char}} is the member it came from.
                local own = Models.macro_name(member)
                local joined = (group.generation_mode_join_prefix or "") .. text .. (group.generation_mode_join_suffix or "")
                parts[#parts + 1] = joined:gsub("<[Ff][Ii][Ee][Ll][Dd][Nn][Aa][Mm][Ee]>", FIELD_NAMES[field])
                    :gsub("{{%s*[Cc][Hh][Aa][Rr]%s*}}", function() return own end)
            end
        end
        card[field] = table.concat(parts, "\n")
    end
    return card
end

-- A copy of the history where each character line says who spoke.
function Group.named_history(history)
    local out = {}
    for i, msg in ipairs(history) do
        out[i] = msg
        if msg.role == "assistant" and msg.name and msg.name ~= "" and type(msg.content) == "string" then
            local copy = {}
            for k, v in pairs(msg) do copy[k] = v end
            copy.content = msg.name .. ": " .. msg.content
            out[i] = copy
        end
    end
    return out
end

-- Models often copy that prefix into the reply.
function Group.strip_name(text, name)
    local prefix = tostring(name or "") .. ":"
    if prefix ~= ":" and text:sub(1, #prefix) == prefix then
        return (text:sub(#prefix + 1):gsub("^%s+", ""))
    end
    return text
end

return Group
