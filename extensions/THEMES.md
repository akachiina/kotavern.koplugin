# Experimental theme API v3

Themes are narrower than custom modes: they restyle the host's native List
or Book presentation while the host still owns messages, actions, touch,
reader margins and pagination. They use the normal extension manifest and
entry point. Enable Debug Mode, then Settings → Debug → Experimental Themes
(API v3), and choose the List and/or Book theme. (This switch is deliberately
experimental.) No theme is applied if the setting is off; old themes stay
compatible.

## A small data-only theme

~~~lua
return function(api)
    api.themes.register{
        id = "reading",
        name = "Reading",
        list = {
            look = { style = "flat", show_avatars = false },
            grid = {
                gap = 4, pad = 8,
                cols = { "1fr" },
                areas = { { "speaker" }, { "body" } },
            },
        },
        book = {
            css = ".reading { margin: 1em 0; }",
            template = '<div class="reading"><b>{speaker}</b>{body}</div>',
        },
    }
end
~~~

Set translate_name=true to use the extension's live message catalogue. The
same theme can support either or both native modes. Every renderer may
provide a partial look table: unspecified fields use the user's native look.

## List: declarative and Lua

List layout is a record, not arbitrary widgets. Native body content still
supports message behavior and hit areas. The message grid describes
pad, gap, width, align, cols, areas, frame. Column sizes are non-negative
design units, percentages, "auto" or fractions like "1fr". The cells
"avatar", "speaker", "time", "body" and "." (empty) must form rectangles
if repeated; body is required. Up to six columns and eight rows.
role.user and role.assistant override the base geometry; when is a
first-matching list of further overrides (min_w, max_w, landscape).

A List shell controls page regions rather than message layout:
cols, rows, areas, pad, gap, decor, when. Rows and columns have the same
sizing except "auto". Regions are "portrait", "messages" (required),
"composer", "impersonate" (optional shortcut) and ".". A missing composer gets the native floating write
button. shell may be a static spec or function receiving the available
w, h, landscape and name. It returns the same spec. See Journal and
Screenplay in the bundled Lua Themes.

The native composer has a compact pencil for **Impersonate**. A custom
shell chooses whether and where it appears: omit the slot to hide it,
or place it in any free grid cell at least 36 × 36 design units. Existing
shells without the slot keep their layout. For example:

~~~lua
shell = {
    cols = { 64, "1fr" }, rows = { "1fr", 72 },
    areas = { { "messages", "messages" }, { "impersonate", "composer" } },
    style = { impersonate = { icon = "edit" } },
}
~~~

Use a semantic icon name or a short `label` instead (label takes priority).
A Lua shell can return the same table with translated labels. The shortcut
is hidden during generation and in extension-owned sessions; it uses the
same native draft action as the conversation menu.

To draw a message with code instead of grid, provide message=function(m).
The fields include w, label_h, avatar_size, role, is_user, time, date,
name, index, prev, next, is_last, is_streaming, show_avatars and landscape.
Call m.measure_body(width) to reserve the height of native content.
Then m.body(x,y,width) must be called exactly once with the same width.
Return a positive height covering the drawing. For example:

~~~lua
message = function(m)
    local inset = 12
    local width = m.w - inset * 2
    local h = m.measure_body(width)
    m.speaker(inset, 4, width)
    m.body(inset, m.label_h + 8, width)
    return m.label_h + h + 16
end
~~~

m.avatar(x,y,size), m.speaker(x,y,w), m.timestamp(x,y,w) place host slots.
m.text_width(str,role) measures single-line labels. Recording operations:
rect(x,y,w,h,color), frame(x,y,w,h,color),
text(str,x,y,w,role?,align?,color?,bold?), image(relative_path,x,y,w,h).
Text uses role default/small/tiny; alignment left/center/right. Palette
tokens ink, paper, soft, muted follow the surface. Images point inside
the theme folder (not absolute paths). Operations are bounded to the
surface. Do not save the recorder or manipulate state during painting.

Use api.themes.grid(spec) to compile a data message grid, then call the
returned function inside your own message callback and decorate as needed.
Grid and message are mutually exclusive in registration.

## Book: document and controls

Book uses KOReader's native reader. Book-specific CSS and HTML style the
generated document; don't implement your own pagination. template and
user_template support host-filled {speaker}, {body}, {index}, {role}.
{speaker} and {body} contain prepared HTML. The Lua equivalent is
message=function(m) returning HTML. m.speaker_html and m.body_html are
already prepared; escape any new strings yourself. cover and separator
callbacks return HTML. See Romance, Manuscript, Theatre and Dossier for
native examples.

The Book bar and HUD are recorded surfaces, not native widget replacements.
Get a copy of the native defaults with api.themes.defaults("bar") or "hud".
The surface spec uses the same cols/rows/areas with optional pad, gap,
when, style, decor and height.

| Part | Slots (native meaning) | Height |
|---|---|---|
| bar | write, previous, another, next, continue, impersonate, menu, bar_toggle, status_left, status_right | 40–160 |
| hud | status, preview, stop, expand | 60–320 |

The optional Book `impersonate` action is not in the default bar. Add it
to `areas` or call `b.slot("impersonate", x, y, w, h, style)` in a Lua
bar; leave it out to keep only the native menu entry. Every Book bar action
can use a native semantic icon instead of its label, e.g.
`style = { impersonate = { icon = "edit", edge = "frame" } }`. A custom
label wins over the icon; an unknown icon falls back to the native label.
A Lua bar can also use `b.image("icons/pen.png", x, y, w, h)` and
`b.action("impersonate", x, y, w, h)` for its own artwork.

Required expanded bar slots: write and menu. Include bar_toggle too;
for older themes the host supplies it. Required HUD slots: preview and stop.
Style per slot: fill/color (palette), bold, label (up to 32 bytes),
align, edge (left/right/top/bottom/frame), role (default/small/tiny),
inset. Decor may contain up to twelve rectangles, frames, text or images;
their x/y/w/h can be design units or percentages. Use relative file paths.

Make a compact bar by adding collapsed_height (0 for hidden; otherwise
24 through the expanded height) and optional collapsed spec with
bar_toggle slot. The host manages state, reserves the correct height and
repaginates without document reconstruction. With height zero, restore
from the KOReader reader menu Tools → KOTavern.

~~~lua
local bar = api.themes.defaults("bar")
bar.collapsed_height = 28
bar.collapsed = {
    cols = { "1fr", "25%", "1fr" },
    rows = { "1fr" },
    areas = { { ".", "bar_toggle", "." } },
    style = { bar_toggle = { role = "tiny", edge = "frame" } },
}
~~~

An advanced part may specify draw=function(b) instead of its grid. The
context uses the same recorder verbs and adds slot(name,x,y,w,h,style?)
with native behavior and hit regions. Bar context supplies w/h, landscape,
collapsed, busy, current page/pages, swipe (n/of if present),
status_left/right and facts (connection/model/tokens/messages). The HUD
provides host-updated live status and preview; the painter owns them.
Declaring a slot is often simpler and more efficient than drawing or
registering the click yourself. api.themes.surface("bar" or "hud",spec)
compiles the data surface for use inside a Lua draw callback.

## Good citizen

Do not depend on the order of paints or capture a chat's old data indefinitely.
When data read by your theme changes outside a paint, call
api.themes.invalidate(); don't call it from draw/message. Use the native
slots rather than directly invoking chat commands. Design with real e-ink
font sizes, portrait/landscape and small screens. Test both compact and
expanded bars. Invalid render callbacks fall back to native presentation;
repeated failing callbacks are disabled for the session.

The bundled Lua Themes are executable examples of these approaches.
