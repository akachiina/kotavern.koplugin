## Building extension UI

Register an entry point with api.screens.register{ id, title, where, chrome?, build }.
where is a list of zero or more of chat_menu, library and settings.
build(ctx) gets {path,params} and returns a page; it may run many times, so
it must not start requests, edit chat data or write persistent values.
Use api.screens.open(id,params?) to open a screen owned by your extension.
It accepts the local id, not the extension-prefixed ID, and returns true
on dispatch or false with a reason. Opening another screen from the same
extension pushes the previous screen and params onto a bounded history;
Back restores it. The default chrome is standard. Set chrome="immersive"
to remove the bottom/side navigation and reclaim the full width. A compact
host Back/title strip remains reserved and cannot be intercepted by canvas
callbacks (including on a touch-only device).

An action registers with api.actions.add{ id, label, where, run } and can
be offered in chat_menu, message, character (card actions), or menu_item
(available to a menu builder; never added automatically). In character,
run(ctx) receives {card_id,name}, with the same opaque ID used by api.library.
In chat_menu, it receives the current conversation context including path;
message additionally includes message_id and index. Capture message_id
rather than index if you will work asynchronously; indices can move.
Both actions and screens offer optional order (default 100), and
section="top" pins a chat menu entry instead of grouping it under
Extensions. IDs must be alphanumeric, underscores or hyphens. Set
translate_label=true (action) or translate_title=true (screen) to use a
live locale key. Other labels are plain strings. Translate dynamically
built UI by calling api.t at build time.

### Customize the conversation menu

Use the existing ☰ sheet, not a second menu or chat UI. An extension can
rearrange it for its **own sessions** without affecting ordinary chats.
A menu builder runs only when the sheet opens; translate custom section
labels there. The sheet's close button, Back behavior, action dispatch and
enablement are always native.

~~~lua
local review = api.actions.add{
    id = "review", where = {"menu_item"}, label = "Review draft",
    translate_label = true, icon = "edit",
    run = function(ctx) api.screens.open("review", {session_id=ctx.session_id}) end,
}
api.menus.register{
    id = "authoring", where = "chat_menu", scope = "owned", profile = "author",
    build = function(ctx, menu)
        table.insert(menu.quick, 1, {id=review})
        return menu
    end,
}
~~~

`scope="owned"` (default) applies to the contributor's own sessions;
`profile` optionally narrows this to one local session profile. Use
`scope="chat"` explicitly for ordinary roleplay conversations. Check
`api.has("menus.chat_menu")` before registering on older v3 hosts.

The input is a detached `{quick={...}, sections={{id,label,items={...}},...}}`.
Move, rename, remove or replace entries, or add a section. A row descriptor
is `{id,label?,icon?,value?}`. Its ID refers to a visible action or a
`menu_item` registered by your extension. Existing actions keep their
native handlers, confirmations and disabled state. The quick strip shows
at most five items and draws semantic icons such as `edit`, `book` or
`clock`; body rows use the native text layout. Never infer an action from a
translated label. Return the edited model or mutate the snapshot in place.
Builders compose by ascending `order`, then registered ID. An invalid or
throwing builder is discarded without undoing earlier contributions.

Default conversation shortcuts: `new`, `history`, `context_inspector`, `branch`, `impersonate`. Native
section IDs: `connection`, `conversation`. Native body IDs: `model`,
`persona`, `preset`, `find`, `attachment`, `speaker`,
`group_settings`, `main_chat`, `notes_lore`, `appearance`, `extensions` and
`more`. Owned sessions initially expose `context_inspector` in the body and reserve
the shortcuts for their owner. Availability depends on the current session; move rows from the
snapshot rather than assuming a native command exists. Nested native
confirmation dialogs and submenus are not exposed as callbacks.

### Native components

A page is returned by api.ui.page{ … }:

| Helper | Input / meaning |
|---|---|
| ui.text(text) | Read-only, wrapped line(s). |
| ui.hero(value,caption) | Large value with caption; values may be functions. |
| ui.tabs{items={{label,value},…},active,on_select=function(value)…end} | Single choice in a header; active may be function. |
| ui.choices{items={{label,value},…},get,set=function(value)…end} | A horizontal choice group; get is current value or function. |
| ui.row{title,subtitle?,value?,on_tap?} | Native menu row. value may be function. |
| ui.toggle_row(title,{get=function()…end,set=function(v)…end}) | Native on/off switch using true/false. api.store.ref(key,default) provides compatible get/set pair. |
| ui.button(label,on_tap) | Secondary action. |
| ui.primary(label,on_tap) | Primary action fixed below the scroll content. Only use one per page. |
| ui.canvas{paint,swipe?,back?} | Custom painter, below native components. Use at most one, without long scrolling content. |

A simple declarative form can also use a page containing sections, with rows
of text, section, action, toggle, number, choice or edit kinds.
Use one style of page to keep layout predictable.

~~~lua
api.screens.register{
    id = "preferences", title = "Preferences", where = {"settings"},
    build = function()
        local ref = api.store.ref("font_size", 18)
        return api.ui.page{
            sections = {
                { text = "Reading", rows = {
                    { kind = "number", text = "Font size", min = 12, max = 30,
                      step = 1, get = ref.get, set = ref.set },
                    { kind = "text", text = "Changes apply to this extension." },
                }},
            },
        }
    end,
}
~~~

Row text can be text or label. Common optional fields: subtext, icon, enabled.
action supports value (string or getter), on_tap, chevron and danger;
toggle/number/choice/edit use get and set(value). Number supports min/max/step
and a unit appended to its displayed value. choice options are
{label,value,icon?}; edit has hint, multiline, ok_label and preview(value).
A regular page (not sections) scrolls automatically when using components.

A manifest settings schema is simpler if all you need is preferences.
An extension screen with where={"settings"} takes precedence over the
manifest's automatic settings in the manager.

### Dialogs and navigation

~~~lua
api.ui.input("Note", old_value, "What to remember?", "Save", function(text)
    if api.chat.path() ~= expected_path then return end
    local ok = api.store.chat.set("note", text, expected_path)
    if ok then api.ui.reload() else api.ui.toast("Could not save note.") end
end, true) -- last argument: multiline
~~~

- ui.input(title, value, hint, ok_label, on_done, multiline?): the KOReader
  keyboard and editor; callback receives accepted text (not on cancel).
- ui.number{title,info?,value,min,max,step,unit?,default?,ok_text?,callback}:
  numeric spinner, callback(number) on acceptance.
- ui.sheet{title,text?,header?,quick?,actions,on_close?}: a menu.
  Action fields label, sublabel, value, icon, chevron, enabled, danger,
  checked, on_tap; {header=true,label=…} is a section. quick contains up to
  five entries. header can contain title/subtitle/image. Sheets need the
  KOTavern canvas: opening one directly from Book shows a notice instead.
  It does not queue a sheet, change modes or run any sheet callbacks.
  For a yes/no decision in a Book action, use ui.confirm.
- ui.confirm{title,text,ok_label?,cancel_label?,danger?,on_ok}: confirmation
  for potentially destructive actions; callback only on confirmation.
- ui.toast(text,seconds?): brief feedback.
- ui.reload(): invalidate display-dependent state and redraw.
- ui.repaint(): repaint the current owned screen without invalidating the
  conversation's display-hook cache. Returns false if no owned screen is open.
- ui.pick_file(on_done): native chooser; callback receives the selected path
  only on acceptance. For persistence use api.resources.import instead.
- ui.image_info(path, decode?): returns {width,height,bytes} for supported
  PNG/JPEG/WebP/GIF, or nil with a reason. By default only the header is
  read. Pass true to check decodability during import, after checking sizes.
- ui.back(): native navigation back, not a hardcoded mode transition.

The host guards dialog callbacks against extension reload and chat changes.
Capture message ID (and content/swipe if relevant) before asynchronous work;
dialogs don't make a write atomic by themselves. Use normal
storage/actions APIs to report and handle failures.

### Canvas

Use api.ui.canvas{paint=function(p)…end} as a page component. The painter
has w,h in design units (local origin 0,0); it is not a persistent object.

Painter verbs (all coordinates in design units):
rect(x,y,w,h,color), frame(x,y,w,h,color), text(str,x,y,max_w,role?,align?),
paragraph(str,x,y,w,h,role?), image(path,x,y,w,h,opts?), tap(x,y,w,h,fn,id?),
button(label,x,y,w,h,fn,primary?). Canvas text fits/truncates a single line;
paragraph wraps and clips to the given rectangle. Color tokens ink, paper,
soft, muted follow the host theme; #RGB and #RRGGBB also work. Image paths
should come from public asset/portrait APIs; image defaults to legacy cover/crop. Pass options for the bounded raster
path: {fit="contain" or "cover", align_x=0..1, align_y=0..1}; .5 centers,
0 aligns left/top, 1 right/bottom. Supported formats must pass metadata and
size checks (8 MiB file, 4096 per side, four megapixels decoded/scaled).
Returns true or false with a reason for invalid geometry/size/format.
The old five-argument call retains legacy rendering.

measure(text,width,role?) returns {lines,line_height,height} in design units.
paginate(text,width,height,role?) returns an array of page strings using
KOReader's text layout, or nil with a reason. Page strings are presentation
only: soft-wrap whitespace becomes line breaks. Preserve the stored raw
message separately. paragraph returns its painted {w,h}. overlay(x,y,w,h,
color,opacity) blends a rectangular region using the native graphics
backend; opacity is 0..1. It affects everything in that region, not an
individual image layer. Single-image tint/filter and texture handles are
not yet public. Cache page strings by content, dimensions, and font changes
only when useful; never retain the painter itself.
button registers both appearance and interaction; tap registers only a
callback over the given region, so pair it with a visible affordance.

Canvas swipe(dir) receives host directions; return true to consume the
gesture. back() returns true to consume Back. Returning false delegates
to the host. The host owns navigation and safe exits, and a custom mode
does not need to implement chat persistence or networking.

Example:

~~~lua
api.screens.register{
    id = "counter", title = "Counter", where = {"library"},
    build = function()
        return api.ui.page{
            api.ui.canvas{
                paint = function(p)
                    p.frame(8, 8, p.w - 16, p.h - 16, "ink")
                    p.text(tostring(api.chat.count()), 18, 22, p.w - 36,
                        "default", "center")
                    p.button("Back", 18, p.h - 66, p.w - 36, 42,
                        function() api.ui.back() end)
                end,
            },
        }
    end,
}
~~~

Only update state inside input/touch/actions/event handlers, not painting.
Observe portrait and landscape dimensions; use large touch targets, stable
layouts and no unnecessary animations on e-ink.
