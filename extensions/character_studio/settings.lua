return function(api,h)
    local t,ui,P=api.t,api.ui,h.templates
    local choices={
        workflow={{"quick","Quick sketch","Start with a rough draft, then revise it."},
            {"guided","Guided conversation","Explore the idea together before drafting."}},
        format={{"prose","Prose","Write in connected paragraphs."},
            {"profile","Profile","Use short, labeled traits."},{"mixed","Mixed","Combine prose with short cues."}},
        method={{"auto","Automatic","Use tools or fall back to text."},
            {"text","Text proposals","Read proposals from the reply."},{"manual","Advice only","Discuss ideas; edit the draft yourself."}},
    }
    local function action(label, tap, value, subtext)
        return {kind="action",text=t(label),on_tap=tap,value=value,subtext=subtext and t(subtext),chevron=true}
    end
    local function build(ctx)
        local id=(ctx.params or {}).id
        local p=id and h.get(id)
        if id and not p then return ui.page{ui.text(t("Project unavailable"))} end
        local opts=p and p.opts or h.settings()
        local function save(k,v)
            if id then h.mutate(id,function(fresh) fresh.opts[k]=v end)
            elseif h.op(api.store.set(k,v)) then ui.repaint() end
        end
        local function select(k,label)
            local items,active={}
            local current=opts[k]
            if k=="workflow" and current~="quick" then current="guided" end
            for _,it in ipairs(choices[k]) do
                items[#items+1]={value=it[1],label=t(it[2]),sublabel=it[3] and t(it[3])}
                if current==it[1] then active=t(it[2]) end
            end
            return action(label,function() h.pick(label,items,current,function(v) save(k,v) end) end,active)
        end
        local function conn(k,label)
            local current=opts[k] or ""
            local items={{value="",label=t("Use the default connection")}}
            local active=items[1].label
            for _,c in ipairs(api.connections.list()) do
                local name=c.name or c.model_id or c.id
                items[#items+1]={value=c.id,label=name}
                if c.id==current then active=name end
            end
            return action(label,function() h.pick(label,items,current,function(v) save(k,v) end) end,active)
        end
        local workflow,model,custom={},{},{}
        if id then workflow[#workflow+1]=select("workflow","Creation mode") end
        local active_preset=P.preset(opts.preset)
        workflow[#workflow+1]=action("Writing preset",function()
            local items={}
            for _,v in ipairs(P.presets) do items[#items+1]={value=v.id,label=t(v.label),sublabel=t(v.summary)} end
            h.pick("Writing preset",items,active_preset.id,function(v) save("preset",v) end)
        end,t(active_preset.label))
        workflow[#workflow+1]=select("format",p and p.kind=="persona" and "Writing style" or "Card style")
        workflow[#workflow+1]=select("method","AI suggestions")
        if not id then model[#model+1]=conn("connection","Writing connection") end
        if not (p and p.kind=="persona") then model[#model+1]=conn("test_connection","Playtest connection") end
        model[#model+1]=action("Writing language",function()
            h.input("Writing language",opts.language,function(v) save("language",v) end,80)
        end,opts.language~="" and opts.language or t("Match the conversation"))
        custom[#custom+1]=action("Extra writing guidance",function()
            h.input("Extra writing guidance",opts.instructions,function(v) save("instructions",v) end,2000,true,
                "Tone, pacing or things to avoid.")
        end,nil,"Added to the writing prompt.")
        if opts.instructions and opts.instructions~="" then custom[#custom+1]=action("Clear extra guidance",function()
            ui.confirm{title=t("Clear extra guidance"),text=t("Remove the extra guidance?"),on_ok=function() save("instructions","") end}
        end) end
        custom[#custom+1]=action("Prompt templates",function() h.go("templates",{id=id}) end,nil,
            id and "Replace base prompts for this project." or "Base prompts shared by projects.")
        local sections={
            {text=t(id and "Project settings" or "New project defaults"),rows=workflow},
            {text=t("Models and language"),rows=model},
            {text=t("Advanced"),rows=custom},
        }
        if id then
            local remove=action("Delete project",function()
                ui.confirm{title=t("Delete project"),text=t(p.kind=="persona" and "Delete this draft? Saved Personas stay in your Library." or "Delete this project and its test conversation? Published cards and Lorebooks will remain in your Library."),
                    danger=true,on_ok=function()
                        if api.chat.status().generating then
                            ui.toast(t("Finish or stop the current reply first."));return
                        end
                        local fresh=h.get(id)
                        if fresh and fresh.playtest_id then
                            if api.sessions.get_data(fresh.playtest_id,"sample") and not h.op(api.sessions.delete(fresh.playtest_id)) then return end
                        end
                        if h.op(api.sessions.delete(id)) then api.screens.open("studio") end
                    end}
            end)
            remove.danger=true
            sections[#sections+1]={text=t("Project"),rows={remove}}
        end
        return ui.page{sections=sections}
    end
    api.screens.register{id="preferences",title="Character Studio settings",translate_title=true,where={"settings"},build=build}
end
