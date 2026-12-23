-- From the project root: luajit tests/test_i18n.lua [path/to/ZenOS-4.4.2]
-- With a ZenOS checkout, run its actual translation wrapper and pt_BR PO.
-- Without it, model its lookup order without copying the ZenOS plugin.
local zen_dir = arg[1]
local checks = 0
local function eq(actual, expected, desc)
    assert(actual == expected, (desc or "comparison") .. ": expected "
        .. tostring(expected) .. ", got " .. tostring(actual))
    checks = checks + 1
end

local host_lang, host_changes = "pt_BR", 0
G_reader_settings = { readSetting = function(_, key)
    if key == "language" then return host_lang end
end }
local host = { current_lang = host_lang, translation = {}, context = {} }
local methods = {
    changeLang = function(lang)
        host_changes = host_changes + 1
        host.current_lang = lang
        host.translation, host.context = {}, {}
        return true
    end,
}
setmetatable(host, { __index = methods, __call = function(self, msgid)
    return self.translation[msgid] or msgid
end })
package.loaded.gettext = host

local function stub(name, values)
    package.loaded[name] = values or {}
end
-- No KOReader install is required. The test draws through the real Library
-- and Nav code, captures its labels, and runs the real extension registry.
local store = {}
local function empty_list() return {} end
stub("kt/files/storage", {
    list_character_files = empty_list, list_personas = empty_list,
    list_groups = empty_list, list_worlds = empty_list, list_presets = function() return { {}, {} } end,
    load_settings = function() return store end,
    kotavern_root = function() return "tests/i18n_fixture" end,
})
stub("kt/files/chat_repo")
stub("json")
stub("ffi/util", { realpath = function(path) return path end })
stub("ktui/primitives")
stub("ktui/theme")
stub("ktui/geom")
stub("ktui/icons")
local rows = {}
stub("ktui/kit", {
    u = function(x) return x end, pad = function() return 0 end,
    row_h = function() return 48 end, row = function(_, _, row) rows[row.id] = row end,
})
stub("ktui/scroll", { scrolled_list = function(_, _, items, _, _, _, _, _, _, _, draw)
    for i, item in ipairs(items) do draw(item, i * 48) end
end })

local function ignore() end
if zen_dir then
    stub("common/zen_logger", { new = function() return { info = ignore, warn = ignore } end })
    stub("libs/libkoreader-lfs", { attributes = function(path)
        local f = io.open(path, "rb")
        if not f then return end
        local size = f:seek("end")
        f:close()
        return { mode = "file", size = size, modification = 0 }
    end })
    assert(dofile(zen_dir .. "/common/i18n.lua").install())
else
    stub("gettext", setmetatable({}, {
        __index = host,
        __call = function(_, msgid)
            if msgid == "Presets" then return "Predefinições" end
            return host(msgid)
        end,
    }))
end
local native = require("gettext")
eq(native("Presets"), "Predefinições", "ZenOS wrapper/catalog before the plugin")
local native_mt = getmetatable(native)
local unchanged_changeLang = host.changeLang
local host_translations, host_contexts = host.translation, host.context
local host_presets = host.translation.Presets

local Library = require("ktui/screens/library")
local Nav = require("ktui/nav")
local I18n = require("kt/core/i18n")
local app = { state = { settings = {} } }
local function draw_library()
    Library.draw({ app = app }, nil, 0, 0, 800, 600, 0)
end

if I18n.install then I18n.install() end -- older code path, to reproduce the failure
draw_library()
eq(rows["library:presets"].title, "Presets", "Library heading (the original collision)")
eq(rows["library:presets"].subtitle, "2 presets", "translation before count interpolation")
eq(Nav.labels()[1], "Início", "label loaded before language is configured")
eq(native("Presets"), "Predefinições", "plugin does not replace ZenOS translations")

local actual_open = io.open
local reads = {}
io.open = function(path, mode)
    if path:match("%.po$") then
        local name = path:match("([^/]+%.po)$")
        local origin = path:find("i18n_fixture", 1, true) and "fixture" or "plugin"
        local key = origin .. "/" .. name
        reads[key] = (reads[key] or 0) + 1
        -- Inject a catalogue for a non-shipped locale to test contextual PO parsing.
        if origin == "plugin" and name == "fixture.po" then
            return actual_open("tests/i18n_fixture/context.po", mode)
        end
    end
    return actual_open(path, mode)
end

local Extensions = require("kt/platform/extensions")
local old_list = Extensions.list
local entry = {
    id = "i18n_fixture", name = "Translation fixture", enabled = true, bundled = false,
    dir = "tests/i18n_fixture", entry = "init.lua", locales = "locales",
}
local bundled = { "translator", "memory", "luathemes" }
Extensions.list = function()
    local list = { entry }
    for _, id in ipairs(bundled) do
        list[#list + 1] = {
            id = id, name = id, enabled = true, bundled = true,
            dir = "extensions/" .. id, entry = "init.lua",
        }
    end
    return list
end
local callback, requests = nil, 0
function app:extension_request(_, _, cb)
    requests, callback = requests + 1, cb
    return true
end
Extensions.load_all(app)
Extensions.list = old_list
for _, id in ipairs(bundled) do assert(Extensions.loaded_entry(id), id .. " failed to load") end
local loaded = assert(Extensions.loaded_entry(entry.id), "fixture failed to load")
local api = loaded.api
local state = assert(Extensions.service("i18n_fixture.state", 1))
local task = state.current()
eq(task.status, "running", "fixture has a pending task")
local function action(where, id)
    for _, item in ipairs(Extensions.actions(where, {})) do
        if item.id == id then return item.label end
    end
    error("action not found " .. id)
end
local themed = require("kt/platform/ext_api").registry("themes"):get("luathemes.diario")
assert(themed)
local function check(lang, own, fallback, label, translator)
    eq(api.language(), lang, "extension uses the plugin language")
    eq(api.t("Presets"), own, "extension overrides colliding key")
    eq(api.t("Library"), fallback, "extension falls back to KOTavern")
    eq(api.t("i18n-fixture:missing"), "i18n-fixture:missing", "extension falls back to source")
    eq(api.t("Language fixture"), label, "extension locale-only string")
    eq(state.native("Presets"), "Predefinições", "extension native gettext stays with host")
    eq(action("message", "translator.toggle"), translator, "bundled action updates without re-registering")
    local english = lang == "en"
    eq(themed.name, english and "Journal" or "Diário", "bundled theme label is live")
    eq(Extensions.screen("memory.panel").title, english and "Memory" or "Memória", "bundled screen title is live")
    eq(action("chat_menu", "i18n_fixture.literal"), "Library", "third-party action label stays literal")
    eq(Extensions.screen("i18n_fixture.literal").title, "Library", "third-party screen title stays literal")
    eq(action("chat_menu", "i18n_fixture.translated"), label, "external opt-in action follows language")
    eq(Extensions.screen("i18n_fixture.translated").title, label, "external opt-in title follows language")
    eq(require("kt/platform/ext_api").registry("themes"):get("i18n_fixture.translated").name,
        label, "external opt-in theme follows language")
    eq(Extensions.loaded_entry(entry.id), loaded, "extension instance not reloaded")
    eq(state.current(), task, "original task retained")
    eq(task.status, "running", "task not cancelled")
    eq(requests, 1, "no duplicate request")
    eq(host.changeLang, unchanged_changeLang, "host hook identity unchanged")
    eq(getmetatable(native), native_mt, "host metatable unchanged")
    eq(require("gettext"), native, "host require cache unchanged")
    eq(host.translation, host_translations, "host translation table identity unchanged")
    eq(host.context, host_contexts, "host context table identity unchanged")
    eq(host.translation.Presets, host_presets, "host translation entry unchanged")
    eq(host.current_lang, host_lang, "host language unchanged")
    eq(host_changes, 0, "changeLang never called")
end

local function check_pt()
    check("pt_BR", "Presets da extensão", "Biblioteca", "Rótulo da extensão", "Traduzir / mostrar original")
    draw_library()
    eq(rows["library:characters"].title, "Personagens")
    eq(Nav.labels()[1], "Início")
end
check_pt()
I18n.set_language("en")
check("en", "Extension presets", "Library", "Extension label", "Translate / show original")
draw_library()
eq(rows["library:characters"].title, "Characters")
eq(Nav.labels()[1], "Home")
I18n.set_language("pt_BR")
check_pt()
I18n.set_language(nil)
check_pt()
eq(reads["fixture/pt_BR.po"], 1, "reused extension pt_BR catalog")
eq(reads["fixture/en.po"], 1, "reused extension English catalog")
eq(reads["plugin/pt_BR.po"] or 0, 0, "reused KOTavern pt_BR catalog")
callback("fixture reply")
local completed_task, count = state.current()
eq(completed_task, task)
eq(task.status, "done", "task executed through the original callback")
eq(count, 1, "extension state preserved through switch")
eq(task.result, "fixture reply")
I18n.set_language("pt_BR")
host_lang = "es"
eq(api.language(), "pt_BR", "explicit preference ignores host selection")
I18n.set_language(nil)
eq(api.language(), "es", "follow system uses the new host selection")
eq(Nav.labels()[1], "Inicio", "already-loaded navigation follows the new host selection")
host_lang = "C"
eq(api.language(), "en", "KOReader's default English setting uses the plugin's language code")
eq(api.t("Presets"), "Extension presets", "the C setting selects the extension's en.po")
host_lang = nil
host.current_lang = "C"
eq(api.language(), "en", "KOReader's unsaved default language also uses the English catalogue")
eq(api.t("Presets"), "Extension presets", "the C host locale selects the extension's en.po")
eq(host.current_lang, "C", "mapping KOReader's locale does not change it")
host.current_lang = "pt_BR"
host_lang = "pt-BR"
eq(api.language(), "pt_BR", "BCP 47 variant follows the Brazilian catalogue")
eq(api.t("Presets"), "Presets da extensão")
host_lang = "pt_BR.UTF-8"
eq(api.language(), "pt_BR", "POSIX encoding suffix is stripped")
I18n.set_language("zh-Hans-CN")
eq(api.language(), "zh_CN", "Simplified Chinese script alias")
I18n.set_language("en_US.UTF-8")
eq(api.language(), "en_US")
I18n.set_language("C.UTF-8")
eq(api.language(), "en")
host_lang = "pt_BR"
I18n.set_language("fixture")
eq(I18n.t("Open"), "Abrir")
eq(I18n.pgettext("conversation state", "Open"), "Aberta")
eq(I18n.pgettext("other context", "Open"), "Open")
eq(I18n.pgettext("multiple lines", "Empty %s"):format("A"), "Vazio: A")
eq(I18n.read_po("tests/i18n_fixture/context.po").Open, "Abrir")
api.t("Open")
api.t("Open")
eq(reads["fixture/fixture.po"], 1, "reused missing extension catalogue")
I18n.set_language("en")
local Excerpt = require("kt/app/excerpt")
local button
Excerpt.register({ ui = { highlight = { addToHighlightDialog = function(_, _, fn) button = fn end } } })
eq(button().text, "Send to KOTavern")
I18n.set_language(nil)
eq(button().text, "Enviar ao KOTavern")
eq(Excerpt.compose("Text", "Book"), "De Book:\n> Text\n\n")
io.open = actual_open

print(("i18n: %d checks passed (%s)"):format(checks, zen_dir and "ZenOS wrapper" or "ZenOS model"))
