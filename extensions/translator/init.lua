-- Translator: input and display hooks, background requests and error handling.
-- Incoming translations affect display only; outgoing text is translated
-- before it is committed to the conversation.
local function N_(msgid) return msgid end

return function(api)
    local passing = false
    local outgoing = {}
    local incoming = {}

    local function translate(text, language, on_done, on_error, on_cancel, urgent)
        local task, reason = api.generate{
            name = "translate",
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
        local item = { text = text, language = api.store.get("story") }
        outgoing[path] = item
        local function settle()
            if outgoing[path] ~= item then return false end
            outgoing[path] = nil
            return true
        end
        item.task = translate(text, item.language, function(result)
            if not settle() then return end
            if api.chat.path() ~= path or api.chat.draft(path) ~= text
                or api.store.get("story") ~= item.language or not api.store.get("outgoing") then
                api.ui.toast(api.t("The message was kept as a draft."), 4)
                return
            end
            passing = true
            local ok, reason = api.chat.send(result)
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

    local function find_message(message_id)
        if not message_id then return end
        for _, msg in ipairs(api.chat.messages()) do
            if msg.id == message_id then return msg end
        end
    end

    local function forget_pending(path, id)
        local work = incoming[path]
        local old = work and work[id]
        if not old then return end
        work[id] = nil
        if not next(work) then incoming[path] = nil end
        if old.task then api.cancel(old.task) end
    end

    local function translate_message(message_id, content)
        local path = api.chat.path()
        if not path or not message_id then return end
        forget_pending(path, message_id)
        local language = reading_language()
        local work = incoming[path] or {}
        incoming[path] = work
        local item = { content = content }
        work[message_id] = item
        local function settle()
            if work[message_id] ~= item then return false end
            work[message_id] = nil
            if not next(work) then incoming[path] = nil end
            return true
        end
        item.task = translate(content, language, function(result)
            if not settle() or api.chat.path() ~= path or reading_language() ~= language then return end
            local msg = find_message(message_id)
            if not msg or msg.content ~= content then return end
            if not api.chat.set_message_data(message_id, "translation",
                { text = result, source = content, language = language }) then
                failed(api.t("Could not save: ") .. result)
            end
        end, function(reason)
            if settle() then failed(reason) end
        end, settle)
    end

    api.events.on("generation.finished", function(event)
        if event.kind == "impersonate" or event.status ~= "done" or event.path ~= api.chat.path()
            or not api.store.get("incoming") then return end
        local messages = api.chat.messages()
        local msg = messages[#messages]
        if msg and msg.role == "assistant" then translate_message(msg.id, msg.content) end
    end)

    local function forget(event)
        if not event.id then return end
        local path = event.path or api.chat.path()
        if not path then return end
        forget_pending(path, event.id)
        if path == api.chat.path() and api.chat.message_data(event.id, "translation") then
            api.chat.set_message_data(event.id, "translation", nil)
        end
    end
    api.events.on("message.changed", forget)
    api.events.on("message.swiped", forget)
    api.events.on("message.deleted", forget)

    local function shown(message_id, source)
        local value = api.chat.message_data(message_id, "translation")
        if type(value) == "table" and value.source == source
            and value.language == reading_language() then return value.text end
        -- Legacy strings have no source/language provenance. Keep them on
        -- disk but don't display potentially stale text.
    end

    api.hooks.add("display", function(ctx, text)
        return shown(ctx.message_id, text)
    end)

    api.actions.add{ id = "toggle", where = { "message" },
        label = N_("Translate / show original"), translate_label = true,
        run = function(ctx)
            local msg = find_message(ctx.message_id)
            if not msg then return end
            if shown(msg.id, msg.content) then
                forget_pending(api.chat.path(), msg.id)
                api.chat.set_message_data(msg.id, "translation", nil)
                return
            end
            translate_message(msg.id, msg.content)
            api.ui.toast(api.t("Translating…"))
        end }
end
