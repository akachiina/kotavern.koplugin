-- Book mode as seen by the app: the chat is a document in KOReader's reader.
-- Every notice is a no-op unless a book session is open. The session module is
-- required lazily so loading the app does not load the reader integration.
local function session()
    local ok, Session = pcall(require, "kt/modes/book/session")
    return ok and Session or nil
end

local function active()
    local Session = session()
    return Session and Session.is_active() and Session or nil
end

return {
    order = 20,
    surface = "reader",
    open = function(app, chat_path) app:open_book(chat_path) end,
    leave = function()
        local Session = active()
        if Session then Session.close() end
    end,
    mutated = function(app, opts)
        local Session = active()
        if Session then
            Session.on_chat_changed(app.state.current_chat_path, opts or { kind = "mutation" })
        end
    end,
    generation = function(app, running)
        local Session = active()
        if not Session then return end
        if running then
            Session.on_generation_start(app)
        else
            Session.on_generation_end()
        end
    end,
    stream = function(_app, text, reasoning)
        local Session = active()
        if not Session then return end
        local has_text = type(text) == "string" and text ~= ""
        Session.on_stream_tick(text, has_text and "generating" or "thinking", reasoning)
    end,
    -- Drop the generated book of one chat (or all) and close it if shown.
    forget = function(_app, chat_path)
        local Session = active()
        if Session and (chat_path == nil or Session.chat_path() == chat_path) then
            Session.close()
        end
        local ok, Book = pcall(require, "kt/modes/book/book")
        if not ok then return end
        if chat_path then
            pcall(Book.remove, chat_path)
        else
            pcall(Book.clear)
        end
    end,
}
