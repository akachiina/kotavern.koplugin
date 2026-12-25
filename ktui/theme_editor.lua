-- Theme draft editor for both native conversation modes. The host owns
-- persistence; neither choosing a group nor rendering a sample applies a look.
local Theme = require("ktui/theme")
local P = require("ktui/primitives")
local Kit = require("ktui/kit")
local Widgets = require("ktui/widgets")
local _ = require("kt/core/i18n").t
local u = Kit.u
local Editor = {}

-- IDs are stable across language changes. Translate only at draw time.
local function categories(kind)
    if kind == "chat" then
        return {
            { "layout", _("Message layout") }, { "font", _("Font and spacing") },
            { "colors", _("Colors") }, { "avatars", _("Avatars and message details") },
            { "css", _("Custom CSS") },
        }
    end
    return {
        { "reading", _("Font and spacing") }, { "messages", _("Page and messages") },
        { "cover", _("Cover") }, { "controls", _("Reading controls") },
        { "labels", _("Words and labels") }, { "css", _("Custom CSS") },
    }
end

local function choose_group(app, d, id)
    d.category, d.page = id, 1
    app:refresh(true)
end

local function fields(app, d, pages)
    local category, rows = d.category, {}
    if not category then
        for _, spec in ipairs(categories(d.kind)) do
            local id, title = spec[1], spec[2]
            rows[#rows+1] = { text=title, callback=function() choose_group(app,d,id) end }
        end
        rows[#rows+1] = { text=_("Restore defaults"), callback=function()
            require("ktui/sheets").confirm(app, {
                title=_("Restore defaults"), text=_("Reset the settings in this draft?"),
                ok_label=_("Restore"), on_ok=function() app:appearance_draft_reset() end,
            })
        end }
        return rows
    end
    local source
    if category == "cover" then source = pages.book_cover_rows(app)
    elseif category == "labels" then source = pages.book_label_rows(app)
    elseif d.kind == "book" then source = pages.book_editor_rows(app)
    else source = pages.chat_editor_rows(app) end
    local group = category -- cover and labels are single-purpose builders
    for _, row in ipairs(source) do
        if row.group then group = row.group
        elseif not row.section and group == category then rows[#rows+1] = row end
    end
    return rows
end

local function draw_row(view, bb, x, y, w, h, row)
    local value = row.value and row.value()
    local swatch
    if row.swatch and type(value)=="string" and value:match("^#%x%x%x%x%x%x$") then
        swatch = require("ffi/blitbuffer").colorFromString(value)
    end
    Widgets.row(view, bb, { x=x,y=y,w=w,h=h, title=row.text,
        subtitle=row.subtext,
        value=not swatch and type(value)=="string" and value or nil, swatch=swatch,
        toggle=row.toggle, toggle_value=value==true, chevron=not row.toggle,
        on_tap=row.callback, enabled=row.enabled,
    })
end

function Editor.draw(view, bb, x, y, w, h, kind, pages)
    local app = view.app
    local d = app.state.appearance_draft
    if not d or d.kind ~= kind then return 0 end
    local pad, gap = Kit.pad(), u(8)
    local bx, bw = x+pad, w-2*pad
    local row_h = math.max(Theme.metrics().touch_min, Theme.line_h("control_bold")+u(18))
    local btn_h, pager_h = Theme.btn_h(), Kit.pager_h()
    local cy = y+gap
    local footer_y = y+h-btn_h-gap
    if d.category then
        for _, spec in ipairs(categories(kind)) do
            if spec[1]==d.category then
                P.vcenter_text(bb, spec[2], bx,cy,bw,row_h,"control_bold")
                break
            end
        end
    else
        -- Name is the draft's name, not a persisted theme or the current chat.
        Kit.row(view,bb,{x=bx,y=cy,w=bw,h=row_h,title=_("Theme name"),
            value=d.name,chevron=true,id="appearance_editor:name",on_tap=function()
                require("ktui/modals").input(_("Theme name"), d.name, _("Theme name"), _("OK"),
                    function(value) app:appearance_draft_set("name",value) end)
            end})
    end
    cy=cy+row_h
    if not d.category and d.copy and d.base_name and d.base_name~="" then
        local source = (_("Based on %1"):gsub("%%1",function() return d.base_name end))
        local sh = Theme.line_h("support")+u(2)
        P.vcenter_text(bb, Widgets.fit_text(source,bw,"support"), bx,cy,bw,sh,"support",{color=Theme.muted})
        cy=cy+sh
    end
    local rows = fields(app,d,pages)
    -- Keep the help line legible without changing the page size when a
    -- switch changes state. Most groups consist entirely of single-line rows.
    for _, row in ipairs(rows) do
        if row.subtext then
            row_h=math.max(row_h,Theme.line_h("control_bold")+Theme.line_h("support")+u(12))
            break
        end
    end
    -- Do not depict reader controls, audio, or shell metadata in a content
    -- bitmap. Keep room for a real tappable row and pagination at large sizes.
    local show_sample = d.category ~= "controls" and d.category ~= "labels"
    local min_rows = math.min(#rows,w>h and 2 or 3)
    local room = footer_y-gap-cy
    local sample_h = math.min(u(kind=="chat" and 272 or 220),
        math.floor(room*(kind=="chat" and 0.55 or 0.44)),
        room-row_h*min_rows-pager_h-gap)
    if show_sample and sample_h>=u(82) then
        require("ktui/screens/appearance").preview(app,bb,bx,cy,bw,sample_h,kind,
            d.theme,false,d.category=="cover" and "cover" or kind=="chat" and "compact" or nil,view)
        cy=cy+sample_h+gap
    elseif kind=="book" and d.category=="cover" and d.theme.cover~=false and d.theme.cover_model~="none" then
        -- Even when no thumbnail fits above the fields, the same viewer is
        -- reachable from a real row using the editor's existing pager.
        table.insert(rows,1,{text=_("View full cover"),callback=function()
            require("ktui/book_preview").open_cover(app,d.theme,false)
        end})
    end
    local available = footer_y-gap-cy
    local capacity = math.max(1,math.floor(available/row_h))
    if #rows>capacity then capacity=math.max(1,math.floor((available-pager_h)/row_h)) end
    local count=math.max(1,math.ceil(#rows/capacity))
    d.page=math.max(1,math.min(count,d.page or 1))
    local first=(d.page-1)*capacity+1
    local rows_y=cy
    for i=first,math.min(first+capacity-1,#rows) do
        draw_row(view,bb,bx,cy,bw,row_h,rows[i]);cy=cy+row_h
    end
    if count>1 then
        local pager_y=footer_y-gap-pager_h
        Kit.pager(view,bb,{x=bx,y=pager_y,w=bw,page=d.page,pages=count,
            bounds={x=x,y=rows_y,w=w,h=pager_y-rows_y},
            context=tostring(d).."\0"..(d.category or ""),
            label=("%d / %d"):format(d.page,count),
            on_page=function(n) d.page=n;app:refresh(true) end})
    end
    if d.category then
        Kit.button(view,bb,{x=bx,y=footer_y,w=bw,h=btn_h,label=_("Back to editor"),
            kind="secondary",id="appearance_editor:back",on_tap=function() choose_group(app,d,nil) end})
    else
        local half=math.floor((bw-gap)/2)
        Kit.button(view,bb,{x=bx,y=footer_y,w=half,h=btn_h,label=_("Cancel"),
            kind="secondary",id="appearance_editor:cancel",on_tap=function() app:appearance_draft_cancel() end})
        Kit.button(view,bb,{x=bx+half+gap,y=footer_y,w=bw-half-gap,h=btn_h,label=_("Save theme"),
            kind="primary",id="appearance_editor:save",on_tap=function() app:appearance_draft_save() end})
    end
    return 0
end

return Editor
