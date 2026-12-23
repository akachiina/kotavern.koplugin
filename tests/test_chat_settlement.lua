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
-- Hiding changes prompt membership, not role, identity, swipes or text.
for i, msg in ipairs({user, rec}) do
    local function contains(m)
        for _, row in ipairs(Models.build_messages({}, "", {m}, {})) do
            if row.content == msg.content then return true end
        end
        return false
    end
    assert(session:set_hidden(msg, true) and msg.hidden and not contains(msg))
    local reopened = assert(Session.open("test"))
    local turn = reopened.messages[i]
    assert(turn.id == msg.id and turn.role == msg.role and turn.hidden and not contains(turn))
    writable = false
    assert(not reopened:set_hidden(turn, false) and turn.hidden and Repo.load().messages[i].hidden)
    writable = true
    assert(reopened:set_hidden(turn, false))
    local restored = Repo.load().messages[i]
    assert(not restored.hidden and restored.id == msg.id and restored.role == msg.role and contains(restored))
    session.messages[i] = turn
end
user, rec = session.messages[1], session.messages[2]
-- The original role in legacy internal JSONL must survive migration to ST
-- even if a different operation rewrites the chat before it is opened.
for _, role in ipairs({"user", "assistant"}) do
    local raw = {role="system", hidden=true, _orig_role=role, content="Legacy turn"}
    local migrated = Models.from_st_message(Models.to_st_message(raw))
    assert(migrated.role==role and migrated.hidden)
    local turn = assert(session:add(Models.normalize_message(raw)))
    assert(turn.role==role and session:set_hidden(turn,false))
    local stored = Repo.load().messages[3]
    assert(stored.role==role and not stored.hidden and stored.content=="Legacy turn")
    assert(session:delete(3))
end
-- Imported ST files need no KOTavern-specific marker.
for _, row in ipairs({
    { st={is_user=true, is_system=true, name="Writer", mes="Imported"}, role="user" },
    { st={is_user=false, is_system=true, name="Ash", mes="Imported"}, role="assistant" },
    { st={is_user=false, is_system=true, name="System", mes="Private"}, role="system" },
}) do
    local m = assert(session:add(Models.from_st_message(row.st)))
    assert(m.role==row.role and m.hidden)
    assert(session:set_hidden(m, false)==(row.role~="system"))
    local restored = Repo.load().messages[3]
    assert(restored.role==row.role and (restored.hidden==true)==(row.role=="system"))
    assert(session:delete(3))
end
local note = assert(session:add({role="system", name="System", content="Private annotation"}))
local reopened = assert(Session.open("test"))
assert(not session:set_hidden(note, false) and not reopened:set_hidden(reopened.messages[3], false))
assert(Repo.load().messages[3].role == "system" and session:delete(3))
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
