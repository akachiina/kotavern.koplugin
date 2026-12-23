-- Native List Chat owns conversation presentation, storage and transport.
-- The extension owns writing projects, proposals and the review workflow.
return function(api)
    local ui,t,S,L=api.ui,api.t,api.sessions,api.library
    if not (S and L and api.menus and api.json) then
        error("Character Studio requires extension sessions, library editing, JSON and contextual menus")
    end
    local M=assert(api.load("project"))
    local function get(id)
        local p=S.get_data(id,"project")
        return type(p)=="table" and p.version==1 and p or nil
    end
    local reasons={
        conflict="The Library item changed. Your draft was kept.",not_found="The item no longer exists in the Library.",
        project_not_found="Project unavailable",unknown_session="Project unavailable",
        storage_error="Could not write the project data.",write_failed="Could not write the project data.",
        already_exists="That name is already in use.",unknown_connection="The selected connection is no longer available.",
        generating="Finish or stop the current reply first.",
    }
    local function fail(reason)
        if reasons[reason] then ui.toast(t(reasons[reason]))
        elseif type(reason)=="string" and reason:find(" ") and #reason<120 then ui.toast(t(reason))
        else ui.toast(t("Could not complete this action")) end
    end
    local function put(id,p)
        local ok,err=S.set_data(id,"project",p)
        if not ok then fail(err) end
        return ok
    end
    local templates=assert(api.load("templates"))(api)
    local agent=assert(api.load("agent"))(api,M,get,put,templates)
    local function op(ok,e) if not ok then fail(e) end return ok end
    local function mutate(id,fn)
        local p=get(id)
        if not p then fail("project_not_found");return false end
        if fn(p)==false then return false end
        if put(id,p) then ui.repaint();return true end
        return false
    end
    local function settings()
        return {
            format=api.store.get("format","prose"), method=api.store.get("method","auto"),
            language=api.store.get("language",""), instructions=api.store.get("instructions",""),
            connection=api.store.get("connection",""), test_connection=api.store.get("test_connection",""),
        }
    end
    local function input(label,value,callback,limit,multiline,hint)
        ui.input(t(label),value or "",t(hint or label),t("Save"),function(v)
            if #v>(limit or 8192) or v:find("%z") then fail("Text is too long");return end
            callback(v)
        end,multiline==true)
    end
    local function pick(label,items,value,on_pick)
        local actions={}
        for _,it in ipairs(items) do
            local v=it
            actions[#actions+1]={label=v.label,checked=v.value==value,on_tap=function() on_pick(v.value) end}
        end
        ui.sheet{title=t(label),actions=actions}
    end
    local function row(title,tap,sub,value)
        return ui.row{title=t(title),subtitle=sub,value=value,on_tap=tap}
    end
    local function go(screen,params) return op(api.screens.open(screen,params)) end
    local function page_of(items,n,add,out)
        local pages=math.max(1,math.ceil(#items/5))
        n=math.max(1,math.min(n or 1,pages))
        for i=(n-1)*5+1,math.min(n*5,#items) do out[#out+1]=add(items[i],i) end
        return n,pages
    end
    local positions={}
    local function paginate(out,key,n,pages)
        if pages<2 then return end
        local items={}
        if n>1 then items[#items+1]={label=t("Previous"),value=n-1} end
        items[#items+1]={label=n.." / "..pages,value=n}
        if n<pages then items[#items+1]={label=t("Next"),value=n+1} end
        out[#out+1]=ui.choices{items=items,get=n,set=function(v) positions[key]=v;ui.repaint() end}
    end
    local function begin(title,workflow,src)
        local opts=settings();opts.workflow=workflow
        local function create(connection)
            opts.connection=connection or ""
            local p=M.new(title,opts,src)
            local s,err=S.create{profile="author",title=title,connection_id=connection,
                initial_message=t(workflow=="quick" and "Tell me your idea and we’ll sketch a first version." or
                    "Who would you like to write, and what makes them interesting to you?")}
            if not s then fail(err);return end
            if not put(s.id,p) then S.delete(s.id);return end
            op(S.open(s.id))
        end
        local connections=api.connections.list()
        for _,c in ipairs(connections) do if c.id==opts.connection then create(c.id);return end end
        if #connections==1 then create(connections[1].id);return end
        if #connections==0 then
            ui.confirm{title=t("No connection configured"),text=t("Create an offline draft? Add a connection in Settings before chatting."),
                ok_label=t("Create"),on_ok=function() create(nil) end}
            return
        end
        local items={}
        for _,c in ipairs(connections) do items[#items+1]={value=c.id,label=c.name or c.model_id or c.id} end
        local active=api.connections.current()
        pick("Writing connection",items,active and active.id,create)
    end
    local function start(src)
        local function with_title(title)
            if not title:find("%S") then return end
            pick("How would you like to start?",{{label=t("Quick sketch"),value="quick"},{label=t("Guided conversation"),value="guided"}},nil,
                function(v) begin(title,v,src) end)
        end
        input("Project name",src and src.name or "",with_title,120,false,"Name this writing project")
    end
    api.screens.register{id="studio",title="Character Studio",translate_title=true,where={"library"},build=function()
        local projects=S.list("author") or {}
        local out={ui.text(t("A writing partner for your Character Cards")),
            row("Create a character",function() start() end),
            row("Revise a character",function() positions.cards=1;go("pick_card") end)}
        if #projects>0 then
            out[#out+1]=ui.text(t("Continue a project"))
            local n,pages=page_of(projects,positions.projects,function(s)
                return ui.row{title=s.title,on_tap=function() op(S.open(s.id)) end}
            end,out)
            paginate(out,"projects",n,pages)
        end
        return ui.page(out)
    end}
    api.screens.register{id="pick_card",title="Choose a character",translate_title=true,where={},build=function()
        local cards=L.list("characters") or {}
        local out={}
        if #cards==0 then out[1]=ui.text(t("No Character Cards in the Library yet.")) end
        local n,pages=page_of(cards,positions.cards,function(c)
            return ui.row{title=c.name,on_tap=function()
                local src,e=L.read("characters",c.id);if src then start(src) else fail(e) end
            end}
        end,out)
        paginate(out,"cards",n,pages);return ui.page(out)
    end}
    api.actions.add{id="revise_card",where="character",label="Edit with Character Studio",translate_label=true,
        icon="edit",run=function(ctx) local src,e=L.read("characters",ctx.card_id);if src then start(src) else fail(e) end end}
    local function project_open()
        local s=agent.current()
        if s then go("project",{id=s.id}) end
    end
    local project_action=api.actions.add{id="project",where="menu_item",label="Project",translate_label=true,
        icon="edit",run=project_open}
    api.menus.register{id="project",where="chat_menu",scope="owned",profile="author",build=function(_,menu)
        table.insert(menu.sections,1,{id="character_studio.work",label=t("Character Studio"),items={{id=project_action}}})
        return menu
    end}
    local function open_project_child(id,key)
        positions[id..key]=1;go(key,{id=id})
    end
    local function project_screen(key,title,build)
        api.screens.register{id=key,title=title,translate_title=true,chrome="immersive",where={},build=function(ctx)
            local id=(ctx.params or {}).id
            local p=id and get(id)
            if not p then return ui.page{ui.text(t("Project unavailable"))} end
            return ui.page(build(id,p,ctx.params or {}))
        end}
    end
    project_screen("project","Project",function(id,p)
        local function note(field,title)
            input(title,p[field],function(v) mutate(id,function(fresh) fresh[field]=v end) end,4000,true)
        end
        return {ui.text(p.title.."\n"..t("Changes stay in your draft until you save to the Library.")),
            row("Concept",function() note("brief","Concept") end,nil,p.brief=="" and t("Not set") or nil),
            row("Character Card",function() open_project_child(id,"card") end),
            row("Lorebook",function() open_project_child(id,"lore") end),
            row("Review proposals",function() open_project_child(id,"review") end,nil,tostring(#p.pending)),
            row("Check and save",function() open_project_child(id,"publish") end),
            row("Private notes",function() note("notes","Private notes") end,t("Never sent to the model")),
            row("Project settings",function() go("preferences",{id=id}) end)}
    end)
    -- Greetings may contain blank lines themselves. Edit each item as an
    -- independent multiline value; never split a card's prose on whitespace.
    local greetings
    local function edit_greetings(id,values,done)
        greetings={project=id,items=M.clone(values or {}),done=done}
        open_project_child(id,"greetings")
    end
    project_screen("greetings","Edit greetings",function(id)
        local g=greetings
        if not g or g.project~=id then return {ui.text(t("Project unavailable"))} end
        local out={}
        local function edit(i)
            input("Greeting",g.items[i],function(v)
                if not v:find("%S") then return end
                g.items[i]=v;ui.repaint()
            end,8192,true)
        end
        local n,pages=page_of(g.items,positions[id.."greetings"],function(v,i)
            return ui.row{title=t("Greeting").." "..i,subtitle=v:match("[^\n]+"),on_tap=function()
                ui.sheet{title=t("Greeting").." "..i,actions={
                    {label=t("Edit"),on_tap=function() edit(i) end},
                    {label=t("Remove greeting"),on_tap=function()
                        ui.confirm{title=t("Remove greeting"),text=t("Remove this greeting?"),on_ok=function()
                            table.remove(g.items,i);ui.repaint()
                        end}
                    end},
                }}
            end}
        end,out)
        paginate(out,id.."greetings",n,pages)
        if #g.items<32 then out[#out+1]=ui.button(t("Add greeting"),function() edit(#g.items+1) end) end
        out[#out+1]=ui.primary(t("Keep changes"),function()
            ui.back()
            g.done(g.items)
        end)
        return out
    end)
    local function edit_field(id,p,k)
        local base=M.clone(p.card[k])
        local function save(x)
            if x==nil then fail("Invalid field value");return end
            mutate(id,function(fresh)
                if not M.same(base,fresh.card[k]) then fail("The draft has changed");return false end
                return M.edit(fresh,k,x)
            end)
        end
        if k=="alternate_greetings" then edit_greetings(id,base,save);return end
        input(M.labels[k],k=="tags" and table.concat(base or {},"\n") or M.display(base),function(v)
            save(M.from_editor(k,v))
        end,16384,true,k=="tags" and "One tag per line" or M.labels[k])
    end
    project_screen("card","Character Card",function(id,p)
        local out={}
        local n,pages=page_of(M.fields,positions[id.."card"],function(f)
            local v=M.display(p.card[f[1]])
            return row(f[2],function() edit_field(id,p,f[1]) end,nil,v=="" and t("Not set") or t("Edit"))
        end,out)
        paginate(out,id.."card",n,pages)
        return out
    end)
    local function lore_title(e) return tostring(e.comment or e.title or "") end
    local function lore_view(e)
        return lore_title(e).."\n"..table.concat(e.key or e.keys or {},", ").."\n\n"..(e.content or "")
    end
    local function add_lore(id,p,e)
        local base=e and M.clone(e)
        input("Entry name",e and lore_title(e),function(name)
            input("Trigger words",e and table.concat(e.key or {},"\n"),function(words)
                local keys={}
                for k in words:gmatch("[^\r\n]+") do keys[#keys+1]=k end
                input("Entry text",e and e.content,function(body)
                    mutate(id,function(fresh)
                        if base and not M.same(base,fresh.lore[tostring(base.uid)]) then fail("The draft has changed");return false end
                        local d=M.proposal(fresh,{kind="lore",uid=e and e.uid,title=name,keys=keys,content=body})
                        if not d or not M.apply(fresh,d) then fail("Invalid field value");return false end
                    end)
                end,8192,true)
            end,1024,true,"One trigger per line")
        end,160)
    end
    project_screen("lore","Lorebook",function(id,p)
        local entries={}
        for _,e in pairs(p.lore) do entries[#entries+1]=e end
        table.sort(entries,function(a,b) return a.uid<b.uid end)
        local out={ui.text(t("Build a separate Lorebook. Shared books are never changed automatically."))}
        out[#out+1]=row("Reference material",function() go("ref_world",{id=id}) end,
            p.reference and p.reference.label or t("No reference selected"))
        if p.reference then out[#out+1]=ui.button(t("Remove reference"),function()
            mutate(id,function(fresh) fresh.reference=nil end)
        end) end
        local n,pages=page_of(entries,positions[id.."lore"],function(e)
            return ui.row{title=lore_title(e),subtitle=table.concat(e.key or {},", "),on_tap=function() add_lore(id,p,e) end}
        end,out)
        paginate(out,id.."lore",n,pages)
        out[#out+1]=ui.primary(t("Add entry"),function() add_lore(id,p) end)
        return out
    end)
    -- Keep a single, explicitly shared excerpt; never send an entire Library
    -- or a live link that can change content behind the writer's back.
    local picked
    project_screen("ref_world","Choose a Lorebook",function(id)
        local books=L.list("lorebooks") or {};local out={}
        if #books==0 then out[1]=ui.text(t("No Lorebooks in the Library yet.")) end
        local n,pages=page_of(books,positions[id.."refs"],function(b)
            return ui.row{title=b.name,on_tap=function()
                local book,e=L.read("lorebooks",b.id)
                if not book then fail(e);return end
                local entries={}
                for uid,entry in pairs(book.data.entries or {}) do
                    if type(entry)=="table" and type(entry.content)=="string" and entry.content~="" and not entry.disable then
                        entries[#entries+1]={label=type(entry.comment)=="string" and entry.comment or tostring(uid),uid=uid}
                    end
                end
                table.sort(entries,function(a,c) return a.label<c.label end)
                picked={project=id,book=b.id,name=b.name,entries=entries}
                positions[id.."excerpts"]=1;go("ref_entry",{id=id,book=b.id})
            end}
        end,out)
        paginate(out,id.."refs",n,pages);return out
    end)
    project_screen("ref_entry","Choose an entry",function(id,_,params)
        local items=picked and picked.project==id and picked.book==params.book and picked.entries or {}
        local out={ui.text(t("Only the excerpt you confirm is sent to the writing partner."))}
        if #items==0 then out[#out+1]=ui.text(t("This Lorebook has no entries.")) end
        local n,pages=page_of(items,positions[id.."excerpts"],function(e)
            return ui.row{title=e.label,on_tap=function()
                local book,err=L.read("lorebooks",params.book)
                local entry=book and book.data.entries[e.uid]
                if not entry or entry.disable or type(entry.content)~="string" then fail(err or "not_found");return end
                local label=book.name.." · "..e.label
                input("Share an excerpt",entry.content,function(v)
                    if not v:find("%S") then return end
                    if mutate(id,function(fresh) fresh.reference={label=label,text=v} end) then ui.back();ui.back() end
                end,4000,true,"Only the excerpt you confirm is sent to the writing partner.")
            end}
        end,out)
        paginate(out,id.."excerpts",n,pages);return out
    end)
    project_screen("review","Review proposals",function(id,p)
        local out={}
        if #p.pending==0 then out[1]=ui.text(t("No proposals yet. Ask the writing partner to suggest an edit.")) end
        local n,pages=page_of(p.pending,positions[id.."review"],function(d)
            local label=d.kind=="lore" and lore_title(d.value) or t(M.labels[d.field])
            return ui.row{title=label,subtitle=t(d.kind=="lore" and "Lorebook" or "Character Card"),
                on_tap=function() go("proposal",{id=id,proposal=d.id}) end}
        end,out)
        paginate(out,id.."review",n,pages)
        if #p.history>0 then out[#out+1]=ui.button(t("Undo last draft edit"),function()
            mutate(id,function(fresh) return M.undo(fresh) end)
        end) end
        return out
    end)
    project_screen("proposal","Compare proposal",function(id,p,params)
        local d=M.find(p,params.proposal)
        if not d then return {ui.text(t("Proposal no longer pending"))} end
        local live
        if d.kind=="lore" then live=d.value.uid and p.lore[tostring(d.value.uid)]
        else live=p.card[d.field] end
        local old=d.kind=="lore" and (live and lore_view(live) or "") or M.display(live)
        local reason
        if not M.same(live,d.base) then reason="The draft has changed"
        elseif not agent.source_ok(id,d) then reason="The source reply changed" end
        local new=d.kind=="lore" and lore_view(d.value) or M.display(d.value)
        local function resolve(accept,edited)
            local okay=mutate(id,function(fresh)
                local item,i=M.find(fresh,params.proposal)
                if not item then return false end
                if accept then
                    if not agent.source_ok(id,item) then fail("The source reply changed");return false end
                    if edited~=nil then item.value=edited end
                    if not M.apply(fresh,item) then fail("The draft has changed");return false end
                end
                table.remove(fresh.pending,i)
            end)
            if okay then ui.back() end
        end
        local out={ui.text(d.kind=="card" and t(M.labels[d.field]) or lore_title(d.value)),ui.text(t("Current draft").."\n"..(old~="" and old or t("Not set"))),
            ui.text(t("Proposed edit").."\n"..new),ui.button(t("Reject"),function() resolve(false) end)}
        if reason then out[#out+1]=ui.text(t(reason));return out end
        if d.kind=="card" then
            out[#out+1]=ui.button(t("Edit before accepting"),function()
                if d.field=="alternate_greetings" then
                    edit_greetings(id,d.value,function(items) resolve(true,items) end)
                    return
                end
                input(M.labels[d.field],new,function(v)
                    local checked=M.from_editor(d.field,v)
                    if checked==nil then fail("Invalid field value");return end
                    resolve(true,checked)
                end,16384,true)
            end)
        end
        out[#out+1]=ui.primary(t("Apply to draft"),function() resolve(true) end)
        return out
    end)
    local function publish(id,lore,as_copy,book_name)
        local p=get(id);if not p then return end
        local target=lore and p.lore_target or (not lore and p.target or nil)
        local kind=lore and "lorebooks" or "characters"
        local data
        if lore then
            if not next(p.lore) then fail("Add at least one entry");return end
            if not target and not book_name then
                input("Lorebook name",p.title,function(v)
                    if v:find("%S") then publish(id,true,false,v) end
                end,120)
                return
            end
            data={entries=M.clone(p.lore)}
            if not target then data.name=book_name end
        elseif not (p.card.name or ""):find("%S") then fail("Give your character a name");return
        elseif target and not as_copy then
            data={};for k in pairs(p.changed) do data[k]=M.clone(p.card[k]) end
            if not next(data) then ui.toast(t("No changes to save"));return end
        else data=M.clone(p.card) end
        local result,err
        if as_copy then result,err=L.create(kind,M.clone(p.card))
        elseif target then result,err=L.update(kind,target.id,data,target.revision)
        else result,err=L.create(kind,data) end
        if not result then fail(err);return end
        local ref={id=result.id,revision=result.revision}
        if lore then p.lore_target=ref;p.lore_dirty=false else p.target=ref;p.changed={} end
        -- Undo is local to a draft revision. Never pretend to undo a library save.
        p.history={}
        if put(id,p) then ui.toast(t("Saved to the Library"));ui.repaint()
        else ui.toast(t("Saved to the Library, but the project could not be updated.")) end
    end
    local function play(id)
        local p=get(id);if not p then return end
        local function create()
            if api.chat.status().generating then fail("generating");return end
            local p=get(id)
            if not p or not agent.current(id) then fail("Project unavailable");return end
            local conn=p.opts.test_connection~="" and p.opts.test_connection or nil
            local active=S.current()
            if not conn then conn=active and active.connection_id or p.opts.connection~="" and p.opts.connection or nil end
            local s,e=S.create{profile="playtest",title=t("Playtest")..": "..(p.card.name or p.title),
                connection_id=conn,initial_message=p.card.first_mes}
            if not s then fail(e);return end
            if not op(S.set_data(s.id,"sample",{card=M.clone(p.card),project=id,role=templates.render("playtest",p)})) then S.delete(s.id);return end
            local old=p.playtest_id
            p.playtest_id=s.id
            if not put(id,p) then S.delete(s.id);return end
            local opened,why=S.open(s.id)
            if not opened then
                p.playtest_id=old;put(id,p);S.delete(s.id);fail(why);return
            end
            if old then op(S.delete(old)) end
        end
        if p.playtest_id and S.get_data(p.playtest_id,"sample") then
            ui.sheet{title=t("Playtest"),actions={
                {label=t("Resume playtest"),on_tap=function() op(S.open(p.playtest_id)) end},
                {label=t("Start a fresh playtest"),on_tap=function()
                    ui.confirm{title=t("Start a fresh playtest"),text=t("Replace the previous test conversation?"),on_ok=create} end},
            }}
        else create() end
    end
    project_screen("publish","Check and save",function(id,p)
        local out={}
        for _,item in ipairs({{"name","Name"},{"description","Description"},{"first_mes","First message"}}) do
            local v=p.card[item[1]]
            out[#out+1]=row(item[2],function() edit_field(id,p,item[1]) end,nil,v and v~="" and t("Ready") or t("Not set"))
        end
        local length,unfinished=0,nil
        for _,f in ipairs(M.fields) do
            local content=M.display(p.card[f[1]])
            local _,letters=content:gsub("[^\128-\191]","")
            length=length+letters
            if not unfinished and (content:find("TODO",1,true) or content:find("[insert",1,true) or content:find("<placeholder>",1,true)) then unfinished=f[2] end
        end
        out[#out+1]=ui.text(t("Estimated text tokens")..": ~"..math.ceil(length/4).." · "..
            (unfinished and t("Unresolved placeholder")..": "..t(unfinished) or t("No common placeholders found")))
        out[#out+1]=row("Ask for a critique",function()
            local sess=agent.current(id)
            if not sess then fail("Project unavailable");return end
            if api.chat.status().generating then fail("generating");return end
            if op(S.open(id)) then op(api.chat.send(templates.render("critique",p))) end
        end)
        out[#out+1]=row("Test this character",function() play(id) end,t("Start a separate chat using the draft, without the authoring conversation."))
        if p.lore_dirty then out[#out+1]=row("Save Lorebook",function()
            ui.confirm{title=t("Save Lorebook"),text=t("Save these entries as a separate Lorebook?"),on_ok=function() publish(id,true) end}
        end) end
        if p.target then out[#out+1]=row("Save a copy",function()
            ui.confirm{title=t("Save a copy"),text=t("Create a new JSON card with the draft fields? The original portrait and other metadata stay with the source card."),on_ok=function() publish(id,false,true) end}
        end) end
        out[#out+1]=ui.primary(t("Save Character Card"),function()
            ui.confirm{title=t("Save Character Card"),text=t(p.target and "Apply the reviewed draft to the existing card?" or
                "Create this character in your Library?"),on_ok=function() publish(id,false) end}
        end)
        return out
    end)
    assert(api.load("prompt_settings"))(api,templates,{get=get,mutate=mutate,row=row,go=go,op=op,
        page=page_of,paginate=paginate,positions=positions,instructions=agent.instructions})
    assert(api.load("settings"))(api,{get=get,mutate=mutate,settings=settings,input=input,pick=pick,row=row,op=op,go=go})
end
