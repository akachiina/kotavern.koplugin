-- World Info / Lorebook engine (SillyTavern-compatible subset, complete
-- activation mechanics). Pure Lua - no UI dependencies, unit-testable.
--
-- WI.parse_entry(raw)  → normalized entry (defaults filled)
-- WI.scan(entries, opts) → { before, after, injections = { {content, depth, role} },
--                            activated = { uid... } }
--   opts.text        - the scan text (recent chat history)
--   opts.extra_text  - persona/description text (also scanned)
--   opts.scan_depth  - default messages scanned (chat_metadata.world_info.depth)
--   opts.budget      - token budget for activated content (0/nil = unlimited)
--   opts.msg_count   - messages since chat start (timed effects)
--   opts.state       - persistent table for sticky/cooldown (chat_metadata)
--   opts.max_recursion - recursion steps (default 3)

local Regex = require("kt/domain/regex")

local WI = {}

local SELECTIVE_LOGIC = { AND_ANY = 0, NOT_ALL = 1, NOT_ANY = 2, AND_ALL = 3 }
WI.SELECTIVE_LOGIC = SELECTIVE_LOGIC

local POSITION = {
    BEFORE = 0, AFTER = 1, AN_TOP = 2, AN_BOTTOM = 3,
    AT_DEPTH = 4, EM_TOP = 5, EM_BOTTOM = 6, OUTLET = 7,
}
WI.POSITION = POSITION

local function flag(value, fallback)
    if type(value) == "boolean" then return value end
    return fallback
end

-- Normalize a raw ST entry into a full entry with defaults.
function WI.parse_entry(raw, fallback_uid)
    raw = raw or {}
    local function str(v) return type(v) == "string" and v or nil end
    local function num(v, d) return tonumber(v) or d end
    local function bool(v) return v == true end

    local function keylist(v)
        local out = {}
        if type(v) == "table" then
            for _, k in ipairs(v) do
                if type(k) == "string" and k ~= "" then
                    table.insert(out, k)
                end
            end
        elseif type(v) == "string" and v ~= "" then
            -- tolerate comma-separated strings
            for k in v:gmatch("[^,]+") do
                table.insert(out, k:match("^%s*(.-)%s*$"))
            end
        end
        return out
    end

    local entry = {
        uid = raw.uid or fallback_uid,
        key = keylist(raw.key),
        keysecondary = keylist(raw.keysecondary),
        selective = flag(raw.selective, #keylist(raw.keysecondary) > 0),
        selectiveLogic = num(raw.selectiveLogic, SELECTIVE_LOGIC.AND_ANY),
        content = str(raw.content) or "",
        comment = str(raw.comment) or "",
        order = num(raw.order, 100),
        position = num(raw.position, POSITION.BEFORE),
        depth = num(raw.depth, 4),
        role = num(raw.role, 0),
        constant = bool(raw.constant),
        disable = bool(raw.disable),
        probability = num(raw.probability, 100),
        useProbability = flag(raw.useProbability, num(raw.probability, 100) < 100),
        excludeRecursion = bool(raw.excludeRecursion),
        preventRecursion = bool(raw.preventRecursion),
        -- true, or the recursion level the entry waits for.
        delayUntilRecursion = raw.delayUntilRecursion == true
            or ((tonumber(raw.delayUntilRecursion) or 0) > 0 and tonumber(raw.delayUntilRecursion))
            or false,
        group = str(raw.group) or "",
        groupWeight = num(raw.groupWeight, 100),
        groupOverride = bool(raw.groupOverride),
        scanDepth = raw.scanDepth and num(raw.scanDepth) or nil,
        caseSensitive = flag(raw.caseSensitive),
        matchWholeWords = flag(raw.matchWholeWords),
        sticky = num(raw.sticky, 0),
        cooldown = num(raw.cooldown, 0),
        delay = num(raw.delay, 0),
    }
    -- Fields this engine does not know are written back on save.
    entry._raw = raw
    if entry.uid == nil then
        entry.uid = tostring(math.random(100000, 999999))
    end
    return entry
end

-- Normalize a whole world file: { entries = { "0": {...} } } → array
function WI.parse_world(data)
    local out = {}
    if type(data) ~= "table" then return out end
    local entries = data.entries or data
    if type(entries) ~= "table" then return out end
    for uid, raw in pairs(entries) do
        if type(raw) == "table" then
            local e = WI.parse_entry(raw, uid)
            -- A JSON object's key need not be the same as the entry's UID.
            if type(uid) == "string" then e._file_key = uid end
            table.insert(out, e)
        end
    end
    table.sort(out, function(a, b)
        return tostring(a.uid) < tostring(b.uid)
    end)
    return out
end

-- Convert a ccv3 character_book (card-embedded) into ST world entries.
function WI.from_character_book(book)
    local out = {}
    if type(book) ~= "table" then return out end
    local entries = book.entries
    if type(entries) == "table" then
        for i, raw in ipairs(entries) do
            if type(raw) == "table" then
                -- ccv3 spec: keys[], secondary_keys[], insertion_order,
                -- position: 'before_char'|'after_char', enabled
                local ext = type(raw.extensions) == "table" and raw.extensions or {}
                local position = POSITION.BEFORE
                if raw.position == "after_char" then position = POSITION.AFTER end
                position = tonumber(ext.position) or position
                local mapped = {
                    uid = raw.id or i,
                    key = raw.keys or raw.key,
                    keysecondary = raw.secondary_keys or raw.keysecondary,
                    selective = flag(raw.selective, type(raw.secondary_keys) == "table" and #raw.secondary_keys > 0),
                    selectiveLogic = ext.selectiveLogic or raw.selective_logic,
                    content = raw.content,
                    comment = raw.comment or raw.name,
                    order = raw.insertion_order or raw.order,
                    position = position,
                    depth = ext.depth,
                    role = ext.role,
                    constant = raw.constant,
                    disable = raw.enabled == false,
                    probability = ext.probability or raw.probability,
                    useProbability = ext.useProbability,
                    excludeRecursion = ext.exclude_recursion,
                    preventRecursion = ext.prevent_recursion,
                    delayUntilRecursion = ext.delay_until_recursion,
                    group = ext.group,
                    groupWeight = ext.group_weight,
                    groupOverride = ext.group_override,
                    scanDepth = ext.scan_depth,
                    caseSensitive = flag(ext.case_sensitive, raw.case_sensitive),
                    matchWholeWords = ext.match_whole_words,
                    sticky = ext.sticky,
                    cooldown = ext.cooldown,
                    delay = ext.delay,
                    automationId = ext.automation_id,
                }
                for k, v in pairs(raw) do if mapped[k] == nil then mapped[k] = v end end
                table.insert(out, WI.parse_entry(mapped))
            end
        end
    end
    return out
end

-- Convert entries back to a ST world file body.
function WI.to_world_file(entries, original_book)
    local out = { entries = {}, originalData = original_book }
    for i, e in ipairs(entries or {}) do
        local uid = e.uid or i
        local body = {}
        for k, v in pairs(e._raw or {}) do body[k] = v end
        for k, v in pairs({
            uid = uid,
            key = e.key,
            keysecondary = e.keysecondary,
            selective = e.selective,
            selectiveLogic = e.selectiveLogic,
            content = e.content,
            comment = e.comment,
            order = e.order,
            position = e.position,
            depth = e.depth,
            role = e.role,
            constant = e.constant,
            disable = e.disable,
            probability = e.probability,
            useProbability = e.useProbability,
            excludeRecursion = e.excludeRecursion,
            preventRecursion = e.preventRecursion,
            delayUntilRecursion = e.delayUntilRecursion,
            group = e.group,
            groupWeight = e.groupWeight,
            groupOverride = e.groupOverride,
            scanDepth = e.scanDepth,
            caseSensitive = e.caseSensitive,
            matchWholeWords = e.matchWholeWords,
            sticky = e.sticky,
            cooldown = e.cooldown,
            delay = e.delay,
        }) do
            body[k] = v
        end
        -- Removing an override must not resurrect it from the raw snapshot.
        body.scanDepth = e.scanDepth
        local null = require("json").util.null
        for _, key in ipairs({ "caseSensitive", "matchWholeWords" }) do
            if e[key] ~= nil or body[key] ~= null then body[key] = e[key] end
        end
        if e._file_key and e._raw.uid == nil then body.uid = nil end
        out.entries[e._file_key or tostring(uid)] = body
    end
    return out
end

-- === Key matching ===
-- `raw` is the text as written, `lower` its lowercase copy.

local ok_utf8, utf8 = pcall(require, "ffi/utf8proc")
local function fold(s)
    if ok_utf8 and s:find("[\128-\255]") then return utf8.lowercase(s, false) end
    return s:lower()
end

local function match_key(key, raw, lower, entry)
    if key == "" then return false end
    if key:match("^/.+/%a*$") then
        local re = Regex.parse(key)
        if re then
            local found = false
            re:gsub(raw, function(whole) found = true return whole end)
            return found
        end
    end
    local text, k = raw, key
    if not entry.caseSensitive then text, k = lower, fold(key) end
    if entry.matchWholeWords and not k:find("%s") then
        local at = 1
        while true do
            local a, b = text:find(k, at, true)
            if not a then return false end
            if not text:sub(math.max(1, a-1), a-1):find("[%w_]")
                and not text:sub(b+1, b+1):find("[%w_]") then return true end
            at = a + 1
        end
    end
    return text:find(k, 1, true) ~= nil
end

local function secondary_ok(entry, raw, lower)
    local secs = entry.keysecondary
    if not entry.selective or #secs == 0 then
        return true
    end
    local any, all = false, true
    for _i, k in ipairs(secs) do
        local hit = match_key(k, raw, lower, entry)
        any = any or hit
        all = all and hit
    end
    local logic = entry.selectiveLogic
    if logic == SELECTIVE_LOGIC.NOT_ALL then return not all end
    if logic == SELECTIVE_LOGIC.NOT_ANY then return not any end
    if logic == SELECTIVE_LOGIC.AND_ALL then return all end
    return any -- AND_ANY
end

-- Inclusion groups: one entry per group. An entry with groupOverride wins by
-- order, otherwise it is drawn by weight.
local function groups_of(entry)
    local names = {}
    for name in (entry.group or ""):gmatch("[^,]+") do
        name = name:match("^%s*(.-)%s*$")
        if name ~= "" then names[#names + 1] = name end
    end
    return names
end

local function pick_from_group(members)
    local best
    for _i, e in ipairs(members) do
        if e.groupOverride and (not best or e.order > best.order) then best = e end
    end
    if best then return best end
    local total = 0
    for _i, e in ipairs(members) do total = total + math.max(0, e.groupWeight or 100) end
    local roll = math.random() * total
    for _i, e in ipairs(members) do
        roll = roll - math.max(0, e.groupWeight or 100)
        if roll < 0 then return e end
    end
    return members[1]
end

-- `hits` in entry order; `taken` collects the groups already filled.
local function filter_groups(hits, taken)
    local members, names = {}, {}
    for _i, e in ipairs(hits) do
        for _j, name in ipairs(groups_of(e)) do
            if not members[name] then
                members[name] = {}
                names[#names + 1] = name
            end
            table.insert(members[name], e)
        end
    end
    local dropped = {}
    for _i, name in ipairs(names) do
        local alive = {}
        for _j, e in ipairs(members[name]) do
            if not dropped[e] then alive[#alive + 1] = e end
        end
        local winner = not taken[name] and #alive > 0 and pick_from_group(alive)
        for _j, e in ipairs(alive) do
            if e ~= winner then dropped[e] = true end
        end
    end
    local out = {}
    for _i, e in ipairs(hits) do
        if not dropped[e] then
            out[#out + 1] = e
            for _j, name in ipairs(groups_of(e)) do taken[name] = true end
        end
    end
    return out
end

-- === Scan ===

-- entries: array of parsed entries; opts see header.
function WI.scan(entries, opts)
    opts = opts or {}
    local old = opts.state or {}
    local state, dirty = {}, false
    for _, key in ipairs({ "sticky", "cooldown", "last_active" }) do
        state[key] = {}
        for uid, value in pairs(type(old[key]) == "table" and old[key] or {}) do
            if type(value) == "number" then state[key][uid] = value end
        end
    end
    local function set(kind, uid, value)
        if state[kind][uid] ~= value then state[kind][uid], dirty = value, true end
    end
    local msg_count = tonumber(opts.msg_count) or 0
    local max_recursion = tonumber(opts.max_recursion) or 3
    local budget, used = tonumber(opts.budget) or 0, 0
    local buffer_raw, buffer_lower = "", ""
    local base = {}
    local function text_for(e)
        if not base[e] then
            local depth = e.scanDepth or opts.scan_depth
            local raw = depth and opts.last_n and opts.last_n(depth) or opts.text or ""
            if depth ~= 0 then
                if opts.extra_text then raw = raw .. "\n" .. opts.extra_text end
                for flag, value in pairs(opts.match_fields or {}) do
                    if e._raw and e._raw[flag] and value ~= "" then raw = raw .. "\n" .. value end
                end
            end
            base[e] = {raw, fold(raw)}
        end
        if e.excludeRecursion then return base[e][1], base[e][2] end
        return base[e][1] .. buffer_raw, base[e][2] .. buffer_lower
    end

    -- Recursion loop
    local activated_map = {}   -- uid → entry
    local activated_order = {}
    local pending = {}
    local rolled = {}          -- uid → probability outcome (rolled once per
                               -- scan: retrying per recursion step would turn
                               -- p=50% into ~87% over 4 steps)
    for _, e in ipairs(entries or {}) do
        local triggers = e._raw and e._raw.triggers
        local enabled = type(triggers) ~= "table" or #triggers == 0
        for _, trigger in ipairs(type(triggers) == "table" and triggers or {}) do
            if trigger == (opts.trigger or "normal") then enabled = true; break end
        end
        if enabled and not e.disable then table.insert(pending, e) end
    end

    local taken_groups = {}
    for step = 0, max_recursion do
        local new_hits = {}
        local waiting = false
        for _, e in ipairs(pending) do
            local uid = e.state_id or tostring(e.uid)
            if not activated_map[uid] then
                local ok = false
                -- delayUntilRecursion waits for its recursion level, and
                -- excludeRecursion entries only look at the first pass.
                local level = e.delayUntilRecursion == true and 1 or tonumber(e.delayUntilRecursion) or 0
                local sticky = (state.sticky[uid] or -1) >= msg_count
                if sticky then
                    ok = true
                elseif step < level then
                    waiting = true
                elseif not (e.excludeRecursion and step > level) then
                    -- Timed effects
                    local in_cooldown = (state.cooldown[uid] or 0) > msg_count
                    local in_delay = msg_count < (e.delay or 0)
                    if not in_cooldown and not in_delay then
                        if e.constant then
                            ok = true
                        else
                            local raw, lower = text_for(e)
                            for _, k in ipairs(e.key) do
                                if match_key(k, raw, lower, e) then
                                    ok = true
                                    break
                                end
                            end
                            if ok then
                                ok = secondary_ok(e, raw, lower)
                            end
                        end
                    end
                end
                if ok and not sticky and e.useProbability and (e.probability or 100) < 100 then
                    if rolled[uid] == nil then
                        rolled[uid] = math.random(1, 100) <= e.probability
                    end
                    ok = rolled[uid]
                end
                if ok then
                    new_hits[#new_hits + 1] = e
                end
            end
        end
        -- Continuing sticky entries own their groups before this turn's lottery.
        local sticky, fresh = {}, {}
        for _, e in ipairs(new_hits) do
            local target = (state.sticky[e.state_id or tostring(e.uid)] or -1) >= msg_count and sticky or fresh
            target[#target + 1] = e
        end
        new_hits = filter_groups(sticky, taken_groups)
        for _, e in ipairs(filter_groups(fresh, taken_groups)) do new_hits[#new_hits + 1] = e end
        table.sort(new_hits, function(a,b)
            if a.order ~= b.order then return a.order > b.order end
            return tostring(a.uid) > tostring(b.uid)
        end)
        local exceeded = false
        if #new_hits == 0 and not waiting then break end
        for _i, e in ipairs(new_hits) do
            local uid = e.state_id or tostring(e.uid)
            local cost = math.ceil(#e.content / 4)
            if budget > 0 and used + cost > budget and not (e._raw and e._raw.ignoreBudget) then
                exceeded = true
            elseif not exceeded or (e._raw and e._raw.ignoreBudget) then
                used = used + cost
                activated_map[uid] = e
                table.insert(activated_order, e)
                -- timed effects update
                if (e.sticky or 0) > 0 and (state.sticky[uid] or -1) < msg_count then
                    set("sticky", uid, msg_count + e.sticky)
                end
                if (e.cooldown or 0) > 0 then set("last_active", uid, msg_count) end
                -- recursion buffer (both cases)
                if not e.preventRecursion and e.content ~= "" then
                    buffer_raw = buffer_raw .. "\n" .. e.content
                    buffer_lower = buffer_lower .. "\n" .. fold(e.content)
                end
            end
        end
        if exceeded then break end
    end

    -- Cooldown: mark entries that just deactivated
    for _, e in ipairs(entries or {}) do
        local uid = e.state_id or tostring(e.uid)
        local was = state.last_active[uid]
        if was and was == msg_count - 1 and (e.cooldown or 0) > 0 then
            set("cooldown", uid, msg_count + e.cooldown)
        end
    end

    -- Priority for the budget: higher order first (ST's b.order - a.order),
    -- by uid for determinism. The text is emitted in the reverse direction.
    table.sort(activated_order, function(a, b)
        if a.order ~= b.order then return a.order > b.order end
        return tostring(a.uid) > tostring(b.uid)
    end)

    -- Prune bookkeeping for uids that no longer exist in this lorebook:
    -- without this the persisted state grows forever and inflates every
    -- header read of the chat file.
    local known = {}
    for _, e in ipairs(entries or {}) do
        known[e.state_id or tostring(e.uid)] = true
    end
    for _, key in ipairs({ "sticky", "cooldown", "last_active" }) do
        local t = state[key]
        if type(t) == "table" then
            for uid in pairs(t) do
                if not known[uid] then
                    set(key, uid, nil)
                end
            end
        end
    end

    local emitted = activated_order

    -- ST inserts in priority order at the front, so the highest order ends up
    -- last, closest to the chat.
    local before_parts, after_parts, injections = {}, {}, {}
    local slots, outlets = {}, {}
    local slot_names = { [POSITION.AN_TOP] = "note_before", [POSITION.AN_BOTTOM] = "note_after",
        [POSITION.EM_TOP] = "example_before", [POSITION.EM_BOTTOM] = "example_after" }
    for i = #emitted, 1, -1 do
        local e = emitted[i]
        local pos = tonumber(e.position) or POSITION.BEFORE
        if pos == POSITION.AT_DEPTH then
            table.insert(injections, {
                content = e.content,
                depth = e.depth,
                role = (e.role == 1 and "user") or (e.role == 2 and "assistant") or "system",
            })
        elseif pos == POSITION.OUTLET then
            local name = e.outletName or (e._raw and e._raw.outletName)
            if type(name) == "string" and name ~= "" then
                outlets[name] = outlets[name] or {}
                table.insert(outlets[name], e.content)
            end
        elseif slot_names[pos] then
            local name = slot_names[pos]
            slots[name] = slots[name] or {}
            table.insert(slots[name], e.content)
        elseif pos == POSITION.AFTER then
            table.insert(after_parts, e.content)
        else
            table.insert(before_parts, e.content)
        end
    end

    for key, value in pairs(outlets) do outlets[key] = table.concat(value, "\n") end
    for key, value in pairs(slots) do slots[key] = table.concat(value, "\n") end
    slots.outlets = outlets
    return {
        slots = slots,
        before = table.concat(before_parts, "\n"),
        after = table.concat(after_parts, "\n"),
        injections = injections,
        activated = emitted,
        state = state,
        changed = dirty,
    }
end

-- Chat activation: read the chat's lorebook config, scan the recent history
-- and return { before, after, injections } for Models.build_messages.
-- app needs: state.current_chat_path, state.messages, _active_persona_description().
function WI.active_context(app, character, history, trigger)
    local path = app.state.current_chat_path
    if not path then return nil end
    local Storage = require("kt/files/storage")
    local header = Storage.chat_header(path)
    local meta = header and (header.chat_metadata or header)
    local cfg = meta and meta.world_info
    if type(cfg) ~= "table" then cfg = {} end
    local selected = type(cfg.selected) == "string" and cfg.selected ~= "" and cfg.selected or nil

    local entries = {}
    if selected then
        local world = Storage.load_world(selected)
        if world then
            entries = WI.parse_world(world)
        elseif type(character) == "table" and character.character_book then
            entries = WI.from_character_book(character.character_book)
        end
    end
    -- The persona's lorebook joins the chat's; its ids are kept apart so the
    -- timed effects of both do not mix.
    local persona_ok, persona = pcall(function() return app:_active_persona() end)
    local own = persona_ok and persona and persona.lorebook
    if own and own ~= selected then
        for _i, e in ipairs(WI.parse_world(Storage.load_world(own))) do
            e.state_id = "persona:" .. #own .. ":" .. own .. ":" .. tostring(e.uid)
            entries[#entries + 1] = e
        end
    end
    if #entries == 0 then
        return nil
    end

    local depth = tonumber(cfg.depth) or 2
    local msgs = history or app.state.messages or {}
    local text_by_depth = {}
    local function recent(n)
        n = math.max(0, math.min(1000, math.floor(n)))
        if text_by_depth[n] then return text_by_depth[n] end
        local lines = {}
        for i = #msgs, 1, -1 do
            if #lines >= n then break end
            local m = msgs[i]
            if m.role ~= "system" and m.hidden ~= true then lines[#lines + 1] = tostring(m.content or "") end
        end
        for i = 1, math.floor(#lines / 2) do
            local j = #lines - i + 1
            lines[i], lines[j] = lines[j], lines[i]
        end
        text_by_depth[n] = table.concat(lines, "\n")
        return text_by_depth[n]
    end
    character = character or {}
    local dp = (character.extensions or {}).depth_prompt
    local result = WI.scan(entries, {
        last_n = recent, scan_depth = depth, trigger = trigger,
        match_fields = {
            matchPersonaDescription = persona_ok and persona and persona.description or "",
            matchCharacterDescription = character.description or "",
            matchCharacterPersonality = character.personality or "",
            matchCharacterDepthPrompt = type(dp) == "table" and dp.prompt or "",
            matchScenario = character.scenario or "", matchCreatorNotes = character.creator_notes or "",
        },
        budget = tonumber(cfg.budget) or 0, msg_count = #msgs,
        state = type(cfg.state) == "table" and cfg.state or {},
    })
    -- A proposed user turn is a preview: evaluating lore must not consume its timers.
    if result.changed and trigger ~= "impersonate" then
        require("kt/files/chat_repo").update(path, function(chat)
            local cm = chat.header and chat.header.chat_metadata
            if not cm then return false end
            cm.world_info = cm.world_info or {}
            cm.world_info.state = result.state
        end)
    end

    return {
        slots = result.slots,
        before = result.before,
        after = result.after,
        injections = result.injections,
        activated = result.activated,
        selected = selected,
        persona_lorebook = own,
    }
end

return WI
