-- Settings > Extensions: what is installed, what is on, what failed.

local Blitbuffer = require("ffi/blitbuffer")
local P = require("ktui/primitives")
local Theme = require("ktui/theme")
local Kit = require("ktui/kit")
local Widgets = require("ktui/widgets")
local Extensions = require("kt/platform/extensions")
local Updates = require("kt/platform/ext_updates")
local Icons = require("ktui/icons")
local _ = require("kt/core/i18n").t

local Manager = {}

local u = Kit.u

-- Where an extension's own settings live: its "settings" screen.
local function settings_screen(id)
    for _i, screen in ipairs(Extensions.screens("settings")) do
        if screen.owner == id then return screen end
    end
end

local function schema_form(app, entry)
    local ext = Extensions.loaded_entry(entry.id)
    local spec = ext and Extensions.schema_spec(entry, ext.api)
    if not spec then return nil end
    local rows = {}
    for _i, row in ipairs(spec.sections[1].rows) do
        local current = row.get()
        local value = row.kind == "toggle" and (current and _("on") or _("off")) or tostring(current or "")
        for _oi, option in ipairs(row.kind == "choice" and row.options or {}) do
            if option.value == current then value = option.label end
        end
        local function save(value)
            local ok=row.set(value)
            if ok==false then
                require("ktui/notify").toast(_("Could not save: ")..row.text,"problem")
            end
            app:refresh(true)
        end
        rows[#rows + 1] = { label = row.text, value = row.kind ~= "toggle" and value or nil,
            on_tap = function()
            if row.kind == "toggle" then
                save(not current)
                require("ktui/sheets").show(app, {title=Extensions.display_metadata(entry), actions=schema_form(app,entry)})
                return
            end
            if row.kind == "choice" then
                local choices = {}
                for _oi, option in ipairs(row.options or {}) do
                    choices[#choices + 1] = { label = option.label, checked = option.value == current,
                        on_tap = function()
                            save(option.value)
                        end }
                end
                require("ktui/sheets").show(app, { title = row.text, actions = choices })
                return
            end
            if row.kind=="number" and row.min and row.max and row.min<=row.max then
                require("ktui/modals").number{title=row.text, value=math.max(row.min,math.min(row.max,tonumber(current) or row.min)),
                    min=row.min,max=row.max,step=row.step,unit=row.unit,ok_text=_("Save"),
                    callback=save}
                return
            end
            require("ktui/modals").input(row.text, value, row.hint or "", _("Save"), function(text)
                local result=row.kind=="number" and tonumber(text) or text
                if row.kind=="number" then
                    result=tonumber(text)
                    if not result then return end
                    if row.min then result=math.max(row.min,result) end
                    if row.max then result=math.min(row.max,result) end
                end
                save(result)
            end, nil, row.multiline)
        end }
        if row.kind=="toggle" then rows[#rows].toggle=current==true end
    end
    return rows
end

local function open_link(app, url)
    if type(url)~="string" or not url:match("^https?://") or url:find("[%c%s]") then return end
    require("ktui/sheets").confirm(app,{
        title=_("Open link"),text=url,ok_label=_("Open"),
        on_ok=function() require("device"):openLink(url) end,
    })
end

local function local_read(entry, field)
    local path=Extensions.relative_file(entry.dir,entry[field])
    if not path then return nil end
    local f=io.open(entry.dir.."/"..path,"rb")
    if not f then return nil end
    local data=f:read(128*1024+1)
    f:close()
    if not data then return nil end
    if #data>128*1024 then
        local last=128*1024
        while last>0 do
            local b=data:byte(last+1)
            if not b or b<128 or b>=192 then break end
            last=last-1
        end
        data=data:sub(1,last).."\n\n[".._("Document truncated.").."]"
    end
    return data,path
end

-- Reuse the existing chat/Book Markdown+HTML encoder and native TextViewer.
-- Remote images remain links/placeholders. Only explicitly validated local
-- images can be opened via the separate native image viewer.
function Manager.document(app, entry, field)
    local text,path=local_read(entry,field)
    if not text then require("ktui/notify").toast(_("Document unavailable."),"notice");return end
    local html=require("ktui/chat_bubbles").encode_html(text)
    -- Do not let README text trigger KOTavern's internal kt: action links.
    html=html:gsub('<a href="kt:[^"]*"[^>]*>(.-)</a>',"<span>%1</span>")
    local images={}
    local base=path:match("^(.*)/[^/]+$") or ""
    for _,block in ipairs(require("ktui/md").parse(text)) do
        if block.kind=="image" and type(block.url)=="string" and #images<12 then
            local url=block.url
            if url:sub(1,2)=="./" then url=url:sub(3) end
            local relative=Extensions.relative_file(entry.dir,(base~="" and base.."/" or "")..url)
            if relative then
                local file=entry.dir.."/"..relative
                local info=P.image_info(file)
                if info and info.width>0 and info.height>0 and info.width*info.height<=3*1024*1024
                    and info.bytes and info.bytes<=8*1024*1024 and not relative:lower():match("%.gif$") then
                    images[#images+1]={file=file,label=block.alt~="" and block.alt or relative}
                end
            end
        end
    end
    local U=require("ui/uimanager")
    local viewer
    local buttons={}
    if #images>0 then
        buttons[#buttons+1]={text=_("Images"),callback=function()
            local rows={}
            for _,image in ipairs(images) do
                rows[#rows+1]={text=image.label,callback=function()
                    U:show(require("ui/widget/imageviewer"):new{file=image.file,title=image.label,fullscreen=true})
                end}
            end
            require("ktui/modals").actions(_("Images"),rows)
        end}
    end
    buttons[#buttons+1]={text=_("Close"),callback=function()viewer:onClose()end}
    viewer=require("ui/widget/textviewer"):new{
        title=Extensions.display_metadata(entry).." · "..(field=="readme" and "README" or "CHANGELOG"),
        text=html,text_format="html",buttons_table={buttons},
    }
    U:show(viewer)
end

function Manager.details(app, entry)
    local source=Updates.source(entry,app.state.settings)
    local out={}
    local function line(label,value)
        if value and value~="" then out[#out+1]=label..": "..tostring(value) end
    end
    local name, description = Extensions.display_metadata(entry)
    if description ~= "" then
        out[#out+1]=description
        out[#out+1]=""
    end
    line(_("Author"),entry.author)
    line(_("Version"),entry.version)
    line(_("Extension ID"),entry.id)
    line(_("License"),entry.license)
    if entry.api_min then
        line(_("Extension API"),entry.api_min==entry.api_max and entry.api_min or entry.api_min.."–"..entry.api_max)
    end
    line(_("Minimum KOTavern version"),entry.min_app)
    line(_("Repository"),entry.repository)
    if source then
        line(_("Update source"),source.url)
    elseif entry.bundled then line(_("Update source"),_("Included with KOTavern"))
    else line(_("Update source"),_("None")) end
    line(_("Homepage"),entry.homepage)
    line(_("Documentation"),entry.documentation)
    local viewer
    viewer=require("ui/widget/textviewer"):new{title=name,text=table.concat(out,"\n"),
        buttons_table={{{text=_("Close"),callback=function()viewer:onClose()end}}}}
    require("ui/uimanager"):show(viewer)
end

function Manager.distribution(app,entry)
    local source=Updates.source(entry,app.state.settings)
    local state=app.state.extension_update_results or {}
    local candidate=state[entry.id]
    local actions={}
    if source then
        actions[#actions+1]={label=_("Check for updates"),on_tap=function()app:check_extension_updates(entry.id)end}
        if candidate and candidate.available then
            actions[#actions+1]={label=_("Update"),value=candidate.version,
                on_tap=function()app:update_extension(entry.id)end}
        elseif candidate and candidate.error then
            actions[#actions+1]={label=_("Update check failed"),on_tap=function()require("ktui/modals").info(candidate.error)end}
        elseif candidate then actions[#actions+1]={label=_("Already up to date."),enabled=false} end
    end
    actions[#actions+1]={label=_("Change extension source"),value=source and source.url or _("None"),
        on_tap=function()app:change_extension_source(entry.id,false)end}
    local declared=Updates.normalize_url(entry.update_url)
    if source and declared~=source.url then
        actions[#actions+1]={label=declared and _("Restore declared source") or _("Remove update source"),
            on_tap=function()app:change_extension_source(entry.id,true)end}
    end
    actions[#actions+1]={label=_("Update from ZIP"),on_tap=function()
        require("kt/app/extension_manager").local_update(app,entry.id,"file")end}
    actions[#actions+1]={label=_("Update from folder"),on_tap=function()
        require("kt/app/extension_manager").local_update(app,entry.id,"folder")end}
    require("ktui/sheets").show(app,{title=_("Distribution"),actions=actions})
end

function Manager.actions(app, entry, problem)
    local Sheets = require("ktui/sheets")
    local actions = {}
    local screen = settings_screen(entry.id)
    if screen then
        actions[#actions + 1] = { label = _("Settings"), chevron = true,
            on_tap = function() app:show_extension_screen(screen.id) end }
    else
        local rows=schema_form(app,entry)
        if rows and #rows>0 then
            actions[#actions+1]={label=_("Settings"),chevron=true,on_tap=function()
                Sheets.show(app,{title=Extensions.display_metadata(entry),actions=schema_form(app,entry) or {}})
            end}
        end
    end
    actions[#actions+1]={label=_("About"),chevron=true,on_tap=function()Manager.details(app,entry)end}
    if entry.readme then actions[#actions+1]={label="README",chevron=true,on_tap=function()Manager.document(app,entry,"readme")end} end
    if entry.changelog then actions[#actions+1]={label="CHANGELOG",chevron=true,on_tap=function()Manager.document(app,entry,"changelog")end} end
    if entry.documentation and entry.documentation:match("^https?://") then
        actions[#actions+1]={label=_("Documentation"),chevron=true,on_tap=function()open_link(app,entry.documentation)end}
    end
    if entry.homepage and entry.homepage:match("^https?://") and entry.homepage~=entry.documentation then
        actions[#actions+1]={label=_("Homepage"),chevron=true,on_tap=function()open_link(app,entry.homepage)end}
    end
    if problem then
        actions[#actions + 1] = { label = _("View details"), chevron = true, on_tap = function()
            require("ktui/modals").info(problem)
        end }
        actions[#actions + 1] = { label = _("Try again"),
            on_tap = function() app:set_extension_enabled(entry.id, true) end }
    end
    if not entry.error then
        actions[#actions + 1] = { label = entry.enabled and _("Turn off") or _("Turn on"),
            on_tap = function() app:set_extension_enabled(entry.id, not entry.enabled) end }
    end
    if not entry.bundled then
        actions[#actions+1]={label=_("Distribution"),chevron=true,on_tap=function()Manager.distribution(app,entry)end}
        actions[#actions + 1] = { label = _("Remove"), danger = true, on_tap = function()
            Sheets.confirm(app, {
                title = _("Remove extension"),
                text = _("The extension and its settings are removed."),
                ok_label = _("Remove"), danger = true,
                on_ok = function() app:remove_extension(entry.id) end,
            })
        end }
    end
    Sheets.show(app, { title = Extensions.display_metadata(entry), actions = actions })
end

function Manager.install_menu(app)
    local safe = (app.state.settings.extensions or {}).safe_mode == true
    require("ktui/sheets").show(app, { title = _("Install extension"), actions = {
        { label = _("From a ZIP address"), on_tap = function() app:install_extension("url") end },
        { label = _("From a ZIP file"), on_tap = function() app:install_extension("file") end },
        { label = _("From a folder (its manifest.json)"), on_tap = function() app:install_extension("folder") end },
        { header = true, label = _("Recovery") },
        { label = _("Safe mode"), value = safe and _("on") or _("off"),
          on_tap = function() app:set_extension_safe_mode(not safe) end },
    } })
end

local function origin(entry)
    local out={}
    if entry.author and entry.author~="" then out[#out+1]=entry.author end
    if entry.version and entry.version~="" then out[#out+1]="v"..entry.version:gsub("^v","") end
    if #out==0 then return entry.id end
    return table.concat(out," · ")
end

function Manager.draw(view,bb,x,y,w,h,scroll)
    -- This is readable metadata (including update errors), not disabled chrome.
    local info_ink = Theme.get_theme()=="light" and Blitbuffer.COLOR_GRAY_6 or Theme.muted
    P.rect(bb,x,y,w,h,Theme.bg)
    local app=view.app
    local pad=Kit.pad()
    local inner=w-pad*2
    local entries=app.state.extensions or Extensions.list(app.state.settings)
    local problems={}
    for _,problem in ipairs(Extensions.problems(app.state.settings,entries))do problems[problem.id]=problem.text end
    local safe=(app.state.settings.extensions or {}).safe_mode==true
    local warning=safe and _("Safe mode: installed extensions are not loaded.")
        or _("Extensions run code on your device and can read your data. Install only from people you trust.")
    local warning_h=P.paragraph_height(warning,inner,"quote")+u(20)
    local footer_y=y+h-warning_h

    local op=app.state.extension_transfer
    local toolbar=Theme.btn_h()+u(12)
    local button_label=op and _("Cancel") or _("Check updates")
    local has_source=false
    for _,entry in ipairs(entries) do
        if Updates.source(entry,app.state.settings) then has_source=true;break end
    end
    local show_button=op or has_source
    local bw=show_button and math.min(inner,Kit.button_w(button_label)) or 0
    local function chrome()
    P.rect(bb,x,y,w,toolbar,Theme.bg)
    P.rect(bb,x,footer_y,w,warning_h,Theme.bg)
    Kit.rule(bb,x,footer_y,w,Theme.ink)
    P.paragraph(bb,warning,x+pad,footer_y+u(10),inner,warning_h-u(20),"quote",{bgcolor=Theme.bg})
    if show_button then Kit.button(view,bb,{x=x+w-pad-bw,y=y+u(6),w=bw,h=Theme.btn_h(),label=button_label,
        kind="secondary",id="extensions:check",on_tap=function()
            if op then app:cancel_extension_operation()else app:check_extension_updates()end
        end}) end
    local available=0
    for _,result in pairs(app.state.extension_update_results or {})do if result.available then available=available+1 end end
    local status=op and op.text or (available>0 and (_("Updates available: ")..available) or (_("Extensions: %d"):format(#entries)))
    local status_w=math.max(0,inner-bw-u(8))
    if status_w>u(40) then
        P.vcenter_text(bb,Widgets.fit_text(status,status_w,"support"),x+pad,y,status_w,toolbar,"support",{color=info_ink})
    end
    Kit.rule(bb,x,y+toolbar,w,Theme.hairline)
    end
    local ly=y+toolbar
    local lh=math.max(0,footer_y-ly)

    local row_h=math.max(u(86),Theme.line_h("name")+2*Theme.line_h("support")+u(20))
    local items={}
    for _i,bundled in ipairs{true,false}do
        local group={}
        for _,entry in ipairs(entries)do if entry.bundled==bundled then group[#group+1]=entry end end
        if #group>0 then
            local heading={heading=bundled and _("Included with KOTavern") or _("Installed extensions"),
                h=Kit.section_h(),keep_next=true}
            items[#items+1]=heading
            for _,entry in ipairs(group)do
                items[#items+1]={entry=entry,problem=problems[entry.id],h=row_h,group=heading}
            end
        end
    end
    if #items==0 then
        P.paragraph(bb,_("No extensions found."),x+pad,ly+u(20),inner,math.max(1,lh-u(40)),"default",{bgcolor=Theme.bg})
        chrome()
        return 0
    end
    local max_scroll=Kit.paged_list(view,bb,{
        x=x,y=ly,w=w,h=lh,items=items,row_h=row_h,scroll=scroll,
        slot=app:scroll_key(),app=app,draw=function(item,top)
        if item.heading then Kit.section(bb,x+pad,top,inner,item.heading);return end
        local entry,problem=item.entry,item.problem
        local name, description = Extensions.display_metadata(entry)
        local state=problem and ("! ".._("error")) or entry.enabled and ("● ".._("on")) or ("○ ".._("off"))
        local state_w=P.text_size(state,nil,"control_bold").w
        local icon_size=math.min(u(46),row_h-u(20))
        local ix=x+pad
        local iy=top+math.floor((row_h-icon_size)/2)
        local icon=entry.icon and Extensions.relative_file(entry.dir,entry.icon)
        local drawn=false
        if icon then
            local file=entry.dir.."/"..icon
            local info=P.image_info(file)
            if info and info.width>0 and info.height>0 and info.width*info.height<=512*512
                and info.bytes and info.bytes<=1024*1024 then
                drawn=P.image(bb,file,ix,iy,icon_size,icon_size,{cover=true})
            end
        end
        if not drawn then
            P.border(bb,ix,iy,icon_size,icon_size,1,Theme.hairline,nil,Theme.panel)
            Icons.center(bb,"plug",ix,iy,icon_size,icon_size,u(22))
        end
        local start=ix+icon_size+u(12)
        local text_w=math.max(1,x+w-pad-state_w-u(12)-start)
        local name_h,sub_h=Theme.line_h("name"),Theme.line_h("support")
        local line=top+math.floor((row_h-name_h-sub_h*2)/2)
        P.text(bb,Widgets.fit_text(Widgets.sanitize(name),text_w,"name"),start,line,text_w,"name")
        P.text(bb,Widgets.fit_text(origin(entry),text_w,"support"),start,line+name_h,text_w,"support",{color=info_ink})
        local result=(app.state.extension_update_results or {})[entry.id]
        local paused=safe and not entry.bundled and entry.enabled
        local subtitle=problem or (paused and _("Paused by Safe Mode")) or (result and result.available and (_("Update available").." · "..result.version))
            or (result and result.error and _("Update check failed")) or description
        P.text(bb,Widgets.fit_text(Widgets.sanitize(subtitle),text_w,"support"),start,line+name_h+sub_h,text_w,"support",{color=info_ink})
        P.text(bb,state,x+w-pad-state_w,line+math.floor(name_h/2),state_w,"control_bold")
        Kit.rule(bb,x+pad,top+row_h-math.max(1,u(1)),inner)
        local hit_y=math.max(top,ly)
        local hit_h=math.max(0,math.min(top+row_h,footer_y)-hit_y)
        if hit_h==0 then return end
        P.hit(view,x,hit_y,w,hit_h,function()Manager.actions(app,entry,problem)end,"ext:"..entry.id)
        if not entry.error then
            P.hit(view,x+w-pad-state_w-u(12),hit_y,state_w+u(12)+pad,hit_h,function()
                app:set_extension_enabled(entry.id,not entry.enabled)
            end,"ext_toggle:"..entry.id)
        end
    end})
    chrome()
    return max_scroll
end

return Manager
