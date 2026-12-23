-- One reply at a time, from request to storage. Every way a job can end goes
-- through finish(): it settles the message, saves it and reports once. Screens,
-- toasts, standby and extension notices belong to the caller's callbacks.
--
-- job = { kind = "reply"|"regenerate"|"continue"|"impersonate", session,
--         target (regenerate/continue), speaker, messages (API array),
--         client, connection, preset, backend, streaming,
--         schedule(delay, fn), clock(),
--         tools = { list, run(call) -> text } (optional),
--         process(text, native_reasoning) -> text, reasoning,
--         on_progress(job, accumulated, reasoning), on_finish(job, result) }
-- result = { status = "done"|"failed"|"stopped"|"cancelled",
--            text, error, finish, message }

local Repo = require("kt/files/chat_repo")
local Models = require("kt/domain/models")

local Generation = {}
Generation.__index = Generation

Generation.PARTIAL_SAVE_SECONDS = 15
-- Rounds of tool calls in one reply; after them the model has to answer.
Generation.MAX_TOOL_ROUNDS = 4

function Generation.new()
    return setmetatable({}, Generation)
end

function Generation:busy()
    return self.job ~= nil
end

-- === The message a regenerate/continue reuses ===
local function clear_backup(msg)
    msg.is_streaming = nil
    msg._streaming_reuse = nil
    msg._streaming_base = nil
    msg._streaming_base_reasoning = nil
    msg._reasoning_backed_up = nil
end

-- Put a reused message back as it was before the job.
function Generation.restore(msg)
    local content, reasoning = msg._streaming_base, msg._streaming_base_reasoning
    local had_reasoning = msg._reasoning_backed_up
    clear_backup(msg)
    if content then
        msg.content = content
    elseif msg.swipes and msg.swipes[msg.swipe_id] then
        msg.content = msg.swipes[msg.swipe_id]
    end
    if had_reasoning then msg.reasoning = reasoning end
end

-- Commit the new text to a reused message: a continue rewrites the active
-- swipe (`continued` true), a regenerate adds one.
function Generation.commit(msg, text, continued, reasoning)
    local base, base_reasoning = msg._streaming_base, msg._streaming_base_reasoning
    clear_backup(msg)
    if not continued then
        -- The reply being replaced keeps its own reasoning.
        local id = tonumber(msg.swipe_id)
        if base_reasoning and id and msg.swipes and msg.swipes[id] then
            msg.swipe_reasoning = msg.swipe_reasoning or {}
            msg.swipe_reasoning[id] = base_reasoning
        end
    end
    msg.reasoning = (type(reasoning) == "string" and reasoning ~= "") and reasoning or nil
    msg.swipes = type(msg.swipes) == "table" and msg.swipes or {}
    if continued then
        Models.clear_display_text(msg)
        if #msg.swipes == 0 then msg.swipes[1], msg.swipe_id = base or text, 1 end
        local id = tonumber(msg.swipe_id)
        if not id or not msg.swipes[id] then id = 1 end
        msg.swipes[id], msg.swipe_id = text, id
    else
        Models.switch_display_text(msg, tonumber(msg.swipe_id), #msg.swipes + 1)
        msg.swipes[#msg.swipes + 1] = text
        msg.swipe_id = #msg.swipes
    end
    if msg.swipe_reasoning then msg.swipe_reasoning[msg.swipe_id] = msg.reasoning end
    msg.content = text
end

local function reuses(job)
    return job.kind == "regenerate" or job.kind == "continue"
end

local function prepare(job)
    if reuses(job) then
        local msg = job.target
        msg._streaming_reuse = true
        msg._streaming_base = msg.content or ""
        msg._streaming_base_reasoning = msg.reasoning
        msg._reasoning_backed_up = true
        msg.is_streaming = job.streaming or nil
        job.base = msg.content or ""
        if job.kind == "regenerate" then
            -- The old reply clears at once; the backup brings it back if the
            -- job does not finish.
            job.base, msg.content, msg.reasoning = "", "", nil
        end
        job.message = msg
    elseif job.kind == "reply" and job.streaming then
        job.message = job.session:add({
            role = "assistant", content = "", name = job.speaker, speaker_id = job.speaker_id,
            is_streaming = true,
        })
    end
end

local function processed(job, text, reasoning)
    if job.process then return job.process(text, reasoning) end
    return text, (type(reasoning) == "string" and reasoning ~= "") and reasoning or nil
end

local function stamp(job, msg, result)
    local usage = result.usage
    if type(usage) == "table" and tonumber(usage.completion_tokens) then
        msg.completion_tokens = tonumber(usage.completion_tokens)
    end
    msg.gen_ms = math.max(0, math.floor(((job.clock or os.time)() - job.t0) * 1000))
end

-- True when a finished request brought nothing to keep.
local function blank(job, result)
    if job.kind == "impersonate" then return not tostring(result.text or ""):find("%S") end
    if type(result.choices) == "table" and #result.choices > 1 then return false end
    return not tostring(result.text or ""):find("%S")
end

local function settle_done(job, result)
    local text, reasoning = result.text, result.reasoning
    if job.kind == "impersonate" then return true end
    local msg = job.message
    local choices = { text }
    if type(result.choices) == "table" then
        for i = 2, #result.choices do
            choices[i] = processed(job, (job.prefix or "") .. result.choices[i])
        end
    end
    local saved
    if reuses(job) then
        local continued = job.kind == "continue"
        Generation.commit(msg, continued and (job.base .. text) or text, continued, reasoning)
        for i = 2, #choices do
            msg.swipes[#msg.swipes + 1] = continued and (job.base .. choices[i]) or choices[i]
        end
        stamp(job, msg, result)
        saved = job.session:save_message(msg)
    elseif msg then
        msg.is_streaming = nil
        msg.content, msg.swipes, msg.swipe_id = text, choices, 1
        msg.name, msg.reasoning = job.speaker, reasoning or msg.reasoning
        stamp(job, msg, result)
        saved = job.session:save_message(msg)
    else
        msg = { role = "assistant", content = text, name = job.speaker,
            speaker_id = job.speaker_id, swipes = choices, swipe_id = 1, reasoning = reasoning }
        stamp(job, msg, result)
        job.message = job.session:add(msg)
        saved = job.message ~= nil
    end
    result.message = job.message
    return saved
end

local function settle_undone(job, result)
    local msg = job.message
    if not msg then return true end
    local saved
    if reuses(job) then
        Generation.restore(msg)
        saved = job.session:save_message(msg)
    elseif (msg.content or "") == "" then
        saved = job.session:remove(msg)
        if saved then job.message = nil end
    else
        msg.is_streaming = nil
        msg.swipes, msg.swipe_id = { msg.content }, 1
        saved = job.session:save_message(msg)
    end
    result.message = job.message
    return saved
end

function Generation:finish(job, result)
    if self.job ~= job then return end
    self.job = nil
    if result.status == "done" then
        result.text, result.reasoning = processed(job, result.text, result.reasoning)
        if blank(job, result) then result.status = "empty" end
    end
    local saved
    if result.status == "done" then
        saved = settle_done(job, result)
    else
        saved = settle_undone(job, result)
    end
    if not saved then
        -- Do not report a successful reply or show it as durable. Keep the
        -- generated text available for recovery and restore the last checkpoint.
        result.storage_error = true
        result.unsaved_text = job.message and job.message.content or result.text
        if result.status ~= "cancelled" then result.status = "failed" end
        if job.message then
            local chat = Repo.load(job.session.path)
            for _, stored in ipairs(chat and chat.messages or {}) do
                if stored.id == job.message.id then
                    for k in pairs(job.message) do job.message[k] = nil end
                    for k, v in pairs(stored) do job.message[k] = v end
                    break
                end
            end
        end
    end
    if job.on_finish then job.on_finish(job, result) end
end

function Generation:_chunk(job, accumulated, reasoning)
    if self.job ~= job then return end
    local msg = job.message
    if msg then
        msg.content = (job.base or "") .. accumulated
        if type(reasoning) == "string" and reasoning ~= "" then msg.reasoning = reasoning end
    end
    if job.clock then
        local now = job.clock()
        if now - job.saved_at >= Generation.PARTIAL_SAVE_SECONDS then
            job.saved_at = now
            self:save_partial()
        end
    end
    if job.on_progress then job.on_progress(job, accumulated, reasoning) end
end

function Generation:start(job)
    if self.job then return false end
    self.job = job
    job.t0 = (job.clock or os.time)()
    job.saved_at = job.clock and job.clock() or 0
    prepare(job)
    if job.on_start then job.on_start(job) end
    if self.job~=job then return false end
    if job.streaming and job.kind == "reply" and not job.message then
        self:finish(job, { status = "failed", storage_error = true })
        return false
    end

    job.prefix, job.round = "", 0
    self:_request(job)
    return true
end

-- The model asked for tools: run them and ask again with the results. The
-- exchange is part of this request only; the chat keeps the reply.
function Generation:_call_tools(job, text, calls, native_turn)
    local messages = {}
    for i, message in ipairs(job.messages) do messages[i] = message end
    for i, call in ipairs(calls) do
        call.id = call.id or ("call_" .. job.round .. "_" .. i)
        call.arguments = call.arguments or ""
        call.index = nil
    end
    messages[#messages + 1] = { role = "assistant", content = text, tool_calls = calls, native_turn = native_turn,
        native_tools = native_turn and job.tools.list or nil }
    for _i, call in ipairs(calls) do
        local result = job.tools.run(call)
        if self.job ~= job then return end
        messages[#messages + 1] = { role = "tool", tool_call_id = call.id, name = call.name,
            native_call_id = call.native_id, content = result }
    end
    job.messages = messages
    if text:find("%S") then job.prefix = job.prefix .. text .. "\n\n" end
    job.round = job.round + 1
    self:_request(job)
end

function Generation:_reply(job, tools, result, calls)
    if self.job ~= job then return end
    if tools and calls then
        self:_call_tools(job, result.text or "", calls, result.native_turn)
    else
        result.text = job.prefix .. (result.text or "")
        self:finish(job, result)
    end
end

function Generation:_request(job)
    local tools = job.tools and job.round < Generation.MAX_TOOL_ROUNDS and job.tools.list or nil
    if job.streaming then
        local round = job.round
        local stream_id = job.client:start_stream(job.messages, job.connection, job.preset,
            function(_chunk, accumulated, _delta, reasoning)
                self:_chunk(job, job.prefix .. accumulated, reasoning)
            end,
            function(text, reasoning, usage, finish, calls, native_turn, choices)
                self:_reply(job, tools, { status = "done", text = text, reasoning = reasoning,
                    usage = usage, finish = finish, native_turn = native_turn, choices = choices }, calls)
            end,
            function(err)
                self:finish(job, { status = "failed", error = err })
            end, tools)
        -- A reply can end inside start_stream and start the next round there.
        if job.round ~= round then return end
        job.stream_id = stream_id
        if not stream_id then
            self:finish(job, { status = "failed", not_started = true })
        end
    else
        local function request()
            if self.job ~= job then return end
            local round = job.round
            local _r, _e, abort_request = job.client:chat_completion(job.messages, job.connection, job.preset,
                function(content, err, choices, reasoning, usage, finish, calls, native_turn)
                    if content then
                        self:_reply(job, tools, { status = "done", text = content, choices = choices,
                            reasoning = reasoning, usage = usage, finish = finish, native_turn = native_turn }, calls)
                    else
                        self:finish(job, { status = "failed", error = err })
                    end
                end, job.backend, tools)
            -- Inline callbacks may already have started the next tool round.
            if self.job == job and job.round == round then job.abort_request = abort_request end
        end
        -- A short delay lets the screen show the waiting state first.
        if job.schedule then job.schedule(0.1, request) else request() end
    end
end

local function abort(self, status)
    local job = self.job
    if not job then return false end
    if job.stream_id then job.client:abort_stream(job.stream_id) end
    if job.abort_request then pcall(job.abort_request) end
    self:finish(job, { status = status })
    return true
end

-- The user pressed Stop.
function Generation:stop()
    return abort(self, "stopped")
end

-- The chat is being left, deleted or the app closed.
function Generation:cancel()
    return abort(self, "cancelled")
end

-- Write the text streamed so far, so suspend, power off or a crash does not
-- lose it. A half regenerate is not written: the finished reply stays.
function Generation:save_partial()
    local job = self.job
    local msg = job and job.message
    if not msg or job.kind == "regenerate" or (msg.content or "") == ""
        or msg.content == job.base then
        return
    end
    -- A copy: the live message keeps its original swipes until the job ends.
    local copy = {}
    for k, v in pairs(msg) do copy[k] = v end
    local swipes = {}
    for i, swipe in ipairs(msg.swipes or {}) do swipes[i] = swipe end
    local id = (msg.swipe_id and msg.swipe_id >= 1) and msg.swipe_id or 1
    swipes[id] = msg.content
    copy.swipes, copy.swipe_id = swipes, id
    copy.is_streaming, copy._streaming_reuse = nil, nil
    if not Repo.replace(job.session.path, copy) then
        Repo.update(job.session.path, function(chat)
            for i = #chat.messages, 1, -1 do
                if chat.messages[i].id == msg.id then
                    chat.messages[i] = copy
                    return
                end
            end
            return false
        end)
    end
end

return Generation
