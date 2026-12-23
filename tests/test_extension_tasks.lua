-- Run from the plugin root with LuaJIT. The real queue, no KOReader needed.
local Tasks = require("kt/platform/ext_tasks")
local checks = 0
local function eq(actual, expected, label)
    assert(actual == expected, label .. ": expected " .. tostring(expected)
        .. ", got " .. tostring(actual))
    checks = checks + 1
end

local owner = Tasks.activate("a")
local other = Tasks.activate("b")
local requests, callbacks, order, aborted, cancelled = {}, {}, {}, 0, 0
local context_value = "first connection"
local contexts = {}
Tasks.set_runner(function(messages, _, cb, context)
    local name = messages[1]
    contexts[name] = context
    requests[#requests + 1] = name
    callbacks[name] = cb
    if name == "sync" then cb("sync") return false, "redundant answer" end
    if name == "throws" then error("runner failed") end
    return true, nil, function()
        aborted = aborted + 1
        cb("late abort")
    end
end, function() return context_value end)

local function start(name, opts)
    opts = opts or {}
    return Tasks.start("a", {
        messages = { name },
        urgent = opts.urgent,
        on_done = function(value) order[#order + 1] = value end,
        on_error = function() order[#order + 1] = "error " .. name end,
        on_cancel = function()
            cancelled = cancelled + 1
            if opts.reenter then
                eq(start("unexpected"), nil, "cannot enqueue while draining")
            end
        end,
    }, owner)
end

local first = start("one", { reenter = true })
context_value = "second connection"
local second = start("two")
local third = start("three", { urgent = true })
eq(first.status, "running", "first starts")
eq(second.status, "queued", "second waits")
eq(third.status, "queued", "urgent waits")
eq(#requests, 1, "only one request in flight")
eq(Tasks.owns("a", owner, first), true, "own active task")
eq(Tasks.owns("a", other, first), false, "other owner cannot cancel")
eq(Tasks.owns("b", other, first), false, "other extension cannot cancel")
eq(Tasks.cancel_all("a"), 3, "drain all tasks")
eq(#requests, 1, "drain never launches queued work")
eq(aborted, 1, "abort running transport")
eq(cancelled, 3, "cancel notifications")
callbacks.one("late completion")
eq(#order, 0, "ignore cancelled responses")
eq(Tasks.busy("a"), false, "queue empty")
eq(first.status, "cancelled", "active cancelled")
eq(second.status, "cancelled", "queued cancelled")
eq(third.status, "cancelled", "urgent cancelled")

context_value = "saved connection"
local initial = start("initial")
local sync = start("sync")
local thrown = start("throws")
local ordinary = start("ordinary")
context_value = "changed connection"
callbacks.initial("first result")
eq(table.concat(order, "|"), "first result|sync|error throws", "callbacks finish FIFO")
eq(sync.status, "done", "synchronous completion wins over duplicate error")
eq(thrown.status, "failed", "runner exception settles task")
eq(ordinary.status, "running", "queue continues after thrown runner")
eq(contexts.ordinary, "saved connection", "queued context is captured on submission")
eq(Tasks.cancel(ordinary), true, "cancel active task")
eq(Tasks.cancel(ordinary), false, "cancel once")
eq(aborted, 2, "second abort")

local waiting = start("before invalidate")
Tasks.invalidate("a")
eq(waiting.status, "cancelled", "invalidate cancels task")
eq(Tasks.start("a", { messages = {} }, owner), nil, "unloaded API cannot start")
local next_owner = Tasks.activate("a")
eq(Tasks.start("a", { messages = {} }, owner), nil, "stale API cannot restart with reused id")
local current = Tasks.start("a", { messages = { "new instance" } }, next_owner)
eq(Tasks.owns("a", next_owner, current), true, "new instance owns task")
eq(Tasks.owns("a", owner, current), false, "stale API cannot own current task")
Tasks.invalidate("a")

-- Cancel while the runner is still returning its transport handle.
local reentrant = Tasks.activate("reentrant")
local late_abort = 0
Tasks.set_runner(function()
    Tasks.invalidate("reentrant")
    return true, nil, function() late_abort = late_abort + 1 end
end)
local task = Tasks.start("reentrant", { messages = {} }, reentrant)
eq(task.status, "cancelled", "reentrant invalidate")
eq(late_abort, 1, "transport aborted once handle arrives")
eq(Tasks.busy("reentrant"), false, "reentrant queue gone")

local w = Tasks.activate("workspace")
local log, replies, interrupted = {}, {}, 0
Tasks.set_runner(function(messages, _, cb)
    log[#log+1] = messages[1]
    replies[#replies+1] = cb
    return true, nil, function() interrupted = interrupted + 1 end
end, function(spec) return {workspace=spec.scope} end)
local response_count = 0
local function queued(text,scope)
    return Tasks.start("workspace",{messages={text},scope=scope,on_done=function() response_count=response_count+1 end},w)
end
local active=queued("in flight","temporary")
local waiting=queued("never sent","temporary")
local unrelated=queued("unrelated","different")
Tasks.cancel_scope("temporary")
eq(active.status,"cancelled","close workspace aborts active")
eq(waiting.status,"cancelled","close workspace cancels queued")
eq(interrupted,1,"only running transport aborted")
eq(table.concat(log,","),"in flight,unrelated","only unrelated work proceeds")
replies[1]("too late")
eq(response_count,0,"late workspace response dropped")
replies[2]("ok")
eq(unrelated.status,"done","unrelated owner work finishes")

-- Task feedback is attached to the submitting chat; it does not require
-- extending the generation HUD or writing status messages to history.
local changed, settled = {}, {}
local chat = "alpha"
Tasks.set_runner(function(msgs, _, cb)
    if msgs[1] == "sync" then cb("done") else settled[msgs[1]] = cb end
    return true
end, function() return { path = chat } end, function(path)
    changed[#changed+1] = path
end)
local function activity(ext, name, indicator)
    return Tasks.start(ext, { messages = {name}, indicator = indicator })
end
activity("a","sync","Fast")
eq(#changed,0,"no flash for synchronous task")
local quiet = activity("a","quiet",nil)
eq(#changed,0,"silent task does not dirty any screen")
chat="beta"
local queued = activity("a","later","Queued")
eq(queued.status,"queued","activity can be waiting for other chat")
eq(Tasks.indicator("alpha"),nil,"other conversation has no overlay")
eq(Tasks.indicator("beta"),"Queued","queued task visible in its own chat")
local overlap = activity("b","parallel","Other")
eq(Tasks.indicator("beta"),"Queued  +1","stable order across extensions")
eq(Tasks.cancel(queued),true,"cancel queued activity")
eq(Tasks.indicator("beta"),"Other","remaining extension status preserved")
settled.parallel(nil,"failed")
eq(Tasks.indicator("beta"),nil,"failed task clears")
local done = activity("b","finish","Reading")
settled.finish("ok")
eq(Tasks.indicator("beta"),nil,"successful task clears")
local pending = activity("b","stop","Stopping")
Tasks.invalidate("b")
eq(Tasks.indicator("beta"),nil,"extension unload clears")
settled.stop("too late")
eq(Tasks.indicator("beta"),nil,"late callback cannot restore label")
eq(#changed,8,"one redraw per asynchronous entry or exit")
eq(changed[1],"beta","never request a redraw in the wrong chat")
Tasks.cancel(quiet)
local too_long = activity("a","long",string.rep("語",86))
eq(Tasks.indicator(chat),nil,"oversize label ignored without cutting a code point")
eq(too_long.status,"running","invalid label does not reject otherwise valid request")
Tasks.cancel(too_long)
chat = nil
local outside = activity("a","outside","Loading")
eq(Tasks.indicator(nil),nil,"no global indicator without an originating chat")
Tasks.cancel(outside)
eq(#changed,8,"invalid and unscoped indicators cause no repaints")

Tasks.set_runner(nil)
Tasks.invalidate("b")
print(("extension tasks: %d checks passed"):format(checks))
