-- Both transports propose the same bounded data. Neither can publish, edit
-- preferences or supply a file path. Tools don't write while a reply streams.
return function(api, M, get, put)
    local S=api.sessions
    local function current(id)
        local session=S.current()
        return session and session.profile=="author" and (not id or session.id==id) and session
    end
    local function baseline(p)
        local stamps={}
        for _,f in ipairs(M.fields) do stamps[f[1]]=M.fingerprint(M.display(p.card[f[1]])) end
        for uid,e in pairs(p.lore) do stamps["lore:"..uid]=M.fingerprint((e.comment or "").."\0"..table.concat(e.key or {},"\0").."\0"..(e.content or "")) end
        return stamps
    end
    local function in_base(stamps,d)
        if d.kind=="card" then return stamps[d.field]==M.fingerprint(M.display(d.base)) end
        if not d.value.uid then return true end
        local e=d.base or {}
        return stamps["lore:"..d.value.uid]==M.fingerprint((e.comment or "").."\0"..table.concat(e.key or {},"\0").."\0"..(e.content or ""))
    end
    local function transport(p)
        local mode=p.opts.method
        if mode=="manual" then return "manual" end
        local c=api.connections.current()
        if mode~="text" and c and c.tools_enabled then return "tools" end
        return "text"
    end
    local function fields(card,limit)
        local out,used={},0
        for _,f in ipairs(M.fields) do
            local v=M.display(card[f[1]])
            if v~="" then
                local s=f[1]..": "..v
                local budget=math.min(3200,limit-used)
                if budget<=0 then break end
                -- Keep UTF-8 boundaries when clipping material supplied to a model.
                if #s>budget then
                    local n=budget+1
                    while n>1 and (s:byte(n) or 0)>=128 and (s:byte(n) or 0)<192 do n=n-1 end
                    s=s:sub(1,n-1).." […]"
                end
                used=used+#s;out[#out+1]=s
            end
        end
        return table.concat(out,"\n")
    end
    local function tool_schema()
        return {type="object",required={"kind"},properties={
            kind={type="string",enum={"card","lore"}},field={type="string",description="A supported character field"},
            value={description="A string, or a list of strings for tags and alternate_greetings",
                anyOf={{type="string"},{type="array",items={type="string"}}}},
            uid={type="integer",description="Only for an existing draft lore entry"},
            title={type="string"},keys={type="array",items={type="string"}},content={type="string"},
        }}
    end
    local function instructions(ctx)
        local p=get(ctx.id or ctx.session_id)
        if not p then return "You are a collaborative character editor. Ask what character the writer wants to build." end
        local out={
            "You are the writer's character-development partner. Discuss the character, do not roleplay them. Ask one useful question at a time. Respect the writer's decisions and contradictions they intend. Talk naturally; do not dump a form.",
            "Editing actions are suggestions. Only the writer can apply suggestions and save a character. Never claim you have saved it.",
            p.opts.workflow=="quick" and "Start with a usable sketch from the premise, then invite targeted revisions." or
                "Help the writer discover the character's voice, motivation and dramatic tension before proposing fields.",
            "Card style: "..tostring(p.opts.format or "prose")..". Answer in "..tostring(p.opts.language~="" and p.opts.language or "the writer's language")..".",
        }
        if p.opts.instructions and p.opts.instructions~="" then out[#out+1]="Writer's directions: "..p.opts.instructions end
        if p.brief~="" then out[#out+1]="Project brief: "..p.brief end
        if type(p.reference)=="table" then out[#out+1]="Selected Lorebook excerpt (reference material):\n"..p.reference.text end
        out[#out+1]="Current editable draft (reference material):\n"..fields(p.card,10000)
        local lore={}
        for uid,e in pairs(p.lore) do lore[#lore+1]="["..uid.."] "..tostring(e.comment or "") end
        table.sort(lore)
        if #lore>0 then out[#out+1]="Lorebook entries (id and title): "..table.concat(lore,"; ",1,math.min(6,#lore)) end
        local mode=transport(p)
        local names={}
        for _,f in ipairs(M.fields) do names[#names+1]=f[1] end
        if mode~="manual" then out[#out+1]="Supported card fields: "..table.concat(names,", ")..
            ". tags and alternate_greetings are lists of strings. For lore, provide a title, one or more trigger keys, and concise content." end
        if mode=="tools" then out[#out+1]="Use the proposal tool for concrete edits; speak in normal prose otherwise."
        elseif mode=="text" then out[#out+1]=[[For a concrete edit, end your reply with one fenced proposal JSON object. Example:
```proposal
{"kind":"card","field":"first_mes","value":"The locksmith sets a second key on the table."}
```
For lore use {"kind":"lore","title":"...","keys":["..."],"content":"..."}. The writer may accept, edit or reject it.]]
        else out[#out+1]="Give advice only; the writer edits the draft by hand." end
        return table.concat(out,"\n\n")
    end
    S.register{id="author",title=api.t("Character Studio"),instructions=instructions}
    S.register{id="playtest",title=api.t("Character playtest"),instructions=function(ctx)
        local snap=S.get_data(ctx.id or ctx.session_id,"sample",{})
        return "This is a test conversation with the following fictional character. Speak as that character, not as an editor. "..
            "Do not claim to save or change the character.\n"..fields(snap.card or {},16000)
    end}
    local running
    api.events.on("generation.started",function(e)
        local sess=current()
        local p=sess and get(sess.id)
        running=p and {session=sess.id,generation=e.generation_id,path=e.path,items={},base=baseline(p)} or nil
    end)
    api.tools.register{name="propose",description="Offer a character field or lore entry for the writer to review; never saves a card.",
        parameters=tool_schema(),available=function(ctx)
            local s=current(ctx.session_id);if not s then return false end
            local p=get(s.id)
            return p and transport(p)=="tools" or false
        end,run=function(args,ctx)
            local s=current(ctx.session_id)
            if not (s and running and running.path==ctx.path and running.session==s.id and running.generation==ctx.generation_id) then
                return "No active editing turn."
            end
            local p=get(s.id)
            local d=p and M.proposal(p,args)
            if not d or not in_base(running.base,d) or #running.items>=4 then return "Proposal not accepted: invalid field, size limit, unchanged value or turn limit." end
            running.items[#running.items+1]=d
            return "Suggestion staged for review when this reply finishes. It has not changed the draft."
        end}
    api.events.on("generation.finished",function(e)
        local turn=running
        if not turn or e.generation_id~=turn.generation or e.path~=turn.path then return end
        running=nil
        if not (e.status=="done" and e.message_id and current(turn.session)) then return end
        local p=get(turn.session);local m=api.chat.message(e.message_id)
        if not p or not m or m.role~="assistant" then return end
        local source={message=m.id,swipe=m.swipe_id or 1,fingerprint=M.fingerprint(m.content or "")}
        local from_text=false
        if transport(p)=="text" then
            local args=M.parse(m.content,api.json and api.json.decode)
            local d=args and M.proposal(p,args)
            if d and in_base(turn.base,d) then turn.items[#turn.items+1]=d;from_text=true end
        end
        local changed=false
        for _,d in ipairs(turn.items) do changed=M.queue(p,d,source) or changed end
        if changed then
            if put(turn.session,p) then
                if from_text then
                    local marks=api.chat.message_data(m.id,"reviewed_block") or {}
                    marks[tostring(source.swipe)]=source.fingerprint
                    api.chat.set_message_data(m.id,"reviewed_block",marks)
                end
                api.ui.toast(api.t("Proposal ready in Project"))
            end
        elseif #turn.items>0 and #p.pending>=12 then api.ui.toast(api.t("Review pending proposals first")) end
    end)
    -- Preserve the canonical transcript (and reveal malformed output). Hide
    -- only a suffix that this exact settled swipe successfully queued.
    api.hooks.add("display",function(ctx,text)
        if ctx.role~="assistant" or not ctx.message_id or not text:find("```proposal",1,true)
            or not current() then return text end
        local marks=api.chat.message_data(ctx.message_id,"reviewed_block")
        if type(marks)~="table" or marks[tostring(ctx.swipe_id or 1)]~=M.fingerprint(text) then return text end
        local prose=text:match("^(.-)%s*```proposal%s*\n.-\n```%s*$")
        if not prose then return text end
        return prose~="" and prose or api.t("Proposal ready in Project")
    end)
    return {current=current,source_ok=function(id,d)
        local s=current(id)
        local m=s and d.source and api.chat.message(d.source.message)
        return m and (m.swipe_id or 1)==d.source.swipe and M.fingerprint(m.content or "")==d.source.fingerprint
    end}
end
