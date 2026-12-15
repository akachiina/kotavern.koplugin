-- Light session diagnostics.
--
-- A marker file records that a KOTavern session is running; a clean close
-- rewrites it as finished. If the next open finds it still unfinished, the
-- previous session ended abnormally (killed, crashed, battery). That is only a
-- FACT about the session, never a verdict on the cause: KOReader, the kernel
-- or another plugin can end it just as well.
--
-- Next to it a small ring of recent actions (page names, generation and book
-- events) is kept. Writes are throttled (one small file, at most every
-- WRITE_GAP seconds, plus suspend/close) so e-ink flash storage is not worn.
-- Nothing private is stored: no chat text, prompts, names, paths or keys.

local Util = require("kt/core/util")

local Diag = {}

local MAX_NOTES = 40
local NOTE_LEN = 80
local WRITE_GAP = 20

local S = {
    dir = nil,
    info = {},      -- facts that rarely change (version, device, chat mode, flags)
    state = {},     -- volatile facts (page, generating, ...)
    notes = {},
    started = nil,
    last_write = 0,
    writes = 0,
    dirty = false,
    previous = nil,
}

local function now() return os.time() end

local function dir()
    if S.dir then return S.dir end
    local ok, Storage = pcall(require, "kt/files/storage")
    if not ok then return nil end
    S.dir = Storage.data_dir() .. "/diag"
    return S.dir
end

local function marker_path()
    local d = dir()
    return d and (d .. "/session.json") or nil
end

local function ensure_dir()
    local d = dir()
    if not d then return false end
    local lfs = require("libs/libkoreader-lfs")
    if lfs.attributes(d, "mode") ~= "directory" then
        pcall(lfs.mkdir, d)
    end
    return lfs.attributes(d, "mode") == "directory"
end

-- Memory facts straight from /proc (nil when the kernel lacks them).
local function read_memory()
    local mem = {}
    local f = io.open("/proc/self/statm", "r")
    if f then
        local _size, rss = f:read("*number", "*number")
        f:close()
        if rss then mem.rss_mb = math.floor(rss * 4 / 1024) end
    end
    local m = io.open("/proc/meminfo", "r")
    if m then
        for line in m:lines() do
            local k, v = line:match("^(%w+):%s+(%d+)")
            if k == "MemAvailable" then mem.avail_mb = math.floor(tonumber(v) / 1024) end
            if k == "MemTotal" then mem.total_mb = math.floor(tonumber(v) / 1024) end
        end
        m:close()
    end
    return mem
end

local function snapshot(clean)
    local state = {}
    for k, v in pairs(S.state) do state[k] = v end
    return {
        clean = clean,
        started = S.started,
        updated = now(),
        info = S.info,
        state = state,
        mem = read_memory(),
        notes = S.notes,
    }
end

local function write(clean)
    local path = marker_path()
    if not path or not ensure_dir() then return false end
    local ok, encoded = pcall(require("json").encode, snapshot(clean))
    if not ok then return false end
    S.writes = S.writes + 1
    S.last_write = now()
    S.dirty = false
    return Util.write_file(path, encoded) and true or false
end

local function trim(text)
    text = tostring(text or ""):gsub("[%c]+", " ")
    if #text > NOTE_LEN then text = text:sub(1, NOTE_LEN) end
    return text
end

-- Start a session. `info` carries version/device/chat mode/flags.
function Diag.begin(info)
    S.previous = nil
    local path = marker_path()
    if path then
        local f = io.open(path, "rb")
        if f then
            local raw = f:read("*a")
            f:close()
            local ok, data = pcall(Util.decode_json, raw)
            if ok and type(data) == "table" then
                S.previous = Util.clean_json(data)
            end
        end
    end
    S.info = info or {}
    S.state = {}
    S.notes = {}
    S.started = now()
    S.last_write = 0
    write(false)
end

-- Record one action. Cheap: memory only, a throttled write at most.
function Diag.note(text)
    S.notes[#S.notes + 1] = { t = now(), text = trim(text) }
    if #S.notes > MAX_NOTES then table.remove(S.notes, 1) end
    S.dirty = true
    if S.started and now() - S.last_write >= WRITE_GAP then write(false) end
end

-- A note with the memory of the moment: the KOReader process (rss) and the
-- Lua heap alone, so the report tells native memory from Lua tables.
function Diag.mark(text)
    local mem = read_memory()
    Diag.note(string.format("%s | rss %s MB, lua %d MB, free %s MB", text,
        tostring(mem.rss_mb or "?"), math.floor(collectgarbage("count") / 1024), tostring(mem.avail_mb or "?")))
end

-- Update a volatile fact (page, generating, chat mode...).
function Diag.set(key, value)
    if S.state[key] == value then return end
    S.state[key] = value
    S.dirty = true
end

function Diag.set_info(key, value) S.info[key] = value end

-- Persist now when something changed (suspend, flush); `force` always writes.
function Diag.flush(force)
    if not S.started then return end
    if force or S.dirty then write(false) end
end

-- Clean end of the session.
function Diag.finish()
    if not S.started then return end
    write(true)
    S.started = nil
end

-- What the previous session left behind: nil on a first run.
function Diag.previous() return S.previous end

function Diag.notes() return S.notes end

local function stamp(t)
    return t and os.date("%Y-%m-%d %H:%M:%S", t) or "?"
end

-- Plain-text report for the Debug screen: facts only.
function Diag.report()
    local out = {}
    local function add(s) out[#out + 1] = s end
    local info = S.info
    add("version: " .. tostring(info.version or "?"))
    if info.koreader then add("koreader: " .. tostring(info.koreader)) end
    if info.device then add("device: " .. tostring(info.device)) end
    if info.chat_mode then add("chat mode: " .. tostring(info.chat_mode)) end
    if info.experimental_themes ~= nil then
        add("experimental themes: " .. tostring(info.experimental_themes))
    end
    local mem = read_memory()
    add(string.format("memory now: rss %s MB, available %s MB of %s MB",
        tostring(mem.rss_mb or "?"), tostring(mem.avail_mb or "?"), tostring(mem.total_mb or "?")))
    local prev = S.previous
    if not prev then
        add("previous session: none recorded")
    else
        add("previous session: " .. (prev.clean and "ended normally" or "interrupted")
            .. " (started " .. stamp(prev.started) .. ", last record " .. stamp(prev.updated) .. ")")
        if not prev.clean then
            local st = prev.state or {}
            add("  last page: " .. tostring(st.page or "?")
                .. ", generating: " .. tostring(st.generating == true)
                .. ", book open: " .. tostring(st.book == true))
            local pm = prev.mem or {}
            add(string.format("  memory at last record: rss %s MB, available %s MB",
                tostring(pm.rss_mb or "?"), tostring(pm.avail_mb or "?")))
            add("  This only says the session did not close normally; KOReader, "
                .. "the system or another plugin may be the cause.")
        end
        local notes = prev.notes or {}
        local from = math.max(1, #notes - 11)
        if #notes > 0 then add("  recent actions:") end
        for i = from, #notes do
            add("    " .. stamp(notes[i].t) .. " " .. tostring(notes[i].text))
        end
    end
    return table.concat(out, "\n")
end

-- Test hooks.
function Diag._reset(d)
    S.dir = d
    S.info, S.state, S.notes = {}, {}, {}
    S.started, S.last_write, S.dirty, S.previous = nil, 0, false, nil
end
function Diag._writes() return S.writes end

return Diag
