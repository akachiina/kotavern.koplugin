-- Translator: input and display hooks, background requests and error handling.
-- The chat file keeps the original text; only the screen shows the translation.
local function N_(msgid) return msgid end

return function(api)
    local passing = false

    local function translate(text, language, on_done, on_error)
        local task, reason = api.generate{
            name = "translate",
            messages = {
                { role = "system", content = "Translate the user's text to " .. language
                    .. ". Keep the formatting. Answer with the translation only." },
                { role = "user", content = text },
            },
            opts = { max_tokens = 1200 },
            on_done = function(result)
                if result == "" then return on_error("empty answer") end
                on_done(result)
            end,
            on_error = on_error,
        }
        if not task then on_error(reason) end
    end

    local function failed(reason)
        api.ui.toast(api.t("Translation failed: ") .. tostring(reason), 4)
    end

    local function deliver(text, path)
        if api.chat.path() ~= path then
            api.ui.toast(api.t("The chat changed. Not sent: ") .. text, 6)
            return
        end
        passing = true
        local ok, reason = api.chat.send(text)
        passing = false
        if not ok then api.ui.toast(tostring(reason) .. "\n" .. text, 6) end
    end

    -- Hold the typed message, translate it, then send the translation. When the
    -- translation fails the original goes out: typed text is never lost.
    api.hooks.add("input", function(ctx, text)
        if passing or not api.store.get("outgoing") then return end
        local path = ctx.path
        ctx:cancel("translating")
        translate(text, api.store.get("story"),
            function(result) deliver(result, path) end,
            function(reason)
                failed(reason)
                deliver(text, path)
            end)
    end)

    -- Empty means the interface language.
    local function reading_language()
        local chosen = api.store.get("language")
        if type(chosen) == "string" and chosen:find("%S") then return chosen end
        return "the language with the code " .. api.language()
    end

    local function translate_message(message_id, content)
        translate(content, reading_language(), function(result)
            api.chat.set_message_data(message_id, "translation", result)
        end, failed)
    end

    api.events.on("generation.finished", function(event)
        if event.status ~= "done" or event.path ~= api.chat.path() or not api.store.get("incoming") then
            return
        end
        local messages = api.chat.messages()
        local msg = messages[#messages]
        if msg and msg.role == "assistant" then translate_message(msg.id, msg.content) end
    end)

    -- An edited or swiped message no longer matches its translation.
    local function forget(event)
        if event.id and api.chat.message_data(event.id, "translation") then
            api.chat.set_message_data(event.id, "translation", nil)
        end
    end
    api.events.on("message.changed", forget)
    api.events.on("message.swiped", forget)

    api.hooks.add("display", function(ctx)
        return api.chat.message_data(ctx.message_id, "translation")
    end)

    api.actions.add{ id = "toggle", where = { "message" },
        label = N_("Translate / show original"), translate_label = true,
        run = function(ctx)
            if api.chat.message_data(ctx.message_id, "translation") then
                api.chat.set_message_data(ctx.message_id, "translation", nil)
                return
            end
            for _i, msg in ipairs(api.chat.messages()) do
                if msg.id == ctx.message_id then
                    translate_message(msg.id, msg.content)
                    api.ui.toast(api.t("Translating…"))
                    return
                end
            end
        end }
end
