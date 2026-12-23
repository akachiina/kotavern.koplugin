-- Translator: input and display hooks, background requests and error handling.
-- Incoming translations affect display only; outgoing text is translated
-- before it is committed to the conversation.
local function N_(msgid) return msgid end

return function(api)
    local passing = false
    local sent_original
    local outgoing = {}
    local incoming = {}

    local function translation_connection()
        local id = api.store.get("connection_id")
        return type(id) == "string" and id ~= "" and id or nil
    end

    -- The original text remains canonical; ST and other importers understand
    -- display_text, while our own record guards the translation's provenance.
    local function source_for(msg, reasoning)
        if reasoning then return msg.reasoning end
        return msg.content
    end

    local function update_translation(message_id, record, source, swipe_id, reasoning)
        local function update(extra)
            extra.extensions = extra.extensions or {}
            local own = extra.extensions.translator or {}
            extra.extensions.translator = own
            if record then record.st_display = true end
            if reasoning then
                own.reasoning_translation = record
                extra.reasoning_display_text = record and record.text or nil
            else
                own.translation = record
                extra.display_text = record and record.text or nil
                if not record then
                    own.reasoning_translation = nil
                    extra.reasoning_display_text = nil
                end
            end
        end
        local msg = api.chat.message(message_id)
        if not msg or msg.is_streaming
            or source_for(msg, reasoning) ~= source or msg.swipe_id ~= swipe_id then return false end
        if api.chat.update_message_extra then
            return api.chat.update_message_extra(message_id, update)
        end
        return api.chat.update_messages(function(messages)
            for _, m in ipairs(messages) do
                if m.id == message_id and source_for(m, reasoning) == source and m.swipe_id == swipe_id then
                    m.extra = m.extra or {}
                    update(m.extra)
                    return true
                end
            end
            return false
        end)
    end

    local function translate(text, language, on_done, on_error, on_cancel, urgent)
        local task, reason = api.generate{
            name = "translate",
            indicator = api.t("Translating…"),
            connection_id = translation_connection(),
            messages = {
                { role = "system", content = "Translate the user's text to " .. language
                    .. ". Keep the formatting. Answer with the translation only." },
                { role = "user", content = text },
            },
            opts = { max_tokens = 1200 },
            urgent = urgent,
            on_done = function(result)
                if type(result) ~= "string" or not result:find("%S") then return on_error("empty answer") end
                on_done(result)
            end,
            on_error = on_error,
            on_cancel = on_cancel,
        }
        if not task then on_error(reason) end
        return task
    end

    local function failed(reason)
        api.ui.toast(api.t("Translation failed: ") .. tostring(reason), 4)
    end

    local function story_language()
        local chosen = api.store.get("story")
        return type(chosen) == "string" and chosen:find("%S") and chosen or "English"
    end

    -- Persist the source before holding the input. A cancelled, failed or
    -- stale request leaves the original draft ready to edit in the composer.
    api.hooks.add("input", function(ctx, text)
        if passing or not api.store.get("outgoing") then return end
        local path = ctx.path
        if not path then return end
        local previous = outgoing[path]
        local old = api.chat.draft(path)
        -- The composer may already contain a recovered draft. If a different
        -- caller submits another text, preserve both rather than replacing it.
        local draft = old ~= "" and old ~= text
            and old .. "\n\n" .. text or text
        if not api.chat.set_draft(draft, path, old) then
            ctx:cancel("translating")
            failed(api.t("Could not save: ") .. text)
            return
        end
        ctx:cancel("translating")
        if previous then
            outgoing[path] = nil
            if previous.task then api.cancel(previous.task) end
        end
        if draft ~= text then
            api.ui.toast(api.t("The message was kept as a draft."), 4)
            return
        end
        local item = { text = text, language = story_language() }
        outgoing[path] = item
        local function settle()
            if outgoing[path] ~= item then return false end
            outgoing[path] = nil
            return true
        end
        item.task = translate(text, item.language, function(result)
            if not settle() then return end
            if api.chat.path() ~= path or api.chat.draft(path) ~= text
                or story_language() ~= item.language or not api.store.get("outgoing") then
                api.ui.toast(api.t("The message was kept as a draft."), 4)
                return
            end
            passing = true
            sent_original = { path = path, source = result, text = text }
            local ok, reason = api.chat.send(result)
            sent_original = nil
            passing = false
            if ok then
                api.chat.set_draft(nil, path, text)
            else
                failed(reason)
            end
        end, function(reason)
            if settle() then failed(reason) end
        end, settle, true)
    end)

    -- Empty means the interface language.
    local function reading_language()
        local chosen = api.store.get("language")
        if type(chosen) == "string" and chosen:find("%S") then return chosen end
        return "the language with the code " .. api.language()
    end

    -- The message-added event occurs within the normal send pipeline. Keep
    -- the text actually sent to the model untouched, and export the user's
    -- original as the display text, like ST.
    api.events.on("message.added", function(event)
        if not sent_original or sent_original.path ~= event.path then return end
        local msg = api.chat.message(event.id)
        if not msg or msg.role ~= "user" or msg.content ~= sent_original.source then return end
        update_translation(msg.id, { text = sent_original.text, source = msg.content,
            swipe_id = msg.swipe_id, original_input = true }, msg.content, msg.swipe_id)
    end)

    local function forget_pending(path, id)
        local work = incoming[path]
        local old = work and work[id]
        if not old then return end
        work[id] = nil
        if not next(work) then incoming[path] = nil end
        if old.task then api.cancel(old.task) end
        if old.done then old.done() end
    end

    local shown
    local function translate_message(msg, done, only_missing)
        local message_id, swipe_id = msg.id, msg.swipe_id
        local path = api.chat.path()
        if not path or not message_id then if done then done() end; return end
        forget_pending(path, message_id)
        local language = reading_language()
        local work = incoming[path] or {}
        incoming[path] = work
        local item = { done = done, index = 0 }
        work[message_id] = item
        local fields = {}
        for _, reasoning in ipairs({false,true}) do
            local source = source_for(msg, reasoning)
            if type(source) == "string" and source:find("%S")
                and (not only_missing or not shown(msg, source, reasoning)) then
                fields[#fields+1] = {source=source, reasoning=reasoning}
            end
        end
        local function finish()
            if work[message_id] ~= item then return end
            work[message_id] = nil
            if not next(work) then incoming[path] = nil end
            if done then done() end
        end
        local function next_field()
            if work[message_id] ~= item then return end
            local live = api.chat.message(message_id)
            if not live or live.swipe_id ~= swipe_id or live.is_streaming
                or api.chat.path() ~= path or reading_language() ~= language then
                finish(); return
            end
            item.index = item.index + 1
            local index = item.index
            local field = fields[index]
            if not field then finish(); return end
            local source, reasoning = field.source, field.reasoning
            if source_for(live, reasoning) ~= source then finish(); return end
            local task = translate(source, language, function(result)
                if work[message_id] ~= item or item.index ~= index then return end
                if api.chat.path() ~= path or reading_language() ~= language then finish(); return end
                local current = api.chat.message(message_id)
                if not current or current.is_streaming or current.swipe_id ~= swipe_id
                    or source_for(current, reasoning) ~= source then finish(); return end
                if not update_translation(message_id,
                    { text=result, source=source, language=language, swipe_id=swipe_id },
                    source, swipe_id, reasoning) then
                    failed(api.t("Could not save: ") .. result)
                end
                next_field()
            end, function(reason)
                if work[message_id] == item and item.index == index then
                    failed(reason); next_field()
                end
            end, function()
                if work[message_id] == item and item.index == index then finish() end
            end)
            -- A synchronous provider can settle before generate returns.
            if work[message_id] == item and item.index == index then item.task = task end
        end
        next_field()
        return item.task
    end

    api.events.on("generation.finished", function(event)
        if event.kind == "impersonate" or event.status ~= "done" or event.path ~= api.chat.path()
            or not api.store.get("incoming") then return end
        local msg = api.chat.message(event.message_id)
        if msg and msg.role == "assistant" then translate_message(msg) end
    end)

    local function forget(event)
        if not event.id then return end
        local path = event.path or api.chat.path()
        if not path then return end
        forget_pending(path, event.id)
        if path ~= api.chat.path() then return end
        local msg = api.chat.message(event.id)
        if not msg then return end
        for _, reasoning in ipairs({false,true}) do
            local key = reasoning and "reasoning_translation" or "translation"
            local record = api.chat.message_data(event.id, key)
            if type(record) == "table" and (record.source ~= source_for(msg, reasoning)
                or (record.swipe_id ~= nil and record.swipe_id ~= msg.swipe_id)) then
                api.chat.set_message_data(msg.id, key, nil)
            end
        end
    end
    api.events.on("message.changed", forget)
    api.events.on("message.swiped", forget)
    api.events.on("message.deleted", forget)

    shown = function(msg, source, reasoning)
        if not msg or msg.is_streaming or type(source) ~= "string"
            or source_for(msg, reasoning) ~= source then return end
        local extra = msg.extra or {}
        local own = type(extra.extensions) == "table" and extra.extensions.translator
        local value = type(own) == "table" and own[reasoning and "reasoning_translation" or "translation"] or nil
        local display_field = reasoning and "reasoning_display_text" or "display_text"
        if type(value) == "table" then
            if value.source == source and (value.swipe_id == nil or value.swipe_id == msg.swipe_id)
                and type(value.text) == "string" and value.text:find("%S")
                and (not value.st_display or extra[display_field] == value.text)
                and (value.original_input or value.language == reading_language()) then
                return value.text
            end
        end
        if value == nil or (type(value) == "table" and (value.source ~= source
            or (value.swipe_id ~= nil and value.swipe_id ~= msg.swipe_id))) then
            -- Imported ST files have no recorded target language. Their
            -- display_text belongs to the active source/swipe, not a new
            -- translation in the chosen language. The host invalidates it
            -- when that source changes. Never infer language from the text.
            local imported = extra[display_field]
            if type(imported) == "string" and imported:find("%S") then return imported end
        end
        -- Legacy private strings have no provenance. Preserve but never show.
    end

    api.hooks.add("display", function(ctx, text)
        return shown(api.chat.message(ctx.message_id), text)
    end)

    if api.hooks.list then
        for _, name in ipairs(api.hooks.list()) do
            if name == "reasoning.display" then
                api.hooks.add(name, function(ctx, text)
                    return shown(api.chat.message(ctx.message_id), text, true)
                end)
                break
            end
        end
    end

    local function fully_translated(msg)
        return shown(msg, msg.content) and
            (type(msg.reasoning) ~= "string" or not msg.reasoning:find("%S") or shown(msg,msg.reasoning,true))
    end

    api.actions.add{ id = "toggle", where = { "message" },
        label = N_("Translate / show original"), translate_label = true,
        run = function(ctx)
            local msg = api.chat.message(ctx.message_id)
            if not msg then return end
            if shown(msg, msg.content) or shown(msg, msg.reasoning, true) then
                forget_pending(api.chat.path(), msg.id)
                if not update_translation(msg.id, nil, msg.content, msg.swipe_id) then
                    failed(api.t("Could not save: ") .. msg.content)
                end
                return
            end
            translate_message(msg)
            api.ui.toast(api.t("Translating…"))
        end }

    local batch
    local function stop_batch()
        local previous = batch
        batch = nil
        if previous and previous.message_id then forget_pending(previous.path, previous.message_id) end
    end
    api.events.on("chat.opened", function(event)
        if batch and batch.path ~= event.path then stop_batch() end
    end)

    api.actions.add{ id = "translate_chat", where = {"chat_menu"},
        label = N_("Translate chat"), translate_label = true,
        run = function()
            if batch then return end
            local path = api.chat.path()
            if not path then return end
            local ids = {}
            for _, msg in ipairs(api.chat.messages()) do
                if (msg.role == "user" or msg.role == "assistant") and msg.id and msg.content:find("%S")
                    and not fully_translated(msg) then ids[#ids+1] = msg.id end
            end
            if #ids == 0 then return end
            api.ui.confirm{title=api.t("Translate chat"),
                text=api.t("Translate each untranslated message using the configured connection?"),
                on_ok=function()
                    if batch or api.chat.path() ~= path then return end
                    local work = {path=path, language=reading_language(), index=1}
                    batch = work
                    local function next_message()
                        if batch ~= work then return end
                        if api.chat.path() ~= path or work.language ~= reading_language() then stop_batch(); return end
                        while work.index <= #ids do
                            local msg = api.chat.message(ids[work.index])
                            work.index = work.index + 1
                            if msg and not fully_translated(msg) and msg.content:find("%S") then
                                -- Defer the next item: synchronous providers can
                                -- settle before translate_message returns.
                                work.message_id = msg.id
                                translate_message(msg, function() api.defer(next_message) end, true)
                                return
                            end
                        end
                        batch = nil
                    end
                    next_message()
                end}
        end }
    api.actions.add{ id = "cancel_chat", where = {"chat_menu"},
        label = N_("Cancel chat translation"), translate_label = true,
        run = stop_batch }
    api.actions.add{ id = "clear_chat", where = {"chat_menu"},
        label = N_("Show original chat"), translate_label = true,
        run = function()
            local path = api.chat.path()
            if not path then return end
            api.ui.confirm{title=api.t("Show original chat"),
                text=api.t("Remove displayed translations from this chat?"),
                on_ok=function()
                    if api.chat.path() ~= path then return end
                    stop_batch()
                    local work = incoming[path] or {}
                    for id in pairs(work) do forget_pending(path, id) end
                    local ok, reason = api.chat.update_messages(function(messages)
                        local function clear(extra)
                            if type(extra) ~= "table" then return end
                            extra.display_text, extra.reasoning_display_text = nil, nil
                            local own = type(extra.extensions) == "table" and extra.extensions.translator
                            if type(own) == "table" then own.translation, own.reasoning_translation = nil, nil end
                        end
                        for _, msg in ipairs(messages) do
                            clear(msg.extra)
                            if api.chat.swipe_extra then
                                for i = 1, #(msg.swipes or {}) do clear(api.chat.swipe_extra(msg, i)) end
                            end
                        end
                    end)
                    if not ok then failed(reason) end
                end}
        end }

    if api.connections then
        api.screens.register{
            id = "preferences", title = N_("Translator"), translate_title = true,
            where = { "settings" }, build = function()
                local ui, t = api.ui, api.t
                local languages = { "English", "Portuguese (Brazil)", "Spanish", "French",
                    "German", "Italian", "Japanese", "Korean", "Chinese (Simplified)" }
                local function selected_language(key)
                    if key == "story" then return story_language() end
                    local value = api.store.get("language")
                    return type(value) == "string" and value:find("%S") and value or ""
                end
                local function language_label(value)
                    if value == "" then return t("Interface language") end
                    for _, language in ipairs(languages) do
                        if value == language then return t(language) end
                    end
                    return value
                end
                local function save(key,value)
                    if api.store.set(key,value) then ui.reload()
                    else ui.toast(t("Could not save settings.")) end
                end
                local function language_row(label,key)
                    return {kind="action",text=t(label),chevron=true,
                        value=function() return language_label(selected_language(key)) end,
                        on_tap=function()
                            local current=selected_language(key)
                            local actions={}
                            local function option(value)
                                actions[#actions+1]={label=language_label(value),checked=current==value,
                                    on_tap=function() save(key,value) end}
                            end
                            if key=="language" then option("") end
                            local known=current==""
                            for _, language in ipairs(languages) do
                                option(language)
                                if current==language then known=true end
                            end
                            if not known then option(current) end
                            actions[#actions+1]={label=t("Other language…"),on_tap=function()
                                ui.input(t(label),current,t("Enter the name of a language."),t("Save"),function(value)
                                    value=type(value)=="string" and value:match("^%s*(.-)%s*$") or ""
                                    if value=="" then
                                        ui.toast(t("Enter the name of a language."))
                                        return
                                    end
                                    save(key,value)
                                end)
                            end}
                            ui.sheet{title=t(label),actions=actions}
                        end}
                end
                local function toggle(label,key,default)
                    local ref=api.store.ref(key,default)
                    return {kind="toggle",text=t(label),get=ref.get,set=function(value)
                        save(key,value)
                    end}
                end
                local function connection_name()
                    local selected = translation_connection()
                    if not selected then return t("Current connection") end
                    for _, conn in ipairs(api.connections.list()) do
                        if conn.id == selected then return conn.name or conn.model_id or conn.id end
                    end
                    return t("Connection unavailable")
                end
                return ui.page{sections={
                    {text=t("Received replies"),rows={
                        toggle("Translate new replies","incoming",true),
                        language_row("Reading target language","language"),
                        {kind="text",text=t("Only the displayed text changes."),subtext=t("The original stays in the conversation.")},
                    }},
                    {text=t("Outgoing messages"),rows={
                        toggle("Translate before sending","outgoing",false),
                        language_row("Sending target language","story"),
                        {kind="text",text=t("The model receives the translation."),subtext=t("You keep seeing what you typed.")},
                    }},
                    {text=t("Translation service"),rows={{
                        kind="action",text=t("Translation connection"),chevron=true,value=connection_name,on_tap=function()
                            local selected=translation_connection()
                            local actions={{label=t("Current connection"),checked=selected==nil,
                                on_tap=function() save("connection_id","") end}}
                            for _,conn in ipairs(api.connections.list()) do
                                local id=conn.id
                                if id then actions[#actions+1]={
                                    label=conn.name or conn.model_id or id,checked=id==selected,
                                    on_tap=function() save("connection_id",id) end,
                                } end
                            end
                            ui.sheet{title=t("Translation connection"),actions=actions}
                        end,
                    }}},
                }}
            end,
        }
    end
end
