-- The only writer of chat files. Files stay SillyTavern JSONL (kt_storage and
-- kt_models do the encoding); every change is a whole-file atomic rewrite.
local Storage = require("kt/files/storage")

local ChatRepo = {}

local counter = 0

-- Unique across restarts without relying on math.random being seeded.
function ChatRepo.new_id()
    counter = counter + 1
    return string.format("%x-%x-%04x", os.time(), counter, math.random(0, 0xffff))
end

function ChatRepo.load(path)
    if not path then return nil end
    return Storage.load_chat(path)
end

function ChatRepo.append(path, msg)
    return path ~= nil and Storage.write_line(path, msg)
end

-- Rewrite the stored message with msg.id; false when the file has no such id.
function ChatRepo.replace(path, msg)
    return path ~= nil and msg.id ~= nil and Storage.write_line(path, msg, msg.id)
end

function ChatRepo.save(path, chat)
    return Storage.save_chat(path, chat.header, chat.messages)
end

-- Read, change, write. `fn(chat)` returning false leaves the file untouched.
-- A missing chat is never created here: a late writer must not resurrect a
-- deleted file.
function ChatRepo.update(path, fn)
    local chat = ChatRepo.load(path)
    if not chat then return false end
    if fn(chat) == false then return false end
    return ChatRepo.save(path, chat) and true or false
end

return ChatRepo
