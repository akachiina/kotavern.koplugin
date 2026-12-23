-- Run from the plugin root with Lua or LuaJIT. The simulated disk stores ST
-- records, not references to live messages, and can refuse writes on demand.
package.loaded["kt/core/i18n"] = { t = function(text) return text end }
local Models = require("kt/domain/models")
local function clone(t)
    if type(t) ~= "table" then return t end
    local out = {}
    for k, v in pairs(t) do out[k] = clone(v) end
    return out
end
local rows, writable, seq = {}, true, 0
local Repo = { new_id = function() seq = seq + 1; return "m" .. seq end }
function Repo.load()
    local messages = {}
    for i, row in ipairs(rows) do messages[i] = Models.from_st_message(clone(row)) end
    return { header = { chat_metadata = {} }, messages = messages }
end
local function encode(m) return clone(Models.to_st_message(m)) end
function Repo.append(_, m)
    if not writable then return false end
    rows[#rows+1] = encode(m)
    return true
end
function Repo.replace(_, m)
    if not writable then return false end
    for i, r in ipairs(rows) do
        if r.extra.kt_id == m.id then rows[i] = encode(m); return true end
    end
    return false
end
function Repo.update(_, fn)
    local c = Repo.load()
    if not writable or fn(c) == false then return false end
    rows = {}
    for i, m in ipairs(c.messages) do rows[i] = encode(m) end
    return true
end
package.loaded["kt/files/chat_repo"] = Repo
local Session = require("kt/domain/chat_session")
local Generation = require("kt/domain/generation")
local session, gen = Session.open("test"), Generation.new()
local user = assert(session:add({ role = "user", content = "prompt" }))
local rec = assert(session:add({ role = "assistant", content = "one", swipes = { "one", "two" }, swipe_id = 1 }))
writable = false
assert(not session:set_text(rec, "edit") and rec.content == "one" and rec.swipes[1] == "one")
assert(not session:swipe(rec, 2) and rec.swipe_id == 1)
assert(not session:add_swipe(rec, "three") and #rec.swipes == 2)
assert(not session:edit_and_truncate(1,"new") and user.content == "prompt" and #session.messages == 2)
assert(not session:move(2,-1) and session.messages[2] == rec)
assert(not session:delete(2) and not session:remove(rec) and session.messages[2] == rec)
local calls, result, now = 0, nil, 0
local function job(kind,target)
    return { kind = kind, target = target, session = session, speaker = "Test", streaming = true,
        clock = function() return now end, client = { start_stream = function() calls = calls + 1; return "s" end },
        on_finish = function(_, r) result = r end }
end
assert(not gen:start(job("reply")) and calls == 0 and result.status == "failed" and result.storage_error)
writable = true
local j = job("reply")
assert(gen:start(j)); writable = false
gen:finish(j, { status = "done", text = "unsaved" })
assert(result.status == "failed" and result.unsaved_text == "unsaved")
assert(session.messages[3].content == "" and Repo.load().messages[3].content == "")
writable = true
assert(session:delete(3))
for _, spec in ipairs({ {"reply","X","Y"}, {"regenerate","R","S"}, {"continue","++","--"} }) do
    local kind, primary, second = spec[1], spec[2], spec[3]
    local m = session.messages[#session.messages]
    j = job(kind,kind ~= "reply" and m or nil); assert(gen:start(j)); now = now + 1.25
    local prefix = kind == "continue" and j.base or ""
    gen:finish(j, {status = "done", text = primary, choices = { primary, second }, usage = {completion_tokens=3}})
    local saved = Repo.load().messages[#session.messages]
    assert(result.status == "done" and saved.content == prefix..primary)
    assert(saved.gen_ms == 1250 and saved.completion_tokens == 3)
    assert(saved.swipes[#saved.swipes] == prefix..second)
end
print("Chat transaction and generation regressions passed")
