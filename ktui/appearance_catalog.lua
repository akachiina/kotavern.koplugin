-- The two native look stores remain independent of the optional extension
-- renderer. A gallery entry is a temporary presentation model, never a setting.
local _ = require("kt/core/i18n").t
local Catalog = {}

function Catalog.mode(kind) return kind == "book" and "book" or "list" end
function Catalog.extension_key(kind) return "lua_" .. Catalog.mode(kind) .. "_theme" end

function Catalog.native_id(app, kind, scope)
    local s = app.state
    if scope == "chat" and app:appearance_has_chat() then
        local value
        if kind == "book" then value=s.current_chat_book_theme_id else value=s.current_chat_bubble_theme_id end
        if type(value)=="string" and value~="" then return value,"chat" end
    end
    local id
    if kind=="book" then id=s.settings.book_theme_id else id=s.settings.bubble_theme_id end
    if type(id)=="string" and id~="" then return id,"global" end
    return nil,"global"
end

function Catalog.list(app,kind)
    local Store=require("kt/files/storage")
    local book=kind=="book"
    local list={}
    local names={["builtin:default"]=_("Default"),["builtin:novel"]=_("Novel"),["builtin:compact"]=_("Compact")}
    local function add(entry,source)
        list[#list+1]={id=entry.id,name=book and names[entry.id] or entry.name,
            theme=entry.theme,source=source}
    end
    local builtins=book and require("kt/modes/book/theme").BUILTINS() or require("ktui/chat_theme").BUILTINS()
    for _,e in ipairs(builtins) do add(e,"builtin") end
    if not book then
        for _,e in ipairs(require("ktui/theme_pack").list()) do add(e,"pack") end
    end
    for _,e in ipairs((book and Store.list_book_themes() or (not book and Store.list_chat_themes())) or {}) do
        add(e,"user")
    end
    local s=app.state.settings
    if s.debug_mode and s.experimental_lua_themes then
        local API=require("kt/platform/ext_api")
        local key,mode=Catalog.extension_key(kind),Catalog.mode(kind)
        for _,spec in ipairs(API.registry("themes"):list()) do
            if spec[mode] then
                -- Resolve through the public host selector, including callback
                -- failure gating. Do not write a setting simply to preview it.
                local renderer=API.theme({debug_mode=true,experimental_lua_themes=true,[key]=spec.id},mode)
                if renderer then list[#list+1]={id="extension:"..spec.id,extension_id=spec.id,
                    name=spec.name,source="extension",renderer=renderer} end
            end
        end
    end
    return list
end

function Catalog.find(list,id)
    for _,e in ipairs(list) do if e.id==id then return e end end
end

function Catalog.resolve(app,kind,list,scope)
    local id,where=Catalog.native_id(app,kind,scope)
    local base=Catalog.find(list,id)
    if not base then
        -- Missing/deleted looks use the same fallback as the live mode.
        -- A legacy Book may have customized native reader settings without a named look.
        if kind=="book" then
            base={id=nil,source="settings",name=_("Default"),theme=require("kt/modes/book/theme").from_settings(app.state.settings)}
        else base=Catalog.find(list,"builtin:script") end
    end
    local key=Catalog.extension_key(kind)
    local ext=Catalog.find(list,"extension:"..tostring(app.state.settings[key] or ""))
    return base,where,ext
end

function Catalog.source(entry)
    if entry.source=="builtin" then return _("Built into KOTavern")
    elseif entry.source=="extension" then return _("From an extension")
    elseif entry.source=="pack" then return _("Installed theme pack")
    elseif entry.source=="settings" then return _("Book settings")
    else return _("My themes") end
end

return Catalog
