-- Compose the host sheet from public descriptors. Action callbacks stay in
-- bindings; a later contributor only sees a copy of ids and presentation.
local Events = require("kt/platform/events")
local Menu = {}

local function copy(t)
    local result = {}
    for k, v in pairs(t) do result[k] = type(v) == "table" and copy(v) or v end
    return result
end

local function descriptor(row)
    return { id = row.id, label = row.label, icon = row.icon, value = row.value }
end

local function array(t, max)
    if type(t) ~= "table" then return false end
    local count, last = 0, 0
    for k in pairs(t) do
        if type(k) ~= "number" or k < 1 or k % 1 ~= 0 or k > max then return false end
        count, last = count + 1, math.max(last, k)
    end
    return last == count
end

local function bounded(s, limit)
    return type(s) == "string" and #s <= limit
end

-- Rebuild a detached, bounded model; never retain a table returned by an
-- extension or permit a callback to turn a disabled action into an enabled one.
local function normalize(candidate, bindings, owner, placed)
    if type(candidate) ~= "table" or not array(candidate.quick, 5)
            or not array(candidate.sections, 32) then return end
    local seen, sections = {}, {}
    local function item(x)
        if type(x) ~= "table" or type(x.id) ~= "string" or seen[x.id] then return end
        local binding = bindings[x.id]
        if not binding or (not placed[x.id] and binding.owner ~= owner) then return end
        local d = descriptor(binding)
        if x.label ~= nil then
            if not bounded(x.label, 256) or x.label == "" then return end
            d.label = x.label
        end
        if x.icon ~= nil then
            if not bounded(x.icon, 64) or not x.icon:match("^[%w_-]+$") then return end
            d.icon = x.icon
        end
        if x.value ~= nil then
            if not bounded(x.value, 2048) then return end
            d.value = x.value
        end
        if not bounded(d.label, 256) or d.label == "" then return end
        seen[x.id] = true
        return d
    end
    local out = { quick = {}, sections = {} }
    for _, x in ipairs(candidate.quick) do
        local d = item(x); if not d then return end
        out.quick[#out.quick+1] = d
    end
    for _, s in ipairs(candidate.sections) do
        if type(s) ~= "table" or not bounded(s.id, 128) or not s.id:match("^[%w_.-]+$")
                or sections[s.id] or (s.label ~= nil and not bounded(s.label, 256))
                or not array(s.items, 128) then return end
        sections[s.id] = true
        local section = { id = s.id, label = s.label, items = {} }
        for _, x in ipairs(s.items) do
            local d = item(x); if not d then return end
            section.items[#section.items+1] = d
        end
        out.sections[#out.sections+1] = section
    end
    return out, seen
end

function Menu.compose(patches, ctx, quick, rows, extra, is_current)
    local model, bindings, placed = { quick = {}, sections = {} }, {}, {}
    for _, row in ipairs(extra) do bindings[row.id] = row end
    for _, row in ipairs(quick) do
        bindings[row.id], placed[row.id] = row, true
        model.quick[#model.quick+1] = descriptor(row)
    end
    local section
    for _, row in ipairs(rows) do
        if row.header then
            section = { id = row.id, label = row.label, items = {} }
            model.sections[#model.sections+1] = section
        else
            bindings[row.id], placed[row.id] = row, true
            section.items[#section.items+1] = descriptor(row)
        end
    end
    for _, patch in ipairs(patches) do
        local eligible = ctx.owner and patch.scope == "owned" and patch.owner == ctx.owner
            or not ctx.owner and patch.scope == "chat"
        if eligible and (not patch.profile or patch.profile == ctx.profile) then
            local draft = copy(model)
            local ok, result = Events.guard(patch, "menu.build", copy(ctx), draft)
            if ok then
                local validated, next_model, next_placed = pcall(normalize,
                    result == nil and draft or result, bindings, patch.owner, placed)
                if validated and next_model then
                    model, placed = next_model, next_placed
                else
                    Events.record_failure(patch, "menu.build", "invalid menu descriptors")
                end
            end
        end
    end
    local function bound(d)
        local r = {}
        for k, v in pairs(bindings[d.id]) do r[k] = v end
        r.label, r.icon, r.value = d.label, d.icon, d.value
        local invoke = r.on_tap
        r.on_tap = function() if invoke and is_current() then invoke() end end
        return r
    end
    local new_quick, new_rows = {}, {}
    for _, x in ipairs(model.quick) do new_quick[#new_quick+1] = bound(x) end
    for _, s in ipairs(model.sections) do
        if s.items[1] and s.label and s.label ~= "" then
            new_rows[#new_rows+1] = { id = s.id, header = true, label = s.label }
        end
        for _, x in ipairs(s.items) do new_rows[#new_rows+1] = bound(x) end
    end
    return new_quick, new_rows
end

return Menu
