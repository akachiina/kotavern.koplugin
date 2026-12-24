-- An external API v3 consumer. No private KOTavern modules or storage.
return function(api)
    local ui, t = api.ui, api.t
    local Assets = assert(api.load("assets"))
    local Stage = assert(api.load("stage"))
    local Packs = assert(api.load("packs"))
    local function import(spec) return Packs.import(api,spec) end
    local Cast = assert(api.load("cast"))
    assert(api.load("config"))(api)
    local opts, classifier, classifier_epoch = {}, nil, 0
    local gallery, hidden, choice_open, choice_page, last_chunks = nil, false, false, 1, 1
    local choice_detail, choice_detail_page = nil, 1
    local transcript
    local function preference(k, default) return api.store.chat.get(k,api.store.get(k,default)) end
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
            dialogue_percent=preference("dialogue_percent",0),
            background_tint=preference("background_tint","none"),
            background_strength=preference("background_strength",25),
            max_actors=preference("max_actors",5),
            hide_muted=preference("hide_muted",false),
            classify_available_only=preference("classify_available_only",true),
            actor_packs=preference("actor_packs",{}),
            actor_visibility=preference("actor_visibility",{}),
            actor_positions=preference("actor_positions",{}),
        }
    end
    local path, resources, card
    local participants, actor_resources, cast_cache = {}, {}, nil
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
        scene_cache, page_cache, empty_through, cast_cache = nil, nil, 0, nil
        if transcript then transcript.key=nil end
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

    local function group_chat()
        local n=0
        for _,actor in ipairs(participants) do if actor.role=="assistant" then n=n+1 end end
        return n>1
    end

    local function refresh_resources()
        resources=Assets.scan(api,card)
        participants=api.has("chat.participants") and api.chat.participants() or {}
        actor_resources={}
        if group_chat() then
            local packs=type(opts.actor_packs)=="table" and opts.actor_packs or {}
            local defaults=api.store.get("default_packs",{})
            if type(defaults)~="table" then defaults={}end
            for _,actor in ipairs(participants) do
                if actor.role=="assistant" then
                    actor_resources[actor.id]=Assets.actor(api,actor,packs[actor.id]~=nil and packs[actor.id] or defaults[actor.name],preference("expression_names",""))
                end
            end
        end
        cast_cache=nil
    end

    local function active_actor(msg)
        local id=Cast.speaker(participants,msg)
        if id and id~="user" and actor_resources[id] then return id end
        for _,actor in ipairs(participants) do
            if actor.role=="assistant" and actor.active and actor_resources[actor.id] then return actor.id end
        end
        for _,actor in ipairs(participants) do
            if actor.role=="assistant" and actor_resources[actor.id] then return actor.id end
        end
    end

    local function actor_bucket(id)
        local actor=id and actor_resources[id]
        if actor then return actor.expressions,actor.expression_ids end
        return resources.expressions,resources.expression_ids
    end

    local function actor_state(state,id)
        if id and group_chat() then return type(state.actors)=="table" and type(state.actors[id])=="table" and state.actors[id] or {} end
        return state
    end

    local function copy_actors(source)
        local out={}
        for id,v in pairs(type(source)=="table" and source or {}) do
            if type(v)=="table" then out[id]={expression=v.expression,variant=v.variant} end
        end
        return out
    end

    local function set_actor_expression(state,id,expression,index)
        if id and group_chat() and actor_resources[id] then
            state.actors=copy_actors(state.actors)
            state.actors[id]={expression=expression,variant=index}
        else state.expression,state.variant=expression,index end
    end

    local function enter(chat_path)
        path = chat_path
        invalidate_scene()
        card = api.chat.character() or {}
        read_options()
        refresh_resources()
        gallery, hidden, choice_open, choice_page, choice_detail, choice_detail_page, transcript = nil, false, false, 1, nil, 1, nil
        cursor = math.max(1, api.chat.count())
        page_index, busy, pending = 1, false, nil
        api.screens.open("stage")
    end

    local function leave()
        cancel_classifier()
        gallery, hidden, choice_open, choice_detail, transcript = nil, false, false, nil, nil
        path, resources, card, pending, participants, actor_resources = nil, nil, nil, nil, {}, {}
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
        available=function(ctx)
            if not current() or ctx.mode~=api.id..".vn" or opts.classifier~="tools" then return false end
            local _,ids=actor_bucket(ctx.speaker_id or active_actor())
            return #ids>0
        end,
        description = "Select an existing character expression in Visual Novel mode. Use the available ids from the story context.",
        parameters = {type="object",properties={id={type="string"}},required={"id"}},
        run = function(args, ctx)
            local state = stage(ctx)
            if not state then return "Error: Visual Novel is not active" end
            if opts.classifier ~= "tools" then return "Error: expression tool is not enabled" end
            local id=state.speaker_id or active_actor()
            local bucket,ids=actor_bucket(id)
            if not Assets.known(bucket,ids,args.id) then return "Error: unknown expression" end
            set_actor_expression(state,id,args.id,opts.reroll and math.random(1,10000) or 1)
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
        local info=api.has("connections") and api.connections.current()
        if not connection or connection.function_calling ~= "on" or (info and info.tools_enabled==false) then return end
        -- The host decides whether the provider can actually offer tools.
        -- No extra model requests or automatic sentiment classification.
        local function list(ids) return #ids > 0 and table.concat(ids, ", ") or "none" end
        local bucket,ids=actor_bucket(ctx.speaker_id or active_actor())
        prompt.blocks[#prompt.blocks+1] = {position="prompt",text=
            "Optional Visual Novel tools, only if available in this request. Use them sparingly; keep the usual conversational reply. " ..
            "Expression ids: " .. list(opts.classifier=="tools" and Assets.available(bucket,ids) or {}) ..
            ". Persona expression ids: " .. list(opts.classifier=="tools" and Assets.available(resources.persona,resources.persona_ids) or {}) ..
            ". Background ids: " .. list(resources.background_ids) .. ". Choices are optional; never send them on the user's behalf."}
    end)

    api.events.on("generation.started", function(e)
        if not current() or e.path ~= path or e.kind == "impersonate" then return end
        cancel_classifier()
        choice_open, gallery, choice_detail, transcript = false, nil, nil, nil
        invalidate_scene()
        local previous = scene_at(api.chat.count())
        pending = {expression=previous.expression, background=previous.background or opts.default_background,
            persona_expression=previous.persona_expression,variant=previous.variant,actors=copy_actors(previous.actors),
            speaker_id=e.speaker_id}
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
        local actor=active_actor(msg)
        local bucket,expression_ids=actor_bucket(actor)
        if opts.classifier~="llm" or #expression_ids==0 then return end
        cancel_classifier()
        local epoch, owner = classifier_epoch, path
        local id, source, swipe = msg.id,msg.content,msg.swipe_id
        local ids=Assets.available(bucket,expression_ids)
        if not opts.classify_available_only then
            local seen={}
            for _,v in ipairs(ids)do seen[v]=true end
            for _,v in ipairs(Assets.standard_ids())do if not seen[v] then ids[#ids+1]=v end end
        end
        local allowed={}
        for _,id in ipairs(ids)do allowed[id]=true end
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
                if not chosen or not allowed[chosen] then ui.toast(t("Expression classification failed. Keeping the previous expression."));return end
                local state=variant(latest) or {}
                set_actor_expression(state,actor,chosen,opts.reroll and math.random(1,10000) or 1)
                if persona_chosen then state.persona_expression=persona_chosen end
                save_state(latest,state)
                reload()
            end,
            on_error=function() if epoch==classifier_epoch then classifier=nil;if current() then ui.toast(t("Expression classification failed. Keeping the previous expression.")) end end end,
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
        choice_open,choice_detail = false,nil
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
        local line = read(cursor, true)
        local name = line and line.role=="assistant" and (line.name or card.name)
        local title = name and name~="" and t("Reply to %s"):format(name) or t("Your reply")
        local context = line and (line.display_text or line.content)
        ui.input(title, initial, "", t("Send"), function(text)
            if not current() or path ~= owner or api.chat.draft(path) ~= initial then return end
            if initial ~= "" and text ~= initial then
                if not api.chat.set_draft(text, path, initial) then return end
            end
            send(text)
        end, true, api.has("ui.input.context") and {context=context} or nil)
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
        if #values==0 then ui.toast(t("No suggested replies. Write your own or continue."));return end
        choice_open, choice_page, choice_detail = true,1,nil
        reload()
    end

    local function matches_choice(detail,values,msg)
        return detail and msg and detail.path==path and msg.id==detail.id
            and msg.content==detail.source and msg.swipe_id==detail.swipe
            and values[detail.index]==detail.reply
    end

    local function choose(detail)
        if not choice_open or choice_detail~=detail or busy or not current() then return end
        local values,msg=choice_values()
        if matches_choice(detail,values,msg) then send(detail.reply)
        else choice_open=false;choice_detail=nil;reload() end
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

    local function narrative_parts(text)
        local out={}
        for paragraph in (tostring(text or "").."\n"):gmatch("(.-)\n") do
            if paragraph:find("%S") then
                local narration,rest=paragraph:match("^%s*%*([^*]+)%*%s*(.*)$")
                if narration then
                    out[#out+1]={text=narration,narration=true}
                    if rest:find("%S") then out[#out+1]={text=rest,narration=false} end
                else out[#out+1]={text=paragraph,narration=false} end
            end
        end
        return out
    end

    local function pages(text, width, height, combine, painter)
        if painter and painter.paginate then
            local result={}
            for _,piece in ipairs(narrative_parts(text)) do
                if piece.text:find("%S") then
                    local narration=piece.narration
                    local role=narration and "quote" or "serif"
                    local parts=painter.paginate(piece.text,width,height,role)
                    if not parts then result=nil;break end
                    for _,part in ipairs(parts) do
                        local previous=result[#result]
                        local combined=previous and previous.text.."\n\n"..part
                        local measure=combine and previous and previous.narration==narration
                            and painter.measure(combined,width,role)
                        if measure and measure.height<=height then previous.text=combined
                        else result[#result+1]={text=part,narration=narration}end
                    end
                end
            end
            if result then if #result==0 then result[1]={text=""}end;return result end
        end
        local result = {}
        local max_lines = math.max(1, math.floor(height / 54))
        for _,piece in ipairs(narrative_parts(text)) do
            if piece.text:find("%S") then
                local narration = piece.narration
                local lines, line, used = {}, {}, 0
                local function flush_line()
                    if #line > 0 then lines[#lines+1] = table.concat(line) end
                    line, used = {}, 0
                end
                for word in piece.text:gmatch("%S+") do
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
                    result[#result+1] = {text=table.concat(lines,"\n",i,math.min(#lines,i+max_lines-1)),narration=narration}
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
                    cursor,page_index=index,1;choice_open=false;transcript=nil;reload()
                end}
        end
        if first>1 then actions[#actions+1]={label=t("Older messages"),on_tap=function()history(first-1)end}end
        if last<n then actions[#actions+1]={label=t("Newer messages"),on_tap=function()history(last+8)end}end
        actions[#actions+1]={label=t("Latest message"),on_tap=function()cursor,page_index=math.max(1,n),1;choice_open=false;transcript=nil;reload()end}
        ui.sheet{title=t("History"),actions=actions}
    end

    local function change(k,v)
        if not current() then return end
        if (k=="sprite_folder" or k=="persona_folder") and v~="" and not Assets.valid_pack(v) then
            ui.toast(t("Invalid sprite folder."));return
        end
        if k=="classifier" or k=="classify_available_only" or k=="classify_persona" or k=="classifier_prompt" or k=="classifier_connection" or
            k=="sprite_folder" or k=="persona_folder" or k=="expression_names" then cancel_classifier() end
        if api.store.chat.set(k,v) then
            read_options()
            if k=="sprite_folder" or k=="persona_folder" or k=="expression_names" or k=="background_names" or k=="actor_packs" then
                refresh_resources()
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
            persona_expression=old.persona_expression,variant=old.variant,actors=copy_actors(old.actors)}
        local own=variant(msg)
        state.choices=own and own.choices
        if kind=="expression" then set_actor_expression(state,gallery and gallery.actor_id or active_actor(msg),id,1) else state[kind]=id end
        if not save_state(msg,state) then ui.toast(t("Could not save visual state.")) end
        gallery=nil
        reload()
    end

    local function open_gallery(kind,actor_id)
        gallery={kind=kind,page=1,query="",actor_id=actor_id or (kind=="expression" and active_actor(read(cursor)) or nil)};choice_open=false;choice_detail=nil;hidden=false;reload()
    end

    local function command(name,msg)
        if not api.has("chat.commands") then return false end
        local ok,reason=api.chat.run(name,{path=path,message_id=msg and msg.id})
        if not ok then ui.toast(t("Message not sent. Check connection or return to List.")) end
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

    local function settings(target)
        local owner=path
        local function field(k,title,initial)
            ui.input(t(title),preference(k,initial),"",t("Save"),function(value)
                if current() and owner==path then change(k,value) end
            end,false)
        end
        local function toggle(k,label)
            local action={label=t(label),on_tap=function()
                change(k,not opts[k])
            end}
            if api.has("ui.sheet.toggle") then action.toggle=opts[k]==true
            else action.checked=opts[k]==true end
            return action
        end
        local function numeric(k,label,lo,hi,step,unit)
            unit=unit or "%"
            return {label=t(label)..": "..tostring(opts[k])..unit,on_tap=function()
                ui.number{title=t(label),value=opts[k],min=lo,max=hi,step=step,unit=unit,callback=function(v)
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
                {label=t("Dialogue box height"),sublabel=opts.dialogue_percent==0 and t("Default") or opts.dialogue_percent.."%",on_tap=function()
                    local rows={{label=t("Default"),on_tap=function()change("dialogue_percent",0)end}}
                    for _,v in ipairs{30,40,50,60,70}do local ratio=v;rows[#rows+1]={label=ratio.."%",
                        checked=opts.dialogue_percent==ratio,on_tap=function()change("dialogue_percent",ratio)end}end
                    ui.sheet{title=t("Dialogue box height"),actions=rows}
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
                {label=t("Background brightness"),value=t(opts.background_tint=="dark" and "Darken background" or opts.background_tint=="light" and "Lighten background" or "No tint"),on_tap=function()
                    ui.sheet{title=t("Background brightness"),actions={
                        {label=t("No tint"),on_tap=function()change("background_tint","none")end},
                        {label=t("Darken background"),on_tap=function()change("background_tint","dark")end},
                        {label=t("Lighten background"),on_tap=function()change("background_tint","light")end},
                        numeric("background_strength","Strength",0,75,5),
                    }}
                end},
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
        local function set_map(k,id,v)
            local old=preference(k,{})
            local map={}
            for key,value in pairs(type(old)=="table" and old or {}) do map[key]=value end
            map[id]=v
            change(k,map)
        end
        local function choose_pack(title,selected,apply)
            if not api.has("resources") then
                ui.input(t(title),selected or "","",t("Save"),apply,false);return
            end
            local report=Packs.catalog(api,"sprites")
            local actions={}
            for _,choice in ipairs(report.choices) do
                local id=choice.id
                if id~="" then
                    actions[#actions+1]={label=choice.label,
                        sublabel=t("%d usable images · %d ignored"):format(choice.valid,choice.rejected),
                        checked=id==selected,on_tap=function()apply(id)end}
                end
            end
            if #actions==0 then ui.toast(t("No sprite packs found. Import images or a ZIP first."));return end
            actions[#actions+1]={label=t("No sprite assigned"),on_tap=function()apply("")end}
            ui.sheet{title=t(title),actions=actions}
        end
        local function import_resources(directory,archive,apply,overwrite,id)
            local ok=import{directory=directory,archive=archive,overwrite=overwrite,id=id,on_done=function(entry,err)
                if not entry then ui.toast(t(Packs.import_error(err)));return end
                local report=Packs.inspect(api,entry.id)
                refresh_resources();reload()
                if report.valid==0 then
                    ui.toast(t("Imported pack has no supported images."));return
                end
                local summary=t("%d usable images · %d ignored"):format(report.valid,report.rejected)
                if apply then
                    if report.selected and report.selected~="" then apply(report.selected)
                    else
                        local actions={}
                        for _,choice in ipairs(report.choices)do
                            local pack=choice.id
                            actions[#actions+1]={label=choice.label,
                                sublabel=t("%d usable images · %d ignored"):format(choice.valid,choice.rejected),
                                on_tap=function()apply(pack)end}
                        end
                        ui.sheet{title=t("Choose the folder containing expressions."),actions=actions}
                        return
                    end
                end
                ui.toast(t("Images imported.").."  "..summary)
            end}
            if not ok then ui.toast(t("Import failed. Check the file or choose another pack name."))end
        end
        local function new_pack(apply)
            ui.input(t("New sprite folder"),"","",t("Save"),function(name)
                if not current() or owner~=path then return end
                if not Assets.valid_pack(name) then ui.toast(t("Invalid pack name."));return end
                import_resources("sprites/"..name,true,apply)
            end,false)
        end
        local function manage_folder(prefix)
            if not api.has("resources") or not Packs.valid_pack(prefix) then return end
            local report=Packs.folder(api,prefix)
            local actions={}
            for _,entry in ipairs(report.entries)do
                if entry.source=="data" then
                    local id,name=entry.id,entry.name
                    actions[#actions+1]={label=name,sublabel=entry.valid and t("Replace image") or t("No sprite assigned"),on_tap=function()
                        ui.sheet{title=name,actions={
                            {label=t("Replace image"),on_tap=function()
                                ui.confirm{title=t("Replace image"),text=t("Replace an existing imported image?"),ok_label=t("Confirm"),
                                    on_ok=function()import_resources(prefix,false,nil,true,id)end}
                            end},
                            {label=t("Remove imported image"),on_tap=function()
                                ui.confirm{title=t("Remove imported image"),text=t("Remove this image from the managed pack?"),
                                    ok_label=t("Remove"),danger=true,on_ok=function()
                                        if api.resources.remove(id) then refresh_resources();reload();ui.toast(t("Image removed."))
                                        else ui.toast(t("Could not remove image.")) end
                                    end}
                            end},
                        }}
                    end}
                end
            end
            if #actions==0 then ui.toast(t("No matching images."));return end
            ui.sheet{title=t("Manage images"),actions=actions}
        end
        local function actor_settings(actor)
            local id=actor.id
            local current_pack=id=="user" and resources.persona_pack or
                (actor_resources[id] and actor_resources[id].pack or resources.expression_pack)
            local apply=function(value)
                if id=="user" then change("persona_folder",value)
                elseif group_chat() then set_map("actor_packs",id,value)
                else change("sprite_folder",value) end
            end
            local function position(k,label,default,max,min)
                local positions=type(opts.actor_positions)=="table" and opts.actor_positions or {}
                local pos=type(positions[id])=="table" and positions[id] or {}
                ui.number{title=t(label),value=tonumber(pos[k]) or default,min=min or 0,max=max,step=5,unit="%",callback=function(v)
                    local nextpos={}
                    for key,value in pairs(pos)do nextpos[key]=value end
                    nextpos[k]=v;set_map("actor_positions",id,nextpos)
                end}
            end
            local actions={
                {label=t("Choose sprite pack"),sublabel=current_pack and current_pack~="" and current_pack or t("No sprite assigned"),
                    on_tap=function()choose_pack("Choose sprite pack",current_pack,apply)end},
                {label=t(id=="user" and "Persona expressions" or "Character expressions"),
                    on_tap=function()open_gallery(id=="user" and "persona_expression" or "expression",id)end},
                {label=t("Show actor"),on_tap=function()set_map("actor_visibility",id,true)end},
                {label=t("Hide actor"),on_tap=function()set_map("actor_visibility",id,false)end},
                {label=t("Default"),on_tap=function()set_map("actor_visibility",id,nil)end},
                {label=t("Actor position"),on_tap=function()
                    ui.sheet{title=t("Actor position"),actions={
                        {label=t("Position X"),on_tap=function()position("x","Position X",50,100)end},
                        {label=t("Position Y"),on_tap=function()position("y","Position Y",100,100)end},
                        {label=t("Actor size"),on_tap=function()position("scale","Actor size",100,150,50)end},
                        {label=t("Reset position"),on_tap=function()set_map("actor_positions",id,nil)end},
                    }}
                end},
            }
            if api.has("resources") then
                actions[#actions+1]={label=t("Import sprite pack (ZIP)"),on_tap=function()new_pack(apply)end}
                if current_pack and Assets.valid_pack(current_pack) then
                    actions[#actions+1]={label=t("Import sprite"),on_tap=function()import_resources("sprites/"..current_pack,false)end}
                    actions[#actions+1]={label=t("Import as named expression"),on_tap=function()
                        ui.input(t("Import as named expression"),"","joy-3.png",t("Save"),function(filename)
                            if not Packs.image_id(filename) then ui.toast(t("Unsupported image"));return end
                            local prefix="sprites/"..current_pack
                            local resource_id=prefix.."/"..filename
                            if api.resources.path(resource_id,"data") then
                                ui.confirm{title=t("Replace image"),text=t("Replace an existing imported image?"),ok_label=t("Confirm"),
                                    on_ok=function()import_resources(prefix,false,nil,true,resource_id)end}
                            else import_resources(prefix,false,nil,false,resource_id)end
                        end,false)
                    end}
                    actions[#actions+1]={label=t("Manage images"),on_tap=function()manage_folder("sprites/"..current_pack)end}
                end
            end
            ui.sheet{title=actor.name or t("Character"),actions=actions}
        end
        local function cast_settings()
            local actions={
                toggle("focus","Speaker focus"),toggle("auto_hide",group_chat() and "Hide inactive actors" or "Hide inactive persona"),
                toggle("hide_muted","Hide muted characters"),
                numeric("max_actors","Maximum actors",1,6,1,""),
            }
            for _,actor in ipairs(participants)do
                local target=actor
                actions[#actions+1]={label=actor.name or actor.id,on_tap=function()actor_settings(target)end}
            end
            ui.sheet{title=t("Cast settings"),actions=actions}
        end
        local function packs()
            local pack=resources.expression_pack or preference("sprite_folder",card.name or "")
            local persona=resources.persona_pack or preference("persona_folder","")
            local actions={
                {label=t("Sprite folder"),sublabel=#resources.expression_ids>0 and pack or t("No sprite assigned"),on_tap=function()
                    choose_pack("Choose sprite pack",pack,function(v)change("sprite_folder",v)end)
                end},
                {label=t("Persona folder"),sublabel=#resources.persona_ids>0 and persona or t("No sprite assigned"),on_tap=function()
                    choose_pack("Choose sprite pack",persona,function(v)change("persona_folder",v)end)
                end},
                {label=t("Actor packs"),on_tap=cast_settings},
                {label=t("Costumes"),on_tap=costume},
                {label=t("Fallback expression"),sublabel=Assets.display_name(opts.fallback,t),on_tap=function()
                    local rows={}
                    for _,id in ipairs(Assets.sorted_ids(resources.expression_ids,t))do
                        local selected=id
                        rows[#rows+1]={label=Assets.display_name(id,t),checked=id==opts.fallback,on_tap=function()change("fallback",selected)end}
                    end
                    if #rows==0 then ui.toast(t("No sprite assigned"));return end
                    ui.sheet{title=t("Fallback expression"),actions=rows}
                end},
                {label=t("Default background"),sublabel=opts.default_background~="" and opts.default_background or t("Default"),on_tap=function()
                    local rows={{label=t("Default"),on_tap=function()change("default_background","")end}}
                    for _,id in ipairs(resources.background_ids)do
                        local selected=id;rows[#rows+1]={label=id,checked=id==opts.default_background,on_tap=function()change("default_background",selected)end}
                    end
                    ui.sheet{title=t("Default background"),actions=rows}
                end},
                {label=t("Reload images"),on_tap=function()refresh_resources();reload()end},
            }
            if api.has("resources") then
                actions[#actions+1]={label=t("Import sprite pack (ZIP)"),on_tap=function()
                    new_pack(function(v)change("sprite_folder",v)end)
                end}
                actions[#actions+1]={label=t("Import sprite"),on_tap=function()
                    if Assets.valid_pack(pack) then import_resources("sprites/"..pack,false)
                    else ui.toast(t("Invalid pack name."))end
                end}
                actions[#actions+1]={label=t("Import background"),on_tap=function()import_resources("backgrounds",false)end}
                actions[#actions+1]={label=t("Manage images"),on_tap=function()
                    local rows={{label=t("Backgrounds"),on_tap=function()manage_folder("backgrounds")end}}
                    for _,choice in ipairs(Packs.catalog(api,"sprites").choices)do
                        local prefix=choice.prefix
                        rows[#rows+1]={label=choice.label,on_tap=function()manage_folder(prefix)end}
                    end
                    ui.sheet{title=t("Manage images"),actions=rows}
                end}
            else
                actions[#actions+1]={label=t("Extra expression ids"),on_tap=function()field("expression_names","Extra expression ids","")end}
                actions[#actions+1]={label=t("Background ids"),on_tap=function()field("background_names","Background ids","")end}
            end
            ui.sheet{title=t("Sprite packs"),actions=actions}
        end
        local function classifier_connection()
            local selected=preference("classifier_connection","")
            local actions={{label=t("Current connection"),checked=selected=="",on_tap=function()change("classifier_connection","")end}}
            for _,conn in ipairs(api.connections.list()) do
                local key=conn.id
                if key then actions[#actions+1]={label=conn.name or conn.model_id or key,checked=key==selected,on_tap=function()change("classifier_connection",key)end}end
            end
            ui.sheet{title=t("Classifier connection"),actions=actions}
        end
        local function classifier_settings()
            local actions={
                {label=t("Model tools"),checked=opts.classifier=="tools",on_tap=function()change("classifier","tools")end},
                {label=t("Manual"),checked=opts.classifier=="manual",on_tap=function()change("classifier","manual")end},
                {label=t("Main API classifier (extra request)"),checked=opts.classifier=="llm",on_tap=function()change("classifier","llm")end},
            }
            if opts.classifier=="llm" then
                actions[#actions+1]=toggle("classify_persona","Classify Persona too")
                actions[#actions+1]=toggle("classify_available_only","Available images only")
                actions[#actions+1]={label=t("Classifier instructions"),on_tap=function()field("classifier_prompt","Classifier instructions","")end}
                if api.has("connections") then actions[#actions+1]={label=t("Classifier connection"),on_tap=classifier_connection}end
            end
            ui.sheet{title=t("Expression method"),actions=actions}
        end
        if target=="gallery_assets" and gallery then
            if gallery.kind=="background" and api.has("resources") then
                return import_resources("backgrounds",false)
            elseif gallery.kind~="background" then
                local id=gallery.kind=="persona_expression" and "user" or gallery.actor_id
                for _,actor in ipairs(participants) do
                    if actor.id==id or (not id and actor.role=="assistant" and not group_chat()) then
                        return actor_settings(actor)
                    end
                end
            end
            return packs()
        end
        local actions={
            {label=t("Character expressions"),on_tap=function()open_gallery("expression")end},
            {label=t("Persona expressions"),on_tap=function()open_gallery("persona_expression")end},
            {label=t("Backgrounds"),on_tap=function()open_gallery("background")end},
            {label=t("Sprite packs"),on_tap=packs},
            {label=t("Stage settings"),on_tap=graphics},
            {label=t("Cast settings"),on_tap=cast_settings},
            {label=t("Expression method"),on_tap=classifier_settings},
            {label=t("Hide dialogue"),on_tap=function()hidden=true;choice_open=false;reload()end},
            {label=t("Exit Visual Novel"),on_tap=function()api.modes.select("list")end},
        }
        if api.has("chat.commands") then actions[#actions+1]={label=t("Conversation actions"),on_tap=conversation_actions}end
        ui.sheet{title=t("Visual Novel"),actions=actions}
    end

    local function fit(p,img,x,y,w,h)
        local ix,iy,iw,ih=Stage.fit(img,x,y,w,h)
        return ix~=nil and p.image(img.path,ix,iy,iw,ih,api.has("ui.canvas.image") and {fit="contain"} or nil)
    end
    local function prev()
        if transcript then transcript=nil
        elseif gallery then gallery=nil
        elseif choice_detail then choice_detail=nil
        elseif choice_open then choice_open=false
        elseif hidden then hidden=false
        elseif page_index>1 then page_index=page_index-1
        elseif cursor>1 then cursor=cursor-1;page_index=100000 end
        reload()
    end

    local function gallery_items()
        local kind=gallery.kind
        local bucket,ids=actor_bucket(gallery.actor_id)
        if kind=="background" then bucket,ids=resources.backgrounds,resources.background_ids
        elseif kind=="persona_expression" then bucket,ids=resources.persona,resources.persona_ids end
        ids=Assets.sorted_ids(ids,t)
        local searchable=#ids>0
        local query=gallery.query:lower()
        if query~="" then
            local filtered={}
            for _,id in ipairs(ids) do
                if id:lower():find(query,1,true) or Assets.display_name(id,t):lower():find(query,1,true) then
                    filtered[#filtered+1]=id
                end
            end
            ids=filtered
        end
        return kind,bucket,ids,searchable
    end

    local function gallery_search()
        local owner,open_gallery=path,gallery
        ui.input(t("Search"),gallery.query,"",t("Search"),function(value)
            if current() and owner==path and gallery==open_gallery then gallery.query=value;gallery.page=1;reload() end
        end,false)
    end

    local function gallery_tile(p,kind,bucket,id,x,y,cw,ch)
        local label_h=math.min(ch,math.max(42,(p.measure and p.measure("M",cw,"control_bold") or {}).line_height or 24))
        p.rect(x,y,cw,ch,"soft")
        if ch>label_h+8 then fit(p,bucket[id],x+6,y+6,cw-12,ch-label_h-8) end
        p.rect(x,y+ch-label_h,cw,label_h,"paper")
        local state=scene_at(cursor)
        local selected=(kind=="expression" and actor_state(state,gallery.actor_id).expression or state[kind])==id
        p.frame(x,y,cw,ch,selected and "ink" or "muted")
        if selected and cw>4 and ch>4 then p.frame(x+2,y+2,cw-4,ch-4,"ink") end
        p.text(kind=="background" and id or Assets.display_name(id,t),x+5,y+ch-label_h+5,cw-10,"control_bold","center")
        p.tap(x,y,cw,ch,function()select_image(kind,id)end,"image:"..id)
    end

    local function gallery_labels(kind)
        local title=t(kind=="background" and "Backgrounds" or kind=="persona_expression" and "Persona expressions" or "Character expressions")
        local empty=gallery.query~="" and "No matching images." or (kind=="background" and "No backgrounds found. Import an image."
            or kind=="persona_expression" and "No Persona expressions found. Choose a Persona pack."
            or "No character expressions found. Choose a sprite pack.")
        return title,t(empty),t(kind=="background" and api.has("resources") and "Import background" or "Sprite packs")
    end

    local function gallery_page()
        local kind,bucket,ids,searchable=gallery_items()
        local title,empty,manage=gallery_labels(kind)
        local out={back=function()prev();return true end,
            ui.row{title=title,value=searchable and t("Search") or nil,on_tap=searchable and gallery_search or nil}}
        if #ids==0 then
            out[#out+1]=ui.text(empty)
            if not searchable then out[#out+1]=ui.button(manage,function()settings("gallery_assets")end) end
        end
        out[#out+1]=ui.collection{items=ids,key=kind..":"..tostring(gallery.actor_id)..":"..gallery.query,
            columns=3,min_width=180,item_height=200,render=function(id)
                return ui.canvas{paint=function(p)gallery_tile(p,kind,bucket,id,0,0,p.w,p.h)end}
            end}
        out[#out+1]=ui.primary(t("Back"),prev)
        return ui.page(out)
    end

    -- Older v3 hosts only offer a canvas; retain its original tile geometry.
    local function paint_gallery(p)
        local kind,bucket,ids,searchable=gallery_items()
        local title,empty,manage=gallery_labels(kind)
        local w,h=p.w,p.h
        local cols=w>h and 3 or 2
        local page_size=cols*2
        local total=math.max(1,math.ceil(#ids/page_size))
        gallery.page=math.max(1,math.min(gallery.page,total))
        local first=(gallery.page-1)*page_size+1
        p.rect(0,0,w,h,"paper")
        local search_w=math.min(140,math.floor(w*.30))
        p.text(title,16,12,w-(searchable and search_w or 0)-32,"title")
        if searchable then p.button(t("Search"),w-search_w-12,8,search_w,44,gallery_search) end
        local gap,top,bottom=12,60,80
        local cw=math.floor((w-gap*(cols+1))/cols)
        local ch=math.max(1,math.floor((h-top-bottom-gap*3)/2))
        for i=first,math.min(#ids,first+page_size-1) do
            local pos=i-first;local x=gap+(pos%cols)*(cw+gap);local y=top+gap+math.floor(pos/cols)*(ch+gap)
            gallery_tile(p,kind,bucket,ids[i],x,y,cw,ch)
        end
        if #ids==0 then
            p.paragraph(empty,16,72,w-32,math.max(1,h-218),"serif")
            if not searchable then p.button(manage,16,h-138,w-32,44,function()settings("gallery_assets")end) end
        end
        p.text(gallery.page.."/"..total,12,h-78,w-24,"support","center")
        local bw=math.floor((w-48)/3)
        if gallery.page>1 then p.button("‹",12,h-54,bw,44,function()gallery.page=gallery.page-1;reload()end)end
        p.button(t("Back"),24+bw,h-54,bw,44,function()gallery=nil;reload()end)
        if gallery.page<total then p.button("›",36+bw*2,h-54,bw,44,function()gallery.page=gallery.page+1;reload()end)end
    end

    local function paint_choices(p,g,values,msg)
        local dw=math.floor(g.w*.90)
        local dx=g.x+math.floor((g.w-dw)/2)
        local line=(p.measure and p.measure("M",dw-36,"serif") or {}).line_height or 30
        local control=math.max(52,((p.measure and p.measure("M",dw-36,"control_bold") or {}).line_height or 30)+14)
        local row=math.max(78,2*line+20)
        -- Fit the choices around the last visible passage, leaving some stage
        -- visible even if that means showing fewer options on each page.
        local passage=page_cache and page_cache.value[page_index]
        local excerpt=passage and passage.text or ""
        local excerpt_h=excerpt~="" and line+16 or 0
        local fixed=2*control+20+excerpt_h
        local usable=math.max(row,math.floor(g.h*.78)-fixed-2*g.edge)
        local per=math.max(1,math.floor(usable/row))
        local total=math.max(1,math.ceil(#values/per))
        choice_page=math.max(1,math.min(choice_page,total))
        local first=(choice_page-1)*per+1
        local count=math.min(per,#values-first+1)
        local panel_h=fixed+count*row
        local dy=math.max(g.y+g.edge,g.y+g.h-panel_h-g.edge)
        local function turn(page)
            choice_page=page;choice_detail=nil;reload()
        end
        if excerpt_h>0 then
            p.rect(dx,dy,dw,excerpt_h,"paper");p.frame(dx,dy,dw,excerpt_h,"muted")
            p.text(excerpt:gsub("%s+"," "),dx+10,dy+4,dw-20,"serif")
        end
        local header_y=dy+excerpt_h
        p.rect(dx,header_y,dw,control,"paper");p.frame(dx,header_y,dw,control,"ink")
        p.text(t("Choose a reply")..(total>1 and " · "..choice_page.."/"..total or ""),
            dx+48,header_y+4,dw-96,"control_bold","center")
        if choice_page>1 then p.button("‹",dx,header_y,44,control,function()turn(choice_page-1)end) end
        if choice_page<total then p.button("›",dx+dw-44,header_y,44,control,function()turn(choice_page+1)end) end
        for i=first,first+count-1 do
            local reply=values[i];local y=header_y+control+6+(i-first)*row
            local selected=choice_detail and choice_detail.index==i
            local width,height=dw-78,row-24
            local metrics=p.measure and p.measure(reply,width,"serif")
            local fits=metrics and metrics.height<=height
            p.rect(dx,y,dw,row-8,"paper")
            p.frame(dx,y,dw,row-8,"ink")
            if selected then p.rect(dx,y,5,row-8,"ink") end
            p.text(tostring(i)..".",dx+10,y+8,36,"control_bold")
            p.paragraph(reply,dx+50,y+8,width,height,"serif")
            if selected then p.rect(dx+dw-22,y+math.floor((row-20)/2),12,12,"ink")
            elseif not fits then p.text("›",dx+dw-32,y+8,24,"control_bold","right") end
            p.tap(dx,y,dw,row-8,function()
                choice_detail={path=path,reply=reply,id=msg.id,source=msg.content,swipe=msg.swipe_id,index=i,inline=fits}
                choice_detail_page=1;reload()
            end,"choice:"..i)
        end
        local fy=dy+panel_h-control
        local bw=math.floor((dw-12)*.28)
        p.button(t("Back"),dx,fy,bw,control,function()choice_open=false;choice_detail=nil;reload()end)
        p.button(t("Write"),dx+bw+6,fy,bw,control,compose)
        if choice_detail then
            local selected=choice_detail
            local width=dw-2*(bw+6)
            local label=t("Send choice")
            if p.measure and (p.measure(label,width-32,"control_bold") or {}).lines~=1 then label=t("Send") end
            p.button(label,dx+2*(bw+6),fy,width,control,function()choose(selected)end,true)
        end
    end

    local function paint_choice_detail(p,g)
        local w,h=p.w,p.h
        local pad=math.max(12,g.edge)
        p.rect(0,0,w,h,"paper")
        p.text(t("Reply preview").." · "..choice_detail.index,pad,12,w-pad*2,"title")
        local width=math.max(1,w-pad*2)
        local height=math.max(1,h-138)
        local parts=p.paginate and p.paginate(choice_detail.reply,width,height,"serif")
        if not parts then parts={choice_detail.reply}end
        choice_detail_page=math.max(1,math.min(choice_detail_page,#parts))
        p.paragraph(parts[choice_detail_page],pad,64,width,height,"serif")
        p.text(choice_detail_page.."/"..#parts,pad,h-76,width,"support","center")
        local bw=math.floor((w-pad*2-12)/3)
        p.button(t("Back"),pad,h-54,bw,44,function()choice_detail=nil;reload()end)
        if choice_detail_page>1 then p.button("‹",pad+bw+6,h-54,bw,44,function()choice_detail_page=choice_detail_page-1;reload()end)end
        if choice_detail_page<#parts then
            p.button(t("Next"),pad+2*(bw+6),h-54,bw,44,function()choice_detail_page=choice_detail_page+1;reload()end,true)
        else
            local selected=choice_detail
            p.button(t("Send"),pad+2*(bw+6),h-54,bw,44,function()
                choose(selected)
            end,true)
        end
    end

    local function cast_for(msg,state)
        if cast_cache and cast_cache.cursor==cursor and cast_cache.state==state then return cast_cache.actors end
        local actors={}
        local people=participants
        if #people==0 then people={{id="user",role="user"},{id="character",role="assistant",name=card.name}} end
        local images={}
        for _,actor in ipairs(people)do
            local image
            if actor.role=="user" then
                image=Assets.resolve(resources.persona,resources.persona_ids,state.persona_expression,opts.fallback,1)
            elseif actor.role=="assistant" then
                local r=actor_resources[actor.id] or resources
                local a=actor_state(state,actor.id)
                image=Assets.resolve(r.expressions,r.expression_ids,a.expression,opts.fallback,a.variant)
                if not image and opts.card_fallback then image=r.portrait end
            end
            if image then actors[#actors+1]=actor;images[actor.id]=image end
        end
        local speaker=msg
        if busy and pending and pending.speaker_id then speaker={role="assistant",speaker_id=pending.speaker_id}end
        local first=math.max(1,cursor-127)
        local recency=Cast.recency(people,api.chat.messages(first,cursor-first+1),first)
        actors=Cast.select(actors,speaker,opts,recency,type(opts.actor_visibility)=="table" and opts.actor_visibility or {})
        for _,actor in ipairs(actors)do actor.image=images[actor.id];actor.fallback_image=actor.role=="assistant" and opts.card_fallback and (actor_resources[actor.id] or resources).portrait or nil end
        cast_cache={cursor=cursor,state=state,actors=actors}
        return actors
    end

    local function open_transcript()
        transcript={last=math.max(1,cursor),page=100000}
        choice_open,choice_detail,gallery=false,nil,nil
        reload()
    end

    local function paint_transcript(p)
        local w,h=p.w,p.h
        local pad=16
        local n=api.chat.count()
        local last=math.max(1,math.min(transcript.last,n))
        local first=math.max(1,last-4)
        local width=math.max(1,w-2*pad)
        local height=math.max(1,h-154)
        local key=table.concat({first,last,w,h,tostring((p.measure and p.measure("M",width,"serif") or {}).line_height)},":")
        if transcript.key~=key or not transcript.pages then
            local pieces={}
            for _,message in ipairs(api.chat.messages(first,last-first+1,{display=true}))do
                local name=message.role=="user" and t("You") or (message.name or card.name or t("Story"))
                pieces[#pieces+1]=name.."\n"..tostring(message.display_text or message.content or "")
            end
            local text=table.concat(pieces,"\n\n")
            transcript.pages=p.paginate and p.paginate(text,width,height,"serif") or nil
            if not transcript.pages then transcript.pages={text}end
            transcript.key=key
        end
        local list=transcript.pages
        transcript.page=math.max(1,math.min(transcript.page,#list))
        p.rect(0,0,w,h,"paper")
        p.text(t("History"),pad,10,width,"title")
        p.text(first.."–"..last.."/"..n.." · "..transcript.page.."/"..#list,pad,44,width,"support")
        p.paragraph(list[transcript.page],pad,72,width,height,"serif")
        local bw=math.floor((width-18)/4)
        local y=h-54
        if transcript.page>1 or first>1 then
            p.button("‹",pad,y,bw,44,function()
                if transcript.page>1 then transcript.page=transcript.page-1
                else transcript.last=first-1;transcript.page=100000 end;reload()
            end)
        end
        p.button(t("Back"),pad+bw+6,y,bw,44,function()transcript=nil;reload()end)
        p.button(t("Jump"),pad+2*(bw+6),y,bw,44,function()history(last)end)
        if transcript.page<#list or last<n then
            p.button("›",pad+3*(bw+6),y,bw,44,function()
                if transcript.page<#list then transcript.page=transcript.page+1
                else transcript.last=math.min(n,last+5);transcript.page=1 end;reload()
            end)
        end
    end

    local function paint(p)
        if not current() or not resources then
            p.paragraph(t("Open a conversation in Visual Novel mode."),16,20,p.w-32,p.h-40);return
        end
        if transcript then paint_transcript(p);return end
        if gallery then paint_gallery(p);return end
        local n=api.chat.count()
        cursor=math.max(1,math.min(cursor,n))
        local msg=read(cursor,true);local state=scene_at(cursor)
        local bg=resources.backgrounds[state.background] or resources.backgrounds[opts.default_background]
        local actors=cast_for(msg,state)
        local user_speaking=msg and msg.role=="user"
        local text_only=not bg and #actors==0
        local measure_width=math.max(20,p.w-36)
        local metrics=p.measure and p.measure("M",measure_width,"serif") or {}
        local control_metrics=p.measure and p.measure("M",measure_width,"control_bold") or {}
        local line_h=metrics.line_height or 36
        local head_h=math.max(44,(control_metrics.line_height or 30)+12)
        local button_h=math.max(50,(control_metrics.line_height or 30)+12)
        local nav_h=math.max(36,(control_metrics.line_height or 30)+8)
        local layout_opts={}
        for k,v in pairs(opts)do layout_opts[k]=v end
        layout_opts.min_dialogue_h=head_h+button_h+nav_h+line_h+24
        if text_only then layout_opts.nvl=true end
        local g=Stage.layout(p.w,p.h,layout_opts)
        p.rect(0,0,p.w,p.h,opts.matte_color)
        p.rect(g.x,g.y,g.w,g.h,text_only and "paper" or opts.stage_tone)
        if bg then
            p.image(bg.path,g.x,g.y,g.w,g.h,api.has("ui.canvas.image") and {fit="cover"} or nil)
            if p.overlay and opts.background_tint~="none" then
                p.overlay(g.x,g.y,g.w,g.h,opts.background_tint=="dark" and "ink" or "paper",
                    math.max(0,math.min(.75,(tonumber(opts.background_strength) or 25)/100)))
            end
        end
        if #actors>0 then
            -- A narrow group slot may fit an entire sprite at a tiny scale.
            -- Keep its head visible above the dialogue instead of anchoring
            -- all the short sprites beneath the message box.
            local bounds=g
            if #actors>2 and not hidden then
                bounds={x=g.x,y=g.y,w=g.w,h=math.max(1,math.min(g.h,g.dy-g.y+math.min(96,math.floor(g.dh*.25))))}
            end
            for _,slot in ipairs(Stage.cast(bounds,opts,actors,type(opts.actor_positions)=="table" and opts.actor_positions or {}))do
                local painted=fit(p,slot.actor.image,slot.x,slot.y,slot.w,slot.h)
                if not painted and slot.actor.fallback_image and slot.actor.fallback_image~=slot.actor.image then
                    fit(p,slot.actor.fallback_image,slot.x,slot.y,slot.w,slot.h)
                end
            end
        elseif text_only then
            p.text(card.name or t("Story"),g.x+g.edge+8,g.y+g.edge+10,g.w-2*g.edge-16,"title","center")
        end
        if hidden then
            p.tap(g.x,g.y,g.w,g.h,function()hidden=false;reload()end,"show-dialogue")
            return
        end
        if choice_open and not busy then
            local values,latest=choice_values()
            if choice_detail and not matches_choice(choice_detail,values,latest) then choice_detail=nil end
            if choice_detail and not choice_detail.inline then paint_choice_detail(p,g);return end
            if #values>0 then paint_choices(p,g,values,latest);return end
        end
        local dx,dy,dw,dh=g.dx,g.dy,g.dw,g.dh
        if dw<100 or dh<120 then
            p.paragraph(t("Open a conversation in Visual Novel mode."),g.x+10,g.y+10,math.max(1,g.w-20),math.max(1,g.h-20),"serif");return
        end
        local body=msg and (msg.display_text or msg.content) or t("Write a reply to begin.")
        local name=msg and (msg.name or card.name) or t("Story")
        if user_speaking then
            for _,actor in ipairs(participants)do if actor.role=="user" then name=actor.name or t("You");break end end
            if name=="User" or name=="" then name=t("You")end
        end
        local text_h=math.max(1,dh-head_h-button_h-nav_h-14)
        local width=math.max(40,dw-28)
        if not page_cache or page_cache.body~=body or page_cache.width~=width or page_cache.height~=text_h
            or page_cache.line_h~=line_h or page_cache.nvl~=opts.nvl then
            page_cache={body=body,width=width,height=text_h,line_h=line_h,nvl=opts.nvl,value=pages(body,width,text_h,true,p)}
        end
        local chunks=page_cache.value
        last_chunks=#chunks;page_index=math.max(1,math.min(page_index,#chunks))
        local segment=chunks[page_index]
        p.rect(dx,dy,dw,dh,"paper")
        p.frame(dx,dy,dw,dh,"ink")
        p.rect(dx,dy,dw,3,"ink")
        local label=segment.narration and t("Narration") or (name or t("Story"))
        p.text(label,dx+14,dy+7,dw-28,"control_bold")
        p.rect(dx+14,dy+head_h,dw-28,1,"muted")
        p.paragraph(segment.text,dx+14,dy+head_h+5,width,text_h,segment.narration and "quote" or "serif")
        local can_next=page_index<#chunks or cursor<n
        local can_prev=page_index>1 or cursor>1
        local function advance()
            if page_index<#chunks then page_index=page_index+1
            elseif cursor<n then cursor=cursor+1;page_index=1
            else return end
            reload()
        end
        if can_next then p.tap(dx+2,dy+head_h+2,dw-4,text_h+5,advance,"advance")end
        local nav_y=dy+dh-button_h-nav_h
        p.rect(dx+8,nav_y,dw-16,1,"muted")
        local position=busy and t("Generating…") or string.format("%d/%d  ·  %d/%d",cursor,n,page_index,#chunks)
        p.text(position,dx+70,nav_y+7,dw-140,"support","center")
        if can_prev then
            p.text("‹",dx+8,nav_y+5,54,"control_bold","center")
            p.tap(dx+4,nav_y,62,nav_h,prev,"previous")
        end
        if can_next then
            p.text("›",dx+dw-62,nav_y+5,54,"control_bold","center")
            p.tap(dx+dw-66,nav_y,62,nav_h,advance,"next")
        end
        local values=choice_values()
        local commands={}
        if api.has("chat.commands")then for _,c in ipairs(api.chat.commands(msg and msg.id))do commands[c.id]=c end end
        local second
        if busy then second={t("Stop"),function()command("stop")end,api.has("chat.commands")}
        elseif #values>0 and cursor==n then second={t("Choices"),choices,true}
        else
            local id=commands["continue"] and commands["continue"].enabled and "continue" or "reply"
            second={t("Continue"),function()command(id,msg)end,commands[id] and commands[id].enabled==true}
        end
        local buttons={{t("History"),open_transcript,true},second,
            {t("Write"),compose,not busy},{t("Menu"),settings,true}}
        local bw=math.floor((dw-16)/4)
        local by=dy+dh-button_h
        p.rect(dx+8,by,dw-16,1,"muted")
        for i,item in ipairs(buttons) do
            local bx=dx+8+(i-1)*bw
            p.text(item[1],bx+4,by+9,bw-8,item[3] and "control_bold" or "support","center")
            if item[3] then p.tap(bx,by,bw,button_h,item[2],item[1])end
            if i>1 then p.rect(bx,by+5,1,button_h-10,"muted") end
        end
    end

    api.screens.register{id="stage",title="Visual Novel",translate_title=true,
        chrome=api.has("screens.immersive") and "immersive" or nil,build=function()
        if gallery and api.has("ui.collection") and ui.collection then return gallery_page() end
        return ui.page{ui.canvas{paint=paint,back=function()
            if transcript or gallery or choice_detail or choice_open or hidden then prev();return true end
            return false
        end,swipe=function(dir)
            if dir=="east" then
                if transcript then
                    if transcript.page>1 then transcript.page=transcript.page-1
                    elseif transcript.last>5 then transcript.last=transcript.last-5;transcript.page=100000
                    else transcript=nil end
                    reload()
                elseif gallery and gallery.page>1 then gallery.page=gallery.page-1;reload()
                elseif choice_detail and not choice_detail.inline and choice_detail_page>1 then choice_detail_page=choice_detail_page-1;reload()
                elseif choice_open and (not choice_detail or choice_detail.inline) and choice_page>1 then choice_page=choice_page-1;choice_detail=nil;reload()
                else prev()end
                return true
            end
            if dir=="west" then
                if transcript then
                    if transcript.pages and transcript.page<#transcript.pages then transcript.page=transcript.page+1
                    elseif transcript.last<api.chat.count() then transcript.last=math.min(api.chat.count(),transcript.last+5);transcript.page=1 end
                elseif gallery then gallery.page=gallery.page+1
                elseif choice_detail and not choice_detail.inline then choice_detail_page=choice_detail_page+1
                elseif choice_open then choice_page=choice_page+1;choice_detail=nil
                elseif hidden then hidden=false
                elseif page_index<last_chunks then page_index=page_index+1
                elseif cursor<api.chat.count() then cursor=cursor+1;page_index=1 end
                reload();return true
            end
        end}}
    end}
    return leave
end
