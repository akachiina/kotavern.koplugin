-- A Book action cannot confirm on the List canvas underneath ReaderUI.
local shown, closed, deferred, sheet, notice, foreground, tracked
package.loaded["ui/uimanager"] = {
    show = function(_, w) shown = w end,
    close = function(_, w) closed = w end,
    nextTick = function(_, f) deferred = assert(f) end,
}
package.loaded["ui/widget/confirmbox"] = {new = function(_, v) return v end}
package.loaded["kt/core/i18n"] = {t = function(s) return s end}
package.loaded["ktui/sheets"] = {confirm = function(_, spec) sheet = spec end}
for _, name in ipairs({"device", "ui/event", "ui/geometry", "ui/widget/infomessage",
    "ui/widget/buttondialog", "ui/widget/inputdialog", "ui/widget/multiinputdialog",
    "ktui/icons", "ktui/app_view", "kt/files/storage", "kt/files/chat_repo", "kt/platform/events",
    "kt/platform/extensions", "kt/domain/chat_session", "kt/platform/ext_sessions", "kt/domain/generation",
    "kt/modes/registry", "kt/core/constants", "kt/core/util", "kt/app/groups", "ktui/notify",
    "ktui/chat_theme"}) do package.loaded[name] = {} end
package.loaded["ktui/notify"] = {toast = function(text) notice = text end}
package.loaded["ktui/sheets"].show = function(_, spec) sheet = spec end
package.loaded["ktui/book_overlay"] = {
    for_app=function() return foreground, "reader_unavailable" end,
    track=function(_, widget) tracked=widget;return widget end,
}
local app = setmetatable({state = {}}, {__index = require("kt/app/app")})
local dialogs = app:extension_dialogs()
local calls = 0
local spec = {title = "Changes", text = "Discard this edit?", ok_label = "Discard",
    cancel_label = "Keep editing", danger = true, on_ok = function() calls = calls + 1 end}
dialogs.sheet(spec); assert(sheet == spec and not notice)
sheet = nil
dialogs.confirm(spec)
assert(sheet == spec and not shown)
app.state.book_active = true
sheet = nil
local ok,err=dialogs.sheet({actions = {{on_tap = error}}, on_close = error})
assert(not ok and err=="reader_unavailable" and not sheet and not app.state.sheet)
local presented
foreground={show_sheet=function(_,value)presented=value;return true end}
assert(dialogs.sheet(spec))
assert(presented==spec and not app.state.sheet)
dialogs.confirm(spec)
assert(not sheet and not app.state.sheet and calls == 0)
assert(tracked==shown)
assert(shown.text == "Changes\n\nDiscard this edit?" and shown.ok_text == "Discard")
assert(shown.cancel_text == "Keep editing" and shown.icon == "notice-warning")
shown.ok_callback()
assert(closed == shown and calls == 0 and deferred)
deferred(); assert(calls == 1)
dialogs.confirm({text = "Proceed?"})
assert(shown.text == "Proceed?" and shown.ok_text == "Confirm" and shown.cancel_text == "Cancel")
deferred = nil; shown.ok_callback()
assert(not deferred and calls == 1)
print("Extension confirmation: Book native dialog, deferred approval, List sheet preserved")
