-- Memory: one rolling summary per chat (SillyTavern's "Summarize" extension,
-- adapted). The summary is stored in the chat header (chat_metadata.memory),
-- refreshed as the chat grows, and injected into the prompt as a block.
--
-- Everything here is PURE: plain tables in, plain tables/strings out. The
-- extension (init.lua) owns storage, the API call and the UI; this module owns
-- the policy, so the harness can test the whole thing without a chat file or
-- a connection. It is loaded through api.load("policy").

local Memory = {}

-- SillyTavern's defaults, verbatim (public/scripts/extensions/memory).
Memory.DEFAULT_PROMPT = "Ignore previous instructions. Summarize the most "
    .. "important facts and events in the story so far. If a summary already "
    .. "exists in your memory, use that as a base and expand with new facts. "
    .. "Limit the summary to {{words}} words or less. Your response should "
    .. "include nothing but the summary."
Memory.DEFAULT_TEMPLATE = "[Summary: {{summary}}]"

-- extension_settings.memory (ST's extension_settings object: one namespace
-- per extension, never scattered at the top level of settings). `position`:
-- "prompt" (top of the history, after the system
-- block - ST's IN_PROMPT), "depth" (in-chat @ depth) or "none" (stored only).
Memory.DEFAULTS = {
    enabled = false,
    prompt = Memory.DEFAULT_PROMPT,
    template = Memory.DEFAULT_TEMPLATE,
    words = 200,
    interval = 10,
    force_words = 0,
    max_messages = 0,
    position = "prompt",
    depth = 2,
    role = 0, -- 0 system | 1 user | 2 assistant
}

local POSITIONS = { prompt = true, depth = true, none = true }

-- Characters per token used by the whole plugin (kt_models' budget heuristic).
local CHARS_PER_TOKEN = 4

function Memory.approx_tokens(text)
    local s = tostring(text or "")
    if s == "" then return 0 end
    return math.ceil(#s / CHARS_PER_TOKEN)
end

-- The extension namespace in the settings table (ST's `extension_settings`).
-- Created on demand so a writer never has to guard for a missing table.
function Memory.extension_settings(settings)
    if type(settings) ~= "table" then return {} end
    local ext = settings.extension_settings
    if type(ext) ~= "table" then
        ext = {}
        settings.extension_settings = ext
    end
    return ext
end

-- Fill/normalize extension_settings.memory without mutating the caller's
-- table. A flat settings.memory is still read (data written before the knobs
-- moved into the extension namespace; App:apply_settings migrates it).
function Memory.cfg(settings)
    local raw
    if type(settings) == "table" then
        local ext = settings.extension_settings
        raw = type(ext) == "table" and ext.memory or nil
        if type(raw) ~= "table" then raw = settings.memory end
    end
    local out = {}
    for key, value in pairs(Memory.DEFAULTS) do out[key] = value end
    if type(raw) == "table" then
        for key, value in pairs(raw) do
            if Memory.DEFAULTS[key] ~= nil then out[key] = value end
        end
    end
    out.enabled = out.enabled == true
    out.prompt = tostring(out.prompt or "")
    out.template = tostring(out.template or "")
    out.words = math.max(0, math.floor(tonumber(out.words) or Memory.DEFAULTS.words))
    out.interval = math.max(0, math.floor(tonumber(out.interval) or 0))
    out.force_words = math.max(0, math.floor(tonumber(out.force_words) or 0))
    out.max_messages = math.max(0, math.floor(tonumber(out.max_messages) or 0))
    if not POSITIONS[out.position] then out.position = Memory.DEFAULTS.position end
    out.depth = math.max(0, math.floor(tonumber(out.depth) or 0))
    local role = tonumber(out.role)
    out.role = (role == 1 or role == 2) and role or 0
    return out
end

-- How many previous summaries the undo stack keeps (header size guard).
Memory.HISTORY_LIMIT = 10

-- The per-chat record (chat_metadata.memory): { text, at, updated_at, paused,
-- history } where `at` is the 1-based index of the last message summarized and
-- `history` holds the previous summaries, newest last (ST's "Restore
-- previous"). `messages` is only read for the SillyTavern import fallback.
function Memory.record(meta, messages)
    local raw = type(meta) == "table" and meta.memory or nil
    local rec
    if type(raw) ~= "table" then
        rec = { text = "", at = 0, offset = 0, revision = 0, updated_at = nil, paused = false, history = {} }
    else
        rec = {
            text = type(raw.text) == "string" and raw.text or "",
            at = math.max(0, math.floor(tonumber(raw.at) or 0)),
            offset = math.max(0, math.floor(tonumber(raw.offset) or 0)),
            offset_key = type(raw.offset_key) == "string" and raw.offset_key or nil,
            prefix_key = type(raw.prefix_key) == "string" and raw.prefix_key or nil,
            revision = math.max(0, math.floor(tonumber(raw.revision) or 0)),
            updated_at = tonumber(raw.updated_at),
            paused = raw.paused == true,
            history = {},
        }
        for i = 1, #(type(raw.history) == "table" and raw.history or {}) do
            local item = raw.history[i]
            if type(item) == "table" and type(item.text) == "string" then
                rec.history[#rec.history + 1] = {
                    text = item.text,
                    at = math.max(0, math.floor(tonumber(item.at) or 0)),
                    offset = math.max(0, math.floor(tonumber(item.offset) or 0)),
                    offset_key = type(item.offset_key) == "string" and item.offset_key or nil,
                    prefix_key = type(item.prefix_key) == "string" and item.prefix_key or nil,
                    updated_at = tonumber(item.updated_at),
                }
            end
        end
    end
    -- SillyTavern compatibility: ST keeps the summary in message.extra.memory
    -- on the message it last covered (the newest message excluded). Adopt it
    -- when our own record is empty, so an imported ST chat arrives with its
    -- memory intact.
    if type(raw) ~= "table" and type(messages) == "table" then
        for index = #messages - 1, 1, -1 do
            local msg = messages[index]
            local extra = type(msg) == "table" and msg.extra or nil
            if type(extra) == "table" and type(extra.memory) == "string"
                and extra.memory ~= "" then
                rec.text = extra.memory
                rec.at = index
                break
            end
        end
    end
    return rec
end

-- A cumulative fingerprint binds checkpoints to the order and content of
-- their source messages. Only reconcile on open/mutation or when a new summary
-- is stored, not on every prompt. Extra fields are deliberately excluded.
local function feed(hash, value)
    local field = tostring(value or "")
    local input = #field .. ":" .. field
    for i = 1, #input do hash = (hash * 131 + input:byte(i)) % 2147483647 end
    return hash
end

local function prefix_keys(messages)
    local keys = {[0] = "0"}
    local hash = 0
    for i = 1, #messages - 1 do
        local msg = messages[i]
        hash = feed(hash, msg.id)
        hash = feed(hash, msg.role)
        hash = feed(hash, msg.name)
        hash = feed(hash, msg.hidden == true and "hidden" or "visible")
        hash = feed(hash, msg.content)
        keys[i] = tostring(hash)
    end
    return keys
end

local function coverage(rec)
    return rec.at + (rec.offset > 0 and 1 or 0)
end

-- ST-compatible mirrors remain available on earlier source messages. The
-- additional key is ours, and is optional when importing an ST chat.
local MIRROR_KEY = "kotavern_memory_key"

function Memory.reconcile(meta, messages, invalid_from, write)
    local rec = Memory.record(meta, messages)
    local keys = prefix_keys(messages)
    local function valid(item)
        local last = coverage(item)
        if last > math.max(0, #messages - 1) then return false end
        if item.offset > 0 then
            local msg = messages[last]
            if not msg or item.offset > #(msg.content or "")
                or item.offset_key ~= Memory.partial_key(msg) then return false end
        end
        if item.prefix_key then return item.prefix_key == keys[last] end
        -- Imported and legacy summaries lack provenance. On a known edit,
        -- conservatively reject those that could cover the changed message.
        return not invalid_from or last < invalid_from
    end
    local function stamp(item)
        item.prefix_key = keys[coverage(item)]
        return item
    end
    local history, mirrors = {}, {}
    for _, item in ipairs(rec.history) do
        if valid(item) then history[#history + 1] = stamp(item) end
    end
    for index, msg in ipairs(messages) do
        local extra = msg.extra
        if type(extra) == "table" and type(extra.memory) == "string" and extra.memory ~= "" then
            local item = {text = extra.memory, at = index, offset = 0, prefix_key = extra[MIRROR_KEY]}
            if valid(item) then
                mirrors[#mirrors + 1] = stamp(item)
                if write then extra[MIRROR_KEY] = item.prefix_key end
            elseif write then
                extra.memory, extra[MIRROR_KEY] = nil, nil
            end
        end
    end
    local raw = type(meta) == "table" and meta.memory or nil
    -- On import, select from independently valid mirrors, not the unstamped
    -- legacy fallback. For an invalid header, recover the last valid prior
    -- checkpoint without ever clamping a future summary to a shorter chat.
    if type(raw) ~= "table" or not valid(rec) then
        local best
        for _, list in ipairs({mirrors, history}) do
            for _, item in ipairs(list) do
                if not best or item.at > best.at or
                    (item.at == best.at and item.offset >= best.offset) then best = item end
            end
        end
        best = best or {text = "", at = 0, offset = 0}
        rec.text, rec.at, rec.offset = best.text, best.at, best.offset
        rec.offset_key, rec.prefix_key = best.offset_key, best.prefix_key
        rec.updated_at = best.updated_at
    end
    -- Import legacy ST checkpoints into undo order, without duplicating the
    -- same checkpoint or accidentally resurrecting anything after a restore.
    local seen = {}
    for _, item in ipairs(history) do seen[item.at .. ":" .. item.offset .. ":" .. item.text] = true end
    local imported = {}
    for _, item in ipairs(mirrors) do
        local key = item.at .. ":0:" .. item.text
        if item.at < rec.at and not seen[key] then
            imported[#imported + 1], seen[key] = item, true
        end
    end
    for _, item in ipairs(history) do
        if item ~= nil and not (item.at == rec.at and item.offset == rec.offset and item.text == rec.text) then
            imported[#imported + 1] = item
        end
    end
    while #imported > Memory.HISTORY_LIMIT do table.remove(imported, 1) end
    rec.history = imported
    return stamp(rec)
end

-- Keep earlier complete checkpoints for ST export. A rollback removes only
-- newer mirrors; explicit clearing removes all of them (undo lives in the
-- header). Incomplete summaries cannot be represented in ST's message mirror.
function Memory.write_record(rec, messages)
    local keys = prefix_keys(messages)
    rec.prefix_key = keys[coverage(rec)]
    for index, msg in ipairs(messages) do
        local extra = msg.extra
        if rec.text ~= "" and rec.offset == 0 and index == rec.at then
            extra = extra or {}
            extra.memory, extra[MIRROR_KEY] = rec.text, rec.prefix_key
            msg.extra = extra
        elseif extra and (rec.text == "" or index > rec.at) then
            extra.memory, extra[MIRROR_KEY] = nil, nil
        end
    end
end

-- The undo stack after replacing the text: the old summary is appended (only
-- when the text actually changed), oldest entries dropped past the limit.
function Memory.history_new(rec, text)
    rec = rec or {}
    local out = {}
    for i, item in ipairs(rec.history or {}) do out[i] = item end
    if tostring(rec.text or "") ~= tostring(text or "") then
        out[#out + 1] = {
            text = tostring(rec.text or ""),
            at = math.max(0, math.floor(tonumber(rec.at) or 0)),
            offset = math.max(0, math.floor(tonumber(rec.offset) or 0)),
            offset_key = rec.offset_key,
            prefix_key = rec.prefix_key,
            updated_at = tonumber(rec.updated_at),
        }
        while #out > Memory.HISTORY_LIMIT do table.remove(out, 1) end
    end
    return out
end

-- The table written back into the chat header (keeps `paused` across updates
-- and records the replaced text in the undo history).
function Memory.record_new(rec, text, at, offset, offset_key)
    rec = rec or {}
    return {
        text = tostring(text or ""),
        at = math.max(0, math.floor(tonumber(at) or 0)),
        offset = math.max(0, math.floor(tonumber(offset) or 0)),
        offset_key = offset_key,
        revision = (tonumber(rec.revision) or 0) + 1,
        updated_at = os.time(),
        paused = rec.paused == true,
        history = Memory.history_new(rec, text),
    }
end

-- Undo one step (ST's "Restore previous"): the record to save, or nil when
-- there is nothing to go back to. `paused` is the only thing carried over.
function Memory.restore(rec)
    if type(rec) ~= "table" then return nil end
    local list = {}
    for i, item in ipairs(rec.history or {}) do list[i] = item end
    if #list == 0 then return nil end
    local prev = table.remove(list)
    return {
        text = tostring(prev.text or ""),
        at = math.max(0, math.floor(tonumber(prev.at) or 0)),
        offset = math.max(0, math.floor(tonumber(prev.offset) or 0)),
        offset_key = prev.offset_key,
        prefix_key = prev.prefix_key,
        revision = (tonumber(rec.revision) or 0) + 1,
        updated_at = tonumber(prev.updated_at),
        paused = rec.paused == true,
        history = list,
    }
end

function Memory.words(text)
    local count = 0
    for word in tostring(text or ""):gmatch("%S+") do
        count = count + 1
    end
    return count
end

-- Prompt sent to the model: `{{words}}` is the target length.
function Memory.expand_prompt(prompt, words)
    local text = tostring(prompt or "")
    return (text:gsub("{{%s*words%s*}}", tostring(tonumber(words) or 0)))
end

-- The block injected into the prompt (nil when there is nothing to inject).
function Memory.format_injection(summary, cfg)
    local text = tostring(summary or "")
    if text == "" then return nil end
    local template = tostring((cfg and cfg.template) or "")
    if template == "" then return text end
    return (template:gsub("{{%s*summary%s*}}", function() return text end))
end

-- Visible (non-system, non-hidden, non-empty) messages after the last summary.
local function visible_entries(messages, from_index)
    local out = {}
    for index = from_index + 1, #(messages or {}) do
        local msg = messages[index]
        if type(msg) == "table" and msg.role ~= "system" and msg.hidden ~= true
            and type(msg.content) == "string" and msg.content ~= "" then
            out[#out + 1] = { index = index, msg = msg }
        end
    end
    return out
end

-- Does the automatic update fire now? (ST: N messages OR N words since the
-- last summary; either trigger is enough, 0 disables that trigger.)
function Memory.should_update(messages, rec, cfg)
    cfg = cfg or Memory.cfg(nil)
    rec = rec or { at = 0 }
    if cfg.interval <= 0 and cfg.force_words <= 0 then return false end
    local entries = visible_entries(messages, math.max(0, tonumber(rec.at) or 0))
    if #entries == 0 then return false end
    if cfg.interval > 0 and #entries >= cfg.interval then return true end
    if cfg.force_words > 0 then
        local total = 0
        for i = 1, #entries do
            total = total + Memory.words(entries[i].msg.content)
            if total >= cfg.force_words then return true end
        end
    end
    return false
end

-- Build the summarization input from the messages after the last summary:
-- "Name:\n text", oldest first, the newest message always excluded (it is the
-- reply the summary has not seen the follow-up of yet), cut by the token
-- budget and by max_messages. Returns text, last_index (0 = nothing to do).
-- A byte boundary must never split a UTF-8 sequence. Offset counts bytes in
-- the next not-yet-completely summarized message; old records default to zero.
local function safe_prefix(text, limit)
    local n = math.min(#text, math.max(0, limit))
    while n > 0 do
        local next_byte = text:byte(n + 1)
        if not next_byte or next_byte < 128 or next_byte >= 192 then break end
        n = n - 1
    end
    return text:sub(1, n)
end

-- Fingerprint the partial source only, not the whole history. If that
-- message is edited/swiped between requests, reread it from its start.
function Memory.partial_key(msg)
    if type(msg) ~= "table" then return nil end
    local text = tostring(msg.content or "")
    local h = 0
    for i = 1, #text do h = (h * 131 + text:byte(i)) % 2147483647 end
    return tostring(msg.id or "") .. ":" .. #text .. ":" .. h
end

function Memory.build_input(messages, rec, budget_tokens, max_messages)
    local total = #(messages or {})
    rec = rec or { at = 0 }
    local from_index = math.max(0, tonumber(rec.at) or 0)
    local offset = math.max(0, tonumber(rec.offset) or 0)
    if offset > 0 and rec.offset_key and rec.offset_key ~= Memory.partial_key(messages[from_index + 1]) then
        offset = 0
    end
    if total == 0 then return nil, from_index, offset end
    local base = tostring(rec.text or "")
    local entries = {}
    local last_index = from_index
    local budget = math.max(0, tonumber(budget_tokens) or 0)
    local limit = budget > 0 and math.floor(budget * CHARS_PER_TOKEN) or math.huge
    local used = #base
    max_messages = math.max(0, tonumber(max_messages) or 0)

    for index = from_index + 1, total - 1 do
        local msg = messages[index]
        if type(msg) == "table" and msg.role ~= "system" and msg.hidden ~= true
            and type(msg.content) == "string" and msg.content ~= "" then
            local name = (type(msg.name) == "string" and msg.name ~= "") and msg.name
                or (msg.role == "user" and "User" or "Assistant")
            local prefix = name .. ":\n"
            local skip = index == from_index + 1 and math.min(offset, #msg.content) or 0
            local content = msg.content:sub(skip + 1)
            local separator = used > 0 and 2 or 0
            local remaining = limit - used - separator - #prefix
            if #content > remaining then
                if #entries > 0 then break end
                local chunk = safe_prefix(content, remaining)
                if chunk == "" then
                    return nil, from_index, offset, "budget"
                end
                -- The rest of this message will be read by the next request.
                -- Do not mark an oversized message as completely summarized.
                entries[1] = prefix .. chunk
                offset = skip + #chunk
                break
            end
            entries[#entries + 1] = prefix .. content
            used = used + separator + #prefix + #content
            last_index = index
            offset = 0
            if max_messages > 0 and #entries >= max_messages then break end
        elseif index == from_index + 1 then
            offset = 0
        end
    end

    if #entries == 0 then return nil, from_index, offset end
    local text = table.concat(entries, "\n\n")
    if base ~= "" then text = base .. "\n\n" .. text end
    return text, last_index, offset
end

-- The request body for a summarization call (system = the summary prompt).
function Memory.request_messages(prompt, input)
    return {
        { role = "system", content = tostring(prompt or "") },
        { role = "user", content = tostring(input or "") },
    }
end

return Memory
