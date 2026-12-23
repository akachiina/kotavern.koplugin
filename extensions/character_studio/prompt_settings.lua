return function(api,P,h)
    local ui,t=api.ui,api.t
    local warning="Use nonempty text and only these placeholders: [[character]], [[language]], [[style]]."
    local function project(params)
        if not params.id then return nil end
        return h.get(params.id)
    end
    local function write(id,key,value)
        local function change(old)
            local result={}
            for _,k in ipairs(P.order) do
                if key and type(old)=="table" and old[k]~=nil then result[k]=old[k] end
            end
            if key then result[key]=value end
            return result
        end
        if id then
            return h.mutate(id,function(p) p.opts.prompt_templates=change(p.opts.prompt_templates) end)
        elseif h.op(api.store.set("prompt_templates",change(P.globals()))) then
            ui.repaint();return true
        end
    end
    local function register(id,title,build)
        api.screens.register{id=id,title=title,translate_title=true,where={},chrome="immersive",build=function(ctx)
            local q=ctx.params or {}
            local p=project(q)
            if q.id and not p then return ui.page{ui.text(t("Project unavailable"))} end
            if q.key and not P.labels[q.key] then return ui.page{} end
            return ui.page(build(q,p))
        end}
    end
    local function reset(id,key)
        ui.confirm{title=t(key and "Reset template" or "Reset all templates"),text=t(id and
            (key and "Use the Studio default for this template again?" or "Remove all project overrides and use the Studio defaults?") or
            (key and "Use the built-in template again?" or "Restore all built-in Studio templates?")),
            on_ok=function() write(id,key,nil) end}
    end
    register("templates","Prompt templates",function(q,p)
        local g=P.globals()
        local out={ui.text(t(p and "Project templates take precedence over Studio defaults." or
            "These defaults apply to projects that have not customized a template."))}
        local index="templates:"..(q.id or "")
        local n=math.min(2,h.positions[index] or 1)
        local owns=p and p.opts.prompt_templates or (not p and g or {})
        for i=(n-1)*5+1,math.min(n*5,#P.order) do
            local key=P.order[i]
            if i==1 or i==4 or i==6 or i==7 then
                out[#out+1]=ui.row{title=t(i==1 and "Authoring" or (i==7 and "Testing and review" or "Card style"))}
            end
            local _,source=P.template(key,p,g)
            out[#out+1]=h.row(P.labels[key],function() h.go("template",{id=q.id,key=key}) end,nil,t(source))
        end
        h.paginate(out,index,n,2)
        if p then out[#out+1]=h.row("Preview writing prompt",function() h.go("prompt_preview",{id=q.id}) end) end
        if type(owns)=="table" and next(owns) then out[#out+1]=h.row("Reset all templates",function() reset(q.id) end) end
        return out
    end)
    register("template","Prompt templates",function(q,p)
        if not q.key then return {} end
        local text,source=P.template(q.key,p)
        local function edit(value)
            local hint=t(warning).." · "..#value.." / 4096 "..t("UTF-8 bytes")
            ui.input(t(P.labels[q.key]),value,hint,t("Save"),function(v)
                if P.valid(v) then write(q.id,q.key,v)
                else
                    local reason=#v>4096 and t("Text is too long").." ("..#v.." / 4096 "..t("UTF-8 bytes")..")" or t(warning)
                    ui.toast(reason);edit(v)
                end
            end,true)
        end
        local n=math.min(300,#text)
        while n<#text and n>0 and text:byte(n+1)>=128 and text:byte(n+1)<192 do n=n-1 end
        local out={ui.row{title=t(P.labels[q.key]),subtitle=t(source).." · "..#text.." / 4096 "..t("UTF-8 bytes")},ui.text(text:sub(1,n)..(n<#text and "…" or "")),
            ui.text(t("Proposal rules and project context are added separately.").."\n[[character]], [[language]], [[style]]"),
            h.row("Preview template",function() h.go("prompt_preview",{id=q.id,key=q.key}) end)}
        if (q.id and source=="Project override") or (not q.id and source=="Studio default") then
            out[#out+1]=h.row("Reset template",function() reset(q.id,q.key) end)
        end
        out[#out+1]=ui.primary(t("Edit template"),function() edit(text) end)
        return out
    end)
    register("prompt_preview","Prompt templates",function(q,p)
        local body
        if q.key then body=P.render(q.key,p)
        elseif p then body=h.instructions({id=q.id})
        else return {} end
        -- Native scrolling page. Break long strings at UTF-8 boundaries to
        -- avoid widget layout limits on a long character or pasted template.
        local out={ui.text(t(q.key and P.labels[q.key] or "Preview writing prompt")),ui.text(t("Nothing was sent to the model."))}
        if not q.key then out[#out+1]=ui.text(t("Studio system message only. Conversation history and provider settings are not shown.")) end
        if not p then out[#out+1]=ui.text(t("Example values are used outside a project.")) end
        local chunks={}
        for paragraph in (body.."\n"):gmatch("(.-)\n") do
            local i=1
            while i<=#paragraph do
                local j=math.min(#paragraph+1,i+640)
                while j>i and (paragraph:byte(j) or 0)>=128 and (paragraph:byte(j) or 0)<192 do j=j-1 end
                chunks[#chunks+1]=paragraph:sub(i,j-1);i=j
            end
        end
        local index="prompt-preview:"..(q.id or "")..":"..(q.key or "")
        local n,pages=h.page(chunks,h.positions[index],function(v) return ui.text(v) end,out)
        h.paginate(out,index,n,pages)
        return out
    end)
end
