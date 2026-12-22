-- An external API v3 consumer. No private KOTavern modules or storage.
return function(api)
    local ui, t = api.ui, api.t
    local Assets = assert(api.load("assets"))
    local path, resources, card
    local cursor, page_index, busy, pending = 1, 1, false, nil
    local scene_cache, empty_through = nil, 0

    local function current()
        return path ~= nil and api.chat.path() == path
    end

    local function read(index)
        return api.chat.messages(index, 1)[1]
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
        scene_cache, empty_through = nil, 0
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

    local function enter(chat_path)
        path = chat_path
        invalidate_scene()
        card = api.chat.character() or {}
        resources = Assets.scan(api, card)
        cursor = math.max(1, api.chat.count())
        page_index, busy, pending = 1, false, nil
        api.screens.open("stage")
    end

    local function leave()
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
        description = "Select an existing character expression in Visual Novel mode. Use the available ids from the story context.",
        parameters = {type="object",properties={id={type="string"}},required={"id"}},
        run = function(args, ctx)
            local state = stage(ctx)
            if not state then return "Error: Visual Novel is not active" end
            if type(args.id) ~= "string" or not resources.expressions[args.id] then return "Error: unknown expression" end
            state.expression = args.id
            return "Expression selected"
        end,
    }
    api.tools.register{
        name = "set_background",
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
            "Expression ids: " .. list(resources.expression_ids) .. ". Background ids: " ..
            list(resources.background_ids) .. ". Choices are optional; never send them on the user's behalf."}
    end)

    api.events.on("generation.started", function(e)
        if not current() or e.path ~= path or e.kind == "impersonate" then return end
        invalidate_scene()
        local previous = scene_at(api.chat.count())
        pending = {expression=previous.expression, background=previous.background}
        busy, cursor, page_index = true, math.max(1, api.chat.count()), 1
        reload()
    end)
    -- No continuous repaint during token streaming. The host's lifecycle
    -- event settles the staged visual changes only after the reply persists.
    api.events.on("generation.finished", function(e)
        if not current() or e.path ~= path then return end
        local state = pending
        pending, busy = nil, false
        invalidate_scene()
        if state and e.status == "done" and e.kind ~= "impersonate" then
            local msg = read(api.chat.count())
            if msg and msg.role == "assistant" and msg.id and type(msg.content) == "string" then
                local variants = api.chat.message_data(msg.id, "stage") or {}
                if type(variants) ~= "table" then variants = {} end
                state.source = msg.content
                variants[tostring(msg.swipe_id or 1)] = state
                if not api.chat.set_message_data(msg.id, "stage", variants) then ui.toast(t("Could not save visual state.")) end
            end
        end
        cursor, page_index = math.max(1, api.chat.count()), 1
        reload()
    end)

    local function send(text)
        if busy or not current() or type(text) ~= "string" or not text:find("%S") then return end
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

    local function choices()
        if not current() or busy then return end
        local last = read(api.chat.count())
        local state = last and last.role == "assistant" and variant(last)
        local actions = {}
        if state and type(state.choices) == "table" then
            local expected_id, source = last.id, last.content
            for _, value in ipairs(state.choices) do
                local reply = value
                actions[#actions+1] = {label=reply,on_tap=function()
                    local now = read(api.chat.count())
                    if now and now.id == expected_id and now.content == source and current() then send(reply) end
                end}
            end
        end
        actions[#actions+1] = {label=t("Write my own reply"),on_tap=compose}
        ui.sheet{title=t("Choose a reply"),actions=actions}
    end

    -- The public canvas has no text metrics. Wrap using conservative advance
    -- bounds (including wide CJK glyphs) and explicit line breaks. This trades
    -- denser pages for avoiding invisible overflow at large host font sizes.
    local function char_width(char)
        if #char > 1 then return 40 end
        if char == " " then return 16 end
        if char:match("[MW@%%]") then return 36 end
        return 25
    end

    local function pages(text, width, height)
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
                    if used > 0 and used + 16 + advance > width then flush_line() end
                    if used > 0 then line[#line+1] = " "; used=used+16 end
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
        local messages=api.chat.messages(first,last-first+1)
        local actions={}
        for i=#messages,1,-1 do
            local index=first+i-1
            local msg=messages[i]
            local name=msg.name or (msg.role=="user" and t("You") or card.name or t("Story"))
            actions[#actions+1]={label=tostring(index).." · "..name,
                sublabel=tostring(msg.content or ""):gsub("%s+"," "),on_tap=function()
                    cursor,page_index=index,1;reload()
                end}
        end
        if first>1 then actions[#actions+1]={label=t("Older messages"),on_tap=function()history(first-1)end}end
        if last<n then actions[#actions+1]={label=t("Newer messages"),on_tap=function()history(last+8)end}end
        actions[#actions+1]={label=t("Latest message"),on_tap=function()cursor,page_index=math.max(1,n),1;reload()end}
        ui.sheet{title=t("History"),actions=actions}
    end

    local function settings()
        local owner = path
        local function field(k, title, initial)
            ui.input(t(title), api.store.chat.get(k, initial), "", t("Save"), function(text)
                if not current() or owner ~= path then return end
                if api.store.chat.set(k, text) then resources=Assets.scan(api,card);reload() end
            end, false)
        end
        ui.sheet{title=t("Visual Novel"),actions={
            {label=t("Sprite folder"),on_tap=function() field("sprite_folder","Sprite folder",card.name or "") end},
            {label=t("Extra expression ids"),on_tap=function() field("expression_names","Extra expression ids","") end},
            {label=t("Background ids"),on_tap=function() field("background_names","Background ids","") end},
            {label=t("Reload images"),on_tap=function() resources=Assets.scan(api,card);reload() end},
            {label=t("Return to native interface"),on_tap=function() ui.back() end},
        }}
    end

    local function fit(p,img,x,y,w,h)
        if not img or w <= 0 or h <= 0 then return false end
        local ratio=math.min(w/img.w,h/img.h)
        local iw,ih=math.floor(img.w*ratio),math.floor(img.h*ratio)
        return iw>0 and ih>0 and p.image(img.path,x+math.floor((w-iw)/2),y+h-ih,iw,ih)
    end

    local function prev()
        if page_index > 1 then page_index=page_index-1
        else cursor=math.max(1,cursor-1);page_index=1 end
        reload()
    end

    local function paint(p)
        if not current() or not resources then
            p.paragraph(t("Open a conversation in Visual Novel mode."),16,20,p.w-32,p.h-40)
            return
        end
        local n = api.chat.count()
        cursor=math.max(1,math.min(cursor,n))
        local msg = read(cursor)
        local state = scene_at(cursor)
        local w,h = p.w,p.h
        local pad,gap,bar = 12,10,60
        local landscape = w > h*1.10
        local stage_w = landscape and math.floor(w*0.43) or w-pad*2
        local stage_h = landscape and h-bar-pad*2 or math.min(math.floor((h-bar-pad*3)*0.54),h-bar-pad*3-190)
        local dx = landscape and pad+stage_w+gap or pad
        local dy = landscape and pad or pad+stage_h+gap
        local dw,dh=w-dx-pad,h-dy-bar-pad
        if dw<100 or dh<100 then return end
        p.rect(pad,pad,stage_w,stage_h,"soft")
        local bg=resources.backgrounds[state.background]
        if bg then p.image(bg.path,pad,pad,stage_w,stage_h) end
        local sprite=resources.expressions[state.expression] or resources.expressions.neutral or resources.portrait
        local painted=fit(p,sprite,pad+10,pad+8,stage_w-20,stage_h-8)
        if not painted and sprite~=resources.portrait then
            painted=fit(p,resources.portrait,pad+10,pad+8,stage_w-20,stage_h-8)
        end
        if not painted then
            p.text(card.name or t("Story"),pad+10,pad+math.floor(stage_h/2),stage_w-20,"title","center")
        end
        p.frame(pad,pad,stage_w,stage_h,"ink")
        p.frame(dx,dy,dw,dh,"ink")
        local body=msg and msg.content or t("Write a reply to begin.")
        local name=msg and (msg.name or (msg.role=="user" and t("You") or card.name)) or t("Story")
        p.rect(dx+12,dy+43,dw-24,1,"muted")
        local text_h=math.max(1,dh-96)
        local chunks=pages(body,math.max(40,dw-40),text_h)
        page_index=math.min(page_index,#chunks)
        local segment=chunks[page_index]
        p.text(segment.narration and t("Narration") or (name or t("Story")),dx+12,dy+10,dw-24,"control_bold")
        p.paragraph(segment.text,dx+12,dy+49,dw-24,text_h,segment.narration and "quote" or "serif")
        local function advance()
            if page_index<#chunks then page_index=page_index+1
            elseif cursor<n then cursor=cursor+1;page_index=1
            else choices();return end
            reload()
        end
        p.tap(dx+4,dy+46,dw-8,dh-48,advance,"advance")
        local footer=busy and t("Generating…") or string.format("%d/%d  ·  %d/%d  ›",cursor,n,page_index,#chunks)
        p.text(footer,dx+10,dy+dh-36,dw-20,"support","right")
        local buttons={{t("History"),function()history(cursor)end},
            {t("Choices"),choices},{t("Write"),compose},{t("Menu"),settings}}
        local bw=math.floor((w-pad*2-gap*3)/4)
        for i,item in ipairs(buttons) do p.button(item[1],pad+(i-1)*(bw+gap),h-bar+4,bw,bar-12,item[2],i==3) end
    end

    api.screens.register{id="stage",title="Visual Novel",translate_title=true,build=function()
        return ui.page{ui.canvas{paint=paint,swipe=function(dir)
            if dir=="east" then prev();return true end
            if dir=="west" then cursor=math.min(api.chat.count(),cursor+1);page_index=1;reload();return true end
        end}}
    end}
    return leave
end
