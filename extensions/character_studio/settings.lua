return function(api,h)
    local t,ui,P=api.t,api.ui,h.templates
    local choices={
        workflow={{"quick","Quick sketch"},{"guided","Guided conversation"}},
        format={{"prose","Prose"},{"profile","Profile"},{"mixed","Mixed"}},
        method={{"auto","Automatic"},{"text","Text proposals"},{"manual","Advice only"}},
    }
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
                items[#items+1]={value=it[1],label=t(it[2])}
                if current==it[1] then active=t(it[2]) end
            end
            return h.row(label,function() h.pick(label,items,current,function(v) save(k,v) end) end,nil,active)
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
            return h.row(label,function() h.pick(label,items,current,function(v) save(k,v) end) end,nil,active)
        end
        local out={ui.text(t(id and "These settings apply only to this project." or "Defaults for new writing projects.")),
            ui.row{title=t("Models and language")}}
        if not id then out[#out+1]=conn("connection","Writing connection") end
        if not (p and p.kind=="persona") then out[#out+1]=conn("test_connection","Playtest connection") end
        out[#out+1]=h.row("Writing language",function()
            h.input("Writing language",opts.language,function(v) save("language",v) end,80)
        end,nil,opts.language~="" and opts.language or t("Match the conversation"))
        out[#out+1]=ui.row{title=t("Writing workflow")}
        if id then out[#out+1]=select("workflow","Creation mode") end
        local active_preset=P.preset(opts.preset)
        out[#out+1]=h.row("Writing preset",function()
            local items={}
            for _,v in ipairs(P.presets) do items[#items+1]={value=v.id,label=t(v.label),sublabel=t(v.summary)} end
            h.pick("Writing preset",items,active_preset.id,function(v) save("preset",v) end)
        end,nil,t(active_preset.label))
        out[#out+1]=select("format",p and p.kind=="persona" and "Writing style" or "Card style")
        out[#out+1]=select("method","Edit proposals")
        out[#out+1]=h.row("Writing instructions",function()
            h.input("Writing instructions",opts.instructions,function(v) save("instructions",v) end,2000,true)
        end)
        out[#out+1]=h.row("Prompt templates",function() h.go("templates",{id=id}) end,nil,"8")
        if opts.instructions and opts.instructions~="" then out[#out+1]=h.row("Reset writing instructions",function()
            ui.confirm{title=t("Reset writing instructions"),text=t("Remove your custom writing instructions?"),on_ok=function() save("instructions","") end}
        end) end
        if id then out[#out+1]=h.row("Delete project",function()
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
        end) end
        return ui.page(out)
    end
    api.screens.register{id="preferences",title="Character Studio settings",translate_title=true,where={"settings"},build=build}
end
