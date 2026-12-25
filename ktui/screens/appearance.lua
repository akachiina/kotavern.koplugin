-- Appearance displays the actual selected theme; browsing and editing a
-- candidate never changes a chat. A theme's scope is chosen at application.
local P=require("ktui/primitives")
local T=require("ktui/theme")
local K=require("ktui/kit")
local W=require("ktui/widgets")
local Catalog=require("ktui/appearance_catalog")
local I18n=require("kt/core/i18n")
local _=I18n.t
local u=K.u
local A={}

local function row(view,bb,x,y,w,h,title,value,id,fn)
    return K.row(view,bb,{x=x,y=y,w=w,h=h,title=title,value=value,id="appearance:"..id,
        on_tap=fn,chevron=fn~=nil})
end
local function btn(view,bb,x,y,w,h,label,id,fn,primary)
    K.button(view,bb,{x=x,y=y,w=w,h=h,label=label,id="appearance:"..id,
        kind=primary and "primary" or "secondary",enabled=fn~=nil,on_tap=fn})
end
local function pair(view,bb,x,y,w,h,left,right)
    local gap=u(8)
    local half=math.floor((w-gap)/2)
    btn(view,bb,x,y,half,h,unpack(left))
    btn(view,bb,x+half+gap,y,w-half-gap,h,unpack(right))
end
local function select_tabs(view,bb,x,y,w,items)
    -- Fixed cells keep the last tab accessible at large fonts and in languages
    -- with longer names (Kit.tabs intentionally drops tabs that don't fit).
    local h=K.tabs_h()
    local side=math.floor(w/#items)
    for i,tab in ipairs(items) do
        local cx=x+(i-1)*side
        local cw=i==#items and w-(i-1)*side or side
        local role=tab.active and "control_bold" or "control"
        P.center_text_box(bb,W.fit_text(tab.label,cw-u(8),role),cx,y,cw,h,role)
        if tab.active then P.rect(bb,cx+u(4),y+h-u(4),cw-u(8),u(4),T.ink) end
        P.hit(view,cx,y,cw,h,tab.on_tap,tab.id)
    end
    K.rule(bb,x,y+h-1,w)
    return h
end
local function info(bb,x,y,w,h,text,role)
    P.vcenter_text(bb,text,x,y,w,h,role or "support",{color=role and T.ink or T.muted})
end
local function render(app,bb,x,y,w,h,kind,look,renderer,section)
    local module=kind=="book" and "ktui/book_preview" or "ktui/chat_preview"
    local ok,rendered,cached=pcall(function()
        return require(module).render(app,bb,x,y,w,h,look,renderer or false,section)
    end)
    return ok and rendered,cached
end
function A.preview(app,bb,x,y,w,h,kind,look,renderer,section,view)
    local cap=T.line_h("support")+u(5)
    local ph=h-cap
    if ph<24 then return end
    local cover_off=false
    if section=="cover" and kind=="book" then
        local BookTheme=require("kt/modes/book/theme")
        local effective=renderer and renderer.look and BookTheme.overlay(look,renderer.look) or BookTheme.normalize(look)
        cover_off=not effective.cover
    end
    local rendered,cached
    if not cover_off then rendered,cached=render(app,bb,x,y,w,ph,kind,look,renderer,section) end
    if cover_off then
        P.rect(bb,x,y,w,ph,T.panel)
        P.center_text_box(bb,_("This theme has no cover."),x,y,w,ph,"support",{color=T.muted})
    elseif not rendered then
        P.rect(bb,x,y,w,ph,T.panel)
        P.center_text_box(bb,_("Preview unavailable"),x,y,w,ph,"support",{color=T.muted})
    end
    P.stroke(bb,x,y,w,ph,math.max(1,u(1)),T.hairline)
    local expand=section=="cover" and rendered and view
    if expand then
        P.hit(view,x,y,w,h,function() require("ktui/book_preview").open_cover(app,look,renderer or false,cached) end,
            "appearance:full_cover")
    end
    P.rect(bb,x,y+ph,w,cap,T.bg)
    P.center_text_box(bb,expand and _("View full cover") or section=="cover" and _("Cover preview") or kind=="book" and _("Book content preview · reader controls omitted")
        or _("Message content preview"),x,y+ph,w,cap,"support",{color=expand and T.ink or T.muted})
end

local function active(app,kind,list)
    local base,scope,extension=Catalog.resolve(app,kind,list,"chat")
    return extension or base,base,scope,extension
end
local function release_gallery(app)
    local c=app._appearance_gallery_icons
    if c then
        for _,image in pairs(c.images) do if image then image:free() end end
        app._appearance_gallery_icons=nil
    end
end
local function open_hub(app,kind)
    app.state.appearance_gallery_origin_tab=nil
    app:navigate("settings_appearance",{appearance_tab=kind})
end
function A.open_gallery(app,kind,scope)
    release_gallery(app)
    if app.state.page=="settings_appearance" then
        app.state.appearance_gallery_origin_tab=app.state.appearance_tab or "app"
    end
    app:navigate("appearance_gallery",{appearance_tab=kind,appearance_filter="all",appearance_page=1,appearance_gallery_scope=scope or "auto"})
end
function A.open_details(app,kind,id,scope)
    release_gallery(app)
    app:navigate("appearance_details",{appearance_tab=kind,appearance_candidate=id,
        appearance_target=scope~="global" and app:appearance_has_chat() and "chat" or "global"})
end
local function change_renderer(app,kind,value)
    app:save_setting(Catalog.extension_key(kind),value)
    if kind=="book" then app:refresh_book_theme() else app:refresh_bubble_theme() end
    app:refresh(true)
end
local function confirm_off(app,kind,after)
    require("ktui/sheets").confirm(app,{title=_("Turn off extension theme"),
        text=_("Turn off this extension theme for all chats in this mode?"),
        ok_label=_("Turn off"),on_ok=function() change_renderer(app,kind,"");if after then after() end end})
end
local function menu(app,kind)
    local actions={}
    if kind=="chat" then
        actions[#actions+1]={label=_("Import theme"),icon="upload",on_tap=function()app:import_bubble_theme()end}
        actions[#actions+1]={label=_("Import theme package…"),icon="upload",on_tap=function()app:import_theme_pack()end}
    else
        actions[#actions+1]={label=_("Import theme"),icon="upload",on_tap=function()app:import_book_theme()end}
    end
    require("ktui/sheets").show(app,{title=_("Import theme"),actions=actions})
end

local function app_tab(view,bb,x,y,w,h)
    local app,s=view.app,view.app.state.settings
    local entries={}
    local function add(id,title,value,fn)
        entries[#entries+1]={draw=function(cy,rh)row(view,bb,x,cy,w,rh,title,value,id,fn)end}
    end
    add("theme",_("Theme"),s.theme=="inverted" and _("Inverted") or _("Light"),function()
        app:choose_setting("theme",_("Theme"),{{label=_("Light"),value="light"},{label=_("Inverted"),value="inverted"}})
    end)
    entries[#entries+1]={draw=function(cy,rh)
        local side=math.min(math.floor(w/6),u(56))
        P.vcenter_text(bb,_("Font size"),x,cy,w-side*3,rh,"control_bold")
        local function step(bx,d,label)
            P.center_text_box(bb,label,bx,cy,side,rh,"heading")
            P.hit(view,bx,cy,side,rh,function()
                app:save_setting("base_font_size",math.max(T.MIN_BASE_FONT_SIZE,
                    math.min(T.MAX_BASE_FONT_SIZE,(tonumber(s.base_font_size) or 18)+d)))
                app:refresh(true)
            end,"appearance:font_"..(d==1 and "plus" or "minus"))
        end
        step(x+w-side*3,-1,"−")
        P.center_text_box(bb,tostring(s.base_font_size),x+w-side*2,cy,side,rh,"control")
        step(x+w-side,1,"+");K.rule(bb,x,cy+rh-1,w)
    end}
    local density={compact=_("Compact"),normal=_("Normal"),spacious=_("Spacious")}
    add("density",_("Interface spacing"),density[s.density] or density.normal,function()
        app:choose_setting("density",_("Interface spacing"),{{label=density.compact,value="compact"},
            {label=density.normal,value="normal"},{label=density.spacious,value="spacious"}})
    end)
    local choices=require("ktui/pages").chat_mode_choices()
    local title=_("List")
    for _,mode in ipairs(choices) do if mode.id==s.chat_mode then title=mode.title end end
    add("chat_mode",_("Default chat mode"),title,function()
        local actions={}
        for _,mode in ipairs(choices) do actions[#actions+1]={label=mode.title,icon=mode.icon,
            checked=mode.id==s.chat_mode,on_tap=function()app:set_chat_mode(mode.id)end} end
        require("ktui/sheets").show(app,{title=_("Default chat mode"),actions=actions})
    end)
    add("dashboard",_("Dashboard"),nil,function()app:navigate("settings_dashboard")end)
    add("chat_themes",_("Browse List themes"),nil,function()A.open_gallery(app,"chat")end)
    add("book_themes",_("Browse Book themes"),nil,function()A.open_gallery(app,"book")end)
    local rh=K.row_h()
    if #entries*rh<=h then
        for i,e in ipairs(entries) do e.draw(y+(i-1)*rh,rh) end
        return 0
    end
    local slot=app:scroll_key()
    return K.paged_list(view,bb,{x=x,y=y,w=w,h=h,items=entries,row_h=rh,
        slot=slot,scroll=app.state.scroll[slot],app=app,draw=function(e,cy)e.draw(cy,rh)end})
end

local function hub(view,bb,x,y,w,h,kind)
    local app=view.app
    local list=Catalog.list(app,kind)
    local current,base,scope,ext=active(app,kind,list)
    local default=Catalog.resolve(app,kind,list,"global")
    local has_chat=app:appearance_has_chat()
    local rh,bh,gap=K.row_h(),T.btn_h(),u(8)
    local title_h=T.line_h("heading")+u(5)
    local small=T.line_h("support")+u(4)
    local rows={}
    if ext then
        rows[#rows+1]={_("Turn off extension theme"),nil,"ext_off",function()confirm_off(app,kind)end}
    else
        rows[#rows+1]={_("Default for chats"),default.name,"default",function()
            A.open_gallery(app,kind,"global")
        end}
        if has_chat and scope=="chat" then
            rows[#rows+1]={_("Use the default theme"),nil,"follow_default",function()app:appearance_follow_default(kind)end}
        end
    end
    if kind=="book" and has_chat then rows[#rows+1]={_("Open in Book mode"),nil,"see_book",function()
        app:open_book(app.state.current_chat_path)
    end} end
    local cy=y+gap
    K.caps(bb,_("Current theme"),x,cy,w)
    cy=cy+T.line_h("label")+u(5)
    info(bb,x,cy,w,title_h,current.name,"heading");cy=cy+title_h
    local chat_title=app.state.current_group and app.state.current_group.name or app.state.current_character
    local where=scope=="chat" and (chat_title and string.format(_("Only in %s"),chat_title) or _("Only this chat"))
        or (has_chat and _("This chat uses the default theme.") or _("Default for chats"))
    local sub=ext and _("Extension themes apply to all chats in this mode.") or (Catalog.source(current).." · "..where)
    info(bb,x,cy,w,small,sub);cy=cy+small+gap
    local rest=h-(cy-y)-bh-gap*3
    rh=math.min(rh,math.max(u(32),math.floor(rest/math.max(1,#rows))))
    local ph=math.min(u(260),rest-rh*#rows)
    if ph>=u(76) then A.preview(app,bb,x,cy,w,ph,kind,base.theme,ext and ext.renderer);cy=cy+ph+gap end
    if ext then
        btn(view,bb,x,cy,w,bh,_("Change theme"),"change",function()A.open_gallery(app,kind)end,true)
    else
        pair(view,bb,x,cy,w,bh,{_("Change theme"),"change",function()A.open_gallery(app,kind)end,true},
            {_("Customize"),"adjust",function()app:appearance_edit_candidate(kind,base,has_chat and "chat" or "global",has_chat or base.source~="user")end})
    end
    cy=cy+bh+gap
    for _,r in ipairs(rows) do row(view,bb,x,cy,w,rh,r[1],r[2],r[3],r[4]);cy=cy+rh end
    return 0
end
function A.draw(view,bb,x,y,w,h)
    local app=view.app
    local tab=app.state.appearance_tab or "app"
    local items={}
    for _,t in ipairs({{"app",_("App")},{"chat",_("List")},{"book",_("Book")}}) do
        items[#items+1]={label=t[2],id="appearance_tab:"..t[1],active=tab==t[1],on_tap=function()
            app.state.appearance_tab=t[1];app.state.scroll[app:scroll_key()]=0;app:refresh(true)
        end}
    end
    local th=select_tabs(view,bb,x,y,w,items)
    x,y,w,h=x+K.pad(),y+th,w-K.pad()*2,h-th
    if tab=="app" then return app_tab(view,bb,x,y,w,h) end
    return hub(view,bb,x,y,w,h,tab)
end

local function thumb(app,bb,x,y,w,h,kind,entry,base,cache)
    local image=cache.images[entry.id]
    if image==nil then
        -- Draw a real two-turn sample at reading size, then reduce it. The
        -- four bitmaps on the visible page are the only gallery images kept.
        local full,small
        local ok=pcall(function()
            local sw=math.min(720,w*2)
            local sh=math.min(480,math.max(u(200),math.floor(h*sw/w)))
            full=require("ffi/blitbuffer").new(sw,sh,bb:getType())
            if render(app,full,0,0,sw,sh,kind,entry.theme or base.theme,entry.renderer) then
                -- Preserve the sample's proportions; crop vertically instead
                -- of stretching text when a card is particularly short.
                local fit_h=math.max(h,math.ceil(sh*w/sw))
                small=full:scale(w,fit_h)
            end
        end)
        if full then full:free() end
        if not ok and small then small:free();small=nil end
        image=small or false
        cache.images[entry.id]=image
    end
    if image then bb:blitFrom(image,x,y,0,0,w,h)
    else P.center_text_box(bb,_("Preview unavailable"),x,y,w,h,"support",{color=T.muted}) end
end
function A.gallery(view,bb,x,y,w,h)
    local app=view.app
    local s=app.state
    local kind=s.appearance_tab=="book" and "book" or "chat"
    local list=Catalog.list(app,kind)
    local current,base=active(app,kind,list)
    local filters={{"all",_("All")},{"user",_("My themes")}}
    if s.settings.debug_mode and s.settings.experimental_lua_themes then
        filters[#filters+1]={"extension",_("Extensions")}
    elseif s.appearance_filter=="extension" then s.appearance_filter="all" end
    local filter=s.appearance_filter or "all"
    local tabs={}
    for _,f in ipairs(filters) do
        tabs[#tabs+1]={label=f[2],active=filter==f[1],id="appearance_filter:"..f[1],on_tap=function()
            s.appearance_filter=f[1];s.appearance_page=1;app:refresh(true)
        end}
    end
    local th=select_tabs(view,bb,x,y,w,tabs)
    x,y,w,h=x+K.pad(),y+th,w-2*K.pad(),h-th
    local gap=u(8)
    local filtered={}
    for _,e in ipairs(list) do
        if filter=="all" or filter==e.source or (filter=="user" and e.source=="pack") then
            filtered[#filtered+1]=e
        end
    end
    local bh,ph=T.btn_h(),K.pager_h()
    local sub=T.line_h("support")+u(3)
    local nameh=T.line_h("control_bold")+u(6)
    local gridh=h-bh-ph-gap*4
    local cols=w>=u(340) and 2 or 1
    local rows=gridh>=2*(sub+nameh+u(52))+gap and 2 or 1
    local count=rows*cols
    local pages=math.max(1,math.ceil(#filtered/count))
    local page=math.max(1,math.min(s.appearance_page or 1,pages))
    s.appearance_page=page
    local cw=math.floor((w-(cols-1)*gap)/cols)
    local ch=math.floor((gridh-(rows-1)*gap)/rows)
    local ih=ch-sub-nameh-u(6)
    local lookmod=kind=="chat" and require("ktui/chat_theme") or require("kt/modes/book/theme")
    local sig={kind,filter,page,count,cw,ch,bb:getType(),T.state_version,I18n.get_lang() or "",
        require("kt/platform/ext_api").theme_epoch,lookmod.sig(base.theme),base.theme.custom_css or ""}
    for i=(page-1)*count+1,math.min(page*count,#filtered) do
        local e=filtered[i];local look=e.renderer and e.renderer.look or e.theme
        sig[#sig+1]=e.id;sig[#sig+1]=tostring(e.renderer)
        if look then sig[#sig+1]=lookmod.sig(look);sig[#sig+1]=look.custom_css or "" end
    end
    local key=table.concat(sig,"\0")
    if not app._appearance_gallery_icons or app._appearance_gallery_icons.key~=key then
        release_gallery(app);app._appearance_gallery_icons={key=key,images={}}
    end
    for ix=1,count do
        local e=filtered[(page-1)*count+ix]
        if not e then break end
        local cx=x+((ix-1)%cols)*(cw+gap)
        local cy=y+gap+math.floor((ix-1)/cols)*(ch+gap)
        local selected=e.id==current.id
        local inset=u(4)
        if ih>=24 then thumb(app,bb,cx+inset,cy+inset,cw-inset*2,ih,kind,e,base,app._appearance_gallery_icons) end
        P.stroke(bb,cx,cy,cw,ch,selected and math.max(2,u(2)) or math.max(1,u(1)),selected and T.ink or T.hairline)
        info(bb,cx+inset,cy+ch-sub-nameh,cw-inset*2,nameh,e.name,"control_bold")
        info(bb,cx+inset,cy+ch-sub,cw-inset*2,sub,selected and _("Current theme") or Catalog.source(e))
        P.hit(view,cx,cy,cw,ch,function()
            A.open_details(app,kind,e.id,s.appearance_gallery_scope)
        end,"appearance_look:"..e.id)
    end
    if #filtered==0 then P.center_text_box(bb,_("No themes here yet."),x,y,w,gridh,"support") end
    local pager_y=y+h-bh-ph-gap*2
    K.pager(view,bb,{x=x,y=pager_y,w=w,page=page,pages=pages,label=("%d / %d"):format(page,pages),
        bounds={x=x,y=y,w=w,h=pager_y-y},
        context=table.concat({kind,filter,s.appearance_gallery_scope or ""},"\0"),
        on_page=function(n)s.appearance_page=n;app:refresh(true)end})
    pair(view,bb,x,y+h-bh-gap,w,bh,{_("Import theme"),"import",function()
        if kind=="book" then app:import_book_theme() else menu(app,kind) end
    end},
        {_("New theme"),"new",function()app:appearance_new(kind,app:appearance_has_chat() and "chat" or "global")end,true})
    return 0
end

local function theme_actions(app,kind,e)
    local actions={}
    if e.source=="user" then
        actions[#actions+1]={label=_("Edit a copy"),icon="copy",on_tap=function()
            app:appearance_edit_candidate(kind,e,"global",true)
        end}
        actions[#actions+1]={label=_("Rename"),icon="edit",on_tap=function()
            require("ktui/modals").input(_("Theme name"),e.name,_("Theme name"),_("Save"),function(name)
                if kind=="book" then app:rename_book_theme(e.id,name) else app:rename_bubble_theme(e.id,name) end
            end)
        end}
        actions[#actions+1]={label=_("Delete"),icon="trash",danger=true,on_tap=function()
            require("ktui/sheets").confirm(app,{title=_("Delete theme"),text=_("Delete this theme permanently?"),
                ok_label=_("Delete"),danger=true,on_ok=function()
                    if kind=="book" then app:delete_book_theme(e.id) else app:delete_bubble_theme(e.id) end
                    A.open_gallery(app,kind)
                end})
        end}
    end
    if e.source=="user" or e.source=="builtin" then
        actions[#actions+1]={label=_("Export theme"),icon="upload",on_tap=function()
            if kind=="book" then app:export_book_theme(e.id) else app:export_bubble_theme(e.id) end
        end}
    end
    require("ktui/sheets").show(app,{title=e.name,actions=actions})
end

local function apply_candidate(app,kind,e,scope,ext)
    local function done()
        if app:appearance_apply(kind,e.id,scope) then open_hub(app,kind) end
    end
    if e.renderer then
        change_renderer(app,kind,e.extension_id);open_hub(app,kind)
    elseif ext then
        -- The overlay is global even if the new base is chat-specific.
        -- Never remove another chat's extension look without asking first.
        confirm_off(app,kind,done)
    else done() end
end

function A.details(view,bb,x,y,w,h)
    local app,s=view.app,view.app.state
    local kind=s.appearance_tab=="book" and "book" or "chat"
    local list=Catalog.list(app,kind)
    local e=Catalog.find(list,s.appearance_candidate)
    if not e then
        P.center_text_box(bb,_("Theme is no longer available."),x,y,w,h,"support")
        return 0
    end
    local has_chat=app:appearance_has_chat()
    local scope=(has_chat and not e.renderer and s.appearance_target=="chat") and "chat" or "global"
    local base,native_scope,ext=Catalog.resolve(app,kind,list,"chat")
    local gap,bh=u(8),T.btn_h()
    x,w=x+K.pad(),w-K.pad()*2
    local cy=y+gap
    local small,heading=T.line_h("support")+u(5),T.line_h("heading")+u(5)
    local menu_w=0
    if e.source=="user" or e.source=="builtin" then
        local label=_("More options")
        menu_w=math.min(math.floor(w/2),K.button_w(label))
        heading=math.max(heading,bh)
        btn(view,bb,x+w-menu_w,cy,menu_w,heading,label,"theme_options",function()theme_actions(app,kind,e)end)
    end
    info(bb,x,cy,w-menu_w-gap,heading,e.name,"heading")
    cy=cy+heading
    info(bb,x,cy,w,small,Catalog.source(e));cy=cy+small+gap
    local controls=bh+gap+(has_chat and not e.renderer and (small+bh+gap) or 0)+small+gap
    local edit=not e.renderer
    if edit then controls=controls+bh+gap end
    local ph=math.min(u(330),h-(cy-y)-controls-gap*2)
    -- Leave enough room for both speakers at large interface fonts. Once
    -- the scope choices explain themselves, give their two helper lines
    -- back to the sample rather than clipping it to a single line.
    local compact_scope=has_chat and not e.renderer and ph<small+u(100)
    if compact_scope then ph=math.min(u(330),ph+small*2+gap) end
    if ph>=u(72) then A.preview(app,bb,x,cy,w,ph,kind,e.theme or base.theme,e.renderer);cy=cy+ph+gap end
    if has_chat and not e.renderer then
        if not compact_scope then info(bb,x,cy,w,small,_("Where to use this theme"),"control_bold");cy=cy+small end
        local cw=math.floor((w-gap)/2)-K.pad()
        local chat,default=_("Only this chat"),_("Set as default")
        if W.fit_text(chat,cw,"control")~=chat then chat=_("This chat") end
        if W.fit_text(default,cw,"control")~=default then default=_("Default") end
        pair(view,bb,x,cy,w,bh,{chat,"scope_chat",function()s.appearance_target="chat";app:refresh(true)end,scope=="chat"},
            {default,"scope_global",function()s.appearance_target="global";app:refresh(true)end,scope=="global"})
        cy=cy+bh+gap
    end
    if not compact_scope then
        info(bb,x,cy,w,small,e.renderer and _("Extension themes apply to all chats in this mode.")
            or (scope=="global" and _("Chats with their own theme will keep it.") or _("Other chats will not change.")))
        cy=cy+small+gap
    end
    if edit then
        btn(view,bb,x,cy,w,bh,scope=="global" and e.source=="user" and _("Edit theme") or _("Edit a copy"),"edit_candidate",function()
            app:appearance_edit_candidate(kind,e,scope,scope=="chat" or e.source~="user")
        end);cy=cy+bh+gap
    end
    btn(view,bb,x,math.max(cy,y+h-bh-gap),w,bh,_("Use this theme"),"apply",function()
        apply_candidate(app,kind,e,scope,ext)
    end,true)
    return 0
end
function A.clear(app)
    release_gallery(app)
    for _,path in ipairs({"ktui/chat_preview","ktui/book_preview"}) do
        local module=package.loaded[path]
        if type(module)=="table" and module.clear then module.clear(app) end
    end
end
return A
