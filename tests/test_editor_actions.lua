-- Controller regressions: native dialogs own transient edits until accepted.
package.loaded["kt/core/i18n"] = { t = function(s) return s end }
for _, n in ipairs({"ui/uimanager", "device", "ui/event", "ui/geometry", "ui/widget/infomessage",
        "ktui/app_view", "kt/files/chat_repo", "kt/platform/extensions", "kt/platform/ext_sessions",
        "kt/modes/registry", "kt/app/groups", "kt/core/constants", "kt/platform/ext_api",
        "kt/files/images", "kt/platform/events"}) do package.loaded[n] = {} end
local dialog, sheet, writes, notices = nil, nil, 0, {}
package.loaded["ktui/modals"] = {
    input = function(...) dialog = {...} end,
    multi_input = function(...) dialog = {...} end,
}
package.loaded["ktui/sheets"] = {
    show = function(_, opts) sheet = opts end,
    confirm = function(_, opts) sheet = opts end,
}
package.loaded["ktui/widgets"] = {truncate = function(s) return s end}
package.loaded["ktui/notify"] = {toast = function(s) notices[#notices+1] = s end}
package.loaded["kt/files/storage"] = {save_settings = function() writes = writes+1; return true end}
local App = require("kt/app/app")
local a, b = {label="Pick", text="First"}, {label="Pick", text="Second"}
local state = {settings={quick_replies={a,b}, regex_scripts={}}, messages={{id="one", content="Old"}}}
local app = setmetatable({state=state}, {__index=App})
function app:refresh() end
function app:_book_mutated() end
function app:session() return {set_text=function(_,msg,text) msg.content=text; writes=writes+1; return true end} end

app:new_regex_script() -- Cancel: dismiss without invoking the OK callback.
assert(#state.settings.regex_scripts == 0 and writes == 0, "opening stored a ghost script")
app:new_regex_script()
dialog[4]({"Change greeting", "one", "two"})
assert(#state.settings.regex_scripts == 1 and writes == 1)
local script = state.settings.regex_scripts[1]
assert(script.find == "one" and script.replace == "two")
app:edit_regex_script(script) -- Cancel editing an existing global script.
assert(script.scriptName == "Change greeting" and writes == 1)
app:edit_regex_script(script)
dialog[4]({"Edited", "two", "three"})
assert(#state.settings.regex_scripts == 1 and script.find == "two" and writes == 2)
local st = {scriptName="External", findRegex="/x/g", replaceString="z", placement={2}}
state.settings.regex_scripts[2] = st
app:edit_regex_script(st); dialog[4]({"Imported", "/y/g", "x"})
assert(st.findRegex == "/y/g" and st.replaceString == "x" and st.find == nil and writes == 3)

local function ask_delete()
    app:manage_quick_replies()
    sheet.actions[4].on_tap() -- the SECOND item named Pick
    sheet.actions[2].on_tap()
    assert(type(sheet.on_ok) == "function" and sheet.danger and sheet.text:find("Second",1,true))
    assert((sheet.title .. sheet.text):find("Pick",1,true))
end
ask_delete() -- Cancel the confirmation.
assert(writes == 3 and #state.settings.quick_replies == 2)
ask_delete(); sheet.on_ok()
assert(writes == 4 and #state.settings.quick_replies == 1 and state.settings.quick_replies[1] == a)

app:edit_message(1)
assert(dialog[7] == "auto" and dialog[4] == "Save", "Return should insert a line break, not save")
assert(writes == 4 and state.messages[1].content == "Old")
state.is_generating = true; dialog[5]("unsaved"); state.is_generating = false
assert(writes == 4 and state.messages[1].content == "Old")
app:edit_message(1); dialog[5]("Line 1\nLine 2")
assert(writes == 5 and state.messages[1].content == "Line 1\nLine 2")
print("Regex draft, confirmed Quick Reply deletion, multiline message edit: passed")

-- Edit & send is also a narrative field, not a one-line submit action.
local history = {{role="user", content="Question"}, {role="assistant", content="Answer"}}
local resend = setmetatable({state={messages=history}}, {__index=app})
local sent = 0
function resend:session()
    return {messages=history, edit_and_truncate=function(_, idx, text)
        history[idx].content = text
        table.remove(history)
        return true
    end}
end
function resend:_build_api_messages(messages) assert(messages == history); return messages end
function resend:_do_generate(messages) assert(messages == history); sent=sent+1 end
resend:edit_and_resend(1)
assert(dialog[7] == "auto" and dialog[4] == "Send", "Return must not truncate or resend")
assert(#history == 2 and sent == 0 and history[1].content == "Question")
resend:edit_and_resend(1); dialog[5]("Line 1\nLine 2")
assert(#history == 1 and history[1].content == "Line 1\nLine 2" and sent == 1)
print("Multiline edit and resend: passed")

-- Final backup confirmation must describe the archive already chosen.
-- Exercise only presentation; never run its destructive callback here.
local manifest = { date = "2026-12-23T10:20:00Z" }
local selected = "/synthetic/backups/Mara.zip"
package.loaded["ui/uimanager"].forceRePaint = function() end
package.loaded["ktui/modals"].status = function() end
package.loaded["ktui/modals"].close_status = function() end
package.loaded["kt/files/storage"].data_dir = function() return "/synthetic/kotavern" end
package.loaded["kt/files/backup"] = {
    restore_zip = function(path) assert(path == selected); return true end,
    read_manifest = function() return manifest end,
}
function app:choose_import_file(on_pick) on_pick(selected) end
local execute = os.execute
os.execute = function(cmd)
    assert(cmd:find("/synthetic/.kotavern-restore-stage", 1, true))
    return 0
end
app:import_backup()
assert(sheet.text:find("Mara.zip", 1, true) and not sheet.text:find("/synthetic/", 1, true))
assert(sheet.text:find("2026-12-23 10:20:00 UTC", 1, true))
assert(sheet.text:find("Replace all current data with this backup?", 1, true))
assert(sheet.ok_label == "Restore" and sheet.danger and type(sheet.on_ok) == "function")
selected, manifest = "/synthetic/backups/Legacy.zip", {}
app:import_backup()
assert(sheet.text:find("Legacy.zip", 1, true) and not sheet.text:find("UTC", 1, true))
os.execute = execute
assert(writes == 5)
print("Backup confirmation identifies the archive and preserves the warning: passed")

-- The Library manages templates; only the conversation picker sends one.
local storage = package.loaded["kt/files/storage"]
local saved_settings, can_write, sends = nil, true, 0
function storage.save_settings(s)
    if not can_write then return false end
    saved_settings = s; return true
end
local original = {label="Greeting",text="Line 1\nLine 2",extra={source="import"}}
state.settings.quick_replies = {original}
function app:send_quick_reply(t) sends=sends+1; assert(t=="Edited\nmessage") end
app:manage_quick_replies()
assert(sheet.actions[3].sublabel=="Line 1 Line 2")
sheet.actions[3].on_tap()
sheet.actions[1].on_tap()
assert(dialog[1]=="1/2 · Shortcut name" and dialog[9].required_hint and dialog[2]=="Greeting")
dialog[5]("Greet")
assert(dialog[1]=="2/2 · Reply text" and dialog[7] and dialog[2]==original.text)
can_write=false; dialog[5]("Unsaved")
assert(state.settings.quick_replies[1]==original and original.text=="Line 1\nLine 2"
    and notices[#notices]=="Could not save quick replies." and not saved_settings)
can_write=true; dialog[5]("Edited\nmessage")
assert(saved_settings.quick_replies==state.settings.quick_replies and sheet.text=="Saved: Greet")
assert(sheet.actions[3].label=="Greet" and sheet.actions[3].sublabel=="Edited message"
    and state.settings.quick_replies[1].extra.source=="import" and sends==0)
state.current_chat_path="chat-a"
app:show_quick_replies()
local pick = sheet.actions[1]
assert(sheet.title=="Send a quick reply" and pick.label=="Greet" and pick.sublabel=="Edited message")
state.current_chat_path="chat-b"; pick.on_tap(); assert(sends==0)
state.current_chat_path="chat-a"; pick.on_tap(); assert(sends==1)
-- The import completion uses the same management sheet, not the send picker.
local choice
function app:choose_file_path(cb) choice=cb end
local count, skipped = 2, 1
function app:add_quick_reply_file(path) assert(path=="set.json"); return count, skipped end
app:import_quick_replies(); choice("set.json")
assert(sheet.title=="Quick Replies" and sheet.text=="Quick replies imported: 2\nLeft out (scripts or empty): 1")
count=false; app:import_quick_replies(); choice("set.json")
assert(notices[#notices]=="Could not save quick replies." and sends==1)
print("Quick replies: review, persistence failure, metadata and explicit send passed")
