return function(api)
    local completed = 0
    local task, err = api.generate{
        messages = { { role = "user", content = "Fixture; do not send to a provider" } },
        on_done = function() completed = completed + 1 end,
    }
    assert(task, err)
    api.actions.add{
        id = "literal", label = "Library", where = { "chat_menu" },
        run = function() return api.language() end,
    }
    api.screens.register{
        id = "literal", title = "Library", where = { "library" },
        build = function() return api.ui.page{} end,
    }
    api.actions.add{
        id = "translated", label = "Language fixture", translate_label = true,
        where = { "chat_menu" }, run = function() end,
    }
    api.screens.register{
        id = "translated", title = "Language fixture", translate_title = true,
        where = { "library" }, build = function() return api.ui.page{} end,
    }
    api.themes.register{
        id = "translated", name = "Language fixture", translate_name = true,
        list = { message = function(m) return m.body(0, 0, m.w) end },
    }
    api.services.provide("i18n_fixture.state", 1, {
        current = function() return task, completed end,
        native = function(msgid) return require("gettext")(msgid) end,
    })
end
