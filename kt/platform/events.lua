-- Events notify (read-only copy, no order promised); hooks transform or block
-- (priority, then owner). Every callback is isolated: after MAX_FAILURES it is
-- switched off for the session and listed in problems().
local Events = {}

local MAX_FAILURES = 3

local listeners, hooks, problems, scope

function Events.reset()
    listeners, hooks, problems, scope = {}, {}, {}, nil
end
Events.reset()

local function copy(value, seen)
    if type(value) ~= "table" then return value end
    seen = seen or {}
    if seen[value] then return seen[value] end
    local out = {}
    seen[value] = out
    for k, v in pairs(value) do out[k] = copy(v, seen) end
    return out
end

function Events.disabled(entry)
    return entry.failures >= MAX_FAILURES
end

-- Runs one callback; returns ok plus its results.
local function guard(entry, name, ...)
    if Events.disabled(entry) then return false end
    local ok, result = pcall(entry.fn, ...)
    if ok then return true, result end
    Events.record_failure(entry, name, result)
    return false
end

function Events.record_failure(entry, name, result)
    entry.failures = entry.failures + 1
    local ok_log, logger = pcall(require, "logger")
    if ok_log then logger.warn("kotavern:", name, tostring(entry.owner), tostring(result)) end
    if entry.failures == MAX_FAILURES then
        problems[#problems + 1] = { name = name, owner = entry.owner, error = tostring(result) }
    end
end

-- Theme renderers use the same owner-scoped error budget as hooks.
Events.guard = guard

function Events.on(name, fn, owner)
    listeners[name] = listeners[name] or {}
    table.insert(listeners[name], { fn = fn, owner = owner, failures = 0 })
end

-- Scope the ordinary event/hook pipeline without changing legacy registrations.
-- Host callbacks are trusted; third-party participation is explicitly granted
-- by the session profile. This is composition policy, not a Lua sandbox.
function Events.set_scope(path, session, allowed)
    scope = path and { path=path, info=session, allowed=allowed or {} } or nil
end

function Events.context(ctx)
    if scope and ctx and ctx.path == scope.path then
        ctx.owner, ctx.session_id, ctx.profile = scope.info.owner, scope.info.id, scope.info.profile
    end
    return ctx
end

function Events.allows(owner, ctx)
    return not scope or not ctx or ctx.path ~= scope.path or not owner
        or scope.info.owner == owner or scope.allowed[owner] == true
end

function Events.emit(name, payload)
    Events.context(payload)
    for _i, entry in ipairs(listeners[name] or {}) do
        if Events.allows(entry.owner, payload) then guard(entry, name, copy(payload or {})) end
    end
end

function Events.add_hook(name, fn, opts)
    opts = opts or {}
    hooks[name] = hooks[name] or {}
    local list = hooks[name]
    table.insert(list, {
        fn = fn, owner = opts.owner, failures = 0,
        priority = opts.priority or 100, seq = #list + 1,
    })
    table.sort(list, function(a, b)
        if a.priority ~= b.priority then return a.priority < b.priority end
        local ao, bo = tostring(a.owner or ""), tostring(b.owner or "")
        if ao ~= bo then return ao < bo end
        return a.seq < b.seq
    end)
end

function Events.has_hook(name)
    return hooks[name] ~= nil and #hooks[name] > 0
end

-- Returns the value and, when a hook cancelled, its reason.
local function valid_result(name, value)
    if name == "input" or name == "display" or name == "reasoning.display" or name == "reply" then
        return type(value) == "string"
    end
    if name == "prompt.build" then
        if type(value) ~= "table" or type(value.blocks) ~= "table" then return false end
        for _, block in ipairs(value.blocks) do
            if type(block) ~= "table" or type(block.text) ~= "string" then return false end
        end
    end
    return true
end

function Events.run_hook(name, value, ctx, observe)
    Events.context(ctx)
    for _, entry in ipairs(hooks[name] or {}) do
        if Events.allows(entry.owner, ctx) then
            -- Hooks may edit the supplied value in place, but a malformed return
            -- or a thrown callback must not discard the previous contributions.
            local candidate, context = copy(value), copy(ctx or {})
            local reason
            context.cancel = function(_self, why) reason = why or true end
            local ok, result = guard(entry, name, context, candidate)
            if ok then
                if result == nil then result = candidate end
                if valid_result(name, result) then
                    if observe then
                        -- Internal observer is deliberately not passed to extensions.
                        pcall(observe, entry.owner, value, result)
                    end
                    value = result
                    if reason then return value, reason end
                else
                    Events.record_failure(entry, name, "invalid hook result")
                end
            end
        end
    end
    return value
end

function Events.remove_owner(owner)
    for _i, group in ipairs({ listeners, hooks }) do
        for _name, list in pairs(group) do
            for i = #list, 1, -1 do
                if list[i].owner == owner then table.remove(list, i) end
            end
        end
    end
end

-- Forget the failures of an extension that was unloaded.
function Events.forget_problems(owner)
    for i = #problems, 1, -1 do
        if problems[i].owner == owner then table.remove(problems, i) end
    end
end

function Events.problems()
    return problems
end

return Events
