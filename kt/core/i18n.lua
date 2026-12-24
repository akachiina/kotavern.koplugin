local I18n = {}
local ok_logger, logger = pcall(require, "logger")

-- Resolve the module directory while its relative source path is valid.
-- Catalog lookup must keep working if the process later changes directory.
local function resolve_plugin_dir()
    local dir = (debug.getinfo(1, "S").source:match("^@(.+)/kt/core/[^/]+%.lua$") or ".")
    if dir:sub(1, 1) ~= "/" then
        local ok, absolute = pcall(function()
            return require("ffi/util").realpath(dir)
        end)
        if ok and type(absolute) == "string" and absolute ~= "" then
            return absolute
        end
    end
    return dir
end
local plugin_dir = resolve_plugin_dir()
local function log_info(...)
    if ok_logger and logger and logger.info then
        logger.info(...)
    end
end

local function unescape(value)
    return tostring(value or "")
        :gsub("\\n", "\n")
        :gsub("\\t", "\t")
        :gsub('\\"', '"')
        :gsub("\\\\", "\\")
end

local function parse_po(path)
    local f = io.open(path, "r")
    if not f then
        return nil, nil, 0
    end

    local translations = {}
    local contexts = {}
    local ctx, id, str
    local in_ctx, in_id, in_str = false, false, false

    local function flush()
        if id and id ~= "" and str and str ~= "" then
            if ctx and ctx ~= "" then
                if not contexts[ctx] then
                    contexts[ctx] = {}
                end
                contexts[ctx][id] = str
            else
                translations[id] = str
            end
        end
        ctx, id, str = nil, nil, nil
        in_ctx, in_id, in_str = false, false, false
    end

    for raw_line in f:lines() do
        local line = raw_line:match("^%s*(.-)%s*$")
        if line == "" or line:match("^#") then
            if line == "" then
                flush()
            end
        elseif line:match("^msgctxt%s+\"") then
            flush()
            ctx = unescape(line:match('^msgctxt%s+"(.*)"') or "")
            in_ctx, in_id, in_str = true, false, false
        elseif line:match("^msgid%s+\"") then
            if not in_ctx then
                flush()
            end
            id = unescape(line:match('^msgid%s+"(.*)"') or "")
            in_ctx, in_id, in_str = false, true, false
        elseif line:match("^msgstr%s+\"") then
            str = unescape(line:match('^msgstr%s+"(.*)"') or "")
            in_ctx, in_id, in_str = false, false, true
        elseif line:match('^"') then
            local cont = unescape(line:match('^"(.*)"') or "")
            if in_ctx and ctx then
                ctx = ctx .. cont
            elseif in_id and id then
                id = id .. cont
            elseif in_str and str then
                str = str .. cont
            end
        end
    end

    flush()
    f:close()

    local count = 0
    for _ in pairs(translations) do
        count = count + 1
    end
    for _, msgs in pairs(contexts) do
        for _ in pairs(msgs) do
            count = count + 1
        end
    end
    return translations, contexts, count
end

local function detect_lang()
    local lang = G_reader_settings and G_reader_settings.readSetting and G_reader_settings:readSetting("language")
    if type(lang) == "string" and lang ~= "" then
        return lang
    end
    -- With no saved setting, KOReader may have obtained the locale from
    -- Android or LANGUAGE rather than LANG. Reading it does not change it.
    local host = package.loaded.gettext
    if type(host) == "table" and type(host.current_lang) == "string" and host.current_lang ~= "" then
        return host.current_lang
    end
    local env = os.getenv("LANGUAGE") or os.getenv("LC_ALL") or os.getenv("LC_MESSAGES") or os.getenv("LANG") or ""
    return env ~= "" and env or "en"
end

local function load_for_lang(lang)
    if not lang or lang == "en" or lang:match("^en_") then
        return nil, nil
    end
    local function try(name)
        local path = plugin_dir .. "/locales/" .. name .. ".po"
        local translations, contexts, count = parse_po(path)
        if translations and count and count > 0 then
            log_info("kotavern i18n: loaded " .. path .. " - " .. tostring(count) .. " entries")
            return translations, contexts
        end
        return nil, nil
    end

    local translations, contexts = try(lang)
    if translations then
        return translations, contexts
    end

    local prefix = lang:match("^([a-zA-Z]+)")
    if prefix and prefix ~= lang then
        return try(prefix)
    end
    return nil, nil
end

-- The host owns its gettext instance, including any wrappers from other
-- plugins. Keep our preference and parsed catalogues separate from it.
local preference, initialized
local catalogues = {}

function I18n.set_language(lang)
    preference = type(lang) == "string" and lang ~= "" and lang or nil
    initialized = true
end

local function normalize_lang(lang)
    -- System providers and imported settings can use POSIX locale suffixes
    -- or BCP 47 separators; keep the host's locale untouched.
    lang = tostring(lang or "en"):match("^([^:.@]+)") or "en"
    local normalized = lang:gsub("-", "_")
    local lower = normalized:lower()
    if lower == "c" or lower == "posix" then return "en" end
    if lower == "pt_br" then return "pt_BR" end
    if lower == "zh_cn" or lower == "zh_hans" or lower == "zh_hans_cn" then return "zh_CN" end
    return normalized
end

function I18n.get_lang()
    if not initialized then
        -- The reader's selection menu can ask before the app has opened.
        I18n.set_language(require("kt/files/storage").load_settings().plugin_lang)
    end
    return normalize_lang(preference or detect_lang())
end

local function catalogue()
    local lang = I18n.get_lang()
    if catalogues[lang] == nil then
        local texts, contexts = load_for_lang(lang)
        catalogues[lang] = texts and { texts = texts, contexts = contexts } or false
    end
    return catalogues[lang]
end

function I18n.t(msgid)
    local c = catalogue()
    return c and c.texts[msgid] or msgid
end

function I18n.pgettext(context, msgid)
    local c = catalogue()
    local texts = c and c.contexts[context]
    return texts and texts[msgid] or msgid
end

-- One .po file as msgid -> msgstr (extensions ship their own catalogues).
function I18n.read_po(path)
    return (parse_po(path))
end

-- Package catalogues follow the host's exact-then-base convention. Resolve
-- only one catalogue (no cross-region guesses). The caller supplies the
-- path reader, so manifest-only discovery can enforce its file checks.
function I18n.package_catalogue(lang, read)
    if type(lang) ~= "string" or not lang:match("^[%w_-]+$") then return nil end
    local catalog = read(lang)
    if catalog and next(catalog) then return catalog end
    local prefix = lang:match("^([a-zA-Z]+)")
    if prefix and prefix ~= lang then return read(prefix) end
    return catalog
end

return I18n
