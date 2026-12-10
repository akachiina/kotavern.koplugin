-- KOTavern App Controller
-- Singleton (managed by Launcher). Owns the AppView and global app state.

local UIManager = require("ui/uimanager")
local Device = require("device")
local Event = require("ui/event")
local Geom = require("ui/geometry")
local InfoMessage = require("ui/widget/infomessage")
local _ = require("gettext")

local AppView = require("ktui/app_view")
local Storage = require("kt/files/storage")
local I18n = require("kt/core/i18n")
local Constants = require("kt/core/constants")
local Util = require("kt/core/util")

local App = {}

-- How often a streaming reply is written to disk (a whole-file rewrite).
local PARTIAL_SAVE_SECONDS = 15

local SETTINGS_DEFAULTS = {
    theme = "light",
    base_font_size = 22,
    density = "normal",        -- compact | normal | spacious (whole-UI metric)
    -- Debug Mode (hidden until triple-tapping "Installed" on the Updates
    -- page; experimental features, CSS sandbox). Not exposed in pickers.
    debug_mode = false,
    show_inline_images = true, -- render message images inline (ST media)
    show_avatars = true,
    show_covers = true,
    avatar_size = "normal",      -- small | normal | large
    avatar_shape = "round",     -- round | rounded | square (ST avatar_styles)
    chat_width = 100,          -- message column width % of the content area (ST parity)
    outline_user_bubbles = false,
    show_timestamps = false,
    show_tokens = false,       -- ~N tok in the message name row (ST tokenCounter)
    chat_font_file = "",       -- custom chat text font: installed font FILE path (empty = system)
    chat_font_size = 0,        -- custom chat text size (0 = follow base_font_size)
    custom_css = "",           -- user CSS appended to the chat stylesheet (ST custom_css parity)
    -- Extension knobs live in their own namespace, like SillyTavern's
    -- `extension_settings` object in settings.json (one table per extension:
    -- extension_settings.memory for the Summarize extension). Top-level keys
    -- stay for the plugin's own behavioral settings and defaults.
    extension_settings = {},
    -- Extensions (EXPERIMENTAL): `extensions.enabled` maps extension id to
    -- true. Installed third-party code only loads with Debug Mode AND
    -- `extensions_experimental` on (Settings > Extensions).
    extensions = { enabled = {} },
    extensions_experimental = false,
    chat_footer = false,      -- thin info band above the composer (KOReader readerfooter parity)
    book_show_reasoning = false, -- book mode: render the reasoning blocks
    chat_mode = "book",        -- list | book (Book is the default and recommended mode)
    debug_header_stats = false, -- Debug: plugin/device RAM+CPU beside the header dots
    bubble_radius = "normal",  -- bubbles panel corner radius: small | normal | large
    bubble_theme_id = "",      -- global default bubble theme (empty = plain settings)
    streaming = true,          -- global default for new connections
    api_backend = "curl_bg",   -- http_sync | curl_sync | curl_bg
    stream_chunk_interval = 0.3,
    stream_refresh = "calm",   -- live (every chunk) | calm (1/s) | still (only when done)
    api_timeout = 30,          -- sync request timeout (s)
    stream_timeout = 120,      -- stream idle timeout (s)
    api_retries = 1,           -- automatic retries for HTTP 429/5xx
    dashboard_view = "grid",   -- grid | list
    dashboard_sort = "name_asc",
    last_seen_chats = 0,       -- epoch; nav badge counts chats newer than this
    -- Dashboard customization (Fase I)
    dashboard_columns = 3,        -- 2 | 3 | 4
    dashboard_card_h = "normal",  -- short | normal | tall
    dashboard_show_name = true,
    dashboard_show_tags = true,
    dashboard_show_meta = true,
    dashboard_star = "always",  -- always (outline if not fav) | fav | none
    dashboard_caption = "soft",   -- soft (semi-transparent) | solid | none
    -- AI output post-processing (ST behavior settings)
    trim_sentences = false,
    collapse_newlines = false,
    -- ST Auto-Continue: chain a Continue when finish_reason == length and the
    -- reply is shorter than the target (tokens; 0 = always continue a cut).
    auto_continue = false,
    auto_continue_length = 200,
    send_if_empty = "",        -- ST send_if_empty: placeholder sent on empty submit
    reasoning_auto_parse = true,   -- ST auto-parse: strip <think>…</think> into a collapsible line
    reasoning_prefix = "<think>",
    reasoning_suffix = "</think>",
    -- Regex display/prompt scripts, global character tags and quick replies
    regex_scripts = {},   -- { { id, scriptName, find, replace, placement, disabled } }
    tag_map = {},         -- { [character_path] = { "tag", ... } }
    quick_replies = {},   -- { { label, text } }
}

function App:new(plugin)
    local o = {
        plugin = plugin,
        view = nil,
        state = {
            page = "dashboard",
            history = {},       -- pages Back returns to, oldest first

            -- Characters
            characters = {},
            character_files = {},

            -- Chat
            current_chat_id = nil,
            current_character = nil,
            current_character_file = nil,
            current_character_data = nil,
            current_chat_path = nil,
            current_chat_persona_id = nil,
            current_chat_preset_id = nil,
            current_connection = nil,
            messages = {},
            is_generating = false,
            stream_buffer = "",

            -- Scroll positions per page
            scroll = {},

            -- Expanded reasoning blocks per message index (chat page)
            reasoning_open = {},
            -- "Show more" override for clamped reasoning blocks
            reasoning_full = {},

            -- UI state
            loading = nil,
            error = nil,
            connections = {},
            presets = {},
            personas = { list = {}, active = nil },
            settings = {},
    chats_index = {},
    chats_query = "",
    chats_sort = "recent",   -- recent | name_asc | name_desc
            dashboard_query = "",
            dashboard_filter = "all",
            _card_cache = nil,
            sheet = nil,
        },
    }
    setmetatable(o, self)
    self.__index = self

    -- Ensure data directories exist
    Storage.ensure_data_dirs()

    -- Install i18n
    I18n.install()

    -- Load persisted settings (theme, font size, backend, etc.)
    o:load_settings()

    local _gt = require("gettext")

    return o
end

-- === Settings ===
function App:load_settings()
    local stored = Storage.load_settings() or {}
    local s = {}
    for k, v in pairs(SETTINGS_DEFAULTS) do
        -- Preserve explicit false/nil-safe values; `and/or` would restore the
        -- default whenever stored[k] == false.
        if stored[k] ~= nil then
            s[k] = stored[k]
        else
            s[k] = v
        end
    end
    -- Preserve persisted keys with no compiled default (update_channel,
    -- plugin_lang, installed_build, default_preset_id, ...): dropping them
    -- silently reverted e.g. the update channel on every restart.
    for k, v in pairs(stored) do
        if s[k] == nil and v ~= nil then
            s[k] = v
        end
    end
    self.state.settings = s
    self:apply_settings()
    -- Extensions load after the settings overlay: they read their knobs from
    -- extension_settings.<id> and must see the final values.
    self:load_extensions()
end

function App:save_setting(key, value)
    self.state.settings[key] = value
    Storage.save_settings(self.state.settings)
    self:apply_settings()
end

-- One-time (audit R2): the plain chat-look keys (bubble_style, chat_bg,
-- radius, chat font, custom CSS, avatars and the detail toggles) retired
-- into themes - the theme editor owns every knob now. If the plain look
-- differs from the app defaults and no theme is selected, snapshot it into
-- a "Default look" user theme and make it the global default: nothing is
-- lost and everything stays editable in theme_edit. Density is exempt: it
-- stays a live global setting (Appearance).
function App:_migrate_default_look()
    local ChatTheme = require("ktui/chat_theme")
    local s = self.state.settings
    if s.migrated_default_look == true then return end
    s.migrated_default_look = true
    if type(s.bubble_theme_id) == "string" and s.bubble_theme_id ~= "" then
        Storage.save_settings(s)
        return
    end
    local d = SETTINGS_DEFAULTS
    local custom = (s.bubble_style ~= nil and s.bubble_style ~= "bubbles")
        or (s.chat_bg ~= nil and s.chat_bg ~= "paper")
        or (s.bubble_radius ~= nil and s.bubble_radius ~= d.bubble_radius)
        or (s.chat_width ~= nil and s.chat_width ~= d.chat_width)
        or (s.chat_font_file ~= nil and s.chat_font_file ~= d.chat_font_file)
        or (s.chat_font_size ~= nil and s.chat_font_size ~= d.chat_font_size)
        or (s.custom_css ~= nil and s.custom_css ~= d.custom_css)
        or (s.avatar_shape ~= nil and s.avatar_shape ~= d.avatar_shape)
        or (s.avatar_size ~= nil and s.avatar_size ~= d.avatar_size)
        or (s.show_avatars ~= nil and s.show_avatars ~= d.show_avatars)
        or (s.show_timestamps ~= nil and s.show_timestamps ~= d.show_timestamps)
        or (s.show_tokens ~= nil and s.show_tokens ~= d.show_tokens)
        or (s.show_inline_images ~= nil and s.show_inline_images ~= d.show_inline_images)
        or (s.outline_user_bubbles == true)
        or (s.chat_footer == true)
    if not custom then
        Storage.save_settings(s)
        return
    end
    -- Same surface tint mapping the legacy save-current-look path used.
    local presets = { none = "#ffffff", paper = "#f2f2f2", gray = "#e8e8e8" }
    local presets_user = { none = "#f0f0f0", paper = "#e6e6e6", gray = "#dbdbdb" }
    local bg = s.chat_bg or "paper"
    local _ = require("gettext")
    local theme = ChatTheme.normalize({
        style = s.bubble_style, bubble_radius = s.bubble_radius,
        chat_width = s.chat_width,
        colors = { surface = presets[bg], user_panel = presets_user[bg] },
        font_file = s.chat_font_file, font_size = s.chat_font_size,
        custom_css = s.custom_css,
        avatar_shape = s.avatar_shape, avatar_size = s.avatar_size,
        show_avatars = s.show_avatars, show_timestamps = s.show_timestamps,
        show_tokens = s.show_tokens,
        show_inline_images = s.show_inline_images,
        outline_user_bubbles = s.outline_user_bubbles,
        chat_footer = s.chat_footer,
    })
    theme.name = _("Default look")
    local themes = Storage.list_chat_themes() or {}
    local id = Util.uuid()
    themes[#themes + 1] = { id = id, name = theme.name, theme = theme }
    Storage.save_chat_themes(themes)
    s.bubble_theme_id = id
    Storage.save_settings(s)
end

function App:apply_settings()
    local Theme = require("ktui/theme")
    local s = self.state.settings
    -- Visual identity signature: when one of the palette/metrics keys changes,
    -- the next full refresh upgrades to a real flash exactly once (see
    -- App:refresh). Everything else repaints flash-free.
    local vsig = table.concat({
        tostring(s.theme), tostring(s.base_font_size), tostring(s.density),
    }, "|")
    if self._visual_sig and self._visual_sig ~= vsig then
        self._flash_pending = true
    end
    self._visual_sig = vsig
    -- One-time migration: ST-DEFAULT (flat) is the new default chat style.
    -- Old installs carry the pre-v0.4 default ("st"); move them over unless
    -- they explicitly picked a style other than that old default.
    if s.migrated_flat_style ~= true then
        if s.bubble_style == nil or s.bubble_style == "st" or s.bubble_style == "rounded" then
            s.bubble_style = "flat"
        end
        s.migrated_flat_style = true
        Storage.save_settings(s)
    end
    -- One-time migration (v0.5): ST-BUBBLES panels are the new default look.
    -- Everyone the v0.4 migration moved onto flat (plus fresh installs)
    -- moves to bubbles; explicitly non-flat styles stay.
    if s.migrated_bubbles_style ~= true then
        if s.bubble_style == nil or s.bubble_style == "flat" then
            s.bubble_style = "bubbles"
        end
        s.migrated_bubbles_style = true
        Storage.save_settings(s)
    end
    -- One-time migration: the book (ST DOCUMENT) chat style was removed.
    -- Anyone still carrying it lands on the app default (bubbles).
    if s.bubble_style == "book" then
        s.bubble_style = "bubbles"
        Storage.save_settings(s)
    end
    -- One-time migration (audit R2): the plain chat-look keys retired into
    -- themes (the editor owns every knob now). Run BEFORE the overlay.
    self:_migrate_default_look()
    -- One-time migration: the memory knobs (ST's Summarize extension) moved
    -- out of the top level into extension_settings.memory, mirroring
    -- SillyTavern's extension_settings object. The old flat table moves over.
    if s.migrated_extension_settings ~= true then
        local ext = type(s.extension_settings) == "table" and s.extension_settings or {}
        if type(s.memory) == "table" and type(ext.memory) ~= "table" then
            ext.memory = s.memory
        end
        s.extension_settings = ext
        s.memory = nil
        s.migrated_extension_settings = true
        Storage.save_settings(s)
    end
    Theme.set_theme(s.theme)
    Theme.set_base_font_size(s.base_font_size)
    Theme.set_density(s.density)
    -- The chat look (style, colors, geometry, chat font, detail toggles)
    -- comes from the theme overlay alone now (refresh_bubble_theme): the
    -- plain bubble_style/chat_bg/radius/font settings are retired. With no
    -- theme selected the schema defaults apply (ChatTheme.DEFAULTS).
    self:refresh_bubble_theme()
    -- The book look (the same model: a per-chat override, a global default
    -- and the live look) + the one-time migration of the old live look into
    -- a named theme.
    self:_migrate_book_look()
    self:refresh_book_theme()
end

-- One-time migration: the live book look (settings.book_theme) becomes a
-- NAMED theme (so it can be renamed, duplicated and exported like the chat
-- themes) and becomes the global default.
function App:_migrate_book_look()
    local s = self.state.settings
    if s.migrated_book_look == true then return end
    s.migrated_book_look = true
    local BookTheme = require("kt/modes/book/theme")
    local live = s.book_theme
    if type(live) == "table" then
        local theme = BookTheme.normalize(live)
        local themes = Storage.list_book_themes() or {}
        local id = Util.uuid()
        local _ = require("gettext")
        themes[#themes + 1] = { id = id, name = theme.name or _("My book look"), theme = theme }
        Storage.save_book_themes(themes)
        s.book_theme_id = id
    end
    Storage.save_settings(s)
end

function App:_active_persona()
    local personas = Storage.list_personas()
    local id = self.state.current_chat_persona_id or personas.active
    if not id then
        return nil
    end
    for _, p in ipairs(personas.list or {}) do
        if p.id == id then
            return p
        end
    end
    return nil
end

function App:_active_persona_name()
    local p = self:_active_persona()
    if p then
        local name = p.name or p.display_name or ""
        if name ~= "" then
            return name
        end
    end
    return "You"
end

function App:_active_persona_avatar()
    local p = self:_active_persona()
    if p and p.avatar and p.avatar ~= "" then
        return p.avatar
    end
    return nil
end

function App:toggle_setting(key)
    self.state.settings[key] = not self.state.settings[key]
    self:save_setting(key, self.state.settings[key])
    self:refresh(true)
end

function App:choose_setting(key, title, options, on_change)
    local Sheets = require("ktui/sheets")
    local _ = require("gettext")
    local current = self.state.settings[key]
    local actions = {}
    for _oi, opt in ipairs(options or {}) do
        table.insert(actions, {
            label = opt.label or tostring(opt.value),
            icon = opt.icon,
            checked = (current == opt.value),
            on_tap = function()
                self:save_setting(key, opt.value)
                self:refresh(true)
                if on_change then on_change(opt.value) end
            end,
        })
    end
    Sheets.show(self, { title = title, actions = actions })
end

-- Effective UI language: the stored plugin choice, or the device language
-- when following the system (nil). The settings row displays this - never
-- the raw device value alone.
function App:active_lang()
    local pl = self.state.settings and self.state.settings.plugin_lang
    if type(pl) == "string" and pl ~= "" then
        return pl
    end
    return require("kt/core/i18n").get_lang()
end

-- Apply a language now (through the changeLang hook so our catalog follows).
function App:apply_language(lang)
    local ok, gettext = pcall(require, "gettext")
    if ok and gettext and gettext.changeLang and gettext.current_lang ~= lang then
        gettext.changeLang(lang)
    end
    -- Full text swap everywhere: a real flash reads as intentional here.
    self:refresh_flash()
end

function App:choose_language()
    local Sheets = require("ktui/sheets")
    local _ = require("gettext")
    local I18n = require("kt/core/i18n")
    local self_ref = self

    local active = self:active_lang()
    local options = {
        { label = _("English"), value = "en" },
        { label = _("Portuguese (Brazil)"), value = "pt_BR" },
        { label = _("Spanish"), value = "es" },
        { label = _("Japanese"), value = "ja" },
        { label = _("Chinese (Simplified)"), value = "zh_CN" },
        { label = _("Korean"), value = "ko" },
        { label = _("German"), value = "de" },
        { label = _("French"), value = "fr" },
        { label = _("Italian"), value = "it" },
    }
    local actions = {
        { label = _("Follow system"),
          checked = (self.state.settings and self.state.settings.plugin_lang) == nil,
          on_tap = function()
              self_ref.state.settings.plugin_lang = nil
              Storage.save_settings(self_ref.state.settings)
              self_ref:apply_language(I18n.get_lang())
          end },
    }
    for _, opt in ipairs(options) do
        table.insert(actions, {
            label = opt.label or opt.value,
            checked = active == opt.value,
            on_tap = function()
                self_ref.state.settings.plugin_lang = opt.value
                Storage.save_settings(self_ref.state.settings)
                self_ref:apply_language(opt.value)
            end,
        })
    end
    Sheets.show(self, { title = _("Language"), actions = actions })
end

-- Appearance > Chat: custom chat text font. Picker lists installed font
-- FILES (FontList) with a "System default" reset at the top. The value is
-- the font's file path (Font:getFace accepts a raw path via FontList).
-- Chat font list: KOReader's FontList plus the plugin's drop-in fonts dir
-- (<data>/fonts, KOReader EXT_FONT_DIR parity), merged, deduped, sorted by
-- the file name. Never throws.
function App:list_chat_fonts()
    local paths, seen = {}, {}
    pcall(function()
        local FontList = require("fontlist")
        for _, p in ipairs(FontList:getFontList() or {}) do
            if type(p) == "string" and p ~= "" and not seen[p] then
                seen[p] = true
                paths[#paths + 1] = p
            end
        end
    end)
    pcall(function()
        local lfs_ok2, lfs2 = pcall(require, "libs/libkoreader-lfs")
        if not lfs_ok2 or not lfs2 then return end
        local dir = Storage.fonts_dir()
        for f in lfs2.dir(dir) do
            if f ~= "." and f ~= ".."
                and (f:lower():match("%.t[tf]f$") or f:lower():match("%.otf$")) then
                local full = dir .. "/" .. f
                if not seen[full] then
                    seen[full] = true
                    paths[#paths + 1] = full
                end
            end
        end
    end)
    table.sort(paths, function(a, b)
        return (a:match("[^/]+$") or a) < (b:match("[^/]+$") or b)
    end)
    return paths
end

-- Install a font: copy the picked file into <data>/fonts (the drop-in dir
-- above), register it with FontList in place (no KOReader restart needed
-- for the picker) and select it for the chat immediately.
function App:install_chat_font()
    local _ = require("gettext")
    local self_ref = self
    self:choose_file_path(function(file_path)
        local ext = tostring(file_path):lower():match("%.(%w+)$") or ""
        if ext ~= "ttf" and ext ~= "otf" and ext ~= "ttc" then
            UIManager:show(InfoMessage:new{
                text = _("Please select a .ttf or .otf font file."), timeout = 3 })
            return
        end
        local dir = Storage.fonts_dir()
        local fname = tostring(file_path):match("([^/]+)$") or ("font." .. ext)
        local dest = dir .. "/" .. fname
        local okc, cerr = pcall(function()
            local inp = io.open(file_path, "rb")
            if not inp then error("read") end
            local data = inp:read("*a")
            inp:close()
            local out = io.open(dest, "wb")
            if not out then error("write") end
            out:write(data)
            out:close()
        end)
        if not okc then
            UIManager:show(InfoMessage:new{
                text = _("Could not copy the font file.") .. " (" .. tostring(cerr) .. ")",
                timeout = 3 })
            return
        end
        pcall(function()
            local FontList = require("fontlist")
            table.insert(FontList.fontlist, dest)
        end)
        self_ref:edit_chat_theme_key("font_file", dest)
        self_ref.state.chat_font_cache = nil
        self_ref:refresh(true)
        UIManager:show(InfoMessage:new{
            text = _("Font installed") .. ": " .. fname, timeout = 3 })
    end)
end

function App:choose_chat_font()
    local Sheets = require("ktui/sheets")
    local _ = require("gettext")
    local self_ref = self
    -- The editor view: the applied chat theme wins over the plain setting
    -- (full-snapshot semantics), so the picker reads AND writes through it.
    local current = self:chat_look().font_file
    local query = tostring(self._font_query or "")
    local actions = {
        { label = _("Search…"), icon = "search",
          on_tap = function()
              local Modals = require("ktui/modals")
              Modals.input(_("Search font"), query, _("e.g. Noto"), _("Search"),
                  function(text)
                      self_ref._font_query = (text ~= "" and text) or nil
                      self_ref:choose_chat_font()
                  end)
          end },
        { label = _("Install font…"), icon = "download",
          on_tap = function()
              self_ref:install_chat_font()
          end },
        { label = _("System default"), checked = current == "",
          on_tap = function()
              self_ref:edit_chat_theme_key("font_file", "")
              self_ref.state.chat_font_cache = nil
              self_ref:refresh(true)
          end },
    }
    local q = query:lower()
    for _, path in ipairs(self:list_chat_fonts()) do
        local label = path:match("[^/]+$") or path
        if q == "" or label:lower():find(q, 1, true) then
            table.insert(actions, {
                label = label,
                checked = current == path,
                on_tap = function()
                    self_ref:edit_chat_theme_key("font_file", path)
                    self_ref.state.chat_font_cache = nil
                    self_ref:refresh(true)
                end,
            })
        end
    end
    Sheets.show(self, { title = _("Chat font") .. (query ~= "" and (" · " .. query) or ""),
        actions = actions })
end

-- Custom CSS for the chat stylesheet (ST custom_css parity): a multiline
-- input whose value is appended LAST to both the HTML render CSS and the
-- canvas path settings signature (see chat_bubbles chat_sig).
function App:prompt_custom_css()
    local Modals = require("ktui/modals")
    local _ = require("gettext")
    local self_ref = self
    -- multiline=true: CSS is a stylesheet, one rule per line; the single-line
    -- input made multi-rule customizations impossible to type.
    Modals.input(_("Custom CSS"), self:chat_look().custom_css or "",
        _("e.g. p { margin: 0 0 4px 0; }"), _("Save"), function(text)
            self_ref:edit_chat_theme_key("custom_css", text)
            self_ref:refresh(true)
        end, function()
            self_ref:edit_chat_theme_key("custom_css", "")
            self_ref:refresh(true)
        end, true)
end

-- Size override for the chat font (0 = follow the base font size).
function App:prompt_chat_font_size()
    local SpinWidget = require("ui/widget/spinwidget")
    local Theme = require("ktui/theme")
    local _ = require("gettext")
    local self_ref = self
    UIManager:show(SpinWidget:new{
        title_text = _("Chat font size"),
        text = _("0 follows the base font size"),
        value = tonumber(self:chat_look().font_size) or 0,
        value_min = 0,
        value_max = Theme.MAX_BASE_FONT_SIZE,
        value_step = 1,
        value_hold_step = 2,
        callback = function(spin)
            self_ref:edit_chat_theme_key("font_size", spin.value)
            self_ref:refresh(true)
        end,
    })
end

function App:prompt_base_font_size()
    local SpinWidget = require("ui/widget/spinwidget")
    local Theme = require("ktui/theme")
    local _ = require("gettext")
    local self_ref = self
    UIManager:show(SpinWidget:new{
        title_text = _("Font size"),
        value = self.state.settings.base_font_size,
        value_min = Theme.MIN_BASE_FONT_SIZE,
        value_max = Theme.MAX_BASE_FONT_SIZE,
        value_step = 1,
        value_hold_step = 2,
        callback = function(spin)
            self_ref:save_setting("base_font_size", spin.value)
            self_ref:refresh(true)
        end,
    })
end

-- ST send_if_empty: placeholder message sent when the user submits empty input
function App:prompt_send_if_empty()
    local Modals = require("ktui/modals")
    local _ = require("gettext")
    local self_ref = self
    Modals.input(_("Send when empty"),
        tostring(self.state.settings.send_if_empty or ""),
        _("Empty to disable"), _("Save"), function(text)
        text = Util.trim(tostring(text or ""))
        self_ref.state.settings.send_if_empty = (text ~= "") and text or ""
        Storage.save_settings(self_ref.state.settings)
        self_ref:refresh(true)
    end)
end

-- Generic text prompt for a settings value (used by the reasoning prefix/
-- suffix fields). Blank input restores the default.
function App:prompt_setting(key, title, default)
    local Modals = require("ktui/modals")
    local self_ref = self
    local current = self.state.settings[key]
    Modals.input(title, (current ~= nil and tostring(current) or tostring(default or "")),
        title, _("Save"), function(text)
        text = Util.trim(tostring(text or ""))
        if text == "" then
            self_ref:save_setting(key, default)
        else
            self_ref:save_setting(key, text)
        end
        self_ref:refresh(true)
    end)
end

-- Auto-Continue target length (ST User Settings: 0-1024 tokens; 0 = every
-- length-cut reply continues, no size gate). SpinWidget - no keyboard on e-ink.
function App:prompt_auto_continue_length()
    local SpinWidget = require("ui/widget/spinwidget")
    local _ = require("gettext")
    local self_ref = self
    local current = tonumber(self.state.settings.auto_continue_length) or 200
    UIManager:show(SpinWidget:new{
        title_text = _("Auto-continue target (tokens)"),
        value = current,
        value_min = 0,
        value_max = 1024,
        value_step = 50,
        value_hold_step = 100,
        callback = function(spin)
            self_ref:save_setting("auto_continue_length", spin.value)
            self_ref:refresh(true)
        end,
    })
end

function App:prompt_chunk_interval()
    local SpinWidget = require("ui/widget/spinwidget")
    local _ = require("gettext")
    local self_ref = self
    local current_ms = math.floor((tonumber(self.state.settings.stream_chunk_interval) or 0.3) * 1000)
    UIManager:show(SpinWidget:new{
        title_text = _("Stream update interval (ms)"),
        value = current_ms,
        value_min = 100,
        value_max = 1000,
        value_step = 50,
        value_hold_step = 100,
        callback = function(spin)
            self_ref:save_setting("stream_chunk_interval", spin.value / 1000)
            self_ref:refresh(true)
        end,
    })
end

function App:scroll_key()
    -- One scroll position per page. The chat keeps a per-chat key (each
    -- conversation has its own reading position); every other page owns a
    -- single slot named after the page.
    if self.state.page == "chat" then
        return "chat_" .. tostring(self.state.current_chat_id or "")
    end
    return self.state.page
end

-- Scroll policy: every list page opens at the top. The chat keeps its own
-- rule (bottom / new message), so it is never reset here.
function App:_reset_page_scroll(page)
    if not page or page == "chat" then return end
    if self.state.scroll then
        self.state.scroll[page] = 0
    end
    -- A sheet opened over the old page must not restore the old offset
    -- when it closes: the page was re-entered at the top.
    local sheet = self.state.sheet
    if sheet and sheet._saved_scroll then
        sheet._saved_scroll = nil
    end
end

-- === Debug Mode ============================================================
-- Hidden developer mode: triple-tap "Installed" on Updates to arm it. Adds a
-- Debug category in Settings (experimental/dangerous options + the CSS
-- sandbox). The setting persists; the toast + the Settings badge remind it's
-- active. Turning it off hides everything.
function App:enable_debug_mode()
    self.state.settings.debug_mode = true
    Storage.save_settings(self.state.settings)
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("gettext")
    UIManager:show(InfoMessage:new{
        text = _("Debug Mode activated"),
        timeout = 3,
    })
    self:refresh(true)
end

-- Triple-tap detector: three taps on the "Installed" row within a ~4s
-- window each (e-ink taps are deliberate; os.time has 1s resolution).
function App:_debug_triple_tap()
    local now = os.time()
    if (now - (self._debug_last_tap or 0)) <= 4 then
        self._debug_tap_count = (self._debug_tap_count or 0) + 1
    else
        self._debug_tap_count = 1
    end
    self._debug_last_tap = now
    if (self._debug_tap_count or 0) >= 3 then
        self._debug_tap_count = 0
        self:enable_debug_mode()
    end
end

-- Toggle from the Debug settings row. Both directions give VISIBLE feedback
-- (the sandbox previously "disabled silently", which read as a dead button).
function App:toggle_debug_mode()
    if self.state.settings.debug_mode == true then
        self:disable_debug_mode()
        local InfoMessage = require("ui/widget/infomessage")
        local _ = require("gettext")
        UIManager:show(InfoMessage:new{
            text = _("Debug Mode disabled"), timeout = 3 })
    else
        self:enable_debug_mode()
    end
end

function App:disable_debug_mode()
    self.state.settings.debug_mode = false
    Storage.save_settings(self.state.settings)
    self:apply_settings()
    -- Leaving a debug page? Back to Settings so the (now hidden) category
    -- change is visible instead of a silent no-op.
    if self.state.page == "settings_debug" then
        self:navigate("settings")
    else
        self:refresh(true)
    end
end

-- Write the HTML sandbox demo page to <data>/themes/pages/html_sandbox.html.
-- Tapping again resets it to the current skeleton: the old file is kept as
-- .bak first (user-owned, never lost).
function App:install_html_sandbox_file()
    local KtHTML = require("ktui/kthtml")
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("gettext")
    if KtHTML.page_exists("html_sandbox.html") then
        pcall(function()
            local path = KtHTML.page_path("html_sandbox.html")
            local src = io.open(path, "r")
            if src then
                local body = src:read("*a")
                src:close()
                local dst = io.open(path .. ".bak", "w")
                if dst then dst:write(body) dst:close() end
            end
        end)
        local ok = KtHTML.install_sandbox(true)
        if ok then
            UIManager:show(InfoMessage:new{
                text = _("html_sandbox.html reset (backup kept)"), timeout = 3 })
            self:navigate("html_test")
        else
            UIManager:show(InfoMessage:new{
                text = _("Could not write html_sandbox.html"), timeout = 3 })
        end
        return
    end
    local ok, errcode = KtHTML.install_sandbox()
    if ok then
        UIManager:show(InfoMessage:new{
            text = _("html_sandbox.html created in themes/pages/"), timeout = 3 })
        self:navigate("html_test")
    elseif errcode == "exists" then
        UIManager:show(InfoMessage:new{
            text = _("html_sandbox.html already exists"), timeout = 3 })
    else
        UIManager:show(InfoMessage:new{
            text = _("Could not write html_sandbox.html"), timeout = 3 })
    end
end

-- Dump the current page viewport to the Data folder (Debug evidence).
function App:debug_page_shot()
    local Storage = require("kt/files/storage")
    local bb = require("device").screen.bb
    if not bb then return end
    local path = Storage.data_dir() .. "/kotavern_css_test.png"
    local ok = pcall(function() bb:writeToFile(path, "PNG") end)
    if ok then
        self:refresh(true)
        local InfoMessage = require("ui/widget/infomessage")
        local _ = require("gettext")
        UIManager:show(InfoMessage:new{
            text = _("Screenshot saved"), timeout = 2 })
    else
        local InfoMessage = require("ui/widget/infomessage")
        UIManager:show(InfoMessage:new{
            text = _("Could not save the screenshot"), timeout = 3 })
    end
end

-- Stream repaint pacing labels (settings.stream_refresh, e-ink flicker).
function App:stream_refresh_label()
    local _ = require("gettext")
    local mode = self.state.settings and self.state.settings.stream_refresh
    if mode == "live" then
        return _("Live")
    elseif mode == "still" then
        return _("Still")
    end
    return _("Calm")
end

function App:choose_stream_refresh()
    local _ = require("gettext")
    self:choose_setting("stream_refresh", _("Stream refresh"), {
        { label = _("Live"), value = "live", icon = "bolt" },
        { label = _("Calm"), value = "calm", icon = "clock" },
        { label = _("Still"), value = "still", icon = "eye" },
    })
end

function App:refresh_chats_index()
    local Storage = require("kt/files/storage")
    local chats = Storage.list_all_chats()
    local items = {}
    for _, chat in ipairs(chats) do
        table.insert(items, {
            text = chat.name or "Chat",
            subtext = chat.character_name and ("(" .. chat.character_name .. ")") or nil,
            path = chat.path,
            character_name = chat.character_name,
            character_path = chat.character_path,
            connection_id = chat.connection_id,
            modified = chat.modified,
            callback = function()
                local conn = nil
                local connections = Storage.list_connections()
                for _, c in ipairs(connections) do
                    if c.id == chat.connection_id then
                        conn = c
                        break
                    end
                end
                self:open_chat(chat.character_name, chat.path, conn)
            end,
        })
    end
    self.state.chats_index = items
end

-- A failed write or an unreadable file must reach the user: the plugin used to
-- carry on as if the data were safe.
function App:_watch_storage()
    Storage.on_write_error = function(path, err)
        UIManager:show(InfoMessage:new{
            text = _("Could not save: ") .. tostring(path) .. "\n" .. tostring(err),
        })
    end
    local corrupted = Storage.take_corrupted()
    if #corrupted > 0 then
        UIManager:show(InfoMessage:new{
            text = _("Some files could not be read. A copy was kept:") .. "\n"
                .. table.concat(corrupted, "\n"),
        })
    end
end

function App:show()
    -- Re-install every open: closing the view uninstalls i18n (so our
    -- strings don't leak into KOReader core), but the Launcher reuses this
    -- instance - without this, the 2nd open paints English with pt labels.
    I18n.install()
    -- Re-apply a stored plugin language (it dies with uninstall on close).
    local pl = self.state.settings and self.state.settings.plugin_lang
    if type(pl) == "string" and pl ~= "" then
        self:apply_language(pl)
    end
    if not self.view then
        self.view = AppView:new{ app = self }
    end
    self:refresh_characters()
    self:refresh_chats_index()
    UIManager:show(self.view)
    self:_watch_storage()
    -- Same flash policy as every other refresh: rides a no-flash "partial"
    -- (the core promotes it to a real flash every FULL_REFRESH_COUNT), so
    -- re-opening the plugin no longer pays a full-screen flash every time.
    self:refresh(true)
    -- The automatic update check runs AFTER the first paint (it is a
    -- background network call; it must never delay the screen).
    self._opened = true
    self:_start_build_notice()
    self:_schedule_update_check()
end

-- Make sure KOReader is left with a window.
--
-- Book mode can replace FileManager when ReaderUI opens. Once the book and
-- canvas are closed, transient dialogs are not a safe host for KOReader:
-- they can disappear and leave the UIManager window stack empty.
--
-- The actual restore lives in Session.ensure_home_screen. On exit, follow
-- Rakuyomi's FileManager reinit/showFiles rule rather than treating a
-- transient dialog as a safe host.
function App:_ensure_home_screen()
    local Session = require("kt/modes/book/session")
    return Session.ensure_home_screen(true)
end

local function close_step(name, action)
    local ok, err = pcall(action)
    if not ok then
        require("logger").warn("kotavern: close failed at " .. name .. ":", tostring(err))
    end
    return ok
end

function App:close()
    -- Invalidate pending work before returning to the host UI.
    close_step("generation", function() self:_cancel_generation() end)
    -- A background update check must never open a dialog on a closed app:
    -- invalidate the pending callback and stop the poll.
    self._opened = false
    self._build_notice_token = (self._build_notice_token or 0) + 1
    self._build_notice_scanning = false
    if self._build_notice_dialog then
        close_step("update notice", function() UIManager:close(self._build_notice_dialog) end)
        self._build_notice_dialog = nil
    end
    self._update_check_token = (self._update_check_token or 0) + 1
    self._update_check_busy = false
    self._notes_token = (self._notes_token or 0) + 1
    self.state.notes_loading = false
    self.state.notes_error = false
    -- A connection test in flight must not block the next session.
    self.state.testing_conn_id = nil
    close_step("update", function() require("kt/update/update").cancel_bg() end)
    close_step("animation", function() require("ktui/gifanim").stop_all(self) end)
    close_step("sheet", function() require("ktui/sheets").drop_snapshot() end)
    -- Release the chat HTML documents and bitmaps before dropping the view.
    close_step("chat cache", function() require("ktui/chat_bubbles").free_all(self) end)
    close_step("HTML cache", function() require("ktui/kthtml").free_all(self) end)

    -- Like Rakuyomi, close the owned reader and restore FileManager in one
    -- deferred callback, after the current event handler has finished.
    local view = self.view
    local book_active = self.state.book_active
    UIManager:nextTick(function()
        if book_active then
            close_step("book", function() require("kt/modes/book/session").close_now() end)
        end
        if view then
            close_step("view", function() UIManager:close(view) end)
        end
        -- Restore the device language before constructing FileManager's UI.
        -- Always attempt both steps even if an earlier close failed.
        close_step("language", function() I18n.uninstall() end)
        close_step("file manager", function() self:_ensure_home_screen() end)
    end)
end

-- Ghost-healing for our own no-flash repaints. The core only promotes
-- "partial" (full-screen, no region) to a flash every FULL_REFRESH_COUNT
-- updates; plain "ui" refreshes — regional or full-dimen — NEVER flash, so
-- repeated ones accumulate e-ink ghosting (SimpleUI's _bookModRefreshType
-- notes this and promotes its surgical refreshes to "flashui" every N).
-- We do the same at the policy funnel: every REGIONAL_PER_FLASH no-flash
-- refreshes, escalate THAT refresh to "flashui" — rate-limited so animation
-- ticks and fast drag bursts never strobe the panel.
App.REGIONAL_PER_FLASH = 12
App.GHOST_FLASH_MIN_INTERVAL = 8 -- seconds between escalations

function App:refresh(full, region)
    if not self.view then
        return
    end
    -- The canvas sits underneath the book reader. Repainting it on every
    -- message mutation/generation tick is wasted work (and can dirty the
    -- screen under the reader); the book session paints the visible page.
    if self.state.book_active then
        return
    end
    -- A repaint is on its way: the idle chat prefetch must not build in
    -- front of it (the build would delay the screen update). The view
    -- clears the flag when it paints.
    if self.view then
        self.view._chat_repaint_pending = true
    end
    if region then
        -- Sheet is modal: the page pixels behind the scrim are (a) stale from
        -- before the sheet opened and (b) hidden on purpose. A tap inside the
        -- sheet (sheet-tree bind/stepper, or a page action chained from it)
        -- may still hand us a region in PAGE coordinates - repainting it
        -- would paintTo the page at its zeroed scroll (show() drops the
        -- offset) and wave that "moved background" through the scrim: the
        -- device "tapping -1/+1 inside the menu moves the background"
        -- report. Clamp the wave to the panel; regions fully outside it
        -- repaint nothing at all (the close() snapshot path owns those
        -- pixels). Regions inside the panel stay untouched (sheet scrolling).
        local sheet_active
        pcall(function()
            sheet_active = require("ktui/sheets").active(self)
        end)
        if sheet_active then
            local panel
            pcall(function()
                panel = require("ktui/sheets").panel_rect(self)
            end)
            if panel then
                local x2 = math.max(region.x, panel.x)
                local y2 = math.max(region.y or 0, panel.y)
                local x3 = math.min(region.x + (region.w or 0), panel.x + panel.w)
                local y3 = math.min((region.y or 0) + (region.h or 0), panel.y + panel.h)
                if x2 >= x3 or y2 >= y3 then
                    return -- behind the scrim: skip the wave entirely
                end
                region = { x = x2, y = y2, w = x3 - x2, h = y3 - y2 }
            end
        end
        -- Regional updates never flash by default: they are incremental
        -- repaints (scrolling, streaming) where a waveform flash would be
        -- jarring — except for the periodic ghost-healing escalation.
        if self:_ghost_flash_due() then
            UIManager:setDirty(self.view, "flashui", Geom:new(region))
        else
            UIManager:setDirty(self.view, "ui", Geom:new(region))
        end
        return
    end
    local mode = "ui"
    if full then
        if self._flash_pending then
            -- One real flash after a visual identity change (theme, font,
            -- density, chat style): the palette swap deserves a clean wave.
            self._flash_pending = nil
            mode = "full"
        else
            -- E-ink policy: routine "full" requests (navigate, toggle, save)
            -- ride on a no-flash "partial" refresh. KOReader itself promotes
            -- "partial" to a real flash every FULL_REFRESH_COUNT screen
            -- updates, so ghosting stays bounded without paying a flash on
            -- every tap (the flash was the single biggest latency source on
            -- real devices).
            mode = "partial"
        end
    end
    -- Full-dimen no-flash refreshes (toggles, saves, open/close panes)
    -- accumulate ghosting over the whole screen: same periodic escalation.
    if mode == "ui" and self:_ghost_flash_due() then
        mode = "flashui"
    end
    UIManager:setDirty(self.view, mode)
end

-- True once every REGIONAL_PER_FLASH no-flash repaints, but never twice
-- within GHOST_FLASH_MIN_INTERVAL seconds (bursts keep counting; the next
-- calm refresh fires the healing flash).
function App:_ghost_flash_due()
    self._noflash_count = (self._noflash_count or 0) + 1
    if self._noflash_count < self.REGIONAL_PER_FLASH then
        return false
    end
    local now = os.time()
    if now - (self._last_ghost_flash or 0) < self.GHOST_FLASH_MIN_INTERVAL then
        return false
    end
    self._noflash_count = 0
    self._last_ghost_flash = now
    return true
end

-- Forced flash: theme/font/language changes and explicit deep cleans.
function App:refresh_flash()
    self._flash_pending = nil
    if self.state.book_active then
        return
    end
    if self.view then
        self.view._chat_repaint_pending = true
        UIManager:setDirty(self.view, "full")
    end
end

function App:refresh_characters()
    local Storage = require("kt/files/storage")
    self.state.character_files = Storage.list_character_files()
end

-- Navigation

-- Push the page being left. Going to a page already in the history rewinds to it
-- instead, so Back never loops between two pages.
function App:_remember_page(target)
    local history = self.state.history or {}
    self.state.history = history
    for i, page in ipairs(history) do
        if page == target then
            while #history >= i do table.remove(history) end
            return
        end
    end
    local current = self.state.page
    if current and current ~= target then
        history[#history + 1] = current
    end
end

function App:can_go_back()
    return #(self.state.history or {}) > 0 or (self.state.page or "dashboard") ~= "dashboard"
end

-- The bottom bar switches sections: Back from a section goes home.
function App:reset_history()
    self.state.history = self.state.page ~= "dashboard" and { "dashboard" } or {}
end

function App:navigate(page, extra)
    require("ktui/gifanim").stop_all(self)
    require("ktui/kthtml").free_all(self)
    self:_remember_page(page)
    -- The honest per-chat gate: "did we LEAVE the chat screen to get
    -- here?" - the old current_chat_path check never cleared and showed
    -- "Apply to this chat" in settings forever.
    self.state.in_chat_context = (self.state.page == "chat")
    if page ~= "theme_edit" and page ~= "appearance_chat_edit" then
        self.state.editing_theme_id = nil
    end
    -- Same for the book look: a stale editing id would pin book_theme() to
    -- the edited theme and send knob changes to the store instead of the
    -- live look (the open book would never rebuild).
    if page ~= "settings_book_edit" and page ~= "settings_book_labels"
        and page ~= "settings_book_cover" and page ~= "appearance_book_edit" then
        self.state.editing_book_theme_id = nil
    end
    self.state.page = page
    if extra then
        for k, v in pairs(extra) do
            self.state[k] = v
        end
    end
    self:_reset_page_scroll(page)
    self:refresh(true)
end

function App:go_back()
    require("ktui/gifanim").stop_all(self)
    local prev = table.remove(self.state.history or {}) or "dashboard"
    self.state.page = prev
    -- The editor pages stay targeted when the user comes back from an
    -- advanced page: dropping the id here would strand the Essential screen
    -- (and write the next knob to the live look instead of the edited one).
    if prev ~= "theme_edit" and prev ~= "appearance_chat_edit" then
        self.state.editing_theme_id = nil
    end
    if prev ~= "settings_book_edit" and prev ~= "appearance_book_edit"
        and prev ~= "settings_book_labels" and prev ~= "settings_book_cover" then
        self.state.editing_book_theme_id = nil
    end
    self:_reset_page_scroll(prev)
    self:refresh(true)
end

-- === Dashboard: search / sort / filter / view ===
function App:set_dashboard_query(query)
    self.state.dashboard_query = query or ""
    self:refresh()
end

function App:set_dashboard_sort(sort)
    self.state.settings.dashboard_sort = sort
    Storage.save_settings(self.state.settings)
    self:refresh()
end

function App:set_dashboard_filter(filter)
    self.state.dashboard_filter = filter or "all"
    self:refresh()
end

function App:toggle_dashboard_view()
    local current = self.state.settings.dashboard_view == "list" and "grid" or "list"
    self.state.settings.dashboard_view = current
    Storage.save_settings(self.state.settings)
    self:refresh()
end

-- Toggle favorite from a card/list item (updates the item in place so the
-- drawn star reflects the new state immediately).
function App:toggle_favorite(item)
    local new_state = Storage.toggle_favorite(item.path)
    if item then
        item.fav = new_state
    end
    self:refresh(true)
    return new_state
end

-- Dashboard customization helpers (used by the Settings → Dashboard page and
-- by the dashboard renderer). Missing/odd values fall back to the defaults so
-- old settings files never break the layout.
function App:dashboard_columns()
    local c = tonumber(self.state.settings.dashboard_columns) or 3
    if c < 2 then
        c = 2
    elseif c > 4 then
        c = 4
    end
    return c
end

function App:dashboard_card_h()
    local Theme = require("ktui/theme")
    local heights = {
        short = Theme.scale(320),
        normal = Theme.metrics().card_h,
        tall = Theme.scale(480),
    }
    return heights[self.state.settings.dashboard_card_h] or Theme.metrics().card_h
end

function App:reset_dashboard_settings()
    local Sheets = require("ktui/sheets")
    local _ = require("gettext")
    local keys = {
        "dashboard_view", "dashboard_sort", "dashboard_columns",
        "dashboard_card_h", "dashboard_show_name", "dashboard_show_tags",
        "dashboard_show_meta", "dashboard_star", "dashboard_caption",
        "show_covers",
    }
    Sheets.confirm(self, {
        title = _("Restore defaults"),
        text = _("Reset dashboard settings?"),
        ok_label = _("Reset"),
        on_ok = function()
            for _, k in ipairs(keys) do
                if SETTINGS_DEFAULTS[k] ~= nil then
                    self.state.settings[k] = SETTINGS_DEFAULTS[k]
                end
            end
            Storage.save_settings(self.state.settings)
            self:refresh(true)
        end,
    })
end

function App:show_dashboard_search()
    local Modals = require("ktui/modals")
    local _ = require("gettext")
    local self_ref = self
    Modals.search(_("Search characters"), self.state.dashboard_query or "", _("Name, creator or tag"), function(text)
        self_ref:set_dashboard_query(text)
    end)
end

function App:show_chats_search()
    local Modals = require("ktui/modals")
    local _ = require("gettext")
    local self_ref = self
    Modals.search(_("Search chats"), self.state.chats_query or "", _("Chat, character or message"), function(text)
        self_ref:set_chats_query(text)
    end)
end

function App:set_chats_sort(sort)
    self.state.chats_sort = sort
    self:refresh()
end

function App:show_chats_sort()
    local Sheets = require("ktui/sheets")
    local _ = require("gettext")
    local self_ref = self
    local current = self.state.chats_sort or "recent"
    local options = {
        { value = "recent", text = _("Recent first") },
        { value = "name_asc", text = _("Name A-Z") },
        { value = "name_desc", text = _("Name Z-A") },
    }
    local actions = {}
    for _, o in ipairs(options) do
        table.insert(actions, {
            label = o.text,
            checked = (current == o.value),
            on_tap = function()
                self_ref:set_chats_sort(o.value)
            end,
        })
    end
    Sheets.show(self, { title = _("Sort chats"), actions = actions })
end

-- Chats modified since the Chats page was last opened (nav badge). First run
-- (last_seen == 0) stays silent so the whole history doesn't badge at once.
function App:chats_unseen_count()
    local last_seen = tonumber(self.state.settings.last_seen_chats) or 0
    if last_seen <= 0 then
        return 0
    end
    local lfs_ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if not lfs_ok then
        return 0
    end
    local count = 0
    for _, chat in ipairs(self.state.chats_index or {}) do
        local ok, mt = pcall(lfs.attributes, chat.path, "modification")
        if ok and tonumber(mt) and tonumber(mt) > last_seen then
            count = count + 1
        end
    end
    return count
end

-- Chats rows after the query filter + chosen sort. Shared by Pages.chats and
-- the header title's live count so both always agree. "recent" keeps the
-- chats_index's natural (mtime-desc) order.
function App:chats_visible()
    local Storage = require("kt/files/storage")
    local chats = {}
    local query = (self.state.chats_query or ""):lower()
    for _, chat in ipairs(self.state.chats_index or {}) do
        if query == "" then
            table.insert(chats, chat)
        else
            local name = (chat.text or chat.name or ""):lower()
            local char_name = (chat.character_name or ""):lower()
            local preview = (Storage.chat_preview(chat.path) or ""):lower()
            if name:find(query, 1, true) or char_name:find(query, 1, true) or preview:find(query, 1, true) then
                table.insert(chats, chat)
            end
        end
    end
    local sort = self.state.chats_sort or "recent"
    if sort == "name_asc" or sort == "name_desc" then
        table.sort(chats, function(a, b)
            local an = (a.text or a.name or ""):lower()
            local bn = (b.text or b.name or ""):lower()
            if sort == "name_desc" then
                return an > bn
            end
            return an < bn
        end)
    end
    return chats
end

function App:set_chats_query(query)
    self.state.chats_query = query or ""
    self.state.scroll["chats"] = 0
    self:refresh(true)
end

function App:show_dashboard_sort()
    local Sheets = require("ktui/sheets")
    local _ = require("gettext")
    local self_ref = self
    local current = self.state.settings.dashboard_sort or "name_asc"
    local options = {
        { value = "name_asc", text = _("Name A-Z") },
        { value = "name_desc", text = _("Name Z-A") },
        { value = "newest", text = _("Newest") },
        { value = "oldest", text = _("Oldest") },
        { value = "recent", text = _("Recent chats") },
        { value = "fav", text = _("Favorites first") },
    }
    local actions = {}
    for _, o in ipairs(options) do
        table.insert(actions, {
            label = o.text,
            checked = (current == o.value),
            on_tap = function()
                self_ref:set_dashboard_sort(o.value)
            end,
        })
    end
    Sheets.show(self, { title = _("Sort characters"), actions = actions })
end

function App:show_dashboard_filter()
    local Sheets = require("ktui/sheets")
    local _ = require("gettext")
    local self_ref = self
    local current = self.state.dashboard_filter or "all"
    local actions = {}
    local function add(label, value)
        table.insert(actions, { label = label, checked = (current == value), on_tap = function()
            self_ref:set_dashboard_filter(value)
        end })
    end
    add(_("All"), "all")
    add(_("Favorites"), "fav")
    -- Tag list (card meta cache + global tags). The dashboard only parses
    -- the cards it paints, so the filter sheet warms the cache here (an
    -- explicit user action) - otherwise the tag list would only show the
    -- tags of the cards that happened to be on screen.
    for _i, card_path in ipairs(Storage.list_character_files()) do
        self:card_meta(card_path)
    end
    local tags = {}
    for path, meta in pairs(self.state._card_cache or {}) do
        for _, t in ipairs(meta.tags or {}) do
            local tag = tostring(t)
            if tag ~= "" then
                tags[tag] = true
            end
        end
    end
    for path, tlist in pairs(self.state.settings.tag_map or {}) do
        for _, t in ipairs(tlist or {}) do
            local tag = tostring(t)
            if tag ~= "" then
                tags[tag] = true
            end
        end
    end
    for tag in pairs(tags) do
        add("#" .. tag, "tag:" .. tag)
    end
    Sheets.show(self, { title = _("Filter characters"), actions = actions })
end

-- Dashboard metadata for one card, parsed on first use and cached.
-- The old code parsed EVERY card before the filter and the visibility
-- check; on a Kindle with a large library that was the first-launch
-- stall (the base64 decode alone was ~200 ms per card).
function App:card_meta(path)
    local cache = self.state._card_cache
    if not cache then
        cache = {}
        self.state._card_cache = cache
    end
    local meta = cache[path]
    if meta then return meta end
    meta = {}
    local ok, card = pcall(require("kt/files/png").parse_character, path)
    if ok and type(card) == "table" then
        meta.version = card.character_version
        meta.creator = card.creator
        meta.tags = card.tags
        meta.card_name = card.name
        -- Token estimate = only what is actually sent to the LLM
        -- (system_prompt + description + personality + scenario +
        -- post_history_instructions). Rough heuristic: 1 token = 4 chars.
        local Models = require("kt/domain/models")
        meta.tokens = math.ceil(#Models.build_system_prompt(card) / 4)
    end
    cache[path] = meta
    return meta
end

-- Fill the metadata a card painter needs. The tag list is copied so the
-- global tag_map merge never mutates the cached metadata.
function App:apply_card_meta(item)
    if not item or not item.path then return item end
    local meta = self:card_meta(item.path)
    item.version = meta.version or ""
    item.creator = meta.creator or ""
    item.tokens = meta.tokens or 0
    local tags = {}
    if type(meta.tags) == "table" then
        for _i, tag_item in ipairs(meta.tags) do tags[#tags + 1] = tag_item end
    end
    local settings = self.state.settings or {}
    local global_tags = (settings.tag_map or {})[item.path]
    if type(global_tags) == "table" then
        local seen = {}
        for _i, tag_item in ipairs(tags) do seen[tostring(tag_item)] = true end
        for _i, tag_item in ipairs(global_tags) do
            if not seen[tostring(tag_item)] then
                tags[#tags + 1] = tag_item
                seen[tostring(tag_item)] = true
            end
        end
    end
    item.tags = tags
    -- Display the card's own name (not the file name); fall back to the
    -- file-derived name when the card has none.
    if type(meta.card_name) == "string" and meta.card_name ~= "" then
        item.display_name = meta.card_name
    else
        item.display_name = item.name
    end
    return item
end

-- Build the dashboard character items: parsed meta (cached), then filtered by
-- the current query/filter, then sorted by the chosen sort rule.
function App:dashboard_items()
    local items = {}
    for _, path in ipairs(Storage.list_character_files()) do
        table.insert(items, {
            path = path,
            name = Storage.character_name_from_path(path),
            fav = Storage.is_favorite(path),
        })
    end

    -- Metadata is needed to filter by name/creator/tag. Without such a
    -- filter the cards are parsed lazily, when they are painted.
    local query = (self.state.dashboard_query or ""):lower()
    local filter = self.state.dashboard_filter or "all"
    local needs_meta = (query ~= "") or filter:match("^tag:") ~= nil
    if needs_meta then
        for _i, card_item in ipairs(items) do
            self:apply_card_meta(card_item)
        end
    end

    -- Query filter (name / creator / tag, case-insensitive substring).
    -- Matches the displayed card name too, not just the file name.
    local q = (self.state.dashboard_query or ""):lower()
    if q ~= "" then
        local filtered = {}
        for _, it in ipairs(items) do
            local hit = (it.name or ""):lower():find(q, 1, true) ~= nil
            if not hit and it.display_name and it.display_name ~= it.name then
                hit = it.display_name:lower():find(q, 1, true) ~= nil
            end
            if not hit and it.creator ~= "" then
                hit = it.creator:lower():find(q, 1, true) ~= nil
            end
            if not hit then
                for _, t in ipairs(it.tags) do
                    if tostring(t):lower():find(q, 1, true) then
                        hit = true
                        break
                    end
                end
            end
            if hit then
                table.insert(filtered, it)
            end
        end
        items = filtered
    end

    -- Filter menu state
    local flt = self.state.dashboard_filter or "all"
    if flt == "fav" then
        local filtered = {}
        for _, it in ipairs(items) do
            if it.fav then
                table.insert(filtered, it)
            end
        end
        items = filtered
    elseif flt:match("^tag:") then
        local want = flt:sub(5)
        local filtered = {}
        for _, it in ipairs(items) do
            for _, t in ipairs(it.tags) do
                if tostring(t) == want then
                    table.insert(filtered, it)
                    break
                end
            end
        end
        items = filtered
    end

    -- Sort
    local sort = self.state.settings.dashboard_sort or "name_asc"
    local function by_name(a, b)
        return (a.name or ""):lower() < (b.name or ""):lower()
    end
    if sort == "name_asc" or sort == "name_desc" then
        table.sort(items, by_name)
        if sort == "name_desc" then
            local rev = {}
            for i = #items, 1, -1 do
                table.insert(rev, items[i])
            end
            items = rev
        end
    elseif sort == "newest" or sort == "oldest" then
        local lfs = require("libs/libkoreader-lfs")
        local mtimes = {}
        for _, it in ipairs(items) do
            local ok, mtime = pcall(lfs.attributes, it.path, "modification")
            mtimes[it] = (ok and tonumber(mtime)) or 0
        end
        table.sort(items, function(a, b)
            local ma = mtimes[a] or 0
            local mb = mtimes[b] or 0
            if ma == mb then
                return by_name(a, b)
            end
            if sort == "newest" then
                return ma > mb
            end
            return ma < mb
        end)
    elseif sort == "recent" then
        local last_chat = {}
        for _, chat in ipairs(self.state.chats_index or {}) do
            local key = chat.character_path
            local mod = chat.modified or 0
            if not last_chat[key] or mod > last_chat[key] then
                last_chat[key] = mod
            end
        end
        table.sort(items, function(a, b)
            local ma = last_chat[a.path] or 0
            local mb = last_chat[b.path] or 0
            if ma == mb then
                return by_name(a, b)
            end
            return ma > mb
        end)
    elseif sort == "fav" then
        table.sort(items, function(a, b)
            if a.fav ~= b.fav then
                return a.fav
            end
            return by_name(a, b)
        end)
    end

    return items
end

-- === Character Actions ===
App.CHARACTER_FIELDS = {
    { key = "name", title = "Name" },
    { key = "description", title = "Description", multiline = true },
    { key = "personality", title = "Personality", multiline = true },
    { key = "scenario", title = "Scenario", multiline = true },
    { key = "first_mes", title = "First Message", multiline = true },
    { key = "alternate_greetings", title = "Alternate Greetings", multiline = true },
    { key = "mes_example", title = "Example Messages", multiline = true },
    { key = "system_prompt", title = "System Prompt", multiline = true },
    { key = "post_history_instructions", title = "Post-History Instructions", multiline = true },
    { key = "creator_notes", title = _("Creator Notes"), multiline = true },
    { key = "creator", title = "Creator" },
    { key = "tags", title = "Tags (comma separated)" },
    { key = "character_version", title = "Version" },
}

function App:show_character_actions(item)
    local Sheets = require("ktui/sheets")
    local _ = require("gettext")
    local self_ref = self

    local char_name = item.display_name or Storage.character_name_from_path(item.path)
    local is_fav = item.fav

    local actions = {
        { label = _("New Chat"), icon = "chat", on_tap = function()
                self_ref:start_new_chat(item.path, char_name)
            end,
        },
        { label = is_fav and _("Remove Favorite") or _("Add to Favorites"), icon = is_fav and "star-empty" or "star", on_tap = function()
                self_ref:toggle_favorite(item)
            end,
        },
        { label = _("View Card"), icon = "eye", on_tap = function()
                self_ref:view_character(item)
            end,
        },
        { label = _("Edit Card"), icon = "edit", on_tap = function()
                self_ref:show_character_editor(item)
            end,
        },
        { label = _("Duplicate"), icon = "copy", on_tap = function()
                self_ref:duplicate_character(item)
            end,
        },
        { label = _("Export Card"), icon = "upload", on_tap = function()
                self_ref:export_character(item)
            end,
        },
        { label = _("Edit Tags"), icon = "tag", on_tap = function()
                self_ref:edit_character_tags(item)
            end,
        },
        { label = _("Delete"), icon = "trash", danger = true, on_tap = function()
                Sheets.confirm(self_ref, {
                    title = _("Delete character"),
                    text = _("Delete this character and all its chats?"),
                    ok_label = _("Delete"), danger = true,
                    on_ok = function()
                        self_ref:delete_character(item)
                    end,
                })
            end,
        },
    }

    Sheets.show(self_ref, { title = char_name, actions = actions })
end

-- Global character tags (settings.tag_map, keyed by card path)
function App:edit_character_tags(item)
    local Modals = require("ktui/modals")
    local _ = require("gettext")
    local self_ref = self
    local path = item.path
    local current = table.concat((self.state.settings.tag_map or {})[path] or {}, ", ")
    local name = item.display_name or Storage.character_name_from_path(path)
    Modals.input(_("Tags") .. " - " .. name, current, _("Comma separated"), _("Save"), function(text)
        local tags = {}
        for part in tostring(text or ""):gmatch("[^,]+") do
            local t = part:match("^%s*(.-)%s*$")
            if t ~= "" then table.insert(tags, t) end
        end
        self_ref.state.settings.tag_map = self_ref.state.settings.tag_map or {}
        if #tags > 0 then
            self_ref.state.settings.tag_map[path] = tags
        else
            self_ref.state.settings.tag_map[path] = nil
        end
        Storage.save_settings(self_ref.state.settings)
        self_ref.state._card_cache = nil
        self_ref:refresh(true)
    end)
end

function App:view_character(item)
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("gettext")
    local path = item.path
    local ok, card = pcall(require("kt/files/png").parse_character, path)
    if not ok or type(card) ~= "table" then
        UIManager:show(InfoMessage:new{ text = _("Could not read this character card."), timeout = 3 })
        return
    end
    self.state.viewing_character = {
        path = path,
        card = card,
        name = card.name or Storage.character_name_from_path(path),
    }
    -- Token estimate for the header (same heuristic as the dashboard, once
    -- per visit instead of per paint).
    do
        local ok_m, Models = pcall(require, "kt/domain/models")
        if ok_m and Models and Models.build_system_prompt then
            local ok_b, sysprompt = pcall(Models.build_system_prompt, card)
            if ok_b and type(sysprompt) == "string" then
                self.state.viewing_character.tokens = math.ceil(#sysprompt / 4)
            end
        end
    end
    -- Collapsed sections reset per visit (all closed).
    self.state.character_view_open = nil
    self:navigate("character_view")
end

-- Full-screen view of a character card image with zoom (KOReader ImageViewer).
function App:show_character_image_fullscreen(path)
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("gettext")
    local lfs = require("libs/libkoreader-lfs")
    if not path or path == "" or not lfs.attributes(path) then
        return
    end
    -- renderImageFile is a METHOD (RenderImage:renderImageFile(file)) - call
    -- it with self, or the path lands in `self` and the open fails.
    local RenderImage = require("ui/renderimage")
    local ok, bb = pcall(RenderImage.renderImageFile, RenderImage, path)
    if not ok or not bb then
        UIManager:show(InfoMessage:new{ text = _("Could not load the image."), timeout = 3 })
        return
    end
    -- NOTE: the buffer is a raw FFI BlitBuffer struct: never assign custom
    -- fields on it (e.g. bb._disposed crashes with "has no member named").
    -- Ownership passes to the viewer via image_disposable below.
    local viewer = require("ui/widget/imageviewer"):new{
        image = bb,
        fullscreen = true,
        with_title_bar = false,
        image_disposable = true,
    }
    UIManager:show(viewer)
end

function App:show_character_editor(item)
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("gettext")
    local path = item.path
    local card = item._card_cache
    if not card then
        local ok, parsed = pcall(require("kt/files/png").parse_character, path)
        if not ok or type(parsed) ~= "table" then
            UIManager:show(InfoMessage:new{ text = _("Could not read this character card."), timeout = 3 })
            return
        end
        card = parsed
    end
    self.state.editing_character = {
        path = path,
        card = card,
        name = card.name or Storage.character_name_from_path(path),
    }
    self:navigate("character_editor")
end

function App:edit_character_field(key)
    local Modals = require("ktui/modals")
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("gettext")
    local editing = self.state.editing_character
    if not editing or not editing.card then return end
    local fields = App.CHARACTER_FIELDS
    local self_ref = self
    local field = nil
    for _, f in ipairs(fields) do
        if f.key == key then field = f break end
    end
    if not field then return end

    -- Alternate greetings have a dedicated sub-page (add/edit/delete per item)
    if key == "alternate_greetings" then
        self:open_character_greetings()
        return
    end

    local function to_edit_value(k)
        local v = editing.card[k]
        if k == "alternate_greetings" and type(v) == "table" then
            return table.concat(v, "\n\n")
        elseif k == "tags" and type(v) == "table" then
            return table.concat(v, ", ")
        end
        return tostring(v or "")
    end

    Modals.input(_(field.title), to_edit_value(key), _(field.title), _("Save"), function(text)
        text = text or ""
        if key == "alternate_greetings" then
            local arr = {}
            for line in text:gmatch("[^\n]+") do
                if line ~= "" then table.insert(arr, line) end
            end
            editing.card.alternate_greetings = arr
        elseif key == "tags" then
            local arr = {}
            for tag in text:gmatch("[^,]+") do
                local t = tag:match("^%s*(.-)%s*$")
                if t ~= "" then table.insert(arr, t) end
            end
            editing.card.tags = arr
        else
            editing.card[key] = text
        end
        self_ref:refresh(true)
    end, field.multiline)
end

-- === Alternate Greetings (sub-page of the card editor) ===
-- Individual first messages used when starting a new chat. Lives in the
-- character card's `alternate_greetings` array; `first_mes` is separate.
function App:open_character_greetings()
    if not self.state.editing_character then return end
    self:navigate("character_greetings")
end

function App:add_character_greeting()
    local Modals = require("ktui/modals")
    local _ = require("gettext")
    local editing = self.state.editing_character
    if not editing or not editing.card then return end
    local self_ref = self
    Modals.input(_("New Greeting"), "", _("First message for a new chat"), _("Add"), function(text)
        text = text or ""
        text = text:gsub("^%s+", ""):gsub("%s+$", "")
        if text == "" then return end
        local greetings = editing.card.alternate_greetings
        if type(greetings) ~= "table" then greetings = {} end
        table.insert(greetings, text)
        editing.card.alternate_greetings = greetings
        self_ref:refresh(true)
    end, true)
end

function App:edit_character_greeting(index)
    local Modals = require("ktui/modals")
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("gettext")
    local editing = self.state.editing_character
    if not editing or not editing.card then return end
    local greetings = editing.card.alternate_greetings
    if type(greetings) ~= "table" or not greetings[index] then return end
    local self_ref = self
    Modals.input(_("Edit Greeting"), greetings[index], _("Greeting for a new chat"), _("Save"), function(text)
        text = text or ""
        text = text:gsub("^%s+", ""):gsub("%s+$", "")
        if text == "" then
            UIManager:show(InfoMessage:new{ text = _("Greeting must not be empty."), timeout = 3 })
            return
        end
        greetings[index] = text
        editing.card.alternate_greetings = greetings
        self_ref:refresh(true)
    end, true)
end

function App:delete_character_greeting(index)
    local Sheets = require("ktui/sheets")
    local _ = require("gettext")
    local editing = self.state.editing_character
    if not editing or not editing.card then return end
    local self_ref = self
    Sheets.confirm(self_ref, {
        title = _("Delete greeting"),
        text = _("Delete this greeting?"),
        ok_label = _("Delete"), danger = true,
        on_ok = function()
            local greetings = editing.card.alternate_greetings
            if type(greetings) ~= "table" then return end
            table.remove(greetings, index)
            self_ref:refresh(true)
        end,
    })
end

function App:save_character_edit()
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("gettext")
    local editing = self.state.editing_character
    if not editing or not editing.card then return end
    local ok, err = pcall(require("kt/files/export").rewrite_png_card, editing.path, editing.card)
    if not ok or not err then
        UIManager:show(InfoMessage:new{ text = _("Failed to save: ") .. tostring(err or "error"), timeout = 4 })
        return
    end
    if self.state._card_cache and self.state._card_cache[editing.path] then
        self.state._card_cache[editing.path] = nil
    end
    self.state.editing_character = nil
    self:refresh_characters()
    self:go_back()
    UIManager:show(InfoMessage:new{ text = _("Character card saved!"), timeout = 2 })
end

function App:duplicate_character(item)
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("gettext")
    local path = item.path
    local base = (item.display_name or Storage.character_name_from_path(path)) .. " (copy)"
    local ext = (path:lower():match("%.([^%.]+)$") or "png")
    local dest = Storage.unique_path(Storage.characters_dir(), Util.safe_filename(base), ext)
    local ok, err = pcall(require("kt/files/export").copy_file, path, dest)
    if not ok or not err then
        UIManager:show(InfoMessage:new{ text = _("Failed to duplicate: ") .. tostring(err or "error"), timeout = 4 })
        return
    end
    self:refresh_characters()
    self:refresh(true)
    UIManager:show(InfoMessage:new{ text = _("Character duplicated!"), timeout = 2 })
end

function App:delete_character(item)
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("gettext")
    local path = item.path
    local name = item.display_name or Storage.character_name_from_path(path)
    -- remove favorite
    if Storage.is_favorite(path) then
        Storage.toggle_favorite(path)
    end
    -- remove chats; a card sharing the name keeps the chats that are not ours
    local shared = false
    for _i, other in ipairs(Storage.list_character_files()) do
        if other ~= path then
            local other_name = self:card_meta(other).card_name
            if type(other_name) ~= "string" or other_name == "" then
                other_name = Storage.character_name_from_path(other)
            end
            if other_name:lower() == name:lower() then
                shared = true
                break
            end
        end
    end
    Storage.delete_chats_for(name, shared and path or nil)
    -- Every generated book belongs to a chat that just went away: drop the
    -- whole cache (it is regenerated on demand).
    self:_book_forget(nil)
    -- remove card file
    os.remove(path)
    if self.state._card_cache then
        self.state._card_cache[path] = nil
    end
    self:refresh_characters()
    self:refresh(true)
    UIManager:show(InfoMessage:new{ text = _("Character deleted."), timeout = 2 })
end

-- === Personas ===
function App:edit_persona(persona)
    local Modals = require("ktui/modals")
    local _ = require("gettext")
    local self_ref = self
    persona = persona or {}
    Modals.multi_input(persona.id and _("Edit Persona") or _("New Persona"), {
        { text = persona.name or "", hint = _("Name") },
        { text = persona.description or "", hint = _("Description (sent as context to AI)") },
    }, _("Save"), function(fields)
        local name = fields and fields[1]
        if not name or name == "" then
            UIManager:show(InfoMessage:new{ text = _("Please give the persona a name.") })
            return
        end
        Storage.upsert_persona({
            id = persona.id,
            name = name,
            description = (fields and fields[2]) or "",
        })
        self_ref:refresh(true)
    end)
end

function App:set_persona_image(persona)
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("gettext")
    local self_ref = self
    self:choose_file_path(function(file_path)
        local ext = (file_path:lower():match("%.([^%.]+)$") or "")
        if ext ~= "png" and ext ~= "jpg" and ext ~= "jpeg" and ext ~= "webp" then
            UIManager:show(InfoMessage:new{
                text = _("Please select an image file (.png, .jpg, .webp)."),
                timeout = 3,
            })
            return
        end
        local dest = Storage.personas_images_dir() .. "/" .. (persona.id or "persona") .. "." .. ext
        local f = io.open(file_path, "rb")
        if not f then
            UIManager:show(InfoMessage:new{ text = _("Could not read the image."), timeout = 3 })
            return
        end
        local content = f:read("*a")
        f:close()
        local out = io.open(dest, "wb")
        if not out then
            UIManager:show(InfoMessage:new{ text = _("Could not save the image."), timeout = 3 })
            return
        end
        out:write(content)
        out:close()
        persona.avatar = dest
        Storage.upsert_persona(persona)
        self_ref:refresh(true)
    end)
end

function App:show_persona_actions(persona)
    local Sheets = require("ktui/sheets")
    local _ = require("gettext")
    local self_ref = self
    local data = Storage.list_personas()
    local is_active = (persona.id == data.active)

    local actions = {
        { label = _("Edit"), icon = "edit", on_tap = function()
                self_ref:edit_persona(persona)
            end,
        },
        { label = _("Duplicate"), icon = "copy", on_tap = function()
                local dup = {}
                for k, v in pairs(persona) do dup[k] = v end
                dup.id = nil
                dup.name = (dup.name or "Persona") .. " (copy)"
                Storage.upsert_persona(dup)
                self_ref:refresh(true)
            end,
        },
        { label = _("Set Image"), icon = "image", on_tap = function()
                self_ref:set_persona_image(persona)
            end,
        },
    }
    if persona.avatar and persona.avatar ~= "" then
        table.insert(actions, {
            label = _("Remove Image"), icon = "ban", on_tap = function()
                persona.avatar = nil
                Storage.upsert_persona(persona)
                self_ref:refresh(true)
            end,
        })
    end
    if not is_active then
        table.insert(actions, {
            label = _("Set as Active"), icon = "check", on_tap = function()
                Storage.set_active_persona(persona.id)
                self_ref:refresh(true)
            end,
        })
    end
    table.insert(actions, {
        label = _("Delete"), icon = "trash", danger = true, on_tap = function()
            Sheets.confirm(self_ref, {
                title = _("Delete persona"),
                text = _("Delete this persona permanently?"),
                ok_label = _("Delete"), danger = true,
                on_ok = function()
                    Storage.delete_persona(persona.id)
                    self_ref:refresh(true)
                end,
            })
        end,
    })
    Sheets.show(self_ref, { title = persona.name or "?", actions = actions })
end

function App:choose_chat_persona()
    local Sheets = require("ktui/sheets")
    local _ = require("gettext")
    local self_ref = self
    local data = Storage.list_personas()
    local current = self.state.current_chat_persona_id

    local actions = {
        { label = _("None"), checked = current == nil, on_tap = function()
                self_ref:set_chat_persona(nil)
            end,
        },
    }
    for _, p in ipairs(data.list or {}) do
        table.insert(actions, {
            label = p.name or "?",
            checked = (current == p.id),
            on_tap = function()
                self_ref:set_chat_persona(p.id)
            end,
        })
    end
    Sheets.show(self, { title = _("Select Persona"), actions = actions })
end

function App:set_chat_persona(persona_id)
    self.state.current_chat_persona_id = persona_id
    local path = self.state.current_chat_path
    if path then
        local chat_data = Storage.load_chat(path)
        if chat_data and chat_data.header and chat_data.header.chat_metadata then
            chat_data.header.chat_metadata.persona_id = persona_id
            local p = Storage.get_persona(persona_id)
            chat_data.header.chat_metadata.persona = p and p.name or nil
            Storage.save_chat(path, chat_data.header, chat_data.messages)
        end
    end
    self:_book_mutated({ kind = "mutation" })
    self:refresh(true)
end

-- === Export / Import ===

-- PathChooser:init() ignores a ui passed in its options and resolves the
-- current ReaderUI/FileManager singleton itself. After our book closes both
-- can be nil, so give it a minimal real-shortcuts-backed host only while the
-- constructor runs, then restore the singleton immediately.
local function new_path_chooser(options)
    local PathChooser = require("ui/widget/pathchooser")
    local ReaderUI = require("apps/reader/readerui")
    local FileManager = require("apps/filemanager/filemanager")
    if ReaderUI.instance or FileManager.instance then
        return PathChooser:new(options)
    end

    local FileManagerShortcuts = require("apps/filemanager/filemanagershortcuts")
    local FileManagerBookInfo = require("apps/filemanager/filemanagerbookinfo")
    local host = {
        selected_files = {},
        handleEvent = function() end,
    }
    host.folder_shortcuts = FileManagerShortcuts:new{ ui = host }
    host.bookinfo = FileManagerBookInfo:new{ ui = host }
    ReaderUI.instance = host
    local ok, chooser = pcall(PathChooser.new, PathChooser, options)
    ReaderUI.instance = nil
    if not ok then error(chooser, 0) end
    return chooser
end

function App:choose_export_dir(on_pick)
    local dir_chooser = new_path_chooser{
        select_directory = true,
        select_file = false,
        path = "/home",
        onConfirm = function(dir)
            if dir and dir ~= "" and on_pick then on_pick(dir) end
        end,
    }
    UIManager:show(dir_chooser)
end

function App:export_chat(path)
    local _ = require("gettext")
    path = path or self.state.current_chat_path
    if not path then return end
    local chat_name = "chat"
    local chat_data = Storage.load_chat(path)
    if chat_data and chat_data.header and chat_data.header.chat_metadata
        and chat_data.header.chat_metadata.chat_name then
        chat_name = chat_data.header.chat_metadata.chat_name
    end
    local fname = Util.safe_filename(chat_name) .. ".jsonl"
    self:choose_export_dir(function(dir)
        local Export = require("kt/files/export")
        local ok, res = Export.copy_file(path, dir .. "/" .. fname)
        if ok then
            UIManager:show(InfoMessage:new{ text = _("Chat exported to ") .. res, timeout = 3 })
        else
            UIManager:show(InfoMessage:new{ text = _("Export failed: ") .. tostring(res) })
        end
    end)
end

function App:export_character(item)
    local Modals = require("ktui/modals")
    local _ = require("gettext")
    local self_ref = self
    local Png = require("kt/files/png")
    local character, parse_err = Png.parse_character(item.path)
    if not character then
        UIManager:show(InfoMessage:new{ text = _("Could not parse character card.") .. (parse_err and ("\n" .. tostring(parse_err)) or ""), timeout = 3 })
        return
    end
    local char_name = item.display_name or Storage.character_name_from_path(item.path)
    local fname_base = Util.safe_filename(char_name)
    local Sheets = require("ktui/sheets")
    Sheets.show(self_ref, { title = _("Export Card"), actions = {
        { label = _("Export PNG"), icon = "image", on_tap = function()
                self_ref:choose_export_dir(function(dir)
                    local Export = require("kt/files/export")
                    local ok, res = Export.character_to_png(character,
                        dir .. "/" .. fname_base .. ".png", item.path)
                    if ok then
                        UIManager:show(InfoMessage:new{ text = _("Card exported to ") .. res, timeout = 3 })
                    else
                        UIManager:show(InfoMessage:new{ text = _("Export failed: ") .. tostring(res) })
                    end
                end)
            end,
        },
        { label = _("Export JSON"), icon = "file", on_tap = function()
                self_ref:choose_export_dir(function(dir)
                    local Export = require("kt/files/export")
                    local ok, res = Export.character_to_json(character, dir .. "/" .. fname_base .. ".json")
                    if ok then
                        UIManager:show(InfoMessage:new{ text = _("Card exported to ") .. res, timeout = 3 })
                    else
                        UIManager:show(InfoMessage:new{ text = _("Export failed: ") .. tostring(res) })
                    end
                end)
            end,
        },
    } })
end

function App:import_chat(file_path)
    local Modals = require("ktui/modals")
    local lfs = require("libs/libkoreader-lfs")
    local _ = require("gettext")

    -- Detect SillyTavern chat: first line is a header with chat_metadata
    local f = io.open(file_path, "rb")
    if not f then
        UIManager:show(InfoMessage:new{ text = _("Could not open file."), timeout = 2 })
        return
    end
    local first_line = f:read("*l")
    f:close()
    local ok, header = pcall(require("json").decode, first_line or "")
    if not ok or type(header) ~= "table" or type(header.chat_metadata) ~= "table" then
        UIManager:show(InfoMessage:new{
            text = _("Unsupported chat file. Expected a SillyTavern JSONL chat."),
            timeout = 3,
        })
        return
    end
    local meta = header.chat_metadata
    local chat_name = "Imported"
    if type(meta.chat_name) == "string" and meta.chat_name ~= "" then
        chat_name = meta.chat_name
    end

    local function do_import(target_char)
        local dir = Storage.chat_dir(target_char)
        local base = Util.safe_filename(chat_name) .. " imported"
        local dest = dir .. "/" .. base .. ".jsonl"
        local n = 2
        while lfs.attributes(dest) do
            dest = dir .. "/" .. base .. " (" .. tostring(n) .. ").jsonl"
            n = n + 1
        end
        local Export = require("kt/files/export")
        local copy_ok, copy_res = Export.copy_file(file_path, dest)
        if not copy_ok then
            UIManager:show(InfoMessage:new{ text = _("Import failed: ") .. tostring(copy_res) })
            return
        end
        self:refresh_chats_index()
        self:refresh(true)
        UIManager:show(InfoMessage:new{ text = _("Chat imported!") .. "\n" .. dest, timeout = 3 })
    end

    -- Our own exports carry character_name in chat_metadata → import directly
    if type(meta.character_name) == "string" and meta.character_name ~= "" then
        do_import(meta.character_name)
        return
    end

    -- SillyTavern native chats: let the user pick the target character
    local Sheets = require("ktui/sheets")
    local actions = {}
    for _, cpath in ipairs(Storage.list_character_files()) do
        local cname = Storage.character_name_from_path(cpath)
        table.insert(actions, {
            label = cname, icon = "user",
            on_tap = function() do_import(cname) end,
        })
    end
    table.insert(actions, {
        label = _("Unknown character"), icon = "question-circle",
        on_tap = function() do_import(_("Unknown")) end,
    })
    Sheets.show(self, { title = _("Import into which character?"), actions = actions })
end

-- === Chat Flow ===

function App:start_new_chat(char_path, char_name)
    local Modals = require("ktui/modals")
    local InfoMessage = require("ui/widget/infomessage")
    local UIManager = require("ui/uimanager")
    local _ = require("gettext")

    -- Step 1: Get connections
    local connections = Storage.list_connections()
    if #connections == 0 then
        UIManager:show(InfoMessage:new{
            text = _("No API connections yet!\nGo to API tab to add one."),
            timeout = 3,
        })
        return
    end

    -- Step 2: Choose connection
    local Sheets = require("ktui/sheets")
    local conn_items = {}
    for _, conn in ipairs(connections) do
        table.insert(conn_items, {
            label = conn.name .. " (" .. (conn.model_id or "?") .. ")",
            icon = "plug",
            on_tap = function()
                self:_finalize_new_chat(char_path, char_name, conn)
            end,
        })
    end

    Sheets.show(self, { title = _("Select API Connection"), actions = conn_items })
end

-- SillyTavern parity for new chats: ST names them "<character> -
-- <humanizedDateTime()>" (YYYY-MM-DD@HHhMMmSSsMMMms - see humanizedDateTime()
-- in SillyTavern's public/scripts/RossAscends-mods.js) and that name IS the
-- chat file name. We keep asking for a name, with this one pre-filled.
function App:_st_chat_default_name(char_name)
    local now = require("socket").gettime()
    local ms = math.floor((now % 1) * 1000)
    return string.format("%s - %s@%sh%sm%ss%03dms",
        tostring(char_name or "Chat"),
        os.date("%Y-%m-%d"), os.date("%H"), os.date("%M"), os.date("%S"), ms)
end

function App:_finalize_new_chat(char_path, char_name, connection)
    local Modals = require("ktui/modals")
    local _ = require("gettext")

    -- Parse character from PNG (SillyTavern format)
    local Png = require("kt/files/png")
    local character, parse_err = Png.parse_character(char_path)
    if not character then
        -- Fallback: use filename as name
        character = {
            id = char_name,
            name = char_name,
            first_mes = "",
            alternate_greetings = {},
            description = "",
            personality = "",
            scenario = "",
            system_prompt = "",
            post_history_instructions = "",
            png_path = char_path,
        }
    end
    character.png_path = char_path

    -- Gather available greetings (first_mes + alternate_greetings)
    local greetings = {}
    if type(character.first_mes) == "string" and character.first_mes ~= "" then
        table.insert(greetings, character.first_mes)
    end
    if type(character.alternate_greetings) == "table" then
        for _, g in ipairs(character.alternate_greetings) do
            if type(g) == "string" and g ~= "" then
                table.insert(greetings, g)
            end
        end
    end

    local function proceed_with(greeting)
        -- Step 3: Name the chat (ST-style default, pre-filled; we still ask)
        local default_name = App:_st_chat_default_name(char_name)
        Modals.input(_("Chat Name"), default_name, _("Enter a name for this chat"), _("Start"), function(chat_name)
            if not chat_name or chat_name == "" then
                chat_name = default_name
            end
            self:_start_new_chat(char_path, char_name, connection, character, chat_name, greeting)
        end)
    end

    -- Step 2b: Let the user pick which greeting to start with (if any choice)
    if #greetings <= 1 then
        proceed_with(greetings[1])
        return
    end

    local items = {}
    local Sheets = require("ktui/sheets")
    local Widgets = require("ktui/widgets")
    for i, g in ipairs(greetings) do
        local preview = Widgets.truncate((g):gsub("\r", " "):gsub("\n", " "), 45)
        table.insert(items, {
            label = tostring(i) .. ". " .. preview,
            on_tap = function() proceed_with(g) end,
        })
    end
    table.insert(items, {
        label = _("No greeting"),
        on_tap = function() proceed_with(nil) end,
    })
    Sheets.show(self, { title = _("Select greeting"), actions = items })
end

function App:_start_new_chat(char_path, char_name, connection, character, chat_name, greeting)
    local _ = require("gettext")

    self:_cancel_generation()

    -- Create the chat in storage
    local persona_id = Storage.get_active_persona()
    local chat_info = Storage.create_chat(char_name, char_path, chat_name, connection.id, persona_id, nil)
    if persona_id then
        local p = Storage.get_persona(persona_id)
        if p then
            local chat_data = Storage.load_chat(chat_info.path)
            if chat_data and chat_data.header and chat_data.header.chat_metadata then
                chat_data.header.chat_metadata.persona = p.name or nil
                Storage.save_chat(chat_info.path, chat_data.header, chat_data.messages)
            end
        end
    end

    -- Build messages with the chosen greeting as initial message.
    -- ST parity: macros in the greeting ({{user}}/{{char}}) expand NOW
    -- against the creation-time persona - a raw greeting would teach the
    -- model to echo "{{user}}" literally in its replies.
    local initial_messages = {}
    if greeting and greeting ~= "" then
        local Models = require("kt/domain/models")
        local persona_name = nil
        if persona_id then
            local pp = Storage.get_persona(persona_id)
            if pp and pp.name and pp.name ~= "" then
                persona_name = pp.name
            end
        end
        greeting = Models.expand_macros(greeting, {
            char = char_name or "",
            user = persona_name or "You",
            persona = "",
        })
        table.insert(initial_messages, {
            role = "assistant",
            content = greeting,
            name = char_name,
            send_date = os.time(),
            swipes = { greeting },
            swipe_id = 1,
        })
        -- Save greeting to JSONL immediately
        Storage.append_message(chat_info.path, "assistant", greeting, { swipes = { greeting }, swipe_id = 1 })
    end
    self.state.chat_first_mes = greeting or ""

    -- Enter chat view
    self.state.current_chat_id = chat_info.id
    self.state.current_character = char_name
    self.state.current_character_file = char_path
    self.state.current_character_data = character
    self.state.current_chat_path = chat_info.path
    self.state.current_chat_persona_id = persona_id
    self.state.current_connection = connection
    self.state.messages = initial_messages
    self.state.scroll["chat_" .. chat_info.id] = 999999
    self:notify_extensions("chat_changed", { path = chat_info.path })
    self:refresh_chats_index()

    -- Honor the display mode for freshly created chats too. open_chat() is
    -- NOT reused here: it reloads the chat from disk and resets the state we
    -- just built.
    if self.state.settings.chat_mode == "book" then
        self:open_book(chat_info.path)
        return
    end

    self:navigate("chat")
end

-- Load one chat into App.state (character, persona, preset, connection,
-- messages). Shared by the canvas chat and book mode so both always drive the
-- same live state; a book refresh never has to re-read the disk.
function App:_load_chat_state(char_name, chat_path, connection)
    local chat_data = Storage.load_chat(chat_path)
    if not chat_data then
        return nil
    end

    local metadata = chat_data.header and chat_data.header.chat_metadata or {}
    local active_name = metadata.character_name or char_name or Storage.character_name_from_path(chat_path)
    local character_file = metadata.character_path
    local character_data
    if character_file then
        local Png = require("kt/files/png")
        local parsed_character = Png.parse_character(character_file)
        if parsed_character then
            character_data = parsed_character
        end
    end
    if not character_data then
        character_data = {
            id = active_name,
            name = active_name,
            description = "",
            personality = "",
            scenario = "",
            system_prompt = "",
            post_history_instructions = "",
            png_path = character_file,
        }
    end

    local active_connection = connection
    if not active_connection and metadata.connection_id then
        local connections = Storage.list_connections()
        for _, c in ipairs(connections) do
            if c.id == metadata.connection_id then
                active_connection = c
                break
            end
        end
    end

    self.state.current_chat_id = chat_path:match("([^/]+)%.jsonl$") or "chat"
    self.state.current_character = active_name
    self.state.current_character_file = character_file
    self.state.current_character_data = character_data
    self.state.current_chat_path = chat_path
    self.state.current_chat_persona_id = metadata.persona_id
    self.state.current_chat_preset_id = metadata.preset_id
    -- Per-chat bubble theme (Chat Options > Bubble theme). A nil key means
    -- "follow the global default"; "" would never be stored (nil instead).
    self.state.current_chat_bubble_theme_id = metadata.bubble_theme_id or nil
    self.state.current_chat_book_theme_id = metadata.book_theme_id or nil
    self:refresh_book_theme()
    self.state.current_connection = active_connection
    self.state.messages = chat_data.messages or {}
    self.state.chat_first_mes = ""
    self.state.user_scrolled_up = nil
    self.state.reasoning_open = {}
    self.state.reasoning_full = {}
    self.state.scroll["chat_" .. self.state.current_chat_id] = 999999
    return chat_data
end

-- Enter an existing chat
function App:open_chat(char_name, chat_path, connection)
    -- Cancel any generation still running for the previous chat: its reply
    -- would otherwise land in this chat's in-memory message list (or block
    -- Send here until it finished).
    self:_cancel_generation()
    local chat_data = self:_load_chat_state(char_name, chat_path, connection)
    if not chat_data then
        UIManager:show(InfoMessage:new{
            text = _("Could not load chat."),
            timeout = 2,
        })
        return
    end

    -- Extensions: the open chat changed (ST's CHAT_CHANGED). A hook that keeps
    -- per-chat state rebinds here instead of polling api.chat.path().
    self:notify_extensions("chat_changed", {
        path = self.state.current_chat_path,
    })

    -- Book mode: the chat opens as a book in KOReader's native reader. The
    -- canvas stays underneath (untouched) and is back when the reader closes;
    -- force_list is the explicit "open in list view" escape hatch.
    if self.state.settings.chat_mode == "book" and not self.state.force_list then
        self:open_book(chat_path)
        return
    end

    self:navigate("chat")
end

-- Open a chat as a "book" in the native reader (crengine).
function App:open_book(chat_path)
    if not chat_path then return end
    if self.state.current_chat_path ~= chat_path or not self.state.messages then
        if not self:_load_chat_state(nil, chat_path, self.state.current_connection) then
            UIManager:show(InfoMessage:new{
                text = _("Could not load chat."),
                timeout = 2,
            })
            return
        end
    end

    local Session = require("kt/modes/book/session")
    local path, err = Session.open(self, chat_path)
    if not path then
        require("logger").warn("kotavern/book: open failed:", tostring(err))
        UIManager:show(InfoMessage:new{
            text = _("Could not create the book file."),
            timeout = 3,
        })
        return
    end
    self.state.book_active = true
end

-- Called by the book session when the reader closes. The canvas app was
-- sitting underneath the whole time: return to the exact page it was on.
function App:on_book_closed()
    self.state.book_active = nil
    self.state.book_path = nil
    self:refresh_chats_index()
    self:refresh(true)
end

-- Close the book reader (if open).
function App:close_book_reader()
    require("kt/modes/book/session").close()
end

-- Force the canvas chat for one navigation (book mode's "open in list view").
function App:open_chat_in_list(chat_path)
    self.state.force_list = true
    local ok, err = pcall(function()
        self:open_chat(self.state.current_character, chat_path, self.state.current_connection)
    end)
    self.state.force_list = nil
    if not ok then
        require("logger").warn("kotavern/book: open in list failed:", tostring(err))
    end
end

-- Switch the global display mode (list | book). Book mode is the DEFAULT
-- and the recommended one (the reader's own pagination); its picker lives
-- in Appearance and both entries land here so there is a single writer for
-- chat_mode.
--
-- The switch is visible AT ONCE: Book -> List closes the reader (the
-- canvas chat underneath comes back), List -> Book opens the book for the
-- chat on screen. Off the chat page the mode simply applies to the next
-- chat opened.
function App:set_chat_mode(mode)
    if mode ~= "list" and mode ~= "book" then
        mode = "list"
    end
    if self.state.settings.chat_mode == mode then
        self:refresh(true)
        return
    end
    self.state.settings.chat_mode = mode
    Storage.save_settings(self.state.settings)
    self:apply_settings()

    local Session = require("kt/modes/book/session")
    if mode == "list" then
        if Session.is_active() then
            Session.close()
        end
    elseif self.state.current_chat_path and self.state.page == "chat" then
        self:open_book(self.state.current_chat_path)
    end
    self:refresh(true)
end

-- Debug Mode toggle: book mode on/off.
function App:toggle_book_mode()
    self:set_chat_mode(self.state.settings.chat_mode == "book" and "list" or "book")
end

-- Book mode live hooks. All of them are no-ops unless a book session is
-- active for the current chat, so the canvas code paths stay untouched.
function App:_book_mutated(opts)
    local ok, Session = pcall(require, "kt/modes/book/session")
    if ok and Session.is_active() then
        Session.on_chat_changed(self.state.current_chat_path, opts or { kind = "mutation" })
    end
end

-- Drop the generated book cache for one chat (or all of them) and close the
-- reader if it is showing that same book.
function App:_book_forget(chat_path)
    local ok, Session = pcall(require, "kt/modes/book/session")
    if ok and Session.is_active() then
        local open = Session.chat_path()
        if chat_path == nil or open == chat_path then
            Session.close()
        end
    end
    local ok_book, Book = pcall(require, "kt/modes/book/book")
    if not ok_book then return end
    if chat_path then
        pcall(Book.remove, chat_path)
    else
        pcall(Book.clear)
    end
end

function App:_book_generation(active)
    -- Every generation passes through here on start and end.
    self:_hold_standby(active)
    local ok, Session = pcall(require, "kt/modes/book/session")
    if not ok or not Session.is_active() then return end
    if active then
        Session.on_generation_start(self)
    else
        Session.on_generation_end()
    end
end

-- A device that dozes off mid-reply drops the connection and the answer.
function App:_hold_standby(active)
    if active and not self._standby_held then
        self._standby_held = true
        UIManager:preventStandby()
    elseif not active and self._standby_held then
        self._standby_held = false
        UIManager:allowStandby()
    end
end

-- Write the reply streamed so far, so suspend, power off or a crash does not
-- lose it. The placeholder is already on disk at the same index.
function App:save_partial()
    local msgs = self.state.messages
    local last = msgs and msgs[#msgs]
    local path = self.state.current_chat_path
    if not (self.state.is_generating and path and last and last.is_streaming) then return end
    local text = last.content or ""
    local base = last._streaming_reuse and last._streaming_base
    -- Regenerate: the finished reply stays until the new one is complete.
    -- Continue (the text extends the base) is safe to store.
    if text == "" or (base and (base == "" or text:sub(1, #base) ~= base)) then return end
    local chat_data = Storage.load_chat(path)
    local persisted = chat_data and chat_data.messages[#msgs]
    if not persisted or persisted.role ~= "assistant" then return end
    local swipes = persisted.swipes or {}
    local id = (persisted.swipe_id and persisted.swipe_id >= 1) and persisted.swipe_id or 1
    swipes[id] = text
    persisted.swipes, persisted.swipe_id, persisted.content = swipes, id, text
    persisted.name = last.name or persisted.name
    Storage.save_chat(path, chat_data.header, chat_data.messages)
end

-- Streaming preview for the book HUD (one call per chunk). The reasoning
-- channel rides along so the "thinking" state can show the model's own text.
function App:_book_stream_tick(text, reasoning)
    local ok, Session = pcall(require, "kt/modes/book/session")
    if not ok or not Session.is_active() then return end
    local has_text = type(text) == "string" and text ~= ""
    Session.on_stream_tick(text, has_text and "generating" or "thinking", reasoning)
end

-- === Message Flow ===

function App:send_message()
    if self.state.is_generating then return end

    local Modals = require("ktui/modals")
    local _ = require("gettext")

    Modals.input(_("Message"), "", _("Type your message..."), _("Send"), function(text)
        text = tostring(text or "")
        if Util.trim(text) == "" then
            -- ST send_if_empty: a configured placeholder makes empty submits
            -- meaningful; otherwise ignore.
            local placeholder = self.state.settings.send_if_empty
            if type(placeholder) == "string" and placeholder ~= "" then
                self:_do_send_message(placeholder)
            end
            return
        end
        self:_do_send_message(text)
    end, nil, true)
end

-- Regenerate the last assistant reply, keeping the current one as a swipe so
-- the user can navigate back to it (SillyTavern "new swipe" behavior).
function App:regenerate_last()
    if self.state.is_generating then return end
    local msgs = self.state.messages
    if #msgs == 0 or msgs[#msgs].role ~= "assistant" then return end
    self:regenerate_message(#msgs)
end

-- Generate a new alternative response for the assistant message at msg_index.
-- Only the last assistant message is supported (keeps stop/regen simple).
function App:regenerate_message(msg_index)
    if self.state.is_generating then return end
    local msgs = self.state.messages
    local msg = msgs[msg_index]
    if not msg or msg.role ~= "assistant" then return end
    if msg_index ~= #msgs then return end

    -- Ensure the swipes structure exists before generating
    if type(msg.swipes) ~= "table" then
        msg.swipes = {}
    end
    if #msg.swipes == 0 and msg.content and msg.content ~= "" then
        table.insert(msg.swipes, msg.content)
        msg.swipe_id = 1
    end

    -- Persist current swipe set so navigation works even if generation fails
    local path = self.state.current_chat_path
    if path then
        Storage.update_message(path, msg_index, msg)
    end

    -- History excludes this message
    local history = {}
    for i = 1, msg_index - 1 do
        table.insert(history, msgs[i])
    end

    local Models = require("kt/domain/models")
    local persona_desc = self:_active_persona_description()
    local character = self:_resolve_character_data()
    local api_messages = self:_build_api_messages(history)
    self:_do_generate(api_messages, { regenerate = msg, msg_index = msg_index })
end

-- Cycle between alternate responses (swipes) of a message.
function App:cycle_swipe(msg_index, direction)
    if self.state.is_generating then return end
    local msg = self.state.messages[msg_index]
    if not msg or msg.role ~= "assistant" then return end
    local n = #(msg.swipes or {})
    if n <= 1 then return end
    local new_id = (msg.swipe_id or 1) + direction
    if new_id < 1 then
        new_id = n
    elseif new_id > n then
        new_id = 1
    end
    msg.swipe_id = new_id
    msg.content = msg.swipes[new_id]
    local path = self.state.current_chat_path
    if path then
        Storage.update_message(path, msg_index, msg)
    end
    self:_book_mutated({ kind = "mutation", anchor = "#m" .. msg_index })
    self:refresh(true)
end

-- Append a new swipe to a message and make it the active response.
function App:_append_swipe(msg, new_content)
    if type(msg.swipes) ~= "table" then
        msg.swipes = {}
    end
    table.insert(msg.swipes, new_content)
    msg.swipe_id = #msg.swipes
    msg.content = new_content
    return msg
end

-- Continue the last assistant message (SillyTavern nudge mode): the message
-- stays in the prompt followed by a continue instruction; the generated text
-- is appended to it as the same swipe.
local DEFAULT_CONTINUE_NUDGE = "[Continue your last message without repeating its original content.]"

-- Safety cap for chained Auto-Continues per user action (ST has no hard cap;
-- on mobile data/costs a runaway loop is unacceptable).
local MAX_AUTO_CONTINUES = 5

function App:continue_message(msg_index, auto_continue_n)
    -- auto_continue_n: Auto-Continue chain depth (nil = user-initiated)
    if self.state.is_generating then return end
    local msgs = self.state.messages
    local msg = msgs[msg_index]
    if not msg or msg.role ~= "assistant" then return end
    if msg_index ~= #msgs then return end

    local history = {}
    for i = 1, msg_index - 1 do
        table.insert(history, msgs[i])
    end

    local preset = self:active_preset() or {}

    -- Clone the continued message into the prompt (never mutate the live one)
    -- and apply continue_postfix at the seam so the model resumes cleanly.
    local hist_msg = {}
    for k, v in pairs(msg) do hist_msg[k] = v end
    local postfix = preset.continue_postfix
    if type(postfix) == "string" and postfix ~= ""
        and not tostring(hist_msg.content):match("%s$") then
        hist_msg.content = tostring(hist_msg.content) .. postfix
    end
    table.insert(history, hist_msg)

    local Models = require("kt/domain/models")
    local api_messages = self:_build_api_messages(history)

    local ok_name, user_name = pcall(function() return self:_active_persona_name() end)
    local nudge_tpl = preset.continue_nudge_prompt
    if type(nudge_tpl) ~= "string" or nudge_tpl == "" then
        nudge_tpl = DEFAULT_CONTINUE_NUDGE
    end
    local nudge = Models.expand_macros(nudge_tpl, {
        char = self.state.current_character or "",
        user = (ok_name and user_name) or self.state.current_character or "You",
        model = preset.model_id or "",
        pick_seed = self.state.current_chat_id,
    })
    table.insert(api_messages, { role = "system", content = nudge })

    self:_do_generate(api_messages, { continue_into = msg, msg_index = msg_index,
        auto_continue_n = tonumber(auto_continue_n) or 0 })
end

-- Auto-Continue (ST User Settings): after a reply that stopped on the token
-- limit (finish_reason == "length"), chain a Continue while the message is
-- still shorter than the configured target. Pure decision - returns the opts
-- for the chained generation, or nil when the chain must stop. Callers apply
-- the side effects (toast + schedule).
function App:_auto_continue_decision(target, opts)
    local s = self.state.settings or {}
    if s.auto_continue ~= true then return nil end
    local n = tonumber(opts and opts.auto_continue_n) or 0
    if n >= MAX_AUTO_CONTINUES then return nil end
    -- Only the last assistant message can be Continued (same rule as the
    -- manual Continue action); impersonation never reaches this path.
    local msgs = self.state.messages
    if not target or msgs[#msgs] ~= target or target.role ~= "assistant" then return nil end
    if self.state.is_generating then return nil end
    -- Full-message length: real provider usage when the reply is not a
    -- continuation chunk, otherwise the chars/4 estimate over the merged text.
    local toks
    if not (opts and opts.continue_into) and type(target.completion_tokens) == "number"
        and target.completion_tokens > 0 then
        toks = target.completion_tokens
    else
        toks = math.ceil(#(target.content or "") / 4)
    end
    local target_len = tonumber(s.auto_continue_length) or 0
    -- target 0 = always continue a length-cut reply (no size gate)
    if target_len > 0 and toks >= target_len then return nil end
    local idx
    for i = #msgs, 1, -1 do
        if msgs[i] == target then idx = i break end
    end
    if not idx then return nil end
    return { msg_index = idx, auto_continue_n = n + 1 }
end

-- Apply the Auto-Continue decision: brief toast (so the e-ink user sees why
-- the screen keeps generating) and schedule the chained Continue.
function App:_maybe_auto_continue(target, opts, chat_path)
    local next_opts = self:_auto_continue_decision(target, opts)
    if not next_opts then return false end
    local self_ref = self
    UIManager:show(InfoMessage:new{
        text = _("Auto-continue") .. " (" .. next_opts.auto_continue_n .. "/" .. MAX_AUTO_CONTINUES .. ")",
        timeout = 2,
    })
    UIManager:scheduleIn(0.3, function()
        if self_ref.state.is_generating
            or self_ref.state.current_chat_path ~= (chat_path or self_ref.state.current_chat_path) then
            return
        end
        self_ref:continue_message(next_opts.msg_index, next_opts.auto_continue_n)
    end)
    return true
end

-- Appending or editing while a reply streams breaks Stop, which expects the
-- placeholder to be the last message.
function App:_notify_busy()
    UIManager:show(InfoMessage:new{
        text = _("Already generating. Stop the current response first."),
        timeout = 3,
    })
end

function App:edit_message(msg_index)
    local Modals = require("ktui/modals")
    local _ = require("gettext")
    if self.state.is_generating then
        self:_notify_busy()
        return
    end
    local msg = self.state.messages[msg_index]
    if not msg then return end
    local self_ref = self
    Modals.input(_("Edit message"), msg.content or "", _("Edit the message"), _("Save"), function(text)
        if not text then return end
        -- An Auto-Continue may have started while the keyboard was open.
        if self_ref.state.is_generating then return self_ref:_notify_busy() end
        text = Util.trim(text)
        if text == "" then return end
        msg.content = text
        if msg.swipes and msg.swipe_id and msg.swipe_id >= 1 and msg.swipe_id <= #msg.swipes then
            msg.swipes[msg.swipe_id] = text
        end
        local path = self_ref.state.current_chat_path
        if path then
            Storage.update_message(path, msg_index, msg)
        end
        self_ref:_book_mutated({ kind = "mutation", anchor = "#m" .. msg_index })
        self_ref:refresh(true)
    end)
end

-- Edit a user message, drop everything after it, and send it again.
function App:edit_and_resend(msg_index)
    if self.state.is_generating then return end
    local Modals = require("ktui/modals")
    local _ = require("gettext")
    local msg = self.state.messages[msg_index]
    if not msg or msg.role ~= "user" then return end
    local self_ref = self
    Modals.input(_("Edit & send"), msg.content or "", _("Edit your message"), _("Send"), function(text)
        if not text then return end
        text = Util.trim(text)
        if text == "" then return end
        msg.content = text

        -- Drop everything after this message
        local msgs = self_ref.state.messages
        for i = #msgs, msg_index + 1, -1 do
            table.remove(msgs)
        end
        local path = self_ref.state.current_chat_path
        if path then
            local chat_data = Storage.load_chat(path)
            if chat_data then
                Storage.save_chat(path, chat_data.header, msgs)
            end
        end

        local Models = require("kt/domain/models")
        local persona_desc = self_ref:_active_persona_description()
        local character = self_ref:_resolve_character_data()
        local api_messages = self_ref:_build_api_messages(msgs)
        self_ref:_book_mutated({ kind = "mutation", tail = true })
        self_ref:_do_generate(api_messages)
    end)
end

function App:delete_message(msg_index, from_here)
    if self.state.is_generating then return end
    local Modals = require("ktui/modals")
    local _ = require("gettext")
    local msgs = self.state.messages
    local msg = msgs[msg_index]
    if not msg then return end
    local self_ref = self
    local label = from_here and _("Delete this message and all after it?") or _("Delete this message?")
    Modals.confirm(label, _("Delete"), function()
        if from_here then
            for i = #msgs, msg_index, -1 do
                table.remove(msgs)
            end
        else
            table.remove(msgs, msg_index)
        end
        local path = self_ref.state.current_chat_path
        if path then
            local chat_data = Storage.load_chat(path)
            if chat_data then
                Storage.save_chat(path, chat_data.header, msgs)
            end
        end
        self_ref.state.scroll[self_ref:scroll_key()] = 999999
        self_ref:_book_mutated({
            kind = "mutation",
            anchor = "#m" .. math.max(1, math.min(msg_index, #msgs)),
        })
        self_ref:refresh(true)
    end)
end

-- Persist one message back to the chat file (updates its JSONL line).
function App:persist_message(msg_index)
    local path = self.state.current_chat_path
    local msg = self.state.messages[msg_index]
    if path and msg then
        Storage.update_message(path, msg_index, msg)
    end
end

-- Hide a message from the AI context without deleting it (ST /hide).
function App:hide_message(msg_index)
    if self.state.is_generating then return end
    local msg = self.state.messages[msg_index]
    if not msg or msg.hidden then return end
    msg._orig_role = msg.role
    msg.hidden = true
    self:persist_message(msg_index)
    self:_book_mutated({ kind = "mutation", anchor = "#m" .. msg_index })
    self:refresh(true)
end

function App:unhide_message(msg_index)
    if self.state.is_generating then return end
    local msg = self.state.messages[msg_index]
    if not msg or not msg.hidden then return end
    msg.hidden = nil
    if msg.role == "system" then
        -- Restore the pre-hide role; fall back to user only when the role was
        -- already lost (legacy files).
        msg.role = (msg._orig_role and msg._orig_role ~= "system") and msg._orig_role or "user"
    end
    msg._orig_role = nil
    self:persist_message(msg_index)
    self:_book_mutated({ kind = "mutation", anchor = "#m" .. msg_index })
    self:refresh(true)
end

-- Narrator / system note: visible in the chat, excluded from the AI context.
function App:add_system_note()
    local Modals = require("ktui/modals")
    local _ = require("gettext")
    local self_ref = self
    if not self.state.current_chat_path then return end
    if self.state.is_generating then
        self:_notify_busy()
        return
    end
    Modals.input(_("System Note"), "", _("Visible in the chat, hidden from the AI"), _("Add"), function(text)
        if self_ref.state.is_generating then return self_ref:_notify_busy() end
        if text and text ~= "" then
            table.insert(self_ref.state.messages, {
                role = "system", content = text, name = "System", send_date = os.time(),
            })
            local chat_data = Storage.load_chat(self_ref.state.current_chat_path)
            if chat_data then
                Storage.save_chat(self_ref.state.current_chat_path, chat_data.header, self_ref.state.messages)
            end
            self_ref.state.scroll[self_ref:scroll_key()] = 999999
            self_ref:_book_mutated({ kind = "mutation", tail = true })
            self_ref:refresh(true)
        end
    end, nil, true)
end

-- Branch: snapshot messages [1..msg_index] into a new chat (ST checkpoint).
function App:branch_from(msg_index)
    if self.state.is_generating then return end
    local _ = require("gettext")
    local path = self.state.current_chat_path
    if not path then return end
    local chat_data = Storage.load_chat(path)
    if not chat_data or not chat_data.header then return end
    local char_name = self.state.current_character or "character"
    local base = (chat_data.header.chat_metadata and chat_data.header.chat_metadata.chat_name) or "Chat"
    local n = 1
    for _, c in ipairs(Storage.list_chats(char_name) or {}) do
        local bn = (c.name or ""):match("Branch #(%d+)$")
        if bn then n = math.max(n, tonumber(bn) + 1) end
    end
    local new_name = base .. " - Branch #" .. n
    local chat_id = "chat_" .. tostring(os.time()) .. "_" .. tostring(math.random(1000, 9999))
    local new_path = Storage.chat_path(char_name, chat_id)
    local header = chat_data.header
    if header.chat_metadata then
        header.chat_metadata.chat_name = new_name
        header.chat_metadata.chat_id = chat_id
    end
    local msgs = {}
    for i = 1, math.min(msg_index, #self.state.messages) do
        table.insert(msgs, self.state.messages[i])
    end
    Storage.save_chat(new_path, header, msgs)
    self:refresh_chats_index()
    UIManager:show(InfoMessage:new{ text = _("Branch created: ") .. new_name, timeout = 3 })
end

-- === Author's Note (chat_metadata note_*, SillyTavern-compatible) ===
function App:set_authors_note_field(key, value)
    local path = self.state.current_chat_path
    if not path then return end
    local chat_data = Storage.load_chat(path)
    if chat_data and chat_data.header and chat_data.header.chat_metadata then
        chat_data.header.chat_metadata[key] = value
        Storage.save_chat(path, chat_data.header, chat_data.messages)
        self:refresh(true)
    end
end

-- === Extensions ===========================================================
-- The host lives in kt/platform/extensions.lua: discovery, manifests, hooks and
-- installs. Memory is the first bundled extension and the reference consumer
-- of the API; the app only provides these generic services.

function App:load_extensions()
    local Extensions = require("kt/platform/extensions")
    local ok, err = pcall(Extensions.load_all, self)
    if not ok then
        require("logger").warn("kotavern/extensions: load failed:", tostring(err))
        self.state.extensions_error = tostring(err)
        self.state.extensions = {}
        return
    end
    self.state.extensions_error = nil
    self.state.extensions = Extensions.list(self.state.settings)
end

function App:set_extension_enabled(id, on)
    local Extensions = require("kt/platform/extensions")
    local entry = Extensions.find(id, self.state.settings)
    if not entry then return end
    if not entry.bundled
        and not Extensions.experimental_allowed(self.state.settings) then
        UIManager:show(InfoMessage:new{
            text = _("Third-party extensions need Debug Mode."), timeout = 3 })
        return
    end
    Extensions.set_enabled(self.state.settings, id, on)
    self:load_extensions()
    self:refresh(true)
end

-- Experimental only (Debug Mode + the switch in Settings → Extensions):
-- install a third-party extension from a .zip, downloaded or picked on disk.
function App:install_extension_url()
    local Extensions = require("kt/platform/extensions")
    if not Extensions.experimental_allowed(self.state.settings) then
        UIManager:show(InfoMessage:new{
            text = _("Third-party extensions need Debug Mode."), timeout = 3 })
        return
    end
    local Modals = require("ktui/modals")
    local self_ref = self
    Modals.input(_("Install extension"), "", _("https://…/extension.zip"),
        _("Install"), function(url)
            url = tostring(url or ""):match("^%s*(.-)%s*$") or ""
            if url == "" then return end
            UIManager:show(InfoMessage:new{ text = _("Downloading…"), timeout = 1 })
            Extensions.install_url(url, self_ref.state.settings,
                function(id, err)
                    if not id then
                        UIManager:show(InfoMessage:new{
                            text = _("Install failed: ") .. tostring(err),
                            timeout = 4 })
                        return
                    end
                    Extensions.set_enabled(self_ref.state.settings, id, true)
                    self_ref:load_extensions()
                    self_ref:refresh(true)
                    -- ST's install hook: the fresh copy is loaded by now, so
                    -- it can seed its own state.
                    Extensions.call(id, "installed", {
                        id = id, dir = Extensions.root() .. "/" .. id })
                    UIManager:show(InfoMessage:new{
                        text = _("Extension installed: ") .. id, timeout = 3 })
                end)
        end)
end

function App:install_extension_file()
    local Extensions = require("kt/platform/extensions")
    if not Extensions.experimental_allowed(self.state.settings) then
        UIManager:show(InfoMessage:new{
            text = _("Third-party extensions need Debug Mode."), timeout = 3 })
        return
    end
    local self_ref = self
    self:choose_file_path(function(picked)
        if not tostring(picked):lower():match("%.zip$") then
            UIManager:show(InfoMessage:new{
                text = _("Please select a .zip extension file."), timeout = 2 })
            return
        end
        local id, err = Extensions.install_zip(picked, self_ref.state.settings)
        if not id then
            UIManager:show(InfoMessage:new{
                text = _("Install failed: ") .. tostring(err), timeout = 4 })
            return
        end
        Extensions.set_enabled(self_ref.state.settings, id, true)
        self_ref:load_extensions()
        self_ref:refresh(true)
        Extensions.call(id, "installed", {
            id = id, dir = Extensions.root() .. "/" .. id })
        UIManager:show(InfoMessage:new{
            text = _("Extension installed: ") .. id, timeout = 3 })
    end)
end

function App:remove_extension(id)
    local Extensions = require("kt/platform/extensions")
    local ok, err = Extensions.remove(id, self.state.settings)
    self:load_extensions()
    self:refresh(true)
    UIManager:show(InfoMessage:new{
        text = ok and (_("Extension removed: ") .. tostring(id))
            or (_("Could not remove the extension: ") .. tostring(err)),
        timeout = 3 })
end

-- Generic background completion for extensions: the chat's own connection and
-- preset, the same curl path a reply takes, never blocking the UI.
-- cb(content, err) runs on the UI thread. Returns started, error.
function App:extension_request(messages, opts, cb)
    opts = opts or {}
    if not self.state.current_connection then
        return false, _("No API connection configured.")
    end
    local Client = require("kt/providers/client")
    local conn = self.state.current_connection
    local key = conn.api_key
    if (key == nil or key == "") and Client.requires_api_key(conn.base_url) then
        return false,
            _("No API key configured for this connection.\nOpen the connection editor and paste your key.")
    end
    local preset = {}
    for preset_key, value in pairs(self:active_preset() or {}) do
        preset[preset_key] = value
    end
    if opts.max_tokens then preset.max_tokens = opts.max_tokens end
    local backend = (self.state.settings and self.state.settings.api_backend)
        or "curl_bg"
    local client = Client:new()
    local function send(retry)
        client:chat_completion(messages, conn, preset, function(content, err, _choices, _reasoning, _usage, finish)
            -- Reasoning models spend a small budget thinking and answer with no
            -- text at all: try once more with room for both.
            local starved = (content == "" and finish == "length")
                or (not content and type(err) == "string"
                    and (err:find("finish_reason: length", 1, true) or err:find("reasoning only", 1, true)))
            if starved and retry and opts.max_tokens then
                preset.max_tokens = opts.max_tokens + 4096
                return send(false)
            end
            if cb then cb(content, err) end
        end, backend)
    end
    send(true)
    return true
end

-- Extensions that react to a reply landing (Memory's auto-summary, ...).
function App:notify_extensions(hook, payload)
    local Extensions = require("kt/platform/extensions")
    if #Extensions.loaded() == 0 then return end
    Extensions.emit(hook, payload)
end


function App:show_authors_note()
    local Sheets = require("ktui/sheets")
    local Modals = require("ktui/modals")
    local _ = require("gettext")
    local self_ref = self
    local path = self.state.current_chat_path
    if not path then return end
    local chat_data = Storage.load_chat(path)
    local meta = (chat_data and chat_data.header and chat_data.header.chat_metadata) or {}

    local note = meta.note_prompt
    local depth = tonumber(meta.note_depth) or 4
    local interval = tonumber(meta.note_interval) or 1
    local position = tonumber(meta.note_position) or 1
    local role_num = tonumber(meta.note_role) or 0
    local position_options = {
        { label = _("In-chat @ depth"), value = 1 },
        { label = _("In prompt"), value = 0 },
        { label = _("Before scenario"), value = 2 },
    }
    local position_label = _("In-chat @ depth")
    for _, o in ipairs(position_options) do
        if o.value == position then position_label = o.label end
    end

    Sheets.show(self, {
        title = _("Author's Note"),
        actions = {
            { label = _("Edit Note"), icon = "edit",
                sublabel = note and #note .. " chars" or _("(empty)"),
                on_tap = function()
                    Modals.input(_("Author's Note"), note or "", _("Injected into the AI context"), _("Save"), function(text)
                        self_ref:set_authors_note_field("note_prompt", (text and text ~= "") and text or nil)
                    end, nil, true)
                end },
            { label = _("Depth"), icon = "sliders", sublabel = tostring(depth), on_tap = function()
                local actions = {}
                for d = 0, 8 do
                    table.insert(actions, { label = tostring(d), checked = depth == d,
                        on_tap = function() self_ref:set_authors_note_field("note_depth", d) end })
                end
                Sheets.show(self_ref, { title = _("Insert at depth"), actions = actions })
            end },
            { label = _("Interval"), icon = "refresh", sublabel = tostring(interval), on_tap = function()
                local actions = {}
                for d = 1, 10 do
                    table.insert(actions, { label = tostring(d), checked = interval == d,
                        on_tap = function() self_ref:set_authors_note_field("note_interval", d) end })
                end
                Sheets.show(self_ref, { title = _("Every N user messages"), actions = actions })
            end },
            { label = _("Position"), icon = "list", sublabel = position_label, on_tap = function()
                local actions = {}
                for _, o in ipairs(position_options) do
                    table.insert(actions, { label = o.label, checked = position == o.value,
                        on_tap = function() self_ref:set_authors_note_field("note_position", o.value) end })
                end
                Sheets.show(self_ref, { title = _("Note position"), actions = actions })
            end },
            { label = _("Role"), icon = "user", sublabel = role_num == 1 and "user" or (role_num == 2 and "assistant" or "system"), on_tap = function()
                local actions = {
                    { label = "system", checked = role_num == 0, on_tap = function() self_ref:set_authors_note_field("note_role", 0) end },
                    { label = "user", checked = role_num == 1, on_tap = function() self_ref:set_authors_note_field("note_role", 1) end },
                    { label = "assistant", checked = role_num == 2, on_tap = function() self_ref:set_authors_note_field("note_role", 2) end },
                }
                Sheets.show(self_ref, { title = _("Note role"), actions = actions })
            end },
            { label = _("Clear Note"), icon = "trash", danger = true, on_tap = function()
                self_ref:set_authors_note_field("note_prompt", nil)
            end },
        },
    })
end

-- Message actions triggered by tapping a message bubble
function App:show_message_actions(msg_index)
    local Sheets = require("ktui/sheets")
    local _ = require("gettext")
    local msg = self.state.messages[msg_index]
    if not msg then return end
    local is_last = (msg_index == #self.state.messages)

    local actions = {}

    -- Swipe navigation (assistant messages with alternatives)
    if msg.role == "assistant" and msg.swipes and #msg.swipes > 1 then
        table.insert(actions, {
            label = _("Previous swipe") .. " (" .. tostring(msg.swipe_id) .. "/" .. tostring(#msg.swipes) .. ")",
            icon = "chev-left",
            on_tap = function() self:cycle_swipe(msg_index, -1) end,
        })
        table.insert(actions, {
            label = _("Next swipe") .. " (" .. tostring(msg.swipe_id) .. "/" .. tostring(#msg.swipes) .. ")",
            icon = "chev-right",
            on_tap = function() self:cycle_swipe(msg_index, 1) end,
        })
    end

    if msg.role == "assistant" and is_last then
        table.insert(actions, {
            label = _("Regenerate"), icon = "refresh", on_tap = function()
                self:regenerate_last()
            end,
        })
        table.insert(actions, {
            label = _("New swipe"), icon = "random", on_tap = function()
                self:regenerate_last()
            end,
        })
        table.insert(actions, {
            label = _("Continue"), icon = "forward", on_tap = function()
                self:continue_message(msg_index)
            end,
        })
    end

    table.insert(actions, {
        label = _("View Full"), icon = "eye", on_tap = function()
            UIManager:show(InfoMessage:new{
                text = msg.content or "",
            })
        end,
    })
    table.insert(actions, {
        label = _("Message info"), icon = "info-circle", on_tap = function()
            local chars = #(msg.content or "")
            local info = string.format("%s · %s\n%d chars · ~%d tokens",
                msg.name or (msg.role == "user" and "You" or "assistant"),
                msg.role or "?", chars, math.ceil(chars / 4))
            UIManager:show(InfoMessage:new{ text = info, timeout = 6 })
        end,
    })
    -- Move up/down (skip while streaming)
    if msg_index > 1 and not self.state.is_generating then
        table.insert(actions, {
            label = _("Move Up"), icon = "chev-up", on_tap = function()
                self:move_message(msg_index, -1)
            end,
        })
    end
    if msg_index < #self.state.messages and not self.state.is_generating then
        table.insert(actions, {
            label = _("Move Down"), icon = "chev-down", on_tap = function()
                self:move_message(msg_index, 1)
            end,
        })
    end
    table.insert(actions, {
        label = _("Copy"), icon = "copy", on_tap = function()
            local Device = require("device")
            if Device.input and Device.input.setClipboardText then
                Device.input.setClipboardText(msg.content or "")
                UIManager:show(InfoMessage:new{ text = _("Copied!"), timeout = 2 })
            end
        end,
    })
    table.insert(actions, {
        label = _("Edit"), icon = "edit", on_tap = function()
            self:edit_message(msg_index)
        end,
    })
    -- Hide / Unhide (ST /hide: out of the AI context, still visible)
    if msg.role == "system" or msg.hidden == true then
        table.insert(actions, {
            label = _("Unhide"), icon = "eye", on_tap = function()
                self:unhide_message(msg_index)
            end,
        })
    else
        table.insert(actions, {
            label = _("Hide"), icon = "ban", on_tap = function()
                self:hide_message(msg_index)
            end,
        })
    end
    -- Branch: snapshot up to this message into a new chat (ST checkpoint)
    table.insert(actions, {
        label = _("Branch from here"), icon = "random", on_tap = function()
            self:branch_from(msg_index)
        end,
    })
    if msg.role == "user" and is_last then
        table.insert(actions, {
            label = _("Edit & send"), icon = "forward", on_tap = function()
                self:edit_and_resend(msg_index)
            end,
        })
    end
    table.insert(actions, {
        label = _("Delete"), icon = "trash", danger = true, on_tap = function()
            self:delete_message(msg_index, false)
        end,
    })
    table.insert(actions, {
        label = _("Delete from here"), icon = "trash", danger = true, on_tap = function()
            self:delete_message(msg_index, true)
        end,
    })

    Sheets.show(self, { title = _("Message Actions"), actions = actions })
end

function App:move_message(msg_index, dir)
    if self.state.is_generating then return end
    local msgs = self.state.messages
    local j = msg_index + dir
    if j < 1 or j > #msgs then return end
    msgs[msg_index], msgs[j] = msgs[j], msgs[msg_index]
    local path = self.state.current_chat_path
    if path then
        local chat_data = Storage.load_chat(path)
        if chat_data then
            Storage.save_chat(path, chat_data.header, msgs)
        end
    end
    self:_book_mutated({ kind = "mutation", anchor = "#m" .. j })
    self:refresh(true)
end

-- Plain-text export (ST format: "name: mes\n\n", hidden/system skipped)
function App:export_chat_txt(path)
    local _ = require("gettext")
    path = path or self.state.current_chat_path
    if not path then return end
    local chat_data = Storage.load_chat(path)
    if not chat_data then return end
    local chat_name = (chat_data.header.chat_metadata and chat_data.header.chat_metadata.chat_name) or "chat"
    local parts = {}
    for _, msg in ipairs(chat_data.messages) do
        if msg.role ~= "system" and msg.hidden ~= true then
            local name = msg.name or (msg.role == "user" and "You" or (msg.role == "assistant" and (self.state.current_character or "Assistant") or msg.role))
            table.insert(parts, name .. ": " .. (msg.content or ""))
        end
    end
    local body = table.concat(parts, "\n\n") .. "\n"
    self:choose_export_dir(function(dir)
        local out_path = dir .. "/" .. Util.safe_filename(chat_name) .. ".txt"
        local out = io.open(out_path, "w")
        if not out then
            UIManager:show(InfoMessage:new{ text = _("Export failed: could not write file") })
            return
        end
        out:write(body)
        out:close()
        UIManager:show(InfoMessage:new{ text = _("Chat exported to ") .. out_path, timeout = 3 })
    end)
end

-- === Chat list actions (used by the Chats page and chat options) ===
function App:rename_chat(path, on_done)
    local Modals = require("ktui/modals")
    local _ = require("gettext")
    local self_ref = self
    Modals.input(_("New name"), "", _("Enter chat name"), _("Save"), function(name)
        if name and name ~= "" then
            local chat_data = Storage.load_chat(path)
            if chat_data and chat_data.header and chat_data.header.chat_metadata then
                chat_data.header.chat_metadata.chat_name = name
                Storage.save_chat(path, chat_data.header, chat_data.messages)
                self_ref:refresh_chats_index()
                self_ref:refresh(true)
                if on_done then on_done() end
            end
        end
    end)
end

function App:delete_chat(path, on_done)
    local Sheets = require("ktui/sheets")
    local _ = require("gettext")
    local self_ref = self
    Sheets.confirm(self_ref, {
        title = _("Delete chat"),
        text = _("Delete this chat permanently?"),
        ok_label = _("Delete"), danger = true,
        on_ok = function()
            -- Invalidate in-flight generation first: a pending callback with
            -- the captured path would resurrect the deleted file via
            -- append_message's fallback header.
            if path and self_ref.state.current_chat_path == path then
                self_ref:_cancel_generation()
            end
            self_ref:_book_forget(path)
            os.remove(path or "")
            self_ref:refresh_chats_index()
            self_ref:refresh(true)
            if on_done then on_done() end
        end,
    })
end

function App:show_chat_list_actions(chat)
    local Sheets = require("ktui/sheets")
    local _ = require("gettext")
    local self_ref = self
    Sheets.show(self_ref, {
        title = chat.name or "Chat",
        actions = {
            { label = _("Rename Chat"), icon = "edit", on_tap = function()
                    self_ref:rename_chat(chat.path)
                end,
            },
            { label = _("Export Chat"), icon = "upload", on_tap = function()
                    self_ref:export_chat(chat.path)
                end,
            },
            { label = _("Export TXT"), icon = "file", on_tap = function()
                    self_ref:export_chat_txt(chat.path)
                end,
            },
            { label = _("Delete Chat"), icon = "trash", danger = true, on_tap = function()
                    self_ref:delete_chat(chat.path)
                end,
            },
        },
    })
end

-- === Past Chats (ST "Manage chat files") ================================
-- Per-character chat list: open/rename/delete/export. Lives on its own page
-- (state.past_chats) so the header back button returns to the chat.
function App:show_past_chats()
    local char_name = self.state.current_character
    if not char_name then return end
    self:refresh_chats_index()
    local chats = {}
    local current_path = self.state.current_chat_path
    for _, chat in ipairs(Storage.list_chats(char_name) or {}) do
        if chat.path ~= current_path then
            chat.preview = Storage.chat_preview(chat.path)
            table.insert(chats, chat)
        end
    end
    self:navigate("chat_history", { past_chats = chats })
end

function App:open_past_chat(chat)
    if not chat or not chat.path then return end
    self:_cancel_generation()
    -- Persona and preset come from the chat itself; only the connection falls
    -- back to the current one, so an old chat without it can still be answered.
    local previous_connection = self.state.current_connection
    if not self:_load_chat_state(self.state.current_character, chat.path, nil) then
        UIManager:show(InfoMessage:new{ text = _("Could not load this chat."), timeout = 3 })
        return
    end
    self.state.current_connection = self.state.current_connection or previous_connection
    self:notify_extensions("chat_changed", { path = chat.path })
    self:refresh_chats_index()
    if self.state.settings.chat_mode == "book" and not self.state.force_list then
        self:open_book(chat.path)
        return
    end
    self:navigate("chat")
end

function App:delete_past_chat(chat)
    if not chat or not chat.path then return end
    local Sheets = require("ktui/sheets")
    Sheets.confirm(self, {
        title = _("Delete chat"),
        text = _("Delete ") .. (chat.name or _("this chat")) .. "?",
        ok_label = _("Delete"), danger = true,
        on_ok = function()
            local open = chat.path == self.state.current_chat_path
            -- A reply landing after the removal would recreate the file.
            if open then self:_cancel_generation() end
            self:_book_forget(chat.path)
            os.remove(chat.path)
            if open then
                self.state.current_chat_path = nil
                self.state.messages = {}
                self:show_dashboard()
                return
            end
            self:show_past_chats() -- re-list
        end,
    })
end

-- Pick the chat's API connection (also what Memory's summary runs on). The
-- list is per chat: the choice is written into the chat header.
function App:choose_connection()
    local _ = require("gettext")
    local Sheets = require("ktui/sheets")
    local connections = Storage.list_connections()
    if #connections == 0 then
        UIManager:show(InfoMessage:new{
            text = _("No API connections available."),
            timeout = 2,
        })
        return
    end
    local items = {}
    for _, c in ipairs(connections) do
        table.insert(items, {
            label = c.name .. " (" .. (c.model_id or "?") .. ")",
            checked = self.state.current_connection and self.state.current_connection.id == c.id,
            on_tap = function()
                self.state.current_connection = c
                local path = self.state.current_chat_path
                if path then
                    local chat_data = Storage.load_chat(path)
                    if chat_data and chat_data.header and chat_data.header.chat_metadata then
                        chat_data.header.chat_metadata.connection_id = c.id
                        Storage.save_chat(path, chat_data.header, chat_data.messages)
                    end
                end
            end,
        })
    end
    Sheets.show(self, { title = _("Select API"), actions = items })
end

function App:show_chat_options()
    local Sheets = require("ktui/sheets")
    local _ = require("gettext")

    local actions = {
        -- Rows group into named sections: 19 lines in one flat list read as a
        -- wall, and the eye had no anchor. Extension rows land right under
        -- this first header (App:_place_extension_actions inserts at 2).
        { header = true, label = _("Chat") },
        { label = _("Start new chat"), icon = "plus", on_tap = function()
                self:start_new_chat(self.state.current_character_file, self.state.current_character)
            end,
        },
        { label = _("Past Chats"), icon = "clock", on_tap = function()
                self:show_past_chats()
            end,
        },
        { label = _("Rename Chat"), icon = "edit", on_tap = function()
                self:rename_chat(self.state.current_chat_path)
            end,
        },
        { label = _("Change API Connection"), icon = "plug", on_tap = function()
                self:choose_connection()
            end,
        },
        { label = _("Persona"), icon = "user", on_tap = function()
                self:choose_chat_persona()
            end,
        },
        { label = _("Preset"), icon = "sliders", on_tap = function()
                self:choose_chat_preset()
            end,
        },
        -- The per-chat theme override lives HERE (in the conversation):
        -- opens the SAME Themes list with the in-chat context (Follow the
        -- default + tap-to-apply), not a separate sheet.
        { label = _("Theme for this chat"), icon = "magic", on_tap = function()
                self:navigate("settings_bubble_themes")
            end,
        },
        { label = _("Author's Note"), icon = "tag", on_tap = function()
                self:show_authors_note()
            end,
        },
        { label = _("Lorebooks"), icon = "book", on_tap = function()
                self:show_lorebooks()
            end,
        },
        { label = _("Add System Note"), icon = "info-circle", on_tap = function()
                self:add_system_note()
            end,
        },
        { label = _("Impersonate"), icon = "comments", on_tap = function()
                self:impersonate()
            end,
        },
        { label = _("Quick Reply"), icon = "bolt", on_tap = function()
                self:show_quick_replies()
            end,
        },
        { header = true, label = _("Profile") },
        { label = _("Save as Profile"), icon = "save", on_tap = function()
                self:save_profile_from_current()
            end,
        },
        { label = _("Switch Profile"), icon = "swap", on_tap = function()
                self:switch_profile()
            end,
        },
        { label = _("Delete Profile"), icon = "trash", on_tap = function()
                self:delete_profile()
            end,
        },
        { header = true, label = _("Export") },
        { label = _("Export Chat"), icon = "upload", on_tap = function()
                self:export_chat()
            end,
        },
        { label = _("Export TXT"), icon = "file", on_tap = function()
                self:export_chat_txt()
            end,
        },
    }
    -- Extension actions (Memory, ...) land where the extension asks for:
    -- `section` picks the area and `order` sorts inside it.
    local Extensions = require("kt/platform/extensions")
    local ext_actions = {}
    self:_add_extension_actions(ext_actions, Extensions.emit("chat_actions"))
    self:_place_extension_actions(actions, ext_actions)
    actions[#actions + 1] = {
        label = _("Delete Chat"), icon = "trash", danger = true, on_tap = function()
            self:delete_chat(self.state.current_chat_path, function()
                self:go_back()
            end)
        end,
    }
    Sheets.show(self, { title = _("Chat Options"), actions = actions })
end

-- Rows an extension adds to Chat Options. A hook returns ONE action or a LIST
-- of them, so the flat action list is the only shape a caller must handle.
function App:_add_extension_actions(actions, results)
    for _ei, result in ipairs(results or {}) do
        if type(result) == "table" then
            local list = result.label and { result } or result
            for _ai, action in ipairs(list) do
                if type(action) == "table" and action.label then
                    actions[#actions + 1] = action
                end
            end
        end
    end
    return actions
end

-- Put the extension rows in the host list. `section = "top"` means right
-- below the first row, because the sheet is long and a row at the end needs a
-- scroll to be found at all; anything else (the default) goes last, above
-- "Delete Chat", which the caller appends after this.
function App:_place_extension_actions(actions, ext_actions)
    local top_rows, bottom_rows = {}, {}
    for index = 1, #(ext_actions or {}) do
        local action = ext_actions[index]
        if action.section == "top" then
            top_rows[#top_rows + 1] = action
        else
            bottom_rows[#bottom_rows + 1] = action
        end
    end
    self:_sort_extension_actions(top_rows)
    self:_sort_extension_actions(bottom_rows)
    for index = #top_rows, 1, -1 do
        table.insert(actions, 2, top_rows[index])
    end
    for index = 1, #bottom_rows do
        actions[#actions + 1] = bottom_rows[index]
    end
    return actions
end

-- Order one area: `order` first (lower wins, default 1000), and the hook order
-- breaks ties so the sort stays stable.
function App:_sort_extension_actions(rows)
    local keyed = {}
    for index = 1, #rows do
        keyed[index] = {
            action = rows[index],
            order = tonumber(rows[index].order) or 1000,
            index = index,
        }
    end
    table.sort(keyed, function(left, right)
        if left.order ~= right.order then return left.order < right.order end
        return left.index < right.index
    end)
    for index = 1, #keyed do rows[index] = keyed[index].action end
    return rows
end

-- Impersonation (ST): generate one reply as the user, then open it in the
-- input dialog so they can edit before actually sending.
local DEFAULT_IMPERSONATION_PROMPT = "[Write your next reply from the point of view of {{user}}, using the chat history so far as a guideline for the writing style of {{user}}. Write 1 reply only in internet RP style. Don't write as {{char}} or system.]"

function App:impersonate()
    if self.state.is_generating then return end
    local _ = require("gettext")
    local Modals = require("ktui/modals")
    if not self.state.current_connection then
        UIManager:show(InfoMessage:new{
            text = _("No API connection configured."),
            timeout = 3,
        })
        return
    end

    local preset = self:active_preset() or {}
    local tpl = preset.impersonation_prompt
    if type(tpl) ~= "string" or tpl == "" then
        tpl = DEFAULT_IMPERSONATION_PROMPT
    end

    local ok_name, user_name = pcall(function() return self:_active_persona_name() end)
    user_name = (ok_name and user_name) or self.state.current_character or "You"
    local Models = require("kt/domain/models")
    local prompt = Models.expand_macros(tpl, {
        char = self.state.current_character or "",
        user = user_name,
        model = preset.model_id or "",
        pick_seed = self.state.current_chat_id,
    })

    -- History WITHOUT the impersonation instruction (it goes last, as system)
    local api_messages = self:_build_api_messages(self.state.messages)
    table.insert(api_messages, { role = "system", content = prompt })

    self.state.is_generating = true
    self.state.thinking = true
    self.state.thinking_frame = 0
    self._stream_partial_count = 0
    self._last_stream_paint = nil
    self:_start_thinking_pulse()
    self:_book_generation(true)
    self:refresh(true)

    local Client = require("kt/providers/client")
    local client = Client:new()
    local conn = self.state.current_connection
    local self_ref = self
    local token = (self._gen_token or 0) + 1
    self._gen_token = token

    UIManager:scheduleIn(0.1, function()
        if self_ref._gen_token ~= token then return end
        local backend = (self_ref.state.settings and self_ref.state.settings.api_backend) or "curl_bg"
        client:chat_completion(api_messages, conn, preset, function(content, err)
            if self_ref._gen_token ~= token then return end
            self_ref:_stop_thinking_pulse()
            self_ref.state.is_generating = false
            self_ref:_book_generation(false)
            if content then
                content = self_ref:_postprocess_ai(content)
                    Modals.input(_("Write as ") .. user_name, content,
                        _("Edit your message, then Send"), _("Send"), function(text)
                        text = Util.trim(tostring(text or ""))
                        if text ~= "" then
                            self_ref:_do_send_message(text)
                        end
                    -- (6th arg was `true`: a truthy clear_callback paints a
                    -- Clear button that would call true() on tap. Impersonate
                    -- needs no Clear: nil keeps the two-button layout.)
                    end, nil, true)
            else
                UIManager:show(InfoMessage:new{
                    text = _("API Error: ") .. (err or _("Unknown error")),
                    timeout = 5,
                })
            end
            self_ref:refresh(true)
        end, backend)
    end)
end

-- === Prompt Manager (preset prompts/prompt_order) ===
-- Items of the active order list (character_id 100001, fallback 100000),
-- wrapped with their index and prompt object for the UI.
function App:prompt_order_items()
    local preset = self.state.editing_preset
    if type(preset) ~= "table" or type(preset.prompts) ~= "table" then return nil end
    local order_list
    if type(preset.prompt_order) == "table" then
        for _, po in ipairs(preset.prompt_order) do
            if tonumber(po.character_id) == 100001 and type(po.order) == "table" then
                order_list = po.order
                break
            end
        end
        if not order_list then
            for _, po in ipairs(preset.prompt_order) do
                if tonumber(po.character_id) == 100000 and type(po.order) == "table" then
                    order_list = po.order
                    break
                end
            end
        end
    end
    if not order_list then return nil end

    local by_id = {}
    for _, p in ipairs(preset.prompts) do
        if type(p.identifier) == "string" then by_id[p.identifier] = p end
    end
    local items = {}
    for i, item in ipairs(order_list) do
        table.insert(items, {
            index = i,
            identifier = item.identifier,
            enabled = item.enabled ~= false,
            name = (by_id[item.identifier] and by_id[item.identifier].name) or item.identifier,
            prompt = by_id[item.identifier],
        })
    end
    return items
end

function App:toggle_prompt_item(index)
    local preset = self.state.editing_preset
    if not preset then return end
    local order_list = self:_prompt_order_list()
    if order_list and order_list[index] then
        order_list[index].enabled = not (order_list[index].enabled ~= false)
        self:refresh(true)
    end
end

function App:_prompt_order_list()
    local preset = self.state.editing_preset
    if type(preset) ~= "table" or type(preset.prompt_order) ~= "table" then return nil end
    for _, po in ipairs(preset.prompt_order) do
        if tonumber(po.character_id) == 100001 and type(po.order) == "table" then
            return po.order
        end
    end
    for _, po in ipairs(preset.prompt_order) do
        if tonumber(po.character_id) == 100000 and type(po.order) == "table" then
            return po.order
        end
    end
    return nil
end

function App:move_prompt_item(index, dir)
    local list = self:_prompt_order_list()
    if not list then return end
    local j = index + dir
    if j < 1 or j > #list then return end
    list[index], list[j] = list[j], list[index]
    self:refresh(true)
end

function App:edit_prompt_item(index)
    local Modals = require("ktui/modals")
    local _ = require("gettext")
    local self_ref = self
    local preset = self.state.editing_preset
    if not preset then return end
    local list = self:_prompt_order_list()
    local item = list and list[index]
    local prompt = item and self:_find_prompt(item.identifier)
    if not prompt or prompt.marker then return end
    -- Content first in a BOUNDED multiline box (like the card description
    -- editor): MultiInputDialog grows each field to its full content height
    -- (its `multiline` flag is ignored by the widget), so long prompts
    -- explode past the screen with the buttons off-screen. Role second.
    Modals.input(_("Edit Prompt"), prompt.content or "", _("Content"), _("Next"), function(content)
        local Sheets = require("ktui/sheets")
        local actions = {}
        for _, r in ipairs({ "system", "user", "assistant" }) do
            local role = r
            table.insert(actions, {
                label = role, checked = (prompt.role or "system") == role,
                on_tap = function()
                    prompt.content = content or ""
                    prompt.role = role
                    self_ref:refresh(true)
                end,
            })
        end
        Sheets.show(self_ref, { title = _("Role"), actions = actions })
    end, nil, true)
end

function App:_find_prompt(identifier)
    local preset = self.state.editing_preset
    if not preset or type(preset.prompts) ~= "table" then return nil end
    for _, p in ipairs(preset.prompts) do
        if p.identifier == identifier then return p end
    end
    return nil
end

function App:open_prompt_manager()
    self:navigate("prompt_manager")
end

-- Add a utility prompt (ST Prompt Manager "+"): name it, then it lands
-- (disabled) at the top of the saved order. Markers/chatHistory never come
-- through here - those are structural ST entries, not user prompts.
function App:add_prompt_item()
    local Modals = require("ktui/modals")
    local _ = require("gettext")
    local self_ref = self
    local preset = self.state.editing_preset
    if not preset then return end
    self:ensure_preset_prompts(preset)
    Modals.input(_("New Prompt"), "", _("Prompt name"), _("Save"), function(text)
        text = Util.trim(tostring(text or ""))
        if text == "" then return end
        local list = self_ref:_prompt_order_list()
        if not list then return end
        local identifier = Util.uuid()
        table.insert(preset.prompts, {
            identifier = identifier,
            name = text,
            role = "system",
            content = "",
            injection_position = 0,
            injection_depth = 4,
            marker = false,
        })
        table.insert(list, 1, { identifier = identifier, enabled = false })
        self_ref:refresh(true)
    end)
end

-- === Quick Replies (global set) ===
function App:show_quick_replies()
    local Sheets = require("ktui/sheets")
    local _ = require("gettext")
    local self_ref = self
    local qrs = self.state.settings.quick_replies or {}
    if #qrs == 0 then
        UIManager:show(InfoMessage:new{ text = _("No quick replies. Manage them in Settings → Data."), timeout = 3 })
        return
    end
    local Widgets = require("ktui/widgets")
    local actions = {}
    for i, qr in ipairs(qrs) do
        table.insert(actions, {
            label = qr.label or "?",
            sublabel = type(qr.text) == "string"
                and Widgets.truncate(qr.text:gsub("[\r\n]+", " "), 48) or nil,
            icon = "bolt",
            on_tap = function()
                if self_ref.state.current_chat_path and not self_ref.state.is_generating then
                    self_ref:_do_send_message(qr.text or "")
                end
            end,
        })
    end
    Sheets.show(self, { title = _("Quick Reply"), actions = actions })
end

function App:manage_quick_replies()
    local Sheets = require("ktui/sheets")
    local Modals = require("ktui/modals")
    local _ = require("gettext")
    local self_ref = self

    local function save(qrs)
        self_ref.state.settings.quick_replies = qrs
        Storage.save_settings(self_ref.state.settings)
    end

    local function add_or_edit(qr)
        -- Same reason as edit_prompt_item: MultiInputDialog grows the message
        -- field to full content height and explodes past the screen, so label
        -- (single-line) and message (bounded multiline box) go step by step.
        local title = qr and _("Edit Quick Reply") or _("New Quick Reply")
        Modals.input(title, qr and qr.label or "", _("Label"), _("Next"), function(label)
            if not label or label == "" then return end
            Modals.input(title, qr and qr.text or "", _("Message"), _("Save"), function(text)
                local qrs = self_ref.state.settings.quick_replies or {}
                if qr then
                    qr.label = label
                    qr.text = text or ""
                else
                    table.insert(qrs, { label = label, text = text or "" })
                end
                save(qrs)
                self_ref:refresh(true)
            end, nil, true)
        end)
    end

    local qrs = self.state.settings.quick_replies or {}
    local actions = {
        { label = _("New Quick Reply"), icon = "plus", on_tap = function() add_or_edit(nil) end },
    }
    -- NOTE: the index var is NOT `_` on purpose: `_` is gettext here, and a
    -- `for _, qr` loop would shadow it (nested on_tap closures would call the
    -- numeric index → "attempt to call upvalue '_'"). This exact crash fired
    -- when editing a quick reply with ≥1 saved.
    for qr_idx, qr in ipairs(qrs) do
        table.insert(actions, {
            label = qr.label or "?",
            icon = "bolt",
            on_tap = function()
                Sheets.show(self_ref, { title = qr.label, actions = {
                    { label = _("Edit"), icon = "edit", on_tap = function() add_or_edit(qr) end },
                    { label = _("Delete"), icon = "trash", danger = true, on_tap = function()
                        local list = {}
                        for _, q in ipairs(self_ref.state.settings.quick_replies or {}) do
                            if q ~= qr then table.insert(list, q) end
                        end
                        save(list)
                        self_ref:refresh(true)
                    end },
                } })
            end,
        })
    end
    Sheets.show(self, { title = _("Quick Replies"), actions = actions })
end

-- === Regex scripts ===
function App:new_regex_script()
    local Util = require("kt/core/util")
    local script = {
        id = Util.uuid(),
        scriptName = _("New script"),
        find = "",
        replace = "",
        placement = "display",
        disabled = false,
    }
    table.insert(self.state.settings.regex_scripts, script)
    Storage.save_settings(self.state.settings)
    self:edit_regex_script(script)
end

function App:edit_regex_script(script)
    local Modals = require("ktui/modals")
    local _ = require("gettext")
    local self_ref = self
    Modals.multi_input(_("Edit Script"), {
        { text = script.scriptName or "", hint = _("Name") },
        { text = script.find or "", hint = _("Find (Lua pattern)"), multiline = true },
        { text = script.replace or "", hint = _("Replace ($1..$9)") , multiline = true },
    }, _("Save"), function(fields)
        if fields then
            script.scriptName = fields[1] ~= "" and fields[1] or script.scriptName
            script.find = fields[2] or ""
            script.replace = fields[3] or ""
            Storage.save_settings(self_ref.state.settings)
            self_ref:refresh(true)
        end
    end)
end

function App:toggle_regex_script(script)
    script.disabled = not script.disabled
    Storage.save_settings(self.state.settings)
    self:refresh(true)
end

function App:show_regex_script_actions(script)
    local Sheets = require("ktui/sheets")
    local _ = require("gettext")
    local self_ref = self
    Sheets.show(self, {
        title = script.scriptName or _("Script"),
        actions = {
            { label = _("Edit"), icon = "edit", on_tap = function()
                self_ref:edit_regex_script(script)
            end },
            { label = _("Placement"), icon = "sliders",
                sublabel = script.placement == "prompt" and _("prompt") or (script.placement == "both" and _("both") or _("display")),
                on_tap = function()
                    Sheets.show(self_ref, { title = _("Apply to"), actions = {
                        { label = _("Display only"), checked = script.placement == "display", on_tap = function()
                            script.placement = "display"
                            Storage.save_settings(self_ref.state.settings)
                            self_ref:refresh(true)
                        end },
                        { label = _("Prompt only"), checked = script.placement == "prompt", on_tap = function()
                            script.placement = "prompt"
                            Storage.save_settings(self_ref.state.settings)
                            self_ref:refresh(true)
                        end },
                        { label = _("Both"), checked = script.placement == "both", on_tap = function()
                            script.placement = "both"
                            Storage.save_settings(self_ref.state.settings)
                            self_ref:refresh(true)
                        end },
                    } })
                end },
            { label = _("Delete"), icon = "trash", danger = true, on_tap = function()
                Sheets.confirm(self_ref, {
                    title = _("Delete script"),
                    text = _("Delete this regex script?"),
                    ok_label = _("Delete"), danger = true,
                    on_ok = function()
                        local list = {}
                        for _, s in ipairs(self_ref.state.settings.regex_scripts or {}) do
                            if s.id ~= script.id then table.insert(list, s) end
                        end
                        self_ref.state.settings.regex_scripts = list
                        Storage.save_settings(self_ref.state.settings)
                        self_ref:refresh(true)
                    end,
                })
            end },
        },
    })
end

-- === Lorebooks (World Info) ===
function App:show_lorebooks()
    self:navigate("lorebooks")
end

function App:show_lorebook_actions(item)
    local Sheets = require("ktui/sheets")
    local _ = require("gettext")
    local self_ref = self
    local path = self.state.current_chat_path

    local actions = {}
    if item.kind == "card" then
        -- Card-embedded book: import as a world, then activate
        table.insert(actions, { label = _("Import & Activate"), icon = "download", on_tap = function()
            local WI = require("kt/domain/world_info")
            local character = self_ref:_resolve_character_data()
            local entries = WI.from_character_book(character.character_book)
            if #entries == 0 then
                UIManager:show(InfoMessage:new{ text = _("No entries in this card's lorebook."), timeout = 3 })
                return
            end
            local name = Storage.unique_world_name(character.name or "card")
            Storage.save_world(name, WI.to_world_file(entries))
            self_ref:activate_lorebook(name)
        end })
    else
        if path then
            local active = self:_active_lorebook_name()
            if active == item.name then
                table.insert(actions, { label = _("Deactivate (this chat)"), icon = "ban", on_tap = function()
                    self_ref:activate_lorebook(nil)
                end })
            else
                table.insert(actions, { label = _("Activate (this chat)"), icon = "check", on_tap = function()
                    self_ref:activate_lorebook(item.name)
                end })
            end
        end
        table.insert(actions, { label = _("Edit"), icon = "edit", on_tap = function()
            self_ref:edit_lorebook(item.name)
        end })
        table.insert(actions, { label = _("Export JSON"), icon = "upload", on_tap = function()
            self_ref:export_lorebook(item.name)
        end })
        table.insert(actions, { label = _("Delete"), icon = "trash", danger = true, on_tap = function()
            Sheets.confirm(self_ref, {
                title = _("Delete lorebook"),
                text = _("Delete ") .. item.name .. "?",
                ok_label = _("Delete"), danger = true,
                on_ok = function()
                    Storage.delete_world(item.name)
                    self_ref:refresh(true)
                end,
            })
        end })
    end
    Sheets.show(self, { title = item.name, actions = actions })
end

function App:_active_lorebook_name()
    local path = self.state.current_chat_path
    if not path then return nil end
    local chat_data = Storage.load_chat(path)
    local cfg = chat_data and chat_data.header and chat_data.header.chat_metadata
        and chat_data.header.chat_metadata.world_info
    return type(cfg) == "table" and cfg.selected or nil
end

function App:activate_lorebook(name)
    local path = self.state.current_chat_path
    if not path then
        UIManager:show(InfoMessage:new{ text = _("Open a chat first to activate a lorebook."), timeout = 3 })
        return
    end
    local chat_data = Storage.load_chat(path)
    if chat_data and chat_data.header and chat_data.header.chat_metadata then
        chat_data.header.chat_metadata.world_info = { selected = name, depth = 2 }
        Storage.save_chat(path, chat_data.header, chat_data.messages)
    end
    if name then
        UIManager:show(InfoMessage:new{ text = _("Lorebook active: ") .. name, timeout = 2 })
    end
    self:refresh(true)
end

function App:new_lorebook()
    local Modals = require("ktui/modals")
    local _ = require("gettext")
    local self_ref = self
    Modals.input(_("New Lorebook"), "", _("Lorebook name"), _("Create"), function(name)
        if name and name ~= "" then
            self_ref.state.editing_world = { name = Storage.world_name(name), entries = {} }
            self_ref:navigate("lorebook_editor")
        end
    end)
end

function App:rename_lorebook()
    local Modals = require("ktui/modals")
    local _ = require("gettext")
    local self_ref = self
    local editing = self.state.editing_world
    if not editing then return end
    Modals.input(_("Rename lorebook"), editing.name or "", _("Name"), _("Save"), function(name)
        if name and name ~= "" then
            -- The file moves on Save; deleting here lost the book on Back.
            editing.name = Storage.world_name(name)
            self_ref:refresh(true)
        end
    end)
end

function App:edit_lorebook(name)
    local WI = require("kt/domain/world_info")
    local world = Storage.load_world(name)
    local entries = WI.parse_world(world)
    local extra = world and type(world.entries) == "table" and world or nil
    self.state.editing_world = { name = name, old_name = name, entries = entries, extra = extra }
    self:navigate("lorebook_editor")
end

function App:save_lorebook()
    local WI = require("kt/domain/world_info")
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("gettext")
    local editing = self.state.editing_world
    if not editing or not editing.name or editing.name == "" then
        UIManager:show(InfoMessage:new{ text = _("Give the lorebook a name first."), timeout = 3 })
        return
    end
    if editing.name ~= editing.old_name and Storage.load_world(editing.name) then
        UIManager:show(InfoMessage:new{ text = _("A lorebook with that name already exists."), timeout = 3 })
        return
    end
    local body = WI.to_world_file(editing.entries)
    for key, value in pairs(editing.extra or {}) do
        if key ~= "entries" then body[key] = value end
    end
    if not Storage.save_world(editing.name, body) then
        UIManager:show(InfoMessage:new{ text = _("Could not save the lorebook."), timeout = 3 })
        return
    end
    if editing.old_name and editing.old_name ~= editing.name then
        Storage.delete_world(editing.old_name)
    end
    self.state.editing_world = nil
    self:go_back()
    UIManager:show(InfoMessage:new{ text = _("Lorebook saved!"), timeout = 2 })
end

function App:export_lorebook(name)
    local _ = require("gettext")
    local world = Storage.load_world(name)
    if not world then return end
    self:choose_export_dir(function(dir)
        local json = require("json")
        local ok_enc, encoded = pcall(json.encode, world)
        if not ok_enc then
            UIManager:show(InfoMessage:new{ text = _("Export failed: encode error") })
            return
        end
        local out = io.open(dir .. "/" .. Util.safe_filename(name) .. ".json", "w")
        if not out then
            UIManager:show(InfoMessage:new{ text = _("Export failed: could not write file") })
            return
        end
        out:write(encoded)
        out:close()
        UIManager:show(InfoMessage:new{ text = _("Lorebook exported"), timeout = 2 })
    end)
end

function App:import_lorebook()
    local _ = require("gettext")
    local self_ref = self
    self:choose_file_path(function(file_path)
        if not file_path or not file_path:match("%.json$") then
            UIManager:show(InfoMessage:new{ text = _("Select a lorebook .json file."), timeout = 3 })
            return
        end
        local f = io.open(file_path, "r")
        if not f then return end
        local content = f:read("*a")
        f:close()
        local ok, data = pcall(function() return require("json").decode(content) end)
        if not ok or type(data) ~= "table" then
            UIManager:show(InfoMessage:new{ text = _("Could not parse the lorebook file."), timeout = 3 })
            return
        end
        data = Util.clean_json(data)
        local name = Storage.unique_world_name(file_path:match("([^/\\]+)%.json$") or _("Lorebook"))
        local saved = Storage.save_world(name, data)
        if not saved then
            UIManager:show(InfoMessage:new{ text = _("Could not save the lorebook."), timeout = 3 })
            return
        end
        self_ref:refresh(true)
        UIManager:show(InfoMessage:new{ text = _("Lorebook imported: ") .. name, timeout = 2 })
    end)
end

function App:new_world_entry()
    local WI = require("kt/domain/world_info")
    self.state.editing_entry = WI.parse_entry({})
    self.state.editing_entry_is_new = true
    self:navigate("lorebook_entry")
end

function App:edit_world_entry(entry)
    self.state.editing_entry = entry
    self.state.editing_entry_is_new = false
    self:navigate("lorebook_entry")
end

function App:save_world_entry()
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("gettext")
    local editing = self.state.editing_world
    local entry = self.state.editing_entry
    if not editing or not entry then return end
    if not entry.key or #entry.key == 0 then
        if not entry.constant then
            UIManager:show(InfoMessage:new{ text = _("Add at least one key (or mark as constant)."), timeout = 3 })
            return
        end
    end
    if self.state.editing_entry_is_new then
        table.insert(editing.entries, entry)
        self.state.editing_entry_is_new = false
    end
    self.state.editing_entry = nil
    self:go_back()
end

function App:edit_world_entry_field(key, numeric)
    local Modals = require("ktui/modals")
    local _ = require("gettext")
    local self_ref = self
    local entry = self.state.editing_entry
    if not entry then return end

    -- Key lists are edited as comma-separated text
    if key == "key" or key == "keysecondary" then
        local current = type(entry[key]) == "table" and table.concat(entry[key], ", ") or ""
        Modals.input(_(key == "key" and "Keys" or "Secondary keys"), current, _("Comma separated"), _("Save"), function(text)
            local list = {}
            for part in tostring(text or ""):gmatch("[^,]+") do
                local k = part:match("^%s*(.-)%s*$")
                if k ~= "" then table.insert(list, k) end
            end
            entry[key] = list
            self_ref:refresh(true)
        end)
        return
    end

    local current
    if key == "content" or key == "comment" then
        current = entry[key]
    else
        current = entry[key] ~= nil and tostring(entry[key]) or ""
    end
    Modals.input(_(key), current, numeric and _("Number") or nil, _("Save"), function(text)
        text = text or ""
        if numeric then
            local n = tonumber(text)
            entry[key] = n
        else
            entry[key] = text ~= "" and text or nil
        end
        self_ref:refresh(true)
    end, key == "content")
end

function App:choose_world_entry_enum(key, labels)
    local Sheets = require("ktui/sheets")
    local self_ref = self
    local entry = self.state.editing_entry
    if not entry then return end
    local actions = {}
    for label, value in pairs(labels) do
        table.insert(actions, { label = label, checked = (tonumber(entry[key]) or 0) == value,
            on_tap = function()
                entry[key] = value
                self_ref:refresh(true)
            end })
    end
    Sheets.show(self, { title = _("Select"), actions = actions })
end

-- === Presets ===
-- Resolution order for the active generation preset:
--   chat override (Chat Options → Preset) → global default → connection's
--   default preset → nil (falls back to connection/built-in parameters).
function App:active_preset()
    local presets = Storage.list_presets()
    local wanted = self.state.current_chat_preset_id
        or (self.state.settings and self.state.settings.default_preset_id)
    if not wanted and self.state.current_connection then
        wanted = self.state.current_connection.preset_id
    end
    if not wanted then return nil end
    for _, p in ipairs(presets) do
        if p.id == wanted then
            return p
        end
    end
    return nil
end

function App:set_chat_preset(preset_id)
    self.state.current_chat_preset_id = preset_id
    local path = self.state.current_chat_path
    if path then
        local chat_data = Storage.load_chat(path)
        if chat_data and chat_data.header and chat_data.header.chat_metadata then
            chat_data.header.chat_metadata.preset_id = preset_id
            Storage.save_chat(path, chat_data.header, chat_data.messages)
        end
    end
    self:_book_mutated({ kind = "mutation" })
    self:refresh(true)
end

-- Per-chat API connection override (book mode has no Sheets, but the canvas
-- Chat Options keeps its own inline picker; this is the shared setter).
function App:set_chat_connection(connection)
    if not connection then return end
    self.state.current_connection = connection
    local path = self.state.current_chat_path
    if path then
        local chat_data = Storage.load_chat(path)
        if chat_data and chat_data.header and chat_data.header.chat_metadata then
            chat_data.header.chat_metadata.connection_id = connection.id
            Storage.save_chat(path, chat_data.header, chat_data.messages)
        end
    end
    self:refresh(true)
end

-- === Bubble themes (Appearance > Chat > Bubble themes) ===
-- A theme snapshots {name, style, chat_bg, tint_user, radius, density,
-- show_avatars, show_timestamps, show_tokens} into bubble_themes.json.
-- Resolution: the CHAT override (chat_metadata.bubble_theme_id) wins,
-- then the global default (bubble_theme_id), then plain settings.
local BUBBLE_TINT_MAP = { none = 0.0, paper = 0.05, gray = 0.09 }
local BUBBLE_TINT_USER = { none = 0.06, paper = 0.10, gray = 0.14 }

-- === Chat themes (full-appearance successors of bubble themes) =========
-- One theme owns the WHOLE chat look (ktui/chat_theme.lua schema). The
-- ids keep flowing through the same fields (settings.bubble_theme_id,
-- chat_metadata.bubble_theme_id) so per-chat overrides survive the
-- upgrade; built-in ST presets live under "builtin:*" ids.
local ChatTheme = require("ktui/chat_theme")

function App:find_chat_theme(id)
    if type(id) ~= "string" or id == "" then return nil end
    for _, b in ipairs(ChatTheme.BUILTINS()) do
        if b.id == id then return b.theme, b.name end
    end
    for _, t in ipairs(Storage.list_chat_themes() or {}) do
        if t.id == id then return ChatTheme.normalize(t.theme), t.name end
    end
    return nil
end

-- Effective theme id for the CURRENT chat (or the global default outside a
-- chat): chat override first, then the global selection. nil means "no
-- theme in play" (everything renders from the plain settings).
function App:active_bubble_theme_id()
    local meta_id = self.state.current_chat_bubble_theme_id
    if meta_id ~= nil then return (meta_id ~= "" and meta_id) or nil end
    local g = self.state.settings.bubble_theme_id
    return (type(g) == "string" and g ~= "") and g or nil
end

-- Apply a chat theme (normalized table) to the LIVE state: Theme setters
-- for the canvas geometry, color overrides for the surface/panels, the
-- canvas chat font. state.chat_theme_applied holds the normalized theme
-- so the paint paths read one resolved object. The theme is a FULL
-- snapshot (normalize fills every key): no settings fallbacks (the plain
-- chat-look settings retired in the audit R2). Density is global: the
-- overlay never touches it.
function App:apply_bubble_theme(theme)
    local Theme = require("ktui/theme")
    Theme.set_bubble_style(theme.style)
    Theme.set_bubble_radius(theme.bubble_radius)
    Theme.set_chat_color_overrides({
        surface = theme.colors.surface,
        ai_panel = theme.colors.ai_panel,
        user_panel = theme.colors.user_panel,
        text = theme.colors.text,
        border = theme.colors.border,
    })
    -- Canvas chat font: theme keys own it (empty file = system face,
    -- size 0 = follow the base font size).
    Theme.set_chat_font(theme.font_file, theme.font_size)
    self.state.chat_theme_applied = ChatTheme.normalize(theme)
end

-- Startup/reload path: resolve and apply the active theme. No selection
-- (or a dangling id) = the schema defaults (ChatTheme.DEFAULTS): the plain
-- chat-look settings retired in the audit R2. Call after apply_settings.
function App:refresh_bubble_theme()
    local id = self:active_bubble_theme_id()
    local theme = id and self:find_chat_theme(id) or nil
    self:apply_bubble_theme(theme or ChatTheme.normalize({}))
end

function App:set_chat_bubble_theme(theme_id)
    self.state.current_chat_bubble_theme_id = theme_id
    local path = self.state.current_chat_path
    if path then
        local chat_data = Storage.load_chat(path)
        if chat_data and chat_data.header and chat_data.header.chat_metadata then
            chat_data.header.chat_metadata.bubble_theme_id = (theme_id ~= "" and theme_id) or nil
            Storage.save_chat(path, chat_data.header, chat_data.messages)
        end
    end
    self:refresh_bubble_theme()
    self:refresh(true)
end

function App:rename_bubble_theme(id, name)
    name = tostring(name or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if name == "" then return end
    local themes = Storage.list_chat_themes() or {}
    for _ti, t in ipairs(themes) do
        if t.id == id then
            t.name = name
            if type(t.theme) == "table" then t.theme.name = name end
        end
    end
    Storage.save_chat_themes(themes)
    self:refresh(true)
end

-- Returns the copy's id (the builtin sheet routes straight to the editor
-- with it); nil when the source id is unknown.
function App:duplicate_bubble_theme(id)
    local theme = self:find_chat_theme(id)
    if not theme then return nil end
    local _ = require("gettext")
    local copy_label = _("(copy)")
    local themes = Storage.list_chat_themes() or {}
    local copy = ChatTheme.normalize(theme)
    copy.name = (theme.name or "?") .. " " .. copy_label
    local copy_id = Util.uuid()
    themes[#themes + 1] = { id = copy_id, name = copy.name, theme = copy }
    Storage.save_chat_themes(themes)
    return copy_id
end

function App:delete_bubble_theme(id)
    -- Built-ins are code, not data: they can only be duplicated.
    if tostring(id):sub(1, 8) == "builtin:" then return end
    local themes = Storage.list_chat_themes() or {}
    local out = {}
    for _ti, t in ipairs(themes) do
        if t.id ~= id then table.insert(out, t) end
    end
    Storage.save_chat_themes(out)
    -- Dangling references cleared: global default and the CURRENT chat's
    -- override both fall back when the id is gone.
    if self.state.settings.bubble_theme_id == id then
        self.state.settings.bubble_theme_id = ""
        Storage.save_settings(self.state.settings)
    end
    if self.state.current_chat_bubble_theme_id == id then
        self:set_chat_bubble_theme("")
    end
    self:refresh(true)
end

-- Import a theme .json: our own format (carries the full schema) or an
-- ST UI-theme file (from_st maps the ST knobs; name falls back to the
-- file name like ST does). Both normalize into the store.
function App:import_bubble_theme()
    local _ = require("gettext")
    local self_ref = self
    self:choose_file_path(function(file_path)
        if not tostring(file_path):lower():match("%.json$") then
            UIManager:show(InfoMessage:new{
                text = _("Please select a .json theme file."), timeout = 2 })
            return
        end
        local ok, data = pcall(function()
            local f = io.open(file_path, "r")
            if not f then return nil end
            local content = f:read("*a")
            f:close()
            return require("json").decode(content)
        end)
        if not ok or type(data) ~= "table" then
            UIManager:show(InfoMessage:new{ text = _("Import failed: invalid theme file."), timeout = 3 })
            return
        end
        local theme
        if type(data.format) == "string" and data.format == "kotavern-chat-theme" then
            -- Our own export: the full schema (theme may sit at the root).
            theme = ChatTheme.normalize(type(data.theme) == "table" and data.theme or data)
        else
            -- ST UI theme (the shareable format ST itself imports).
            if type(data.name) ~= "string" or data.name == "" then
                data.name = tostring(file_path):match("([^/\\]+)%.json$") or ""
            end
            theme = ChatTheme.from_st(data)
        end
        if not theme or theme.name == "" then
            UIManager:show(InfoMessage:new{ text = _("Import failed: invalid theme file."), timeout = 3 })
            return
        end
        local themes = Storage.list_chat_themes() or {}
        themes[#themes + 1] = { id = Util.uuid(), name = theme.name, theme = theme }
        Storage.save_chat_themes(themes)
        self_ref:refresh(true)
        UIManager:show(InfoMessage:new{ text = _("Theme imported!") .. " (" .. theme.name .. ")", timeout = 2 })
    end)
end

-- Export one theme as an ST-format UI-theme .json (the format ST itself
-- imports - only the keys ST understands, rgba colors, chat_display).
function App:export_bubble_theme(id)
    local _ = require("gettext")
    local theme = self:find_chat_theme(id)
    if not theme then
        UIManager:show(InfoMessage:new{ text = _("Theme not found."), timeout = 2 })
        return
    end
    local data = ChatTheme.to_st(theme)
    local fname = (Util.safe_filename(theme.name or "theme")) .. ".json"
    self:choose_export_dir(function(dir)
        local okr, res = pcall(function()
            local f = io.open(dir .. "/" .. fname, "w")
            if not f then return nil end
            f:write(require("json").encode(data))
            f:close()
            return dir .. "/" .. fname
        end)
        if okr and res then
            UIManager:show(InfoMessage:new{ text = _("Theme exported to ") .. res, timeout = 3 })
        else
            UIManager:show(InfoMessage:new{ text = _("Export failed.") .. " " .. tostring(res), timeout = 3 })
        end
    end)
end

-- Global default theme (Appearance > Chat > Bubble themes row).
function App:choose_default_bubble_theme()
    local Sheets = require("ktui/sheets")
    local _ = require("gettext")
    local self_ref = self
    local current = self.state.settings.bubble_theme_id or ""
    local actions = {
        { label = _("Default look"), checked = current == "",
          on_tap = function()
              self_ref:save_setting("bubble_theme_id", "")
              self_ref:refresh_bubble_theme()
              self_ref:refresh(true)
          end },
    }
    for _, b in ipairs(ChatTheme.BUILTINS()) do
        table.insert(actions, {
            label = b.name, checked = (current == b.id),
            on_tap = function()
                self_ref:save_setting("bubble_theme_id", b.id)
                self_ref:refresh_bubble_theme()
                self_ref:refresh(true)
            end })
    end
    for _, t in ipairs(Storage.list_chat_themes() or {}) do
        table.insert(actions, {
            label = t.name or "?", checked = (current == t.id),
            on_tap = function()
                self_ref:save_setting("bubble_theme_id", t.id)
                self_ref:refresh_bubble_theme()
                self_ref:refresh(true)
            end,
        })
    end
    Sheets.show(self, { title = _("Chat theme"), actions = actions })
end

-- === Theme editor (Appearance > Chat) ==================================
--
-- The Appearance page edits ONE thing: the CURRENT look. Rows read it
-- through chat_look() and write through edit_chat_theme_key(), which
-- routes the edit to whoever owns the knob:
--   * a theme is active  -> the theme (built-ins duplicate into a user
--     copy first - code is read-only; the edit switches to the copy in
--     the SAME scope, per-chat or global);
--   * no theme          -> the plain setting, when one exists; theme-only
--     keys (colors, line spacing, chat height) first promote the current
--     look into a real "Current look" theme (global default) and then
--     edit it - so a color edit never silently fights the settings.

function App:chat_look()
    local ChatTheme = require("ktui/chat_theme")
    -- The theme EDIT screen reads the theme it is editing, not the live
    -- look (B6: editing is always a specific theme).
    if (self.state.page == "theme_edit"
        or self.state.page == "appearance_chat_edit")
        and self.state.editing_theme_id then
        local t = self:find_chat_theme(self.state.editing_theme_id)
        if t then return ChatTheme.normalize(t) end
    end
    -- R2: the applied look is always set (schema defaults when nothing is
    -- selected); the plain-settings seed died with the retired keys.
    return ChatTheme.normalize(self.state.chat_theme_applied or {})
end

function App:edit_chat_theme_key(key, value)
    -- Theme-edit screen only (B6): every caller is a theme_edit row or one
    -- of its prompt helpers; there is always an explicit editing target.
    -- The old implicit "Current look" promotion path died with the B6
    -- reorganization (all callers pass through the editor now).
    local ChatTheme = require("ktui/chat_theme")
    if not ((self.state.page == "theme_edit"
        or self.state.page == "appearance_chat_edit")
        and self.state.editing_theme_id) then
        return
    end
    local themes = Storage.list_chat_themes()
    for ti = 1, #themes do
        local t = themes[ti]
        if t.id == self.state.editing_theme_id then
            local th = ChatTheme.normalize(t.theme)
            local ckey = key:match("^colors%.(%w+)$")
            if ckey then
                th.colors[ckey] = value
            else
                th[key] = value
            end
            t.theme = th
            Storage.save_chat_themes(themes)
            return
        end
    end
end

-- Create a theme from scratch (B6 launcher): seeded with the current
-- plain settings/look (so it starts as "what you see now"), saved as a
-- user theme, opened straight in the editor.
function App:create_theme()
    local ChatTheme = require("ktui/chat_theme")
    local _ = require("gettext")
    local look = self:chat_look()
    look.name = _("My theme")
    look.format = ChatTheme.DEFAULTS.format
    look.version = ChatTheme.DEFAULTS.version
    local themes = Storage.list_chat_themes() or {}
    local base = tostring(#themes + 1)
    local name = look.name
    local exists = {}
    for ti = 1, #themes do exists[themes[ti].name] = true end
    if exists[name] then name = name .. " " .. base end
    look.name = name
    local id = Util.uuid()
    themes[#themes + 1] = { id = id, name = name, theme = ChatTheme.normalize(look) }
    Storage.save_chat_themes(themes)
    self:navigate("theme_edit", { editing_theme_id = id })
end

-- One theme color row: hex input ("#rrggbb", validated), Clear = inherit
-- the palette again.
function App:prompt_theme_color(key, title)
    local Modals = require("ktui/modals")
    local ChatTheme = require("ktui/chat_theme")
    local _ = require("gettext")
    local self_ref = self
    local current = self:chat_look().colors[key] or ""
    Modals.input(title, current, "#aabbcc", _("Save"), function(text)
        local hex = ChatTheme.hex_color(text)
        if not hex then
            UIManager:show(InfoMessage:new{
                text = _("Invalid color") .. " (#rrggbb)", timeout = 2 })
            return
        end
        self_ref:edit_chat_theme_key("colors." .. key, hex)
        self_ref:refresh(true)
    end, function()
        self_ref:edit_chat_theme_key("colors." .. key, "")
        self_ref:refresh(true)
    end)
end

function App:choose_chat_preset()
    local _ = require("gettext")
    local self_ref = self
    local presets = Storage.list_presets()
    local current = self.state.current_chat_preset_id

    local Sheets = require("ktui/sheets")
    local actions = {
        { label = _("None (connection defaults)"), checked = current == nil, on_tap = function()
                self_ref:set_chat_preset(nil)
            end,
        },
    }
    for _, p in ipairs(presets) do
        table.insert(actions, {
            label = p.name or "?",
            checked = (current == p.id),
            on_tap = function()
                self_ref:set_chat_preset(p.id)
            end,
        })
    end
    Sheets.show(self, { title = _("Select Preset"), actions = actions })
end

-- Preset editor is a canvas page (like the character editor). The draft lives
-- in `state.editing_preset`; PRESET_FIELDS drives the page rows. Tapping a row
-- opens a single-field input dialog; Save writes the draft back to storage.
-- Sections (v0.6.7): the flat list grew past one e-ink screen, so fields are
-- grouped the way SillyTavern's AI Response Configuration panel is; section
-- rows (section = true) are pure labels and not editable.
App.PRESET_FIELDS = {
    { section = true, title = "Main" },
    { key = "name", title = "Name" },
    { key = "model_id", title = "Model ID (blank = connection's)" },
    { key = "streaming", title = "Streaming", boolean = true },
    { section = true, title = "Generation" },
    { key = "temperature", title = "Temperature (0-2, default 0.8)" },
    { key = "max_tokens", title = "Max tokens (default 1024)" },
    { section = true, title = "Context" },
    { key = "openai_max_context", title = "Max context tokens" },
    { key = "stop", title = "Stop strings (comma-separated)" },
    { section = true, title = "Sampler" },
    { key = "top_p", title = "Top P (default 1.0)" },
    { key = "top_k", title = "Top K", numeric = true },
    { key = "top_a", title = "Top A", numeric = true },
    { key = "min_p", title = "Min P", numeric = true },
    { key = "repetition_penalty", title = "Repetition penalty", numeric = true },
    { key = "frequency_penalty", title = "Frequency penalty", numeric = true },
    { key = "presence_penalty", title = "Presence penalty", numeric = true },
    { section = true, title = "Advanced" },
    { key = "seed", title = "Seed", numeric = true },
    { key = "n", title = "N (choices)", numeric = true },
    { key = "reasoning_effort", title = "Reasoning effort", choices = { "", "low", "medium", "high", "minimal" } },
    { key = "verbosity", title = "Verbosity (GPT-5)", choices = { "", "low", "medium", "high" } },
    { key = "continue_postfix", title = "Continue postfix (appended before resuming)" },
}

-- Draft handed to the preset editor. Scalars are copied; nested tables
-- (prompts/prompt_order/st_fields - and any future structure) are shared by
-- REFERENCE with the persisted record, so the Prompt Manager edits the real
-- preset and Save writes them back intact. Text fields the editor exposes but
-- the old whitelist dropped (stop, continue_postfix, reasoning_effort,
-- verbosity) ride along too - losing them on every Edit was a data-loss bug.
App.PRESET_DRAFT_TEXT_FIELDS = { "stop", "continue_postfix", "reasoning_effort", "verbosity",
    "continue_nudge_prompt", "impersonation_prompt", "imported_effort", "imported_verbosity" }

function App:present_preset(pre)
    local draft = {
        id = pre.id,
        name = pre.name,
        model_id = pre.model_id,
        temperature = pre.temperature,
        max_tokens = pre.max_tokens,
        openai_max_context = pre.openai_max_context,
        top_p = pre.top_p,
        top_k = pre.top_k,
        top_a = pre.top_a,
        min_p = pre.min_p,
        repetition_penalty = pre.repetition_penalty,
        frequency_penalty = pre.frequency_penalty,
        presence_penalty = pre.presence_penalty,
        seed = pre.seed,
        n = pre.n,
        streaming = pre.streaming,
        st_fields = pre.st_fields,
    }
    for _i, key in ipairs(App.PRESET_DRAFT_TEXT_FIELDS) do
        draft[key] = pre[key]
    end
    -- Shared tables: the editor mutates the persisted structures in place.
    for k, v in pairs(pre) do
        if type(v) == "table" and draft[k] == nil then
            draft[k] = v
        end
    end
    return draft
end

-- Utility prompts every chat-completion preset starts with (SillyTavern
-- defaults). Markers resolve dynamically at build time (kt/domain/models), so they
-- carry no content. Identifiers match ST so exports interoperate.
App.DEFAULT_PROMPTS = {
    { identifier = "main", name = "Main Prompt", role = "system",
      content = "Write {{char}}'s next reply. Be proactive, creative, and drive the plot and conversation forward. Stay in character and avoid repetition.", injection_position = 0, injection_depth = 4, forbid_overrides = false, marker = false },
    { identifier = "nsfw", name = "Auxiliary Prompt", role = "system", content = "", injection_position = 0, injection_depth = 4, marker = false },
    { identifier = "jailbreak", name = "Post-History Instructions", role = "system", content = "", injection_position = 0, injection_depth = 4, marker = false },
    { identifier = "enhanceDefinitions", name = "Enhance Definitions", role = "system", content = "", injection_position = 0, injection_depth = 4, marker = false },
    { identifier = "worldInfoBefore", name = "World Info (before)", role = "system", marker = true, system_prompt = false },
    { identifier = "worldInfoAfter", name = "World Info (after)", role = "system", marker = true, system_prompt = false },
    { identifier = "charDescription", name = "Char Description", role = "system", marker = true, system_prompt = false },
    { identifier = "charPersonality", name = "Char Personality", role = "system", marker = true, system_prompt = false },
    { identifier = "scenario", name = "Scenario", role = "system", marker = true, system_prompt = false },
    { identifier = "dialogueExamples", name = "Chat Examples", role = "system", marker = true, system_prompt = false },
    { identifier = "personaDescription", name = "Persona Description", role = "system", marker = true, system_prompt = false },
    { identifier = "chatHistory", name = "Chat History", marker = true, system_prompt = false },
}

-- Seed prompts/prompt_order on a preset draft that has none (presets created
-- in-app or imports without them), so the Prompt Manager is always editable.
-- Returns true when structures were added (caller must re-render).
function App:ensure_preset_prompts(preset)
    if type(preset) ~= "table" then return false end
    local seeded = false
    if type(preset.prompts) ~= "table" then
        preset.prompts = {}
        for _i, p in ipairs(App.DEFAULT_PROMPTS) do
            local copy = {}
            for k, v in pairs(p) do copy[k] = v end
            table.insert(preset.prompts, copy)
        end
        seeded = true
    end
    if type(preset.prompt_order) ~= "table" or #preset.prompt_order == 0 then
        -- ST 1.13.x default order: main prompt and the context markers before
        -- the chatHistory MARKER (kt/domain/models splices the history there), then
        -- worldInfoAfter and the disabled utility prompts.
        preset.prompt_order = { {
            character_id = 100001,
            order = {
                { identifier = "main", enabled = true },
                { identifier = "worldInfoBefore", enabled = true },
                { identifier = "personaDescription", enabled = true },
                { identifier = "charDescription", enabled = true },
                { identifier = "charPersonality", enabled = true },
                { identifier = "scenario", enabled = true },
                { identifier = "dialogueExamples", enabled = true },
                { identifier = "chatHistory", enabled = true },
                { identifier = "worldInfoAfter", enabled = true },
                { identifier = "nsfw", enabled = false },
                { identifier = "jailbreak", enabled = false },
                { identifier = "enhanceDefinitions", enabled = false },
            },
        } }
        seeded = true
    end
    return seeded
end

function App:edit_preset(existing)
    local draft
    if existing then
        draft = self:present_preset(existing)
    else
        draft = { id = Util.uuid() }
    end
    -- Always-present Prompt Manager: presets without prompts/prompt_order
    -- (created in-app, or imports without them) get the ST defaults seeded so
    -- the utility prompts are editable too.
    self:ensure_preset_prompts(draft)
    self.state.editing_preset = draft
    self:navigate("preset_editor")
end

function App:edit_preset_field(key)
    local Modals = require("ktui/modals")
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("gettext")
    local draft = self.state.editing_preset
    if not draft then return end
    local field = nil
    for _, f in ipairs(App.PRESET_FIELDS) do
        if f.key == key then field = f break end
    end
    if not field then return end
    local self_ref = self

    -- Boolean fields toggle in place.
    if field.boolean then
        draft[key] = not draft[key]
        self_ref:refresh(true)
        return
    end

    -- Enum fields (reasoning_effort/verbosity): bottom-sheet picker, no
    -- keyboard - e-ink parity with the connection editor's intent.
    if field.choices then
        local Sheets = require("ktui/sheets")
        local current = draft[key]
        local actions = {}
        for _i, opt in ipairs(field.choices) do
            local value = opt ~= "" and opt or nil
            table.insert(actions, {
                label = opt == "" and _("Default (not sent)") or opt,
                checked = (current or "") == (value or ""),
                on_tap = function()
                    draft[key] = value
                    self_ref:refresh(true)
                end,
            })
        end
        Sheets.show(self_ref, { title = _(field.title), actions = actions })
        return
    end

    local current = draft[key]
    local current_text = (current == nil or current == "") and "" or tostring(current)
    Modals.input(field.title, current_text, field.title, _("Save"), function(text)
        text = text or ""
        text = text:match("^%s*(.-)%s*$") or ""
        if field.boolean then
            if text == "true" then draft[key] = true
            elseif text == "false" then draft[key] = false
            else draft[key] = nil end
        else
            if field.numeric then
                local n = tonumber(text)
                draft[key] = n or nil
            else
                -- NOT `text == "" and nil or text`: that always yields text
                -- (Lua and/or trap - `true and nil` is nil, so the `or text`
                -- branch always wins), keeping empty strings in the draft.
                draft[key] = (text ~= "") and text or nil
            end
            if key == "name" and draft[key] == "" then draft[key] = nil end
        end
        self_ref:refresh(true)
    end)
end

-- Continue Nudge Prompt (ST "Continue Nudge Prompt", preset-level): the
-- system message sent when the user continues a length-cut reply. Blank
-- restores the built-in default (built at generation time).
function App:edit_continue_nudge()
    local Modals = require("ktui/modals")
    local _ = require("gettext")
    local draft = self.state.editing_preset
    if not draft then return end
    Modals.input(_("Continue Nudge Prompt"),
        tostring(draft.continue_nudge_prompt or ""),
        _("Blank = built-in default"), _("Save"), function(text)
        text = Util.trim(tostring(text or ""))
        draft.continue_nudge_prompt = (text ~= "") and text or nil
        self:refresh(true)
    end)
end

function App:save_preset_edit()
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("gettext")
    local draft = self.state.editing_preset
    if not draft then return end
    local name = tostring(draft.name or ""):match("^%s*(.-)%s*$") or ""
    if name == "" then
        UIManager:show(InfoMessage:new{ text = _("Please give the preset a name."), timeout = 3 })
        return
    end
    draft.name = name
    -- Safety net for callers that skipped edit_preset (e.g. imports edited
    -- elsewhere): the Prompt Manager always has structures to edit.
    self:ensure_preset_prompts(draft)
    local presets = Storage.list_presets()
    local found = false
    for i, p in ipairs(presets) do
        if p.id == draft.id then
            presets[i] = draft
            found = true
            break
        end
    end
    if not found then
        table.insert(presets, draft)
    end
    Storage.save_presets(presets)
    self.state.editing_preset = nil
    self:refresh(true)
    self:go_back()
end

function App:export_preset(preset)
    local _ = require("gettext")
    local self_ref = self
    if not preset or not (preset.name and preset.name ~= "") then return end
    local fname = Util.safe_filename(preset.name) .. ".json"
    self:choose_export_dir(function(dir)
        local Export = require("kt/files/export")
        local ok, res = Export.preset_to_json(preset, dir .. "/" .. fname)
        if ok then
            UIManager:show(InfoMessage:new{ text = _("Preset exported to ") .. res, timeout = 3 })
        else
            UIManager:show(InfoMessage:new{ text = _("Export failed: ") .. tostring(res) })
        end
    end)
end

function App:import_preset()
    local _ = require("gettext")
    local self_ref = self
    self:choose_file_path(function(file_path)
        local path = file_path:lower()
        if not path:match("%.json$") then
            UIManager:show(InfoMessage:new{ text = _("Please select a .json preset file."), timeout = 2 })
            return
        end
        local Export = require("kt/files/export")
        local preset, err = Export.read_preset_json(file_path)
        if not preset then
            UIManager:show(InfoMessage:new{ text = _("Import failed: ") .. tostring(err), timeout = 3 })
            return
        end
        -- Name derives from the filename (ST convention: name = filename)
        local base = file_path:match("([^/\\]+)%.json$") or "Preset"
        preset.name = base
        preset.id = Util.uuid()
        -- Presets without a prompt layout get the ST defaults seeded so the
        -- Prompt Manager is editable right after import.
        self_ref:ensure_preset_prompts(preset)
        local presets = Storage.list_presets()
        table.insert(presets, preset)
        Storage.save_presets(presets)
        self_ref:refresh(true)
        UIManager:show(InfoMessage:new{ text = _("Preset imported!") .. " (" .. base .. ")", timeout = 2 })
    end)
end

function App:show_preset_actions(preset)
    local Sheets = require("ktui/sheets")
    local _ = require("gettext")
    local self_ref = self
    local settings = self.state.settings or {}
    local is_default = (settings.default_preset_id == preset.id)

    local actions = {
        { label = _("Edit"), icon = "edit", on_tap = function()
                self_ref:edit_preset(preset)
            end,
        },
        { label = _("Export JSON"), icon = "upload", on_tap = function()
                self_ref:export_preset(preset)
            end,
        },
        { label = _("Duplicate"), icon = "copy", on_tap = function()
                local dup = {}
                for k, v in pairs(preset) do dup[k] = v end
                -- Nested structures must not alias the original: editing the
                -- copy's Prompt Manager would otherwise mutate the source.
                if type(dup.prompts) == "table" then
                    dup.prompts = {}
                    for _i, p in ipairs(preset.prompts) do
                        local cp = {}
                        for pk, pv in pairs(p) do cp[pk] = pv end
                        table.insert(dup.prompts, cp)
                    end
                end
                if type(dup.prompt_order) == "table" then
                    dup.prompt_order = {}
                    for _i, po in ipairs(preset.prompt_order) do
                        local cpo = {}
                        for pk, pv in pairs(po) do cpo[pk] = pv end
                        if type(cpo.order) == "table" then
                            cpo.order = {}
                            for _j, oi in ipairs(po.order) do
                                local ci = {}
                                for ok2, ov in pairs(oi) do ci[ok2] = ov end
                                table.insert(cpo.order, ci)
                            end
                        end
                        table.insert(dup.prompt_order, cpo)
                    end
                end
                if type(dup.st_fields) == "table" then
                    dup.st_fields = {}
                    for sk, sv in pairs(preset.st_fields) do dup.st_fields[sk] = sv end
                end
                dup.id = Util.uuid()
                dup.name = (dup.name or "Preset") .. " (copy)"
                local presets = Storage.list_presets()
                table.insert(presets, dup)
                Storage.save_presets(presets)
                self_ref:refresh(true)
            end,
        },
    }
    if is_default then
        table.insert(actions, {
            label = _("Remove Global Default"), icon = "star-empty", on_tap = function()
                self_ref.state.settings.default_preset_id = nil
                Storage.save_settings(self_ref.state.settings)
                self_ref:refresh(true)
            end,
        })
    else
        table.insert(actions, {
            label = _("Set as Global Default"), icon = "star", on_tap = function()
                self_ref.state.settings.default_preset_id = preset.id
                Storage.save_settings(self_ref.state.settings)
                self_ref:refresh(true)
            end,
        })
    end
    table.insert(actions, {
        label = _("Delete"), icon = "trash", danger = true, on_tap = function()
            Sheets.confirm(self_ref, {
                title = _("Delete preset"),
                text = _("Delete this preset permanently?"),
                ok_label = _("Delete"), danger = true,
                on_ok = function()
                    local presets = Storage.list_presets()
                    local list = {}
                    for _, p in ipairs(presets) do
                        if p.id ~= preset.id then
                            table.insert(list, p)
                        end
                    end
                    Storage.save_presets(list)
                    if self_ref.state.settings.default_preset_id == preset.id then
                        self_ref.state.settings.default_preset_id = nil
                        Storage.save_settings(self_ref.state.settings)
                    end
                    if self_ref.state.current_chat_preset_id == preset.id then
                        self_ref.state.current_chat_preset_id = nil
                    end
                    self_ref:refresh(true)
                end,
            })
        end,
    })
    Sheets.show(self_ref, { title = preset.name or "?", actions = actions })
end

function App:_active_persona_description()
    local p = self:_active_persona()
    if p then
        return p.description or ""
    end
    return ""
end

-- Generation context consumed by Models.build_messages: Author's Note from
-- chat_metadata (SillyTavern keys), the card's depth_prompt and World Info
-- activation (when a lorebook is enabled for this chat).
function App:_gen_context()
    local ctx = {}
    local path = self.state.current_chat_path
    local meta = nil
    if path then
        local chat_data = Storage.load_chat(path)
        meta = chat_data and chat_data.header and chat_data.header.chat_metadata
        if meta then
            ctx.note_prompt = meta.note_prompt
            ctx.note_depth = meta.note_depth
            ctx.note_interval = meta.note_interval
            ctx.note_position = meta.note_position
            ctx.note_role = meta.note_role
        end
    end
    -- Extensions: each loaded extension may add prompt blocks (Memory's
    -- summary is the first one). Hooks are isolated, so a broken extension
    -- never breaks a reply.
    require("kt/platform/extensions").prompt_context(ctx)
    local character = self:_resolve_character_data()
    if type(character.extensions) == "table" then
        local dp = character.extensions.depth_prompt
        if type(dp) == "table" and type(dp.prompt) == "string" and dp.prompt ~= "" then
            ctx.depth_prompt = dp.prompt
            ctx.depth_prompt_depth = dp.depth
            ctx.depth_prompt_role = dp.role
        end
    end
    -- World Info (the chat's active lorebook)
    local WI = require("kt/domain/world_info")
    local ok_wi, wi = pcall(WI.active_context, self, character)
    if not ok_wi then
        require("logger").warn("kotavern: lorebook scan failed:", wi)
    elseif wi then
        ctx.wi_before = wi.before
        ctx.wi_after = wi.after
        ctx.wi_injections = wi.injections
    end
    -- Regex scripts (prompt side; display side is applied in chat_bubbles)
    ctx.regex_scripts = self.state.settings.regex_scripts
    -- Prompt Manager: presets ST com prompts/prompt_order definem o layout
    local ok_preset, preset = pcall(function() return self:active_preset() end)
    if ok_preset and type(preset) == "table" then
        if type(preset.prompts) == "table" then
            ctx.preset = preset
        end
        -- Context budget (Models.enforce_context_budget): trim oldest history
        -- so the prompt fits the model window instead of surfacing a raw API
        -- overflow error.
        ctx.openai_max_context = tonumber(preset.openai_max_context)
        ctx.openai_max_tokens = tonumber(preset.max_tokens)
    end
    -- Macro expansion context ({{user}}/{{char}}/{{random}}...)
    local ok_name, persona_name = pcall(function() return self:_active_persona_name() end)
    if ok_name then
        ctx.user_name = persona_name or self.state.current_character or "You"
    else
        ctx.user_name = self.state.current_character or "You"
    end
    ctx.pick_seed = self.state.current_chat_id or self.state.current_chat_path
    -- ST "[Start a new Chat]" starter: no visible turns → give the model a
    -- user turn to respond to (not persisted; lives only in this prompt).
    local visible = 0
    for _, m in ipairs(self.state.messages or {}) do
        if m.role ~= "system" and m.hidden ~= true then visible = visible + 1 end
    end
    if visible == 0 then
        ctx.new_chat_starter = true
    end
    return ctx
end

-- Build the API message array and surface context trimming once per send.
function App:_build_api_messages(history)
    local Models = require("kt/domain/models")
    local character = self:_resolve_character_data()
    local persona_desc = self:_active_persona_description()
    local messages, trimmed = Models.build_messages(character, persona_desc, history, self:_gen_context())
    if trimmed and not self.state.context_trim_warned then
        self.state.context_trim_warned = true
        UIManager:show(InfoMessage:new{
            text = _("History trimmed to fit the model's context window."),
            timeout = 3,
        })
    end
    -- start_reply_with (SillyTavern parity, experimental): append a partial
    -- assistant message so the model continues from it (works on local
    -- OpenAI-compatible endpoints like vLLM/llama.cpp/TabbyAPI; the official
    -- OpenAI API ignores trailing assistant messages). Configured via the
    -- connection editor field with the same name.
    -- Interceptor: the final API array as the model will see it. An
    -- extension may add, drop or rewrite entries (ST's generate interceptor).
    local Extensions = require("kt/platform/extensions")
    if #Extensions.loaded() > 0 then
        local replaced = Extensions.transform("intercept_prompt", messages, {
            path = self.state.current_chat_path,
            character = character,
        })
        if type(replaced) == "table" and #replaced > 0 then
            messages = replaced
        end
    end
    -- start_reply_with (SillyTavern parity, experimental): append a partial
    -- assistant message so the model continues from it (works on local
    -- OpenAI-compatible endpoints like vLLM/llama.cpp/TabbyAPI; the official
    -- OpenAI API ignores trailing assistant messages). Configured via the
    -- connection editor field with the same name.
    local conn = self.state.current_connection
    local srw = conn and conn.start_reply_with
    if type(srw) == "string" and srw ~= "" and #messages > 0 then
        local last = messages[#messages]
        if last.role == "assistant" and type(last.content) == "string"
            and last.content:sub(-#srw) == srw then
            -- already prefilled - don't stack it again
        elseif last.role == "assistant" and type(last.content) == "string" then
            last.content = last.content .. srw
        else
            table.insert(messages, { role = "assistant", content = srw })
        end
    end
    return messages
end

function App:_resolve_character_data()
    local character = self.state.current_character_data
    if not character then
        if self.state.current_character_file then
            local Png = require("kt/files/png")
            local parsed_character = Png.parse_character(self.state.current_character_file)
            if parsed_character then
                character = parsed_character
                self.state.current_character_data = parsed_character
            end
        end
    end
    if not character then
        character = {
            name = self.state.current_character,
            description = "",
            personality = "",
            scenario = "",
            system_prompt = "",
            post_history_instructions = "",
        }
    end
    return character
end

function App:_do_send_message(text)
    -- Guard: need connection and chat path
    if not self.state.current_connection or not self.state.current_chat_path then
        UIManager:show(InfoMessage:new{
            text = _("Chat not fully configured."),
            timeout = 2,
        })
        return
    end

    -- Interceptor: an extension may rewrite the typed text (ST's user-input
    -- interceptor). An empty result drops the message instead of sending it.
    local Extensions = require("kt/platform/extensions")
    if #Extensions.loaded() > 0 then
        text = Extensions.transform("intercept_user_input", text, {
            path = self.state.current_chat_path,
        })
        if type(text) ~= "string" or Util.trim(text) == "" then return end
    end

    -- Add user message
    local user_msg = {
        role = "user",
        content = text,
        name = "User",
        send_date = os.time(),
    }
    table.insert(self.state.messages, user_msg)

    -- Save user message to JSONL
    Storage.append_message(self.state.current_chat_path, "user", text, nil, "User")
    -- Book mode: show the user's message immediately; the reply streams into
    -- the HUD and lands as a reload. The anchor is the message just appended
    -- (1-based index), so the reader lands on it instead of the cover.
    self:_book_mutated({ kind = "user", tail = true,
        anchor = "#m" .. tostring(#self.state.messages) })

    -- Scroll to the new message
    self.state.scroll[self:scroll_key()] = 999999
    self:refresh(true)

    -- Build messages array for API
    local Models = require("kt/domain/models")
    local character = self:_resolve_character_data()
    local persona_desc = self:_active_persona_description()
    local api_messages = self:_build_api_messages(self.state.messages)

    self:_do_generate(api_messages)
end

-- Generate a reply for the current history WITHOUT appending a user message
-- (the "resume after interrupt" path: the last message is the user's and the
-- reply never came - Continue must trigger generation, ST-style).
function App:generate_reply()
    if self.state.is_generating then return end
    if not self.state.current_connection or not self.state.current_chat_path then
        return
    end
    local api_messages = self:_build_api_messages(self.state.messages)
    self:_do_generate(api_messages)
end

-- Build the user-facing API error text AND record the debug bundle.
-- o = { prefix (already-translated, e.g. _("API Error: ")), connection,
--       model, backend, message }. Returns the full toast string.
function App:report_api_error(o)
    o = o or {}
    local Client = require("kt/providers/client")
    local Storage = require("kt/files/storage")
    local info = Client.last_http or {}
    local text = tostring(o.prefix or "")
        .. Client.describe_error(o.connection, o.model, info.status, o.message)
    Storage.append_debug(Client.debug_entry{
        backend = o.backend,
        connection = o.connection,
        model = o.model,
        status = info.status,
        body = info.body,
    })
    return text
end

function App:_do_generate(api_messages, opts)
    opts = opts or {}
    -- Re-entry guard: never spawn a second concurrent request (two curl
    -- processes writing the same JSONL corrupts both finalizers).
    if self.state.is_generating then
        UIManager:show(InfoMessage:new{
            text = _("Already generating. Stop the current response first."),
            timeout = 3,
        })
        return
    end
    -- Guard: a chat can be open with a stale/removed connection (Regenerate).
    if not self.state.current_connection then
        self.state.is_generating = false
        self.state.loading = nil
        if opts.regenerate then
            self:_restore_reused_message(opts.regenerate, opts.msg_index)
        end
        UIManager:show(InfoMessage:new{
            text = _("No API connection configured.\nOpen Options → Change API Connection to set one."),
            timeout = 4,
        })
        self:refresh(true)
        return
    end
    -- Guard: hosted endpoints reject keyless requests with HTTP 401, and the
    -- provider's message is often cryptic. Fail fast with an actionable
    -- message instead. Local/LAN servers and Pollinations accept keyless
    -- requests (Client.requires_api_key).
    do
        local Client = require("kt/providers/client")
        local conn = self.state.current_connection
        local key = conn.api_key
        if (key == nil or key == "") and Client.requires_api_key(conn.base_url) then
            self.state.is_generating = false
            self.state.loading = nil
            if opts.regenerate then
                self:_restore_reused_message(opts.regenerate, opts.msg_index)
            end
            UIManager:show(InfoMessage:new{
                text = _("No API key configured for this connection.\nOpen the connection editor and paste your key."),
                timeout = 4,
            })
            self:refresh(true)
            return
        end
    end

    local conn_streaming = self.state.current_connection.streaming
    local global_streaming = self.state.settings and self.state.settings.streaming
    local preset_streaming = self:active_preset() and self:active_preset().streaming
    local use_streaming
    if preset_streaming ~= nil then
        use_streaming = preset_streaming
    elseif conn_streaming ~= nil then
        use_streaming = conn_streaming
    else
        use_streaming = global_streaming ~= false
    end

    -- Extensions: a generation is starting (ST's GENERATION_STARTED).
    self:notify_extensions("generation_started", {
        path = self.state.current_chat_path,
        regenerate = opts.regenerate ~= nil or opts.continue_into ~= nil,
    })

    if use_streaming then
        self:_book_generation(true)
        self:_do_stream_message(api_messages, opts)
    else
        -- Non-streaming: always run curl in the background + poll by timer so
        -- the UI never freezes (Fase E). A "thinking" bubble is shown instead
        -- of a static full-screen loader and is repainted regionally.
        self:_book_generation(true)
        self.state.is_generating = true
        self._gen_t0 = os.clock()
        self.state.loading = nil
        self.state.thinking = true
        self.state.thinking_frame = 0
        self._stream_partial_count = 0
        self._last_stream_paint = nil
        self.state.user_scrolled_up = nil
        -- New generation: collapse reasoning blocks (same rationale as the
        -- streaming path above).
        self.state.reasoning_open = {}
        self.state.reasoning_full = {}
        -- ST parity: on Regenerate the old reply clears IMMEDIATELY (fresh
        -- bubble in place); _streaming_base keeps it for restore on failure.
        if opts.regenerate then
            opts.regenerate._streaming_reuse = true
            opts.regenerate._streaming_base = opts.regenerate.content or ""
            opts.regenerate._streaming_base_reasoning = opts.regenerate.reasoning
            opts.regenerate._reasoning_backed_up = true
            opts.regenerate.content = ""
            opts.regenerate.reasoning = nil
        end
        self.state.scroll[self:scroll_key()] = 999999
        self:refresh(true)

        local Client = require("kt/providers/client")
        local client = Client:new()
        local conn = self.state.current_connection
        local path = self.state.current_chat_path
        local char_name = self.state.current_character
        local self_ref = self

        self:_start_thinking_pulse()

        local token = (self._gen_token or 0) + 1
        self._gen_token = token

        UIManager:scheduleIn(0.1, function()
            if self_ref._gen_token ~= token then return end
            -- Respect the user-selected backend (default curl_bg: never
            -- blocks the UI). http_sync/curl_sync are legacy choices.
            local backend = (self.state.settings and self.state.settings.api_backend) or "curl_bg"
            client:chat_completion(api_messages, conn, self_ref:active_preset() or {}, function(content, err, extra, api_reasoning, usage, finish)
                if self_ref._gen_token ~= token then return end
                self_ref:_stop_thinking_pulse()
                self_ref.state.is_generating = false
                self_ref.state.loading = nil
                local same_chat = self_ref.state.current_chat_path == path

                if content then
                    content = self_ref:_postprocess_ai(content)
                    -- Reasoning (SillyTavern parity): native channel first,
                    -- then auto-parse inline reasoning tags from the content.
                    local reasoning
                    if type(api_reasoning) == "string" and api_reasoning ~= "" then
                        reasoning = api_reasoning
                    end
                    local s = self_ref.state.settings or {}
                    if s.reasoning_auto_parse ~= false then
                        local Models = require("kt/domain/models")
                        local clean, parsed = Models.extract_reasoning(content, s.reasoning_prefix, s.reasoning_suffix)
                        if parsed then
                            content = clean
                            reasoning = reasoning or parsed
                        end
                    end
                    local completion_tokens
                    if type(usage) == "table" and tonumber(usage.completion_tokens) then
                        completion_tokens = tonumber(usage.completion_tokens)
                    end
                    local assistant_msg
                    if opts.regenerate or opts.continue_into then
                        local target = opts.regenerate or opts.continue_into
                        assistant_msg = target
                        local base = target.content or ""
                        local final_text = opts.continue_into and (base .. content) or content
                        self_ref:_finish_reused_message(target, final_text, opts, opts.continue_into and base or nil, path, reasoning)
                        if completion_tokens then target.completion_tokens = completion_tokens end
                        target.gen_ms = math.floor(
                            (os.clock() - (self_ref._gen_t0 or os.clock())) * 1000)
                    else
                        -- Multi-choice (n>1): every choice becomes a swipe.
                        local swipes = { content }
                        if type(extra) == "table" and #extra > 1 then
                            swipes = {}
                            for _, c in ipairs(extra) do
                                table.insert(swipes, self_ref:_postprocess_ai(c))
                            end
                        end
                        assistant_msg = {
                            role = "assistant",
                            content = swipes[1],
                            name = char_name,
                            send_date = os.time(),
                            swipes = swipes,
                            swipe_id = 1,
                            reasoning = reasoning,
                            completion_tokens = completion_tokens,
                            gen_ms = math.floor(
                                (os.clock() - (self_ref._gen_t0 or os.clock())) * 1000),
                        }
                        Storage.append_message(path, "assistant", swipes[1],
                            { swipes = assistant_msg.swipes, swipe_id = 1,
                              reasoning = reasoning,
                              gen_ms = assistant_msg.gen_ms }, char_name)
                        -- Only touch the in-memory list when the reply still
                        -- belongs to the open chat; otherwise it is loaded
                        -- from disk on reopen.
                        if same_chat then
                            table.insert(self_ref.state.messages, assistant_msg)
                            local key = self_ref:scroll_key()
                            self_ref.state.scroll[key] = 999999
                        end
                    end
                else
                    if opts.regenerate or opts.continue_into then
                        self_ref:_restore_reused_message(opts.regenerate or opts.continue_into, opts.msg_index, path)
                    end
                    local preset_now = self_ref:active_preset() or {}
                    local err_msg = self_ref:report_api_error{
                        prefix = _("API Error: "),
                        connection = conn,
                        model = preset_now.model_id or conn.model_id,
                        backend = backend,
                        message = err or _("Unknown error"),
                    }
                    UIManager:show(InfoMessage:new{
                        text = err_msg,
                        timeout = 5,
                    })
                end
                -- Book mode: the reply (or its failure) is settled; the
                -- generation-end hook hides the HUD and reloads the book.
                self_ref:_book_generation(false)
                self_ref:notify_extensions("generation_finished", {
                    path = path,
                    ok = content ~= nil,
                })
                -- Memory extension: the chat grew - refresh the summary when
                -- the automatic trigger is due (no-op otherwise).
                if content then
                    self_ref:notify_extensions("after_reply", { path = path })
                end
                -- Cut-response hint / Auto-Continue on the sync path too (the
                -- stream path handles its own; parity for sync backends).
                if content and finish == "length"
                    and self_ref.state.current_chat_path == path then
                    if not self_ref:_maybe_auto_continue(assistant_msg, opts, path) then
                        UIManager:show(InfoMessage:new{
                            text = _("Response was cut by the token limit - use Continue to finish it."),
                            timeout = 5,
                        })
                    end
                end
                self_ref:refresh(true)
            end, backend)
        end)
    end
end

-- Animates the "thinking" bubble while a non-streaming request is in flight:
-- increments a frame counter on a timer and repaints only the chat page
-- (regional "ui" pass - no full-screen flash).
-- Stream repaint pacing (e-ink flicker control, settings.stream_refresh):
-- live = every chunk (~3/s), calm = at most 1/s, still = only when done.
-- Returns the repaint interval in seconds, or math.huge for still.
function App:_stream_paint_interval()
    local mode = self.state.settings and self.state.settings.stream_refresh
    if mode == "live" then
        return 0
    elseif mode == "still" then
        return math.huge
    end
    return 1.0
end

-- Thinking-pulse tick step: live 0.3s animation, calm 1s, still none.
function App:_stream_tick_interval()
    local mode = self.state.settings and self.state.settings.stream_refresh
    if mode == "live" then
        return 0.3
    elseif mode == "still" then
        return nil
    end
    return 1.0
end

-- Regional refresh during streaming/thinking: repaints only the chat area
-- (below the header) and forces a full refresh every N partials so ghosting
-- cannot accumulate over long generations on e-ink.
local STREAM_PARTIALS_PER_FLASH = 20

function App:_refresh_streaming()
    -- Book mode: the streaming HUD owns the screen updates; the canvas chat
    -- underneath is frozen until the reader closes.
    if self.state.book_active then
        return
    end
    self._stream_partial_count = (self._stream_partial_count or 0) + 1
    if self._stream_partial_count >= STREAM_PARTIALS_PER_FLASH then
        self._stream_partial_count = 0
        -- Periodic deep clean during long generations: real flash, not a
        -- policy "partial" (which would only promote eventually).
        self:refresh_flash()
        return
    end
    local view = self.view
    local region = view and view.chat_region or nil
    if region then
        -- "partial", not "ui": on Kindle "ui" resolves to GC16_FAST - a
        -- heavy grayscale waveform designed for one-shot UI updates - and
        -- it fired every stream tick over the whole chat, where the repeated
        -- waves degraded the already-frozen bubbles' text (the "balões
        -- apagados só no Kindle" report; the PC/SDL build keeps identical
        -- pixels either way). The device's own partial lane (REAGL/GL16_FAST)
        -- is what its reader pages use for fast, protected redraws;
        -- code-identical dialog painting still rides "ui".
        UIManager:setDirty(view, "partial", Geom:new(region))
    else
        self:refresh()
    end
end

function App:_start_thinking_pulse()
    local self_ref = self
    self_ref._thinking_pulse_handle = nil
    local step = self_ref:_stream_tick_interval()
    local function tick()
        if not self_ref.state.thinking then return end
        self_ref.state.thinking_frame = (self_ref.state.thinking_frame or 0) + 1
        self_ref:_refresh_streaming()
        local s = self_ref:_stream_tick_interval()
        -- still mode: static caret, no animation timer.
        if s then
            self_ref._thinking_pulse_handle = UIManager:scheduleIn(s, tick)
        else
            self_ref._thinking_pulse_handle = nil
        end
    end
    if step then
        self_ref._thinking_pulse_handle = UIManager:scheduleIn(step, tick)
    else
        -- still mode: paint the static caret once.
        self_ref:refresh()
    end
end

function App:_stop_thinking_pulse()
    if self._thinking_pulse_handle then
        UIManager:unschedule(self._thinking_pulse_handle)
        self._thinking_pulse_handle = nil
    end
    self.state.thinking = nil
    self.state.thinking_frame = nil
end

-- Cancel any in-flight generation, settling the target chat on disk first.
-- Used when switching chats, deleting a chat or closing the app: without it
-- callbacks would inject replies into the wrong chat or resurrect deleted
-- files via append_message's fallback header.
function App:_cancel_generation()
    local was_generating = self.state.is_generating

    -- Stop timers/streams so no further callbacks mutate state.
    self:_stop_thinking_pulse()
    self._gen_token = (self._gen_token or 0) + 1
    if self._active_stream_id then
        local Client = require("kt/providers/client")
        Client:new():abort_stream(self._active_stream_id)
        self._active_stream_id = nil
    end

    -- Settle the streaming placeholder for the chat being left.
    local msgs = self.state.messages
    if #msgs > 0 and (msgs[#msgs].is_streaming or msgs[#msgs]._streaming_reuse) then
        local last = msgs[#msgs]
        local path = self.state.current_chat_path
        if last._streaming_reuse then
            -- Regenerate/continue in flight: restore original content; the
            -- disk copy still holds it untouched.
            last.content = last._streaming_base or last.content
            last.is_streaming = nil
            last._streaming_reuse = nil
            last._streaming_base = nil
            if last._reasoning_backed_up then
                last.reasoning = last._streaming_base_reasoning
                last._streaming_base_reasoning = nil
                last._reasoning_backed_up = nil
            end
        else
            local chat_data = path and Storage.load_chat(path) or nil
            if (last.content or "") == "" then
                -- Empty placeholder: drop from memory and from disk.
                table.remove(msgs)
                if chat_data and #chat_data.messages > 0 then
                    table.remove(chat_data.messages)
                    Storage.save_chat(path, chat_data.header, chat_data.messages)
                end
            else
                -- Partial content: commit it so nothing is lost.
                last.is_streaming = nil
                last.swipes = { last.content }
                last.swipe_id = 1
                if chat_data and #chat_data.messages > 0 then
                    local persisted = chat_data.messages[#chat_data.messages]
                    persisted.content = last.content
                    persisted.name = last.name or self.state.current_character
                    persisted.swipes = last.swipes
                    persisted.swipe_id = 1
                    Storage.save_chat(path, chat_data.header, chat_data.messages)
                end
            end
        end
    end

    if was_generating then
        self.state.is_generating = false
        self.state.stream_buffer = ""
        self:_book_generation(false)
    end
end

-- Finalize a regenerated / continued message: append the new text to its swipes
-- and persist. continue_base (if given) means the reply continues the existing
-- swipe instead of starting a new one.
function App:_finish_reused_message(target, final_text, opts, continue_base, chat_path, reasoning)
    target.is_streaming = nil
    target._streaming_reuse = nil
    target._streaming_base = nil
    target._streaming_base_reasoning = nil
    target._reasoning_backed_up = nil
    -- Persist the reasoning block (native channel or auto-parsed tags) so it
    -- round-trips to ST's extra.reasoning via save_chat.
    target.reasoning = (type(reasoning) == "string" and reasoning ~= "") and reasoning or nil
    -- final_text arrives post-processed: running it again here applied the
    -- reply interceptors twice (and to the already stored base on Continue).
    if continue_base ~= nil then
        if type(target.swipes) ~= "table" or #target.swipes == 0 then
            target.swipes = { continue_base }
            target.swipe_id = 1
        end
        local idx = (target.swipe_id and target.swipe_id >= 1 and target.swipe_id <= #target.swipes) and target.swipe_id or 1
        target.swipes[idx] = final_text
        target.content = final_text
    else
        self:_append_swipe(target, final_text)
    end
    -- Use the chat the generation was started in, not whatever is open now.
    local path = chat_path or self.state.current_chat_path
    if path then
        Storage.update_message(path, opts.msg_index or #self.state.messages, target)
    end
end

-- Post-process finished AI output (ST behavior settings): collapse excess
-- newlines and trim trailing incomplete sentences.
function App:_postprocess_ai(text)
    text = tostring(text or "")
    local s = self.state.settings or {}
    if s.collapse_newlines then
        text = text:gsub("\n{3,}", "\n\n")
    end
    if s.trim_sentences then
        local cut
        for pos in text:gmatch("()[.!?…]") do
            local after = text:sub(pos + 1, pos + 1)
            if after == "" or after:match("%s") then
                cut = pos
            end
        end
        if cut then
            text = text:sub(1, cut)
        end
    end
    -- Interceptor: an extension may rewrite the model output before it is
    -- stored (a formatting or cleanup extension). A broken hook is logged
    -- and skipped, never fatal.
    local Extensions = require("kt/platform/extensions")
    if #Extensions.loaded() > 0 then
        local replaced = Extensions.transform("intercept_reply", text, {
            path = self.state.current_chat_path,
        })
        if type(replaced) == "string" then text = replaced end
    end
    return text
end

-- Restore a message that was being regenerated/continued back to its original
-- content (used when generation fails or is aborted).
function App:_restore_reused_message(target, msg_index, chat_path)
    target.is_streaming = nil
    target._streaming_reuse = nil
    if target._streaming_base then
        target.content = target._streaming_base
        target._streaming_base = nil
    elseif target.swipes and target.swipe_id and target.swipe_id >= 1 and target.swipe_id <= #target.swipes then
        target.content = target.swipes[target.swipe_id]
    end
    -- Regenerate cleared the old reasoning before the request: put it back.
    if target._reasoning_backed_up then
        target.reasoning = target._streaming_base_reasoning
        target._streaming_base_reasoning = nil
        target._reasoning_backed_up = nil
    end
    local path = chat_path or self.state.current_chat_path
    if path and msg_index then
        Storage.update_message(path, msg_index, target)
    end
end

function App:_do_stream_message(api_messages, opts)
    -- Streaming via curl background process
    local _ = require("gettext")
    opts = opts or {}
    local path = self.state.current_chat_path
    local char_name = self.state.current_character
    local self_ref = self

    local assistant_msg
    local base_content = ""
    local is_reuse = false
    if opts.regenerate or opts.continue_into then
        -- Regenerate/continue: reuse the existing assistant message
        assistant_msg = opts.regenerate or opts.continue_into
        is_reuse = true
        base_content = assistant_msg.content or ""
        assistant_msg.is_streaming = true
        assistant_msg._streaming_reuse = true
        assistant_msg._streaming_base = base_content
        assistant_msg._streaming_base_reasoning = assistant_msg.reasoning
        assistant_msg._reasoning_backed_up = true
        if opts.regenerate then
            -- ST parity: the old reply clears IMMEDIATELY on Regenerate - a
            -- fresh streaming bubble takes its place (old reasoning included;
            -- the new one streams in). The base is kept only for the
            -- restore-on-failure path. Continue keeps appending to the text.
            base_content = ""
            assistant_msg.content = ""
            assistant_msg.reasoning = nil
        end
    else
        -- New assistant message that will be filled incrementally
        assistant_msg = {
            role = "assistant",
            content = "",
            name = char_name,
            send_date = os.time(),
            is_streaming = true,
        }
        table.insert(self.state.messages, assistant_msg)
        -- Save the empty assistant message placeholder
        Storage.append_message(path, "assistant", "")
    end
    -- 1-based index of the target message in both memory and disk (load_chat
    -- excludes the header line, so indices align 1:1).
    local msg_index = opts.msg_index or #self.state.messages

    self.state.is_generating = true
    self._gen_t0 = os.clock()
    self.state.loading = nil
    self._stream_partial_count = 0
    self._last_stream_paint = nil
    self.state.user_scrolled_up = nil
    -- New generation: start with all reasoning blocks collapsed (ST parity -
    -- a fresh reply renders clean, no stale expanded section lingering).
    self.state.reasoning_open = {}
    self.state.reasoning_full = {}
    self:refresh(true)

    local Client = require("kt/providers/client")
    local client = Client:new()
    local conn = self.state.current_connection

    -- Apply the user-configured chunk poll interval
    local chunk_interval = self.state.settings and self.state.settings.stream_chunk_interval
    if chunk_interval then
        client:set_poll_interval(chunk_interval)
    end

    -- Configurable network behavior (Settings → Network)
    local s = self.state.settings or {}
    client:set_timeouts(s.api_timeout, s.stream_timeout)
    client:set_retries(s.api_retries)

    local last_saved = require("socket").gettime()
    local stream_id = client:start_stream(
        api_messages,
        conn,
        self:active_preset() or {},
        -- on_chunk: update the assistant message incrementally.
        -- Auto-follow the stream only while already at (or past) the bottom
        -- of the chat; if the user scrolled up to read, don't yank the view.
        -- Refresh uses the partial "ui" pass (no full-screen flash on e-ink)
        -- on every chunk; the full refresh happens once on done/error.
        function(chunk, accumulated, reasoning_delta, accumulated_reasoning)
            assistant_msg.content = base_content .. accumulated
            -- Native reasoning channel (SillyTavern parity): render the
            -- collapsible reasoning block live while streaming.
            if type(accumulated_reasoning) == "string" and accumulated_reasoning ~= "" then
                assistant_msg.reasoning = accumulated_reasoning
            end
            self_ref.state.stream_buffer = accumulated
            local clock = require("socket").gettime()
            if clock - last_saved >= PARTIAL_SAVE_SECONDS then
                last_saved = clock
                self_ref:save_partial()
            end
            -- Book mode: the streaming HUD previews the reply at the bottom
            -- of the reader page.
            self_ref:_book_stream_tick(accumulated, accumulated_reasoning)
            -- Auto-follow only while the user has not scrolled up to read;
            -- a manual scroll sets user_scrolled_up (see AppView). Position
            -- tracks every chunk even when the repaint below is throttled.
            if not self_ref.state.user_scrolled_up then
                local key = self_ref:scroll_key()
                self_ref.state.scroll[key] = 999999
            end
            -- Throttled repaint (e-ink): text accumulates in the background,
            -- the screen only repaints at the stream_refresh pace (still mode
            -- never repaints partials - the done/error pass paints once).
            local interval = self_ref:_stream_paint_interval()
            if interval <= 0 then
                self_ref:_refresh_streaming()
            elseif interval < math.huge then
                local now = require("socket").gettime()
                if not self_ref._last_stream_paint
                    or (now - self_ref._last_stream_paint) >= interval then
                    self_ref._last_stream_paint = now
                    self_ref:_refresh_streaming()
                end
            end
        end,
        -- on_done: finalize the message (text, reasoning, usage, finish_reason)
        function(full_text, stream_reasoning, stream_usage, stream_finish)
            self_ref.state.is_generating = false
            self_ref.state.stream_buffer = ""
            self_ref._active_stream_id = nil

            full_text = self_ref:_postprocess_ai(full_text)
            -- Reasoning finalization (SillyTavern parity): prefer the native
            -- reasoning channel; otherwise auto-parse the <think>...</think> tags out of
            -- the content (settings.reasoning_auto_parse, like Advanced Formatting).
            local reasoning
            if type(stream_reasoning) == "string" and stream_reasoning ~= "" then
                reasoning = stream_reasoning
            end
            local s = self_ref.state.settings or {}
            if s.reasoning_auto_parse ~= false then
                local Models = require("kt/domain/models")
                local clean, parsed = Models.extract_reasoning(full_text, s.reasoning_prefix, s.reasoning_suffix)
                if parsed then
                    full_text = clean
                    reasoning = reasoning or parsed
                end
            end
            if reasoning then
                assistant_msg.reasoning = reasoning
            end
            -- Real token usage (providers that emit usage on the last chunk)
            if type(stream_usage) == "table" and tonumber(stream_usage.completion_tokens) then
                assistant_msg.completion_tokens = tonumber(stream_usage.completion_tokens)
            end
            -- Generation timer (ST timer_enabled parity): wall-clock duration
            -- of the reply, shown in the name row when the theme asks.
            assistant_msg.gen_ms = math.floor(
                (os.clock() - (self_ref._gen_t0 or os.clock())) * 1000)
            if is_reuse then
                local final_text = opts.continue_into and (base_content .. full_text) or full_text
                self_ref:_finish_reused_message(assistant_msg, final_text, opts, opts.continue_into and base_content or nil, path, reasoning)
            else
                assistant_msg.content = full_text
                assistant_msg.is_streaming = nil
                local chat_data = Storage.load_chat(path)
                if chat_data then
                    -- Locate by captured index (fall back to the last line);
                    -- never assume blindly that the last line is ours.
                    local idx = (#chat_data.messages >= msg_index) and msg_index or #chat_data.messages
                    local persisted = chat_data.messages[idx]
                    if persisted and not persisted.is_system and persisted.is_user ~= true then
                        persisted.content = full_text
                        persisted.name = char_name
                        persisted.swipes = { full_text }
                        persisted.swipe_id = 1
                        if reasoning then
                            persisted.reasoning = reasoning
                        end
                        if assistant_msg.completion_tokens then
                            persisted.completion_tokens = assistant_msg.completion_tokens
                        end
                        if assistant_msg.gen_ms then
                            persisted.gen_ms = assistant_msg.gen_ms
                        end
                        Storage.save_chat(path, chat_data.header, chat_data.messages)
                    end
                end
            end
            -- Book mode: the reply is persisted; the generation-end hook
            -- hides the HUD and reloads the book (debounced, so auto-continue
            -- chains coalesce into one reload).
            self_ref:_book_generation(false)
            self_ref:notify_extensions("generation_finished", {
                path = path,
                ok = true,
            })
            -- Memory extension: automatic summary trigger, same rule as the
            -- non-streaming path.
            self_ref:notify_extensions("after_reply", { path = path })

            -- Cut-response hint / Auto-Continue (ST parity: finish_reason ==
            -- length means max_tokens was hit; Continue finishes it - the
            -- Auto-Continue setting chains it up to the target length).
            if stream_finish == "length" then
                if not self_ref:_maybe_auto_continue(assistant_msg, opts, path) then
                    UIManager:show(InfoMessage:new{
                        text = _("Response was cut by the token limit - use Continue to finish it."),
                        timeout = 5,
                    })
                end
            end

            self_ref:refresh(true)
        end,
        -- on_error
        function(err_msg)
            self_ref.state.is_generating = false
            self_ref.state.stream_buffer = ""
            self_ref._active_stream_id = nil

            if is_reuse then
                self_ref:_restore_reused_message(assistant_msg, opts.msg_index, path)
            elseif assistant_msg.content == "" then
                local msgs = self_ref.state.messages
                if #msgs > 0 and msgs[#msgs] == assistant_msg then
                    table.remove(msgs)
                end
                local chat_data = Storage.load_chat(path)
                if chat_data and #chat_data.messages >= msg_index then
                    local persisted = chat_data.messages[msg_index]
                    if persisted and (persisted.mes or "") == "" then
                        table.remove(chat_data.messages, msg_index)
                        Storage.save_chat(path, chat_data.header, chat_data.messages)
                    end
                end
            else
                local chat_data = Storage.load_chat(path)
                if chat_data then
                    local idx = (#chat_data.messages >= msg_index) and msg_index or #chat_data.messages
                    local persisted = chat_data.messages[idx]
                    if persisted and not persisted.is_system and persisted.is_user ~= true then
                        persisted.content = assistant_msg.content
                        persisted.name = char_name
                        Storage.save_chat(path, chat_data.header, chat_data.messages)
                    end
                end
            end

            UIManager:show(InfoMessage:new{
                text = self_ref:report_api_error{
                    prefix = _("Stream error: "),
                    connection = conn,
                    model = (self_ref:active_preset() or {}).model_id or conn.model_id,
                    backend = "curl_bg",
                    message = err_msg or _("Unknown"),
                },
                timeout = 4,
            })
            self_ref:_book_generation(false)
            self_ref:notify_extensions("generation_finished", {
                path = path,
                ok = false,
            })
            self_ref:refresh(true)
        end
    )
    if stream_id then
        self._active_stream_id = stream_id
    else
        -- Stream did not start; clean up placeholder assistant message
        self.state.is_generating = false
        self.state.stream_buffer = ""
        if is_reuse then
            self:_restore_reused_message(assistant_msg, opts.msg_index, path)
        elseif #self.state.messages > 0 and self.state.messages[#self.state.messages] == assistant_msg then
            table.remove(self.state.messages)
            local chat_data = Storage.load_chat(path)
            if chat_data and #chat_data.messages >= msg_index then
                local persisted = chat_data.messages[msg_index]
                if persisted and (persisted.mes or "") == "" then
                    table.remove(chat_data.messages, msg_index)
                    Storage.save_chat(path, chat_data.header, chat_data.messages)
                end
            end
        end
        UIManager:show(InfoMessage:new{
            text = _("Failed to start streaming."),
            timeout = 4,
        })
        self_ref:_book_generation(false)
        self_ref:refresh(true)
    end
end

-- Stop current generation (streaming or sync)
function App:stop_generation()
    if not self.state.is_generating then return end

    self:_stop_thinking_pulse()

    -- Invalidate any in-flight non-streaming callback
    self._gen_token = (self._gen_token or 0) + 1

    -- Abort streaming if active
    if self._active_stream_id then
        local Client = require("kt/providers/client")
        local client = Client:new()
        client:abort_stream(self._active_stream_id)
        self._active_stream_id = nil
    end

    self.state.is_generating = false
    self.state.loading = nil

    local msgs = self.state.messages
    if #msgs > 0 and (msgs[#msgs].is_streaming or msgs[#msgs]._streaming_reuse) then
        local last = msgs[#msgs]
        local stop_index = #msgs
        local path = self.state.current_chat_path
        if last._streaming_reuse then
            -- Regenerate/continue aborted: restore the original content
            self:_restore_reused_message(last, stop_index, path)
        elseif self.state.stream_buffer == "" then
            -- Empty streaming message: remove it
            table.remove(msgs)
            if path then
                local chat_data = Storage.load_chat(path)
                if chat_data and #chat_data.messages >= stop_index then
                    local persisted = chat_data.messages[stop_index]
                    if persisted and (persisted.mes or "") == "" then
                        table.remove(chat_data.messages, stop_index)
                        Storage.save_chat(path, chat_data.header, chat_data.messages)
                    end
                end
            end
        else
            -- Keep partial content, mark as not streaming
            last.is_streaming = nil
            last.swipes = { last.content }
            last.swipe_id = 1
            if path then
                local chat_data = Storage.load_chat(path)
                if chat_data and #chat_data.messages >= stop_index then
                    local persisted = chat_data.messages[stop_index]
                    if persisted and not persisted.is_system and persisted.is_user ~= true then
                        persisted.content = last.content
                        persisted.name = self.state.current_character
                        persisted.swipes = last.swipes
                        persisted.swipe_id = 1
                        Storage.save_chat(path, chat_data.header, chat_data.messages)
                    end
                end
            end
        end
    end

    self.state.stream_buffer = ""
    self.state.scroll[self:scroll_key()] = 999999
    self:_book_generation(false)
    self:notify_extensions("generation_finished", {
        path = self.state.current_chat_path,
        ok = false,
        stopped = true,
    })
    self:refresh(true)
end

-- === Import ===

-- Generic file picker (PathChooser) for the plugin.
function App:choose_file_path(callback, start_dir)
    local start_path = start_dir or "/home"
    if pcall(function() return os.execute("test -d /mnt/onboard") end) then
        start_path = "/mnt/onboard"
    elseif pcall(function() return os.execute("test -d /mnt/us") end) then
        start_path = "/mnt/us"
    end
    local file_chooser = new_path_chooser{
        select_directory = false,
        select_file = true,
        path = start_path,
        onConfirm = function(file_path)
            if not file_path or file_path == "" then return end
            callback(file_path)
        end,
    }
    UIManager:show(file_chooser)
end

function App:show_import()
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("gettext")
    self:choose_file_path(function(file_path)
        local ext = file_path:lower():match("%.([^%.]+)$")
        if ext == "png" or ext == "json" then
            local Storage = require("kt/files/storage")
            local dest_dir = Storage.characters_dir()
            local filename = file_path:match("([^/]+)$")
            local stem, suffix = filename:match("^(.*)%.([^%.]+)$")
            local dest = dest_dir .. "/" .. filename

            local f = io.open(file_path, "rb")
            if f then
                local content = f:read("*a")
                f:close()
                -- Same name, different card: keep both. Same bytes: no-op.
                local n = 1
                while true do
                    local current = io.open(dest, "rb")
                    if not current then break end
                    local same = current:read("*a") == content
                    current:close()
                    if same then break end
                    n = n + 1
                    dest = dest_dir .. "/" .. stem .. "_" .. n .. "." .. suffix
                end
                local out = io.open(dest, "wb")
                if out then
                    out:write(content)
                    out:close()
                    self:refresh_characters()
                    self:refresh(true)
                    UIManager:show(InfoMessage:new{
                        text = _("Character imported!"),
                        timeout = 2,
                    })
                end
            end
        elseif ext == "jsonl" then
            self:import_chat(file_path)
        else
            UIManager:show(InfoMessage:new{
                text = _("Unsupported file type. Please use .png, .json or .jsonl"),
                timeout = 3,
            })
        end
    end)
end

function App:show_import_chat()
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("gettext")
    self:choose_file_path(function(file_path)
        local ext = file_path:lower():match("%.([^%.]+)$")
        if ext == "jsonl" then
            self:import_chat(file_path)
        else
            UIManager:show(InfoMessage:new{
                text = _("Please select a .jsonl chat file."),
                timeout = 3,
            })
        end
    end)
end

-- === Connection Management ===

-- Connection editor is a canvas page (like the preset editor). The draft
-- lives in `state.editing_connection`; CONNECTION_FIELDS drives the rows.
-- The model can be typed manually OR fetched from the endpoint's /models
-- (SillyTavern "Custom (OpenAI-compatible)" model dropdown parity).
App.CONNECTION_FIELDS = {
    { key = "name", title = "Connection name" },
    { key = "base_url", title = "API URL (e.g. https://api.openai.com/v1)" },
    { key = "api_key", title = "API Key (optional)" },
    { key = "model_id", title = "Model ID (manual)" },
    { key = "temperature", title = "Temperature (0-2)" },
    { key = "max_tokens", title = "Max tokens" },
    { key = "stop", title = "Stop strings (comma-separated)" },
    { key = "extra_headers", title = "Extra headers (JSON map)" },
    { key = "start_reply_with", title = "Start reply with (experimental)" },
    { key = "post_processing", title = "Post-processing", choices = {
        "none", "merge", "semi_strict", "strict", "single_user", } },
    { key = "extended_samplers", title = "Extended samplers (top_k/top_a/min_p)", choices = {
        "on", "off" } },
    { key = "streaming", title = "Streaming", boolean = true },
}

-- Well-known OpenAI-compatible endpoints (SillyTavern "source" parity):
-- one tap fills the URL (and the name when empty) - typing URLs on e-ink
-- keyboards is the slowest possible interaction.
App.PROVIDER_PRESETS = {
    { name = "OpenAI", url = "https://api.openai.com/v1" },
    { name = "OpenRouter", url = "https://openrouter.ai/api/v1" },
    { name = "DeepSeek", url = "https://api.deepseek.com/v1" },
    { name = "Groq", url = "https://api.groq.com/openai/v1" },
    { name = "Mistral", url = "https://api.mistral.ai/v1" },
    { name = "Gemini (OpenAI-compat)", url = "https://generativelanguage.googleapis.com/v1beta/openai" },
    { name = "Ollama (local)", url = "http://localhost:11434/v1" },
    { name = "LM Studio (local)", url = "http://localhost:1234/v1" },
    { name = "llama.cpp (local)", url = "http://localhost:8080/v1" },
    { name = "TabbyAPI (local)", url = "http://localhost:5000/v1" },
    { name = "Pollinations (free)", url = "https://text.pollinations.ai/openai" },
}

function App:pick_provider()
    local Sheets = require("ktui/sheets")
    local _ = require("gettext")

    local draft = self.state.editing_connection
    if not draft then return end
    local self_ref = self
    local Client = require("kt/providers/client")
    local items = {}
    for _, p in ipairs(App.PROVIDER_PRESETS) do
        table.insert(items, {
            label = p.name .. "  -  " .. p.url,
            -- Normalized so a hand-typed URL (trailing slash, pasted
            -- /chat/completions) still shows its preset as checked.
            checked = Client.provider_name(draft.base_url) == p.name,
            on_tap = function()
                draft.base_url = p.url
                if not draft.name or draft.name == "" then
                    draft.name = p.name
                end
                self_ref:refresh(true)
            end,
        })
    end
    Sheets.show(self, { title = _("Choose provider"), actions = items })
end

function App:present_connection(c)
    return {
        id = c.id,
        name = c.name,
        base_url = c.base_url,
        api_key = c.api_key,
        model_id = c.model_id,
        temperature = c.temperature,
        max_tokens = c.max_tokens,
        stop = c.stop,
        extra_headers = c.extra_headers,
        post_processing = c.post_processing,
        start_reply_with = c.start_reply_with,
        extended_samplers = c.extended_samplers,
        streaming = c.streaming,
    }
end

function App:edit_connection(existing)
    local draft
    if existing then
        draft = self:present_connection(existing)
    else
        draft = { id = Util.uuid(), streaming = true }
    end
    self.state.editing_connection = draft
    self:navigate("connection_editor")
end

function App:edit_connection_field(key)
    local Modals = require("ktui/modals")
    local _ = require("gettext")

    local draft = self.state.editing_connection
    if not draft then return end
    local field = nil
    for _, f in ipairs(App.CONNECTION_FIELDS) do
        if f.key == key then field = f break end
    end
    if not field then return end
    local self_ref = self

    -- Boolean fields toggle in place.
    if field.boolean then
        draft[key] = not draft[key]
        self_ref:refresh(true)
        return
    end

    -- Enum fields (post_processing, extended_samplers): bottom-sheet picker,
    -- no keyboard - e-ink parity with the preset editor's enum fields. The
    -- first row restores the stored default (nil).
    if field.choices then
        local Sheets = require("ktui/sheets")
        local current = draft[key]
        local actions = {
            { label = _("(default)"), checked = current == nil,
              on_tap = function()
                  draft[key] = nil
                  self_ref:refresh(true)
              end },
        }
        for _i, opt in ipairs(field.choices) do
            table.insert(actions, {
                label = opt,
                checked = current == opt,
                on_tap = function()
                    draft[key] = opt
                    self_ref:refresh(true)
                end,
            })
        end
        Sheets.show(self_ref, { title = _(field.title), actions = actions })
        return
    end

    local current = draft[key]
    local current_text = (current == nil or current == "") and "" or tostring(current)
    Modals.input(field.title, current_text, field.title, _("Save"), function(text)
        text = text or ""
        text = text:match("^%s*(.-)%s*$") or ""
        if field.numeric then
            local n = tonumber(text)
            draft[key] = n or nil
        else
            draft[key] = text ~= "" and text or nil
        end
        self_ref:refresh(true)
    end)
end

-- Fetch GET /models from the drafted endpoint and let the user pick a model.
-- Falls back gracefully: 404 means the endpoint has no model list (type it).
function App:search_connection_model()
    local Modals = require("ktui/modals")
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("gettext")

    local draft = self.state.editing_connection
    if not draft then return end
    if not draft.base_url or draft.base_url == "" then
        Modals.info(_("Fill the API URL first, then search models."))
        return
    end

    local self_ref = self
    local Client = require("kt/providers/client")
    local client = Client:new()
    -- list_models is synchronous (curl with hard connect/max-time caps); a
    -- 1-2s block on e-ink is fine and matches how test_connection behaves.
    client:list_models({ base_url = draft.base_url, api_key = draft.api_key }, function(models, err)
        if not models then
            UIManager:show(InfoMessage:new{
                text = self_ref:report_api_error{
                    prefix = _("Could not list models: "),
                    connection = { base_url = draft.base_url, api_key = draft.api_key },
                    model = draft.model_id,
                    backend = "curl_sync(models)",
                    message = tostring(err),
                },
                timeout = 5,
            })
            return
        end
        -- Cache the list on the draft and open the full picker page (with a
        -- live search field) - a 300-model bottom sheet is unusable on e-ink.
        draft._models = models
        self_ref:open_model_picker()
    end)
end

-- Full-page model picker with a live filter field. State lives in
-- state.model_picker; rows are computed on refresh so the query filters
-- case-insensitively. A tap on a row selects and returns to the editor.
function App:open_model_picker()
    local draft = self.state.editing_connection
    if not draft or type(draft._models) ~= "table" or #draft._models == 0 then
        return
    end
    self.state.model_picker = {
        query = "",
        models = draft._models,
        selected = draft.model_id,
    }
    self:navigate("model_picker")
end

function App:model_picker_query()
    return self.state.model_picker and self.state.model_picker.query or ""
end

-- Search dialog for the model picker filter (keyboard + live match on the
-- model IDs, case-insensitive substring).
function App:show_model_search()
    local Modals = require("ktui/modals")
    local self_ref = self
    Modals.search(_("Filter models"), self:model_picker_query(), _("Model ID contains…"), function(text)
        self_ref:set_model_picker_query(text)
    end)
end

function App:set_model_picker_query(q)
    local st = self.state.model_picker
    if not st then return end
    st.query = tostring(q or "")
    self:refresh(true)
end

function App:pick_model(model_id)
    local st = self.state.model_picker
    if not st then return end
    local draft = self.state.editing_connection
    if draft then
        draft.model_id = model_id
    end
    self.state.model_picker = nil
    self:go_back()
end

-- === Connection Profiles (SillyTavern parity) ===
-- A profile snapshots the chat's {connection, preset} pair so both switch
-- atomically from the chat options menu. Optional future fields (stop,
-- start_reply_with) ride along in the profile record.

function App:save_profile_from_current()
    local Modals = require("ktui/modals")
    local _ = require("gettext")

    local conn = self.state.current_connection
    if not conn then
        Modals.info(_("No active connection."))
        return
    end
    local preset = self:active_preset()
    local self_ref = self
    Modals.input(_("Profile name"), "", _("Profile name"), _("Save"), function(text)
        text = Util.trim(tostring(text or ""))
        if text == "" then return end
        local profiles = Storage.list_profiles()
        table.insert(profiles, {
            id = Util.uuid(),
            name = text,
            connection_id = conn.id,
            preset_id = preset and preset.id or nil,
        })
        Storage.save_profiles(profiles)
        self_ref:refresh(true)
        Modals.info(_("Profile saved: ") .. text)
    end)
end

function App:apply_profile(pr)
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("gettext")

    local conn
    for _, c in ipairs(Storage.list_connections()) do
        if c.id == pr.connection_id then conn = c break end
    end
    if not conn then
        UIManager:show(InfoMessage:new{
            text = _("This profile's connection no longer exists."),
            timeout = 4,
        })
        return
    end
    self.state.current_connection = conn
    self.state.current_chat_preset_id = pr.preset_id
    -- Persist both selections into the open chat's metadata.
    local path = self.state.current_chat_path
    if path then
        local chat_data = Storage.load_chat(path)
        if chat_data and chat_data.header and chat_data.header.chat_metadata then
            chat_data.header.chat_metadata.connection_id = conn.id
            if pr.preset_id then
                chat_data.header.chat_metadata.preset_id = pr.preset_id
            end
            Storage.save_chat(path, chat_data.header, chat_data.messages)
        end
    end
    self:refresh(true)
end

function App:switch_profile()
    local Sheets = require("ktui/sheets")
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("gettext")

    local profiles = Storage.list_profiles()
    if #profiles == 0 then
        UIManager:show(InfoMessage:new{
            text = _("No profiles yet - save one from this menu first."),
            timeout = 4,
        })
        return
    end
    local self_ref = self
    local current_conn_id = self.state.current_connection and self.state.current_connection.id
    local current_preset = self:active_preset()
    local items = {}
    for _, pr in ipairs(profiles) do
        local conn_name = "?"
        for _, c in ipairs(Storage.list_connections()) do
            if c.id == pr.connection_id then conn_name = c.name break end
        end
        local preset_name
        if pr.preset_id then
            for _, p in ipairs(Storage.list_presets()) do
                if p.id == pr.preset_id then preset_name = p.name break end
            end
        end
        table.insert(items, {
            label = pr.name .. "  (" .. conn_name .. (preset_name and " · " .. preset_name or "") .. ")",
            checked = current_conn_id == pr.connection_id
                and (pr.preset_id == nil or (current_preset and current_preset.id == pr.preset_id)),
            on_tap = function()
                self_ref:apply_profile(pr)
            end,
        })
    end
    Sheets.show(self, { title = _("Switch Profile"), actions = items })
end

function App:delete_profile()
    local Sheets = require("ktui/sheets")
    local Modals = require("ktui/modals")
    local _ = require("gettext")

    local profiles = Storage.list_profiles()
    if #profiles == 0 then
        Modals.info(_("No profiles saved."))
        return
    end
    local self_ref = self
    local items = {}
    for i, pr in ipairs(profiles) do
        table.insert(items, {
            label = pr.name,
            on_tap = function()
                table.remove(profiles, i)
                Storage.save_profiles(profiles)
                self_ref:refresh(true)
                Modals.info(_("Profile deleted: ") .. pr.name)
            end,
        })
    end
    Sheets.show(self, { title = _("Delete Profile"), actions = items })
end

function App:save_connection_edit()
    local Modals = require("ktui/modals")
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("gettext")

    local draft = self.state.editing_connection
    if not draft then return end
    if not draft.name or draft.name == "" or not draft.base_url or draft.base_url == "" then
        Modals.info(_("Name and API URL are required."))
        return
    end

    local Storage = require("kt/files/storage")
    local connections = Storage.list_connections()
    local saved = false
    for i, c in ipairs(connections) do
        if c.id == draft.id then
            connections[i] = draft
            saved = true
            break
        end
    end
    if not saved then
        table.insert(connections, draft)
    end
    Storage.save_connections(connections)

    -- Keep the open chat in sync when its connection was just edited.
    if self.state.current_connection and self.state.current_connection.id == draft.id then
        self.state.current_connection = draft
    end
    self.state.editing_connection = nil
    self:go_back()
end

-- === Self-update (Settings → Updates, kebab → Check for updates) ==============
-- Two channels (stable Releases, repo snapshot per commit); install swaps
-- the plugin dir with backup + rollback, then restarts KOReader. No token.

-- The automatic check: one per day, in the background.
App.UPDATE_CHECK_INTERVAL = 24 * 3600
-- "Remind me later": how long the prompt stays quiet.
App.UPDATE_SNOOZE = 24 * 3600

-- Hash in small chunks after the first paint so package detection never waits
-- for network or stalls a single UI tick on large bundled fonts.
function App:_start_build_notice()
    local Identity = require("kt/update/build_identity")
    local Notice = require("kt/update/notice")
    self._build_notice_token = (self._build_notice_token or 0) + 1
    local token = self._build_notice_token
    self._build_notice_scanning = true
    local worker = coroutine.create(function()
        return Identity.fingerprint(Constants.PLUGIN_DIR, coroutine.yield, Storage.data_dir())
    end)
    local step
    step = function()
        if not self._opened or token ~= self._build_notice_token then return end
        local ok, identity = coroutine.resume(worker)
        if not ok then
            self._build_notice_scanning = false
            self:_schedule_update_check()
            return
        end
        if coroutine.status(worker) ~= "dead" then
            UIManager:nextTick(step)
            return
        end
        self._build_notice_scanning = false
        if type(identity) ~= "string" or identity == "" then
            self:_schedule_update_check()
            return
        end
        local s = self.state.settings
        Notice.observe(s, identity)
        Storage.save_settings(s)
        local pending = s.build_notice_pending
        if type(pending) ~= "table" then
            self:_schedule_update_check()
            return
        end
        self:_present_build_notice(identity, token)
    end
    UIManager:tickAfterNext(step)
end

function App:_present_build_notice(identity, token)
    local Notice = require("kt/update/notice")
    local Update = require("kt/update/update")
    local s = self.state.settings
    local pending = s.build_notice_pending
    local function is_current()
        return self._opened and token == self._build_notice_token
            and s.build_notice_pending == pending and pending.to_identity == identity
    end
    local function show()
        if not is_current() then return end
        self._build_notice_scanning = false
        local text = _("Update installed") .. "\n\n"
            .. (pending.notes or _("The exact changes for this update are unavailable."))
        local Modals = require("ktui/modals")
        self._build_notice_dialog = Modals.show_update_notice(text, function()
            if not self._opened or token ~= self._build_notice_token then return end
            self._build_notice_dialog = nil
            if Notice.acknowledge(s, identity) then Storage.save_settings(s) end
            self:_schedule_update_check()
        end, function()
            if self._opened and token == self._build_notice_token then self:show_release_notes() end
        end)
    end
    if pending.notes or type(pending.before) ~= "table" or type(pending.after) ~= "table"
        or type(pending.repo) ~= "string" or pending.repo == ""
        or pending.before.channel ~= pending.after.channel
        or (pending.after.channel ~= "stable" and pending.after.channel ~= "commits") then
        show()
        return
    end
    self._build_notice_scanning = true
    local attempt
    attempt = function()
        if not is_current() then return end
        local started, err = Update.notes_bg({ repo = pending.repo, channel = pending.after.channel },
            pending.before, function(ok, notes)
                if not is_current() then return end
                if ok and type(notes) == "table" then
                    notes.repo = pending.repo
                    pending.notes = Notice.notes_for_transition(
                        notes, pending.before, pending.after, pending.repo)
                    if pending.notes then Storage.save_settings(s) end
                end
                show()
            end)
        if not started then
            if err then
                show()
            else
                UIManager:scheduleIn(0.5, attempt)
            end
        end
    end
    attempt()
end

local function record_update_check(settings, channel)
    local checked_at = os.time()
    if type(settings.update_checked_by_channel) ~= "table" then
        settings.update_checked_by_channel = {}
    end
    settings.update_checked_by_channel[channel] = checked_at
    settings.update_checked_at = checked_at -- compatibility with older versions
end

local function record_update_entry(settings, channel, entry)
    if type(settings.update_entries_by_channel) ~= "table" then
        settings.update_entries_by_channel = {}
    end
    settings.update_entries_by_channel[channel] = entry
    settings.update_last_entry = entry -- compatibility with older versions
end

-- Schedule the automatic check one second after the app is shown (the first
-- paint is never delayed by it).
function App:_schedule_update_check()
    UIManager:scheduleIn(1, function()
        self:_auto_check_updates()
    end)
end

-- The automatic update check. It never blocks: the network call runs detached
-- and the result comes back through the UI timer. A failed check stays
-- silent - the user asked for a prompt when an update IS available.
function App:_auto_check_updates()
    local Update = require("kt/update/update")
    local s = self.state.settings
    -- The app can be closed while the check is scheduled (the view object
    -- survives the close: the launcher reuses the instance).
    if not self._opened then return end
    if self._build_notice_scanning or self._build_notice_dialog then return end
    if s.update_auto_check == false then return end
    local now = os.time()
    local channel = Update.normalize_channel(s.update_channel)
    if now < (tonumber(s.update_snooze_until) or 0) then return end
    local checks = type(s.update_checked_by_channel) == "table"
        and s.update_checked_by_channel or nil
    local checked = checks and tonumber(checks[channel]) or nil
    -- The old shared timestamp cannot identify its channel reliably (a
    -- failed check also updated it). Start the new per-channel clock fresh.
    if now - (checked or 0) < App.UPDATE_CHECK_INTERVAL then return end
    if self._update_check_busy then return end

    local repo = Util.trim(tostring(s.update_repo or ""))
    if repo == "" then
        repo = Update.default_repo()
    end
    self._update_check_token = (self._update_check_token or 0) + 1
    local token = self._update_check_token
    self._update_check_busy = true
    local started, start_error = Update.check_bg({
        repo = repo,
        channel = channel,
    }, function(ok, res)
        if token ~= self._update_check_token then return end
        self._update_check_busy = false
        if not self._opened then return end
        if s.update_auto_check == false then return end
        local current_repo = Util.trim(tostring(s.update_repo or ""))
        if current_repo == "" then current_repo = Update.default_repo() end
        if Update.normalize_channel(s.update_channel) ~= channel or current_repo ~= repo then
            self:_schedule_update_check()
            return
        end
        -- A failed/offline attempt must not suppress the next check for a day.
        if not ok then return end
        local installed = Update.installed_build(s.installed_build)
        local comparison = installed
        if installed.channel == "unknown" then
            if type(s.unknown_build_observations) ~= "table" then
                s.unknown_build_observations = {}
            end
            local observed = s.unknown_build_observations[channel]
            if type(observed) == "table" and observed.repo == repo
                and observed.fingerprint == s.build_fingerprint and type(observed.entry) == "table" then
                comparison = observed.entry
            else
                comparison = nil
                s.unknown_build_observations[channel] = {
                    repo = repo, fingerprint = s.build_fingerprint,
                    entry = { channel = res.channel, version = res.version, commit = res.commit },
                }
            end
        end
        record_update_check(s, channel)
        record_update_entry(s, channel, {
            channel = res.channel,
            version = res.version,
            commit = res.commit,
            tag = Update.entry_tag(res),
        })
        Storage.save_settings(s)
        local prompt = comparison and Update.should_prompt(res, comparison, s)
        if not prompt then return end
        -- The release body came with the check: cache it for "What's new"
        -- (the page then shows the notes of the release that was offered).
        if res.channel == "stable" and type(res.body) == "string" then
            s.update_notes_cache = {
                channel = "stable",
                repo = repo,
                target = "new",
                title = res.name or res.tag or "",
                version = res.version,
                commit = nil,
                tag = Update.entry_tag(res),
                body = res.body,
                items = {},
                truncated = false,
                fetched_at = os.time(),
            }
            Storage.save_settings(s)
        end
        local Modals = require("ktui/modals")
        local self_ref = self
        Modals.update_prompt(Update.entry_tag(res),
            function() self_ref:_install_update(res) end,
            function()
                s.update_snooze_until = os.time() + App.UPDATE_SNOOZE
                Storage.save_settings(s)
            end,
            function()
                s.update_skip_version = Update.entry_tag(res)
                Storage.save_settings(s)
            end)
    end)
    if not started then
        self._update_check_busy = false
        -- Release notes and update checks share one network slot. A busy
        -- slot is temporary; an invalid repository is not.
        if not start_error then
            UIManager:scheduleIn(0.5, function()
                if self._opened and token == self._update_check_token then
                    self:_auto_check_updates()
                end
            end)
        end
    end
end

-- Download + install + the restart offer. Shared by the automatic prompt
-- and the manual check.
function App:_install_update(entry, on_done)
    local Modals = require("ktui/modals")
    local InfoMessage = require("ui/widget/infomessage")
    local Sheets = require("ktui/sheets")
    local Update = require("kt/update/update")
    local _ = require("gettext")
    local s = self.state.settings
    local previous_build = Update.installed_build(s.installed_build)
    local previous_identity = s.build_fingerprint
    local interrupted_scan = self._build_notice_scanning
    if interrupted_scan then
        self._build_notice_token = (self._build_notice_token or 0) + 1
        self._build_notice_scanning = false
    end
    Modals.status(_("Downloading update…"))
    UIManager:forceRePaint()
    local ok, ver = Update.install(entry)
    Modals.close_status()
    if not ok then
        if interrupted_scan and self._opened then self:_start_build_notice() end
        s.update_status = tostring(ver)
        UIManager:show(InfoMessage:new{ text = tostring(ver), timeout = 4 })
        self:refresh(true)
        if on_done then on_done(false, tostring(ver)) end
        return
    end
    local Constants = require("kt/core/constants")
    s.installed_build = {
        channel = entry.channel,
        version = entry.version or Constants.VERSION,
        commit = entry.commit,
        full_commit = entry.full_commit,
    }
    s.build_expected_install = nil
    if type(previous_identity) == "string" and previous_identity ~= "" then
        local identity = require("kt/update/build_identity").fingerprint(
            Constants.PLUGIN_DIR, nil, Storage.data_dir())
        if identity then
            local repo = type(entry.repo) == "string" and entry.repo or ""
            s.build_expected_install = {
                from_identity = previous_identity,
                to_identity = identity,
                before = previous_build,
                after = s.installed_build,
                repo = repo,
                notes = require("kt/update/notice").notes_for_transition(
                    s.update_notes_cache, previous_build, s.installed_build, repo),
            }
        end
    end
    Storage.save_settings(s)
    s.update_status = _("Up to date")
    self:_confirm_install(ver)
    if on_done then on_done(true, tostring(ver)) end
end

-- The restart offer. Over the native reader the canvas sheet would be
-- painted UNDER it (invisible), so the native dialog is used there.
function App:_confirm_install(version)
    local _ = require("gettext")
    if self.state.book_active then
        local Modals = require("ktui/modals")
        Modals.confirm(tostring(version), _("Restart now"), function()
            UIManager:restartKOReader()
        end)
        return
    end
    local Sheets = require("ktui/sheets")
    Sheets.confirm(self, {
        title = _("Update installed"),
        text = tostring(version),
        ok_label = _("Restart now"),
        on_ok = function()
            UIManager:restartKOReader()
        end,
    })
end

function App:update_channel_label()
    local _ = require("gettext")
    local Update = require("kt/update/update")
    if Update.normalize_channel(self.state.settings and self.state.settings.update_channel) == "commits" then
        return _("Commit")
    end
    return _("Stable")
end

function App:choose_update_channel()
    local _ = require("gettext")
    self:choose_setting("update_channel", _("Update channel"), {
        { label = _("Stable"), value = "stable", icon = "check" },
        { label = _("Commit"), value = "commits", icon = "bolt" },
    }, function()
        if self.state.settings.update_auto_check ~= false then
            self:_schedule_update_check()
        end
    end)
end

function App:prompt_update_repo()
    local Modals = require("ktui/modals")
    local _ = require("gettext")
    local self_ref = self
    local Update = require("kt/update/update")
    local current = Util.trim(tostring(self.state.settings.update_repo or ""))
    if current == "" then
        current = Update.default_repo()
    end
    Modals.input(_("Repository"), current,
        "owner/name", _("Save"), function(text)
        text = Util.trim(tostring(text or ""))
        self_ref.state.settings.update_repo = text
        Storage.save_settings(self_ref.state.settings)
        self_ref:refresh(true)
    end)
end

function App:check_updates_now()
    local Modals = require("ktui/modals")
    local InfoMessage = require("ui/widget/infomessage")
    local Sheets = require("ktui/sheets")
    local _ = require("gettext")
    local self_ref = self

    local s = self.state.settings
    local Update = require("kt/update/update")
    local repo = Util.trim(tostring(s.update_repo or ""))
    if repo == "" then
        repo = Update.default_repo()
    end
    Modals.status(_("Checking for updates…"))
    UIManager:forceRePaint()
    local ok, res = Update.check({
        repo = repo,
        channel = Update.normalize_channel(s.update_channel),
    })
    Modals.close_status()
    if not ok then
        self.state.update_status = tostring(res)
        UIManager:show(InfoMessage:new{ text = tostring(res), timeout = 4 })
        self:refresh(true)
        return
    end
    record_update_check(s, Update.normalize_channel(s.update_channel))
    record_update_entry(s, Update.normalize_channel(s.update_channel), {
        channel = res.channel,
        version = res.version,
        commit = res.commit,
        tag = Update.entry_tag(res),
    })
    local installed = Update.installed_build(s.installed_build)
    if not Update.is_newer(res, installed) then
        Storage.save_settings(s)
        self.state.update_status = _("Up to date")
        UIManager:show(InfoMessage:new{ text = _("Up to date"), timeout = 3 })
        self:refresh(true)
        return
    end
    local tag = res.channel == "commits" and ("commits " .. tostring(res.commit or ""))
        or ("v" .. tostring(res.version or "?"))
    self.state.update_status = tag
    -- The release body came with the check: cache it instead of asking the
    -- network a second time for the same page.
    if res.channel == "stable" and type(res.body) == "string" then
        s.update_notes_cache = {
            channel = "stable",
            repo = repo,
            target = "new",
            title = res.name or res.tag or "",
            version = res.version,
            commit = nil,
            tag = Update.entry_tag(res),
            body = res.body,
            items = {},
            truncated = false,
            fetched_at = os.time(),
        }
    end
    Storage.save_settings(s)
    Sheets.show(self, { title = _("Update available"), actions = {
        { label = _("Download & install") .. " (" .. tag .. ")", icon = "download",
          on_tap = function()
            self_ref:_install_update(res)
          end },
    } })
end

-- === Release notes ("What's new") ==========================================
-- The notes are cached in the settings: the page works offline and keeps
-- showing the notes of the version the user runs after an install.

-- The cache is stale when there is no cache at all, when it was fetched for
-- ANOTHER channel (switching Stable <-> Commit must swap the screen), or
-- when a newer update exists whose notes were never fetched (the cache
-- describes ONE tag).
function App:_notes_cache_stale(settings)
    settings = settings or self.state.settings
    local Update = require("kt/update/update")
    local cache = settings.update_notes_cache
    if type(cache) ~= "table" then return true end
    local want_channel = Update.normalize_channel(settings.update_channel)
    if tostring(cache.channel or "") ~= want_channel then return true end
    if want_channel == "commits" then
        if cache.history_version ~= 1 then return true end
        local installed = Update.installed_build(settings.installed_build)
        local anchor = installed.channel == "commits" and installed.commit or ""
        if tostring(cache.installed_commit or "") ~= tostring(anchor or "") then return true end
    end
    local entry = Update.last_entry(settings, want_channel)
    if type(entry) == "table" and type(entry.tag) == "string" and entry.tag ~= "" then
        if tostring(cache.tag or "") ~= entry.tag then return true end
    end
    return false
end

function App:show_release_notes()
    -- The page opens IMMEDIATELY (with the cached notes) and the fetch fills
    -- it in when it lands: the network must never freeze the screen.
    self:navigate("release_notes")
    if self:_notes_cache_stale() then
        self:refresh_release_notes()
    end
end

function App:refresh_release_notes()
    local Update = require("kt/update/update")
    local s = self.state.settings
    if self.state.notes_loading then return false end
    local repo = Util.trim(tostring(s.update_repo or ""))
    if repo == "" then
        repo = Update.default_repo()
    end
    local channel = Update.normalize_channel(s.update_channel)
    local installed = Update.installed_build(s.installed_build)
    local installed_sig = table.concat({
        tostring(installed.channel or ""), tostring(installed.version or ""),
        tostring(installed.commit or ""),
    }, "|")
    local self_ref = self
    self._notes_token = (self._notes_token or 0) + 1
    local token = self._notes_token
    self.state.notes_loading = true
    self.state.notes_error = false
    local function finish(ok, notes)
        if token ~= self_ref._notes_token then return end
        self_ref.state.notes_loading = false
        local current_repo = Util.trim(tostring(s.update_repo or ""))
        if current_repo == "" then current_repo = Update.default_repo() end
        local current = Update.installed_build(s.installed_build)
        local current_sig = table.concat({
            tostring(current.channel or ""), tostring(current.version or ""),
            tostring(current.commit or ""),
        }, "|")
        local matches = Update.normalize_channel(s.update_channel) == channel
            and current_repo == repo and current_sig == installed_sig
        if matches then
            if ok and type(notes) == "table" then
                notes.repo = repo
                notes.fetched_at = os.time()
                s.update_notes_cache = notes
                Storage.save_settings(s)
            else
                self_ref.state.notes_error = true
            end
        end
        self_ref:refresh(true)
        if not matches and self_ref._opened and self_ref.state.page == "release_notes" then
            UIManager:nextTick(function()
                if self_ref._opened and self_ref.state.page == "release_notes"
                    and token == self_ref._notes_token and not self_ref.state.notes_loading then
                    self_ref:refresh_release_notes()
                end
            end)
        end
    end
    local attempt
    attempt = function()
        if token ~= self_ref._notes_token then return end
        if not self_ref._opened then
            self_ref.state.notes_loading = false
            return
        end
        local started, err = Update.notes_bg({ repo = repo, channel = channel },
            installed, finish)
        if not started then
            if err then
                finish(false, err)
            else
                -- An automatic update check already owns the shared slot.
                UIManager:scheduleIn(0.5, attempt)
            end
        end
    end
    attempt()
    self:refresh(true)
    return true
end

-- === Book look (the Book-mode theme) =======================================
--
-- The look of the generated book: a theme (kt/modes/book/theme) in the settings,
-- the page that edits it (Settings > Appearance > Book appearance) and the
-- quick native dialog over the reader.
--
-- The model mirrors the chat themes: the built-in presets are read-only
-- themes, the user's themes live in a store, one of them can be the global
-- default and one can override the default for a single chat.

-- The named looks: the built-in presets (read-only) + the user's themes.
function App:find_book_theme(id)
    if type(id) ~= "string" or id == "" then return nil end
    local BookTheme = require("kt/modes/book/theme")
    if id:sub(1, 8) == "builtin:" then
        for _bi, b in ipairs(BookTheme.BUILTINS()) do
            if b.id == id then return b end
        end
        return nil
    end
    for _ti, t in ipairs(Storage.list_book_themes() or {}) do
        if t.id == id then return t end
    end
    return nil
end

-- The active theme: the per-chat override wins over the global default.
function App:active_book_theme_id()
    local per_chat = self.state.current_chat_book_theme_id
    -- An empty per-chat id means "follow the default" (it must NOT hide it).
    if type(per_chat) == "string" and per_chat ~= "" then
        return per_chat
    end
    local global = self.state.settings.book_theme_id
    if type(global) == "string" and global ~= "" then return global end
    return nil
end

function App:apply_book_theme(theme)
    local BookTheme = require("kt/modes/book/theme")
    self.state.book_theme_applied = BookTheme.normalize(theme or {})
    self:_book_look_changed()
end

-- Resolve and apply the active look (called on startup and after a change).
function App:refresh_book_theme()
    local BookTheme = require("kt/modes/book/theme")
    local id = self:active_book_theme_id()
    local entry = id and self:find_book_theme(id) or nil
    if entry then
        self:apply_book_theme(entry.theme)
    else
        -- No theme selected: the live look in the settings (or the defaults).
        self:apply_book_theme(BookTheme.from_settings(self.state.settings))
    end
end

function App:book_theme()
    local BookTheme = require("kt/modes/book/theme")
    -- The editor screen reads the look it is editing, not the live one.
    local editing = self.state.editing_book_theme_id
    if editing then
        local entry = self:find_book_theme(editing)
        if entry then return BookTheme.normalize(entry.theme) end
    end
    if self.state.book_theme_applied then
        return BookTheme.normalize(self.state.book_theme_applied)
    end
    return BookTheme.from_settings(self.state.settings)
end

-- Any change to the look asks the open book to reload: the generated HTML
-- and the per-document reader settings both change.
function App:_book_look_changed()
    local ok, Session = pcall(require, "kt/modes/book/session")
    if not ok or not Session then return end
    if not Session.is_active() then return end
    local path = self.state.current_chat_path
    if not path then return end
    pcall(function()
        Session.on_chat_changed(path, { kind = "mutation" })
    end)
end

function App:_save_book_theme(theme)
    self.state.settings.book_theme = theme
    Storage.save_settings(self.state.settings)
    self:apply_book_theme(theme)
    self:refresh(true)
end

-- Write one knob: into the theme being edited (the editor screen), into
-- the ACTIVE theme when there is one, else into the live look.
-- Pick the user's own cover art. The file is COPIED into the plugin data
-- dir: the theme stores a stable path, not a reference to the user's folder.
function App:choose_cover_image()
    local InfoMessage = require("ui/widget/infomessage")
    local Storage = require("kt/files/storage")
    local Util = require("kt/core/util")
    local _ = require("gettext")
    local self_ref = self
    self:choose_file_path(function(file_path)
        local ext = (file_path:lower():match("%.([^%.]+)$") or "")
        if ext ~= "png" and ext ~= "jpg" and ext ~= "jpeg" and ext ~= "webp" then
            UIManager:show(InfoMessage:new{
                text = _("Please select an image file (.png, .jpg, .webp)."),
                timeout = 3,
            })
            return
        end
        local dest = Storage.covers_dir() .. "/" .. Util.uuid() .. "." .. ext
        local src = io.open(file_path, "rb")
        if not src then
            UIManager:show(InfoMessage:new{ text = _("Could not read the image."), timeout = 3 })
            return
        end
        local content = src:read("*a")
        src:close()
        local out = io.open(dest, "wb")
        if not out then
            UIManager:show(InfoMessage:new{ text = _("Could not save the image."), timeout = 3 })
            return
        end
        out:write(content)
        out:close()
        self_ref:set_book_theme_key("cover_image_custom", dest)
        self_ref:set_book_theme_key("cover_image", "custom")
        self_ref:refresh(true)
    end)
end

function App:set_book_theme_key(key, value)
    local BookTheme = require("kt/modes/book/theme")
    local editing = self.state.editing_book_theme_id
    -- Defense in depth: outside the editor screen the editing id is stale
    -- (navigate clears it) - a knob changed from the quick dialog over the
    -- open book must land in the LIVE look, or the book never rebuilds.
    if editing and self.state.page ~= "settings_book_edit"
        and self.state.page ~= "settings_book_labels"
        and self.state.page ~= "settings_book_cover"
        and self.state.page ~= "appearance_book_edit" then
        editing = nil
    end
    if editing then
        local themes = Storage.list_book_themes() or {}
        for ti = 1, #themes do
            local t = themes[ti]
            if t.id == editing then
                local th = BookTheme.normalize(t.theme)
                th[key] = value
                if key ~= "preset" then th.preset = "custom" end
                t.theme = th
                Storage.save_book_themes(themes)
                if self:active_book_theme_id() == editing then
                    self:apply_book_theme(th)
                end
                self:refresh(true)
                return
            end
        end
        return
    end
    local active = self:active_book_theme_id()
    if active then
        local entry = self:find_book_theme(active)
        if entry and tostring(entry.id):sub(1, 8) ~= "builtin:" then
            local themes = Storage.list_book_themes() or {}
            for ti = 1, #themes do
                local t = themes[ti]
                if t.id == active then
                    local th = BookTheme.normalize(t.theme)
                    th[key] = value
                    if key ~= "preset" then th.preset = "custom" end
                    t.theme = th
                    Storage.save_book_themes(themes)
                    self:apply_book_theme(th)
                    self:refresh(true)
                    return
                end
            end
        end
        -- Keep built-ins immutable: fork the selected look and retain its scope.
        if entry and tostring(entry.id):sub(1, 8) == "builtin:" then
            local copy_id = self:duplicate_book_theme(active)
            if not copy_id then return end
            if self.state.current_chat_book_theme_id
                and self.state.current_chat_book_theme_id ~= "" then
                self:set_chat_book_theme(copy_id)
            else
                self:apply_book_theme_id(copy_id)
            end
            self:set_book_theme_key(key, value)
            return
        end
    end
    local theme = BookTheme.from_settings(self.state.settings)
    theme[key] = value
    if key ~= "preset" then theme.preset = "custom" end
    self:_save_book_theme(BookTheme.normalize(theme))
end

-- Apply a named look (the launcher/manager action).
function App:apply_book_theme_id(id)
    local entry = self:find_book_theme(id)
    if not entry then return false end
    -- Applying a look IS the global default (the chat themes work the same
    -- way): the choice survives a restart.
    self.state.settings.book_theme_id = id
    Storage.save_settings(self.state.settings)
    self:refresh_book_theme()
    self:refresh(true)
    return true
end

function App:apply_book_preset(id)
    local BookTheme = require("kt/modes/book/theme")
    for _pi, preset in ipairs(BookTheme.PRESETS()) do
        if preset.id == id then
            local theme = BookTheme.normalize(preset.theme)
            theme.preset = id
            self:_save_book_theme(theme)
            return true
        end
    end
    return false
end

-- The per-chat override (the chat header carries it).
function App:set_chat_book_theme(theme_id)
    self.state.current_chat_book_theme_id = theme_id
    local path = self.state.current_chat_path
    if path then
        local chat_data = Storage.load_chat(path)
        if chat_data and chat_data.header and chat_data.header.chat_metadata then
            chat_data.header.chat_metadata.book_theme_id = (theme_id ~= "" and theme_id) or nil
            Storage.save_chat(path, chat_data.header, chat_data.messages)
        end
    end
    self:refresh_book_theme()
    self:refresh(true)
end

-- === Appearance: scope-aware hub (the redesign) ==========================
-- A look is edited in an explicit scope: "chat" (this conversation) or
-- "global" (every conversation without an override). Adjusting a chat that
-- still follows the default forks the effective look into a chat-owned
-- copy on the first open, so "adjust" never silently changes every chat.

local function appearance_theme_name(self, kind, id)
    if type(id) ~= "string" or id == "" then return nil end
    if kind == "book" then
        local ok, entry = pcall(function() return self:find_book_theme(id) end)
        return (ok and entry and entry.name) or nil
    end
    local ok, _theme, name = pcall(function() return self:find_chat_theme(id) end)
    return (ok and name) or nil
end

function App:_chat_scope_look(scope)
    local ChatTheme = require("ktui/chat_theme")
    if scope ~= "global" then
        return ChatTheme.normalize(self:chat_look())
    end
    local gid = self.state.settings.bubble_theme_id
    if type(gid) == "string" and gid ~= "" then
        local t = self:find_chat_theme(gid)
        if t then return ChatTheme.normalize(t) end
    end
    return ChatTheme.normalize({})
end

function App:_fork_chat_look(scope)
    local ChatTheme = require("ktui/chat_theme")
    local Util = require("kt/core/util")
    local _ = require("gettext")
    local look = self:_chat_scope_look(scope)
    local name = (look.name ~= "" and look.name) or _("My theme")
    look.name = name .. " " .. _("(copy)")
    look.format = ChatTheme.DEFAULTS.format
    look.version = ChatTheme.DEFAULTS.version
    local themes = Storage.list_chat_themes() or {}
    local id = Util.uuid()
    themes[#themes + 1] = { id = id, name = look.name, theme = look }
    Storage.save_chat_themes(themes)
    if scope == "chat" then
        self:set_chat_bubble_theme(id)
    else
        self.state.settings.bubble_theme_id = id
        Storage.save_settings(self.state.settings)
        self:refresh_bubble_theme()
        self:refresh(true)
    end
    return id
end

function App:_book_scope_look(scope)
    local BookTheme = require("kt/modes/book/theme")
    if scope ~= "global" then
        return BookTheme.normalize(self:book_theme())
    end
    local gid = self.state.settings.book_theme_id
    if type(gid) == "string" and gid ~= "" then
        local entry = self:find_book_theme(gid)
        if entry then return BookTheme.normalize(entry.theme) end
    end
    return BookTheme.from_settings(self.state.settings)
end

function App:_fork_book_look(scope)
    local BookTheme = require("kt/modes/book/theme")
    local Util = require("kt/core/util")
    local _ = require("gettext")
    local look = self:_book_scope_look(scope)
    local name = (look.name ~= "" and look.name) or _("My book look")
    look.name = name .. " " .. _("(copy)")
    local id = Util.uuid()
    local themes = Storage.list_book_themes() or {}
    themes[#themes + 1] = { id = id, name = look.name, theme = look }
    Storage.save_book_themes(themes)
    if scope == "chat" then
        self:set_chat_book_theme(id)
    else
        self.state.settings.book_theme_id = id
        Storage.save_settings(self.state.settings)
        self:refresh_book_theme()
        self:refresh(true)
    end
    return id
end

-- What the hub shows: the look in effect and where it came from.
function App:appearance_summary(kind)
    local _ = require("gettext")
    if kind == "book" then
        local override = self.state.current_chat_book_theme_id
        local has_chat = type(override) == "string" and override ~= ""
        local gid = self.state.settings.book_theme_id
        local id = has_chat and override
            or ((type(gid) == "string" and gid ~= "") and gid or nil)
        return {
            name = appearance_theme_name(self, "book", id) or _("Default look"),
            scope = has_chat and "chat" or "global",
        }
    end
    local override = self.state.current_chat_bubble_theme_id
    local has_chat = type(override) == "string" and override ~= ""
    local id = self:active_bubble_theme_id()
    return {
        name = appearance_theme_name(self, "chat", id) or _("Default look"),
        scope = has_chat and "chat" or "global",
    }
end

-- Open the Essential editor in the requested scope. A look that cannot be
-- edited (builtin or "follow the default") is forked first: the editor always
-- writes to a user look, never to code.
function App:appearance_open_editor(kind, scope)
    local has_chat = self.state.current_chat_path ~= nil
    scope = scope or (has_chat and "chat" or "global")
    if scope == "chat" and not has_chat then scope = "global" end
    if kind == "book" then
        local id
        if scope == "chat" then
            id = self.state.current_chat_book_theme_id
            if not id or id == "" or tostring(id):sub(1, 8) == "builtin:" then
                id = self:_fork_book_look("chat")
            end
        else
            id = self.state.settings.book_theme_id
            if not id or id == "" or tostring(id):sub(1, 8) == "builtin:" then
                id = self:_fork_book_look("global")
            end
        end
        if not id then return end
        self:navigate("appearance_book_edit", {
            editing_book_theme_id = id, appearance_scope = scope,
        })
        return
    end
    local id
    if scope == "chat" then
        id = self.state.current_chat_bubble_theme_id
        if not id or id == "" or tostring(id):sub(1, 8) == "builtin:" then
            id = self:_fork_chat_look("chat")
        end
    else
        id = self.state.settings.bubble_theme_id
        if not id or id == "" or tostring(id):sub(1, 8) == "builtin:" then
            id = self:_fork_chat_look("global")
        end
    end
    if not id then return end
    self:navigate("appearance_chat_edit", {
        editing_theme_id = id, appearance_scope = scope,
    })
end

-- Apply a named look in a scope (the chooser rows).
function App:appearance_apply(kind, id, scope)
    scope = scope or "chat"
    if kind == "book" then
        if scope == "chat" then
            self:set_chat_book_theme(id)
        else
            self:apply_book_theme_id(id)
        end
        return true
    end
    if scope == "chat" then
        self:set_chat_bubble_theme(id)
    else
        self:save_setting("bubble_theme_id", id)
        self:refresh_bubble_theme()
        self:refresh(true)
    end
    return true
end

function App:appearance_follow_default(kind)
    if kind == "book" then
        self:set_chat_book_theme("")
    else
        self:set_chat_bubble_theme("")
    end
end

-- "New theme": fork the current scope look and open it in the editor. The
-- copy is already bound to the scope, so the next knob change is not lost.
function App:appearance_new(kind, scope)
    if kind == "book" then
        self:_fork_book_look(scope)
    else
        self:_fork_chat_look(scope)
    end
    self:appearance_open_editor(kind, scope)
end

-- Reset the edited look to the schema defaults (the whole look; per-knob
-- resets go through appearance_reset_key). Book labels are content, not
-- appearance, so they survive.
function App:appearance_reset(kind)
    local _ = require("gettext")
    if kind == "book" then
        local BookTheme = require("kt/modes/book/theme")
        local id = self.state.editing_book_theme_id
        if not id then return false end
        local themes = Storage.list_book_themes() or {}
        for ti = 1, #themes do
            if themes[ti].id == id then
                local fresh = BookTheme.normalize({})
                fresh.name = themes[ti].name
                fresh.labels = BookTheme.normalize(themes[ti].theme).labels
                fresh.preset = "default"
                themes[ti].theme = fresh
                Storage.save_book_themes(themes)
                if self:active_book_theme_id() == id then
                    self:apply_book_theme(fresh)
                end
                self:refresh(true)
                return true
            end
        end
        return false
    end
    local ChatTheme = require("ktui/chat_theme")
    local id = self.state.editing_theme_id
    if not id then return false end
    local themes = Storage.list_chat_themes() or {}
    for ti = 1, #themes do
        if themes[ti].id == id then
            local fresh = ChatTheme.normalize({})
            fresh.name = themes[ti].name
            themes[ti].theme = fresh
            Storage.save_chat_themes(themes)
            if self:active_bubble_theme_id() == id then
                self:apply_bubble_theme(fresh)
            end
            self:refresh(true)
            return true
        end
    end
    return false
end

-- One knob back to the schema default (the picker's reset row).
function App:appearance_reset_key(kind, key)
    if kind == "book" then
        local BookTheme = require("kt/modes/book/theme")
        self:set_book_theme_key(key, BookTheme.DEFAULTS[key])
        return
    end
    local ChatTheme = require("ktui/chat_theme")
    local ckey = key:match("^colors%.(%w+)$")
    if ckey then
        self:edit_chat_theme_key(key, ChatTheme.DEFAULTS.colors[ckey])
    else
        self:edit_chat_theme_key(key, ChatTheme.DEFAULTS[key])
    end
    self:refresh(true)
end

function App:rename_book_theme(id, name)
    name = tostring(name or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if name == "" then return end
    local themes = Storage.list_book_themes() or {}
    for _ti, t in ipairs(themes) do
        if t.id == id then
            t.name = name
            if type(t.theme) == "table" then t.theme.name = name end
        end
    end
    Storage.save_book_themes(themes)
    self:refresh(true)
end

-- Returns the copy's id; nil when the source id is unknown.
function App:duplicate_book_theme(id)
    local entry = self:find_book_theme(id)
    if not entry then return nil end
    local _ = require("gettext")
    local copy_label = _("(copy)")
    local BookTheme = require("kt/modes/book/theme")
    local themes = Storage.list_book_themes() or {}
    local copy = BookTheme.normalize(entry.theme)
    copy.name = (entry.name or "?") .. " " .. copy_label
    local copy_id = Util.uuid()
    themes[#themes + 1] = { id = copy_id, name = copy.name, theme = copy }
    Storage.save_book_themes(themes)
    return copy_id
end

function App:delete_book_theme(id)
    -- Built-ins are code, not data: they can only be duplicated.
    if tostring(id):sub(1, 8) == "builtin:" then return end
    local themes = Storage.list_book_themes() or {}
    local out = {}
    for _ti, t in ipairs(themes) do
        if t.id ~= id then table.insert(out, t) end
    end
    Storage.save_book_themes(out)
    if self.state.settings.book_theme_id == id then
        self.state.settings.book_theme_id = ""
        Storage.save_settings(self.state.settings)
    end
    if self.state.current_chat_book_theme_id == id then
        self:set_chat_book_theme("")
    end
    self:refresh_book_theme()
    self:refresh(true)
end

-- Import a book look .json (our own format: the full schema).
function App:import_book_theme()
    local _ = require("gettext")
    local self_ref = self
    self:choose_file_path(function(file_path)
        if not tostring(file_path):lower():match("%.json$") then
            UIManager:show(InfoMessage:new{
                text = _("Please select a .json theme file."), timeout = 2 })
            return
        end
        local ok, data = pcall(function()
            local f = io.open(file_path, "r")
            if not f then return nil end
            local content = f:read("*a")
            f:close()
            return require("json").decode(content)
        end)
        if not ok or type(data) ~= "table" then
            UIManager:show(InfoMessage:new{
                text = _("Import failed: invalid theme file."), timeout = 3 })
            return
        end
        local BookTheme = require("kt/modes/book/theme")
        local theme = BookTheme.normalize(type(data.theme) == "table" and data.theme or data)
        if theme.name == "" then
            theme.name = tostring(file_path):match("([^/\\]+)%.json$") or ""
        end
        if theme.name == "" then
            UIManager:show(InfoMessage:new{
                text = _("Import failed: invalid theme file."), timeout = 3 })
            return
        end
        local themes = Storage.list_book_themes() or {}
        themes[#themes + 1] = { id = Util.uuid(), name = theme.name, theme = theme }
        Storage.save_book_themes(themes)
        self_ref:refresh(true)
        UIManager:show(InfoMessage:new{
            text = _("Theme imported!") .. " (" .. theme.name .. ")", timeout = 2 })
    end)
end

-- Export one book look as a .json (our own format: the full schema).
function App:export_book_theme(id)
    local _ = require("gettext")
    local entry = self:find_book_theme(id)
    if not entry then
        UIManager:show(InfoMessage:new{ text = _("Theme not found."), timeout = 2 })
        return
    end
    local BookTheme = require("kt/modes/book/theme")
    local theme = BookTheme.normalize(entry.theme)
    theme.name = entry.name or theme.name
    local fname = (Util.safe_filename(entry.name or "book-look")) .. ".json"
    self:choose_export_dir(function(dir)
        local okr, res = pcall(function()
            local f = io.open(dir .. "/" .. fname, "w")
            if not f then return nil end
            f:write(require("json").encode({
                format = BookTheme.DEFAULTS.format,
                version = BookTheme.DEFAULTS.version,
                name = theme.name,
                theme = theme,
            }))
            f:close()
            return dir .. "/" .. fname
        end)
        if okr and res then
            UIManager:show(InfoMessage:new{
                text = _("Theme exported to ") .. res, timeout = 3 })
        else
            UIManager:show(InfoMessage:new{
                text = _("Export failed.") .. " " .. tostring(res), timeout = 3 })
        end
    end)
end

-- The global default look (Appearance > Book appearance > Default look).
function App:choose_default_book_theme()
    local Sheets = require("ktui/sheets")
    local _ = require("gettext")
    local self_ref = self
    local current = self.state.settings.book_theme_id or ""
    local actions = {
        { label = _("Current look"), checked = current == "",
          on_tap = function()
              self_ref:save_setting("book_theme_id", "")
              self_ref:refresh_book_theme()
              self_ref:refresh(true)
          end },
    }
    local BookTheme = require("kt/modes/book/theme")
    for _bi, b in ipairs(BookTheme.BUILTINS()) do
        actions[#actions + 1] = {
            label = b.name, checked = (current == b.id),
            on_tap = function()
                self_ref:save_setting("book_theme_id", b.id)
                self_ref:refresh_book_theme()
                self_ref:refresh(true)
            end,
        }
    end
    for _ti, t in ipairs(Storage.list_book_themes() or {}) do
        actions[#actions + 1] = {
            label = t.name or "?", checked = (current == t.id),
            on_tap = function()
                self_ref:save_setting("book_theme_id", t.id)
                self_ref:refresh_book_theme()
                self_ref:refresh(true)
            end,
        }
    end
    Sheets.show(self, { title = _("Book look"), actions = actions })
end

-- A new user look, seeded with the current one, opened in the editor.
function App:create_book_theme()
    local BookTheme = require("kt/modes/book/theme")
    local _ = require("gettext")
    local look = BookTheme.normalize(self:book_theme())
    look.name = _("My book look")
    local themes = Storage.list_book_themes() or {}
    local exists = {}
    for ti = 1, #themes do exists[themes[ti].name] = true end
    if exists[look.name] then
        look.name = look.name .. " " .. tostring(#themes + 1)
    end
    local id = Util.uuid()
    themes[#themes + 1] = { id = id, name = look.name, theme = look }
    Storage.save_book_themes(themes)
    self:navigate("settings_book_edit", { editing_book_theme_id = id })
end

function App:set_book_label(key, value)
    local theme = self:book_theme()
    local labels = {}
    for k, v in pairs(theme.labels or {}) do labels[k] = v end
    if value == nil or value == "" then
        labels[key] = nil
    else
        labels[key] = tostring(value):sub(1, 120)
    end
    self:set_book_theme_key("labels", labels)
end

function App:reset_book_labels()
    self:set_book_theme_key("labels", {})
end

-- Back to the default preset, but the user's labels are KEPT (the reset
-- dialog promises it).
function App:reset_book_look()
    local BookTheme = require("kt/modes/book/theme")
    local current = (self.state.editing_book_theme_id or self:active_book_theme_id())
        and self:book_theme() or BookTheme.from_settings(self.state.settings)
    for _pi, preset in ipairs(BookTheme.PRESETS()) do
        if preset.id == "default" then
            local theme = BookTheme.normalize(preset.theme)
            theme.labels = current.labels
            theme.preset = "default"
            for key, value in pairs(theme) do
                if key ~= "preset" and key ~= "name" then self:set_book_theme_key(key, value) end
            end
            self:set_book_theme_key("preset", "default")
            return true
        end
    end
    return false
end

-- The actions of a user look (the same set as the chat themes).
function App:show_book_theme_actions(entry)
    local Sheets = require("ktui/sheets")
    local Modals = require("ktui/modals")
    local _ = require("gettext")
    local self_ref = self
    local id = entry.id
    local is_default = (self.state.settings.book_theme_id == id)
    local actions = {}
    actions[#actions + 1] = {
        label = _("Edit"), icon = "edit",
        on_tap = function()
            self_ref:navigate("settings_book_edit", { editing_book_theme_id = id })
        end,
    }
    if self.state.in_chat_context == true then
        actions[#actions + 1] = {
            label = _("Apply to this chat"), icon = "check",
            on_tap = function()
                self_ref:set_chat_book_theme(id)
                self_ref:navigate("settings_book")
            end,
        }
    end
    actions[#actions + 1] = {
        label = is_default and _("Unset default") or _("Set as default"),
        icon = "star",
        on_tap = function()
            self_ref:save_setting("book_theme_id", is_default and "" or id)
            self_ref:refresh_book_theme()
            self_ref:refresh(true)
        end,
    }
    actions[#actions + 1] = {
        label = _("Rename"), icon = "edit",
        on_tap = function()
            Modals.input(_("Theme name"), entry.name or "", _("Theme name"), _("Save"),
                function(text) self_ref:rename_book_theme(id, text) end)
        end,
    }
    actions[#actions + 1] = {
        label = _("Duplicate"), icon = "copy",
        on_tap = function()
            local copy_id = self_ref:duplicate_book_theme(id)
            if copy_id then
                self_ref:navigate("settings_book_edit", { editing_book_theme_id = copy_id })
            end
        end,
    }
    actions[#actions + 1] = {
        label = _("Export theme"), icon = "upload",
        on_tap = function() self_ref:export_book_theme(id) end,
    }
    actions[#actions + 1] = {
        label = _("Delete"), icon = "trash", danger = true,
        on_tap = function()
            Sheets.confirm(self_ref, {
                title = _("Delete theme"),
                text = _("Delete this theme permanently?"),
                ok_label = _("Delete"), danger = true,
                on_ok = function() self_ref:delete_book_theme(id) end,
            })
        end,
    }
    Sheets.show(self, { title = entry.name or _("Theme"), actions = actions })
end

-- The actions of a built-in look (read-only: apply or duplicate).
function App:show_book_builtin_actions(builtin)
    local Sheets = require("ktui/sheets")
    local _ = require("gettext")
    local self_ref = self
    local id = builtin.id
    local actions = {
        {
            label = _("Apply"), icon = "check",
            on_tap = function()
                self_ref:apply_book_theme_id(id)
                self_ref:navigate("settings_book")
            end,
        },
        {
            label = _("Duplicate"), icon = "copy",
            on_tap = function()
                local copy_id = self_ref:duplicate_book_theme(id)
                if copy_id then
                    self_ref:navigate("settings_book_edit", { editing_book_theme_id = copy_id })
                end
            end,
        },
        {
            label = _("Export theme"), icon = "upload",
            on_tap = function() self_ref:export_book_theme(id) end,
        },
    }
    Sheets.show(self, { title = builtin.name or _("Theme"), actions = actions })
end

-- The installed fonts, by NAME: the reader's per-document "font_face" is the
-- font name, not the file path. FontList.fontinfo is a DICT (path -> the
-- faces of that file), so it must be walked with pairs().
function App:list_book_fonts()
    local out = {}
    local ok, FontList = pcall(require, "fontlist")
    if not ok or not FontList or type(FontList.fontinfo) ~= "table" then
        return out
    end
    for path, faces in pairs(FontList.fontinfo) do
        if type(faces) == "table" then
            for _fi, face in ipairs(faces) do
                if type(face) == "table" and type(face.name) == "string"
                    and face.name ~= "" then
                    out[#out + 1] = {
                        name = face.name,
                        path = tostring(face.path or path or ""),
                    }
                end
            end
        end
    end
    table.sort(out, function(a, b) return a.name < b.name end)
    return out
end

function App:choose_book_font()
    local Sheets = require("ktui/sheets")
    local _ = require("gettext")
    local self_ref = self
    local current = self:book_theme().font_face
    local actions = {
        { label = _("Follow the reader"), checked = current == "",
          on_tap = function()
              self_ref:set_book_theme_key("font_face", "")
          end },
    }
    for _, font in ipairs(self:list_book_fonts()) do
        actions[#actions + 1] = {
            label = font.name,
            checked = current == font.name,
            on_tap = function()
                self_ref:set_book_theme_key("font_face", font.name)
            end,
        }
    end
    Sheets.show(self, { title = _("Book font"), actions = actions })
end

function App:prompt_book_custom_css()
    local Modals = require("ktui/modals")
    local _ = require("gettext")
    local self_ref = self
    Modals.input(_("Custom CSS"), self:book_theme().custom_css or "",
        _("e.g. p { margin: 0 0 4px 0; }"), _("Save"), function(text)
            self_ref:set_book_theme_key("custom_css", text)
        end, function()
            self_ref:set_book_theme_key("custom_css", "")
        end, true)
end

-- === Storage: usage, backup export/import, data folder ===========================
-- Memoized per data root; refresh_storage() forces a recount.

function App:get_storage_info()
    local Storage = require("kt/files/storage")
    local root = Storage.data_dir()
    if not self.state.storage_info or self.state.storage_root ~= root then
        local cats = Storage.disk_usage()
        local total = 0
        for _, c in ipairs(cats) do
            total = total + (c.bytes or 0)
        end
        self.state.storage_info = { root = root, total = total, cats = cats }
        self.state.storage_root = root
    end
    return self.state.storage_info
end

function App:refresh_storage()
    self.state.storage_info = nil
    self.state.storage_root = nil
    self:refresh(true)
end

function App:choose_import_file(on_pick)
    local file_chooser = new_path_chooser{
        select_directory = false,
        select_file = true,
        path = "/home",
        onConfirm = function(file)
            if file and file ~= "" and on_pick then on_pick(file) end
        end,
    }
    UIManager:show(file_chooser)
end

function App:export_backup()
    local Modals = require("ktui/modals")
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("gettext")
    local self_ref = self
    self:choose_export_dir(function(dir)
        Modals.status(_("Exporting backup…"))
        UIManager:forceRePaint()
        local Backup = require("kt/files/backup")
        local Storage = require("kt/files/storage")
        local root = Storage.data_dir()
        local files = Backup.collect_files(root)
        local entries = {}
        for _, rel in ipairs(files) do
            if rel:sub(-1) == "/" then
                entries[#entries + 1] = { name = rel }
            else
                entries[#entries + 1] = { name = rel, path = root .. "/" .. rel }
            end
        end
        local file_count = 0
        for _, rel in ipairs(files) do
            if rel:sub(-1) ~= "/" then file_count = file_count + 1 end
        end
        entries[#entries + 1] = { name = Backup.MANIFEST_NAME, data = Backup.manifest(file_count) }
        local zip = dir .. "/kotavern-backup-" .. os.date("%Y-%m-%d-%H%M") .. ".zip"
        local ok, err = Backup.zip_write(zip, entries)
        Modals.close_status()
        if not ok then
            UIManager:show(InfoMessage:new{
                text = _("Export failed: ") .. tostring(err), timeout = 4 })
        else
            UIManager:show(InfoMessage:new{
                text = _("Backup complete") .. "\n" .. zip, timeout = 4 })
        end
        self_ref:refresh(true)
    end)
end

function App:import_backup()
    local Modals = require("ktui/modals")
    local InfoMessage = require("ui/widget/infomessage")
    local Sheets = require("ktui/sheets")
    local _ = require("gettext")
    local self_ref = self
    self:choose_import_file(function(path)
        if not path:lower():match("%.zip$") then
            UIManager:show(InfoMessage:new{
                text = _("Invalid backup file."), timeout = 3 })
            return
        end
        Modals.status(_("Importing backup…"))
        UIManager:forceRePaint()
        local Backup = require("kt/files/backup")
        local Storage = require("kt/files/storage")
        local root = Storage.data_dir()
        local parent = root:match("^(.*)/[^/]+$") or root
        local stage = parent .. "/.kotavern-restore-stage"
        os.execute("rm -rf '" .. stage:gsub("'", "'\"'\"'") .. "'")
        local ok, err = Backup.restore_zip(path, stage)
        local manifest = ok and Backup.read_manifest(stage) or nil
        Modals.close_status()
        if not ok or not manifest then
            os.execute("rm -rf '" .. stage:gsub("'", "'\"'\"'") .. "'")
            UIManager:show(InfoMessage:new{
                text = _("Invalid backup file."), timeout = 3 })
            return
        end
        Sheets.confirm(self_ref, {
            title = _("Import backup"),
            text = _("Replace all current data with this backup?"),
            ok_label = _("Import backup"),
            danger = true,
            on_ok = function()
                local backup_dir = parent .. "/kotavern.backup"
                os.execute("rm -rf '" .. backup_dir:gsub("'", "'\"'\"'") .. "'")
                if not os.rename(root, backup_dir) then
                    UIManager:show(InfoMessage:new{
                        text = _("Operation failed: ") .. root, timeout = 4 })
                    return
                end
                if not os.rename(stage, root) then
                    os.rename(backup_dir, root)
                    UIManager:show(InfoMessage:new{
                        text = _("Operation failed: ") .. root, timeout = 4 })
                    return
                end
                Sheets.confirm(self_ref, {
                    title = _("Restore complete"),
                    text = tostring(manifest.version or ""),
                    ok_label = _("Restart now"),
                    on_ok = function()
                        UIManager:restartKOReader()
                    end,
                })
            end,
        })
    end)
end

function App:move_data_root()
    local Modals = require("ktui/modals")
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("gettext")
    local self_ref = self
    self:choose_export_dir(function(dir)
        Modals.status(_("Moving data…"))
        UIManager:forceRePaint()
        local Storage = require("kt/files/storage")
        local ok, err = Storage.migrate_data_root(dir)
        Modals.close_status()
        if not ok then
            local msg = _("Invalid folder.")
            if err == "same" then
                msg = _("Already using this folder.")
            elseif err == "copy" then
                msg = _("Operation failed: ") .. dir
            end
            UIManager:show(InfoMessage:new{ text = msg, timeout = 4 })
            return
        end
        self_ref.state.storage_info = nil
        self_ref.state.storage_root = nil
        local Sheets = require("ktui/sheets")
        Sheets.confirm(self_ref, {
            title = _("Data folder"),
            text = dir,
            ok_label = _("Restart now"),
            on_ok = function()
                UIManager:restartKOReader()
            end,
        })
        self_ref:refresh(true)
    end)
end

-- === Navigation Shortcuts ===

function App:show_dashboard()
    require("ktui/gifanim").stop_all(self)
    self.state.page = "dashboard"
    self.state.history = {}
    self:_reset_page_scroll("dashboard")
    self:refresh_characters()
    self:refresh_chats_index()
    self:refresh(true)
end

function App:show_chats()
    self:refresh_chats_index()
    -- Mark everything as seen for the nav badge (chats_unseen_count).
    self.state.settings.last_seen_chats = os.time()
    Storage.save_settings(self.state.settings)
    self:navigate("chats")
end

-- Debug Mode gate: triple-tapping "Installed" on Updates arms debug mode.
function App:show_settings()
    self:navigate("settings")
end

function App:show_connections()
    self:navigate("connections")
end

return App
