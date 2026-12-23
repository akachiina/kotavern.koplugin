-- Background work for extensions: a per-extension FIFO queue in front of the
-- host's request runner (the same background curl a reply uses).
--
-- Why: Lua is single-threaded and only the network really waits, but an
-- extension that fires two requests at once cannot tell which answer is which,
-- cannot stop the slow one, and can call back into a module the host has
-- already unloaded. This module keeps ONE request in flight per extension,
-- queues the rest in order, and gives the extension a handle with a status it
-- can read and cancel from its page.
--
-- The queue never touches the canvas: the extension decides what to show and
-- the host paints it.

local Tasks = {}

Tasks._queues = {}   -- ext_id -> { active = task, waiting = { task, ... } }
Tasks._owners = {}   -- ext_id -> current loaded API instance
Tasks._runner = nil  -- function(messages, opts, cb, context) -> ok, err, abort
Tasks._prepare = nil -- snapshot host request context when enqueued
Tasks._next_id = 0
local indicators = {} -- only localization-ready labels and originating chat paths
local scopes = {}     -- ordinary chats are unscoped; workspaces end when closed
local contexts = {}    -- private snapshot, may contain connection credentials

-- The host wires its request path here (Extensions.load_all).
function Tasks.set_runner(fn, prepare, activity_changed)
    Tasks._activity_changed = activity_changed
    Tasks._runner = fn
    Tasks._prepare = prepare
end

function Tasks.activate(id)
    Tasks.invalidate(id)
    local owner = {}
    Tasks._owners[id] = owner
    return owner
end

function Tasks.active(id, owner)
    return owner ~= nil and Tasks._owners[id] == owner
end

function Tasks.invalidate(id)
    Tasks._owners[id] = nil
    Tasks.cancel_all(id)
end

local function snapshot(value,stack)
    if type(value)~="table" then return value end
    stack=stack or {}
    if stack[value] then error("cyclic request data") end
    stack[value]=true
    local out={}
    for k,v in pairs(value) do out[k]=snapshot(v,stack) end
    stack[value]=nil
    return out
end

local function queue_for(ext_id)
    local queue = Tasks._queues[ext_id]
    if not queue then
        queue = { waiting = {} }
        Tasks._queues[ext_id] = queue
    end
    return queue
end

local ok_logger, logger = pcall(require, "logger")
local function log_warn(...)
    if ok_logger and logger and logger.warn then
        logger.warn("kotavern/extensions:", ...)
    end
end

local function call(fn, ...)
    if type(fn) ~= "function" then return end
    local ok, err = pcall(fn, ...)
    if not ok then log_warn("task callback failed", tostring(err)) end
end

-- One small surface, shared by all pending requests in the same conversation.
-- Stable order avoids flicker; never expose the private connection snapshot.
function Tasks.indicator(path)
    if not path then return end
    local first, count = nil, 0
    for task, info in pairs(indicators) do
        if info.path == path and info.shown then
            count = count + 1
            if not first or task.id < first.id then first = task end
        end
    end
    if first then
        return indicators[first].label .. (count > 1 and ("  +" .. (count - 1)) or "")
    end
end

local function clear_indicator(task)
    local info = indicators[task]
    indicators[task] = nil
    if info and info.shown then call(Tasks._activity_changed, info.path) end
end

-- Keep the current queue occupied until the completion callback returns.
-- A callback may enqueue work, cancel the remaining queue, or unload itself.
local function finish(task, status, result, err)
    if task.status ~= "running" then return end
    task.status = status
    clear_indicator(task)
    task.result = result
    task.error = err
    task.finished_at = os.time()
    task._abort, scopes[task] = nil, nil
    local queue = Tasks._queues[task.ext]
    if status == "done" then call(task.on_done, result)
    else call(task.on_error, err) end
    if queue and queue.active == task then queue.active = nil end
    Tasks.pump(task.ext)
end

-- Iterative pump: runners may complete synchronously (including validation
-- errors), or invoke a callback while the next task is being queued.
function Tasks.pump(ext_id)
    local queue = Tasks._queues[ext_id]
    if not queue or queue.pumping or queue.cancelling then return end
    queue.pumping = true
    while Tasks._queues[ext_id] == queue and not queue.cancelling
        and not queue.active and #queue.waiting > 0 and type(Tasks._runner) == "function" do
        local task = table.remove(queue.waiting, 1)
        queue.active = task
        task.status = "running"
        task.started_at = os.time()
        local called, ok, err, abort = pcall(Tasks._runner, task.messages, task.opts,
            function(content, request_err)
                if content == nil or request_err ~= nil then
                    finish(task, "failed", nil, request_err)
                else
                    finish(task, "done", content)
                end
            end, contexts[task])
        contexts[task] = nil
        if task.status == "cancelled" then
            -- Cancellation may happen reentrantly before the runner returns.
            call(abort)
        elseif task.status == "running" then
            task._abort = abort
            if not called then
                finish(task, "failed", nil, ok)
            elseif ok == false then
                finish(task, "failed", nil, err)
            end
        end
    end
    queue.pumping = false
end

-- spec = { name, messages, opts?, on_done?, on_error?, on_cancel?, urgent? }
function Tasks.start(ext_id, spec, owner)
    if type(ext_id) ~= "string" or ext_id == "" then
        return nil, "missing extension id"
    end
    if owner and not Tasks.active(ext_id, owner) then
        return nil, "extension is no longer loaded"
    end
    if type(spec) ~= "table" or type(spec.messages) ~= "table" then
        return nil, "invalid task"
    end
    if type(Tasks._runner) ~= "function" then
        return nil, "no request runner"
    end
    local copied,messages,opts=pcall(function() return snapshot(spec.messages),snapshot(spec.opts or {}) end)
    if not copied then return nil,"invalid request data" end
    local queue = queue_for(ext_id)
    if queue.cancelling then return nil, "extension tasks are being cancelled" end
    local context
    if Tasks._prepare then
        local ok, value = pcall(Tasks._prepare, spec)
        if not ok then return nil, tostring(value) end
        context = value
    end
    Tasks._next_id = Tasks._next_id + 1
    local task = {
        id = Tasks._next_id,
        ext = ext_id,
        name = tostring(spec.name or "task"),
        status = "queued",
        messages = messages,
        opts = opts,
        on_done = spec.on_done,
        on_error = spec.on_error,
        on_cancel = spec.on_cancel,
    }
    contexts[task] = context
    scopes[task] = context and context.workspace
    if type(context) == "table" and context.path and type(spec.indicator) == "string" and #spec.indicator <= 256 then
        local label = spec.indicator:gsub("%c", " "):match("^%s*(.-)%s*$")
        if label ~= "" then indicators[task] = { path = context.path, label = label } end
    end
    if spec.urgent then
        table.insert(queue.waiting, 1, task)
    else
        queue.waiting[#queue.waiting + 1] = task
    end
    Tasks.pump(ext_id)
    -- A synchronous result never flashes a transient label. A waiting task
    -- does show up, even when another chat currently owns the transport.
    if indicators[task] then
        indicators[task].shown = true
        call(Tasks._activity_changed, indicators[task].path)
    end
    return task
end

-- A queued task leaves the queue; abort the running transport, then notify
-- cancellation exactly once. A late callback sees the cancelled status.
function Tasks.cancel(task)
    if type(task) ~= "table" then return false end
    if task.status ~= "queued" and task.status ~= "running" then return false end
    local queue = Tasks._queues[task.ext]
    local was_active = queue ~= nil and queue.active == task
    if task.status == "queued" and queue then
        for index = 1, #queue.waiting do
            if queue.waiting[index] == task then
                table.remove(queue.waiting, index)
                break
            end
        end
    end
    task.status = "cancelled"
    clear_indicator(task)
    task.finished_at = os.time()
    local abort = task._abort
    task._abort, contexts[task], scopes[task] = nil, nil, nil
    call(abort)
    -- Keep the queue occupied across the callback to avoid starting work before
    -- cancellation notification is complete.
    call(task.on_cancel, task)
    if was_active then queue.active = nil Tasks.pump(task.ext) end
    return true
end

-- Running task first, then the queue in the order it will run.
function Tasks.list(ext_id)
    local out = {}
    local queue = Tasks._queues[ext_id]
    if not queue then return out end
    if queue.active and queue.active.status == "running" then out[#out + 1] = queue.active end
    for index = 1, #queue.waiting do out[#out + 1] = queue.waiting[index] end
    return out
end

function Tasks.owns(ext_id, owner, task)
    if not Tasks.active(ext_id, owner) then return false end
    for _i, pending in ipairs(Tasks.list(ext_id)) do
        if pending == task then return true end
    end
    return false
end

function Tasks.busy(ext_id)
    return #Tasks.list(ext_id) > 0
end

-- Stop only work begun in the discarded workspace. Freeze every affected
-- queue first: an on_cancel callback must not pump another closing request.
function Tasks.cancel_scope(path)
    if not path then return end
    local affected = {}
    for ext, queue in pairs(Tasks._queues) do
        for _, task in ipairs(Tasks.list(ext)) do
            if scopes[task] == path and not queue.cancelling then
                affected[ext] = queue
                queue.cancelling = true
                break
            end
        end
    end
    for ext in pairs(affected) do
        for _, task in ipairs(Tasks.list(ext)) do
            if scopes[task] == path then Tasks.cancel(task) end
        end
    end
    for ext,queue in pairs(affected) do
        queue.cancelling = false
        Tasks.pump(ext)
    end
end

-- The extension is unloading: drop its work and forget its queue.
function Tasks.cancel_all(ext_id)
    local queue = Tasks._queues[ext_id]
    if not queue or queue.cancelling then return 0 end
    queue.cancelling = true
    local count = 0
    local pending = Tasks.list(ext_id)
    for index = 1, #pending do
        if Tasks.cancel(pending[index]) then count = count + 1 end
    end
    if Tasks._queues[ext_id] == queue then Tasks._queues[ext_id] = nil end
    return count
end

return Tasks
