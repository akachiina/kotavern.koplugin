---@param api KOTavernAPI
return function(api)
    api.screens.register{
        id = "note",
        title = "Reading Note",
        where = { "chat_menu" },
        book_overlay = api.has("screens.book_overlay"),
        build = function(ctx)
            return api.ui.page{
                api.ui.text(api.store.chat.get("note", "", ctx.path)),
                api.ui.button("Read note", function()
                    local text=api.store.chat.get("note","",ctx.path)
                    if api.has("ui.read") then api.ui.read{title="Reading Note",text=text}
                    else api.ui.toast(text) end
                end),
                api.ui.button("Edit note", function()
                    local latest = api.chat.messages(math.max(1,api.chat.count()),1)[1]
                    local options = api.has("ui.input.context") and latest and {context=latest.content} or nil
                    api.ui.input("Reading Note", api.store.chat.get("note", "", ctx.path),
                        "A note for this conversation", "Save", function(value)
                            if api.chat.path() ~= ctx.path then return end
                            local ok = api.store.chat.set("note", value, ctx.path)
                            if not ok then
                                api.ui.toast("Could not save note")
                                return
                            end
                            api.ui.reload()
                        end, true, options)
                end),
            }
        end,
    }
    api.hooks.add("prompt.build", function(ctx, prompt)
        if not api.store.get("inject", false) or not ctx.path then return end
        local note = api.store.chat.get("note", "", ctx.path)
        if note ~= "" then
            prompt.blocks[#prompt.blocks + 1] = { text = note, position = "depth", depth = 2, role = 0 }
        end
    end)
end
