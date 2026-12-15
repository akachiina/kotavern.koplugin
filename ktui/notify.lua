-- One-line toasts and error messages. Light on purpose: only InfoMessage and
-- UIManager, so any layer of the app can show one without loading the dialog
-- widgets of ktui/modals.lua.
local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")

local Notify = {}

-- The duration depends on the kind, so a success does not linger and a
-- problem is not missed on a slow e-ink screen.
local TOAST_SECONDS = { done = 2, notice = 3, problem = 4 }

-- A long message (a path, two lines) needs more time to be read.
function Notify.toast_seconds(kind, text)
    local seconds = TOAST_SECONDS[kind] or TOAST_SECONDS.notice
    if text and #tostring(text) > 40 then seconds = seconds + 1 end
    return seconds
end

function Notify.toast_options(text, kind)
    return { text = text, timeout = Notify.toast_seconds(kind, text) }
end

-- kind: "done" (it worked), "notice" (default), "problem".
function Notify.toast(text, kind)
    UIManager:show(InfoMessage:new(Notify.toast_options(text, kind)))
end

-- An error says what happened, what was kept and what to do next.
-- o = { what, kept, next_step } (already translated; kept/next_step optional).
function Notify.problem_text(o)
    local lines = { o.what }
    if o.kept and o.kept ~= "" then lines[#lines + 1] = o.kept end
    if o.next_step and o.next_step ~= "" then lines[#lines + 1] = o.next_step end
    return table.concat(lines, "\n")
end

function Notify.problem(o)
    local modals = package.loaded["ktui/modals"]
    if modals and modals.close_status then modals.close_status() end
    UIManager:show(InfoMessage:new{ text = Notify.problem_text(o), timeout = 6 })
end

return Notify
