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
    api.services.provide("i18n_fixture.state", 1, {
        current = function() return task, completed end,
        native = function(msgid) return require("gettext")(msgid) end,
    })
end
