## Building extension UI

Register an entry point with api.screens.register{ id, title, where, chrome?, book_overlay?, build }.
where is a list of zero or more of chat_menu, library and settings.
build(ctx) gets {path,params} and returns a page; it may run many times, so
it must not start requests, edit chat data or write persistent values.
Use api.screens.open(id,params?) to open a screen owned by your extension.
It accepts the local id, not the extension-prefixed ID, and returns true
on dispatch or false with a reason. Opening another screen from the same
extension pushes the previous screen and params onto a bounded history;
Back restores it. The default chrome is standard.
When api.has("screens.book_overlay") is true, set book_overlay=true to
allow the same screen to appear over an active Book without closing the
reader. An ordinary screen (no opt-in) preserves the previous List-mode
navigation behavior. In Book, the host reserves a Back and title strip
with no unrelated navigation controls. Its native Tools > KOTavern >
Extensions entry also works when the action bar has zero height. Nested screens, native dialogs
and sheets return to that surface; Back from its root returns to the same
ReaderUI and reading position. Visual edits to the chat itself may cause
normal document repagination after the overlay closes. Set chrome="immersive"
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

### Paged collections (optional v3; `api.has("ui.collection")`)

Return one `ui.collection` in a normal `ui.page`. Give it a dense array of data and a function that returns a `ui.row` or a bounded `ui.canvas` for a single item. Indices are one-based. Build expensive row details **inside** the function; the host calls it only for visible cells. It can be called again on redraw, so do not write data or launch work there. Return an ordinary `ui.text` or `ui.button` in the page to explain an empty result or offer an import.

```lua
local ui = api.ui
api.screens.register{
    id = "notes", title = "Notes", where = {"library"},
    build = function()
        local notes = api.store.get("notes", {})
        local function row(note)
            return ui.row{title = note.title, on_tap = function() ui.toast(note.title) end}
        end
        local page = {}
        if #notes == 0 then page[1] = ui.text("No notes yet.") end
        if api.has("ui.collection") then
            page[#page+1] = ui.collection{items = notes, render = row}
        else
            for _, note in ipairs(notes) do page[#page+1] = row(note) end
        end
        return ui.page(page)
    end,
}
```

`items: table`, `render(item,index): row|canvas` required; optional `key: string` identifies a filter/query or data scope. Repainting the same key keeps the current page number, clamped if records disappear. A different key resets to page 1. Page state is transient, kept only for this registered screen, not written to storage or retained after unloading it. Refresh with `ui.repaint()` or the existing `ui.reload()`. The host does not own filtering or sort order. A new conversation/scope can use a different key.

`columns` sets maximum columns (default 1); `min_width` sets minimum target width in design units (default 160); `item_height` requests minimum cell height (never smaller than the native two-line row). These three optional numbers are positive integers. Actual count is responsive to space, other page controls and native row height. For a gallery, use `columns=3, min_width=180, item_height=200` and return `ui.canvas{paint=function(p) ... end}`. Paint/tap in local `0..p.w, 0..p.h`; drawing and hits are clipped to each cell and the visible body. Cell canvases do not replace the screen or its gestures. Put any non-primary components before the collection as headers and optionally a pinned `ui.primary` after it. Do not combine a full-screen canvas and a collection on the same page. No extension arrows or swipe listener are needed: horizontal gestures and arrows change pages; vertical gestures still scroll long content; no pager is shown for zero or one page. An item-render failure is isolated to that cell.

Optional `ui.page{back=function() ...; return true end, ...}` for a page embedded in a custom mode (covered by the same capability). As with canvas Back, return true only if the action has been consumed (e.g. closing an internal subview). Without it the existing host Back route stays in force. The reserved immersive header Back always provides an escape, without calling the extension's optional Back handler.

### Dialogs and navigation

~~~lua
api.ui.input("Note", old_value, "What to remember?", "Save", function(text)
    if api.chat.path() ~= expected_path then return end
    local ok = api.store.chat.set("note", text, expected_path)
    if ok then api.ui.reload() else api.ui.toast("Could not save note.") end
end, true) -- last argument: multiline
~~~

- ui.input(title, value, hint, ok_label, on_done, multiline?, options?):
  the KOReader keyboard and editor; callback receives accepted text (not
  on cancel). With ui.input.context, pass {context = "Earlier text"} as
  the seventh argument. A compact excerpt is displayed above the editor;
  View context opens the complete, unmodified text without inserting it
  into the draft. Closing that viewer returns to the editor with its text
  and keyboard preserved. Keep context optional; omit it on older hosts.
- ui.read{title,text,actions?}: with ui.read, show plain read-only text
  with native scrolling and no keyboard. actions is an optional array of up to three
  {label,on_tap}; invoking an action closes the viewer first. The user can
  always close it without running an action. Returns true on dispatch, or
  false and a reason on invalid arguments or unavailable host. In particular,
  too_many_actions leaves the viewer unopened.
- ui.number{title,info?,value,min,max,step,unit?,default?,ok_text?,callback}:
  numeric spinner, callback(number) on acceptance.
- ui.sheet{title,text?,header?,quick?,actions,on_close?}: a menu.
  Action fields label, sublabel, value, icon, chevron, enabled, danger,
  checked, on_tap; {header=true,label=…} is a section. With
  ui.sheet.toggle, optional toggle=true/false draws a native on/off switch,
  including the off indicator. It is presentation only: on_tap still
  changes the setting; checked remains the selection mark for pickers. quick contains up to
  five entries. header can contain title/subtitle/image. With
  screens.book_overlay, sheets also use the existing Canvas composition
  over ReaderUI; no mode change or hidden sheet is queued. If the reader
  is temporarily unavailable, returns false, "reader_unavailable".
  On older hosts, a Book action can instead offer ui.confirm or request
  the user switch to List. For a yes/no decision, use ui.confirm.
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

The host guards dialog callbacks against extension reload, chat changes and closure of the Book that opened them. The Book overlay and its tracked dialogs are discarded when the reader or plugin closes; they are not restored on a later session.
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
paragraph wraps and clips to the given rectangle using the theme’s ink on paper. Color tokens ink, paper,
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
The optional `available(ctx) -> boolean` predicate in `api.actions.add` filters a registered action at its declared placements; omit it to keep the previous behavior. Check `api.has("actions.available")`. Return exactly `true` to show the action. The host supplies detached scalar context (e.g. `path`, `message_id`, depending on placement), checks again at dispatch, and hides an action whose predicate raises an error. The ordinary extension error budget applies. Keep predicates quick and free of side effects: no I/O, UI, generation or writes. A run handler should still check prerequisites on older hosts.
```lua
api.actions.add{
    id="connection_note", where={"chat_menu"}, label="Connection note",
    available=function() return api.connections.current() ~= nil end,
    run=function() if api.connections.current() then api.ui.toast("Connection in use") end end,
}
```
Declarative form `{kind="text", text=..., subtext=..., wrap=true}` opts into measured, scrollable multiline informational text (feature `ui.form.wrap`). Omit `wrap` for the existing compact text row; on older hosts a regular `api.ui.text` page component can show a long paragraph. Wrapping adds no keyboard or action.

`api.providers.register{title="Text completion", translate_title=true, ...}` opts a provider's display title into the same on-demand extension catalogue lookup as actions, modes or screens. Omit the property to keep a literal title; older hosts ignore the option. A stored connection is not renamed when the interface language changes.
