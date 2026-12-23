-- The open chat: owns the message list the screens show and keeps the file in
-- step with it. Messages are found on disk by id, so another writer adding
-- metadata or removing lines does not shift a save onto the wrong message.
local Models = require("kt/domain/models")
local Repo = require("kt/files/chat_repo")
local Events = require("kt/platform/events")

local ChatSession = {}
ChatSession.__index = ChatSession

-- `messages` is shared with the caller, not copied.
function ChatSession.new(path, messages)
    return setmetatable({ path = path, messages = messages or {} }, ChatSession)
end

function ChatSession.open(path)
    local chat = Repo.load(path)
    if not chat then return nil end
    return ChatSession.new(path, chat.messages)
end

function ChatSession:emit(name, msg, index)
    Events.emit(name, { path = self.path, id = msg and msg.id, index = index })
end

function ChatSession:index_of(msg)
    for i = #self.messages, 1, -1 do
        if self.messages[i] == msg then return i end
    end
end

-- Position of `msg` in the loaded file.
local function disk_index(chat, msg, fallback)
    if msg.id then
        for i = #chat.messages, 1, -1 do
            if chat.messages[i].id == msg.id then return i end
        end
    end
    if not msg.id and fallback and chat.messages[fallback] and chat.messages[fallback].role == msg.role then
        return fallback
    end
end

function ChatSession:save_message(msg, index)
    if not self.path then return false end
    if Repo.replace(self.path, msg) then return true end
    -- A file written without ids: find the line by position instead.
    index = index or self:index_of(msg)
    return Repo.update(self.path, function(chat)
        local at = disk_index(chat, msg, index)
        if not at then return false end
        chat.messages[at] = msg
    end)
end

function ChatSession:add(msg)
    msg.id = msg.id or Repo.new_id()
    msg.send_date = msg.send_date or os.time()
    if not Repo.append(self.path, msg) then return nil end
    table.insert(self.messages, msg)
    self:emit("message.added", msg, #self.messages)
    return msg
end

-- Replace the message lines with the in-memory list, keeping the file's header.
function ChatSession:rewrite()
    if not self.path then return false end
    return Repo.update(self.path, function(chat) chat.messages = self.messages end)
end

function ChatSession:remove(msg)
    local index = self:index_of(msg)
    return index and self:delete(index) or false
end

function ChatSession:delete(index, from_here)
    local msg = self.messages[index]
    if not msg then return false end
    if not Repo.update(self.path, function(chat)
        local at = disk_index(chat, msg, index)
        if not at then return false end
        if from_here then
            for i = #chat.messages, at, -1 do chat.messages[i] = nil end
        else
            table.remove(chat.messages, at)
        end
    end) then return false end
    if from_here then
        for i = #self.messages, index, -1 do self.messages[i] = nil end
    else
        table.remove(self.messages, index)
    end
    self:emit("message.deleted", msg, index)
    return true
end

function ChatSession:truncate_after(index)
    return not self.messages[index + 1] or self:delete(index + 1, true)
end

function ChatSession:move(index, dir)
    local target = index + dir
    local msgs = self.messages
    if not msgs[index] or not msgs[target] then return false end
    if not Repo.update(self.path, function(chat)
        local a, b = disk_index(chat, msgs[index], index), disk_index(chat, msgs[target], target)
        if not a or not b then return false end
        chat.messages[a], chat.messages[b] = chat.messages[b], chat.messages[a]
    end) then return false end
    msgs[index], msgs[target] = msgs[target], msgs[index]
    self:emit("message.changed", msgs[target], math.min(index, target))
    return true
end

-- Stage just the touched message, including nested swipe metadata. A failed
-- write must not leave an observable half-edit or invalidate another holder's
-- reference to the live message.
local function copy(value)
    if type(value) ~= "table" then return value end
    local out = {}
    for k, v in pairs(value) do out[k] = copy(v) end
    return out
end

local function edit(session, msg, event, apply)
    local index = session:index_of(msg)
    if not index then return false end
    local staged = copy(msg)
    apply(staged)
    if not session:save_message(staged, index) then return false end
    for k in pairs(msg) do msg[k] = nil end
    for k, v in pairs(staged) do msg[k] = v end
    session:emit(event, msg, index)
    return true
end

local function active_swipe(msg)
    local id = tonumber(msg.swipe_id)
    if msg.swipes and id and id >= 1 and id <= #msg.swipes then return id end
end

-- ST's is_system flag can mean either a hidden turn or a narrator note.
-- Only user/assistant turns can rejoin the prompt; never invent a new role.
function ChatSession:set_hidden(msg, hidden)
    if not msg or (msg.role ~= "user" and msg.role ~= "assistant") then return false end
    if (msg.hidden == true) == hidden then return true end
    return edit(self, msg, "message.changed", function(staged)
        staged.hidden, staged._orig_role = hidden or nil, nil
    end)
end

function ChatSession:set_text(msg, text)
    return edit(self, msg, "message.changed", function(msg)
        if msg.content ~= text then Models.clear_display_text(msg) end
        msg.content = text
        local id = active_swipe(msg)
        if id then msg.swipes[id] = text end
    end)
end

-- Edit & resend is one disk transaction: do not edit the user's line unless
-- its obsolete replies can be removed in the same rewrite.
function ChatSession:edit_and_truncate(index, text)
    local msg = self.messages[index]
    if not msg then return false end
    local staged = copy(msg)
    if staged.content ~= text then Models.clear_display_text(staged) end
    staged.content = text
    local id = active_swipe(staged)
    if id then staged.swipes[id] = text end
    if not Repo.update(self.path, function(chat)
        local at = disk_index(chat, msg, index)
        if not at then return false end
        chat.messages[at] = staged
        for i = #chat.messages, at + 1, -1 do chat.messages[i] = nil end
    end) then return false end
    local removed = self.messages[index + 1]
    for i = #self.messages, index + 1, -1 do self.messages[i] = nil end
    for k in pairs(msg) do msg[k] = nil end
    for k, v in pairs(staged) do msg[k] = v end
    self:emit("message.changed", msg, index)
    if removed then self:emit("message.deleted", removed, index + 1) end
    return true
end

function ChatSession:swipe(msg, id)
    if not (msg.swipes and msg.swipes[id]) then return false end
    return edit(self, msg, "message.swiped", function(msg)
        Models.switch_display_text(msg, active_swipe(msg), id)
        Models.switch_reasoning(msg, active_swipe(msg), id)
        msg.swipe_id, msg.content = id, msg.swipes[id]
    end)
end

function ChatSession:add_swipe(msg, text)
    return edit(self, msg, "message.swiped", function(msg)
        msg.swipes = type(msg.swipes) == "table" and msg.swipes or {}
        if #msg.swipes == 0 and msg.content and msg.content ~= "" then
            msg.swipes[1] = msg.content
        end
        local from = active_swipe(msg) or (#msg.swipes > 0 and 1 or nil)
        table.insert(msg.swipes, text)
        Models.switch_display_text(msg, from, #msg.swipes)
        Models.switch_reasoning(msg, from, #msg.swipes)
        msg.swipe_id, msg.content = #msg.swipes, text
    end)
end

function ChatSession:metadata()
    local chat = Repo.load(self.path)
    return chat and chat.header and chat.header.chat_metadata or {}
end

function ChatSession:set_meta(key, value)
    if not self.path or key == nil then return false end
    return Repo.update(self.path, function(chat)
        chat.header = chat.header or {}
        chat.header.chat_metadata = chat.header.chat_metadata or {}
        chat.header.chat_metadata[key] = value
    end)
end

-- Everyone in the chat. A normal chat has one character and the user.
function ChatSession:participants()
    local meta = self:metadata()
    local cast = {}
    if type(meta.participants) == "table" and #meta.participants > 0 then
        for _i, p in ipairs(meta.participants) do
            cast[#cast + 1] = { id = p.id, name = p.name, avatar = p.avatar or p.id, kind = p.kind or "character" }
        end
    else
        cast[1] = {
            id = meta.character_path or meta.character_name,
            name = meta.character_name,
            avatar = meta.character_path,
            kind = "character",
        }
    end
    cast[#cast + 1] = { id = "user", name = meta.persona or "You", kind = "user" }
    return cast
end

-- Copy messages 1..index into a new chat file, with `changes` over the metadata.
-- SillyTavern links chats by file name (without .jsonl) inside one folder.
local function chat_stem(path)
    return (tostring(path):match("([^/]*)$"):gsub("%.jsonl$", ""))
end

local function sibling(path, name)
    if type(name) ~= "string" or name == "" or name:find("[/\\]") then return nil end
    local other = tostring(path):match("^(.*/)") .. name .. ".jsonl"
    if other == path then return nil end
    local f = io.open(other, "r")
    if not f then return nil end
    f:close()
    return other
end

function ChatSession:branch(index, new_path, changes)
    local chat = Repo.load(self.path)
    if not chat then return false end
    local metadata = chat.header.chat_metadata
    for k, v in pairs(changes or {}) do metadata[k] = v end
    metadata.main_chat = chat_stem(self.path)
    local messages = {}
    for i = 1, math.min(index, #self.messages) do messages[#messages + 1] = self.messages[i] end
    chat.messages = messages
    if not Repo.save(new_path, chat) then return false end
    -- Written after the copy, so the branch itself does not list it.
    local source = self.messages[#messages]
    if source then
        source._st = source._st or {}
        local extra, branches = {}, {}
        for k, v in pairs(source.extra or (type(source._st.extra) == "table" and source._st.extra) or {}) do extra[k] = v end
        for _i, name in ipairs(type(extra.branches) == "table" and extra.branches or {}) do
            branches[#branches + 1] = name
        end
        branches[#branches + 1] = chat_stem(new_path)
        extra.branches = branches
        source.extra = extra
        self:save_message(source)
    end
    return true
end

-- The chat this one was branched from, if it is still there.
function ChatSession:main_chat_path()
    -- Only the header line is needed: decoding every message of a long chat
    -- just to read it made the chat menu slow.
    local header = self.path and require("kt/files/storage").chat_header(self.path)
    local metadata = header and header.chat_metadata
    return metadata and sibling(self.path, metadata.main_chat) or nil
end

-- Checkpoints and branches that start at `msg`.
function ChatSession:linked_chats(msg)
    local extra = msg and (msg.extra or (msg._st and msg._st.extra))
    local paths, seen = {}, {}
    if type(extra) ~= "table" then return paths end
    local names = { extra.bookmark_link }
    for _i, name in pairs(type(extra.branches) == "table" and extra.branches or {}) do
        names[#names + 1] = name
    end
    for _i, name in pairs(names) do
        local path = sibling(self.path, name)
        if path and not seen[path] then
            seen[path] = true
            paths[#paths + 1] = path
        end
    end
    return paths
end

return ChatSession
