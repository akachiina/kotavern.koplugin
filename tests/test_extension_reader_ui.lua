-- Additive UI contracts do not leak stale dialog callbacks into a later ReaderUI.
package.loaded["kt/files/storage"]={}
package.loaded["kt/files/chat_repo"]={}
package.loaded["kt/core/i18n"]={t=function(s)return s end}
-- No provider payload is serialized by these UI/lifetime tests.
package.loaded.json={}
local A=require("kt/platform/ext_api")
local Tasks=require("kt/platform/ext_tasks")
local app={state={settings={},current_chat_path="one",book_active=true},_book_ui_epoch=1}
local input,read,opened,sheet,called
function app:extension_dialogs()
    return {input=function(_,_,_,_,cb,multi,opts) input={cb=cb,multi=multi,opts=opts} end,
        read=function(spec)read=spec end,sheet=function(spec)sheet=spec;return true end}
end
function app:show_extension_screen(id,params)
    opened={id=id,params=params};return false,"reader_unavailable"
end
local api=A.build(app,{id="reader_test",dir="."})
for _,feature in ipairs{"screens.book_overlay","ui.input.context","ui.read"}do assert(api.has(feature)) end
assert(api.ui.input("Edit","","","Save",function(v)called=v end,true,{context="A\nB"}))
assert(input.multi==true and input.opts.context=="A\nB")
input.cb("first");assert(called=="first")
local deferred
package.loaded["ui/uimanager"]={nextTick=function(_,fn)deferred=fn end}
assert(api.defer(function()called="deferred" end))
app.state.book_active=false;app._book_ui_epoch=2
deferred();assert(called=="deferred","ordinary deferred work survives Book closure")
called="first"
input.cb("late");assert(called=="first")
app.state.book_active=true
input.cb("late after reopen");assert(called=="first")
assert(api.ui.input("Edit","","","Save",function(v)called=v end,true))
assert(input.opts==nil)
assert(not api.ui.input("Edit","","","Save",false,true))
assert(not api.ui.input("Edit","","","Save",function()end,true,{context=123}))
local spec={title="Read",text="Whole\n\nText",actions={{label="Edit",on_tap=function()called="edit" end}}}
assert(api.ui.read(spec) and read.text==spec.text and read.actions[1].on_tap~=spec.actions[1].on_tap)
read.actions[1].on_tap();assert(called=="edit")
app.state.current_chat_path="two"
called="new chat"
read.actions[1].on_tap();assert(called=="new chat")
assert(not api.ui.read({title="Read",text=4}))
assert(not api.ui.read({title="Read",text="Text",actions={{label="Bad",on_tap=true}}}))
api.screens.register{id="panel",title="Panel",book_overlay=true,build=function()return api.ui.page{}end}
local ok,err=api.screens.open("panel",{})
assert(not ok and err=="reader_unavailable" and opened.id=="reader_test.panel")
assert(api.ui.sheet{title="Menu",actions={{label="Action",on_tap=function()called="sheet"end}}})
Tasks.invalidate("reader_test")
sheet.actions[1].on_tap();assert(called=="new chat")
assert(not api.ui.read(spec))
assert(not api.screens.open("panel"))
print("Extension ReaderUI contracts: capability, dispatch errors, old inputs, context/read and lifetime guard passed")

-- The live stack, not mere table existence, decides whether a Book reload
-- waits. Native modal only, Canvas only, and closed stale refs are distinct.
local stack={}
package.loaded["ui/uimanager"]={_window_stack=stack}
package.loaded["device"]={}
package.loaded["ktui/app_view"]={extend=function(_,v)return v end}
for _,module in ipairs{"ktui/primitives","ktui/theme","ktui/kit","ktui/icons","ktui/sheets","ktui/screens/extension"} do
    package.loaded[module]={}
end
package.loaded["ktui/book_overlay"]=nil
local Overlay=require("ktui/book_overlay")
local reader,overlay,dialog={},{},{}
local host={state={book_active=true},_extension_book_overlay=overlay}
stack[1]={widget=reader}
assert(not Overlay.blocks_reload(host))
stack[2]={widget=overlay};assert(Overlay.blocks_reload(host))
stack[2]=nil
host._extension_book_overlay=nil
assert(Overlay.track(host,dialog)==dialog and not Overlay.blocks_reload(host))
stack[2]={widget=dialog};assert(Overlay.blocks_reload(host))
stack[2]=nil;assert(not Overlay.blocks_reload(host))
print("Book reload guard: actual shown modal vs stale tracked ref passed")

-- Native pickers and their non-modal confirmation belong ABOVE the modal
-- extension surface. Cancellation/teardown must restore that surface, not
-- write the chosen file later into a different ReaderUI.
local U=package.loaded["ui/uimanager"]
local picked,queued
function U:show(w)
    local i=#stack
    while i>0 and stack[i].widget.modal and not w.modal do i=i-1 end
    table.insert(stack,i+1,{widget=w})
end
function U:close(w)
    if w.onCloseWidget then w:onCloseWidget() end
    for i=#stack,1,-1 do if stack[i].widget==w then table.remove(stack,i) end end
end
function U:nextTick(fn) queued=fn end
host.state.current_chat_path="chat"
local active=reader
package.loaded["kt/modes/book/session"]={
    ui=function() return active end, app=function() return host end, chat_path=function() return "chat" end,
}
local function picker()
    return assert(Overlay.export_picker(host,function(spec)return spec end,"/home",function(v)picked=v end))
end
host._extension_book_overlay=overlay
overlay.modal=true
U:show(overlay)
assert(picker())
local choice=stack[#stack].widget
assert(not overlay.modal and not choice.modal)
local no,why=Overlay.export_guard(host);assert(not no and why=="busy")
local child={};choice.button_dialog=child;U:show(child)
child=stack[#stack].widget;assert(child==choice.button_dialog)
choice.onConfirm("/chosen");assert(not picked and queued)
U:close(child);U:close(choice)
assert(overlay.modal and stack[#stack].widget==overlay)
queued();assert(picked=="/chosen")
assert(picker());choice=stack[#stack].widget;child={};choice.button_dialog=child;U:show(child)
choice.onConfirm("/stale");Overlay.close_all(host)
assert(#stack==1 and stack[1].widget==reader and overlay.modal)
queued();assert(picked=="/chosen")
local valid=assert(Overlay.export_guard(host));active={};assert(not valid())
print("Book native export: modal ordering, cancellation, stale reader/reload and child cleanup passed")
