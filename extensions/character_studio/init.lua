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
    local function recent(id)
        local prior=api.store.get("recent_projects",{})
        if type(prior)~="table" then prior={} end
        if prior[1]==id then return end
        local ids={id}
        for _,v in ipairs(prior) do if v~=id and #ids<10 then ids[#ids+1]=v end end
        api.store.set("recent_projects",ids)
    end
    local agent
    local function put(id,p)
        p.updated_at=os.time()
        local ok,err=S.set_data(id,"project",p)
        if ok then
            recent(id)
            if agent then agent.track(id,p) end
        else fail(err) end
        return ok
    end
    local templates=assert(api.load("templates"))(api)
    agent=assert(api.load("agent"))(api,M,get,put,templates)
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
            preset=api.store.get("preset","balanced"),
            language=api.store.get("language",""), instructions=api.store.get("instructions",""),
            connection=api.store.get("connection",""), test_connection=api.store.get("test_connection",""),
        }
    end
    local function input(label,value,callback,limit,multiline,hint,ok_label)
        local max=limit or 8192
        local function open(str)
            ui.input(t(label),str,t(hint or label),t(ok_label or "Save"),function(v)
                if #v>max or v:find("%z") then
                    ui.toast(t("Text is too long").." · "..#v.." / "..max.." "..t("UTF-8 bytes"))
                    open(v);return
                end
                callback(v)
            end,multiline==true)
        end
        open(value or "")
    end
    local function pick(label,items,value,on_pick)
        local actions={}
        for _,it in ipairs(items) do
            local v=it
            actions[#actions+1]={label=v.label,sublabel=v.sublabel,checked=v.value==value,on_tap=function() on_pick(v.value) end}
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
    local function paginate(out,key,n,pages,on_turn)
        -- The collection may have shrunk since the last visit. Retain the
        -- clamped page, including the single-page/empty case.
        positions[key]=n
        if pages<2 then return end
        local items={}
        if n>1 then items[#items+1]={label=t("Previous"),value=n-1} end
        out[#out+1]=ui.text(n.." / "..pages)
        if n<pages then items[#items+1]={label=t("Next"),value=n+1} end
        out[#out+1]=ui.choices{items=items,set=function(v)
            if type(v)~="number" or v<1 or v>pages then return end
            positions[key]=v
            if on_turn then on_turn() else ui.repaint() end
        end}
    end
    local function begin(name,workflow,src,kind)
        local opts=settings();opts.workflow=workflow
        local title=name~="" and name or t(kind=="persona" and "Untitled Persona project" or "Untitled character project")
        local function create(connection)
            opts.connection=connection or ""
            local p=M.new(title,opts,src,kind)
            -- A useful session title doesn't have to become the published name.
            if name=="" and not src then p.card.name=nil;p.provisional_title=true end
            local s,err=S.create{profile="author",title=title,connection_id=connection,
                initial_message=t(kind=="persona" and "Who would you like to play in your chats?" or workflow=="quick" and "Tell me your idea and we’ll sketch a first version." or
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
    local function start(src,kind)
        local function with_title(title)
            local name=title:match("^%s*(.-)%s*$")
            if name=="" and src then name=src.name or "" end
            pick("How would you like to start?",{
                {label=t("Quick sketch"),value="quick",sublabel=t("Start with a rough draft, then revise it.")},
                {label=t("Guided conversation"),value="guided",sublabel=t("Explore the idea together before drafting.")},
            },nil,function(v) begin(name,v,src,kind) end)
        end
        input(src and "Project name" or "Initial name (optional)",src and src.name or "",with_title,200,false,
            src and "Leave blank to use the original name." or "You can name it later.","Continue")
    end
    local function short(value,max)
        local text=M.display(value):gsub("%s+"," ")
        if #text<=max then return text end
        local n=max+1
        while n>1 and text:byte(n)>=128 and text:byte(n)<192 do n=n-1 end
        return text:sub(1,n-1).."…"
    end
    local function count(values)
        local n=0;for _ in pairs(values) do n=n+1 end;return n
    end
    local function projects()
        local all=S.list("author") or {};local lookup,sorted={},{}
        for _,s in ipairs(all) do lookup[s.id]=s end
        local recent_ids=api.store.get("recent_projects",{})
        if type(recent_ids)=="table" then
            for _,id in ipairs(recent_ids) do
                if lookup[id] then sorted[#sorted+1]=lookup[id];lookup[id]=nil end
            end
        end
        for _,s in ipairs(all) do if lookup[s.id] then sorted[#sorted+1]=s end end
        return sorted
    end
    local function project_status(p)
        if not p or not p.published then return t("Draft") end
        return t(next(p.changed) and "Draft changes not saved to the Library" or "Saved to the Library")
    end
    local function project_title(p)
        if p.provisional_title and M.display(p.card.name)~="" then return p.card.name end
        return p.title
    end
    local function project_row(s,p)
        p=p or get(s.id)
        local status=project_status(p)
        if p and M.kind(p)=="persona" then status=t("Persona").." · "..status end
        if p and type(p.updated_at)=="number" then status=status.." · "..os.date("%Y-%m-%d",p.updated_at) end
        return ui.row{title=p and project_title(p) or s.title,subtitle=status,
            value=p and #p.pending>0 and (t("Pending proposals")..": "..#p.pending) or nil,on_tap=function()
                if op(S.open(s.id)) then recent(s.id) end
            end}
    end
    api.screens.register{id="studio",title="Character Studio",translate_title=true,where={"library"},build=function()
        local ids=api.store.get("recent_projects",{})
        local out={ui.text(t(api.has and api.has("library.personas") and "A writing partner for Character Cards and Personas" or "A writing partner for your Character Cards")),
            row("Create a character",function() start() end),
            row("Revise a character",function() positions.cards=1;go("pick_card") end)}
        if api.has and api.has("library.personas") then
            out[#out+1]=row("Personas",function()
                ui.sheet{title=t("Personas"),actions={
                    {label=t("Create a Persona"),on_tap=function() start(nil,"persona") end},
                    {label=t("Revise a Persona"),on_tap=function() positions.personas=1;go("pick_persona") end},
                }}
            end,t("Build the identity you play in chat."))
        end
        local visible=0
        for _,id in ipairs(type(ids)=="table" and ids or {}) do
            local p=get(id)
            if p then
                if visible==0 then out[#out+1]=ui.row{title=t("Recent projects")} end
                out[#out+1]=project_row({id=id,title=p.title},p);visible=visible+1
                if visible==2 then break end
            end
        end
        out[#out+1]=row("All projects",function() positions.projects=1;go("projects") end)
        return ui.page(out)
    end}
    api.screens.register{id="projects",title="All projects",translate_title=true,where={},build=function()
        local items=projects()
        if api.has and api.has("ui.collection") and ui.collection then
            local out={ui.collection{items=items,render=function(s) return project_row(s) end}}
            if #items==0 then
                out[#out+1]=ui.text(t("You don’t have any projects yet."))
                out[#out+1]=ui.primary(t("Create a character"),function() start() end)
            end
            return ui.page(out)
        end
        if #items==0 then
            positions.projects=1
            return ui.page{ui.text(t("You don’t have any projects yet.")),
                ui.primary(t("Create a character"),function() start() end)}
        end
        local out={};local n,pages=page_of(items,positions.projects,function(s) return project_row(s) end,out)
        paginate(out,"projects",n,pages);return ui.page(out)
    end}
    local function picker(screen,title,kind,key,empty)
        api.screens.register{id=screen,title=title,translate_title=true,where={},build=function()
            local records,err=L.list(kind)
            local out={}
            if not records then fail(err);return ui.page(out) end
            if #records==0 then out[1]=ui.text(t(empty)) end
            local n,pages=page_of(records,positions[key],function(c)
                return ui.row{title=c.name,on_tap=function()
                    local src,e=L.read(kind,c.id)
                    if src then start(src,kind=="personas" and "persona" or nil) else fail(e) end
                end}
            end,out)
            paginate(out,key,n,pages);return ui.page(out)
        end}
    end
    picker("pick_card","Choose a character","characters","cards","No Character Cards in the Library yet.")
    picker("pick_persona","Choose a Persona","personas","personas","No Personas in the Library yet.")
    api.actions.add{id="revise_card",where="character",label="Edit with Character Studio",translate_label=true,
        icon="edit",run=function(ctx) local src,e=L.read("characters",ctx.card_id);if src then start(src) else fail(e) end end}
    local function project_open()
        local s=agent.current()
        if s then go("project",{id=s.id}) end
    end
    local project_action=api.actions.add{id="project",where="menu_item",label="Project",translate_label=true,
        icon="edit",run=project_open}
    local function open_review(id,p)
        if p and #p.pending==1 then go("proposal",{id=id,proposal=p.pending[1].id})
        else positions[id.."review"]=1;go("review",{id=id}) end
    end
    local review_action=api.actions.add{id="review",where="menu_item",label="Review",translate_label=true,
        icon="book",run=function() local s=agent.current();if s then open_review(s.id,get(s.id)) end end}
    api.menus.register{id="project",where="chat_menu",scope="owned",profile="author",build=function(_,menu)
        local s=agent.current();local p=s and get(s.id)
        table.insert(menu.quick,1,{id=project_action})
        if p and #p.pending>0 then table.insert(menu.quick,2,{id=review_action}) end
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
    local play
    project_screen("project","Project",function(id,p)
        local function note(field,title)
            input(title,p[field],function(v) mutate(id,function(fresh) fresh[field]=v end) end,4000,true)
        end
        local persona=M.kind(p)=="persona"
        local pending=#p.pending
        local function review() open_project_child(id,"review") end
        local function publish() open_project_child(id,"publish") end
        local out={ui.row{title=project_title(p),subtitle=project_status(p)},
            pending>0 and ui.primary(t("Review proposals"),review) or row("Review proposals",review,nil,"0"),
            row("Concept",function() note("brief","Concept") end,nil,p.brief=="" and t("Not set") or t("Defined")),
            row(persona and "Persona" or "Character Card",function() open_project_child(id,persona and "persona" or "card") end,
                t(persona and "Name and description" or "Name, description and first message"))}
        if not persona then
            out[#out+1]=row("Lorebook",function() open_project_child(id,"lore") end,
                p.lore_dirty and t("Lorebook changes not saved") or nil,t("Entries")..": "..count(p.lore))
            local name=M.display(p.card.name)
            out[#out+1]=ui.row{title=name~="" and t("Test %s"):format(short(name,72)) or t("Test this character"),
                on_tap=function() play(id) end}
        end
        out[#out+1]=row("Private notes",function() note("notes","Private notes") end,t("Never sent to the model"))
        out[#out+1]=row("Project settings",function() go("preferences",{id=id}) end)
        out[#out+1]=pending>0 and row("Check and save",publish) or ui.primary(t("Check and save"),publish)
        return out
    end)
    -- Greetings may contain blank lines themselves. Edit each item as an
    -- independent multiline value; never split a card's prose on whitespace.
    local greetings
    local function edit_greetings(id,values,done,apply_label)
        greetings={project=id,items=M.clone(values or {}),done=done,apply_label=apply_label}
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
        out[#out+1]=ui.primary(t(g.apply_label or "Keep changes"),function()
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
        end,16384,k~="name" and k~="nickname",k=="tags" and "One tag per line" or M.labels[k],"Save to draft")
    end
    local function writing_help(id,kind,key,label)
        local function ask(req,request)
            local v=t(request)
            ui.confirm{title=t(req),text=t("The selected draft text will be sent to the writing connection.").."\n\n"..t(label),
                ok_label=t(req),on_ok=function() op(agent.request_focus(id,kind,key,v)) end}
        end
        ui.sheet{title=t(label),actions={
            {label=t("Ask for a revision"),on_tap=function() ask("Ask for a revision","Suggest a revision for the selected field or entry.") end},
            {label=t("Ask for a variation"),on_tap=function() ask("Ask for a variation","Suggest a different version of the selected field or entry.") end},
        }}
    end
    local field_groups={
        {"Identity and context","name","description","first_mes","personality","scenario","nickname"},
        {"Dialogue and greetings","mes_example","alternate_greetings"},
        {"Author notes and instructions","creator_notes","tags","system_prompt","post_history_instructions"},
    }
    local function fields_page(id,p)
        local persona=M.kind(p)=="persona"
        local groups=persona and {{"Persona","name","description"}} or field_groups
        local key=id.."card";local n=math.min(positions[key] or 1,#groups)
        local group=groups[n]
        local out=persona and {ui.text(t("Build the identity you play in chat."))} or {ui.row{title=t(group[1])}}
        for i=2,#group do
            local k=group[i];local v=short(p.card[k],100)
            out[#out+1]=row(M.labels[k],function() edit_field(id,p,k) end,
                k~="name" and v~="" and v or nil,v=="" and t("Not set") or (k=="name" and v or nil))
        end
        local actions={}
        for i=2,#group do
            local k=group[i]
            if agent.can_focus and agent.can_focus(M.kind(p),k) then actions[#actions+1]={label=t(M.labels[k]),
                on_tap=function() writing_help(id,M.kind(p),k,M.labels[k]) end} end
        end
        if #actions>0 then out[#out+1]=row("Writing help",function() ui.sheet{title=t("Writing help"),actions=actions} end) end
        paginate(out,key,n,#groups)
        if groups[n+1] then out[#out+1]=ui.text(t("Next")..": "..t(groups[n+1][1])) end
        return out
    end
    project_screen("card","Character Card",fields_page)
    project_screen("persona","Persona",fields_page)
    local function lore_title(e) return tostring(e.comment or e.title or "") end
    local function lore_view(e)
        return lore_title(e).."\n"..table.concat(e.key or e.keys or {},", ").."\n\n"..(e.content or "")
    end
    local entry_form
    local function add_lore(id,e,submit)
        entry_form={id=id,base=e and M.clone(e),submit=submit,name=e and lore_title(e) or "",
            keys=e and table.concat(e.key or e.keys or {},"\n") or "",body=e and e.content or ""}
        go("entry",{id=id})
    end
    project_screen("entry","Edit entry",function(id)
        local form=entry_form
        if not form or form.id~=id then return {ui.text(t("Project unavailable"))} end
        local out={ui.text(t("Back discards unsaved entry changes."))}
        local function field(k,label,limit,multiline,hint)
            out[#out+1]=row(label,function()
                input(label,form[k],function(v) form[k]=v;ui.repaint() end,limit,multiline,hint)
            end,form[k]~="" and short(form[k],96) or nil,form[k]=="" and t("Not set") or nil)
        end
        field("name","Entry name",160);field("keys","Trigger words",1024,true,"One trigger per line")
        field("body","Entry text",8192,true)
        if form.base and not form.submit and agent.can_focus and agent.can_focus("lore",tostring(form.base.uid)) then
            out[#out+1]=row("Writing help",function()
                if form.name~=lore_title(form.base) or form.body~=form.base.content or form.keys~=table.concat(form.base.key or {},"\n") then
                    ui.toast(t("Save entry changes before asking for writing help."));return
                end
                writing_help(id,"lore",tostring(form.base.uid),lore_title(form.base))
            end)
        end
        out[#out+1]=ui.primary(t(form.submit and "Apply to draft" or "Save entry"),function()
            local keys={};for word in form.keys:gmatch("[^\r\n]+") do keys[#keys+1]=word end
            local args={kind="lore",uid=form.base and form.base.uid,title=form.name,keys=keys,content=form.body}
            if form.submit then
                local fresh=get(id);local revised=fresh and M.proposal(fresh,args)
                if not revised then fail("Invalid field value");return end
                if form.submit(revised.value) then entry_form=nil end
                return
            end
            if mutate(id,function(fresh)
                if form.base and not M.same(form.base,fresh.lore[tostring(form.base.uid)]) then fail("The draft has changed");return false end
                local d=M.proposal(fresh,args)
                if not d or not M.apply(fresh,d) then fail("Invalid field value");return false end
            end) then entry_form=nil;ui.back() end
        end)
        return out
    end)
    project_screen("lore","Lorebook",function(id,p)
        local entries={};for _,e in pairs(p.lore) do entries[#entries+1]=e end
        table.sort(entries,function(a,b) return a.uid<b.uid end)
        local out={ui.text(t("Build a separate Lorebook. Shared books are never changed automatically.")),
            ui.row{title=t("Entries").." · "..#entries}}
        local n,pages=page_of(entries,positions[id.."lore"],function(e)
            return ui.row{title=lore_title(e),subtitle=table.concat(e.key or {},", "),on_tap=function() add_lore(id,e) end}
        end,out)
        paginate(out,id.."lore",n,pages)
        out[#out+1]=ui.row{title=t("Reference material")}
        out[#out+1]=row("Selected reference",function() go("ref_world",{id=id}) end,
            p.reference and p.reference.label or t("No reference selected"))
        if p.reference then out[#out+1]=row("Remove reference",function()
            mutate(id,function(fresh) fresh.reference=nil end)
        end) end
        out[#out+1]=ui.primary(t("Add entry"),function() add_lore(id) end)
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
        if #p.pending>0 then
            out[#out+1]=ui.row{title=t("Pending proposals")..": "..#p.pending}
            out[#out+1]=ui.text(t("Accepted changes go into the draft, not the Library."))
        end
        local n,pages=page_of(p.pending,positions[id.."review"],function(d)
            local label=d.kind=="lore" and lore_title(d.value) or t(M.labels[d.field])
            return ui.row{title=label,subtitle=t(d.kind=="lore" and "Lorebook" or d.kind=="persona" and "Persona" or "Character Card").." · "..short(d.kind=="lore" and d.value.content or d.value,76),
                value=t("Waiting for review"),
                on_tap=function() go("proposal",{id=id,proposal=d.id}) end}
        end,out)
        paginate(out,id.."review",n,pages)
        if #p.history>0 then
            local last=p.history[#p.history]
            out[#out+1]=ui.row{title=t("Last draft edit"),subtitle=last.k and t(M.labels[last.k]) or t("Lorebook")}
            out[#out+1]=ui.button(t("Undo last draft edit"),function()
            mutate(id,function(fresh) return M.undo(fresh) end)
        end) end
        return out
    end)
    -- KOReader scrolls extension pages by component. Keep both columns of a
    -- comparison readable even on a short display or with very long values.
    local function passages(text)
        -- Short comparisons fit comfortably together. Longer ones keep
        -- bounded native rows and prefer a word boundary, preserving bytes.
        local _,characters=text:gsub("[^\128-\191]","")
        local _,newlines=text:gsub("\n","")
        if characters<=300 and #text<=400 and newlines<=3 then return {text} end
        local result,first,i,n,lines,space={},1,1,0,0,nil
        while i<=#text do
            local b=text:byte(i)
            if b<128 or b>=192 then
                if n>=112 or i-first>=280 or lines>=5 then
                    local cut=space and space-first>=56 and space or i
                    result[#result+1]=text:sub(first,cut-1)
                    first,i,n,lines,space=cut,cut,0,0,nil
                    b=text:byte(i)
                end
                n=n+1
                if b==10 then lines=lines+1 end
                if b==9 or b==10 or b==32 then space=i+1 end
            end
            i=i+1
        end
        if first<=#text then result[#result+1]=text:sub(first) end
        return result
    end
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
        local function resolve(accept,edited,nested)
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
            if okay then ui.back();if nested then ui.back() end;ui.reload() end
            return okay
        end
        local before,after=passages(old),passages(new)
        -- Bound layout work for large fields. Multiple measured text rows
        -- share a page; scrolling a paragraph is not a separate review step.
        local per_page=4
        local key=id..":compare:"..d.id;local pages=math.ceil(math.max(#before,#after)/per_page)
        local n=math.min(positions[key] or 1,pages)
        local field=d.kind~="lore" and t(M.labels[d.field]) or lore_title(d.value)
        local out={ui.row{title=field,subtitle=reason and t(reason) or nil}}
        local function side(label,parts)
            local first=(n-1)*per_page+1
            if not parts[first] then return end
            out[#out+1]=ui.row{title=t(label),value=parts[first]=="" and t("Not set") or nil}
            for i=first,math.min(#parts,n*per_page) do
                if parts[i]~="" then out[#out+1]=ui.text(parts[i]) end
            end
        end
        side("Current text",before)
        side("Proposed edit",after)
        paginate(out,key,n,pages,function() go("proposal",{id=id,proposal=d.id}) end)
        if reason then
            out[#out+1]=ui.primary(t("Reject"),function() resolve(false) end)
            return out
        end
        out[#out+1]=ui.choices{items={{label=t("Reject"),value="reject"},{label=t("Edit"),value="edit"}},set=function(v)
            if v=="reject" then resolve(false);return end
            if d.kind=="lore" then add_lore(id,d.value,function(value) return resolve(true,value,true) end);return end
            if d.field=="alternate_greetings" then
                edit_greetings(id,d.value,function(items) resolve(true,items) end,"Apply to draft");return
            end
            input(M.labels[d.field],new,function(v)
                local checked=M.from_editor(d.field,v)
                if checked==nil then fail("Invalid field value");return end
                resolve(true,checked)
            end,16384,d.field~="name" and d.field~="nickname",nil,"Apply to draft")
        end}
        out[#out+1]=ui.primary(t("Apply to draft"),function() resolve(true) end)
        return out
    end)
    local function publish(id,lore,as_copy,book_name)
        local p=get(id);if not p then return end
        local target=lore and p.lore_target or (not lore and p.target or nil)
        local persona=M.kind(p)=="persona"
        if lore and persona then return end
        local kind=lore and "lorebooks" or persona and "personas" or "characters"
        local data
        if as_copy then target=nil end
        if lore then
            if not next(p.lore) then fail("Add at least one entry");return end
            if not target and not book_name then
                input("Lorebook name",as_copy and "" or project_title(p),function(v)
                    if v:find("%S") then publish(id,true,as_copy,v) end
                end,120)
                return
            end
            data={entries=M.clone(p.lore)}
            if not target then data.name=book_name end
        elseif not (p.card.name or ""):find("%S") then fail(persona and "Give your Persona a name" or "Give your character a name");return
        elseif target and not as_copy then
            data={};for k in pairs(p.changed) do data[k]=M.clone(p.card[k]) end
            if not next(data) then ui.toast(t("No changes to save"));return end
        else data=M.clone(p.card) end
        local result,err
        if target then result,err=L.update(kind,target.id,data,target.revision)
        else result,err=L.create(kind,data) end
        if not result then
            if lore and target and (err=="conflict" or err=="not_found") then
                ui.confirm{title=t("Save Lorebook as…"),text=t("Save these entries in a new Lorebook? The original will not be changed."),
                    ok_label=t("Save Lorebook as…"),on_ok=function() publish(id,true,true) end}
            else fail(err) end
            return
        end
        local ref={id=result.id,revision=result.revision}
        -- Keep the last Library name even when a later draft renames the item.
        -- Older sessions lack it; don't mistake their unsaved names for saved ones.
        if not lore then ref.name=result.name end
        if lore then p.lore_target=ref;p.lore_dirty=false else p.target=ref;p.changed={};p.published=true end
        -- Undo is local to a draft revision. Never pretend to undo a library save.
        p.history={}
        if put(id,p) then ui.toast(t("Saved to the Library"));ui.repaint()
        else ui.toast(t("Saved to the Library, but the project could not be updated.")) end
    end
    play=function(id)
        local p=get(id);if not p then return end
        local function create()
            if api.chat.status().generating then fail("generating");return end
            local p=get(id)
            if not p or not agent.current(id) then fail("Project unavailable");return end
            local conn=p.opts.test_connection~="" and p.opts.test_connection or nil
            local active=S.current()
            if not conn then conn=active and active.connection_id or p.opts.connection~="" and p.opts.connection or nil end
            local name=M.display(p.card.name)
            local s,e=S.create{profile="playtest",title=t("Playtest")..": "..(name~="" and name or p.title),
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
        local persona=M.kind(p)=="persona"
        local out={ui.row{title=t(persona and "Persona" or "Character Card"),subtitle=project_status(p)}}
        local checks=persona and M.fields_for(p) or {{"name","Name"},{"description","Description"},{"first_mes","First message"}}
        for _,item in ipairs(checks) do
            local v=p.card[item[1]]
            local requirement=t(item[1]=="name" and "Required" or "Optional")
            out[#out+1]=row(item[2],function() edit_field(id,p,item[1]) end,nil,requirement.." · "..t(v and v~="" and "Ready" or "Not set"))
        end
        local length,unfinished=0,nil
        for _,f in ipairs(M.fields_for(p)) do
            local content=M.display(p.card[f[1]])
            local _,letters=content:gsub("[^\128-\191]","")
            length=length+letters
            if not unfinished and (content:find("TODO",1,true) or content:find("[insert",1,true) or content:find("<placeholder>",1,true)) then unfinished=f[2] end
        end
        out[#out+1]=ui.text(t("Estimated text tokens")..": ~"..math.ceil(length/4).." · "..
            (unfinished and t("Unresolved placeholder")..": "..t(unfinished) or t("No common placeholders found")))
        if #p.pending>0 then out[#out+1]=row("Pending proposals",function() open_project_child(id,"review") end,nil,tostring(#p.pending)) end
        local saved_name=p.target and (p.target.name or (not p.changed.name and p.card.name)) or nil
        out[#out+1]=ui.row{title=t("Destination")}
        out[#out+1]=ui.row{title=t(persona and (p.target and "Existing Persona in the Library" or "New Persona in the Library") or (p.target and "Existing card in the Library" or "New card in the Library")),
            subtitle=saved_name}
        if p.target and api.has and api.has("library.actions") then
            local function open(action) op(L.open(persona and "personas" or "characters",p.target.id,action)) end
            out[#out+1]=row(persona and "Open" or "View Card",function() open("view") end,saved_name)
            out[#out+1]=row(persona and "Edit Persona" or "Edit Card",function() open("edit") end,nil,t("Library"))
            if not persona or api.has("library.personas.export") then
                out[#out+1]=row(persona and "Export Persona" or "Export Card",function() open("export") end)
            end
        elseif p.published and p.target then
            if persona then
                if saved_name and saved_name~="" then out[#out+1]=ui.text(t("Find %s under Library → Personas."):format(saved_name)) end
            else
                out[#out+1]=ui.text(saved_name and saved_name~=""
                    and t("To export, find %s under Library → Characters and choose Export Card from its menu."):format(saved_name)
                    or t("To export, open the saved card in Library → Characters and choose Export Card."))
            end
        end
        out[#out+1]=row("Ask for a critique",function()
            local sess=agent.current(id)
            if not sess then fail("Project unavailable");return end
            if api.chat.status().generating then fail("generating");return end
            if op(S.open(id)) then op(api.chat.send(templates.render("critique",p))) end
        end)
        if p.lore_dirty then out[#out+1]=row("Save Lorebook",function()
            ui.confirm{title=t("Save Lorebook"),text=t("Save these entries as a separate Lorebook?"),on_ok=function() publish(id,true) end}
        end) end
        if p.lore_target and next(p.lore) then out[#out+1]=row("Save Lorebook as…",function()
            ui.confirm{title=t("Save Lorebook as…"),text=t("Save these entries in a new Lorebook? The original will not be changed."),
                on_ok=function() publish(id,true,true) end}
        end) end
        if p.target then out[#out+1]=row("Save a copy",function()
            ui.confirm{title=t("Save a copy"),text=t(persona and "Save the name and description as a separate Persona?" or "Create a new JSON card with the draft fields? The original portrait and other metadata stay with the source card."),on_ok=function() publish(id,false,true) end}
        end) end
        local save_label=persona and "Save Persona" or "Save Character Card"
        local confirm_text=persona and (p.target and "Apply these edits to the existing Persona?" or "Create this Persona without switching your active Persona?")
            or (p.target and "Apply the reviewed draft to the existing card?" or "Create this character in your Library?")
        out[#out+1]=ui.primary(t(save_label),function()
            ui.confirm{title=t(save_label),text=t(confirm_text),on_ok=function() publish(id,false) end}
        end)
        return out
    end)
    assert(api.load("prompt_settings"))(api,templates,{get=get,mutate=mutate,row=row,go=go,op=op,
        page=page_of,paginate=paginate,positions=positions,instructions=agent.instructions})
    assert(api.load("settings"))(api,{get=get,mutate=mutate,settings=settings,input=input,pick=pick,row=row,op=op,go=go,templates=templates})
end
