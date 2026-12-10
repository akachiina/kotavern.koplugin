-- Persistent update notices use content identities, not package paths.
local Notice = {}

function Notice.observe(settings, identity)
    if type(settings) ~= "table" or type(identity) ~= "string" or identity == "" then
        return false
    end
    local previous = settings.build_fingerprint
    if type(previous) ~= "string" or previous == "" then
        settings.build_fingerprint = identity
        local marker = settings.build_expected_install
        if type(marker) == "table" and marker.to_identity == identity
            and type(marker.after) == "table" then
            settings.installed_build = marker.after
        elseif type(settings.installed_build) == "table" then
            settings.installed_build = { channel = "unknown",
                version = require("kt/core/constants").VERSION }
        end
        settings.build_expected_install = nil
        return false
    end
    local marker = settings.build_expected_install
    local verified = type(marker) == "table" and marker.from_identity == previous
        and marker.to_identity == identity and type(marker.after) == "table"
    if previous == identity then
        local before = verified and marker.before or nil
        local after = verified and marker.after or nil
        local different_build = type(before) == "table" and type(after) == "table"
            and (before.channel ~= after.channel or before.version ~= after.version
                or before.commit ~= after.commit or before.full_commit ~= after.full_commit)
        if not different_build then
            settings.build_expected_install = nil
            return false
        end
    end
    local pending = settings.build_notice_pending
    settings.build_notice_pending = {
        from_identity = type(pending) == "table" and pending.from_identity or previous,
        to_identity = identity,
        notes = verified and type(pending) ~= "table" and marker.notes or nil,
        before = verified and type(pending) ~= "table" and marker.before or nil,
        after = verified and type(pending) ~= "table" and marker.after or nil,
        repo = verified and type(pending) ~= "table" and marker.repo or nil,
    }
    settings.installed_build = verified and marker.after
        or { channel = "unknown", version = require("kt/core/constants").VERSION }
    settings.build_expected_install = nil
    settings.build_fingerprint = identity
    return true
end

function Notice.acknowledge(settings, identity)
    local pending = type(settings) == "table" and settings.build_notice_pending or nil
    if type(pending) == "table" and pending.to_identity == identity then
        settings.build_notice_pending = nil
        return true
    end
    return false
end

local function same_commit(left, right)
    if type(left) ~= "string" or type(right) ~= "string" then return false end
    left, right = left:lower(), right:lower()
    if #left < 7 or #right < 7 then return false end
    return left:sub(1, #right) == right or right:sub(1, #left) == left
end

-- Only return text when both endpoints and the repository are established.
function Notice.notes_for_transition(cache, before, after, repo)
    if type(cache) ~= "table" or type(before) ~= "table" or type(after) ~= "table"
        or type(repo) ~= "string" or repo == "" or cache.repo ~= repo then
        return nil
    end
    if before.channel == "stable" and after.channel == "stable"
        and cache.channel == "stable" and type(cache.body) == "string"
        and cache.body ~= "" and type(after.version) == "string"
        and tostring(cache.version or ""):gsub("^v", "") == after.version:gsub("^v", "")
        and tostring(before.version or "") ~= tostring(after.version) then
        return "v" .. after.version:gsub("^v", "") .. "\n\n" .. cache.body
    end
    if before.channel ~= "commits" or after.channel ~= "commits"
        or cache.channel ~= "commits" or type(cache.items) ~= "table" then
        return nil
    end
    local first, last, first_count, last_count = nil, nil, 0, 0
    for index, item in ipairs(cache.items) do
        if type(item) == "table" then
            local sha = item.full_sha or item.sha
            if same_commit(sha, after.full_commit or after.commit) then first, first_count = index, first_count + 1 end
            if same_commit(sha, before.full_commit or before.commit) then last, last_count = index, last_count + 1 end
        end
    end
    if first_count ~= 1 or last_count ~= 1 or first >= last then return nil end
    local lines = {}
    for index = first, last - 1 do
        local item = cache.items[index]
        local meta = tostring(item.author or "")
        local date = tostring(item.date or ""):match("^(%d%d%d%d%-%d%d%-%d%d)") or ""
        if date ~= "" then meta = meta ~= "" and (meta .. " · " .. date) or date end
        lines[#lines + 1] = tostring(item.sha or "") .. " · " .. tostring(item.message or "")
            .. (meta ~= "" and ("\n" .. meta) or "")
    end
    return table.concat(lines, "\n\n")
end

return Notice
