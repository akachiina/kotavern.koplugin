-- Both transports propose the same bounded data. Neither can publish, edit
-- preferences or supply a file path. Tools don't write while a reply streams.
return function(api, M, get, put, P)
    local S=api.sessions
    local function current(id)
        local session=S.current()
        return session and session.profile=="author" and (not id or session.id==id) and session
    end
    -- The project is authoritative. Keep only source identities for the
    -- active session so painting its messages does not read project files.
    local owner,sources=nil,{}
    local function track(id,p)
        if not current(id) then return end
        owner,sources=id,{}
        for _,d in ipairs(p and p.pending or {}) do
            local s=d.source
            if s and s.message and s.swipe and s.fingerprint then
                sources[s.message]=sources[s.message] or {}
                sources[s.message][s.swipe]=s.fingerprint
            end
        end
    end
    local function opened()
        local s=current()
        if s then track(s.id,get(s.id)) end
    end
    api.events.on("chat.opened",opened)
    opened()
    local pending_focus, prepared, running
    local metadata={creator_notes=true,tags=true}
    local function can_focus(kind,key)
        return kind=="card" and M.labels[key]~=nil and not metadata[key]
            or kind=="persona" and (key=="name" or key=="description")
            or kind=="lore" and tostring(key):match("^%d+$")~=nil
    end
    local function shown(v,is_list)
        if v==nil then return "" end
        if not is_list then return type(v)=="string" and v or nil end
        if type(v)~="table" then return nil end
        local list,count={},0
        for i,item in pairs(v) do
            if type(i)~="number" or i<1 or i~=math.floor(i) or type(item)~="string" then return nil end
            list[i]=i..". "..item
            count=count+1
        end
        if count~=#list then return nil end
        for i=1,count do if not list[i] then return nil end end
        return table.concat(list,"\n")
    end
    local function clip(s,n)
        if #s<=n then return s,true end
        local i=math.max(1,n+1)
        while i>1 and s:byte(i)>=128 and s:byte(i)<192 do i=i-1 end
        return s:sub(1,i-1).." […]",false
    end
    -- The same pass renders source material and records exactly which
    -- complete bases the model received. A preview/partial field is read-only.
    local function draft_context(p,focus,playtest)
        local out,missing,base={},{},{}
        local card=type(p.card)=="table" and p.card or {}
        local lore=type(p.lore)=="table" and p.lore or {}
        local persona=M.kind(p)=="persona"
        local remaining=(focus or persona) and 17000 or playtest and 16000 or 10000
        for _,f in ipairs(M.fields_for(p)) do
            local k=f[1]
            if not metadata[k] and not (playtest and (k=="alternate_greetings" or k=="first_mes"))
                and (not focus or focus.kind==M.kind(p) and focus.key==k) then
                local v=card[k]
                local val=shown(v,k=="alternate_greetings")
                local max=math.min(remaining,(focus or persona) and 17000 or 3200)
                if val==nil then
                    missing[#missing+1]=k
                elseif val=="" then
                    base[k]={value=M.clone(v)}
                elseif max<=0 then
                    missing[#missing+1]=k
                else
                    local excerpt,full=clip(val,max)
                    out[#out+1]=k..": "..excerpt
                    remaining=remaining-#excerpt
                    if full then base[k]={value=M.clone(v)} else missing[#missing+1]=k end
                end
            end
        end
        if #missing>0 then out[#out+1]=(persona and "Incomplete or omitted persona fields (do not replace): " or "Incomplete or omitted card fields (do not replace): ")..table.concat(missing,", ") end
        if not playtest then
            if focus and focus.kind=="lore" then
                local e=lore[focus.key]
                local keys=type(e)=="table" and shown(e.key,true)
                if keys and type(e.comment)=="string" and type(e.content)=="string" then
                    local view="["..focus.key.."] "..e.comment.."\nTrigger words: "..keys.."\nEntry: "..e.content
                    local excerpt,full=clip(view,17000)
                    out[#out+1]=excerpt
                    if full then base["lore:"..focus.key]={value=M.clone(e)}
                    else out[#out+1]="This entry is incomplete; do not replace it." end
                else out[#out+1]="This entry is unavailable or malformed; do not replace it." end
            elseif not focus then
                local ids={}
                for uid in pairs(lore) do if type(uid)=="string" and uid:match("^%d+$") then ids[#ids+1]=uid end end
                table.sort(ids,function(a,b) return tonumber(a)<tonumber(b) end)
                local list={}
                for i=1,math.min(6,#ids) do
                    local uid=ids[i]
                    local e=lore[uid]
                    list[i]="["..uid.."] "..clip(type(e)=="table" and type(e.comment)=="string" and e.comment or "(untitled)",160)
                end
                if #ids>0 then out[#out+1]="Lorebook index: "..#list.."/"..#ids.." titles; entry keys and contents omitted. "
                    .."Ask the writer to select an entry before revising it. "..table.concat(list,"; ") end
            end
            if focus then out[#out+1]="Focus: "..focus.kind.." "..focus.key..". Only this source is in scope for an edit."
            elseif M.kind(p)=="card" then base.new_lore=true end
        end
        return table.concat(out,"\n"),base
    end
    local function in_base(base,d)
        if d.kind=="lore" and not d.value.uid then return base.new_lore end
        local key=d.kind~="lore" and d.field or "lore:"..tostring(d.value.uid)
        return base[key] and M.same(base[key].value,d.base)
    end
    local function focus_for(ctx)
        if pending_focus and pending_focus.id==ctx.id then return pending_focus end
        -- Native retry, swipe and continue target the tail turn. Reuse only
        -- the exact user's request, never stale state left over from a screen.
        if not ctx.trigger or not api.chat.count or not api.chat.messages then return end
        local n=api.chat.count()
        if n<1 then return end
        local tail=api.chat.messages(math.max(1,n-1),2)
        local msg=tail[#tail]
        if msg and msg.role=="assistant" and (ctx.trigger=="continue" or ctx.trigger=="swipe") then msg=tail[#tail-1] end
        if msg and msg.role=="user" and msg.id then
            local mark=api.chat.message_data(msg.id,"focus")
            if type(mark)=="table" and mark.id==ctx.id and mark.request==msg.content and can_focus(mark.kind,mark.key) then return mark end
        end
    end
    local function request_focus(id,kind,key,request)
        if not current(id) then return false,"Project unavailable" end
        if api.chat.status().generating then return false,"generating" end
        key=tostring(key)
        if not can_focus(kind,key) or type(request)~="string" or #request>2048 or not request:find("%S") then
            return false,"Invalid field value"
        end
        local p=get(id)
        if not p or kind~=M.kind(p) and kind~="lore" or kind=="lore" and (type(p.lore)~="table" or not p.lore[key]) then return false,"The draft has changed" end
        local opened,why=S.open(id)
        if not opened then return false,why end
        local focus={id=id,kind=kind,key=key,request=request}
        pending_focus=focus
        local before=api.chat.count()
        local ok,sent,reason=pcall(api.chat.send,request)
        pending_focus=nil
        if not ok then return false,"Could not complete this action" end
        if sent and current(id) then
            local msgs=api.chat.messages(before+1,1)
            local m=msgs and msgs[1]
            if m and m.id and m.role=="user" and m.content==request then api.chat.set_message_data(m.id,"focus",focus) end
        end
        return sent,reason
    end
    local function transport(p)
        local mode=p.opts.method
        if mode=="manual" then return "manual" end
        local c=api.connections.current()
        if mode~="text" and c and c.tools_enabled then return "tools" end
        return "text"
    end
    local function tool_schema()
        return {type="object",required={"kind"},properties={
            kind={type="string",enum={"card","lore","persona"}},field={type="string",description="A supported card field, or name/description for a persona"},
            value={description="A string, or a list of strings for alternate_greetings",
                anyOf={{type="string"},{type="array",items={type="string"}}}},
            uid={type="integer",description="Only for an existing draft lore entry"},
            title={type="string"},keys={type="array",items={type="string"}},content={type="string"},
        }}
    end
    local function instructions(ctx)
        local p=get(ctx.id or ctx.session_id)
        if not p then return "You are a collaborative character editor. Ask what character the writer wants to build." end
        local g=P.globals()
        local out={
            P.render("author",p,g),
            "Editing actions are suggestions. Only the writer can apply suggestions and save the draft to the Library. Never claim you have saved it.",
            P.render(p.opts.workflow=="quick" and "quick" or "guided",p,g),
            P.render((p.opts.format=="profile" or p.opts.format=="mixed") and p.opts.format or "prose",p,g).." Answer in "..tostring(p.opts.language and p.opts.language~="" and p.opts.language or "the writer's language")..".",
        }
        if M.kind(p)=="persona" then out[#out+1]="This project is a player Persona, not an AI character. Help the writer describe who they play: their name and an optional description. Leave their choices open. Do not write greetings or a companion card." end
        local preset=P.preset(p.opts.preset)
        if preset.text then out[#out+1]="Writing preset: "..preset.text end
        if p.opts.instructions and p.opts.instructions~="" then out[#out+1]="Writer's directions: "..p.opts.instructions end
        if p.brief~="" then out[#out+1]="Project brief: "..p.brief end
        if type(p.reference)=="table" then out[#out+1]="Selected Lorebook excerpt (reference material):\n"..p.reference.text end
        local focus=focus_for(ctx)
        local context,base=draft_context(p,focus,false)
        out[#out+1]="Current editable draft (reference material):\n"..context
        local mode=transport(p)
        if ctx.trigger then prepared={id=ctx.id,base=base,mode=mode} end
        local names={}
        for _,f in ipairs(M.fields_for(p)) do if base[f[1]] then names[#names+1]=f[1] end end
        if M.kind(p)=="persona" and mode~="manual" then
            out[#out+1]="Editable persona fields in this turn: "..(#names>0 and table.concat(names,", ") or "none")..". Use kind persona exclusively."
        elseif mode~="manual" then out[#out+1]="Editable card fields in this turn: "..(#names>0 and table.concat(names,", ") or "none")..
            ". alternate_greetings is a list of strings. For lore, provide a title, one or more trigger keys, and concise content." end
        if mode~="manual" then
            out[#out+1]="When the writer asks to create or revise an editable field and you have a concrete replacement, YOU stage the complete proposed value for review. The Studio can stage changes. The writer approves them in Review proposals, then separately saves to the Library. Never tell the writer to copy and paste an editable value by hand. Ask a clarifying question if necessary; do not stage a proposal merely for brainstorming."
            if mode=="tools" then
                out[#out+1]="Use the proposal tool for concrete edits; speak in normal prose otherwise. If the tool is unavailable or you cannot call it, emit the exact fenced proposal JSON fallback below instead. Do not emit a duplicate proposal block after the tool confirms it was staged."
            end
        end
        if mode~="manual" and focus then
            local example
            if focus.kind=="lore" then example='{"kind":"lore","uid":'..focus.key..',"title":"...","keys":["..."],"content":"..."}'
            else example='{"kind":"'..M.kind(p)..'","field":"'..focus.key..'","value":'..
                (focus.key=="alternate_greetings" and '["..."]' or '"..."')..'}' end
            out[#out+1]="When using the text fallback for an edit within scope, end your reply with one fenced proposal JSON object using the following shape:\n```proposal\n"..example.."\n```"
        elseif mode~="manual" and M.kind(p)=="persona" then
            out[#out+1]='When using the text fallback for a concrete edit, end your reply with one fenced proposal JSON object. Example:\n```proposal\n{"kind":"persona","field":"description","value":"I inventory the lost books of the harbor."}\n```'
        elseif mode~="manual" then out[#out+1]=[[When using the text fallback for a concrete edit, end your reply with one fenced proposal JSON object. Example:
```proposal
{"kind":"card","field":"first_mes","value":"The locksmith sets a second key on the table."}
```
For lore use {"kind":"lore","title":"...","keys":["..."],"content":"..."}. The writer may accept, edit or reject it.]]
        else out[#out+1]="Give advice only; the writer edits the draft by hand. Proposals are disabled in this project." end
        return table.concat(out,"\n\n")
    end
    S.register{id="author",title=api.t("Character Studio"),instructions=instructions}
    S.register{id="playtest",title=api.t("Character playtest"),instructions=function(ctx)
        local snap=S.get_data(ctx.id or ctx.session_id,"sample",{})
        -- A test conversation keeps its original role, even when Studio or its
        -- source project changes. Legacy snapshots predate editable templates.
        return (snap.role or "This is a test conversation with the following fictional character. Speak as that character, not as an editor.").." "..
            "Do not claim to save or change the character.\n"..draft_context({card=snap.card or {}},nil,true)
    end}
    api.events.on("generation.started",function(e)
        local sess=current()
        local p=sess and get(sess.id)
        local snapshot=p and prepared and prepared.id==sess.id and prepared
        local base=snapshot and snapshot.base
        if p and not base then base=select(2,draft_context(p,nil,false)) end
        local mode=p and (snapshot and snapshot.mode or transport(p))
        local prior=e.kind=="continue" and e.message_id and api.chat.message(e.message_id)
        prepared=nil
        running=p and {session=sess.id,generation=e.generation_id,path=e.path,items={},base=base,mode=mode,
            prior=prior and prior.content or nil} or nil
    end)
    api.tools.register{name="propose",description="Offer a card field, Persona field or lore entry for review. Never writes to the Library.",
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
            if running.mode~="tools" then return "Proposals via tools are unavailable for this turn." end
            if not d then return "Proposal not accepted: invalid field, unchanged value or size limit. Use the correct kind and a complete changed field value." end
            if not in_base(running.base,d) then return "Proposal not accepted: the source field was incomplete or changed. Ask the writer to use Writing help on that field." end
            if #running.items>=4 then return "Proposal not accepted: turn limit reached. Finish this reply and let the writer review the staged items." end
            running.items[#running.items+1]=d
            return "Suggestion staged for review when this reply finishes. The writer can approve it in Review proposals; no copying is needed. The draft has not changed."
        end}
    api.events.on("generation.finished",function(e)
        local turn=running
        if not turn or e.generation_id~=turn.generation or e.path~=turn.path then return end
        running=nil
        if not (e.status=="done" and e.message_id and current(turn.session)) then return end
        local p=get(turn.session);local m=api.chat.message(e.message_id)
        if not p or not m or m.role~="assistant" then return end
        local source={message=m.id,swipe=m.swipe_id or 1,fingerprint=M.fingerprint(m.content or "")}
        local text_item,first,last,bad_block
        if turn.mode~="manual" then
            local content=m.content or ""
            local offset=0
            if type(turn.prior)=="string" then
                -- When a continuation cannot be separated from its old text,
                -- don't re-interpret an earlier proposed change.
                offset=content:sub(1,#turn.prior)==turn.prior and #turn.prior or #content
            end
            local suffix=content:sub(offset+1)
            local args,lo,hi=M.parse(suffix,api.json and api.json.decode)
            local d=args and M.proposal(p,args)
            if d and in_base(turn.base,d) and #turn.items<4 then
                text_item=d;first,last=offset+lo,offset+hi
                turn.items[#turn.items+1]=d
            elseif suffix:find("```proposal",1,true) or args and type(args.kind)=="string" then bad_block=true end
        end
        local changed,accepted_text=false,false
        for _,d in ipairs(turn.items) do
            local queued=M.queue(p,d,source)
            changed=queued or changed
            if d==text_item then accepted_text=queued end
        end
        if changed then
            if put(turn.session,p) then
                if accepted_text then
                    local marks=api.chat.message_data(m.id,"reviewed_block")
                    if type(marks)~="table" then marks={} end
                    marks[tostring(source.swipe)]={fingerprint=source.fingerprint,first=first,last=last}
                    api.chat.set_message_data(m.id,"reviewed_block",marks)
                end
                api.ui.toast(api.t("Review this suggestion in Menu → Review."))
            end
        elseif #turn.items>0 and #p.pending>=12 then
            api.ui.toast(api.t("Review pending proposals first"))
        elseif bad_block then
            api.ui.toast(api.t("Could not stage this proposal. Try again or use Writing help."))
        end
    end)
    -- Preserve the canonical transcript (and reveal malformed output). Hide
    -- only the exact block that this settled swipe successfully queued.
    api.hooks.add("display",function(ctx,text)
        local session=ctx.role=="assistant" and ctx.message_id and current()
        if not session then return text end
        -- Returning from a nested session restores the parent without a
        -- chat.opened event. A playtest keeps its parent's index; a different
        -- restored author project is indexed just once on identity change.
        if session.id~=owner then track(session.id,get(session.id)) end
        local swipe=ctx.swipe_id or 1
        local pending=session.id==owner and sources[ctx.message_id] and sources[ctx.message_id][swipe]
        local marks=api.chat.message_data(ctx.message_id,"reviewed_block")
        local mark=type(marks)=="table" and marks[tostring(swipe)]
        if not mark and not pending then return text end
        local fingerprint=M.fingerprint(text)
        local prose
        if type(mark)=="table" and mark.fingerprint==fingerprint and type(mark.first)=="number"
            and type(mark.last)=="number" and mark.first>=1 and mark.last>=mark.first and mark.last<=#text then
            prose=(text:sub(1,mark.first-1):gsub("%s+$","").."\n"..text:sub(mark.last+1):gsub("^%s+","")):match("^%s*(.-)%s*$")
        elseif mark==fingerprint then -- Legacy suffix marker.
            prose=text:match("^(.-)%s*```proposal%s*\n.-\n```%s*$")
        end
        if pending==fingerprint then
            local body=prose or text
            return (body~="" and body.."\n\n" or "")..api.t("Review this suggestion in Menu → Review.")
        end
        if prose=="" then return api.t("Suggestion reviewed") end
        return prose or text
    end)
    return {current=current,track=track,instructions=instructions,can_focus=can_focus,request_focus=request_focus,source_ok=function(id,d)
        local s=current(id)
        local m=s and d.source and api.chat.message(d.source.message)
        return m and (m.swipe_id or 1)==d.source.swipe and M.fingerprint(m.content or "")==d.source.fingerprint
    end}
end
