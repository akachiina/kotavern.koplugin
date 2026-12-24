-- Standalone LuaJIT policy checks, plus an optional native KOReader harness.
local q = ...
local M = dofile((type(q) == "table" and q.plugin_path or ".") .. "/extensions/memory/policy.lua")
local function check(condition, name)
    assert(condition, name)
    print("PASS", name)
end
local function messages(n)
    local out = {}
    for i = 1, n do
        out[i] = {id = "fixture-" .. i, role = i % 2 == 1 and "user" or "assistant",
            content = "Source message " .. i, extra = {}}
    end
    return out
end
local function save(meta, list, text, at, offset)
    local rec = M.reconcile(meta, list, nil, true)
    offset = offset or 0
    rec = M.record_new(rec, text, at, offset, offset > 0 and M.partial_key(list[at + 1]) or nil)
    M.write_record(rec, list)
    meta.memory = rec
    return rec
end

local list, meta = messages(7), {}
save(meta, list, "Earlier", 2)
save(meta, list, "Future", 5)
check(list[2].extra.memory == "Earlier" and list[5].extra.memory == "Future",
    "preserve earlier ST memory mirrors across saves")
local branch = {list[1], list[2], list[3]}
local recovered = M.reconcile(meta, branch)
check(recovered.text == "Earlier" and recovered.at == 2,
    "branch cannot inject future header even when the current summary is not in the branch")
check(M.reconcile(meta, {list[1], list[2]}).text == "", "branch excludes checkpoint on newest message")
list[4].content = "Edited source"
recovered = M.reconcile(meta, list, 4, true)
check(recovered.text == "Earlier" and list[5].extra.memory == nil, "edit drops dependent summary and mirror")
check(M.reconcile(meta, list).text == "Earlier", "reopen rejects stale header")
list[4].content = "Source message 4"
save(meta, list, "Partial", 2, 5)
check(list[2].extra.memory == "Earlier", "partial summary retains prior complete ST checkpoint")
list[3].content = "Swiped source"
check(M.reconcile(meta, list).text == "Earlier", "changed partial source rolls back summary, not just offset")
save(meta, list, "New summary", 5)
table.remove(list, 3)
check(M.reconcile(meta, list).text == "Earlier", "deletion invalidates future prefix")
local imported = messages(7)
imported[2].extra.memory = "ST older"
imported[4].extra.memory = "ST newer"
local imported_rec = M.reconcile({}, imported, nil, true)
check(imported_rec.text == "ST newer" and M.restore(imported_rec).text == "ST older",
    "import ST checkpoints and support undo")
M.write_record(M.restore(imported_rec), imported)
check(imported[2].extra.memory == "ST older" and imported[4].extra.memory == nil,
    "restoring an earlier checkpoint removes only later ST mirrors")
local cleared = M.record_new(imported_rec, "", 0)
M.write_record(cleared, imported)
check(M.reconcile({memory = cleared}, imported).text == "" and imported[2].extra.memory == nil,
    "explicit clear does not revive an old ST mirror")
local legacy = {memory = {text = "Future", at = 5, history = {{text = "Earlier", at = 1}}}}
check(M.reconcile(legacy, messages(3)).text == "Earlier", "legacy future header also rejected")

-- Called by tests' native desktop fixture with real app, storage and API.
if type(q) == "table" and q.app then
    local app, S = q.app, q.storage
    local X = require("kt/platform/extensions")
    X.set_enabled(app.state.settings, "memory", true)
    app:load_extensions()
    local path = assert(S.create_chat("Synthetic", nil, "Memory parity").path)
    for i = 1, 7 do
        assert(S.append_message(path, i % 2 == 1 and "user" or "assistant", "Fixture " .. i))
    end
    assert(app:_load_chat_state("Synthetic", path, nil))
    local api = assert(X.loaded_entry("memory").api)
    local memory = assert(api.services.require("memory", 1))
    memory.set("enabled", true)
    memory.set_paused(true)
    local generate, request = api.generate
    api.generate = function(spec) request = spec; return {status = "running"} end
    check(memory.summarize(false) and request, "manual summary starts while automatic updates are paused")
    -- Both panels use the public actions. A stale row from A must not
    -- cancel A while viewing B, nor cancel a newer task after returning.
    local function row(text)
        local page=memory.page(api,{params={chat=true}})
        for _,section in ipairs(page.sections) do
            for _,r in ipairs(section.rows) do if r.text==text then return r end end
        end
    end
    local owner_cancel=assert(row(api.t("Cancel")))
    local calls, real_cancel=0,api.cancel
    api.cancel=function() calls=calls+1;return true end
    local other=assert(S.create_chat("Synthetic",nil,"Independent memory").path)
    assert(app:_load_chat_state("Synthetic",other,nil))
    check(not row(api.t("Cancel")) and row(api.t("Generate summary")).subtext==api.t("Summarizing another chat."),
        "other chat shows waiting, not cancel")
    owner_cancel.on_tap()
    check(calls==0 and not memory.cancel(),"foreign chat cannot cancel a task from the source")
    assert(app:_load_chat_state("Synthetic",path,nil))
    request.on_done("Requested summary")
    check(memory.record().text == "Requested summary" and memory.record().paused,
        "manual summary persists without resuming automatic updates")
    memory.clear()
    memory.set_paused(false)
    check(memory.summarize(false), "second manual request starts")
    owner_cancel.on_tap()
    check(calls==0 and memory.busy,"old cancel row cannot cancel a new task")
    api.cancel=real_cancel
    memory.set_paused(true)
    request.on_done("Obsolete")
    check(memory.record().text == "", "pausing after the request still invalidates its result")
    memory.set_paused(false)
    api.generate = generate
    check(memory._save(path, M.record_new(memory.record(), "Earlier", 2)), "native first checkpoint")
    check(memory._save(path, M.record_new(memory.record(), "Future", 5)), "native second checkpoint")
    local stale_rev = memory.record().revision - 1
    local ok, reason = memory.set_text("Obsolete edit", path, stale_rev)
    check(not ok and reason == "conflict" and memory.record().text == "Future", "late editor cannot overwrite a newer revision")
    check(not memory.set_text("Wrong chat", "different", memory.record().revision), "late editor cannot cross conversations")
    local stored = S.load_chat(path)
    check(stored.messages[2].extra.memory == "Earlier" and stored.messages[5].extra.memory == "Future",
        "both checkpoints persisted in real storage")
    local session = require("kt/domain/chat_session").new(path, app.state.messages)
    local branch_path = assert(S.create_chat("Synthetic", nil, "Memory branch").path)
    assert(session:branch(3, branch_path))
    assert(app:_load_chat_state("Synthetic", branch_path, nil))
    require("kt/platform/events").emit("chat.opened", {path = branch_path})
    check(memory.record().text == "Earlier", "real branch uses prior summary")
    check(S.load_chat(branch_path).header.chat_metadata.memory.text == "Earlier", "branch repairs persisted header")
    assert(app:_load_chat_state("Synthetic", path, nil))
    check(memory.record().text == "Future", "source conversation unchanged")
    session = require("kt/domain/chat_session").new(path, app.state.messages)
    session:set_text(app.state.messages[4], "Changed by native session")
    check(memory.record().text == "Earlier" and not S.load_chat(path).messages[5].extra.memory,
        "native mutation repairs persisted header and stale mirror")
    app:load_extensions()
    memory = assert(X.loaded_entry("memory").api.services.require("memory", 1))
    check(memory.record().text == "Earlier", "native reload keeps repaired checkpoint")
    api = assert(X.loaded_entry("memory").api)
    check(api.chat.update_messages(function(rows) rows[1].content = "Changed by extension" end),
        "public mutation transaction")
    check(memory.record().text == "" and not S.load_chat(path).messages[2].extra.memory,
        "public history mutation invalidates summary and ST mirror")
end
print("MEMORY_PARITY_OK")
