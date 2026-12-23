-- Regex scripts, in two formats:
--   native: { scriptName, find (Lua pattern), replace ($1..$9),
--             placement = "display"|"prompt"|"both", disabled }
--   SillyTavern: { scriptName, findRegex ("/js regex/flags"), replaceString,
--             trimStrings, placement = { 1 user, 2 AI }, markdownOnly,
--             promptOnly, minDepth, maxDepth, substituteRegex, disabled }
-- Scripts never change the stored chat: they act on what is shown and on what
-- is sent. (SillyTavern also rewrites the file when a script is neither
-- markdownOnly nor promptOnly; applying it on both sides looks the same.)
--
-- RE.apply(text, scripts, side, msg) -> text
--   side: "display" | "prompt"
--   msg:  { role, depth (0 = newest), macros = function(text) }

local Regex = require("kt/domain/regex")

local RE = {}

local USER_INPUT, AI_OUTPUT = 1, 2

local compiled, compiled_count = {}, 0
local function compile(source)
    local entry = compiled[source]
    if entry == nil then
        if compiled_count > 200 then compiled, compiled_count = {}, 0 end
        local re, why = Regex.parse(source)
        entry = { re = re, why = why }
        compiled[source] = entry
        compiled_count = compiled_count + 1
    end
    return entry.re, entry.why
end

function RE.is_st(script)
    return type(script) == "table" and type(script.findRegex) == "string"
end

local function placed(script, value)
    for _i, p in ipairs(type(script.placement) == "table" and script.placement or {}) do
        if tonumber(p) == value then return true end
    end
    return false
end

-- true, or false and why the script cannot run here.
function RE.check(script)
    if not RE.is_st(script) then return true end
    if not (placed(script, USER_INPUT) or placed(script, AI_OUTPUT)) then
        return false, "placement"
    end
    -- Macros in the pattern are only known when it runs.
    if (tonumber(script.substituteRegex) or 0) > 0 then return true end
    local re, why = compile(script.findRegex)
    if not re then return false, why end
    return true
end

local function applies(script, side, msg)
    if script.markdownOnly and side ~= "display" and not script.promptOnly then return false end
    if script.promptOnly and side ~= "prompt" and not script.markdownOnly then return false end
    if msg.role == "user" then
        if not placed(script, USER_INPUT) then return false end
    elseif msg.role == "assistant" then
        if not placed(script, AI_OUTPUT) then return false end
    else
        return false
    end
    local depth = tonumber(msg.depth)
    if depth then
        local low, high = tonumber(script.minDepth), tonumber(script.maxDepth)
        if low and low >= 0 and depth < low then return false end
        if high and high >= 0 and depth > high then return false end
    end
    return true
end

local function escape_regex(text)
    return (text:gsub("[%^%$%.%*%+%?%(%)%[%]%{%}%|%\\/]", "\\%0"))
end

local function remove_all(text, needles)
    for _i, needle in ipairs(type(needles) == "table" and needles or {}) do
        needle = tostring(needle)
        if needle ~= "" then
            local pattern = needle:gsub("%p", "%%%0")
            text = text:gsub(pattern, "")
        end
    end
    return text
end

local function apply_st(text, script, msg)
    local source = script.findRegex
    local mode = tonumber(script.substituteRegex) or 0
    if mode > 0 and msg.macros and source:find("{{", 1, true) then
        source = source:gsub("{{[^{}]*}}", function(macro)
            local value = msg.macros(macro)
            return mode == 2 and escape_regex(value) or value
        end)
    end
    local re = compile(source)
    if not re then return text end
    local replacement = tostring(script.replaceString or ""):gsub("{{[mM][aA][tT][cC][hH]}}", "$0")
    local with_macros = msg.macros and replacement:find("{{", 1, true)
    local out = re:gsub(text, function(whole, captures)
        local result = replacement:gsub("%$(%d%d?)", function(digits)
            local n = tonumber(digits)
            local rest = ""
            -- "$12" with fewer groups means group 1 followed by "2".
            if n > re.groups and #digits == 2 then
                n, rest = tonumber(digits:sub(1, 1)), digits:sub(2)
            end
            local value = n == 0 and whole or captures[n]
            if not value then return "$" .. digits end
            return remove_all(value, script.trimStrings) .. rest
        end)
        if with_macros then result = msg.macros(result) end
        return result
    end)
    return out
end

local function apply_native(text, script, side)
    if type(script.find) ~= "string" or script.find == "" then return text end
    local where = script.placement
    if not (where == nil or where == "both" or where == side) then return text end
    local repl = tostring(script.replace or ""):gsub("%$(%d+)", "%%%1")
    local ok, result = pcall(string.gsub, text, script.find, repl)
    return ok and result or text
end

function RE.apply(text, scripts, side, msg)
    text = tostring(text or "")
    for _i, script in ipairs(scripts or {}) do
        if type(script) == "table" and not script.disabled then
            if not RE.is_st(script) then
                text = apply_native(text, script, side)
            elseif msg and applies(script, side, msg) then
                text = apply_st(text, script, msg)
            end
        end
    end
    return text
end

-- An imported SillyTavern preset keeps its extension data with the other
-- fields it does not map.
function RE.preset_scripts(preset)
    local holder = preset and (preset.extensions
        or (type(preset.st_fields) == "table" and preset.st_fields.extensions))
    local scripts = type(holder) == "table" and holder.regex_scripts
    return type(scripts) == "table" and scripts or {}
end

-- How many scripts there are and the names of those that cannot run.
function RE.report(scripts)
    local failed = {}
    for _i, script in ipairs(scripts or {}) do
        if not RE.check(script) then failed[#failed + 1] = tostring(script.scriptName or "?") end
    end
    return #(scripts or {}), failed
end

-- The scripts in effect: the user's, then the preset's, then the card's.
function RE.effective(global, preset, character)
    local list = {}
    local function add(scripts)
        for _i, script in ipairs(type(scripts) == "table" and scripts or {}) do
            if type(script) == "table" then list[#list + 1] = script end
        end
    end
    add(global)
    add(RE.preset_scripts(preset))
    add(character and type(character.extensions) == "table" and character.extensions.regex_scripts)
    return list
end

-- Changes whenever the outcome of the scripts may change.
function RE.signature(scripts)
    local parts = {}
    for _i, s in ipairs(scripts or {}) do
        local where = s.placement
        if type(where) == "table" then where = table.concat(where, ",") end
        parts[#parts + 1] = table.concat({
            tostring(s.findRegex or s.find), tostring(s.replaceString or s.replace),
            tostring(where), tostring(s.disabled), tostring(s.markdownOnly),
            tostring(s.promptOnly), tostring(s.minDepth), tostring(s.maxDepth),
            tostring(s.substituteRegex),
            type(s.trimStrings) == "table" and table.concat(s.trimStrings, "\3") or "",
        }, "\1")
    end
    return table.concat(parts, "\2")
end

-- The deepest depth any script cares about, or nil when depth never matters.
function RE.depth_cap(scripts)
    local cap
    for _i, s in ipairs(scripts or {}) do
        local high = tonumber(s.maxDepth)
        local low = tonumber(s.minDepth)
        if low and low > 0 then cap = math.max(cap or 0, low) end
        if high and high >= 0 then cap = math.max(cap or 0, high) end
    end
    return cap
end

-- A decoded SillyTavern regex file: one script or a list of them.
function RE.from_file(data)
    if RE.is_st(data) then return { data } end
    if type(data) ~= "table" then return nil end
    local list = {}
    for _i, item in ipairs(data) do
        if RE.is_st(item) then list[#list + 1] = item end
    end
    if #list == 0 then return nil end
    return list
end

return RE
