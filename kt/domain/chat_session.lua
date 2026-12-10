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
    if fallback and chat.messages[fallback] and chat.messages[fallback].role == msg.role then
        return fallback
    end
end

function ChatSession:save_message(msg)
    if not self.path then return false end
    if Repo.replace(self.path, msg) then return true end
    -- A file written without ids: find the line by position instead.
    local index = self:index_of(msg)
    return Repo.update(self.path, function(chat)
        local at = disk_index(chat, msg, index)
        if not at then return false end
        chat.messages[at] = msg
    end)
end

function ChatSession:add(msg)
    msg.id = msg.id or Repo.new_id()
    msg.send_date = msg.send_date or os.time()
    table.insert(self.messages, msg)
    Repo.append(self.path, msg)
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
    if index then table.remove(self.messages, index) end
    if self.path then
        Repo.update(self.path, function(chat)
            local at = disk_index(chat, msg, index)
            if not at then return false end
            table.remove(chat.messages, at)
        end)
    end
    self:emit("message.deleted", msg, index)
end

function ChatSession:delete(index, from_here)
    local msg = self.messages[index]
    if not msg then return end
    if from_here then
        for i = #self.messages, index, -1 do table.remove(self.messages, i) end
    else
        table.remove(self.messages, index)
    end
    self:rewrite()
    self:emit("message.deleted", msg, index)
end

function ChatSession:truncate_after(index)
    if self.messages[index + 1] then
        self:delete(index + 1, true)
    end
end

function ChatSession:move(index, dir)
    local target = index + dir
    local msgs = self.messages
    if not msgs[index] or not msgs[target] then return false end
    msgs[index], msgs[target] = msgs[target], msgs[index]
    self:rewrite()
    self:emit("message.changed", msgs[target], target)
    return true
end

local function active_swipe(msg)
    local id = tonumber(msg.swipe_id)
    if msg.swipes and id and id >= 1 and id <= #msg.swipes then return id end
end

function ChatSession:set_text(msg, text)
    msg.content = text
    local id = active_swipe(msg)
    if id then msg.swipes[id] = text end
    self:save_message(msg)
    self:emit("message.changed", msg, self:index_of(msg))
end

function ChatSession:swipe(msg, id)
    if not (msg.swipes and msg.swipes[id]) then return false end
    Models.switch_reasoning(msg, active_swipe(msg), id)
    msg.swipe_id, msg.content = id, msg.swipes[id]
    self:save_message(msg)
    self:emit("message.swiped", msg, self:index_of(msg))
    return true
end

function ChatSession:add_swipe(msg, text)
    msg.swipes = type(msg.swipes) == "table" and msg.swipes or {}
    if #msg.swipes == 0 and msg.content and msg.content ~= "" then
        msg.swipes[1] = msg.content
    end
    local from = active_swipe(msg) or (#msg.swipes > 0 and 1 or nil)
    table.insert(msg.swipes, text)
    Models.switch_reasoning(msg, from, #msg.swipes)
    msg.swipe_id, msg.content = #msg.swipes, text
    self:save_message(msg)
    self:emit("message.swiped", msg, self:index_of(msg))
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
function ChatSession:branch(index, new_path, changes)
    local chat = Repo.load(self.path)
    if not chat then return false end
    for k, v in pairs(changes or {}) do chat.header.chat_metadata[k] = v end
    local messages = {}
    for i = 1, math.min(index, #self.messages) do messages[#messages + 1] = self.messages[i] end
    chat.messages = messages
    return Repo.save(new_path, chat) and true or false
end

return ChatSession
