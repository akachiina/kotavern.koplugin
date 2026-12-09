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
Tasks._runner = nil  -- function(messages, opts, cb) -> ok, err
Tasks._next_id = 0

-- The host wires its request path here (Extensions.load_all).
function Tasks.set_runner(fn)
    Tasks._runner = fn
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

local function finish(task, status, result, err)
    task.status = status
    task.result = result
    task.error = err
    task.finished_at = os.time()
    local queue = Tasks._queues[task.ext]
    if queue and queue.active == task then queue.active = nil end
    Tasks.pump(task.ext)
end

-- Start the next waiting task of one extension, if the slot is free.
function Tasks.pump(ext_id)
    local queue = Tasks._queues[ext_id]
    if not queue or queue.active or #queue.waiting == 0 then return end
    if type(Tasks._runner) ~= "function" then return end
    local task = table.remove(queue.waiting, 1)
    queue.active = task
    task.status = "running"
    task.started_at = os.time()
    local ok, err = Tasks._runner(task.messages, task.opts,
        function(content, request_err)
            -- A cancelled task ignores the late answer.
            if task.status ~= "running" then return end
            if content == nil or request_err ~= nil then
                finish(task, "failed", nil, request_err)
                call(task.on_error, request_err)
            else
                finish(task, "done", content)
                call(task.on_done, content)
            end
        end)
    if ok == false then
        finish(task, "failed", nil, err)
        call(task.on_error, err)
    end
end

-- spec = { name, messages, opts?, on_done?, on_error?, on_cancel?, urgent? }
function Tasks.start(ext_id, spec)
    if type(ext_id) ~= "string" or ext_id == "" then
        return nil, "missing extension id"
    end
    if type(spec) ~= "table" or type(spec.messages) ~= "table" then
        return nil, "invalid task"
    end
    if type(Tasks._runner) ~= "function" then
        return nil, "no request runner"
    end
    Tasks._next_id = Tasks._next_id + 1
    local task = {
        id = Tasks._next_id,
        ext = ext_id,
        name = tostring(spec.name or "task"),
        status = "queued",
        messages = spec.messages,
        opts = spec.opts or {},
        on_done = spec.on_done,
        on_error = spec.on_error,
        on_cancel = spec.on_cancel,
    }
    local queue = queue_for(ext_id)
    if spec.urgent then
        table.insert(queue.waiting, 1, task)
    else
        queue.waiting[#queue.waiting + 1] = task
    end
    Tasks.pump(ext_id)
    return task
end

-- A queued task leaves the queue; a running one keeps its curl in flight but
-- the answer is dropped and the next task starts. on_cancel runs once.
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
    task.finished_at = os.time()
    if was_active then queue.active = nil end
    call(task.on_cancel, task)
    if was_active then Tasks.pump(task.ext) end
    return true
end

-- Running task first, then the queue in the order it will run.
function Tasks.list(ext_id)
    local out = {}
    local queue = Tasks._queues[ext_id]
    if not queue then return out end
    if queue.active then out[#out + 1] = queue.active end
    for index = 1, #queue.waiting do out[#out + 1] = queue.waiting[index] end
    return out
end

function Tasks.busy(ext_id)
    return #Tasks.list(ext_id) > 0
end

-- The extension is unloading: drop its work and forget its queue.
function Tasks.cancel_all(ext_id)
    local queue = Tasks._queues[ext_id]
    if not queue then return 0 end
    local count = 0
    local pending = Tasks.list(ext_id)
    for index = 1, #pending do
        if Tasks.cancel(pending[index]) then count = count + 1 end
    end
    Tasks._queues[ext_id] = nil
    return count
end

return Tasks
