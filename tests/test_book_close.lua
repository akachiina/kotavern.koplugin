-- Closing the book must land back on the KOTavern canvas even when another
-- plugin closed the AppView while the reader was up (some close every widget
-- above the FileManager when a book opens). The view object is intact: it is
-- put back exactly once, and the app's own close is never resurrected.
local H, test = ...

local UIManager = require("ui/uimanager")

local function save()
    return { UIManager.show, UIManager._window_stack }
end

local function restore(saved)
    UIManager.show, UIManager._window_stack = saved[1], saved[2]
end

local function stack_with(...)
    local stack = {}
    for _i, w in ipairs({ ... }) do stack[#stack + 1] = { widget = w } end
    UIManager._window_stack = stack
    return stack
end

local function mock_show()
    UIManager.show = function(_self, widget)
        local stack = UIManager._window_stack or {}
        stack[#stack + 1] = { widget = widget }
        UIManager._window_stack = stack
        return widget
    end
end

local function count(stack, widget)
    local n = 0
    for _i, window in ipairs(stack or {}) do
        if window.widget == widget then n = n + 1 end
    end
    return n
end

local function app_with(view)
    local a = H.app{
        view = view,
        _opened = true,
        state = { page = "chat", scroll = { chat = 420 }, settings = {} },
    }
    a.refresh_chats_index = function() end
    return a
end

test("the canvas comes back when another plugin closed it during the book", function()
    local saved = save()
    local view = { name = "kotavern_view" }
    local stack = stack_with({ name = "filemanager" })
    mock_show()
    local app = app_with(view)
    app.state.book_active = true

    app:on_book_closed()
    restore(saved)

    H.eq(count(stack, view), 1)
    H.eq(app.state.book_active, nil)
    H.eq(app.state.book_path, nil)
    -- The conversation is untouched: same page, same reading position.
    H.eq(app.state.page, "chat")
    H.eq(app.state.scroll.chat, 420)
end)

test("a canvas already on the stack is never shown twice", function()
    local saved = save()
    local view = { name = "kotavern_view" }
    local stack = stack_with(view, { name = "toast" })
    mock_show()
    local app = app_with(view)

    app:on_book_closed()
    app:on_book_closed()
    restore(saved)

    H.eq(count(stack, view), 1)
end)

test("a closing app does not resurrect its view", function()
    local saved = save()
    local view = { name = "kotavern_view" }
    local stack = stack_with({ name = "filemanager" })
    mock_show()
    local app = app_with(view)
    app._opened = false -- App:close already ran: the launcher is dropping it

    app:on_book_closed()
    restore(saved)

    H.eq(count(stack, view), 0)
end)

test("the book close leaves one canvas no matter how often it repeats", function()
    local saved = save()
    local view = { name = "kotavern_view" }
    local stack = stack_with()
    mock_show()
    local app = app_with(view)

    for _i = 1, 5 do
        app.state.book_active = true
        app:on_book_closed()
    end
    restore(saved)

    H.eq(count(stack, view), 1)
end)