-- SillyTavern Quick Reply sets. A quick reply here is a message to send:
-- entries that are STscript (they start with "/") cannot run and are counted.
local QuickReplies = {}

local function clean(value)
    return type(value) == "string" and value:match("^%s*(.-)%s*$") or ""
end

-- Returns { { label, text } }, skipped; nil when `data` is not a set.
function QuickReplies.from_set(data)
    if type(data) ~= "table" then return nil end
    local entries = data.qrList or data.quickReplySlots
    if type(entries) ~= "table" then return nil end
    local list, skipped = {}, 0
    for _i, entry in ipairs(entries) do
        entry = type(entry) == "table" and entry or {}
        local text = clean(entry.message or entry.mes)
        if text == "" or text:sub(1, 1) == "/" or entry.isHidden == true then
            skipped = skipped + 1
        else
            local label = clean(entry.label)
            if label == "" then label = clean(entry.title) end
            if label == "" then label = text:match("^[^\n]*"):sub(1, 24) end
            list[#list + 1] = { label = label, text = text }
        end
    end
    return list, skipped
end

return QuickReplies
