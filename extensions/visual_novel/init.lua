-- An external API v3 consumer. No private KOTavern modules or storage.
return function(api)
    local ui, t = api.ui, api.t
    local Assets = assert(api.load("assets"))
    local Stage = assert(api.load("stage"))
    local opts, classifier, classifier_epoch = {}, nil, 0
    local gallery, hidden, choice_open, choice_page, last_chunks = nil, false, false, 1, 1
    local function preference(k, default) return api.store.chat.get(k,default) end
    local function read_options()
        opts = {
            scale=preference("sprite_scale",100), matte=preference("matte",0),
            matte_axis=preference("matte_axis","horizontal"), matte_color=preference("matte_color","ink"),
            focus=preference("focus",true),
            persona_visible=preference("persona_visible",true), auto_hide=preference("auto_hide",false),
            nvl=preference("nvl",false),
            card_fallback=preference("card_fallback",true), fallback=preference("fallback","neutral"),
            default_background=preference("default_background",""),
            classifier=preference("classifier","tools"), classify_persona=preference("classify_persona",false),
            stage_tone=preference("stage_tone","soft"),
            reroll=preference("reroll",false),
        }
    end
    local path, resources, card
    local cursor, page_index, busy, pending = 1, 1, false, nil
    local scene_cache, page_cache, empty_through = nil, nil, 0

    local function current()
        return path ~= nil and api.chat.path() == path
    end

    local function read(index,display)
        return api.chat.messages(index,1,display and api.has("chat.display_text") and {display=true} or nil)[1]
    end

    local function variant(msg)
        if not msg or not msg.id then return nil end
        local extra = msg.extra
        local record = type(extra) == "table" and type(extra.extensions) == "table"
            and extra.extensions[api.id]
        local states = type(record) == "table" and record.stage
        local value = type(states) == "table" and states[tostring(msg.swipe_id or 1)]
        if type(value) == "table" and value.source == msg.content then return value end
    end

    local function invalidate_scene()
        scene_cache, page_cache, empty_through = nil, nil, 0
    end

    local function scene_at(index)
        if scene_cache and scene_cache.index == index then return scene_cache.value end
        local requested = index
        -- Search backward in bounded batches, never copy the whole chat to draw
        -- a line. Ignore states that belong to edited/switched swipes.
        while index > empty_through do
            local first = math.max(1, index - 31)
            local batch = api.chat.messages(first, index - first + 1)
            for i = #batch, 1, -1 do
                local state = variant(batch[i])
                if state then
                    scene_cache = {index=requested,value=state}
                    return state
                end
            end
            index = first - 1
        end
        empty_through = math.max(empty_through, requested)
        scene_cache = {index=requested,value={}}
        return scene_cache.value
    end

    local function reload()
        if current() then ui.reload() end
    end

    local function cancel_classifier()
        classifier_epoch = classifier_epoch + 1
        if classifier then api.cancel(classifier);classifier=nil end
    end

    local function enter(chat_path)
        path = chat_path
        invalidate_scene()
        card = api.chat.character() or {}
        resources = Assets.scan(api, card)
        read_options()
        gallery, hidden, choice_open, choice_page = nil, false, false, 1
        cursor = math.max(1, api.chat.count())
        page_index, busy, pending = 1, false, nil
        api.screens.open("stage")
    end

    local function leave()
        cancel_classifier()
        gallery, hidden, choice_open = nil, false, false
        path, resources, card, pending = nil, nil, nil, nil
        busy = false
        invalidate_scene()
    end

    api.modes.register{
        id = "vn", title = "Visual Novel",
        open = enter,
        changed = function()
            if not current() then return end
            invalidate_scene()
            cursor = math.max(1, math.min(cursor, api.chat.count()))
        end,
        close = leave,
    }

    -- Tools can be advertised outside this mode by the host's v3 registry.
    -- Reject every such call, and all stale/out-of-context calls.
    local function stage(ctx)
        if not current() or not pending or not busy or not ctx or ctx.path ~= path then return nil end
        return pending
    end

    api.tools.register{
        name = "set_expression",
        available=function(ctx)return current() and ctx.mode==api.id..".vn" and opts.classifier=="tools" and #resources.expression_ids>0 end,
        description = "Select an existing character expression in Visual Novel mode. Use the available ids from the story context.",
        parameters = {type="object",properties={id={type="string"}},required={"id"}},
        run = function(args, ctx)
            local state = stage(ctx)
            if not state then return "Error: Visual Novel is not active" end
            if opts.classifier ~= "tools" then return "Error: expression tool is not enabled" end
            if not Assets.known(resources.expressions,resources.expression_ids,args.id) then return "Error: unknown expression" end
            state.expression = args.id
            state.variant = opts.reroll and math.random(1, 10000) or 1
            return "Expression selected"
        end,
    }
    api.tools.register{
        name = "set_persona_expression",
        available=function(ctx)return current() and ctx.mode==api.id..".vn" and opts.classifier=="tools" and #resources.persona_ids>0 end,
        description = "Select an existing optional user persona sprite expression.",
        parameters = {type="object",properties={id={type="string"}},required={"id"}},
        run = function(args, ctx)
            local state = stage(ctx)
            if not state then return "Error: Visual Novel is not active" end
            if opts.classifier ~= "tools" or not Assets.known(resources.persona,resources.persona_ids,args.id) then return "Error: unknown persona expression" end
            state.persona_expression=args.id
            return "Persona expression selected"
        end,
    }
    api.tools.register{
        name = "set_background",
        available=function(ctx)return current() and ctx.mode==api.id..".vn" and #resources.background_ids>0 end,
        description = "Select an existing Visual Novel background using an available id.",
        parameters = {type="object",properties={id={type="string"}},required={"id"}},
        run = function(args, ctx)
            local state = stage(ctx)
            if not state then return "Error: Visual Novel is not active" end
            if type(args.id) ~= "string" or not resources.backgrounds[args.id] then return "Error: unknown background" end
            state.background = args.id
            return "Background selected"
        end,
    }
    api.tools.register{
        name = "present_choices",
        available=function(ctx)return current() and ctx.mode==api.id..".vn" end,
        description = "Offer up to four short alternative user replies. Do not decide or send for the user.",
        parameters = {type="object",properties={choices={type="array",items={type="string"},minItems=1,maxItems=4}},required={"choices"}},
        run = function(args, ctx)
            local state = stage(ctx)
            if not state then return "Error: Visual Novel is not active" end
            if type(args.choices) ~= "table" or #args.choices < 1 or #args.choices > 4 then return "Error: expected 1 to 4 choices" end
            local out, seen = {}, {}
            for _, choice in ipairs(args.choices) do
                if type(choice) ~= "string" or #choice > 320 or not choice:find("%S") or seen[choice] then
                    return "Error: choices must be nonempty, distinct and short"
                end
                seen[choice] = true
                out[#out+1] = choice
            end
            state.choices = out
            return "Choices prepared; wait for the user"
        end,
    }

    api.hooks.add("prompt.build", function(ctx, prompt)
        if not current() or ctx.path ~= path then return end
        local connection = api.chat.connection()
        if not connection or connection.function_calling ~= "on" then return end
        -- The host decides whether the provider can actually offer tools.
        -- No extra model requests or automatic sentiment classification.
        local function list(ids) return #ids > 0 and table.concat(ids, ", ") or "none" end
        prompt.blocks[#prompt.blocks+1] = {position="prompt",text=
            "Optional Visual Novel tools, only if available in this request. Use them sparingly; keep the usual conversational reply. " ..
            "Expression ids: " .. list(opts.classifier=="tools" and Assets.available(resources.expressions,resources.expression_ids) or {}) ..
            ". Persona expression ids: " .. list(opts.classifier=="tools" and Assets.available(resources.persona,resources.persona_ids) or {}) ..
            ". Background ids: " .. list(resources.background_ids) .. ". Choices are optional; never send them on the user's behalf."}
    end)

    api.events.on("generation.started", function(e)
        if not current() or e.path ~= path or e.kind == "impersonate" then return end
        cancel_classifier()
        choice_open, gallery = false, nil
        invalidate_scene()
        local previous = scene_at(api.chat.count())
        pending = {expression=previous.expression, background=previous.background or opts.default_background,
            persona_expression=previous.persona_expression,variant=previous.variant}
        busy, cursor, page_index = true, math.max(1, api.chat.count()), 1
        reload()
    end)
    local function save_state(msg,state)
        if not msg or not msg.id or type(msg.content)~="string" then return false end
        local variants=api.chat.message_data(msg.id,"stage") or {}
        if type(variants)~="table" then variants={} end
        state.source=msg.content
        variants[tostring(msg.swipe_id or 1)]=state
        invalidate_scene()
        return api.chat.set_message_data(msg.id,"stage",variants)
    end

    -- Opt-in Main API classifier (one request per completed assistant message).
    -- No local neural model or implicit additional requests in default mode.
    local function classify(msg)
        if opts.classifier~="llm" or #resources.expression_ids==0 then return end
        cancel_classifier()
        local epoch, owner = classifier_epoch, path
        local id, source, swipe = msg.id,msg.content,msg.swipe_id
        local ids=Assets.available(resources.expressions,resources.expression_ids)
        local function slice_at(i,finish)
            while i<=#source and source:byte(i)>=128 and source:byte(i)<192 do i=i+1 end
            while finish<#source and source:byte(finish+1)>=128 and source:byte(finish+1)<192 do finish=finish-1 end
            return source:sub(i,finish)
        end
        local sample=#source<=1800 and source or (slice_at(1,900).."\n…\n"..slice_at(#source-899,#source))
        local user=opts.classify_persona and #resources.persona_ids>0 and read(api.chat.count()-1)
        if not user or user.role~="user" or type(user.content)~="string" then user=nil end
        local persona_ids=user and Assets.available(resources.persona,resources.persona_ids) or {}
        local classifier_rule="Choose exactly one expression identifier for the character's emotion. Output just the identifier, no punctuation. Available: "..table.concat(ids,", ")
        if user then
            classifier_rule="Choose one character expression from "..table.concat(ids,", ")..
                " and one user persona expression from "..table.concat(persona_ids,", ")..
                ". Output exactly character_id|persona_id, no other text."
            -- The user entry is only used by this optional classifier. Keep
            -- UTF-8 intact and bounded, and validate its identity on return.
            local text=user.content
            if #text>900 then
                local start=#text-899
                while text:byte(start)>=128 and text:byte(start)<192 do start=start+1 end
                text=text:sub(start)
            end
            sample="Assistant: "..sample.."\nUser: "..text
        end
        local instruction=preference("classifier_prompt","")
        if type(instruction)~="string" then instruction="" end
        if #instruction>1000 then
            local ending=1000
            while instruction:byte(ending+1)>=128 and instruction:byte(ending+1)<192 do ending=ending-1 end
            instruction=instruction:sub(1,ending)
        end
        local connection_id=api.has("connections") and preference("classifier_connection","") or ""
        classifier=api.generate{
            name="classify_expression",connection_id=connection_id~="" and connection_id or nil,
            messages={
                {role="system",content=classifier_rule.."\n"..instruction},
                {role="user",content=sample},
            },
            opts={max_tokens=24},
            on_done=function(result)
                if epoch~=classifier_epoch then return end
                classifier=nil
                if not current() or owner~=path or busy or opts.classifier~="llm" then return end
                local latest=read(api.chat.count())
                if not latest or latest.id~=id or latest.content~=source or latest.swipe_id~=swipe then return end
                if type(result)~="string" then return end
                local chosen,persona_chosen
                if user then
                    local now=read(api.chat.count()-1)
                    if not now or now.id~=user.id or now.content~=user.content or now.swipe_id~=user.swipe_id then return end
                    chosen,persona_chosen=result:match("^%s*([%w_.%-]+)%s*|%s*([%w_.%-]+)%s*$")
                    if not Assets.known(resources.persona,resources.persona_ids,persona_chosen) then return end
                else chosen=result:match("^%s*([%w_.%-]+)%s*$") end
                if not Assets.known(resources.expressions,resources.expression_ids,chosen) then return end
                local state=variant(latest) or {}
                state.expression=chosen
                if persona_chosen then state.persona_expression=persona_chosen end
                state.variant=opts.reroll and math.random(1,10000) or 1
                save_state(latest,state)
                reload()
            end,
            on_error=function() if epoch==classifier_epoch then classifier=nil end end,
            on_cancel=function() if epoch==classifier_epoch then classifier=nil end end,
        }
    end
    api.events.on("app.suspend",cancel_classifier)

    -- No continuous repaint during token streaming. The host's lifecycle
    -- event settles the staged visual changes only after the reply persists.
    api.events.on("generation.finished", function(e)
        if not current() or e.path ~= path then return end
        local state = pending
        pending, busy = nil, false
        invalidate_scene()
        if state and e.status == "done" and e.kind ~= "impersonate" then
            local msg = api.has("generation.identity") and e.message_id and api.chat.message(e.message_id) or read(api.chat.count())
            if msg and msg.role == "assistant" and msg.id and type(msg.content) == "string" then
                if save_state(msg,state) then classify(msg)
                else ui.toast(t("Could not save visual state.")) end
            end
        end
        cursor, page_index = math.max(1, api.chat.count()), 1
        reload()
    end)

    local function send(text)
        if busy or not current() or type(text) ~= "string" or not text:find("%S") then return end
        choice_open = false
        local draft = api.chat.draft(path)
        local ok, reason = api.chat.send(text)
        if not ok and reason ~= "translating" then
            local old = api.chat.draft(path)
            if old == "" then api.chat.set_draft(text, path, old) end
            ui.toast(t("Message not sent. Check connection or return to List."))
        end
        if ok then
            if draft == text then api.chat.set_draft(nil, path, draft) end
            cursor, page_index = math.max(1, api.chat.count()), 1
        end
        reload()
    end

    local function compose()
        if busy or not current() then return end
        local owner = path
        local initial = api.chat.draft(path)
        ui.input(t("Your reply"), initial, "", t("Send"), function(text)
            if not current() or path ~= owner or api.chat.draft(path) ~= initial then return end
            if initial ~= "" and text ~= initial then
                if not api.chat.set_draft(text, path, initial) then return end
            end
            send(text)
        end, true)
    end

    local function choice_values()
        local last = read(api.chat.count())
        local state = last and last.role == "assistant" and variant(last)
        if not state or type(state.choices)~="table" then return {},last end
        return state.choices,last
    end

    local function choices()
        if not current() or busy then return end
        local values=choice_values()
        if #values==0 then compose();return end
        choice_open, choice_page = true,1
        reload()
    end

    local function choose(reply,msg)
        local now=read(api.chat.count())
        if current() and now and msg and now.id==msg.id and now.content==msg.content and now.swipe_id==msg.swipe_id then
            send(reply)
        else
            choice_open=false;reload()
        end
    end

    -- The public canvas has no text metrics. Wrap using conservative advance
    -- bounds (including wide CJK glyphs) and explicit line breaks. This trades
    -- denser pages for avoiding invisible overflow at large host font sizes.
    local function char_width(char)
        if #char > 1 then return 40 end
        if char == " " then return 12 end
        if char:match("[MW@%%]") then return 36 end
        if char:match([=[[ilIjtfr.,:;!'"|]]=]) then return 13 end
        if char:match("[A-Z]") then return 25 end
        return 21
    end

    local function pages(text, width, height, combine, painter)
        if painter and painter.paginate then
            local result={}
            for paragraph in (tostring(text or "").."\n"):gmatch("(.-)\n") do
                if paragraph:find("%S") then
                    local narration=paragraph:match("^%s*%*(.-)%*%s*$")
                    local role=narration and "quote" or "serif"
                    local parts=painter.paginate(narration or paragraph,width,height,role)
                    if not parts then result=nil;break end
                    for _,part in ipairs(parts) do
                        local previous=result[#result]
                        local combined=previous and previous.text.."\n\n"..part
                        local measure=combine and previous and previous.narration==(narration~=nil)
                            and painter.measure(combined,width,role)
                        if measure and measure.height<=height then previous.text=combined
                        else result[#result+1]={text=part,narration=narration~=nil}end
                    end
                end
            end
            if result then if #result==0 then result[1]={text=""}end;return result end
        end
        local result = {}
        local max_lines = math.max(1, math.floor(height / 54))
        for paragraph in (tostring(text or "") .. "\n"):gmatch("(.-)\n") do
            if paragraph:find("%S") then
                local narration = paragraph:match("^%s*%*(.-)%*%s*$")
                local lines, line, used = {}, {}, 0
                local function flush_line()
                    if #line > 0 then lines[#lines+1] = table.concat(line) end
                    line, used = {}, 0
                end
                for word in (narration or paragraph):gmatch("%S+") do
                    local chars, advance = {}, 0
                    for char in word:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
                        chars[#chars+1] = char
                        advance = advance + char_width(char)
                    end
                    if used > 0 and used + 12 + advance > width then flush_line() end
                    if used > 0 then line[#line+1] = " "; used=used+12 end
                    for _, char in ipairs(chars) do
                        local cw = char_width(char)
                        if used > 0 and used+cw>width then flush_line() end
                        line[#line+1] = char
                        used = used+cw
                    end
                end
                flush_line()
                for i=1,#lines,max_lines do
                    result[#result+1] = {text=table.concat(lines,"\n",i,math.min(#lines,i+max_lines-1)),narration=narration~=nil}
                end
            end
        end
        if #result==0 then result[1]={text=""} end
        if combine then
            local merged={}
            local function lines(v) local _,n=v:gsub("\n","");return n+1 end
            for _,part in ipairs(result) do
                local prev=merged[#merged]
                if prev and prev.narration==part.narration and lines(prev.text)+1+lines(part.text)<=max_lines then
                    prev.text=prev.text.."\n\n"..part.text
                else merged[#merged+1]=part end
            end
            return merged
        end
        return result
    end

    for _, event in ipairs({"message.added","message.changed","message.swiped","message.deleted"}) do
        api.events.on(event,function(e)
            if current() and e.path == path then invalidate_scene() end
        end)
    end

    local function history(last)
        if not current() then return end
        local n=api.chat.count()
        last=math.max(1,math.min(last or n,n))
        local first=math.max(1,last-7)
        local messages=api.chat.messages(first,last-first+1,api.has("chat.display_text") and {display=true} or nil)
        local actions={}
        for i=#messages,1,-1 do
            local index=first+i-1
            local msg=messages[i]
            local name=msg.name or (msg.role=="user" and t("You") or card.name or t("Story"))
            actions[#actions+1]={label=tostring(index).." · "..name,
                sublabel=tostring(msg.display_text or msg.content or ""):gsub("%s+"," "),on_tap=function()
                    cursor,page_index=index,1;choice_open=false;reload()
                end}
        end
        if first>1 then actions[#actions+1]={label=t("Older messages"),on_tap=function()history(first-1)end}end
        if last<n then actions[#actions+1]={label=t("Newer messages"),on_tap=function()history(last+8)end}end
        actions[#actions+1]={label=t("Latest message"),on_tap=function()cursor,page_index=math.max(1,n),1;choice_open=false;reload()end}
        ui.sheet{title=t("History"),actions=actions}
    end

    local function change(k,v)
        if not current() then return end
        if (k=="sprite_folder" or k=="persona_folder") and v~="" and not Assets.valid_pack(v) then
            ui.toast(t("Invalid sprite folder."));return
        end
        if k=="classifier" or k=="classify_persona" or k=="classifier_prompt" or k=="classifier_connection" or
            k=="sprite_folder" or k=="persona_folder" or k=="expression_names" then cancel_classifier() end
        if api.store.chat.set(k,v) then
            read_options()
            if k=="sprite_folder" or k=="persona_folder" or k=="expression_names" or k=="background_names" then
                resources=Assets.scan(api,card)
            end
            invalidate_scene()
            reload()
        end
    end
    local function select_image(kind,id)
        if busy or not current() then return end
        cancel_classifier()
        local msg=read(cursor)
        if not msg then
            if kind=="background" then change("default_background",id)
            elseif kind=="expression" then change("fallback",id) end
            gallery=nil;reload();return
        end
        local old=scene_at(cursor)
        local state={expression=old.expression,background=old.background,
            persona_expression=old.persona_expression,variant=old.variant}
        local own=variant(msg)
        state.choices=own and own.choices
        state[kind]=id
        if kind=="expression" then state.variant=1 end
        if not save_state(msg,state) then ui.toast(t("Could not save visual state.")) end
        gallery=nil
        reload()
    end

    local function open_gallery(kind)
        gallery={kind=kind,page=1,query=""};choice_open=false;hidden=false;reload()
    end

    local function command(name,msg)
        if not api.has("chat.commands") then return false end
        local ok,reason=api.chat.run(name,{path=path,message_id=msg and msg.id})
        if not ok then ui.toast(reason or t("Message not sent. Check connection or return to List.")) end
        return ok
    end
    local function conversation_actions()
        if not current() or not api.has("chat.commands") then return end
        local msg=read(cursor)
        local actions={}
        for _,entry in ipairs(api.chat.commands(msg and msg.id)) do
            if entry.enabled then
                local name=entry.id
                actions[#actions+1]={label=entry.label,on_tap=function()command(name,msg)end}
            end
        end
        ui.sheet{title=t("Conversation actions"),actions=actions}
    end

    local function settings()
        local owner=path
        local function field(k,title,initial)
            ui.input(t(title),preference(k,initial),"",t("Save"),function(value)
                if current() and owner==path then change(k,value) end
            end,false)
        end
        local function toggle(k,label)
            return {label=t(label)..": "..t(opts[k] and "On" or "Off"),on_tap=function()
                change(k,not opts[k])
            end}
        end
        local function numeric(k,label,lo,hi,step)
            return {label=t(label)..": "..tostring(opts[k]).."%",on_tap=function()
                ui.number{title=t(label),value=opts[k],min=lo,max=hi,step=step,unit="%",callback=function(v)
                    if current() and owner==path then change(k,v) end
                end}
            end}
        end
        local function graphics()
            ui.sheet{title=t("Stage settings"),actions={
                {label=t("Sprite scale")..": "..opts.scale.."%",on_tap=function()
                    ui.number{title=t("Sprite scale"),value=opts.scale,min=50,max=150,step=10,unit="%",callback=function(v)
                        if current() and owner==path then change("sprite_scale",v) end
                    end}
                end},
                numeric("matte","Letterbox",0,15,5),
                {label=t("Letterbox tone"),on_tap=function()
                    ui.sheet{title=t("Letterbox tone"),actions={
                        {label=t("Dark"),on_tap=function()change("matte_color","ink")end},
                        {label=t("Gray"),on_tap=function()change("matte_color","soft")end},
                        {label=t("Light"),on_tap=function()change("matte_color","paper")end},
                    }}
                end},
                {label=t("Letterbox direction")..": "..t(opts.matte_axis=="vertical" and "Vertical" or "Horizontal"),on_tap=function()
                    change("matte_axis",opts.matte_axis=="vertical" and "horizontal" or "vertical")
                end},
                toggle("focus","Speaker focus"),toggle("persona_visible","Show persona"),toggle("auto_hide","Hide inactive persona"),
                toggle("nvl","NVL reading"),toggle("card_fallback","Use card portrait"),toggle("reroll","Vary expression sprites"),
                {label=t("Stage tone"),on_tap=function()
                    ui.sheet{title=t("Stage tone"),actions={
                        {label=t("Light"),on_tap=function()change("stage_tone","paper")end},
                        {label=t("Gray"),on_tap=function()change("stage_tone","soft")end},
                        {label=t("Dark"),on_tap=function()change("stage_tone","ink")end},
                    }}
                end},
            }}
        end
        local function costume()
            local actions={}
            local seen={}
            for pack in tostring(preference("costumes","")):gmatch("[^,;]+") do
                pack=pack:match("^%s*(.-)%s*$")
                if pack~="" and not seen[pack] and #actions<24 then
                    seen[pack]=true
                    local value=pack
                    actions[#actions+1]={label=value,on_tap=function()change("sprite_folder",value)end}
                end
            end
            actions[#actions+1]={label=t("Costume folders"),on_tap=function()field("costumes","Costume folders","")end}
            ui.sheet{title=t("Costumes"),actions=actions}
        end
        local function import_resources(directory,archive)
            api.resources.import{directory=directory,archive=archive,on_done=function(entry,err)
                if not entry then ui.toast(err);return end
                resources=Assets.scan(api,card);reload()
                ui.toast(t("Resources imported."))
            end}
        end
        local function packs()
            local actions={
                {label=t("Sprite folder"),on_tap=function()field("sprite_folder","Sprite folder",card.name or "")end},
                {label=t("Persona folder"),on_tap=function()field("persona_folder","Persona folder","")end},
                {label=t("Costumes"),on_tap=costume},
                {label=t("Extra expression ids"),on_tap=function()field("expression_names","Extra expression ids","")end},
                {label=t("Background ids"),on_tap=function()field("background_names","Background ids","")end},
                {label=t("Fallback expression"),on_tap=function()field("fallback","Fallback expression","neutral")end},
                {label=t("Default background"),on_tap=function()field("default_background","Default background","")end},
                {label=t("Reload images"),on_tap=function()resources=Assets.scan(api,card);reload()end},
            }
            if api.has("resources") then
                actions[#actions+1]={label=t("Import sprite"),on_tap=function()
                    import_resources("sprites/"..preference("sprite_folder",card.name or ""),false)
                end}
                actions[#actions+1]={label=t("Import background"),on_tap=function()import_resources("backgrounds",false)end}
                actions[#actions+1]={label=t("Import sprite pack (ZIP)"),on_tap=function()
                    ui.input(t("New sprite folder"),"","",t("Save"),function(name)
                        if current() and owner==path and Assets.valid_pack(name) then import_resources("sprites/"..name,true)end
                    end,false)
                end}
            end
            ui.sheet{title=t("Sprite packs"),actions=actions}
        end
        local function classifier_connection()
            local actions={{label=t("Current connection"),on_tap=function()change("classifier_connection","")end}}
            for _,conn in ipairs(api.connections.list()) do
                local key=conn.id
                if key then actions[#actions+1]={label=conn.name or conn.model_id or key,on_tap=function()change("classifier_connection",key)end}end
            end
            ui.sheet{title=t("Classifier connection"),actions=actions}
        end
        local function classifier_settings()
            local actions={
                {label=t("Model tools"),on_tap=function()change("classifier","tools")end},
                {label=t("Manual"),on_tap=function()change("classifier","manual")end},
                {label=t("Main API classifier (extra request)"),on_tap=function()change("classifier","llm")end},
                toggle("classify_persona","Classify Persona too"),
                {label=t("Classifier instructions"),on_tap=function()field("classifier_prompt","Classifier instructions","")end},
            }
            if api.has("connections") then actions[#actions+1]={label=t("Classifier connection"),on_tap=classifier_connection}end
            ui.sheet{title=t("Expression method"),actions=actions}
        end
        local actions={
            {label=t("Character expressions"),on_tap=function()open_gallery("expression")end},
            {label=t("Persona expressions"),on_tap=function()open_gallery("persona_expression")end},
            {label=t("Backgrounds"),on_tap=function()open_gallery("background")end},
            {label=t("Sprite packs"),on_tap=packs},
            {label=t("Stage settings"),on_tap=graphics},
            {label=t("Expression method"),on_tap=classifier_settings},
            {label=t("Hide dialogue"),on_tap=function()hidden=true;choice_open=false;reload()end},
            {label=t("Return to native interface"),on_tap=function()ui.back()end},
        }
        if api.has("chat.commands") then actions[#actions+1]={label=t("Conversation actions"),on_tap=conversation_actions}end
        ui.sheet{title=t("Visual Novel"),actions=actions}
    end

    local function fit(p,img,x,y,w,h)
        local ix,iy,iw,ih=Stage.fit(img,x,y,w,h)
        return ix~=nil and p.image(img.path,ix,iy,iw,ih,api.has("ui.canvas.image") and {fit="contain"} or nil)
    end
    local function prev()
        if gallery then gallery=nil
        elseif choice_open then choice_open=false
        elseif hidden then hidden=false
        elseif page_index>1 then page_index=page_index-1
        elseif cursor>1 then cursor=cursor-1;page_index=100000 end
        reload()
    end

    local function paint_gallery(p)
        local kind=gallery.kind
        local bucket,ids=resources.expressions,resources.expression_ids
        if kind=="background" then bucket,ids=resources.backgrounds,resources.background_ids
        elseif kind=="persona_expression" then bucket,ids=resources.persona,resources.persona_ids end
        local query=gallery.query:lower()
        if query~="" then
            local filtered={}
            for _,id in ipairs(ids) do if id:lower():find(query,1,true) then filtered[#filtered+1]=id end end
            ids=filtered
        end
        local w,h=p.w,p.h
        local cols=w>h and 3 or 2
        local page_size=cols*2
        local total=math.max(1,math.ceil(#ids/page_size))
        gallery.page=math.min(gallery.page,total)
        local first=(gallery.page-1)*page_size+1
        p.rect(0,0,w,h,"paper")
        local search_w=math.min(140,math.floor(w*.28))
        p.text(t(kind=="background" and "Backgrounds" or kind=="persona_expression" and "Persona expressions" or "Character expressions"),16,12,w-search_w-38,"title")
        p.button(t("Search"),w-search_w-12,8,search_w,44,function()
            local owner,open_gallery=path,gallery
            ui.input(t("Search"),gallery.query,"",t("Search"),function(value)
                if current() and owner==path and gallery==open_gallery then gallery.query=value;gallery.page=1;reload() end
            end,false)
        end)
        local gap,top,bottom=12,60,64
        local cw=math.floor((w-gap*(cols+1))/cols)
        local ch=math.floor((h-top-bottom-gap*3)/2)
        for i=first,math.min(#ids,first+page_size-1) do
            local id=ids[i]
            local pos=i-first;local x=gap+(pos%cols)*(cw+gap);local y=top+gap+math.floor(pos/cols)*(ch+gap)
            p.rect(x,y,cw,ch,"soft")
            fit(p,bucket[id],x+6,y+6,cw-12,ch-50)
            p.rect(x,y+ch-42,cw,42,"paper")
            local selected=scene_at(cursor)[kind]==id
            p.frame(x,y,cw,ch,selected and "ink" or "muted")
            if selected then p.frame(x+2,y+2,cw-4,ch-4,"ink") end
            p.text(id,x+5,y+ch-34,cw-10,"control_bold","center")
            p.tap(x,y,cw,ch,function()select_image(kind,id)end,"image:"..id)
        end
        if #ids==0 then p.paragraph(t("No images found. Configure a sprite pack first."),16,90,w-32,h-170,"serif") end
        local bw=math.floor((w-48)/3)
        p.button("‹",12,h-54,bw,44,function()gallery.page=math.max(1,gallery.page-1);reload()end)
        p.button(t("Back").." · "..gallery.page.."/"..total,24+bw,h-54,bw,44,function()gallery=nil;reload()end)
        p.button("›",36+bw*2,h-54,bw,44,function()gallery.page=math.min(total,gallery.page+1);reload()end)
    end

    local function paint_choices(p,g,values,msg)
        local dw=math.floor(g.w*.82)
        local dx=g.x+math.floor((g.w-dw)/2)
        -- One compact choice strip per readable text segment; no giant
        -- opaque sheet covering the stage. Long choices remain paginated.
        local cards={}
        for _,reply in ipairs(values) do
            local parts=pages(reply,math.max(40,dw-44),54,nil,p)
            for j,part in ipairs(parts) do
                cards[#cards+1]={reply=reply,text=part.text,part=j,total=#parts}
            end
        end
        local row=76
        for _,c in ipairs(cards) do if c.total>1 then row=90;break end end
        local per=math.max(1,math.floor((g.h-125)/row))
        local total=math.max(1,math.ceil(#cards/per))
        choice_page=math.max(1,math.min(choice_page,total))
        local first=(choice_page-1)*per+1
        local count=math.min(per,#cards-first+1)
        local panel_h=112+count*row
        local dy=g.y+g.h-panel_h-g.edge
        p.rect(dx,dy,dw,44,"paper");p.frame(dx,dy,dw,44,"ink")
        p.text(t("Choose a reply"),dx+10,dy+8,dw-20,"control_bold","center")
        for i=first,first+count-1 do
            local c=cards[i];local y=dy+50+(i-first)*row
            p.rect(dx,y,dw,row-8,"paper")
            p.frame(dx,y,dw,row-8,"ink")
            p.paragraph(c.text,dx+16,y+8,dw-32,50,"serif")
            if c.total>1 then
                p.text(c.part.."/"..c.total,dx+12,y+50,dw-24,"support","right")
            end
            p.tap(dx,y,dw,row-8,function()
                if c.part<c.total then
                    if math.ceil((i+1)/per)>choice_page then choice_page=choice_page+1;reload()end
                else choose(c.reply,msg) end
            end,"choice:"..i)
        end
        local bw=math.floor((dw-12)/3)
        local fy=dy+panel_h-50
        p.button("‹",dx,fy,bw,44,function()if choice_page>1 then choice_page=choice_page-1 else choice_open=false end;reload()end)
        p.button(t("Write"),dx+6+bw,fy,bw,44,compose,true)
        p.button(choice_page<total and "›" or t("Back"),dx+12+2*bw,fy,bw,44,function()
            if choice_page<total then choice_page=choice_page+1 else choice_open=false end;reload()
        end)
    end

    local function paint(p)
        if not current() or not resources then
            p.paragraph(t("Open a conversation in Visual Novel mode."),16,20,p.w-32,p.h-40);return
        end
        if gallery then paint_gallery(p);return end
        local n=api.chat.count()
        cursor=math.max(1,math.min(cursor,n))
        local msg=read(cursor,true);local state=scene_at(cursor)
        local bg=resources.backgrounds[state.background] or resources.backgrounds[opts.default_background]
        local sprite=Assets.resolve(resources.expressions,resources.expression_ids,state.expression,opts.fallback,state.variant)
        if not sprite and opts.card_fallback then sprite=resources.portrait end
        local persona=Assets.resolve(resources.persona,resources.persona_ids,state.persona_expression,opts.fallback,1)
        local user_speaking=msg and msg.role=="user"
        local show_persona=persona and opts.persona_visible and (not opts.auto_hide or user_speaking)
        local text_only=not bg and not sprite and not show_persona
        local g=Stage.layout(p.w,p.h,text_only and {matte=opts.matte,matte_axis=opts.matte_axis,nvl=true} or opts)
        p.rect(0,0,p.w,p.h,opts.matte_color)
        p.rect(g.x,g.y,g.w,g.h,text_only and "paper" or opts.stage_tone)
        if bg then p.image(bg.path,g.x,g.y,g.w,g.h,api.has("ui.canvas.image") and {fit="cover"} or nil) end
        local main,player=Stage.sprites(g,opts,user_speaking,show_persona)
        local function draw(img,slot)
            return slot and fit(p,img,slot.x,slot.y,slot.w,slot.h)
        end
        if player and not user_speaking then draw(persona,player) end
        local painted=draw(sprite,main)
        if not painted and opts.card_fallback and sprite~=resources.portrait then painted=draw(resources.portrait,main) end
        if player and user_speaking then draw(persona,player) end
        if not painted and not player and not bg then
            p.rect(g.x+g.edge,g.y+g.edge,g.w-2*g.edge,52,"paper")
            p.text(card.name or t("Story"),g.x+g.edge+8,g.y+g.edge+10,g.w-2*g.edge-16,"title","center")
        end
        if hidden then
            p.tap(g.x,g.y,g.w,g.h,function()hidden=false;reload()end,"show-dialogue")
            return
        end
        if choice_open and not busy then
            local values,latest=choice_values()
            if #values>0 then paint_choices(p,g,values,latest);return end
        end
        local dx,dy,dw,dh=g.dx,g.dy,g.dw,g.dh
        if dw<100 or dh<150 then return end
        local body=msg and (msg.display_text or msg.content) or t("Write a reply to begin.")
        local name=msg and (msg.name or (user_speaking and t("You") or card.name)) or t("Story")
        local text_h=math.max(1,dh-126)
        local width=math.max(40,dw-36)
        if not page_cache or page_cache.body~=body or page_cache.width~=width or page_cache.height~=text_h or page_cache.nvl~=opts.nvl then
            page_cache={body=body,width=width,height=text_h,nvl=opts.nvl,value=pages(body,width,text_h,opts.nvl,p)}
        end
        local chunks=page_cache.value
        last_chunks=#chunks;page_index=math.max(1,math.min(page_index,#chunks))
        local segment=chunks[page_index]
        p.rect(dx,dy,dw,dh,"paper")
        p.frame(dx,dy,dw,dh,"ink")
        p.rect(dx,dy,dw,4,"ink")
        local label=segment.narration and t("Narration") or (name or t("Story"))
        p.text(label,dx+14,dy+9,dw-28,"control_bold")
        p.rect(dx+14,dy+43,dw-28,1,"muted")
        p.paragraph(segment.text,dx+14,dy+48,dw-28,text_h,segment.narration and "quote" or "serif")
        local function advance()
            if page_index<#chunks then page_index=page_index+1
            elseif cursor<n then cursor=cursor+1;page_index=1
            elseif busy then return
            else choices();return end
            reload()
        end
        p.tap(dx+2,dy+46,dw-4,dh-98,advance,"advance")
        local position=busy and t("Generating…") or string.format("%d/%d  ·  %d/%d  ›",cursor,n,page_index,#chunks)
        p.text(position,dx+10,dy+dh-88,dw-20,"support","right")
        local buttons={{t("History"),function()history(cursor)end},{t("Choices"),choices},{t("Write"),compose},{t("Menu"),settings}}
        if busy and api.has("chat.commands") then buttons[2]={t("Stop"),function()command("stop")end}end
        local bw=math.floor((dw-20)/4)
        for i,item in ipairs(buttons) do
            local bx=dx+8+(i-1)*bw
            p.text(item[1],bx+4,dy+dh-40,bw-8,"control_bold","center")
            p.tap(bx,dy+dh-50,bw,50,item[2],item[1])
            if i>1 then p.rect(bx,dy+dh-43,1,36,"muted") end
        end
        p.rect(dx+8,dy+dh-50,dw-16,1,"muted")
    end

    api.screens.register{id="stage",title="Visual Novel",translate_title=true,
        chrome=api.has("screens.immersive") and "immersive" or nil,build=function()
        return ui.page{ui.canvas{paint=paint,swipe=function(dir)
            if dir=="east" then prev();return true end
            if dir=="west" then
                if gallery then gallery.page=gallery.page+1
                elseif choice_open then choice_page=choice_page+1
                elseif hidden then hidden=false
                elseif page_index<last_chunks then page_index=page_index+1
                elseif cursor<api.chat.count() then cursor=cursor+1;page_index=1
                elseif not busy then choices();return true end
                reload();return true
            end
        end}}
    end}
    return leave
end
