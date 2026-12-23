-- A read-only, bounded snapshot of the last foreground request. The provider
-- receives the original body: inspection never invokes hooks or adapters twice.
local Inspector = {}

Inspector.MAX_BYTES = 256 * 1024
Inspector.MAX_NODES = 6000
Inspector.MAX_META_BYTES = 32 * 1024
Inspector.PAGE_BYTES = 12000

local function utf8_prefix(s, n)
    if #s <= n then return s end
    while n > 0 do
        local b = s:byte(n + 1)
        if not b or b < 128 or b >= 192 then break end
        n = n - 1
    end
    return s:sub(1, n)
end

-- O(messages), no content copies. Non-text payloads have no portable token estimate.
function Inspector.text_counts(messages)
    local total, counts = 0, {}
    for _, m in ipairs(messages or {}) do
        if type(m.content) == "string" then
            local n = math.ceil(#m.content / 4)
            local role = (m.role == "system" or m.role == "assistant" or m.role == "user") and m.role or "other"
            counts[role] = (counts[role] or 0) + n
            total = total + n
        end
    end
    return total, counts
end

local first_fields = { system = 1, systemInstruction = 1, messages = 2, contents = 2,
    prompt = 2, role = 1, name = 2, content = 3, parts = 3, tool_calls = 4 }
local function keys(t)
    local out = {}
    for k in pairs(t) do out[#out + 1] = k end
    table.sort(out, function(a, b)
        if type(a) == "number" and type(b) == "number" then return a < b end
        if type(a) ~= type(b) then return type(a) < type(b) end
        local pa, pb = first_fields[a] or 10, first_fields[b] or 10
        if pa ~= pb then return pa < pb end
        return tostring(a) < tostring(b)
    end)
    return out
end

local function secret_key(key)
    key = tostring(key or ""):lower():gsub("[^%w]", "")
    return key == "authorization" or key == "headers" or key == "extraheaders"
        or key == "apikey" or key == "accesstoken" or key == "refreshtoken"
        or key == "token" or key == "password" or key == "secret"
        or key == "clientsecret" or key == "credential" or key == "credentials"
        or key == "cookie" or key == "xapikey" or key == "bearer"
        or key == "apitoken" or key == "accesskey" or key == "privatekey"
end

local function replace_literal(s, needle)
    if type(needle) ~= "string" or needle == "" then return s, false end
    local from, to = s:find(needle, 1, true)
    if not from then return s, false end
    local out, last = {}, 1
    while from do
        out[#out + 1], out[#out + 2] = s:sub(last, from - 1), "[redacted]"
        last = to + 1
        from, to = s:find(needle, last, true)
    end
    out[#out + 1] = s:sub(last)
    return table.concat(out), true
end

-- Serialize only a bounded, sanitized view. Binary image contents and
-- credentials never enter the snapshot; no URLs/headers from transport.
function Inspector.capture(payload, encoded_bytes, connection, metadata)
    local snapshot = { bytes = encoded_bytes, meta = {}, truncated = false, redacted = false }
    local remaining, nodes, string_limit = Inspector.MAX_BYTES, 0, math.huge
    local secrets = { connection and connection.api_key or "" }
    local headers = connection and connection.extra_headers
    if type(headers) == "string" and headers ~= "" then
        local ok, decoded = pcall(function() return require("kt/core/util").decode_json(headers) end)
        headers = ok and decoded or nil
    end
    for _, value in pairs(type(headers) == "table" and headers or {}) do
        -- Some connections use a map, others a list of header records.
        if type(value) == "table" then value = value.value end
        if type(value) == "string" and #value >= 4 then secrets[#secrets + 1] = value end
    end
    -- Include the tail of a known credential at the display boundary before
    -- cutting the redacted projection. Keys and provenance use the same rule.
    local function redacted_prefix(value, limit)
        local cut = limit
        for _, secret in ipairs(secrets) do
            if #secret > 0 then cut = math.max(cut, limit + #secret) end
        end
        local s = utf8_prefix(value, cut)
        if #s < #value then snapshot.truncated = true end
        for _, secret in ipairs(secrets) do
            local changed
            s, changed = replace_literal(s, secret)
            if changed then snapshot.redacted = true end
        end
        if #s > limit then
            snapshot.truncated = true
            s = utf8_prefix(s, limit)
        end
        return s
    end
    local function sanitize(value, key, depth, binary)
        nodes = nodes + 1
        if remaining <= 0 or nodes > Inspector.MAX_NODES or depth > 32 then
            snapshot.truncated = true
            return nil
        end
        if secret_key(key) then snapshot.redacted = true; return "[redacted]" end
        local kind = type(value)
        if kind == "string" then
            local normalized = tostring(key or ""):lower():gsub("[^%w]", "")
            if value:sub(1, 11) == "data:image/" or binary
                or normalized == "imagedata" or normalized == "base64" then
                snapshot.redacted = true
                return "[binary omitted]"
            end
            local s = redacted_prefix(value, math.min(remaining, string_limit))
            remaining = remaining - #s
            return s
        elseif kind == "table" then
            local result = {}
            local image = value.type == "base64" or value.type == "image_url"
                or value.mimeType ~= nil or value.media_type ~= nil
            for _, k in ipairs(keys(value)) do
                if remaining <= 0 or nodes >= Inspector.MAX_NODES then snapshot.truncated = true; break end
                local child = value[k]
                local safe_key = k
                if type(k) == "string" then
                    safe_key = redacted_prefix(k, math.min(256, remaining))
                    remaining = remaining - #safe_key
                    if remaining <= 0 then snapshot.truncated = true; break end
                end
                local omit_binary = image and (k == "data" or k == "content" or k == "url")
                if image and k == "image_url" then
                    snapshot.redacted = true
                    child = "[binary omitted]"
                    omit_binary = true
                end
                -- Never overwrite a previously projected field after two
                -- distinct keys collapse through redaction or truncation.
                if result[safe_key] ~= nil then
                    snapshot.truncated = true
                else
                    result[safe_key] = sanitize(child, k, depth + 1, omit_binary)
                end
            end
            return result
        elseif kind == "number" or kind == "boolean" then
            remaining = remaining - 16
            return value
        end
    end
    snapshot.payload = sanitize(payload, nil, 0)
    -- Provenance is an independent bounded view, not a raw reference. Keep
    -- basic request metrics available even if the body or sources fill a cap.
    remaining, nodes, string_limit = Inspector.MAX_META_BYTES, 0, 1024
    local meta = {}
    for k, value in pairs(type(metadata) == "table" and metadata or {}) do
        if k ~= "sources" then meta[k] = value end
    end
    snapshot.meta = sanitize(meta, nil, 0) or {}
    remaining, nodes = Inspector.MAX_META_BYTES, 0
    if type(metadata) == "table" and type(metadata.sources) == "table" then
        snapshot.meta.sources = sanitize(metadata.sources, nil, 0) or {}
    end
    return snapshot
end

-- Readable representation of the actual provider body, not a reassembled
-- prompt. Arrays retain order; fields are sorted for predictable inspection.
function Inspector.format(value, lines, indent, label)
    lines, indent = lines or {}, indent or ""
    local prefix = label ~= nil and (indent .. tostring(label) .. ": ") or indent
    if type(value) == "table" then
        if label ~= nil then
            if type(label) == "number" and label > 1 then lines[#lines + 1] = "" end
            lines[#lines + 1] = prefix
        elseif #lines > 0 then
            lines[#lines + 1] = ""
        end
        for _, key in ipairs(keys(value)) do
            Inspector.format(value[key], lines, label ~= nil and indent .. "  " or indent, key)
        end
    else
        lines[#lines + 1] = prefix .. tostring(value)
    end
    return lines
end

function Inspector.pages(text)
    local pages = {}
    while #text > Inspector.PAGE_BYTES do
        local chunk = utf8_prefix(text, Inspector.PAGE_BYTES)
        pages[#pages + 1] = chunk
        text = text:sub(#chunk + 1)
    end
    pages[#pages + 1] = text
    return pages
end

return Inspector
