-- KtBookTheme: the Book-mode look.
--
-- The Book mode is rendered by KOReader's own reader (crengine), so its look
-- is NOT the chat theme: it is a mix of reader settings (font, size, line
-- spacing, margins - written per document) and the generated HTML (the
-- structure of the book: cover, message titles, separators, spoilers...).
--
-- This module is the pure-data twin of ktui/chat_theme.lua: the schema, the
-- normalization, the signature and the presets. No UI, no reader, no
-- gettext - the labels are plain English here and are translated by the UI
-- that paints them (an empty override means "use the translated default").
--
-- Public surface:
--   BookTheme.DEFAULTS      -> the schema (normalized shape)
--   BookTheme.normalize(t)  -> validated/coerced theme (never throws)
--   BookTheme.sig(theme)    -> canonical serialization (reload key)
--   BookTheme.PRESETS()     -> { { id, name, theme } } the shipped looks
--   BookTheme.LABEL_KEYS    -> ordered { key, group, default_text }
--   BookTheme.label(t,k,d)  -> the custom label or the given default
--   BookTheme.from_settings(settings) -> the theme of the app settings
--   BookTheme.margin_pair(margin)      -> the reader's margin pair
--   BookTheme.apply_reader_settings(path, theme) -> per-document settings

local BookTheme = {}

BookTheme.DEFAULTS = {
    format = "kotavern-book-theme",
    version = 1,
    name = "",                       -- the look's name (the store owns it too)
    preset = "default",             -- default | novel | compact | minimal | custom

    -- Page / typography (the reader's own per-document settings)
    font_face = "",                 -- "" = follow the reader
    font_size = 0,                  -- 0 = follow the reader
    line_spacing = 0,               -- 0 = follow the reader (percent)
    font_weight = 0,                -- 0 = follow; else 400 / 600 / 700
    margin = "normal",              -- narrow | normal | wide
    justify = true,
    hyphenate = true,
    paragraph_spacing = "normal",   -- compact | normal | airy

    -- Structure (the generated HTML)
    cover = true,                   -- derived: cover_model ~= "none"
    cover_model = "simple",         -- none | simple | page | poster | minimal
    cover_title = "chat",           -- chat | character | both | custom
    cover_title_text = "",          -- used when cover_title == "custom"
    cover_subtitle = "both",        -- none | character | persona | both
    cover_dedication = "",          -- one optional line under the art
    cover_image = "none",           -- none | character | persona | both | custom
    cover_image_custom = "",        -- path of the user's own cover art
    cover_art_width = 70,           -- 40..100 (% of the text width)
    cover_art_frame = "none",       -- none | line | panel
    cover_align = "center",         -- center | left
    cover_title_size = "large",     -- normal | large | huge
    cover_uppercase = false,
    cover_ornament = "none",        -- none | line | ornament
    cover_date = true,
    cover_count = true,
    cover_actions = true,
    toc = false,
    message_title = "speaker",      -- speaker | speaker_time | time | number | none
    avatars = "none",               -- none | small | large (speaker images)
    avatar_side = "left",           -- left | right
    user_style = "quote",           -- quote | panel | plain | hidden
    system_style = "dim",           -- dim | plain | hidden
    show_reasoning = false,

    -- The streaming panel (the box pinned over the reader while the model
    -- answers): shown, where, how many lines of preview, the Stop/Expand
    -- buttons, the elapsed/counter meta and whether the reasoning channel
    -- feeds the preview while the model is still "thinking".
    hud = true,
    hud_position = "bottom",         -- bottom | top
    hud_lines = 2,                   -- 1..8 lines of live preview
    hud_buttons = true,              -- Stop / Expand row
    hud_elapsed = true,              -- "12s" in the status line
    hud_counter = true,              -- "340 chars" in the status line
    hud_reasoning = true,            -- preview the reasoning while thinking

    -- The action bar under the page (Write · Another · Continue · Menu).
    bar = true,

    colophon = true,
    message_actions = true,
    -- The actions link as a small inline "... Actions" after the body instead
    -- of its own block line (the compact looks keep the link, just quieter).
    actions_compact = false,
    separator = "space",            -- line | ornament | space | none
    merge_speakers = false,
    page_break = false,
    drop_cap = false,

    -- Content (the generated CSS)
    code_style = "box",             -- box | indent | plain
    table_border = true,
    spoiler = "mask",               -- mask | reveal
    emoji_size = "normal",          -- small | normal | large
    inline_images = "placeholder",  -- placeholder | hidden
    custom_css = "",

    labels = {},
}

-- The enum fields and their fallback (the default value).
local ENUMS = {
    -- "minimal" is a legacy alias: a theme saved with it loads as "compact"
    -- (the two looks were the same idea with a different name).
    preset = { default = true, novel = true, compact = true, minimal = true, custom = true },
    margin = { narrow = true, normal = true, wide = true },
    paragraph_spacing = { compact = true, normal = true, airy = true },
    cover_model = { none = true, simple = true, page = true, poster = true, minimal = true },
    cover_title = { chat = true, character = true, both = true, custom = true },
    cover_subtitle = { none = true, character = true, persona = true, both = true },
    cover_image = { none = true, character = true, persona = true, both = true, custom = true },
    cover_art_frame = { none = true, line = true, panel = true },
    cover_align = { center = true, left = true },
    cover_title_size = { normal = true, large = true, huge = true },
    cover_ornament = { none = true, line = true, ornament = true },
    message_title = { speaker = true, speaker_time = true, time = true, number = true, none = true },
    avatars = { none = true, small = true, large = true },
    avatar_side = { left = true, right = true },
    user_style = { quote = true, panel = true, plain = true, hidden = true },
    system_style = { dim = true, plain = true, hidden = true },
    separator = { line = true, ornament = true, space = true, none = true },
    code_style = { box = true, indent = true, plain = true },
    spoiler = { mask = true, reveal = true },
    emoji_size = { small = true, normal = true, large = true },
    inline_images = { placeholder = true, hidden = true },
    hud_position = { bottom = true, top = true },
}

local BOOLEANS = {
    "justify", "hyphenate", "cover_date", "cover_count", "cover_actions", "toc",
    "show_reasoning", "colophon", "message_actions", "actions_compact", "merge_speakers",
    "page_break", "drop_cap", "table_border", "cover_uppercase",
    "hud", "hud_buttons", "hud_elapsed", "hud_counter", "hud_reasoning", "bar",
}

-- The label keys: what the user can rename. The default text is the English
-- source; the UI translates it when it paints the row.
BookTheme.LABEL_KEYS = {
    { key = "actions", group = "book", default_text = "Actions" },
    { key = "go_end", group = "book", default_text = "Go to the end" },
    { key = "go_cover", group = "book", default_text = "Go to the cover" },
    { key = "write_next", group = "book", default_text = "Write next message" },
    { key = "continue_last", group = "book", default_text = "Continue last reply" },
    { key = "book_actions", group = "book", default_text = "Book actions" },
    { key = "you", group = "speaker", default_text = "You" },
    { key = "system", group = "speaker", default_text = "System" },
    { key = "assistant", group = "speaker", default_text = "Assistant" },
    { key = "book_actions_title", group = "dialog", default_text = "Book actions" },
    { key = "quick_reply", group = "dialog", default_text = "Quick Reply" },
    { key = "regenerate", group = "dialog", default_text = "Regenerate last reply" },
    { key = "go_last", group = "dialog", default_text = "Go to last message" },
    { key = "show_reasoning", group = "dialog", default_text = "Show reasoning" },
    { key = "hide_reasoning", group = "dialog", default_text = "Hide reasoning" },
    { key = "authors_note", group = "dialog", default_text = "Author's Note" },
    { key = "system_note", group = "dialog", default_text = "Add System Note" },
    { key = "impersonate", group = "dialog", default_text = "Impersonate" },
    { key = "persona", group = "dialog", default_text = "Persona" },
    { key = "preset", group = "dialog", default_text = "Preset" },
    { key = "api", group = "dialog", default_text = "API connection" },
    { key = "rename", group = "dialog", default_text = "Rename Chat" },
    { key = "export_chat", group = "dialog", default_text = "Export Chat" },
    { key = "export_txt", group = "dialog", default_text = "Export TXT" },
    { key = "open_list", group = "dialog", default_text = "Open in list view" },
    { key = "close_book", group = "dialog", default_text = "Close book" },
    { key = "end_of_chat", group = "dialog", default_text = "End of chat" },
    { key = "hud_thinking", group = "hud", default_text = "Thinking…" },
    { key = "hud_generating", group = "hud", default_text = "Generating…" },
    { key = "hud_stop", group = "hud", default_text = "Stop" },
    { key = "hud_expand", group = "hud", default_text = "Expand" },
    { key = "hud_preview_title", group = "hud", default_text = "Live preview" },
}

local function enum_or(raw, field, allowed, fallback)
    local value = raw[field]
    if type(value) == "string" and allowed[value] then return value end
    return fallback
end

local function number_or(raw, field, low, high, fallback)
    local value = tonumber(raw[field])
    if not value then return fallback end
    value = math.floor(value)
    if value < low or value > high then return fallback end
    return value
end

-- Validate/coerce a raw table into the schema shape. Unknown keys are
-- dropped, values are clamped, and the function never throws.
-- The user's look with a theme's own keys on top (an experimental Book theme's
-- `look`). Pure; the result is normalized, so a bad key falls back.
function BookTheme.overlay(theme, look)
    local merged = {}
    for k, v in pairs(theme or {}) do merged[k] = v end
    for k, v in pairs(look or {}) do merged[k] = v end
    return BookTheme.normalize(merged)
end

function BookTheme.normalize(raw)
    local ok, result = pcall(function()
        raw = type(raw) == "table" and raw or {}
        local out = {}
        for k, v in pairs(BookTheme.DEFAULTS) do
            out[k] = v
        end
        for field, allowed in pairs(ENUMS) do
            out[field] = enum_or(raw, field, allowed, BookTheme.DEFAULTS[field])
        end
        if out.preset == "minimal" then out.preset = "compact" end
        for _bi, field in ipairs(BOOLEANS) do
            -- An explicit false is a choice; a missing key keeps the default.
            if raw[field] == nil then
                out[field] = BookTheme.DEFAULTS[field]
            else
                out[field] = raw[field] == true
            end
        end
        -- The cover: the old boolean (cover=false) became a model. A theme
        -- saved before the models existed keeps its choice (no cover), and
        -- one saved with cover=true lands on the flowing "simple" cover.
        local cover_model = raw.cover_model
        if type(cover_model) ~= "string" or not ENUMS.cover_model[cover_model] then
            -- Legacy data only: before the models existed cover was a plain
            -- boolean. Saved themes carry no cover_model at all.
            cover_model = (raw.cover == false) and "none" or "simple"
        end
        out.cover_model = cover_model
        out.cover = cover_model ~= "none"
        out.cover_title_text = (type(raw.cover_title_text) == "string")
            and raw.cover_title_text:sub(1, 64) or ""
        out.cover_dedication = (type(raw.cover_dedication) == "string")
            and raw.cover_dedication:sub(1, 200) or ""
        out.cover_image_custom = (type(raw.cover_image_custom) == "string")
            and raw.cover_image_custom:sub(1, 1024) or ""
        out.cover_art_width = number_or(raw, "cover_art_width", 40, 100, 70)
        out.hud_lines = number_or(raw, "hud_lines", 1, 8, 2)
        out.font_face = (type(raw.font_face) == "string") and raw.font_face or ""
        out.font_size = number_or(raw, "font_size", 0, 96, 0)
        out.line_spacing = number_or(raw, "line_spacing", 0, 200, 0)
        local weight = tonumber(raw.font_weight)
        if weight == 400 or weight == 600 or weight == 700 then
            out.font_weight = weight
        else
            out.font_weight = 0
        end
        out.name = (type(raw.name) == "string") and raw.name:sub(1, 64) or ""
        out.custom_css = (type(raw.custom_css) == "string") and raw.custom_css or ""
        local labels = {}
        if type(raw.labels) == "table" then
            for key, value in pairs(raw.labels) do
                if type(key) == "string" and type(value) == "string" then
                    labels[key] = value:sub(1, 120)
                end
            end
        end
        out.labels = labels
        return out
    end)
    if not ok then
        return BookTheme.normalize({})
    end
    return result
end

-- Canonical serialization of every knob that changes the output. It is the
-- reload key: a changed signature means the book must be rebuilt.
function BookTheme.sig(theme)
    local t = BookTheme.normalize(theme)
    local parts = {}
    local function put(key, value)
        parts[#parts + 1] = key .. "=" .. tostring(value)
    end
    -- The fields are sorted: a hash-table order would change the signature
    -- when a key is added, and every stored book would look different.
    local enum_fields = {}
    for field in pairs(ENUMS) do enum_fields[#enum_fields + 1] = field end
    table.sort(enum_fields)
    for _ei, field in ipairs(enum_fields) do
        put(field, t[field])
    end
    for _bi, field in ipairs(BOOLEANS) do
        put(field, t[field] and 1 or 0)
    end
    put("font", t.font_face)
    put("fs", t.font_size)
    put("ls", t.line_spacing)
    put("fw", t.font_weight)
    -- The cover strings/numbers are not covered by the enum/boolean loops.
    put("ctt", t.cover_title_text)
    put("cd", t.cover_dedication)
    put("cic", t.cover_image_custom)
    put("caw", t.cover_art_width)
    put("hl", t.hud_lines)
    put("css", #t.custom_css .. ":" .. t.custom_css:sub(1, 32) .. ":" .. t.custom_css:sub(-32))
    -- The labels are sorted so the signature does not depend on the table order.
    local keys = {}
    for key in pairs(t.labels) do keys[#keys + 1] = key end
    table.sort(keys)
    for _ki, key in ipairs(keys) do
        put("l:" .. key, t.labels[key])
    end
    return table.concat(parts, "|")
end

-- The shipped looks. Each theme is a full table (the preset's values over the
-- defaults), so normalize(preset.theme) is a valid theme.
function BookTheme.PRESETS()
    local function preset(overrides)
        local theme = {}
        for k, v in pairs(BookTheme.DEFAULTS) do theme[k] = v end
        for k, v in pairs(overrides or {}) do theme[k] = v end
        return BookTheme.normalize(theme)
    end
    return {
        { id = "default", name = "Default", theme = preset({}) },
        { id = "novel", name = "Novel", theme = preset({
            cover = true,
            cover_title = "character",
            cover_image = "character",
            avatars = "small",
            toc = true,
            message_title = "speaker_time",
            separator = "ornament",
            page_break = true,
            drop_cap = true,
            paragraph_spacing = "airy",
            user_style = "panel",
        }) },
        { id = "compact", name = "Compact", theme = preset({
            cover_model = "none",
            cover_actions = false,
            colophon = false,
            -- The actions link stays (hiding it locked the per-message actions
            -- behind another theme); it just renders inline instead of as a
            -- block of its own.
            actions_compact = true,
            message_title = "number",
            separator = "none",
            paragraph_spacing = "compact",
            show_reasoning = false,
            user_style = "plain",
        }) },
    }
end

-- The built-in looks: the presets, as read-only themes (they can be
-- duplicated into a user copy, never edited in place).
function BookTheme.BUILTINS()
    local out = {}
    for _pi, preset in ipairs(BookTheme.PRESETS()) do
        out[#out + 1] = {
            id = "builtin:" .. preset.id,
            name = preset.name,
            theme = preset.theme,
        }
    end
    return out
end

-- The custom label for a key, or the given default when it is not set.
function BookTheme.label(theme, key, default_text)
    local t = BookTheme.normalize(theme)
    local value = t.labels and t.labels[key]
    if type(value) == "string" and value ~= "" then return value end
    return default_text
end

-- The theme of the app settings. Before the theme existed the reasoning flag
-- lived in its own setting: it seeds the theme while the theme carries no
-- explicit value (so touching another knob never drops the user's choice).
function BookTheme.from_settings(settings)
    settings = settings or {}
    local raw = settings.book_theme
    if type(raw) ~= "table" then
        raw = {}
    end
    if raw.show_reasoning == nil and settings.book_show_reasoning == true then
        raw.show_reasoning = true
    end
    return BookTheme.normalize(raw)
end

-- The reader's L/R margin pair (KOReader's own defaults: {5,5} small,
-- {10,10} medium, {20,20} large). "normal" follows the reader.
function BookTheme.margin_pair(margin)
    if margin == "narrow" then return { 5, 5 } end
    if margin == "wide" then return { 20, 20 } end
    return nil
end

-- Convert between CSS weights and KOReader's offset from regular. Older Book
-- sidecars used CSS units; recognize only those known out-of-range values.
function BookTheme.reader_weight(css_weight, native_offset)
    if css_weight and css_weight > 0 then return (css_weight - 400) / 100 end
    if native_offset == 400 or native_offset == 600 or native_offset == 700 then
        return (native_offset - 400) / 100
    end
    return native_offset
end

-- Write the reader's per-document settings for the generated book. Only the
-- generated path is touched: the user's global settings and their real
-- books stay untouched. The keys are the ones KOReader's Configurable reads
-- (prefix "copt_") plus the unprefixed "font_face" the ReaderFont module
-- uses.
function BookTheme.apply_reader_settings(book_path, theme)
    local ok_ds, DocSettings = pcall(require, "docsettings")
    if not ok_ds or not DocSettings then
        return false, "sidecar support is unavailable"
    end
    local t = BookTheme.normalize(theme)
    local ok, ds = pcall(function() return DocSettings:open(book_path) end)
    if not ok or not ds then
        return false, "could not open the book sidecar"
    end
    local function set(key, value)
        if value == nil or value == "" then
            pcall(function() ds:delSetting(key) end)
        else
            pcall(function() ds:saveSetting(key, value) end)
        end
    end
    set("font_face", t.font_face ~= "" and t.font_face or nil)
    set("copt_font_size", t.font_size > 0 and t.font_size or nil)
    set("copt_line_spacing", t.line_spacing > 0 and t.line_spacing or nil)
    -- ReaderFont expects a delta from regular (0 = 400, 2 = 600, 3 = 700),
    -- not a CSS weight. Reopening also fixes sidecars written in CSS units.
    set("copt_font_base_weight", BookTheme.reader_weight(t.font_weight))
    set("copt_h_page_margins", BookTheme.margin_pair(t.margin))
    -- The bar adds its reserve only to the live document. The reader owns
    -- the saved vertical margins, including synchronized top/bottom values.
    -- Older generated sidecars used a fixed bar reserve as the saved margin,
    -- with synchronization explicitly disabled. Remove just that signature
    -- once; never reinterpret later choices (including the same number).
    if not ds:readSetting("kotavern_live_bar_margin") then
        local old_height = require("kt/modes/book/chrome").bar_height_units(false) or 88
        if ds:readSetting("copt_sync_t_b_page_margins") == 0
            and ds:readSetting("copt_b_page_margin") == old_height + 4 then
            set("copt_sync_t_b_page_margins", nil)
            set("copt_b_page_margin", nil)
        end
        set("kotavern_live_bar_margin", true)
    end
    local flushed = pcall(function() ds:flush() end)
    if not flushed then
        return false, "could not write the book sidecar"
    end
    return true
end

return BookTheme
