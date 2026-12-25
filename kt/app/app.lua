-- KOTavern App Controller
-- Singleton (managed by Launcher). Owns the AppView and global app state.

local UIManager = require("ui/uimanager")
local Device = require("device")
local Event = require("ui/event")
local Geom = require("ui/geometry")
local InfoMessage = require("ui/widget/infomessage")
local _ = require("kt/core/i18n").t
-- Marks a string kept in a table; the screen translates it when it paints.
local function N_(msgid) return msgid end

local AppView = require("ktui/app_view")
local Storage = require("kt/files/storage")
local Repo = require("kt/files/chat_repo")
local Events = require("kt/platform/events")
local Extensions = require("kt/platform/extensions")
local ChatSession = require("kt/domain/chat_session")
local ExtSessions = require("kt/platform/ext_sessions")
local Generation = require("kt/domain/generation")
local Modes = require("kt/modes/registry")
local I18n = require("kt/core/i18n")
local Constants = require("kt/core/constants")
local Util = require("kt/core/util")
local Groups = require("kt/app/groups")
local Notify = require("ktui/notify")

local App = {}


local SETTINGS_DEFAULTS = {
    theme = "light",
    base_font_size = 22,
    density = "normal",        -- compact | normal | spacious (whole-UI metric)
    -- Debug Mode (hidden until triple-tapping "Installed" on the Updates
    -- page; experimental features, CSS sandbox). Not exposed in pickers.
    debug_mode = false,
    experimental_lua_themes = false,
    lua_list_theme = "",
    lua_book_theme = "",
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
    dashboard_view = "list",   -- list | grid
    dashboard_sort = "name_asc",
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
    impersonation_ask_guidance = true,
    impersonation_initial_alternatives = 1,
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

    -- Load persisted settings (theme, font size, backend, etc.)
    o:load_settings()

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
    I18n.set_language(s.plugin_lang)
    self:apply_settings()
    -- Extensions load after the settings overlay: they read their knobs from
    -- extension_settings.<id> and must see the final values.
    self:load_extensions()
end

local function copy_vars(from)
    local out = {}
    for k, v in pairs(type(from) == "table" and from or {}) do out[k] = v end
    return out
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
    local _ = require("kt/core/i18n").t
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
        local _ = require("kt/core/i18n").t
        themes[#themes + 1] = { id = id, name = theme.name or _("My book look"), theme = theme }
        Storage.save_book_themes(themes)
        s.book_theme_id = id
    end
    Storage.save_settings(s)
end

function App:_active_persona()
    if self.state.extension_session then return nil end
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

function App:_active_persona_name(no_fallback)
    local p = self:_active_persona()
    if p then
        local name = p.name or p.display_name or ""
        if name ~= "" then
            return name
        end
    end
    if not no_fallback then return "You" end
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

function App:choose_setting(key, title, options, on_change, effective_value)
    local Sheets = require("ktui/sheets")
    local _ = require("kt/core/i18n").t
    local current = effective_value
    if current == nil then current = self.state.settings[key] end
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
    return I18n.get_lang()
end

function App:apply_language(lang)
    I18n.set_language(lang)
    -- Full text swap everywhere: a real flash reads as intentional here.
    self:refresh_flash()
end

function App:choose_language()
    local Sheets = require("ktui/sheets")
    local _ = require("kt/core/i18n").t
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
              self_ref:apply_language(nil)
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
    local _ = require("kt/core/i18n").t
    local self_ref = self
    self:choose_file_path(function(file_path)
        local ext = tostring(file_path):lower():match("%.(%w+)$") or ""
        if ext ~= "ttf" and ext ~= "otf" and ext ~= "ttc" then
            Notify.toast(_("Please select a .ttf or .otf font file."), "notice")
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
            Notify.toast(_("Could not copy the font file.") .. " (" .. tostring(cerr) .. ")", "problem")
            return
        end
        pcall(function()
            local FontList = require("fontlist")
            table.insert(FontList.fontlist, dest)
        end)
        self_ref:edit_chat_theme_key("font_file", dest)
        self_ref.state.chat_font_cache = nil
        self_ref:refresh(true)
        Notify.toast(_("Font installed") .. ": " .. fname, "done")
    end)
end

function App:choose_chat_font()
    local Sheets = require("ktui/sheets")
    local _ = require("kt/core/i18n").t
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
    local _ = require("kt/core/i18n").t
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
    local _ = require("kt/core/i18n").t
    local inherited = Theme.get_base_font_size()
    local size = self:chat_look().font_size
    local function set_size(value)
        self:edit_chat_theme_key("font_size", value)
        self:refresh(true)
    end
    UIManager:show(SpinWidget:new{
        title_text = _("Chat font size"),
        info_text = _("Application") .. ": " .. inherited,
        value = size > 0 and size or inherited,
        value_min = 1,
        value_max = math.max(Theme.MAX_BASE_FONT_SIZE, size),
        value_step = 1,
        value_hold_step = 2,
        extra_text = _("Use app font size"),
        extra_callback = function() set_size(0) end,
        callback = function(spin) set_size(spin.value) end,
    })
end

function App:prompt_base_font_size()
    local SpinWidget = require("ui/widget/spinwidget")
    local Theme = require("ktui/theme")
    local _ = require("kt/core/i18n").t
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
    local _ = require("kt/core/i18n").t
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
    local _ = require("kt/core/i18n").t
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

-- A small number moved by one step, kept inside its range (the - and + of a
-- settings row). `default` is what an unset value counts as.
function App:step_setting(key, delta, min, max, default)
    local current = tonumber(self.state.settings[key])
    if current == nil then current = default end
    local value = math.max(min, math.min(max, current + delta))
    -- Float steps (0.05 s) must not drift: 0.3 + 0.05 + 0.05 ... stays on the grid.
    value = math.floor(value * 1000 + 0.5) / 1000
    self:save_setting(key, value)
    self:refresh(true)
    return value
end

function App:prompt_chunk_interval()
    local SpinWidget = require("ui/widget/spinwidget")
    local _ = require("kt/core/i18n").t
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
    local _ = require("kt/core/i18n").t
    Notify.toast(_("Debug Mode activated"), "done")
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
        local _ = require("kt/core/i18n").t
        Notify.toast(_("Debug Mode disabled"), "done")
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
    local _ = require("kt/core/i18n").t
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
            Notify.toast(_("html_sandbox.html reset (backup kept)"), "done")
            self:navigate("html_test")
        else
            Notify.toast(_("Could not write html_sandbox.html"), "problem")
        end
        return
    end
    local ok, errcode = KtHTML.install_sandbox()
    if ok then
        Notify.toast(_("html_sandbox.html created in themes/pages/"), "done")
        self:navigate("html_test")
    elseif errcode == "exists" then
        Notify.toast(_("html_sandbox.html already exists"), "notice")
    else
        Notify.toast(_("Could not write html_sandbox.html"), "problem")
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
        local _ = require("kt/core/i18n").t
        Notify.toast(_("Screenshot saved"), "done")
    else
        local InfoMessage = require("ui/widget/infomessage")
        Notify.toast(_("Could not save the screenshot"), "problem")
    end
end

-- Stream repaint pacing labels (settings.stream_refresh, e-ink flicker).
function App:stream_refresh_label()
    local _ = require("kt/core/i18n").t
    local mode = self.state.settings and self.state.settings.stream_refresh
    if mode == "live" then
        return _("Live")
    elseif mode == "still" then
        return _("Still")
    end
    return _("Calm")
end

function App:choose_stream_refresh()
    local _ = require("kt/core/i18n").t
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
        Notify.problem{
            what = _("Could not save: ") .. tostring(path) .. "\n" .. tostring(err),
            kept = _("The previous version of the file is unchanged."),
            next_step = _("Check the free space on the device and try again."),
        }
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
    self:_diag_begin()
    require("kt/platform/diag").mark("app:open")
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

local function appearance_page(page)
    return page == "settings_appearance" or (type(page) == "string"
        and page:sub(1, 11) == "appearance_")
end

local function draft_page(page)
    return page == "appearance_chat_edit" or page == "appearance_book_edit"
end

local function clear_appearance_previews(app)
    local appearance = package.loaded["ktui/screens/appearance"]
    if type(appearance) == "table" and appearance.clear then appearance.clear(app) end
end

local function leave_appearance(app)
    clear_appearance_previews(app)
    app.state.appearance_draft = nil
    app.state.appearance_gallery_origin_tab = nil
end

function App:close()
    if self._extension_book_overlay or self._extension_book_dialogs then require("ktui/book_overlay").close_all(self) end
    self._library_origin = nil
    close_step("appearance previews", function() leave_appearance(self) end)
    while self.state.extension_session do ExtSessions.leave(self, true) end
    require("kt/platform/diag").mark("app:close")
    require("kt/platform/diag").finish()
    -- Invalidate pending work before returning to the host UI.
    self.state.group_queue = nil
    close_step("generation", function() self:_cancel_generation() end)
    self:_clear_context_inspection()
    close_step("mode", function() Modes.leave(self, "app") end)
    -- A background update check must never open a dialog on a closed app:
    -- invalidate the pending callback and stop the poll.
    self._opened = false
    close_step("extension operation", function()
        if self._extension_operation then self:cancel_extension_operation(true) end
    end)
    close_step("extensions", function() Extensions.unload_all(self) end)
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
    close_step("images", function() require("ktui/images").abort_all() end)
    close_step("animation", function() require("ktui/gifanim").stop_all(self) end)
    close_step("sheet", function() require("ktui/sheets").drop_snapshot() end)
    -- Release the chat HTML documents and bitmaps before dropping the view.
    close_step("chat cache", function() require("ktui/chat_bubbles").free_all(self) end)
    close_step("height cache", function() require("ktui/height_cache").flush() end)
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
    if current and current ~= target
        and not (draft_page(current) and not self.state.appearance_draft) then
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

-- Session marker + recent actions (kt/platform/diag.lua). Page names only:
-- never message text, prompts, names or paths.
function App:_diag_begin()
    local Diag = require("kt/platform/diag")
    local settings = self.state.settings or {}
    local ok_v, koreader = pcall(function() return require("version"):getShortVersion() end)
    Diag.begin{
        version = Constants.VERSION,
        koreader = ok_v and koreader or nil,
        device = Device.model,
        chat_mode = settings.chat_mode,
        experimental_themes = settings.debug_mode == true
            and settings.experimental_lua_themes == true or false,
    }
    Diag.set("page", self.state.page)
end

-- Borrow the existing Library routes without closing an author's active
-- session or replacing its nested screen history. Ordinary navigation
-- outside those detail pages still leaves the session normally.
local library_details = {
    character_view=true, character_editor=true, character_greetings=true,
    lorebook_editor=true, lorebook_entry=true,
}

function App:visit_library_page(open)
    local page = self.state.page
    if self._library_origin or (page ~= "extension_screen" and page ~= "chat") then return open() end
    local origin = {page=page, history=self.state.history, path=self.state.current_chat_path,
        in_chat_context=self.state.in_chat_context}
    self._library_origin, self.state.history = origin, {}
    local ok, err = pcall(open)
    if self.state.page == page then self.state.history, self._library_origin = origin.history, nil end
    if not ok then error(err, 0) end
end

function App:navigate(page, extra)
    -- Old routes still used by native menus and saved theme managers.
    if page == "theme_edit" and extra and extra.editing_theme_id then
        return self:appearance_open_editor("chat", "global", extra.editing_theme_id)
    elseif page == "settings_book_edit" and extra and extra.editing_book_theme_id then
        return self:appearance_open_editor("book", "global", extra.editing_book_theme_id)
    end
    if appearance_page(self.state.page) and not appearance_page(page) then
        leave_appearance(self)
    elseif draft_page(self.state.page) and not draft_page(page) then
        self.state.appearance_draft = nil
    end
    if self.state.page == "chat" and page ~= "chat" then self:_close_impersonation() end
    local session = self.state.extension_session
    local own_screen = page == "extension_screen" and extra and type(extra.extension_screen) == "string" and
        session and extra.extension_screen:sub(1,#session.owner+1) == session.owner .. "."
    local visit = self._library_origin
    if visit and (not library_details[page] or visit.path ~= self.state.current_chat_path) then
        self.state.history, self._library_origin = visit.history, nil
        visit = nil
    end
    if session and not visit and page ~= "chat" and not own_screen and page ~= "context_inspector" then
        while self.state.extension_session do ExtSessions.leave(self, true) end
    end
    if not visit then
        if page~="extension_screen" then self._extension_screen_stack=nil end
        Modes.navigating(self, page, extra and extra.extension_screen)
    end
    if page ~= "chats" then self.state.chats_selected = nil end
    local Diag = require("kt/platform/diag")
    Diag.set("page", page)
    Diag.note("page:" .. tostring(page))
    require("ktui/gifanim").stop_all(self)
    require("ktui/kthtml").free_all(self)
    self:_remember_page(page)
    -- The honest per-chat gate: "did we LEAVE the chat screen to get
    -- here?" - the old current_chat_path check never cleared and showed
    -- "Apply to this chat" in settings forever.
    self.state.in_chat_context = (self.state.page == "chat")
        or (appearance_page(page) and appearance_page(self.state.page) and self.state.in_chat_context == true)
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
    if page == "settings_extensions" then
        -- Pick up manual installs and edits when entering the manager, not on repaint.
        self.state.extensions = require("kt/platform/extensions").list(self.state.settings)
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

function App:go_back(force)
    local draft = self.state.appearance_draft
    if draft_page(self.state.page) and draft then
        if draft.category and not force then
            draft.category, draft.page = nil, 1
            return self:refresh(true)
        end
        self.state.appearance_draft = nil
    end
    local canvas = self.view and self.view.ext_canvas
    if not force and canvas and canvas.back then
        local ok, used = pcall(canvas.back)
        if ok and used then return self:refresh(true) end
    end
    if self.state.extension_session and self.state.page == "chat" then return ExtSessions.leave(self) end
    if self.state.page=="extension_screen" and self._extension_screen_stack and #self._extension_screen_stack>0 then
        local back=table.remove(self._extension_screen_stack)
        if back.path==self.state.current_chat_path and require("kt/platform/extensions").screen(back.id) then
            self:navigate("extension_screen",{extension_screen=back.id,extension_params=back.params})
            return
        end
    end
    local visit = self._library_origin
    if not visit then self._extension_screen_stack=nil end
    require("ktui/gifanim").stop_all(self)
    local from = self.state.page
    local prev = table.remove(self.state.history or {}) or "dashboard"
    if appearance_page(self.state.page) and not appearance_page(prev) then leave_appearance(self) end
    if prev == "settings_appearance" and self.state.appearance_gallery_origin_tab then
        self.state.appearance_tab = self.state.appearance_gallery_origin_tab
        self.state.appearance_gallery_origin_tab = nil
    end
    local returned = visit and prev == visit.page
    if returned then self.state.in_chat_context = visit.in_chat_context
    elseif not appearance_page(prev) then self.state.in_chat_context = (prev == "chat") end
    if self.state.page == "chat" and prev ~= "chat" then self:_close_impersonation() end
    if returned then self.state.history, self._library_origin = visit.history, nil end
    if not visit then Modes.navigating(self, prev, self.state.extension_screen) end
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
    -- Returning from a card resumes its originating list. A fresh visit
    -- still goes through navigate() and starts at the top.
    if not returned and (from ~= "character_view" or (prev ~= "characters" and prev ~= "dashboard")) then
        self:_reset_page_scroll(prev)
    end
    self:refresh(true)
end

-- === Dashboard: search / sort / filter / view ===
-- Both character lists share the query and filters, but not their scroll.
function App:_reset_character_list_scroll()
    self:_reset_page_scroll("dashboard")
    self:_reset_page_scroll("characters")
end

function App:set_dashboard_query(query)
    query = query or ""
    if query ~= (self.state.dashboard_query or "") then
        self.state.dashboard_query = query
        self:_reset_character_list_scroll()
    end
    self:refresh()
end

function App:set_dashboard_sort(sort)
    self.state.settings.dashboard_sort = sort
    Storage.save_settings(self.state.settings)
    self:refresh()
end

function App:set_dashboard_filter(filter)
    filter = filter or "all"
    if filter ~= (self.state.dashboard_filter or "all") or self.state.dashboard_recent then
        self:_reset_character_list_scroll()
    end
    self.state.dashboard_filter = filter
    self.state.dashboard_recent = false
    self:refresh()
end

-- The Recent tab: only characters that already have a chat, newest first.
function App:set_dashboard_recent()
    if not self.state.dashboard_recent or self.state.dashboard_filter ~= "all" then
        self:_reset_character_list_scroll()
    end
    self.state.dashboard_filter = "all"
    self.state.dashboard_recent = true
    self:refresh()
end

-- The connection of the latest chat, else the first one: what Home shows as
-- "the current model" (every chat keeps its own).
function App:default_connection()
    local connections = Storage.list_connections()
    for _i, chat in ipairs(self.state.chats_index or {}) do
        for _j, c in ipairs(connections) do
            if c.id == chat.connection_id then return c end
        end
    end
    return connections[1]
end

function App:toggle_dashboard_view()
    local current = self.state.settings.dashboard_view == "grid" and "list" or "grid"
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
    local _ = require("kt/core/i18n").t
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
    local _ = require("kt/core/i18n").t
    local self_ref = self
    Modals.search(_("Search characters"), self.state.dashboard_query or "", _("Name, creator or tag"), function(text)
        self_ref:set_dashboard_query(text)
    end)
end

function App:show_chats_search()
    local Modals = require("ktui/modals")
    local _ = require("kt/core/i18n").t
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
    local _ = require("kt/core/i18n").t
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
    local _ = require("kt/core/i18n").t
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
    local _ = require("kt/core/i18n").t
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
-- `plain` ignores the list's search, filter and "recent" state (Home shows the
-- characters unfiltered; the Characters page keeps those to itself).
function App:dashboard_items(plain)
    local ds = plain and {} or self.state
    local items = {}
    for _, path in ipairs(Storage.list_character_files()) do
        table.insert(items, {
            path = path,
            name = Storage.character_name_from_path(path),
            fav = Storage.is_favorite(path),
        })
    end

    local chat_count, last_chat = {}, {}
    for _i, chat in ipairs(self.state.chats_index or {}) do
        local key = chat.character_path
        if key then
            chat_count[key] = (chat_count[key] or 0) + 1
            last_chat[key] = math.max(last_chat[key] or 0, chat.modified or 0)
        end
    end
    local recent = ds.dashboard_recent
    local kept = {}
    for _i, item in ipairs(items) do
        item.chats = chat_count[item.path] or 0
        if not recent or item.chats > 0 then kept[#kept + 1] = item end
    end
    items = kept

    -- Metadata is needed to filter by name/creator/tag. Without such a
    -- filter the cards are parsed lazily, when they are painted.
    local query = (ds.dashboard_query or ""):lower()
    local filter = ds.dashboard_filter or "all"
    local needs_meta = (query ~= "") or filter:match("^tag:") ~= nil
    if needs_meta then
        for _i, card_item in ipairs(items) do
            self:apply_card_meta(card_item)
        end
    end

    -- Query filter (name / creator / tag, case-insensitive substring).
    -- Matches the displayed card name too, not just the file name.
    local q = (ds.dashboard_query or ""):lower()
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
    local flt = ds.dashboard_filter or "all"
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
    local sort = recent and "recent" or self.state.settings.dashboard_sort or "name_asc"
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
    { key = "name", title = N_("Name") },
    { key = "description", title = N_("Description"), multiline = true },
    { key = "personality", title = N_("Personality"), multiline = true },
    { key = "scenario", title = N_("Scenario"), multiline = true },
    { key = "first_mes", title = N_("First Message"), multiline = true },
    { key = "alternate_greetings", title = N_("Alternate Greetings"), multiline = true },
    { key = "mes_example", title = N_("Example Messages"), multiline = true },
    { key = "system_prompt", title = N_("System Prompt"), multiline = true },
    { key = "post_history_instructions", title = N_("Post-History Instructions"), multiline = true },
    { key = "creator_notes", title = N_("Creator Notes"), multiline = true },
    { key = "creator", title = N_("Creator") },
    { key = "tags", title = N_("Tags (comma separated)") },
    { key = "character_version", title = N_("Version") },
}

-- One tap on a character goes back to the latest chat with it; a long press
-- (or a character without chats) opens the character's actions.
function App:open_character(item)
    for _i, chat in ipairs(self.state.chats_index or {}) do
        if chat.character_path == item.path then
            return chat.callback()
        end
    end
    self:show_character_actions(item)
end

function App:show_character_actions(item)
    local Sheets = require("ktui/sheets")
    local _ = require("kt/core/i18n").t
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

    local library = require("kt/platform/ext_library")
    local card_id = library.character_id(item.path)
    if card_id then
        for _, action in ipairs(Extensions.actions("character", {card_id=card_id, name=char_name})) do
            table.insert(actions, #actions, action) -- keep Delete last
        end
    end
    Sheets.show(self_ref, { title = char_name, actions = actions })
end

-- Global character tags (settings.tag_map, keyed by card path)
function App:edit_character_tags(item)
    local Modals = require("ktui/modals")
    local _ = require("kt/core/i18n").t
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

function App:view_character(item, parsed)
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("kt/core/i18n").t
    local path = item.path
    local ok, card = true, parsed
    if not card then ok, card = pcall(require("kt/files/png").parse_character, path) end
    if not ok or type(card) ~= "table" then
        Notify.toast(_("Could not read this character card."), "problem")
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
    -- Opened from the chat of THIS card: the page answers "who am I talking
    -- to and how", counted once per visit from the messages already loaded.
    if self.state.page == "chat" and self.state.current_chat_path
        and self.state.current_character_file == path then
        local total, mine, first, last = 0, 0, nil, nil
        for _i, msg in ipairs(self.state.messages or {}) do
            if msg.role ~= "system" then
                total = total + 1
                if msg.role == "user" then mine = mine + 1 end
                local ts = tonumber(msg.send_date)
                if ts then first = first or ts last = ts end
            end
        end
        self.state.viewing_character.chat_info = { total = total, mine = mine, first = first, last = last }
        self.state.character_tab = "chat"
    elseif self.state.character_tab == "chat" then
        self.state.character_tab = nil
    end
    -- Collapsed sections reset per visit (all closed).
    self.state.character_view_open = nil
    self:navigate("character_view")
end

-- Full-screen view of a character card image with zoom (KOReader ImageViewer).
function App:show_character_image_fullscreen(path)
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("kt/core/i18n").t
    local lfs = require("libs/libkoreader-lfs")
    if not path or path == "" or not lfs.attributes(path) then
        return
    end
    -- renderImageFile is a METHOD (RenderImage:renderImageFile(file)) - call
    -- it with self, or the path lands in `self` and the open fails.
    local RenderImage = require("ui/renderimage")
    local ok, bb = pcall(RenderImage.renderImageFile, RenderImage, path)
    if not ok or not bb then
        Notify.toast(_("Could not load the image."), "problem")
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

function App:show_character_editor(item, parsed)
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("kt/core/i18n").t
    local path = item.path
    local card = parsed or require("kt/files/png").parse_character(path)
    if not card then
        Notify.toast(_("Could not read this character card."), "problem")
        return
    end
    self.state.editing_character = {
        path = path,
        card = card,
        name = card.name or Storage.character_name_from_path(path),
    }
    self:navigate("character_editor")
end

-- A blank card for `name` (never over an existing one), opened in the editor.
function App:write_new_character(name)
    name = tostring(name or ""):match("^%s*(.-)%s*$")
    if name == "" then return nil end
    local Util = require("kt/core/util")
    local stem = Storage.characters_dir() .. "/" .. Util.safe_filename(name)
    local path, n = stem .. ".json", 1
    while io.open(path, "rb") do
        n = n + 1
        path = stem .. "_" .. n .. ".json"
    end
    local card = require("json").encode({
        spec = "chara_card_v2", spec_version = "2.0",
        data = { name = name, description = "", personality = "", scenario = "",
            first_mes = "", mes_example = "" },
    })
    if not Util.write_file(path, card) then return nil end
    self:refresh_characters()
    self:show_character_editor({ path = path })
    return path
end

function App:create_character()
    require("ktui/modals").input(_("New character"), "", _("Name"), _("Create"), function(text)
        self:write_new_character(text)
    end)
end

function App:edit_character_field(key)
    local Modals = require("ktui/modals")
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("kt/core/i18n").t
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

    Modals.input(_(field.title), to_edit_value(key), _(field.title), _("Finish"), function(text)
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
    end, nil, field.multiline)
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
    local _ = require("kt/core/i18n").t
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
    end, nil, true)
end

function App:edit_character_greeting(index)
    local Modals = require("ktui/modals")
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("kt/core/i18n").t
    local editing = self.state.editing_character
    if not editing or not editing.card then return end
    local greetings = editing.card.alternate_greetings
    if type(greetings) ~= "table" or not greetings[index] then return end
    local self_ref = self
    Modals.input(_("Edit Greeting"), greetings[index], _("Greeting for a new chat"), _("Finish"), function(text)
        text = text or ""
        text = text:gsub("^%s+", ""):gsub("%s+$", "")
        if text == "" then
            Notify.toast(_("Greeting must not be empty."), "notice")
            return
        end
        greetings[index] = text
        editing.card.alternate_greetings = greetings
        self_ref:refresh(true)
    end, nil, true)
end

function App:delete_character_greeting(index)
    local Sheets = require("ktui/sheets")
    local _ = require("kt/core/i18n").t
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
    local _ = require("kt/core/i18n").t
    local editing = self.state.editing_character
    if not editing or not editing.card then return end
    local ok, err = pcall(require("kt/files/export").rewrite_png_card, editing.path, editing.card)
    if not ok or not err then
        Notify.toast(_("Failed to save: ") .. tostring(err or "error"), "problem")
        return
    end
    if self.state._card_cache and self.state._card_cache[editing.path] then
        self.state._card_cache[editing.path] = nil
    end
    if self.state.current_character_file == editing.path then
        self.state.current_character_data = nil
    end
    self.state.editing_character = nil
    self:refresh_characters()
    self:go_back()
    Notify.toast(_("Character card saved!"), "done")
end

function App:duplicate_character(item)
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("kt/core/i18n").t
    local path = item.path
    local base = (item.display_name or Storage.character_name_from_path(path)) .. " (copy)"
    local ext = (path:lower():match("%.([^%.]+)$") or "png")
    local dest = Storage.unique_path(Storage.characters_dir(), Util.safe_filename(base), ext)
    local ok, err = pcall(require("kt/files/export").copy_file, path, dest)
    if not ok or not err then
        Notify.toast(_("Failed to duplicate: ") .. tostring(err or "error"), "problem")
        return
    end
    if require("libs/libkoreader-lfs").attributes(path .. ".source.charx", "mode") == "file" then
        local kept, copy_err = require("kt/files/export").copy_file(path .. ".source.charx", dest .. ".source.charx")
        if not kept then
            os.remove(dest)
            Notify.toast(_("Failed to duplicate: ") .. tostring(copy_err), "problem")
            return
        end
    end
    self:refresh_characters()
    self:refresh(true)
    Notify.toast(_("Character duplicated!"), "done")
end

function App:delete_character(item)
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("kt/core/i18n").t
    local path = item.path
    local name = item.display_name or Storage.character_name_from_path(path)
    -- A read-only or missing card must not erase its chat history.
    local removed, err = os.remove(path)
    if not removed then
        Notify.toast(_("Operation failed: ") .. tostring(err or path), "problem")
        return
    end
    os.remove(path .. ".source.charx")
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
    Storage.delete_chats_for(name, path, not shared)
    -- Every generated book belongs to a chat that just went away: drop the
    -- whole cache (it is regenerated on demand).
    self:_book_forget(nil)
    if self.state._card_cache then
        self.state._card_cache[path] = nil
    end
    self:refresh_characters()
    self:refresh(true)
    Notify.toast(_("Character deleted."), "done")
end

-- === Personas ===
function App:edit_persona(persona)
    local Modals = require("ktui/modals")
    local _ = require("kt/core/i18n").t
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
        local saved = {}
        for key, value in pairs(persona) do saved[key] = value end
        saved.name, saved.description = name, (fields and fields[2]) or ""
        Storage.upsert_persona(saved)
        self_ref:refresh(true)
    end)
end

-- The persona a new chat with a character starts with: the one bound to the
-- character, otherwise the active one.
function App:_persona_for_character(char_path)
    local data = Storage.list_personas()
    for _i, p in ipairs(data.list or {}) do
        for _j, path in ipairs(type(p.characters) == "table" and p.characters or {}) do
            if path == char_path then return p.id end
        end
    end
    return Storage.get_active_persona()
end

-- Puts the description where the persona asks for it: returns the text for the
-- prompt slot, adding an @depth block to the context when it goes there.
function App:_place_persona(context, persona)
    local text = persona and persona.description or ""
    context.persona_text = text
    local position = persona and persona.position or "prompt"
    if position == "prompt" then return text end
    if position == "depth" and text ~= "" then
        local role = persona.role == "user" and 1 or persona.role == "assistant" and 2 or 0
        context.injections = context.injections or {}
        table.insert(context.injections, { content = text, position = "depth",
            depth = tonumber(persona.depth) or 2, role = role })
    end
    return ""
end

local function persona_position_label(persona)
    if persona.position == "depth" then
        return _("In the chat, %d messages from the end"):format(tonumber(persona.depth) or 2)
    end
    return persona.position == "none" and _("Not sent") or _("With the character description")
end

function App:choose_persona_position(persona)
    local Sheets = require("ktui/sheets")
    local function set(position)
        persona.position = position
        Storage.upsert_persona(persona)
        self:refresh(true)
    end
    local current = persona.position or "prompt"
    Sheets.show(self, { title = _("Description position"), actions = {
        { label = _("With the character description"), checked = current == "prompt",
            on_tap = function() set("prompt") end },
        { label = _("In the chat, at a depth"), checked = current == "depth", on_tap = function()
            require("ktui/modals").number({ title = _("Messages from the end"),
                value = tonumber(persona.depth) or 2, min = 0, max = 100,
                callback = function(value)
                    persona.depth = value
                    set("depth")
                end })
        end },
        { label = _("Not sent"), checked = current == "none", on_tap = function() set("none") end },
    } })
end

function App:choose_persona_lorebook(persona)
    local Sheets = require("ktui/sheets")
    local function set(name)
        persona.lorebook = name
        Storage.upsert_persona(persona)
        self:refresh(true)
    end
    local actions = { { label = _("None"), checked = not persona.lorebook, on_tap = function() set(nil) end } }
    for _i, name in ipairs(Storage.list_worlds()) do
        actions[#actions + 1] = { label = name, checked = persona.lorebook == name,
            on_tap = function() set(name) end }
    end
    Sheets.show(self, { title = _("Persona lorebook"), actions = actions })
end

-- Tapping a character binds or unbinds it; a character has one persona.
function App:choose_persona_characters(persona)
    local Sheets = require("ktui/sheets")
    local bound = {}
    for _i, path in ipairs(persona.characters or {}) do bound[path] = true end
    local actions = {}
    for _i, path in ipairs(Storage.list_character_files()) do
        actions[#actions + 1] = { label = Storage.character_name_from_path(path), checked = bound[path],
            on_tap = function()
                local data = Storage.list_personas()
                for _j, p in ipairs(data.list or {}) do
                    local keep = {}
                    for _k, other in ipairs(p.characters or {}) do
                        if other ~= path then keep[#keep + 1] = other end
                    end
                    if p.id == persona.id and not bound[path] then keep[#keep + 1] = path end
                    p.characters = #keep > 0 and keep or nil
                    if p.id == persona.id then persona.characters = p.characters end
                end
                Storage.save_personas(data)
                self:refresh(true)
                self:choose_persona_characters(persona)
            end }
    end
    Sheets.show(self, { title = _("Characters that use this persona"), actions = actions })
end

function App:set_persona_image(persona)
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("kt/core/i18n").t
    local self_ref = self
    self:choose_file_path(function(file_path)
        local ext = (file_path:lower():match("%.([^%.]+)$") or "")
        if ext ~= "png" and ext ~= "jpg" and ext ~= "jpeg" and ext ~= "webp" then
            Notify.toast(_("Please select an image file (.png, .jpg, .webp)."), "notice")
            return
        end
        local dest = Storage.personas_images_dir() .. "/" .. (persona.id or "persona") .. "." .. ext
        local f = io.open(file_path, "rb")
        if not f then
            Notify.toast(_("Could not read the image."), "problem")
            return
        end
        local content = f:read("*a")
        f:close()
        local out = io.open(dest, "wb")
        if not out then
            Notify.toast(_("Could not save the image."), "problem")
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
    local _ = require("kt/core/i18n").t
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
        { label = _("Export Persona"), icon = "upload", on_tap = function()
                self_ref:export_persona(persona.id)
            end,
        },
        { label = _("Set Image"), icon = "image", on_tap = function()
                self_ref:set_persona_image(persona)
            end,
        },
        { label = _("Description position"), icon = "sliders", sublabel = persona_position_label(persona),
            on_tap = function() self_ref:choose_persona_position(persona) end },
        { label = _("Persona lorebook"), icon = "book", sublabel = persona.lorebook or _("None"),
            on_tap = function() self_ref:choose_persona_lorebook(persona) end },
        { label = _("Characters that use this persona"), icon = "user",
            sublabel = tostring(#(persona.characters or {})),
            on_tap = function() self_ref:choose_persona_characters(persona) end },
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
        table.insert(actions, 2, {
            label = _("Use as default Persona"), icon = "check", on_tap = function()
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

-- No chat-specific ID means follow the global default, not suppress it.
function App:default_persona_choice(data)
    for _i, p in ipairs(data.list or {}) do
        if p.id == data.active then
            return _("Follow default: %s"):format(p.name or p.display_name or "?")
        end
    end
    return _("Follow default (none set)")
end

function App:choose_chat_persona()
    local Sheets = require("ktui/sheets")
    local _ = require("kt/core/i18n").t
    local self_ref = self
    local data = Storage.list_personas()
    local current = self.state.current_chat_persona_id

    local actions = {
        { label = self:default_persona_choice(data), checked = current == nil, on_tap = function()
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
    self:_close_impersonation()
    self.state.current_chat_persona_id = persona_id
    local path = self.state.current_chat_path
    if path then
        Repo.update(path, function(chat)
            local meta = chat.header and chat.header.chat_metadata
            if not meta then return false end
            meta.persona_id = persona_id
            local p = Storage.get_persona(persona_id)
            meta.persona = p and p.name or nil
        end)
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
    if self.state.book_active then
        return require("ktui/book_overlay").export_picker(self, new_path_chooser, self:books_dir(), on_pick)
    end
    local dir_chooser = new_path_chooser{
        select_directory = true,
        select_file = false,
        path = "/home",
        onConfirm = function(dir)
            if dir and dir ~= "" and on_pick then on_pick(dir) end
        end,
    }
    UIManager:show(dir_chooser)
    return true
end

function App:export_persona(id)
    local export = require("kt/files/export")
    local row, err = export.saved_persona(id)
    local function feedback(ok, result)
        if ok then
            Notify.toast(_("Persona exported to %s"):format(result), "done")
        else
            local text = result == "avatar" and _("Could not export the Persona image. Select a PNG, JPEG or WebP up to 20 MiB.")
                or result == "destination" and _("Export failed: could not write file") or _("Export failed.")
            Notify.toast(text, "problem")
        end
    end
    if not row then feedback(false, err); return nil, err end
    return self:choose_export_dir(function(dir)
        local path = dir .. "/" .. Util.safe_filename(row.name) .. ".persona.json"
        local mode = require("libs/libkoreader-lfs").symlinkattributes(path, "mode")
        if mode == "file" then
            local live
            if self.state.book_active then
                live = require("ktui/book_overlay").export_guard(self)
                if not live then return end
            end
            self:extension_dialogs().confirm{title=_("Replace this file?"), text=path,
                danger=true, ok_label=_("Replace"), on_ok=function()
                    if not live or live() then feedback(export.persona_to_json(id, path, true)) end
                end}
        else
            feedback(export.persona_to_json(id, path, false))
        end
    end)
end

function App:export_chat(path)
    local _ = require("kt/core/i18n").t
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
            Notify.toast(_("Chat exported to ") .. res, "done")
        else
            UIManager:show(InfoMessage:new{ text = _("Export failed: ") .. tostring(res) })
        end
    end)
end

local function show_library_export_error(app, text)
    local message = InfoMessage:new{ text = text }
    if app.state.book_active then require("ktui/book_overlay").track(app, message) end
    UIManager:show(message)
end

function App:export_character(item, parsed)
    local Modals = require("ktui/modals")
    local _ = require("kt/core/i18n").t
    local self_ref = self
    local Png = require("kt/files/png")
    local character, parse_err = parsed
    if not character then character, parse_err = Png.parse_character(item.path) end
    if not character then
        Notify.toast(_("Could not parse character card.") .. (parse_err and ("\n" .. tostring(parse_err)) or ""), "problem")
        return
    end
    local char_name = item.display_name or Storage.character_name_from_path(item.path)
    local fname_base = Util.safe_filename(char_name)
    local Sheets = require("ktui/sheets")
    local actions = {
        { label = _("Export PNG"), icon = "image", on_tap = function()
                self_ref:choose_export_dir(function(dir)
                    local Export = require("kt/files/export")
                    local ok, res = Export.character_to_png(character,
                        dir .. "/" .. fname_base .. ".png", item.path)
                    if ok then
                        Notify.toast(_("Card exported to ") .. res, "done")
                    else
                        show_library_export_error(self_ref, _("Export failed: ") .. tostring(res))
                    end
                end)
            end,
        },
        { label = _("Export JSON"), icon = "file", on_tap = function()
                self_ref:choose_export_dir(function(dir)
                    local Export = require("kt/files/export")
                    local ok, res = Export.character_to_json(character, dir .. "/" .. fname_base .. ".json")
                    if ok then
                        Notify.toast(_("Card exported to ") .. res, "done")
                    else
                        show_library_export_error(self_ref, _("Export failed: ") .. tostring(res))
                    end
                end)
            end,
        },
    }
    local original = item.path .. ".source.charx"
    if require("libs/libkoreader-lfs").attributes(original, "mode") == "file" then
        actions[#actions + 1] = { label = _("Export original CHARX"), icon = "file",
            sublabel = _("Includes all original assets, without local edits."), on_tap = function()
            self_ref:choose_export_dir(function(dir)
                local ok, res = require("kt/files/export").copy_file(original, dir .. "/" .. fname_base .. ".charx")
                if ok then Notify.toast(_("Card exported to ") .. res, "done")
                else Notify.toast(_("Export failed: ") .. tostring(res), "problem") end
            end)
        end }
    end
    local spec = { title = _("Export Card"), actions = actions }
    if self.state.book_active then
        local live, reason = require("ktui/book_overlay").export_guard(self)
        if not live then return nil, reason end
        for _, action in ipairs(actions) do
            local open = action.on_tap
            action.on_tap = function() if live() then open() end end
        end
        return self:extension_dialogs().sheet(spec)
    end
    Sheets.show(self_ref, spec)
    return true
end

function App:import_chat(file_path)
    local Modals = require("ktui/modals")
    local lfs = require("libs/libkoreader-lfs")
    local _ = require("kt/core/i18n").t

    -- Detect SillyTavern chat: first line is a header with chat_metadata
    local f = io.open(file_path, "rb")
    if not f then
        Notify.toast(_("Could not open file."), "problem")
        return
    end
    local first_line = f:read("*l")
    f:close()
    local ok, header = pcall(Util.decode_json, first_line or "")
    if not ok or type(header) ~= "table" or type(header.chat_metadata) ~= "table" then
        Notify.toast(_("Unsupported chat file. Expected a SillyTavern JSONL chat."), "problem")
        return
    end
    local meta = header.chat_metadata
    local chat_name = file_path:match("([^/]+)%.[^.]+$") or "Imported"
    if type(meta.chat_name) == "string" and meta.chat_name ~= "" then
        chat_name = meta.chat_name
    end

    local function do_import(target_char, card_path)
        local dir = Storage.chat_dir(target_char)
        local dest = Storage.unique_path(dir, Util.safe_filename(chat_name), "jsonl")
        local copy_ok, copy_res = Storage.import_chat(file_path, dest, target_char, card_path, chat_name)
        if not copy_ok then
            UIManager:show(InfoMessage:new{ text = _("Import failed: ") .. tostring(copy_res) })
            return
        end
        self:refresh_chats_index()
        self:refresh(true)
        Notify.toast(_("Chat imported!") .. "\n" .. dest, "done")
    end

    -- Auto-bind a local export only when its card can still be identified.
    -- A source path from another device is never used as a live card path.
    local Sheets = require("ktui/sheets")
    local actions = {}
    for _, cpath in ipairs(Storage.list_character_files()) do
        local cname = self:card_meta(cpath).card_name or Storage.character_name_from_path(cpath)
        if meta.character_path == cpath then
            do_import(cname, cpath)
            return
        end
        table.insert(actions, {
            label = cname, icon = "user",
            on_tap = function() do_import(cname, cpath) end,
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
    local Sheets = require("ktui/sheets")
    local connections = Storage.list_connections()
    if #connections == 0 then
        Sheets.show(self, { title = _("No API connection configured."), actions = {
            { label = _("New connection"), icon = "plug", on_tap = function() self:edit_connection() end },
        } })
        return
    end

    local function choose(conn)
        local Client = require("kt/providers/client")
        if type(conn) ~= "table" or Util.trim(conn.id) == "" or conn.enabled == false or conn.disabled == true or
            (conn.provider and not require("kt/providers/registry").get(conn.provider)) then
            Notify.toast(_("This connection is unavailable."), "notice")
            return
        end
        local url = tostring(conn.base_url or "")
        local model = conn.model_id or conn.model
        if not url:lower():match("^https?://[^/%s?#]+") or url:find("[%s%c]")
            or Util.trim(conn.name) == "" or (model ~= nil and Util.trim(model) == "")
            or (Client.requires_api_key(conn.base_url) and Util.trim(conn.api_key or "") == "") then
            self:edit_connection(conn)
            Notify.toast(_("Check the address, the key and the model, then test again."), "notice")
            return
        end
        self:_finalize_new_chat(char_path, char_name, conn)
    end
    if #connections == 1 then return choose(connections[1]) end
    local conn_items = {}
    for _, conn in ipairs(connections) do
        table.insert(conn_items, {
            label = type(conn) == "table" and (tostring(conn.name or _("Connection"))
                .. " (" .. tostring(conn.model_id or conn.model or "?") .. ")") or _("Connection"),
            icon = "plug",
            on_tap = function() choose(conn) end,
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
    local _ = require("kt/core/i18n").t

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
        local preview = Widgets.truncate(((g):gsub("\r", " "):gsub("\n", " ")), 45)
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

-- The card's greetings as the swipes of the first message (SillyTavern keeps
-- them there, to flip through), and which one was picked. nil for no greeting.
function App:_greeting_swipes(character, greeting, mctx)
    if not greeting or greeting == "" then return nil end
    local Models = require("kt/domain/models")
    local all, chosen = {}, nil
    local function add(text)
        if type(text) ~= "string" or text == "" then return end
        all[#all + 1] = text
        if text == greeting then chosen = chosen or #all end
    end
    add(character.first_mes)
    for _i, text in ipairs(type(character.alternate_greetings) == "table"
        and character.alternate_greetings or {}) do
        add(text)
    end
    if not chosen then all, chosen = { greeting }, 1 end
    local vars = mctx.vars
    for i, text in ipairs(all) do
        -- Only the shown greeting may set the chat's variables.
        mctx.vars = i == chosen and vars or {}
        all[i] = Models.expand_macros(text, mctx)
    end
    mctx.vars = vars
    return all, chosen
end

-- Resolve both views once on entry. A newly created chat has no overrides.
local function restore_chat_looks(app, metadata)
    app.state.current_chat_bubble_theme_id = metadata and metadata.bubble_theme_id
    app.state.current_chat_book_theme_id = metadata and metadata.book_theme_id
    app:refresh_bubble_theme()
    app:refresh_book_theme()
end

function App:_start_new_chat(char_path, char_name, connection, character, chat_name, greeting)
    while self.state.extension_session do ExtSessions.leave(self, true) end
    local _ = require("kt/core/i18n").t

    self:_cancel_generation()

    -- Create the chat in storage
    local persona_id = self:_persona_for_character(char_path)
    local chat_info = Storage.create_chat(char_name, char_path, chat_name, connection.id, persona_id, nil)
    if persona_id then
        local p = Storage.get_persona(persona_id)
        if p then
            Repo.update(chat_info.path, function(chat)
                local meta = chat.header and chat.header.chat_metadata
                if not meta then return false end
                meta.persona = p.name or nil
            end)
        end
    end

    -- Build messages with the chosen greeting as initial message.
    -- ST parity: macros in the greeting ({{user}}/{{char}}) expand NOW
    -- against the creation-time persona - a raw greeting would teach the
    -- model to echo "{{user}}" literally in its replies.
    local initial_messages = {}
    if greeting and greeting ~= "" then
        local persona_name = nil
        if persona_id then
            local pp = Storage.get_persona(persona_id)
            if pp and pp.name and pp.name ~= "" then
                persona_name = pp.name
            end
        end
        local vars = { ["local"] = {}, global = copy_vars(self.state.settings.global_variables) }
        local swipes, chosen = self:_greeting_swipes(character, greeting, {
            char = require("kt/domain/models").macro_name(
                character.nickname and character, char_name),
            user = persona_name or "You",
            persona = "",
            vars = vars,
        })
        greeting = swipes[chosen]
        if next(vars["local"]) then
            Repo.update(chat_info.path, function(chat)
                local meta = chat.header and chat.header.chat_metadata
                if not meta then return false end
                meta.variables = vars["local"]
            end)
        end
        table.insert(initial_messages, {
            role = "assistant",
            content = greeting,
            name = char_name,
            send_date = os.time(),
            swipes = swipes,
            swipe_id = chosen,
        })
        -- Save greeting to JSONL immediately
        Storage.append_message(chat_info.path, "assistant", greeting, { swipes = swipes, swipe_id = chosen })
    end
    self.state.chat_first_mes = greeting or ""

    -- Enter chat view
    Modes.leave(self, "chat")
    self.state.current_group, self.state.group_queue = nil, nil
    self.state.current_chat_id = chat_info.id
    self.state.current_character = char_name
    self.state.current_character_file = char_path
    self.state.current_character_data = character
    self:_clear_context_inspection()
    self.state.current_chat_path = chat_info.path
    restore_chat_looks(self)
    self.state.current_chat_persona_id = persona_id
    self.state.current_connection = connection
    self.state.messages = initial_messages
    self.state.scroll["chat_" .. chat_info.id] = 999999
    Events.emit("chat.opened", { path = chat_info.path })
    self:refresh_chats_index()

    -- Honor the display mode for freshly created chats too. open_chat() is
    -- NOT reused here: it reloads the chat from disk and resets the state we
    -- just built.
    Modes.open(self, chat_info.path)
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

    self:_close_impersonation()
    Modes.leave(self, "chat")
    if self.state.current_chat_path ~= chat_path then
        self:_clear_context_inspection()
    end
    self.state.current_chat_id = chat_path:match("([^/]+)%.jsonl$") or "chat"
    self.state.current_character = active_name
    self.state.current_character_file = character_file
    self.state.current_character_data = character_data
    self.state.current_chat_path = chat_path
    self.state.current_chat_persona_id = metadata.persona_id
    self.state.current_chat_preset_id = metadata.preset_id
    restore_chat_looks(self, metadata)
    self.state.current_connection = active_connection
    self.state.messages = chat_data.messages or {}
    self.state.pending_image = nil
    Groups.load(self, metadata, self.state.messages)
    self.state.chat_first_mes = ""
    self.state.user_scrolled_up = nil
    self.state.context_trim_warned = nil
    self.state.reasoning_open = {}
    self.state.reasoning_full = {}
    self.state.scroll["chat_" .. self.state.current_chat_id] = 999999
    return chat_data
end

-- The open chat as a service: a view over state.current_chat_path and
-- state.messages, rebuilt when either is replaced.
function App:session()
    local path, messages = self.state.current_chat_path, self.state.messages
    local session = self._session
    if not session or session.path ~= path or session.messages ~= messages then
        session = ChatSession.new(path, messages)
        self._session = session
    end
    return session
end

-- Enter an existing chat
function App:open_chat(char_name, chat_path, connection)
    while self.state.extension_session do ExtSessions.leave(self, true) end
    -- Cancel any generation still running for the previous chat: its reply
    -- would otherwise land in this chat's in-memory message list (or block
    -- Send here until it finished).
    self:_cancel_generation()
    local chat_data = self:_load_chat_state(char_name, chat_path, connection)
    if not chat_data then
        Notify.toast(_("Could not load chat."), "problem")
        return
    end

    Events.emit("chat.opened", { path = self.state.current_chat_path })
    require("kt/platform/diag").mark("chat:open (" .. #(self.state.messages or {}) .. " msgs)")

    -- A reader mode leaves the canvas underneath, back when the reader closes.
    -- force_list is the explicit "open in list view" escape hatch.
    Modes.open(self, chat_path)
end

-- Open a chat as a "book" in the native reader (crengine).
function App:open_book(chat_path)
    if self.state.extension_session then return end
    if not chat_path then return end
    Modes.leave(self, "book")
    require("kt/platform/diag").mark("book:open")
    require("kt/platform/diag").set("book", true)
    if self.state.current_chat_path ~= chat_path or not self.state.messages then
        if not self:_load_chat_state(nil, chat_path, self.state.current_connection) then
            Notify.toast(_("Could not load chat."), "problem")
            return
        end
    end

    local Session = require("kt/modes/book/session")
    local path, err = Session.open(self, chat_path)
    if not path then
        require("logger").warn("kotavern/book: open failed:", tostring(err))
        Notify.toast(_("Could not create the book file."), "problem")
        return
    end
    self.state.book_active = true
end

-- True when `view` is a window of the UIManager stack.
--
-- The core helper (UIManager:isWidgetShown) is not in every KOReader this
-- plugin supports, and the list is all the decision needs.
local function view_on_stack(view)
    for _i, window in ipairs(UIManager._window_stack or {}) do
        if window.widget == view then return true end
    end
    return false
end

-- Called by the book session when the reader closes. The canvas app was
-- sitting underneath the whole time: return to the exact page it was on.
--
-- A plugin that closes the widgets above the FileManager when a book opens
-- (the FileManager's ShowingReader handler runs then) also takes the canvas
-- out of the window stack without telling the app; the ReaderUI's own close
-- then has nothing underneath it and the host FileManager - or that plugin's
-- home screen - stays on the device. The view object survives that: closing
-- it only repaints (the app's teardown lives in AppView:onClose), so putting
-- the SAME instance back once is safe. `_opened` keeps a closing app from
-- being resurrected.
function App:on_book_closed()
    self._book_ui_epoch = (self._book_ui_epoch or 0) + 1
    if self._extension_book_overlay or self._extension_book_dialogs then require("ktui/book_overlay").close_all(self) end
    self:_close_impersonation()
    self.state.book_active = nil
    self.state.book_path = nil
    if self.view and self._opened and not view_on_stack(self.view) then
        require("kt/platform/diag").note("book:view restored")
        UIManager:show(self.view)
    end
    self:refresh_chats_index()
    self:refresh(true)
end

-- Close the book reader (if open).
function App:close_book_reader()
    require("kt/platform/diag").mark("book:close")
    require("kt/platform/diag").set("book", false)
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
    if self.state.extension_session then return end
    if not Modes.get(mode) then
        mode = "list"
    end
    local previous = self.state.settings.chat_mode
    local active = Modes.active(self)
    local new = Modes.get(mode)
    local in_chat = self.state.current_chat_path and (self.state.page == "chat" or active or self.state.book_active)
    if previous == mode and (not new.owner or active or not in_chat) then
        self:refresh(true)
        return
    end
    Modes.leave(self, "switch")
    self.state.settings.chat_mode = mode
    Storage.save_settings(self.state.settings)
    self:apply_settings()

    local old = Modes.get(previous)
    if self.state.book_active then
        if new.owner then
            -- Wait for ReaderUI to close before the external window opens.
            local path = self.state.current_chat_path
            require("kt/modes/book/session").open_in_list(function()
                if self._opened and self.state.current_chat_path == path
                    and self.state.settings.chat_mode == mode then
                    Modes.open(self, path, Modes.get(mode))
                end
            end)
        elseif new.surface ~= "reader" then
            self:close_book_reader()
        end
        -- Selecting Book while its reader is already open needs no reopen.
    else
        if old and not old.owner and old.leave then old.leave(self) end
        if in_chat and (new.owner or new.surface == "reader" or active) then
            Modes.open(self, self.state.current_chat_path, new)
        end
    end
    self:refresh(true)
end

-- Debug Mode toggle: book mode on/off.
function App:toggle_book_mode()
    self:set_chat_mode(self.state.settings.chat_mode == "book" and "list" or "book")
end

-- Notices for the presentation modes (see kt/modes/registry). Today only book
-- mode listens, and only while its reader is open.
function App:_book_mutated(opts)
    Modes.notify("mutated", self, opts)
end

function App:_book_forget(chat_path)
    Modes.notify("forget", self, chat_path)
end

function App:_book_generation(running)
    -- Every generation passes through here on start and end.
    self:_hold_standby(running)
    Modes.notify("generation", self, running)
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

-- Called on suspend and settings flush.
function App:save_partial()
    Events.emit("app.suspend", {})
    self:generation():save_partial()
end

function App:_book_stream_tick(text, reasoning)
    Modes.notify("stream", self, text, reasoning)
end

-- === Message Flow ===

-- A deferred input hook can keep the original player's text in a durable
-- per-chat draft. It is never sent automatically when an extension unloads.
function App:chat_draft(path)
    path = path or self.state.current_chat_path
    local header = path and Storage.chat_header(path)
    local meta = header and header.chat_metadata
    local value = meta and meta.kt_draft
    return type(value) == "string" and value or ""
end

function App:set_chat_draft(text, path, expected)
    path = path or self.state.current_chat_path
    if not path or (text ~= nil and type(text) ~= "string") then return false end
    local existing = self:chat_draft(path)
    if expected ~= nil and existing ~= expected then return false end
    if existing == (text or "") then return true end
    return require("kt/files/chat_repo").update(path, function(chat)
        local meta = chat.header.chat_metadata or {}
        local old = type(meta.kt_draft) == "string" and meta.kt_draft or ""
        if expected ~= nil and old ~= expected then return false end
        if old == (text or "") then return true end
        meta.kt_draft = text ~= "" and text or nil
        chat.header.chat_metadata = meta
    end)
end

function App:send_message()
    if self.state.is_generating then return end

    local Modals = require("ktui/modals")
    local _ = require("kt/core/i18n").t
    local path = self.state.current_chat_path
    local draft = self:chat_draft(path)

    Modals.input(_("Message"), draft, _("Type your message..."), _("Send"), function(text)
        text = tostring(text or "")
        if self.state.current_chat_path ~= path then return end
        -- A background send may have completed while this editor was open.
        -- Never submit a stale snapshot as a second copy of the same message.
        local current = self:chat_draft(path)
        if current ~= draft then
            if text ~= "" and text ~= draft and text ~= current then
                local kept = current ~= "" and current .. "\n\n" .. text or text
                if not self:set_chat_draft(kept, path, current) then
                    Notify.toast(_("Could not save: ") .. text, "problem")
                    return
                end
            end
            Notify.toast(_("This draft has changed. Reopen the composer."), "notice")
            return
        end
        if Util.trim(text) == "" then
            -- ST send_if_empty: a configured placeholder makes empty submits
            -- meaningful; otherwise ignore.
            local placeholder = not self.state.extension_session and self.state.settings.send_if_empty
            text = type(placeholder) == "string" and placeholder or ""
        end
        if text == "" then
            self:set_chat_draft(nil, path)
            return
        end
        -- The user intentionally edited a recovered draft in the composer.
        -- Update it before handing off to any input hooks.
        if draft ~= "" and draft ~= text and not self:set_chat_draft(text, path, draft) then
            Notify.toast(_("Could not save: ") .. text, "problem")
            return
        end
        if self:_do_send_message(text) and draft ~= "" then
            self:set_chat_draft(nil, path, text)
        end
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
    if not self:session():save_message(msg) then
        Notify.toast(_("Could not save message."), "problem")
        return
    end

    -- History excludes this message
    local history = {}
    for i = 1, msg_index - 1 do
        table.insert(history, msgs[i])
    end

    Groups.speak_as(self, msg)
    local api_messages = self:_build_api_messages(history, nil, nil, "swipe")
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
    if not self:session():swipe(msg, new_id) then
        Notify.toast(_("Could not save message."), "problem")
        return
    end
    self:_book_mutated({ kind = "mutation", anchor = "#m" .. msg_index })
    self:refresh(true)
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
    local postfix = not self.state.extension_session and preset.continue_postfix
    if type(postfix) == "string" and postfix ~= ""
        and not tostring(hist_msg.content):match("%s$") then
        hist_msg.content = tostring(hist_msg.content) .. postfix
    end
    table.insert(history, hist_msg)

    local nudge = not self.state.extension_session and preset.continue_nudge_prompt
    if type(nudge) ~= "string" or nudge == "" then
        nudge = DEFAULT_CONTINUE_NUDGE
    end
    Groups.speak_as(self, msg, auto_continue_n ~= nil)
    local adapter = require("kt/providers/registry").for_connection(self.state.current_connection)
    local native_prefill = adapter.continuation_prefill == true
    if native_prefill then nudge = nil end
    local api_messages = self:_build_api_messages(history, nudge, native_prefill, "continue")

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
    if self.state.extension_session then return false end
    local next_opts = self:_auto_continue_decision(target, opts)
    if not next_opts then return false end
    local self_ref = self
    Notify.toast(_("Auto-continue") .. " (" .. next_opts.auto_continue_n .. "/" .. MAX_AUTO_CONTINUES .. ")", "notice")
    local messages, serial = self.state.messages, self._generation_serial
    local swipe, text = target.swipe_id, target.content
    UIManager:scheduleIn(0.3, function()
        -- Closed in the meantime: a reply must not start on a dead app.
        if not self_ref._opened or self_ref.state.is_generating
            or self_ref.state.messages ~= messages or self_ref._generation_serial ~= serial
            or (chat_path and self_ref.state.current_chat_path ~= chat_path) then
            return
        end
        if messages[#messages] ~= target or target.swipe_id ~= swipe or target.content ~= text
            or self_ref.state.settings.auto_continue ~= true then
            Groups.finished(self_ref, "done")
            return
        end
        self_ref:continue_message(next_opts.msg_index, next_opts.auto_continue_n)
    end)
    return true
end

-- Appending or editing while a reply streams breaks Stop, which expects the
-- placeholder to be the last message.
function App:_notify_busy()
    Notify.toast(_("Already generating. Stop the current response first."), "notice")
end

function App:edit_message(msg_index)
    local Modals = require("ktui/modals")
    local _ = require("kt/core/i18n").t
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
        if not self_ref:session():set_text(msg, text) then
            Notify.toast(_("Could not save message."), "problem")
            return
        end
        self_ref:_book_mutated({ kind = "mutation", anchor = "#m" .. msg_index })
        self_ref:refresh(true)
    end, nil, "auto")
end

-- Edit a user message, drop everything after it, and send it again.
function App:edit_and_resend(msg_index)
    if self.state.is_generating then return end
    local Modals = require("ktui/modals")
    local _ = require("kt/core/i18n").t
    local msg = self.state.messages[msg_index]
    if not msg or msg.role ~= "user" then return end
    local self_ref = self
    Modals.input(_("Edit & send"), msg.content or "", _("Edit your message"), _("Send"), function(text)
        if not text then return end
        text = Util.trim(text)
        if text == "" then return end
        local session = self_ref:session()
        if self_ref.state.is_generating then return self_ref:_notify_busy() end
        if session.messages[msg_index] ~= msg then return end
        if not session:edit_and_truncate(msg_index, text) then
            Notify.toast(_("Could not save message."), "problem")
            return
        end
        local msgs = self_ref.state.messages

        self_ref:_book_mutated({ kind = "mutation", tail = true })
        if self_ref.state.current_group then
            Groups.after_user(self_ref)
            return
        end
        local api_messages = self_ref:_build_api_messages(msgs)
        self_ref:_do_generate(api_messages)
    end, nil, "auto")
end

function App:delete_message(msg_index, from_here)
    if self.state.is_generating then return end
    local Modals = require("ktui/modals")
    local _ = require("kt/core/i18n").t
    local msgs = self.state.messages
    local msg = msgs[msg_index]
    if not msg then return end
    local self_ref = self
    local label = from_here and _("Delete this message and all after it?") or _("Delete this message?")
    Modals.confirm(label, _("Delete"), function()
        if self_ref.state.is_generating then return self_ref:_notify_busy() end
        if self_ref.state.messages[msg_index] ~= msg then return end
        if not self_ref:session():delete(msg_index, from_here) then
            Notify.toast(_("Could not save message."), "problem")
            return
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
    local msg = self.state.messages[msg_index]
    if msg then self:session():save_message(msg) end
end

-- Hide excludes an otherwise normal turn from the prompt, not the transcript.
local function set_message_hidden(app, msg_index, hidden)
    if app.state.is_generating then return end
    local msg = app.state.messages[msg_index]
    if not msg or msg.role == "system" or (msg.hidden == true) == hidden then return end
    if not app:session():set_hidden(msg, hidden) then
        Notify.toast(_("Could not save message."), "problem")
        return
    end
    app:_book_mutated({ kind = "mutation", anchor = "#m" .. msg_index })
    app:refresh(true)
end

function App:hide_message(msg_index)
    set_message_hidden(self, msg_index, true)
end

function App:unhide_message(msg_index)
    set_message_hidden(self, msg_index, false)
end

-- Narrator / system note: visible in the chat, excluded from the AI context.
function App:add_system_note()
    local Modals = require("ktui/modals")
    local _ = require("kt/core/i18n").t
    local self_ref = self
    if not self.state.current_chat_path then return end
    if self.state.is_generating then
        self:_notify_busy()
        return
    end
    Modals.input(_("System Note"), "", _("Visible in the chat, hidden from the AI"), _("Add"), function(text)
        if self_ref.state.is_generating then return self_ref:_notify_busy() end
        if text and text ~= "" then
            self_ref:session():add({ role = "system", content = text, name = "System" })
            self_ref.state.scroll[self_ref:scroll_key()] = 999999
            self_ref:_book_mutated({ kind = "mutation", tail = true })
            self_ref:refresh(true)
        end
    end, nil, true)
end

-- Branch: snapshot messages [1..msg_index] into a new chat (ST checkpoint).
function App:branch_from(msg_index)
    if self.state.extension_session then return end
    if self.state.is_generating then return end
    local _ = require("kt/core/i18n").t
    local path = self.state.current_chat_path
    if not path then return end
    local chat_data = Storage.load_chat(path)
    if not chat_data or not chat_data.header then return end
    local group = self.state.current_group
    local char_name = group and Groups.key(group.id) or self.state.current_character or "character"
    local base = (chat_data.header.chat_metadata and chat_data.header.chat_metadata.chat_name) or "Chat"
    local n = 1
    for _, c in ipairs(Storage.list_chats(char_name) or {}) do
        local bn = (c.name or ""):match("Branch #(%d+)$")
        if bn then n = math.max(n, tonumber(bn) + 1) end
    end
    local new_name = base .. " - Branch #" .. n
    local chat_id = "chat_" .. tostring(os.time()) .. "_" .. tostring(math.random(1000, 9999))
    local new_path = Storage.chat_path(char_name, chat_id)
    if not self:session():branch(msg_index, new_path, { chat_name = new_name, chat_id = chat_id }) then
        return
    end
    -- As in SillyTavern, the branch becomes the open chat.
    self:switch_chat(new_path)
    Notify.toast(_("Branch created: ") .. new_name, "done")
end

-- Show another chat of this character in the current mode; the reader is
-- closed first.
function App:switch_chat(path)
    local Session = require("kt/modes/book/session")
    local function open() self:open_past_chat({ path = path }) end
    if Session.is_active() then Session.open_in_list(open) else open() end
end

-- Branches and checkpoints that start at this message.
function App:open_linked_chat(msg)
    local paths = self:session():linked_chats(msg)
    if #paths < 2 then
        if paths[1] then self:switch_chat(paths[1]) end
        return
    end
    local rows = {}
    for _i, path in ipairs(paths) do
        local chat = Repo.load(path)
        local metadata = chat and chat.header and chat.header.chat_metadata or {}
        local name = metadata.chat_name or path:match("([^/]*)%.jsonl$")
        rows[#rows + 1] = { text = name, callback = function() self:switch_chat(path) end }
    end
    require("ktui/modals").actions(I18n.t("Open branch"), rows)
end

-- === Search inside the open chat ===
function App:search_chat()
    local _ = require("kt/core/i18n").t
    require("ktui/modals").search(_("Find in this chat"), "", _("Word or phrase"), function(query)
        self:show_search_results(query)
    end)
end

function App:show_search_results(query)
    local _ = require("kt/core/i18n").t
    local found = require("kt/domain/models").search(self.state.messages, query)
    if #found == 0 then
        Notify.toast(_("Nothing found."), "notice")
        return
    end
    local reading = require("kt/modes/book/session").is_active()
    local rows = {}
    for _i, hit in ipairs(found) do
        local function jump() self:jump_to_message(hit.index) end
        if reading then
            rows[#rows + 1] = { text = "#" .. hit.index .. " · " .. hit.snippet, callback = jump }
        else
            rows[#rows + 1] = { label = hit.snippet, value = "#" .. hit.index, on_tap = jump }
        end
    end
    if reading then
        require("ktui/modals").actions(_("Find in this chat"), rows)
    else
        require("ktui/sheets").show(self, { title = _("Find in this chat"), actions = rows })
    end
end

function App:jump_to_message(index)
    local Session = require("kt/modes/book/session")
    if Session.is_active() then
        Session.go_to_message(index)
    else
        -- The next paint of the chat knows where each message starts.
        self.state.chat_jump = index
        self:refresh(true)
    end
end

-- === Author's Note (chat_metadata note_*, SillyTavern-compatible) ===
function App:set_authors_note_field(key, value)
    local path = self.state.current_chat_path
    if not path then return end
    local saved = Repo.update(path, function(chat)
        local meta = chat.header and chat.header.chat_metadata
        if not meta then return false end
        meta[key] = value
    end)
    if saved then
        self:refresh(true)
    end
end

-- === Extensions ===========================================================
-- The host lives in kt/platform/extensions.lua. Memory is the bundled
-- extension; the app only provides these generic services.

function App:load_extensions()
    if self._library_origin then
        self.state.history, self._library_origin = self._library_origin.history, nil
    end
    -- No old extension callbacks (or its foreground HTTP request) survive reload.
    if self._extension_book_overlay or self._extension_book_dialogs then require("ktui/book_overlay").close_all(self) end
    if self.state.extension_session then
        while self.state.extension_session do ExtSessions.leave(self, true) end
        self.state.history, self.state.page = {"dashboard"}, "library"
    end
    self._extension_screen_stack=nil
    local active = Modes.leave(self, "reload")
    local Extensions = require("kt/platform/extensions")
    local ok, err = pcall(Extensions.load_all, self)
    if not ok then
        require("logger").warn("kotavern/extensions: load failed:", tostring(err))
        self.state.extensions_error = tostring(err)
        self.state.extensions = {}
        if active then Modes.open(self, active.path, Modes.get("list")) end
        return
    end
    self.state.extensions_error = nil
    self.state.extensions = Extensions.list(self.state.settings)
    self:bump_display()
    if active and self.state.current_chat_path == active.path then
        Modes.open(self, active.path)
    end
end

-- Something an extension shows may have changed: rebuild the rendered bodies.
function App:bump_display()
    self.state.display_epoch = (self.state.display_epoch or 0) + 1
end

-- The text of a message as shown (display hooks never touch what is stored).
function App:display_text(msg, text)
    if not Events.has_hook("display") then return text end
    local shown = Events.run_hook("display", text, { path=self.state.current_chat_path,
        message_id = msg.id, role = msg.role, speaker_id=msg.speaker_id, swipe_id=msg.swipe_id })
    return type(shown) == "string" and shown or text
end

-- Reasoning remains separate from the canonical reply and its prompt text.
function App:display_reasoning(msg, text)
    if not Events.has_hook("reasoning.display") then return text end
    local shown = Events.run_hook("reasoning.display", text, { path=self.state.current_chat_path,
        message_id=msg.id, role=msg.role, speaker_id=msg.speaker_id, swipe_id=msg.swipe_id })
    return type(shown)=="string" and shown or text
end

-- The regex scripts in effect: the user's, the active preset's and the card's.
function App:regex_scripts()
    if self.state.extension_session then return {} end
    local ok, preset = pcall(function() return self:active_preset() end)
    local character
    if self.state.current_character_data or self.state.current_character_file then
        character = self:_resolve_character_data()
    end
    return require("kt/domain/regex_engine").effective(
        self.state.settings.regex_scripts, ok and preset or nil, character)
end

-- A message body after the display-side regex scripts.
local function regex_display(self, msg, text)
    if msg.role ~= "user" and msg.role ~= "assistant" then return text end
    local scripts = self:regex_scripts()
    if #scripts == 0 then return text end
    local RE = require("kt/domain/regex_engine")
    local depth
    if RE.depth_cap(scripts) then
        local messages = self.state.messages or {}
        for i = #messages, 1, -1 do
            if messages[i] == msg then depth = #messages - i break end
        end
    end
    local user = self:_active_persona_name()
    local card = self.state.current_character_data
    local char = card and card.nickname ~= "" and card.nickname or self.state.current_character or ""
    local signature = RE.signature(scripts) .. "\4" .. user .. "\4" .. char
    local memo = self._regex_memo
    if not memo or memo.signature ~= signature or memo.count > 300 then
        memo = { signature = signature, count = 0, results = {} }
        self._regex_memo = memo
    end
    local key = msg.role .. ":" .. tostring(depth) .. ":" .. text
    local result = memo.results[key]
    if not result then
        local Models = require("kt/domain/models")
        result = RE.apply(text, scripts, "display", { role = msg.role, depth = depth,
            macros = function(s) return Models.expand_macros(s, { user = user, char = char }) end })
        memo.results[key], memo.count = result, memo.count + 1
    end
    return result
end

-- The picture itself is not drawn: its message says one went with it.
function App:display_regex(msg, text)
    local shown = regex_display(self, msg, text)
    if msg.image then
        shown = "🖼 " .. I18n.t("Image attached") .. "\n\n" .. shown
    end
    return shown
end

-- Goes with the next message sent.
function App:attach_image(path)
    local _ = require("kt/core/i18n").t
    local function done(file)
        local name = require("kt/files/images").attach(file)
        if not name then
            Notify.toast(_("Could not read this picture."), "problem")
            return
        end
        self.state.pending_image = name
        Notify.toast(_("The picture goes with your next message."), "notice")
        self:refresh(true)
    end
    if path then done(path) else self:choose_file_path(done) end
end

function App:toggle_attachment()
    if self.state.pending_image then
        self.state.pending_image = nil
        self:refresh(true)
    else
        self:attach_image()
    end
end

-- A message body as the reader shows it: extension hooks, then regex.
function App:reader_text(msg, text)
    return self:display_regex(msg, self:display_text(msg, text))
end

-- Dialogs behind api.ui.
function App:extension_dialogs()
    local app = self
    return {
        input = function(title, value, hint, ok_label, on_done, multiline, options)
            return require("ktui/book_overlay").track(app,
                require("ktui/modals").input(title, value, hint, ok_label or _("Save"), on_done, nil, multiline, nil,
                    options and {context=options.context},
                    function(widget) require("ktui/book_overlay").track(app,widget) end, app.state.book_active and true or nil))
        end,
        read = function(spec)
            return require("ktui/book_overlay").track(app, require("ktui/modals").read(spec, app.state.book_active and true or nil))
        end,
        number = function(spec)
            if app.state.book_active then spec.modal = true end
            return require("ktui/book_overlay").track(app, require("ktui/modals").number(spec))
        end,
        sheet = function(spec)
            if app.state.book_active then
                local view, err = require("ktui/book_overlay").for_app(app)
                if not view then return false, err end
                return view:show_sheet(spec)
            end
            require("ktui/sheets").show(app, spec)
            return true
        end,
        confirm = function(spec)
            if not app.state.book_active then return require("ktui/sheets").confirm(app, spec) end
            -- ReaderUI owns the foreground; an AppView sheet would be hidden.
            local lines = {}
            if spec.title and spec.title ~= "" then lines[#lines + 1] = spec.title end
            if spec.text and spec.text ~= "" then lines[#lines + 1] = spec.text end
            return require("ktui/book_overlay").track(app, require("ktui/modals").confirm(
                #lines > 0 and table.concat(lines, "\n\n") or _("Confirm"),
                spec.ok_label or _("Confirm"), spec.on_ok, true, spec))
        end,
        toast = function(text, timeout)
            local message=InfoMessage:new{ text = tostring(text or ""), timeout = tonumber(timeout) or 2 }
            UIManager:show(message)
            if app.state.book_active then require("ktui/book_overlay").track(app,message) end
        end,
        reload = function()
            app:bump_display()
            local overlay=app._extension_book_overlay
            if overlay then overlay:refresh() else app:refresh(true) end
        end,
        back = function()
            if app.state.book_active then
                local view = app._extension_book_overlay
                if view then return view:back() end
                return false, "no_extension_screen"
            end
            app:go_back()
        end,
    }
end

function App:extension_modes()
    return Modes
end

function App:show_extension_screen(screen_id, params)
    -- New screens explicitly opt into a modal reader surface; preserve the
    -- former List-mode navigation contract for already installed extensions.
    if self.state.book_active then
        local spec = require("kt/platform/extensions").screen(screen_id)
        if spec and spec.book_overlay == true then
            local view, err = require("ktui/book_overlay").for_app(self)
            if not view then return false, err end
            return view:show_screen(screen_id, params)
        end
        require("kt/modes/book/session").open_in_list(function()
            self:show_extension_screen(screen_id, params)
        end)
        return
    end
    local current=self.state.page=="extension_screen" and self.state.extension_screen
    local owner=type(current)=="string" and current:match("^([^%.]+)%.")
    if owner and screen_id~=current and screen_id:sub(1,#owner+1)==owner.."." then
        self._extension_screen_stack=self._extension_screen_stack or {}
        if #self._extension_screen_stack>=16 then table.remove(self._extension_screen_stack,1) end
        self._extension_screen_stack[#self._extension_screen_stack+1]={id=current,
            params=self.state.extension_params or false,path=self.state.current_chat_path}
    elseif current~=screen_id then self._extension_screen_stack=nil end
    self:navigate("extension_screen", { extension_screen = screen_id, extension_params = params or false })
end

function App:set_extension_enabled(id, on)
    return require("kt/app/extension_manager").set_enabled(self, id, on)
end

function App:set_extension_safe_mode(on)
    return require("kt/app/extension_manager").set_safe_mode(self, on)
end

-- The manager owns user-visible distribution transactions and cancellation.
function App:install_extension(kind)
    require("kt/app/extension_manager").install(self,kind)
end

function App:check_extension_updates(id)
    require("kt/app/extension_manager").check(self,id)
end

function App:update_extension(id)
    require("kt/app/extension_manager").apply(self,id)
end

function App:change_extension_source(id,reset)
    require("kt/app/extension_manager").source(self,id,reset)
end

function App:cancel_extension_operation(quiet)
    return require("kt/app/extension_manager").cancel(self,quiet)
end

function App:remove_extension(id)
    require("kt/app/extension_manager").remove(self,id)
end

-- Generic background completion for extensions: the chat's own connection and
-- preset, the same curl path a reply takes, never blocking the UI.
-- cb(content, err) runs on the UI thread. Returns started, error.
-- A queued extension request uses the same connection and preset it saw
-- when submitted, even when the reader changes chats before it runs.
function App:extension_request_context(spec)
    local connection = self.state.current_connection
    if spec and spec.connection_id~=nil then
        connection=nil
        for _,candidate in ipairs(Storage.list_connections()) do
            if candidate.id==spec.connection_id then connection=candidate;break end
        end
        if not connection then error("unknown connection id") end
    end
    local function snapshot(value,seen)
        if type(value)~="table" then return value end
        seen=seen or {}
        if seen[value] then return seen[value] end
        local out={};seen[value]=out
        for k,v in pairs(value)do out[k]=snapshot(v,seen)end
        return out
    end
    local conn=connection and snapshot(connection)
    local preset=snapshot(self:active_preset() or {})
    if spec and spec.connection_id~=nil then preset.model_id=conn and conn.model_id end
    return {
        connection = conn,
        path = self.state.current_chat_path,
        workspace = self.state.extension_session and self.state.current_chat_path,
        preset = preset,
        backend = self.state.settings and self.state.settings.api_backend or "curl_bg",
    }
end

function App:extension_request(messages, opts, cb, context)
    opts = opts or {}
    context = context or self:extension_request_context()
    local conn = context.connection
    if not conn then
        return false, _("No API connection configured.")
    end
    local Client = require("kt/providers/client")
    local key = conn.api_key
    if (key == nil or key == "") and Client.requires_api_key(conn.base_url) then
        return false,
            _("No API key configured for this connection.\nOpen the connection editor and paste your key.")
    end
    local preset = context.preset
    if opts.max_tokens then preset.max_tokens = opts.max_tokens end
    local client = Client:new()
    local settings = self.state.settings or {}
    client:set_timeouts(settings.api_timeout, settings.stream_timeout)
    client:set_retries(settings.api_retries)
    local settled, abort_request = false, nil
    local round = 0
    local function send(retry)
        if settled then return end
        round = round + 1
        local attempt = round
        local _, _, abort = client:chat_completion(messages, conn, preset, function(content, err, _choices, _reasoning, _usage, finish)
            if settled or round ~= attempt then return end
            abort_request = nil
            -- Reasoning models spend a small budget thinking and answer with no
            -- text at all: try once more with room for both.
            local starved = (content == "" and finish == "length")
                or (not content and type(err) == "string"
                    and (err:find("finish_reason: length", 1, true) or err:find("reasoning only", 1, true)))
            if starved and retry and opts.max_tokens then
                preset.max_tokens = opts.max_tokens + 4096
                return send(false)
            end
            settled = true
            if cb then cb(content, err) end
        end, context.backend)
        -- A synchronous completion may already have started the retry.
        if not settled and round == attempt then abort_request = abort end
    end
    send(true)
    return true, nil, function()
        if settled then return end
        settled = true
        if abort_request then abort_request() abort_request = nil end
    end
end

function App:show_authors_note()
    local Sheets = require("ktui/sheets")
    local Modals = require("ktui/modals")
    local _ = require("kt/core/i18n").t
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
    local _ = require("kt/core/i18n").t
    local msg = self.state.messages[msg_index]
    if not msg then return end
    local ctx = require("kt/platform/ext_context").status(self)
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
            Notify.toast(info, "notice")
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
                Notify.toast(_("Copied!"), "done")
            end
        end,
    })
    table.insert(actions, {
        label = _("Edit"), icon = "edit", on_tap = function()
            self:edit_message(msg_index)
        end,
    })
    if msg.role ~= "system" and not self.state.is_generating then
        if msg.hidden == true then
            table.insert(actions, 1, {label = _("Unhide"), icon = "eye",
                on_tap = function() self:unhide_message(msg_index) end})
        else
            actions[#actions + 1] = {label = _("Hide"), icon = "ban",
                on_tap = function() self:hide_message(msg_index) end}
        end
    end
    -- Branch: snapshot up to this message into a new chat (ST checkpoint)
    if not ctx.owner then
        table.insert(actions, {
            label = _("Branch from here"), icon = "random", on_tap = function()
                self:branch_from(msg_index)
            end,
        })
        if #self:session():linked_chats(msg) > 0 then
            table.insert(actions, {
                label = _("Open branch"), icon = "random", on_tap = function()
                    self:open_linked_chat(msg)
                end,
            })
        end
    end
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

    ctx.message_id, ctx.index = msg.id, msg_index
    for _i, action in ipairs(Extensions.actions("message", ctx)) do
        actions[#actions + 1] = action
    end

    Sheets.show(self, { title = _("Message Actions"), actions = actions })
end

function App:move_message(msg_index, dir)
    if self.state.is_generating then return end
    local j = msg_index + dir
    if not self:session():move(msg_index, dir) then return end
    self:_book_mutated({ kind = "mutation", anchor = "#m" .. j })
    self:refresh(true)
end

-- Plain-text export (ST format: "name: mes\n\n", hidden/system skipped)
function App:export_chat_txt(path)
    local _ = require("kt/core/i18n").t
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
        Notify.toast(_("Chat exported to ") .. out_path, "done")
    end)
end

-- === Chat list actions (used by the Chats page and chat options) ===
function App:rename_chat(path, on_done)
    local Modals = require("ktui/modals")
    local _ = require("kt/core/i18n").t
    local self_ref = self
    Modals.input(_("New name"), "", _("Enter chat name"), _("Save"), function(name)
        if name and name ~= "" then
            local saved = Repo.update(path, function(chat)
                local meta = chat.header and chat.header.chat_metadata
                if not meta then return false end
                meta.chat_name = name
            end)
            if saved then
                self_ref:refresh_chats_index()
                self_ref:refresh(true)
                if on_done then on_done() end
            end
        end
    end)
end

function App:delete_chat(path, on_done)
    local Sheets = require("ktui/sheets")
    local _ = require("kt/core/i18n").t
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

-- === Conversations list: tabs and batch selection ===
function App:set_chats_tab(tab)
    self.state.chats_tab = tab
    self.state.scroll["chats"] = 0
    self:refresh(true)
end

function App:toggle_chats_selection()
    self.state.chats_selected = (self.state.chats_selected == nil) and {} or nil
    self:refresh(true)
end

function App:toggle_chat_selected(path)
    local sel = self.state.chats_selected
    if not sel or not path then return end
    sel[path] = (not sel[path]) or nil
    self:refresh(true)
end

local function selected_paths(self)
    local out = {}
    for _i, chat in ipairs(self.state.chats_index or {}) do
        if (self.state.chats_selected or {})[chat.path] then out[#out + 1] = chat.path end
    end
    return out
end

-- One confirmation for the whole selection.
function App:delete_selected_chats()
    local Sheets = require("ktui/sheets")
    local _ = require("kt/core/i18n").t
    local paths = selected_paths(self)
    if #paths == 0 then return end
    local self_ref = self
    Sheets.confirm(self, {
        title = _("Delete chats"),
        text = _("Delete the selected chats permanently?") .. " (" .. #paths .. ")",
        ok_label = _("Delete"), danger = true,
        on_ok = function()
            for _i, path in ipairs(paths) do
                if self_ref.state.current_chat_path == path then self_ref:_cancel_generation() end
                self_ref:_book_forget(path)
                os.remove(path)
            end
            self_ref.state.chats_selected = nil
            self_ref:refresh_chats_index()
            self_ref:refresh(true)
        end,
    })
end

function App:export_selected_chats()
    local _ = require("kt/core/i18n").t
    local paths = selected_paths(self)
    if #paths == 0 then return end
    local self_ref = self
    self:choose_export_dir(function(dir)
        local Export = require("kt/files/export")
        local done, failed = 0, 0
        for _i, path in ipairs(paths) do
            local data = Storage.load_chat(path)
            local name = data and data.header and data.header.chat_metadata
                and data.header.chat_metadata.chat_name or "chat"
            local ok = Export.copy_file(path, dir .. "/" .. Util.safe_filename(name) .. "_" .. _i .. ".jsonl")
            if ok then done = done + 1 else failed = failed + 1 end
        end
        self_ref.state.chats_selected = nil
        Notify.toast(_("Chats exported:") .. " " .. done .. (failed > 0 and (" · " .. _("failed:") .. " " .. failed) or ""), failed > 0 and "problem" or "done")
        self_ref:refresh(true)
    end)
end

function App:show_chat_list_actions(chat)
    local Sheets = require("ktui/sheets")
    local _ = require("kt/core/i18n").t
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
    local group = self.state.current_group
    local char_name = group and Groups.key(group.id) or self.state.current_character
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
    while self.state.extension_session do ExtSessions.leave(self, true) end
    if not chat or not chat.path then return end
    self:_cancel_generation()
    -- Persona and preset come from the chat itself; only the connection falls
    -- back to the current one, so an old chat without it can still be answered.
    local previous_connection = self.state.current_connection
    if not self:_load_chat_state(self.state.current_character, chat.path, nil) then
        Notify.toast(_("Could not load this chat."), "problem")
        return
    end
    self.state.current_connection = self.state.current_connection or previous_connection
    Events.emit("chat.opened", { path = chat.path })
    self:refresh_chats_index()
    Modes.open(self, chat.path)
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
                self:_clear_context_inspection()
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
    local _ = require("kt/core/i18n").t
    local Sheets = require("ktui/sheets")
    local connections = Storage.list_connections()
    if #connections == 0 then
        Notify.toast(_("No API connections available."), "notice")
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
                    Repo.update(path, function(chat)
                        local meta = chat.header and chat.header.chat_metadata
                        if not meta then return false end
                        meta.connection_id = c.id
                    end)
                end
            end,
        })
    end
    if self.state.book_active then
        -- Reuse the same choices on the reader-owned Canvas. Profiles have
        -- their own List-only editing routes, just as in the native Book menu.
        return self:extension_dialogs().sheet{title=_("Select API"),actions=items}
    end
    items[#items + 1] = { header = true, label = _("Profile") }
    items[#items + 1] = { label = _("Save as Profile"), on_tap = function() self:save_profile_from_current() end }
    items[#items + 1] = { label = _("Switch Profile"), on_tap = function() self:switch_profile() end }
    items[#items + 1] = { label = _("Delete Profile"), danger = true, on_tap = function() self:delete_profile() end }
    Sheets.show(self, { title = _("Select API"), actions = items })
end

-- Read-only preview: never call generation preparation, which activates
-- Lorebooks, extensions and variable macros, or consume a one-shot override.
function App:_preview_context()
    local s = self.state
    local Models = require("kt/domain/models")
    local Inspector = require("kt/domain/context_inspector")
    local preset, conn = self:active_preset() or {}, s.current_connection or {}
    local ctx = { static_preview = true, trigger = "normal", preset = preset }
    local history = s.messages or {}
    local messages = {}
    if s.extension_session then
        -- A session's instructions may be an arbitrary extension callback.
        for _, m in ipairs(history) do
            if not m.hidden and (m.role == "user" or m.role == "assistant") then messages[#messages+1] = m end
        end
    else
        local header = s.current_chat_path and Storage.chat_header(s.current_chat_path)
        local md = Models.from_st_header(header)
        for _, key in ipairs({"note_prompt","note_depth","note_interval","note_position","note_role"}) do ctx[key]=md[key] end
        local character = self:_resolve_character_data()
        local dp = type(character.extensions)=="table" and character.extensions.depth_prompt
        if type(dp)=="table" then ctx.depth_prompt,ctx.depth_prompt_role,ctx.depth_prompt_depth=dp.prompt,dp.role,dp.depth end
        local persona = self:_active_persona()
        ctx.user_name = persona and (persona.name or persona.display_name) or "You"
        ctx.model = preset.model_id or conn.model_id or conn.model
        ctx.new_chat_starter = true
        for _, m in ipairs(history) do
            if m.role ~= "system" and not m.hidden then ctx.new_chat_starter = false; break end
        end
        -- No budget here: show demand before trimming, not a promised wire size.
        messages = Models.build_messages(character, self:_place_persona(ctx, persona), history, ctx)
    end
    local total, roles = Inspector.text_counts(messages)
    local window, reserve = Models.context_limits(preset, conn, s.extension_session)
    return { preview=true, session=not not s.extension_session, group=not not s.current_group, meta={
        model=preset.model_id or conn.model_id or conn.model, provider=conn.provider,
        preset=preset.name, estimate=total,role_tokens=roles,messages=#messages,
        sources={window=window and window>0 and window or nil,response_reserve=reserve or 0} } }
end

function App:_clear_context_inspection()
    self._context_inspection, self._context_sources = nil, nil
    if self._context_dialog then require("ktui/context_inspector").close(self) end
end

function App:show_context_inspector()
    require("ktui/context_inspector").show(self)
end

-- The conversation menu: what is open, five quick actions, then who and how,
-- then what belongs to this conversation. Less frequent actions sit one level
-- down, so nothing needs a scroll.
function App:show_chat_options()
    local Sheets = require("ktui/sheets")
    local _ = require("kt/core/i18n").t
    local messages = self.state.messages or {}

    local chars = 0
    for _i, msg in ipairs(messages) do chars = chars + #tostring(msg.content or "") end
    local tokens = math.ceil(chars / 4)
    local amount = tokens < 1000 and tostring(tokens) or string.format("%.1fk", tokens / 1000)

    local ctx = require("kt/platform/ext_context").status(self)
    local connection = self.state.current_connection
    local persona = not ctx.owner and self:_active_persona()
    local persona_name = persona and persona.name or _("None")
    local preset = not ctx.owner and self:active_preset()

    local function submenu(title, actions)
        return function() Sheets.show(self, { title = title, actions = actions }) end
    end

    -- Extension rows: `section = "top"` stays in the menu, the rest share one
    -- "Extensions" entry.
    local ext_actions = Extensions.actions("chat_menu", ctx)
    for _i, screen in ipairs(Extensions.screens("chat_menu", ctx)) do
        ext_actions[#ext_actions + 1] = { id = "screen:" .. screen.id, label = screen.title, order = screen.order,
            section = screen.section, on_tap = function() self:show_extension_screen(screen.id) end }
    end
    local pinned, grouped = {}, {}
    for _i, action in ipairs(ext_actions) do
        local list = action.section == "top" and pinned or grouped
        list[#list + 1] = action
    end
    self:_sort_extension_actions(pinned)
    self:_sort_extension_actions(grouped)

    local actions = {
        { id = "connection", header = true, label = _("With whom and how") },
        { id = "model", label = _("Model"), value = connection and (connection.name or connection.model_id) or _("None"),
          chevron = true, on_tap = function() self:choose_connection() end },
        { id = "persona", label = _("Persona"), value = persona_name, chevron = true,
          on_tap = function() self:choose_chat_persona() end },
        { id = "preset", label = _("Preset"), value = preset and preset.name or _("None"), chevron = true,
          on_tap = function() self:choose_chat_preset() end },
        { id = "conversation", header = true, label = _("In this chat") },
    }
    for _i, action in ipairs(pinned) do
        if action.chevron == nil and not action.value then action.chevron = true end
        actions[#actions + 1] = action
    end
    if #messages > 0 then
        actions[#actions + 1] = { id = "find", label = _("Find in this chat"), chevron = true,
            on_tap = function() self:search_chat() end }
    end
    actions[#actions + 1] = { id = "attachment", chevron = true,
        label = self.state.pending_image and _("Remove the attached picture") or _("Attach a picture"),
        on_tap = function() self:toggle_attachment() end }
    local group = self.state.current_group
    if group then
        actions[#actions + 1] = { id = "speaker", label = _("Who speaks now"), chevron = true,
            on_tap = function() Groups.choose_speaker(self) end }
        actions[#actions + 1] = { id = "group_settings", label = _("Group settings"), value = group.name, chevron = true,
            on_tap = function() Groups.settings(self, group) end }
    end
    local main_chat = not ctx.owner and self.state.current_chat_path and self:session():main_chat_path()
    if main_chat then
        actions[#actions + 1] = { id = "main_chat", label = _("Back to the main chat"), chevron = true,
            on_tap = function() self:switch_chat(main_chat) end }
    end
    actions[#actions + 1] = { id = "notes_lore", label = _("Author's Note and lorebooks"), chevron = true,
        on_tap = submenu(_("Author's Note and lorebooks"), {
            { label = _("Author's Note"), on_tap = function() self:show_authors_note() end },
            { label = _("Lorebooks"), on_tap = function() self:show_lorebooks() end },
            { label = _("Add System Note"), on_tap = function() self:add_system_note() end },
            { label = _("Quick Reply"), on_tap = function() self:show_quick_replies() end },
        }) }
    local look = {
        -- The per-chat theme override: the same Themes list, in chat context.
        { label = _("Theme for this chat"), on_tap = function()
            self:navigate("settings_appearance", { appearance_tab = "chat" })
        end },
    }
    local character_file = self.state.current_character_file
    if character_file then
        look[#look + 1] = { label = _("View character"), on_tap = function()
            self:view_character({ path = character_file })
        end }
    end
    actions[#actions + 1] = { id = "appearance", label = _("Appearance and character"), chevron = true,
        on_tap = submenu(_("Appearance and character"), look) }
    if #grouped > 0 then
        local names, rows = {}, {}
        for _i, action in ipairs(grouped) do
            names[#names + 1] = action.label
            rows[#rows + 1] = action
        end
        rows[#rows + 1] = { label = _("Manage extensions"), chevron = true,
            on_tap = function() self:navigate("settings_extensions") end }
        actions[#actions + 1] = { id = "extensions", label = _("Extensions"), value = table.concat(names, ", "),
            chevron = true, on_tap = submenu(_("Extensions"), rows) }
    end
    actions[#actions + 1] = { id = "more", label = _("More…"), value = _("export, rename, delete"), chevron = true,
        on_tap = submenu(_("More…"), {
            { label = _("Rename Chat"), on_tap = function()
                self:rename_chat(self.state.current_chat_path)
            end },
            { label = _("Export Chat"), on_tap = function() self:export_chat() end },
            { label = _("Export TXT"), on_tap = function() self:export_chat_txt() end },
            { label = _("Delete Chat"), danger = true, on_tap = function()
                self:delete_chat(self.state.current_chat_path, function() self:go_back() end)
            end },
        }) }

    local inspect = { id = "context_inspector", label = _("Context"), icon = "info-circle",
        on_tap = function() self:show_context_inspector() end }
    local quick = {
        { id = "new", label = _("New"), icon = "plus", on_tap = function()
            if group then
                Groups.new_chat(self, group)
                return
            end
            self:start_new_chat(self.state.current_character_file, self.state.current_character)
        end },
        { id = "history", label = _("History"), icon = "clock", on_tap = function() self:show_past_chats() end },
        inspect,
        { id = "branch", label = _("Branch"), icon = "branch", enabled = #messages > 0, on_tap = function()
            self:branch_from(#self.state.messages)
        end },
        { id = "impersonate", label = _("Impersonate"), icon = "edit",
          on_tap = function() self:impersonate() end },
    }
    if ctx.owner then
        -- The ordinary shortcuts create files in a character's history. An
        -- owned conversation uses the same sheet but not those operations.
        -- Keep the inspector in the body: owners may use all five shortcuts.
        inspect.label, inspect.chevron = _("Context Inspector"), true
        quick = {}
        local allowed = {connection=true, conversation=true, model=true, find=true}
        for _, row in ipairs(pinned) do allowed[row.id] = true end
        if #grouped > 0 then allowed.extensions = true end
        local scoped = {}
        for _, row in ipairs(actions) do
            if allowed[row.id] then scoped[#scoped+1] = row end
            if row.id == "model" then scoped[#scoped+1] = inspect end
        end
        actions = scoped
    end
    local patches = require("kt/platform/ext_api").registry("menus"):list()
    if #patches > 0 then
        quick, actions = require("kt/platform/ext_menu").compose(patches, ctx, quick, actions,
            Extensions.actions("menu_item", ctx), function()
                return self.state.current_chat_path == ctx.path
            end)
    end
    Sheets.show(self, {
        header = {
            title = group and group.name or self.state.current_character or _("Chat"),
            subtitle = _("%d messages · ~%s tokens"):format(#messages, amount),
            image = character_file,
        },
        quick = quick, actions = actions,
    })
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

-- Generate possible lines for the active Persona, not replies from the character.
local DEFAULT_IMPERSONATION_PROMPT = "[Write your next reply from the point of view of {{user}}, using the chat history so far as a guideline for the writing style of {{user}}. Write 1 reply only in internet RP style. Don't write as {{char}} or system.]"

function App:default_impersonation_prompt()
    return DEFAULT_IMPERSONATION_PROMPT
end

function App:_close_impersonation()
    local flow = self._impersonation
    if not flow then return end
    self._impersonation = nil
    require("ktui/impersonation").close(self)
    local job = self._generation and self._generation.job
    if job and job.opts and job.opts.impersonate == flow then self._generation:cancel() end
end

function App:impersonate()
    local s = self.state
    if s.extension_session or not s.current_chat_path or s.is_generating then return end
    if not s.current_connection then
        Notify.toast(_("No API connection configured."), "notice")
        return
    end
    self:_close_impersonation()
    local session = self:session()
    local persona = self:_active_persona()
    local connection = s.current_connection
    local model, selected, selected_preset = connection.model_id, s.current_chat_persona_id, s.current_chat_preset_id
    local flow = {path=session.path, name=self:_active_persona_name(), persona_id=persona and persona.id or false}
    self._impersonation = flow
    flow.valid = function()
        return self._impersonation == flow and self._opened ~= false and not s.extension_session
            and s.current_chat_path == flow.path and self:session() == session
            and s.current_connection == connection and connection.model_id == model
            and s.current_chat_persona_id == selected and s.current_chat_preset_id == selected_preset
    end
    -- The global Persona can also change without a per-chat selection.
    -- Check its identity only at action/settlement boundaries, not every paint.
    flow.verify = function()
        if flow.valid() then
            local current = self:_active_persona()
            if (current and current.id or false) == flow.persona_id then return true end
        end
        if self._impersonation == flow then self:_close_impersonation() end
        return false
    end
    flow.generate = function(guidance, callback, previous)
        if flow.submitted or not flow.verify() or s.is_generating or not s.current_connection then return false end
        local preset = self:active_preset() or {}
        local tpl = preset.impersonation_prompt
        if type(tpl) ~= "string" or Util.trim(tpl) == "" then tpl = DEFAULT_IMPERSONATION_PROMPT end
        -- Vary the actual request rather than overriding a fixed sampling seed.
        -- Include at most the last two openings, never the candidates as chat turns.
        if type(previous) == "table" and #previous > 0 then
            local different = {}
            for i=math.max(1,#previous-1),#previous do
                local text = previous[i]
                if type(text) == "string" and text:find("%S") then
                    local limit = math.min(#text, 320)
                    while limit > 0 and limit < #text and text:byte(limit+1) >= 128 and text:byte(limit+1) < 192 do limit=limit-1 end
                    different[#different+1] = text:sub(1,limit)
                end
            end
            if #different > 0 then
                guidance = (guidance or "") .. "\nDraft a different possible reply. Earlier alternatives (not conversation history):\n"
                    .. table.concat(different,"\n---\n")
            end
        end
        local messages = self:_build_api_messages(s.messages, tpl, nil, "impersonate", guidance)
        if not messages then return false end
        flow.on_result = callback
        return self:_run_generation(messages, {impersonate=flow}, false)
    end
    flow.stop = function()
        if not flow.valid() then return false end
        local job = self._generation and self._generation.job
        if job and job.opts and job.opts.impersonate == flow then return self._generation:stop() end
    end
    flow.send = function(text)
        if flow.submitted or not flow.verify() or s.is_generating or type(text) ~= "string" or Util.trim(text) == "" then return false end
        -- An input hook may defer its send. Never let that deferred send
        -- accidentally take an attachment from the regular composer.
        if s.pending_image then
            Notify.toast(_("Send or remove the attachment in the composer first."), "notice")
            return false
        end
        local before = self:chat_draft(flow.path)
        flow.submitted = true
        local ok, reason = self:_do_send_message(text)
        if not ok and reason and flow.valid() then
            local after = self:chat_draft(flow.path)
            -- Native input hooks may durably take ownership of a draft (e.g.,
            -- translation). Close this editor without duplicating their send.
            if after == text or after == before .. "\n\n" .. text then
                return true, "held"
            end
        end
        flow.submitted = ok == true
        return ok, reason
    end
    require("ktui/impersonation").show(self, flow)
end

-- === Prompt Manager (preset prompts/prompt_order) ===
-- Items of the active order list (character_id 100001, fallback 100000),
-- wrapped with their index and prompt object for the UI.
local default_prompt_names = {}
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
        local prompt = by_id[item.identifier]
        local name = prompt and prompt.name
        if name and name == default_prompt_names[item.identifier] then name = _(name) end
        table.insert(items, {
            index = i,
            identifier = item.identifier,
            enabled = item.enabled ~= false,
            name = name or item.identifier,
            prompt = prompt,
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
    local _ = require("kt/core/i18n").t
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
    local _ = require("kt/core/i18n").t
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
-- Do not publish a changed list in memory if the settings write failed.
local function save_quick_replies(app, replies)
    local settings = copy_vars(app.state.settings)
    settings.quick_replies = replies
    if not Storage.save_settings(settings) then return false end
    app.state.settings.quick_replies = replies
    return true
end

local function quick_reply_excerpt(qr)
    return require("ktui/widgets").truncate((tostring(qr.text or ""):gsub("%s+", " ")), 48)
end

-- A quick reply is a template: its macros are filled in as it is sent.
function App:send_quick_reply(text)
    local Models = require("kt/domain/models")
    local persona = self:_active_persona()
    self:_do_send_message(Models.expand_macros(text or "", {
        char = Models.macro_name(self.state.current_character_data, self.state.current_character),
        user = persona and persona.name or "You",
        persona = persona and persona.description or "",
        model = self.state.current_connection and self.state.current_connection.model_id or "",
        vars = { ["local"] = {}, global = {} },
    }))
end

-- Returns how many were added and how many could not be, nil for other files.
function App:add_quick_reply_file(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local content = f:read("*a")
    f:close()
    local ok, data = pcall(function() return Util.decode_json(content) end)
    local list, skipped
    if ok then
        list, skipped = require("kt/domain/quick_replies").from_set(Util.clean_json(data))
    end
    if not list then return nil end
    if #list == 0 then return 0, skipped end
    local replies = copy_vars(self.state.settings.quick_replies)
    for _i, reply in ipairs(list) do replies[#replies + 1] = reply end
    if not save_quick_replies(self, replies) then return false end
    return #list, skipped
end

function App:import_quick_replies()
    local _ = require("kt/core/i18n").t
    self:choose_file_path(function(path)
        local added, skipped = self:add_quick_reply_file(path)
        local text
        if added == false then
            Notify.toast(_("Could not save quick replies."), "problem")
            return
        elseif not added then
            text = _("No quick replies in this file.")
        else
            text = _("Quick replies imported: %d"):format(added)
            if skipped > 0 then
                text = text .. "\n" .. _("Left out (scripts or empty): %d"):format(skipped)
            end
        end
        self:manage_quick_replies(text)
    end)
end

-- A passage from the book being read: the app opens over it, on the last chat,
-- in the list view so the book stays underneath.
function App:send_excerpt(quoted)
    local _ = require("kt/core/i18n").t
    local chat = Storage.list_all_chats()[1]
    if not chat then
        Notify.toast(_("Start a chat with a character first."), "notice")
        return
    end
    self:open_chat_in_list(chat.path)
    require("ktui/modals").input(_("Send to KOTavern"), quoted, _("Message"), _("Send"), function(typed)
        typed = Util.trim(tostring(typed or ""))
        if typed ~= "" then self:_do_send_message(typed) end
    end, nil, true)
end

function App:show_groups()
    Groups.manage(self)
end

-- The portrait of a group member.
function App:speaker_image(id)
    local path = Storage.characters_dir() .. "/" .. tostring(id)
    if path:lower():match("%.png$") and not tostring(id):find("/") then
        local f = io.open(path, "rb")
        if f then
            f:close()
            return path
        end
    end
end

function App:show_quick_replies()
    local _ = require("kt/core/i18n").t
    local self_ref = self
    local qrs = self.state.settings.quick_replies or {}
    if #qrs == 0 then
        Notify.toast(_("No quick replies. Manage them in Library → Quick Replies."), "notice")
        return
    end
    local path = self.state.current_chat_path
    local actions = {}
    for i, qr in ipairs(qrs) do
        table.insert(actions, {
            label = qr.label or "?",
            sublabel = quick_reply_excerpt(qr),
            icon = "bolt",
            on_tap = function()
                if path and self_ref.state.current_chat_path == path and not self_ref.state.is_generating then
                    self_ref:send_quick_reply(qr.text)
                end
            end,
        })
    end
    self:extension_dialogs().sheet{title = _("Send a quick reply"), actions = actions}
end

function App:manage_quick_replies(feedback)
    local Sheets = require("ktui/sheets")
    local Modals = require("ktui/modals")
    local _ = require("kt/core/i18n").t
    local self_ref = self

    local function save(qrs, result)
        if save_quick_replies(self_ref, qrs) then
            self_ref:manage_quick_replies(result)
        else
            Notify.toast(_("Could not save quick replies."), "problem")
        end
    end

    local function add_or_edit(qr)
        -- Same reason as edit_prompt_item: MultiInputDialog grows the message
        -- field to full content height and explodes past the screen, so label
        -- (single-line) and message (bounded multiline box) go step by step.
        local hint = _("Enter a shortcut name to continue.")
        Modals.input(_("1/2 · Shortcut name"), qr and qr.label or "", hint, _("Next"), function(label)
            Modals.input(_("2/2 · Reply text"), qr and qr.text or "", _("Message"), _("Save"), function(text)
                local qrs = copy_vars(self_ref.state.settings.quick_replies)
                local updated = copy_vars(qr)
                updated.label, updated.text = label, text or ""
                if qr then
                    local at
                    for i, item in ipairs(qrs) do
                        if item == qr then at = i; break end
                    end
                    if not at then return Notify.toast(_("Could not save quick replies."), "problem") end
                    qrs[at] = updated
                else
                    qrs[#qrs + 1] = updated
                end
                save(qrs, _("Saved: %s"):format(require("ktui/widgets").truncate(label, 48)))
            end, nil, "auto", nil, {fit_height = true})
        end, nil, false, nil, {required_hint = hint})
    end

    local qrs = self.state.settings.quick_replies or {}
    local actions = {
        { label = _("New Quick Reply"), icon = "plus", on_tap = function() add_or_edit(nil) end },
        { label = _("Import SillyTavern set"), icon = "download",
          on_tap = function() self_ref:import_quick_replies() end },
    }
    -- NOTE: the index var is NOT `_` on purpose: `_` is gettext here, and a
    -- `for _, qr` loop would shadow it (nested on_tap closures would call the
    -- numeric index → "attempt to call upvalue '_'"). This exact crash fired
    -- when editing a quick reply with ≥1 saved.
    for qr_idx, qr in ipairs(qrs) do
        table.insert(actions, {
            label = qr.label or "?",
            sublabel = quick_reply_excerpt(qr),
            icon = "bolt",
            on_tap = function()
                Sheets.show(self_ref, { title = qr.label, actions = {
                    { label = _("Edit"), icon = "edit", on_tap = function() add_or_edit(qr) end },
                    { label = _("Delete"), icon = "trash", danger = true, on_tap = function()
                        local truncate = require("ktui/widgets").truncate
                        local label = truncate((tostring(qr.label or "?"):gsub("%s+", " ")), 48)
                        local excerpt = truncate((tostring(qr.text or ""):gsub("%s+", " ")), 72)
                        Sheets.confirm(self_ref, {
                            title = _("Delete this quick reply?"),
                            text = label .. (excerpt ~= "" and ("\n" .. excerpt) or ""),
                            ok_label = _("Delete"), danger = true,
                            on_ok = function()
                                local list = {}
                                for _, q in ipairs(self_ref.state.settings.quick_replies or {}) do
                                    if q ~= qr then table.insert(list, q) end
                                end
                                save(list, _("Quick reply deleted."))
                            end,
                        })
                    end },
                } })
            end,
        })
    end
    Sheets.show(self, { title = _("Quick Replies"), actions = actions,
        text = feedback or (#qrs == 0 and _("Create a shortcut for a message you use often.") or nil)
    }, feedback ~= nil)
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
    self:edit_regex_script(script, true)
end

function App:edit_regex_script(script, is_new)
    local Modals = require("ktui/modals")
    local self_ref = self
    local st = require("kt/domain/regex_engine").is_st(script)
    Modals.multi_input(_("Edit Script"), {
        { text = script.scriptName or "", hint = _("Name") },
        { text = (st and script.findRegex or script.find) or "",
            hint = st and _("Find (regular expression)") or _("Find (Lua pattern)"), multiline = true },
        { text = (st and script.replaceString or script.replace) or "",
            hint = _("Replace ($1..$9)"), multiline = true },
    }, _("Save"), function(fields)
        if fields then
            script.scriptName = fields[1] ~= "" and fields[1] or script.scriptName
            if st then
                script.findRegex, script.replaceString = fields[2] or "", fields[3] or ""
            else
                script.find, script.replace = fields[2] or "", fields[3] or ""
            end
            if is_new then table.insert(self_ref.state.settings.regex_scripts, script) end
            Storage.save_settings(self_ref.state.settings)
            self_ref:refresh(true)
        end
    end)
end

-- Every script the page lists, with where it comes from.
function App:regex_rows()
    local RE = require("kt/domain/regex_engine")
    local rows = {}
    for _i, script in ipairs(self.state.settings.regex_scripts or {}) do
        rows[#rows + 1] = { script = script, source = "global" }
    end
    local preset = self:active_preset()
    for _i, script in ipairs(RE.preset_scripts(preset)) do
        rows[#rows + 1] = { script = script, source = "preset", preset_id = preset.id }
    end
    if self.state.current_character_data or self.state.current_character_file then
        local extensions = self:_resolve_character_data().extensions
        for _i, script in ipairs(type(extensions) == "table" and extensions.regex_scripts or {}) do
            rows[#rows + 1] = { script = script, source = "card" }
        end
    end
    return rows
end

-- How many scripts the Regex page lists: the user's, the active preset's and,
-- inside a chat, the card's.
function App:regex_count()
    local ok, rows = pcall(self.regex_rows, self)
    return ok and #rows or #(self.state.settings.regex_scripts or {})
end

-- "12 regex scripts", naming those that cannot run here.
function App:regex_report(scripts)
    local total, failed = require("kt/domain/regex_engine").report(scripts)
    if total == 0 then return nil end
    local text = _("%d scripts"):format(total)
    if #failed > 0 then
        text = text .. "\n" .. _("Cannot run here:") .. " " .. table.concat(failed, ", ")
    end
    return text
end

function App:add_regex_file(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local content = f:read("*a")
    f:close()
    local ok, data = pcall(function() return Util.decode_json(content) end)
    local scripts = ok and type(data) == "table"
        and require("kt/domain/regex_engine").from_file(Util.clean_json(data))
    if not scripts then return nil end
    self.state.settings.regex_scripts = self.state.settings.regex_scripts or {}
    for _i, script in ipairs(scripts) do
        script.id = script.id or Util.uuid()
        table.insert(self.state.settings.regex_scripts, script)
    end
    Storage.save_settings(self.state.settings)
    return scripts
end

function App:import_regex()
    self:choose_file_path(function(path)
        local scripts = self:add_regex_file(path)
        if not scripts then
            Notify.toast(_("No regex scripts in this file."), "notice")
            return
        end
        self:refresh(true)
        UIManager:show(InfoMessage:new{ text = self:regex_report(scripts) })
    end)
end

function App:toggle_regex_script(script, preset_id)
    if preset_id then
        local presets = Storage.list_presets()
        local RE = require("kt/domain/regex_engine")
        for _i, preset in ipairs(presets) do
            if preset.id == preset_id then
                for _j, s in ipairs(RE.preset_scripts(preset)) do
                    if s == script then s.disabled = not s.disabled end
                end
            end
        end
        Storage.save_presets(presets)
    else
        script.disabled = not script.disabled
        Storage.save_settings(self.state.settings)
    end
    self:refresh(true)
end

-- Where a script acts, as a short label.
function App:regex_placement_label(script)
    local side = script.placement
    if require("kt/domain/regex_engine").is_st(script) then
        side = "both"
        if script.markdownOnly and not script.promptOnly then side = "display" end
        if script.promptOnly and not script.markdownOnly then side = "prompt" end
    end
    if side == "prompt" then return _("prompt") end
    if side == "both" then return _("both") end
    return _("display")
end

function App:set_regex_placement(script, side)
    if require("kt/domain/regex_engine").is_st(script) then
        script.markdownOnly = side == "display"
        script.promptOnly = side == "prompt"
    else
        script.placement = side
    end
    Storage.save_settings(self.state.settings)
    self:refresh(true)
end

-- Scripts run in list order, so the user's own scripts can be moved. Preset and
-- card scripts keep the order of the file they live in. Returns true if moved.
function App:move_regex_script(script, delta)
    local list = self.state.settings.regex_scripts or {}
    local index
    for i, s in ipairs(list) do
        if s == script then index = i break end
    end
    local target = index and index + delta
    if not target or target < 1 or target > #list then return false end
    table.remove(list, index)
    table.insert(list, target, script)
    Storage.save_settings(self.state.settings)
    self:refresh(true)
    return true
end

function App:show_regex_script_actions(script)
    local Sheets = require("ktui/sheets")
    local _ = require("kt/core/i18n").t
    local self_ref = self
    local list = self.state.settings.regex_scripts or {}
    local index
    for i, s in ipairs(list) do
        if s == script then index = i break end
    end
    local actions = {
            { label = _("Edit"), icon = "edit", on_tap = function()
                self_ref:edit_regex_script(script)
            end },
            { label = _("Placement"), icon = "sliders",
                sublabel = self:regex_placement_label(script),
                on_tap = function()
                    local current = self_ref:regex_placement_label(script)
                    local actions = {}
                    for _i, choice in ipairs({ { "display", _("Display only"), _("display") },
                        { "prompt", _("Prompt only"), _("prompt") }, { "both", _("Both"), _("both") } }) do
                        actions[#actions + 1] = { label = choice[2], checked = current == choice[3],
                            on_tap = function() self_ref:set_regex_placement(script, choice[1]) end }
                    end
                    Sheets.show(self_ref, { title = _("Apply to"), actions = actions })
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
    }
    if index then
        -- Global scripts only: after Edit/Placement, before Delete.
        table.insert(actions, #actions, { label = _("Move Up"), icon = "chev-up", enabled = index > 1,
            on_tap = function() self_ref:move_regex_script(script, -1) end })
        table.insert(actions, #actions, { label = _("Move Down"), icon = "chev-down", enabled = index < #list,
            on_tap = function() self_ref:move_regex_script(script, 1) end })
    end
    Sheets.show(self, { title = script.scriptName or _("Script"), actions = actions })
end

-- === Lorebooks (World Info) ===
function App:show_lorebooks()
    self:navigate("lorebooks")
end

function App:show_lorebook_actions(item, from_extension)
    local Sheets = require("ktui/sheets")
    local _ = require("kt/core/i18n").t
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
                Notify.toast(_("No entries in this card's lorebook."), "notice")
                return
            end
            local name = Storage.unique_world_name(character.name or "card")
            if not Storage.save_world(name, WI.to_world_file(entries, character.character_book)) then
                Notify.toast(_("Could not save the lorebook."), "problem")
                return
            end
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
            if from_extension then
                self_ref:visit_library_page(function() self_ref:edit_lorebook(item.name) end)
            else self_ref:edit_lorebook(item.name) end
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
    local header = Storage.chat_header(path)
    local cfg = header and header.chat_metadata and header.chat_metadata.world_info
    return type(cfg) == "table" and cfg.selected or nil
end

function App:activate_lorebook(name)
    local path = self.state.current_chat_path
    if not path then
        Notify.toast(_("Open a chat first to activate a lorebook."), "notice")
        return
    end
    Repo.update(path, function(chat)
        local meta = chat.header and chat.header.chat_metadata
        if not meta then return false end
        meta.world_info = { selected = name, depth = 2 }
    end)
    if name then
        Notify.toast(_("Lorebook active: ") .. name, "done")
    end
    self:refresh(true)
end

function App:new_lorebook()
    local Modals = require("ktui/modals")
    local _ = require("kt/core/i18n").t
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
    local _ = require("kt/core/i18n").t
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

function App:edit_lorebook(name, existing)
    local WI = require("kt/domain/world_info")
    local world = existing or Storage.load_world(name)
    local entries = WI.parse_world(world)
    local extra = world and type(world.entries) == "table" and world or nil
    self.state.editing_world = { name = name, old_name = name, entries = entries, extra = extra }
    self:navigate("lorebook_editor")
end

function App:save_lorebook()
    local WI = require("kt/domain/world_info")
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("kt/core/i18n").t
    local editing = self.state.editing_world
    if not editing or not editing.name or editing.name == "" then
        Notify.toast(_("Give the lorebook a name first."), "notice")
        return
    end
    if editing.name ~= editing.old_name and Storage.load_world(editing.name) then
        Notify.toast(_("A lorebook with that name already exists."), "notice")
        return
    end
    local body = WI.to_world_file(editing.entries)
    for key, value in pairs(editing.extra or {}) do
        if key ~= "entries" then body[key] = value end
    end
    local saved
    if editing.old_name and editing.old_name ~= editing.name then
        saved = Storage.rename_world(editing.old_name, editing.name, body)
    else
        saved = Storage.save_world(editing.name, body)
    end
    if not saved then
        Notify.toast(_("Could not save the lorebook."), "problem")
        return
    end
    self.state.editing_world = nil
    self:go_back()
    Notify.toast(_("Lorebook saved!"), "done")
end

function App:export_lorebook(name, existing)
    local _ = require("kt/core/i18n").t
    local world = existing or Storage.load_world(name)
    if not world then return end
    return self:choose_export_dir(function(dir)
        local json = require("json")
        local ok_enc, encoded = pcall(json.encode, world)
        if not ok_enc then
            show_library_export_error(self, _("Export failed: encode error"))
            return
        end
        local out = io.open(dir .. "/" .. Util.safe_filename(name) .. ".json", "w")
        if not out then
            show_library_export_error(self, _("Export failed: could not write file"))
            return
        end
        local wrote = out:write(encoded)
        local closed = out:close()
        if not wrote or not closed then
            show_library_export_error(self, _("Export failed: could not write file"))
            return
        end
        Notify.toast(_("Lorebook exported"), "done")
    end)
end

function App:import_lorebook()
    local _ = require("kt/core/i18n").t
    local self_ref = self
    self:choose_file_path(function(file_path)
        if not file_path or not file_path:match("%.json$") then
            Notify.toast(_("Select a lorebook .json file."), "notice")
            return
        end
        local f = io.open(file_path, "r")
        if not f then return end
        local content = f:read("*a")
        f:close()
        local ok, data = pcall(function() return Util.decode_json(content) end)
        if not ok or type(data) ~= "table" then
            Notify.toast(_("Could not parse the lorebook file."), "problem")
            return
        end
        data = Util.clean_json(data)
        local name = Storage.unique_world_name(file_path:match("([^/\\]+)%.json$") or _("Lorebook"))
        local saved = Storage.save_world(name, data)
        if not saved then
            Notify.toast(_("Could not save the lorebook."), "problem")
            return
        end
        self_ref:refresh(true)
        Notify.toast(_("Lorebook imported: ") .. name, "done")
    end)
end

function App:new_world_entry()
    local WI = require("kt/domain/world_info")
    local used = {}
    for _, entry in ipairs(self.state.editing_world.entries) do
        used[tostring(entry.uid)] = true
        if entry._file_key then used[entry._file_key] = true end
    end
    local uid = 0
    while used[tostring(uid)] do uid = uid + 1 end
    self.state.editing_entry = WI.parse_entry({ uid = uid })
    self.state.editing_entry_index = nil
    self:navigate("lorebook_entry")
end

function App:edit_world_entry(entry)
    for index, original in ipairs(self.state.editing_world.entries) do
        if entry == original then
            local draft = {}
            for key, value in pairs(entry) do draft[key] = value end
            -- The raw ST payload stays opaque. Only the two editable lists need copies.
            local copy = require("util").tableDeepCopy
            draft.key, draft.keysecondary = copy(entry.key), copy(entry.keysecondary)
            self.state.editing_entry, self.state.editing_entry_index = draft, index
            self:navigate("lorebook_entry")
            return
        end
    end
end

function App:save_world_entry()
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("kt/core/i18n").t
    local editing = self.state.editing_world
    local entry = self.state.editing_entry
    if not editing or not entry then return end
    if not entry.key or #entry.key == 0 then
        if not entry.constant then
            Notify.toast(_("Add at least one key (or mark as constant)."), "notice")
            return
        end
    end
    editing.entries[self.state.editing_entry_index or #editing.entries + 1] = entry
    self.state.editing_entry, self.state.editing_entry_index = nil, nil
    self:go_back()
end

function App:edit_world_entry_field(key, numeric)
    local Modals = require("ktui/modals")
    local _ = require("kt/core/i18n").t
    local self_ref = self
    local entry = self.state.editing_entry
    if not entry then return end

    -- Key lists are edited as comma-separated text
    if key == "key" or key == "keysecondary" then
        local current = type(entry[key]) == "table" and table.concat(entry[key], ", ") or ""
        Modals.input(key == "key" and _("Keywords") or _("Secondary keys"), current, _("Comma separated"), _("Save"), function(text)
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
    Modals.input(key == "content" and _("Content") or _(key), current, numeric and _("Number") or nil, _("Save"), function(text)
        text = text or ""
        if numeric then
            entry[key] = tonumber(text)
        else
            entry[key] = text
        end
        self_ref:refresh(true)
    end, nil, key == "content")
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
    if self.state.extension_session then
        local conn = self.state.current_connection or {}
        for _, p in ipairs(presets) do
            if p.id == conn.preset_id then
                local preset = {}
                for k,v in pairs(p) do preset[k]=v end
                preset.model_id = conn.model_id
                return preset
            end
        end
        return nil
    end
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
    self:_close_impersonation()
    self.state.current_chat_preset_id = preset_id
    local path = self.state.current_chat_path
    if path then
        Repo.update(path, function(chat)
            local meta = chat.header and chat.header.chat_metadata
            if not meta then return false end
            meta.preset_id = preset_id
        end)
    end
    self:_book_mutated({ kind = "mutation" })
    self:refresh(true)
end

-- Per-chat API connection override (book mode has no Sheets, but the canvas
-- Chat Options keeps its own inline picker; this is the shared setter).
function App:set_chat_connection(connection)
    self:_close_impersonation()
    if not connection then return end
    self.state.current_connection = connection
    local path = self.state.current_chat_path
    if path then
        Repo.update(path, function(chat)
            local meta = chat.header and chat.header.chat_metadata
            if not meta then return false end
            meta.connection_id = connection.id
        end)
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

function App:import_theme_pack()
    local _ = require("kt/core/i18n").t
    self:choose_file_path(function(path)
        local ok, id, err = pcall(require("ktui/theme_pack").install_zip, path)
        local failed = not ok and id or err
        UIManager:show(require("ui/widget/infomessage"):new{
            text = (ok and id) and _("Theme installed")
                or (_("Cannot install the theme") .. ": " .. tostring(failed)),
            timeout = 3,
        })
        self:refresh(true)
    end)
end

function App:find_chat_theme(id)
    if type(id) ~= "string" or id == "" then return nil end
    for _, b in ipairs(ChatTheme.BUILTINS()) do
        if b.id == id then return b.theme, b.name end
    end
    if id:sub(1, 5) == "pack:" then
        for _i, pack in ipairs(require("ktui/theme_pack").list()) do
            if pack.id == id then return pack.theme, pack.name end
        end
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
    if meta_id and meta_id ~= "" then return meta_id end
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
    require("ktui/theme").apply_chat_look(theme)
    self.state.chat_theme_applied = ChatTheme.normalize(theme)
end

-- Startup/reload path: resolve and apply the active theme. No selection
-- (or a dangling id) = the schema defaults (ChatTheme.DEFAULTS): the plain
-- chat-look settings retired in the audit R2. Call after apply_settings.
function App:refresh_bubble_theme()
    local id = self:active_bubble_theme_id()
    local theme = id and self:find_chat_theme(id) or nil
    -- An experimental composition can carry its own look; it replaces the
    -- native one only while it is selected (nothing is saved).
    local renderer = require("kt/platform/ext_api").theme(self.state.settings, "list")
    if renderer and renderer.look then
        theme = ChatTheme.normalize(renderer.look)
    end
    self:apply_bubble_theme(theme or ChatTheme.normalize({}))
end

function App:set_chat_bubble_theme(theme_id)
    local path = self.state.current_chat_path
    if path and not Repo.update(path, function(chat)
        local meta = chat.header and chat.header.chat_metadata
        if not meta then return false end
        meta.bubble_theme_id = (theme_id ~= "" and theme_id) or nil
    end) then
        Notify.toast(_("Could not save theme."), "problem")
        return false
    end
    self.state.current_chat_bubble_theme_id = theme_id
    self:refresh_bubble_theme()
    self:refresh(true)
    return true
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
    local _ = require("kt/core/i18n").t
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
    local _ = require("kt/core/i18n").t
    local self_ref = self
    self:choose_file_path(function(file_path)
        if not tostring(file_path):lower():match("%.json$") then
            Notify.toast(_("Please select a .json theme file."), "notice")
            return
        end
        local ok, data = pcall(function()
            local f = io.open(file_path, "r")
            if not f then return nil end
            local content = f:read("*a")
            f:close()
            return Util.decode_json(content)
        end)
        if not ok or type(data) ~= "table" then
            Notify.toast(_("Import failed: invalid theme file."), "problem")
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
            Notify.toast(_("Import failed: invalid theme file."), "problem")
            return
        end
        local themes = Storage.list_chat_themes() or {}
        themes[#themes + 1] = { id = Util.uuid(), name = theme.name, theme = theme }
        Storage.save_chat_themes(themes)
        self_ref:refresh(true)
        Notify.toast(_("Theme imported!") .. " (" .. theme.name .. ")", "done")
    end)
end

-- Export one theme as an ST-format UI-theme .json (the format ST itself
-- imports - only the keys ST understands, rgba colors, chat_display).
function App:export_bubble_theme(id)
    local _ = require("kt/core/i18n").t
    local theme, name = self:find_chat_theme(id)
    if not theme then
        Notify.toast(_("Theme not found."), "problem")
        return
    end
    -- Stock themes use translated display labels but some leave the stored
    -- name empty. Export a named copy; never mutate the built-in descriptor.
    theme = ChatTheme.normalize(theme)
    if theme.name == "" then theme.name = name or _("Theme") end
    local data = ChatTheme.to_st(theme)
    local builtin = tostring(id):match("^builtin:(.+)$")
    local fname = Util.safe_filename(builtin or theme.name) .. ".json"
    self:choose_export_dir(function(dir)
        local okr, res = pcall(function()
            local f = io.open(dir .. "/" .. fname, "w")
            if not f then return nil end
            f:write(require("json").encode(data))
            f:close()
            return dir .. "/" .. fname
        end)
        if okr and res then
            Notify.toast(_("Theme exported to ") .. res, "done")
        else
            Notify.toast(_("Export failed.") .. " " .. tostring(res), "problem")
        end
    end)
end

-- Global default theme (Appearance > Chat > Bubble themes row).
function App:choose_default_bubble_theme()
    local Sheets = require("ktui/sheets")
    local _ = require("kt/core/i18n").t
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
    local draft = self.state.appearance_draft
    if draft and draft.kind == "chat" and draft_page(self.state.page) then
        return ChatTheme.normalize(draft.theme)
    end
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
    if self.state.appearance_draft and self.state.appearance_draft.kind == "chat" and draft_page(self.state.page) then
        return self:appearance_draft_set(key, value)
    end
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
            local ckey = key:match("^colors%.([%w_]+)$")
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

-- Create a draft from the current native look, without applying it.
function App:create_theme()
    return self:appearance_new("chat", "global")
end

-- One theme color row: hex input ("#rrggbb", validated), Clear = inherit
-- the palette again.
function App:prompt_theme_color(key, title)
    local Modals = require("ktui/modals")
    local ChatTheme = require("ktui/chat_theme")
    local _ = require("kt/core/i18n").t
    local self_ref = self
    local current = self:chat_look().colors[key] or ""
    Modals.input(title, current, "#aabbcc", _("Save"), function(text)
        local hex = ChatTheme.hex_color(text)
        if not hex then
            Notify.toast(_("Invalid color") .. " (#rrggbb)", "notice")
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
    local _ = require("kt/core/i18n").t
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
    { section = true, title = N_("Main") },
    { key = "name", title = N_("Name") },
    { key = "model_id", title = N_("Model ID (blank = connection's)") },
    { key = "streaming", title = N_("Streaming"), boolean = true },
    { section = true, title = N_("Generation") },
    { key = "temperature", title = N_("Temperature (0-2, default 0.8)") },
    { key = "max_tokens", title = N_("Max tokens (default 1024)") },
    { section = true, title = N_("Context") },
    { key = "openai_max_context", title = N_("Max context tokens") },
    { key = "stop", title = N_("Stop strings (comma-separated)") },
    { section = true, title = N_("Sampler") },
    { key = "top_p", title = N_("Top P (default 1.0)") },
    { key = "top_k", title = N_("Top K"), numeric = true },
    { key = "top_a", title = N_("Top A"), numeric = true },
    { key = "min_p", title = N_("Min P"), numeric = true },
    { key = "repetition_penalty", title = N_("Repetition penalty"), numeric = true },
    { key = "frequency_penalty", title = N_("Frequency penalty"), numeric = true },
    { key = "presence_penalty", title = N_("Presence penalty"), numeric = true },
    { section = true, title = N_("Advanced") },
    { key = "seed", title = N_("Seed"), numeric = true },
    { key = "n", title = N_("N (choices)"), numeric = true },
    { key = "reasoning_effort", title = N_("Reasoning effort"), choices = { "", "low", "medium", "high", "minimal" } },
    { key = "verbosity", title = N_("Verbosity (GPT-5)"), choices = { "", "low", "medium", "high" } },
    { key = "continue_postfix", title = N_("Continue postfix (appended before resuming)") },
}

-- Keep the preset editor isolated until Save, including nested prompt order.
App.PRESET_DRAFT_TEXT_FIELDS = { "stop", "continue_postfix", "reasoning_effort", "verbosity",
    "continue_nudge_prompt", "impersonation_prompt", "imported_effort", "imported_verbosity" }

function App:present_preset(pre)
    return require("util").tableDeepCopy(pre)
end

-- Utility prompts every chat-completion preset starts with (SillyTavern
-- defaults). Markers resolve dynamically at build time (kt/domain/models), so they
-- carry no content. Identifiers match ST so exports interoperate.
App.DEFAULT_PROMPTS = {
    { identifier = "main", name = N_("Main Prompt"), role = "system",
      content = "Write {{char}}'s next reply. Be proactive, creative, and drive the plot and conversation forward. Stay in character and avoid repetition.", injection_position = 0, injection_depth = 4, forbid_overrides = false, marker = false },
    { identifier = "nsfw", name = N_("Auxiliary Prompt"), role = "system", content = "", injection_position = 0, injection_depth = 4, marker = false },
    { identifier = "jailbreak", name = N_("Post-History Instructions"), role = "system", content = "", injection_position = 0, injection_depth = 4, marker = false },
    { identifier = "enhanceDefinitions", name = N_("Enhance Definitions"), role = "system", content = "", injection_position = 0, injection_depth = 4, marker = false },
    { identifier = "worldInfoBefore", name = N_("World Info (before)"), role = "system", marker = true, system_prompt = false },
    { identifier = "worldInfoAfter", name = N_("World Info (after)"), role = "system", marker = true, system_prompt = false },
    { identifier = "charDescription", name = N_("Char Description"), role = "system", marker = true, system_prompt = false },
    { identifier = "charPersonality", name = N_("Char Personality"), role = "system", marker = true, system_prompt = false },
    { identifier = "scenario", name = N_("Scenario"), role = "system", marker = true, system_prompt = false },
    { identifier = "dialogueExamples", name = N_("Chat Examples"), role = "system", marker = true, system_prompt = false },
    { identifier = "personaDescription", name = N_("Persona Description"), role = "system", marker = true, system_prompt = false },
    { identifier = "chatHistory", name = N_("Chat History"), marker = true, system_prompt = false },
}
for _, prompt in ipairs(App.DEFAULT_PROMPTS) do default_prompt_names[prompt.identifier] = prompt.name end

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
    local _ = require("kt/core/i18n").t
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
    Modals.input(_(field.title), current_text, _(field.title), _("Save"), function(text)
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
    local _ = require("kt/core/i18n").t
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

-- The ST preset already imports/exports this field; expose the actual
-- default and keep reset local to the editable preset until Save.
function App:edit_impersonation_prompt()
    local Modals = require("ktui/modals")
    local draft = self.state.editing_preset
    if not draft then return end
    local current = draft.impersonation_prompt
    if type(current) ~= "string" or current == "" then current = self:default_impersonation_prompt() end
    local function save(value)
        if self.state.editing_preset ~= draft then return end
        local prompt = Util.trim(tostring(value or ""))
        draft.impersonation_prompt = prompt ~= "" and prompt or nil
        self:refresh(true)
    end
    Modals.input(_("Impersonation prompt"), current,
        _("Blank = built-in default"), _("Save"), save, function() save(nil) end,
        true, _("Restore defaults"))
end

function App:save_preset_edit()
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("kt/core/i18n").t
    local draft = self.state.editing_preset
    if not draft then return end
    local name = tostring(draft.name or ""):match("^%s*(.-)%s*$") or ""
    if name == "" then
        Notify.toast(_("Please give the preset a name."), "notice")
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
    local _ = require("kt/core/i18n").t
    local self_ref = self
    if not preset or not (preset.name and preset.name ~= "") then return end
    local fname = Util.safe_filename(preset.name) .. ".json"
    self:choose_export_dir(function(dir)
        local Export = require("kt/files/export")
        local ok, res = Export.preset_to_json(preset, dir .. "/" .. fname)
        if ok then
            Notify.toast(_("Preset exported to ") .. res, "done")
        else
            UIManager:show(InfoMessage:new{ text = _("Export failed: ") .. tostring(res) })
        end
    end)
end

function App:import_preset()
    local _ = require("kt/core/i18n").t
    local self_ref = self
    self:choose_file_path(function(file_path)
        local path = file_path:lower()
        if not path:match("%.json$") then
            Notify.toast(_("Please select a .json preset file."), "notice")
            return
        end
        local Export = require("kt/files/export")
        local preset, err = Export.read_preset_json(file_path)
        if not preset then
            Notify.toast(_("Import failed: ") .. tostring(err), "problem")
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
        local text = _("Preset imported!") .. " (" .. base .. ")"
        local report = self_ref:regex_report(require("kt/domain/regex_engine").preset_scripts(preset))
        UIManager:show(InfoMessage:new{ text = report and (text .. "\n" .. report) or text,
            timeout = not report and 2 or nil })
    end)
end

function App:show_preset_actions(preset)
    local Sheets = require("ktui/sheets")
    local _ = require("kt/core/i18n").t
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
function App:_gen_context(trace, history, trigger)
    local ctx = { inspection = trace, trigger = trigger or "normal" }
    local path = self.state.current_chat_path
    local meta = nil
    if path then
        local header = Storage.chat_header(path)
        meta = header and require("kt/domain/models").from_st_header(header)
        if meta then
            ctx.note_prompt = meta.note_prompt
            ctx.note_depth = meta.note_depth
            ctx.note_interval = meta.note_interval
            ctx.note_position = meta.note_position
            ctx.note_role = meta.note_role
        end
    end
    -- Extensions: prompt blocks (Memory's summary is the first one) and
    -- {{macros}}. Hooks are isolated, so a broken one never breaks a reply.
    local prompt = Events.run_hook("prompt.build", { blocks = {} },
        { path = self.state.current_chat_path }, trace and function(owner, before, after)
            local changed = #before.blocks ~= #after.blocks
            if not changed then
                for i, b in ipairs(before.blocks) do
                    local a = after.blocks[i]
                    if b.text ~= a.text or b.position ~= a.position or b.depth ~= a.depth or b.role ~= a.role then
                        changed = true; break
                    end
                end
            end
            if changed and #trace.hooks < 100 then trace.hooks[#trace.hooks + 1] = tostring(owner or "?") end
        end or nil)
    for _i, block in ipairs(type(prompt) == "table" and prompt.blocks or {}) do
        if type(block.text) == "string" and block.text ~= "" then
            ctx.injections = ctx.injections or {}
            ctx.injections[#ctx.injections + 1] = {
                content = block.text,
                position = block.position or "depth",
                depth = tonumber(block.depth) or 2,
                role = tonumber(block.role) or 0,
            }
        end
    end
    local macros = Extensions.macros({ path = self.state.current_chat_path })
    if next(macros) then ctx.macros = macros end
    if trace then
        for name in pairs(macros) do
            if #trace.macros < 100 then trace.macros[#trace.macros + 1] = tostring(name) end
        end
        table.sort(trace.macros)
        trace.blocks = #(ctx.injections or {})
    end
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
    local ok_wi, wi = pcall(WI.active_context, self, character, history, trigger)
    if not ok_wi then
        require("logger").warn("kotavern: lorebook scan failed:", wi)
    elseif wi then
        ctx.wi_before = wi.before
        ctx.wi_after = wi.after
        ctx.wi_injections = wi.injections
        ctx.wi_slots = wi.slots
        if trace then
            trace.lorebook = wi.selected
            trace.persona_lorebook = wi.persona_lorebook
            trace.lore_count = #(wi.activated or {})
            for _, entry in ipairs(wi.activated or {}) do
                if #trace.lore >= 100 then break end
                trace.lore[#trace.lore + 1] = tostring(entry.uid or "?") ..
                    (entry.comment and entry.comment ~= "" and (" · " .. entry.comment:sub(1, 160)) or "")
            end
        end
    end
    -- Regex scripts (prompt side; display side is App:display_regex)
    ctx.regex_scripts = self:regex_scripts()
    -- Prompt Manager: presets ST com prompts/prompt_order definem o layout
    local ok_preset, preset = pcall(function() return self:active_preset() end)
    if ok_preset and type(preset) == "table" then
        if type(preset.prompts) == "table" then
            ctx.preset = preset
        end
        -- Context budget (Models.enforce_context_budget): trim oldest history
        -- so the prompt fits the model window instead of surfacing a raw API
        -- overflow error.
        ctx.openai_max_context, ctx.openai_max_tokens = require("kt/domain/models").context_limits(preset)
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
    for _, m in ipairs(history or self.state.messages or {}) do
        if m.role ~= "system" and m.hidden ~= true then visible = visible + 1 end
    end
    if visible == 0 then
        ctx.new_chat_starter = true
    end
    return ctx
end

-- {{getvar}} and friends: the chat's variables live in its metadata (as in
-- SillyTavern), the global ones in the settings. Copies, saved after a build.
local function same_vars(a, b)
    a, b = type(a) == "table" and a or {}, type(b) == "table" and b or {}
    for k, v in pairs(a) do if b[k] ~= v then return false end end
    for k, v in pairs(b) do if a[k] ~= v then return false end end
    return true
end

function App:_chat_variables()
    local path = self.state.current_chat_path
    local header = path and Storage.chat_header(path)
    local meta = header and header.chat_metadata
    return meta and meta.variables
end

function App:_load_variables()
    return { ["local"] = copy_vars(self:_chat_variables()),
        global = copy_vars(self.state.settings.global_variables) }
end

function App:_save_variables(vars)
    local path = self.state.current_chat_path
    if path and not same_vars(vars["local"], self:_chat_variables()) then
        Repo.update(path, function(chat)
            local meta = chat.header and chat.header.chat_metadata
            if not meta then return false end
            meta.variables = vars["local"]
        end)
    end
    if not same_vars(vars.global, self.state.settings.global_variables) then
        self.state.settings.global_variables = vars.global
        Storage.save_settings(self.state.settings)
    end
end

-- Build the API message array and surface context trimming once per send.
-- Impersonation uses a final user control turn; ordinary nudges remain system lines.
function App:_build_api_messages(history, instruction, continuation_prefill, trigger, guidance)
    if self.state.extension_session then
        local messages, reason, trace, trimmed = ExtSessions.prompt(self, history, instruction, continuation_prefill, trigger)
        if not messages then
            Notify.toast(_("Could not build the session prompt.") .. " " .. tostring(reason), "problem")
            return nil
        end
        self._context_sources = self._context_sources or setmetatable({}, {__mode="k"})
        self._context_sources[messages] = trace
        if trimmed and not self.state.context_trim_warned then
            self.state.context_trim_warned=true
            Notify.toast(_("History trimmed to fit the model's context window."), "notice")
        end
        return messages
    end
    local PromptBuilder = require("kt/domain/prompt_builder")
    local Extensions = require("kt/platform/extensions")
    local character = self:_resolve_character_data()
    local conn = self.state.current_connection
    local preset = self:active_preset()
    local trace = { hooks = {}, macros = {}, expanded_macros = {}, lore = {}, lore_count = 0,
        history = #history, preset = preset and preset.name,
        character = character.name }
    local context = self:_gen_context(trace, history, trigger)
    context.model = preset and preset.model_id or conn and (conn.model_id or conn.model)
    context.variables = self:_load_variables()
    local persona = self:_place_persona(context, self:_active_persona())
    local cast
    character, history, instruction, cast = Groups.prompt(self, character, history, instruction)
    local messages, trimmed = PromptBuilder.build({
        cast = cast,
        character = character,
        persona = persona,
        history = history,
        context = context,
        model = preset and preset.model_id,
        start_reply_with = conn and conn.start_reply_with,
        instruction = instruction,
        impersonate = trigger == "impersonate",
        guidance = guidance,
        continuation_prefill = continuation_prefill,
    })
    if trigger ~= "impersonate" then self:_save_variables(context.variables) end
    require("kt/files/images").resolve(messages)
    trace.note = type(context.note_prompt) == "string" and context.note_prompt ~= ""
    trace.depth_prompt = type(context.depth_prompt) == "string" and context.depth_prompt ~= ""
    trace.regex = #(context.regex_scripts or {})
    trace.persona = context.user_name
    local used = {}
    for name in pairs(trace.expanded_macros) do
        if #used < 100 then used[#used + 1] = name end
    end
    table.sort(used)
    trace.expanded_macros = used
    -- Weak keys bind provenance to exactly the built array, without retaining
    -- abandoned builds if a request fails its preflight checks.
    self._context_sources = self._context_sources or setmetatable({}, { __mode = "k" })
    self._context_sources[messages] = trace
    if trimmed and not self.state.context_trim_warned then
        self.state.context_trim_warned = true
        Notify.toast(_("History trimmed to fit the model's context window."), "notice")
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
        Notify.toast(_("Chat not fully configured."), "notice")
        return false, "chat not fully configured"
    end

    -- An extension may rewrite what was typed, or hold it back.
    local cancelled
    text, cancelled = Events.run_hook("input", text, { path = self.state.current_chat_path })
    if cancelled then return false, cancelled end
    if type(text) ~= "string" or Util.trim(text) == "" then return false, "empty message" end

    -- Add user message
    local image = self.state.pending_image
    local user_msg = {
        role = "user",
        content = text,
        name = "User",
        send_date = os.time(),
        image = image,
    }
    -- Persist the very same message the active session uses, including id.
    if not self:session():add(user_msg) then return false, "could not save message" end
    self.state.pending_image = nil
    -- Book mode: show the user's message immediately; the reply streams into
    -- the HUD and lands as a reload. The anchor is the message just appended
    -- (1-based index), so the reader lands on it instead of the cover.
    self:_book_mutated({ kind = "user", tail = true,
        anchor = "#m" .. tostring(#self.state.messages) })

    -- Scroll to the new message
    self.state.scroll[self:scroll_key()] = 999999
    self:refresh(true)

    if self.state.current_group then
        Groups.after_user(self)
        return true
    end

    -- Build messages array for API
    local api_messages = self:_build_api_messages(self.state.messages)

    self:_do_generate(api_messages)
    return true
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
    local message = o.message
    if message == "The provider declined this request." or message == "The provider blocked this request." then
        message = _(message)
    end
    local text = tostring(o.prefix or "")
        .. Client.describe_error(o.connection, o.model, info.status, message)
    Storage.append_debug(Client.debug_entry{
        backend = o.backend,
        connection = o.connection,
        model = o.model,
        status = info.status,
        body_bytes = info.body_bytes,
    })
    return text
end

function App:_do_generate(api_messages, opts)
    if not api_messages then return end
    opts = opts or {}
    -- Re-entry guard: never spawn a second concurrent request (two curl
    -- processes writing the same JSONL corrupts both finalizers).
    if self.state.is_generating then
        Notify.toast(_("Already generating. Stop the current response first."), "notice")
        return
    end
    -- Guard: a chat can be open with a stale/removed connection (Regenerate).
    if not self.state.current_connection then
        self.state.loading = nil
        Notify.toast(_("No API connection configured.\nOpen Settings → API Connections to add one."), "problem")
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
            self.state.loading = nil
            Notify.toast(_("No API key configured for this connection.\nOpen the connection editor and paste your key."), "problem")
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

    self:_run_generation(api_messages, opts, use_streaming)
end

function App:generation()
    self._generation = self._generation or Generation.new()
    return self._generation
end

-- Model output -> the text and reasoning that get stored: ST clean-up and
-- interceptors, then the native reasoning channel or inline tags.
function App:_process_reply(text, native_reasoning)
    if self.state.current_group then
        text = require("kt/domain/group").strip_name(text, self.state.current_character)
    end
    text = self:_postprocess_ai(text)
    local reasoning = type(native_reasoning) == "string" and native_reasoning ~= ""
        and native_reasoning or nil
    local s = self.state.settings or {}
    if s.reasoning_auto_parse ~= false then
        local Models = require("kt/domain/models")
        local clean, parsed = Models.extract_reasoning(text, s.reasoning_prefix, s.reasoning_suffix)
        if parsed then
            text, reasoning = clean, reasoning or parsed
        end
    end
    return text, reasoning
end

-- Every request that produces chat text runs through here.
-- opts: regenerate | continue_into (message), impersonate = Persona draft flow,
--       auto_continue_n.
function App:_run_generation(api_messages, opts, streaming)
    opts = opts or {}
    local trace = self._context_sources and self._context_sources[api_messages]
    if trace and trace.budget_exceeded then
        if not opts.impersonate then
            self.state.group_queue, self.state.loading = nil, nil
            self:refresh(true)
        end
        Notify.toast(_("Context budget") .. ": " .. tostring(trace.estimated) .. " > " .. tostring(trace.budget), "problem")
        return
    end
    local Client = require("kt/providers/client")
    local client = Client:new()
    local settings = self.state.settings or {}
    if streaming and settings.stream_chunk_interval then client:set_poll_interval(settings.stream_chunk_interval) end
    client:set_timeouts(settings.api_timeout, settings.stream_timeout)
    client:set_retries(settings.api_retries)

    local kind = (opts.impersonate and "impersonate") or (opts.regenerate and "regenerate")
        or (opts.continue_into and "continue") or "reply"
    local self_ref = self
    self._generation_serial=(self._generation_serial or 0)+1
    local generation_id=self._generation_serial
    local path = self.state.current_chat_path
    local connection = self.state.current_connection
    local round = 0
    client.inspect_request = function(payload, bytes, prepared_messages)
        local job = self:generation().job
        if not job or job.id ~= generation_id or self.state.current_chat_path ~= path then return end
        round = round + 1
        local estimate, role_tokens = require("kt/domain/context_inspector").text_counts(prepared_messages)
        local record = require("kt/domain/context_inspector").capture(payload, bytes, connection, {
            time = os.time(), round = round, kind = kind, provider = connection.provider or "openai",
            model = (job.preset or {}).model_id or connection.model_id,
            estimate = estimate, role_tokens = role_tokens, messages = #prepared_messages, streaming = streaming,
            post_processing = connection.post_processing, sources = trace,
        })
        record.path, record.generation_id, record.status = path, generation_id, "pending"
        self._context_inspection = record
    end
    local flow = opts.impersonate
    local preset = flow and (self:active_preset() or {}) or self:_generation_preset()
    if flow then
        -- The review UI bounds and counts separate requests even on providers
        -- without n support. Never inherit costly chat-wide swipe counts.
        local copy = {}
        for k,v in pairs(preset) do copy[k]=v end
        copy.n = 1
        preset = copy
    end
    return self:generation():start({
        id = generation_id,
        kind = kind,
        session = self:session(),
        target = opts.regenerate or opts.continue_into,
        speaker = flow and flow.name or self.state.current_character,
        speaker_id = flow and "user" or self.state.current_group and self.state.group_speaker or nil,
        messages = api_messages,
        client = client,
        tools = self:_generation_tools(kind,generation_id),
        connection = self.state.current_connection,
        preset = preset,
        -- The user-selected backend for non-streaming requests (default
        -- curl_bg never blocks the UI).
        backend = settings.api_backend or "curl_bg",
        streaming = streaming,
        opts = opts,
        schedule = function(delay, fn) UIManager:scheduleIn(delay, fn) end,
        clock = function() local time = require("ui/time"); return time.to_number(time.now()) end,
        process = function(text, reasoning)
            if not flow then return self_ref:_process_reply(text, reasoning) end
            -- No assistant/group post-processing, reply hooks, or input hooks
            -- while drafting. Input hooks run once on an explicit Send.
            local settings = self_ref.state.settings or {}
            text = tostring(text or "")
            if settings.reasoning_auto_parse ~= false then
                text = require("kt/domain/models").extract_reasoning(text, settings.reasoning_prefix, settings.reasoning_suffix)
            end
            return Util.trim(require("kt/domain/group").strip_name(text,flow.name))
        end,
        on_start = function(job) self_ref:_generation_started(job) end,
        on_progress = function(job, text, reasoning) self_ref:_generation_progress(job, text, reasoning) end,
        on_finish = function(job, result) self_ref:_generation_finished(job, result) end,
    })
end

-- Extension tools, for connections with function calling turned on. Not with
-- prompt post-processing (those endpoints take plain turns only) nor when
-- writing the user's line.
function App:_generation_tools(kind,generation_id)
    local connection = self.state.current_connection or {}
    local Context=require("kt/platform/ext_context")
    local info=Context.connection_info(connection)
    if not info or not info.tools_enabled or kind=="impersonate" then return nil end
    local function context()
        return Events.context({path=self.state.current_chat_path,mode=Context.mode(self),kind=kind,
            generation_id=generation_id,speaker_id=Context.speaker_id(self)})
    end
    return require("kt/platform/ext_api").tools(context(),function()
        local job=self._generation and self._generation.job
        if not job or job.id~=generation_id then return nil end
        return context()
    end)
end

-- The active preset, with the one-time higher limit of "try again".
function App:_generation_preset()
    local preset = self:active_preset() or {}
    local limit = self._max_tokens_once
    if not limit then return preset end
    self._max_tokens_once = nil
    local copy = {}
    for k, v in pairs(preset) do copy[k] = v end
    copy.max_tokens = limit
    return copy
end

-- The request worked but brought no text: usually a reasoning model that
-- spent its whole budget thinking. Offer to raise it.
function App:_report_empty_reply(job, result)
    local retry = {
        label = _("Raise the limit and try again"), icon = "refresh",
        on_tap = function()
            self._max_tokens_once = (tonumber((job.preset or {}).max_tokens) or 1024) + 4096
            local messages = self.state.messages
            if job.kind == "regenerate" then
                self:regenerate_message(#messages)
            elseif job.kind == "continue" then
                self:continue_message(#messages)
            else
                self:generate_reply()
            end
        end,
    }
    local details = {
        label = _("Details"), icon = "info-circle",
        on_tap = function()
            local lines = {
                _("Model") .. ": " .. tostring((job.preset or {}).model_id
                    or (job.connection or {}).model_id or "?"),
                _("Finish reason") .. ": " .. tostring(result.finish or "?"),
                _("Reply tokens") .. ": "
                    .. tostring(result.usage and result.usage.completion_tokens or "?"),
                _("Reasoning characters") .. ": " .. tostring(#(result.reasoning or "")),
            }
            UIManager:show(InfoMessage:new{ text = table.concat(lines, "\n") })
        end,
    }
    local title = _("The reply came back empty")
    if self.state.book_active then
        require("ktui/modals").actions(title, {
            { text = retry.label, callback = retry.on_tap },
            { text = details.label, callback = details.on_tap },
        })
    else
        require("ktui/sheets").show(self, { title = title, actions = { retry, details } })
    end
end

function App:_generation_started(job)
    require("kt/platform/diag").note("generation:start " .. tostring(job.kind))
    require("kt/platform/diag").set("generating", true)
    self.state.is_generating = true
    if job.kind == "impersonate" then
        self:_hold_standby(true)
    else
        self:_book_generation(true)
        self.state.loading = nil
        self.state.stream_buffer = ""
        self._stream_partial_count = 0
        self._last_stream_paint = nil
        self.state.user_scrolled_up = nil
        -- A fresh reply renders with the reasoning blocks collapsed (ST parity).
        self.state.reasoning_open = {}
        self.state.reasoning_full = {}
        if not job.streaming then
            self.state.thinking = true
            self.state.thinking_frame = 0
            self.state.scroll[self:scroll_key()] = 999999
            self:_start_thinking_pulse()
        end
        self:refresh(true)
    end
    Events.emit("generation.started", { path=job.session.path, kind=job.kind,
        generation_id=job.id, message_id=job.message and job.message.id,
        speaker_id=job.speaker_id or require("kt/platform/ext_context").speaker_id(self) })
end

function App:_generation_progress(job, accumulated, reasoning)
    Events.emit("generation.delta", { path = job and job.session.path, text = accumulated,
        generation_id=job and job.id, kind=job and job.kind,
        message_id=job and job.message and job.message.id,
        speaker_id=job and (job.speaker_id or require("kt/platform/ext_context").speaker_id(self)) })
    if job.kind == "impersonate" or self._generation and self._generation.job~=job then return end
    self.state.stream_buffer = accumulated
    -- Book mode: the streaming HUD previews the reply at the bottom of the page.
    self:_book_stream_tick(accumulated, reasoning)
    -- Follow the stream only while the user has not scrolled up to read.
    if not self.state.user_scrolled_up then
        self.state.scroll[self:scroll_key()] = 999999
    end
    -- Repaint at the stream_refresh pace; "still" paints only when done.
    local interval = self:_stream_paint_interval()
    if interval <= 0 then
        self:_refresh_streaming()
    elseif interval < math.huge then
        local now = require("socket").gettime()
        if not self._last_stream_paint or (now - self._last_stream_paint) >= interval then
            self._last_stream_paint = now
            self:_refresh_streaming()
        end
    end
end

function App:_generation_finished(job, result)
    require("kt/platform/diag").note("generation:" .. tostring(result and result.status))
    require("kt/platform/diag").set("generating", false)
    local path = job.session.path
    local status = result.status
    local snapshot = self._context_inspection
    if snapshot and snapshot.generation_id == job.id and snapshot.path == path then
        snapshot.status = status
        local usage = result.usage
        if type(usage) == "table" then
            snapshot.input_tokens = tonumber(usage.prompt_tokens or usage.input_tokens or usage.promptTokenCount)
        end
    end
    self:_stop_thinking_pulse()
    self.state.is_generating = false
    self.state.loading = nil
    self.state.stream_buffer = ""
    -- Book mode: the reply (or its failure) is settled; this hides the HUD and
    -- reloads the book.
    if job.kind == "impersonate" then self:_hold_standby(false) else self:_book_generation(false) end

    local message=result.message
    Events.emit("generation.finished", { path = path, kind = job.kind, status = status,
        generation_id=job.id, message_id=message and message.id,
        swipe_id=message and message.swipe_id, speaker_id=job.speaker_id or require("kt/platform/ext_context").speaker_id(self) })
    if job.kind == "impersonate" then
        local flow = job.opts.impersonate
        local cb = flow.on_result
        flow.on_result = nil
        if cb and flow.verify() then
            local detail = result.text
            if status == "failed" then
                detail = self:report_api_error{prefix=_("API Error: "), connection=job.connection,
                    model=job.preset.model_id or job.connection.model_id, backend=job.backend,
                    message=result.error or _("Unknown error")}
            end
            cb(status, detail)
        end
        return
    end
    if status ~= "done" then Groups.finished(self, status) end
    -- A chat is being left: no screen work for it.
    if status == "cancelled" then return end

    if status == "empty" then
        self:refresh(true)
        self:_report_empty_reply(job, result)
        return
    elseif status == "failed" then
        local text
        if result.storage_error then
            -- The chat still represents the last durable checkpoint. Offer the
            -- unsaved reply separately; do not send it or silently write again.
            text = _("Could not save message.")
            if result.unsaved_text and result.unsaved_text ~= "" and self._opened then
                require("ktui/modals").input(text, result.unsaved_text, nil, _("Copy"), function(value)
                    local input = require("device").input
                    if input and input.setClipboardText then input.setClipboardText(value) end
                end, nil, true)
            end
        elseif result.not_started then
            text = _("Failed to start streaming.")
        else
            local conn = job.connection
            text = self:report_api_error{
                prefix = job.streaming and _("Stream error: ") or _("API Error: "),
                connection = conn,
                model = (job.preset or {}).model_id or conn.model_id,
                backend = job.streaming and "curl_bg" or job.backend,
                message = result.error or _("Unknown error"),
            }
        end
        Notify.toast(text, "problem")
    elseif status == "done" then
        if job.kind == "reply" then
            self.state.scroll[self:scroll_key()] = 999999
        end
        -- finish_reason "length": max_tokens was hit. Auto-Continue chains up
        -- to the target length, otherwise tell the user.
        local continuing = false
        if result.finish == "length" and self.state.current_chat_path == path then
            continuing = self:_maybe_auto_continue(result.message, job.opts, path)
            if not continuing then
                Notify.toast(_("Response was cut by the token limit - use Continue to finish it."), "problem")
            end
        end
        if not continuing then Groups.finished(self, status) end
    else
        self.state.scroll[self:scroll_key()] = 999999
    end
    self:refresh(true)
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
        -- waves degraded the already-frozen bubbles' text (the "blanked
        -- bubbles only on the Kindle" report; the PC/SDL build keeps identical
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
-- Used when switching chats, deleting a chat or closing the app: without it a
-- reply would land in the wrong chat or bring back a deleted file.
function App:_cancel_generation()
    self:_close_impersonation()
    self:_stop_thinking_pulse()
    self:generation():cancel()
end

-- Post-process finished AI output (ST behavior settings): collapse excess
-- newlines and trim trailing incomplete sentences.
function App:_postprocess_ai(text)
    if self.state.extension_session then
        return Events.run_hook("reply", tostring(text or ""), {path=self.state.current_chat_path})
    end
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
    -- An extension may rewrite the model output before it is stored.
    local replaced = Events.run_hook("reply", text, { path = self.state.current_chat_path })
    if type(replaced) == "string" then text = replaced end
    return text
end

function App:_do_stream_message(api_messages, opts)
    self:_run_generation(api_messages, opts, true)
end

-- Stop current generation (streaming or sync)
function App:stop_generation()
    if not self.state.is_generating then return end
    self:_stop_thinking_pulse()
    if not self:generation():stop() then
        self.state.is_generating = false
    end
end

-- === Import ===

-- Generic file picker (PathChooser) for the plugin.
-- Where the device keeps its books: Kobo, Kindle, then anything else.
function App:books_dir()
    local lfs = require("libs/libkoreader-lfs")
    for _i, dir in ipairs({ "/mnt/onboard", "/mnt/us", "/home" }) do
        if lfs.attributes(dir, "mode") == "directory" then return dir end
    end
    return "/"
end

function App:choose_file_path(callback, start_dir, modal)
    local start_path = start_dir or self:books_dir()
    local file_chooser = new_path_chooser{
        modal = modal,
        select_directory = false,
        select_file = true,
        path = start_path,
        onConfirm = function(file_path)
            if not file_path or file_path == "" then return end
            callback(file_path)
        end,
    }
    UIManager:show(file_chooser)
    return file_chooser
end

function App:show_import()
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("kt/core/i18n").t
    self:choose_file_path(function(file_path)
        local ext = file_path:lower():match("%.([^%.]+)$")
        if ext == "charx" then
            self:import_charx(file_path)
        elseif ext == "png" or ext == "json" then
            self:import_cards({ file_path })
        elseif ext == "jsonl" then
            self:import_chat(file_path)
        else
            Notify.toast(_("Unsupported file type. Please use .png, .json, .charx or .jsonl"), "notice")
        end
    end)
end

-- Import one or several card files and say what happened to EACH of them:
-- imported, already in the library, or failed and why. One file gets a short
-- toast; several get a summary list.
function App:import_cards(paths)
    local _ = require("kt/core/i18n").t
    local CardImport = require("kt/files/card_import")
    local dest = Storage.characters_dir()
    require("libs/libkoreader-lfs").mkdir(dest)
    local results = {}
    for _i, path in ipairs(paths) do
        local name = path:match("([^/]+)$") or path
        local ext = path:lower():match("%.([^%.]+)$")
        local result
        if ext == "charx" then
            local ok, imported, err = pcall(function() return require("kt/files/charx").import(path, dest) end)
            if ok and imported then result = { status = "imported", path = imported }
            else result = { status = "failed", reason = tostring(ok and err or imported) } end
        else
            result = CardImport.copy(path, dest)
        end
        result.name = name
        results[#results + 1] = result
    end
    self:refresh_characters()
    self:refresh(true)
    local lines = {}
    local marks = { imported = "✓", duplicate = "=", failed = "✕" }
    for _i, r in ipairs(results) do
        local detail = r.status == "duplicate" and (" · " .. _("already in your library"))
            or r.status == "failed" and (" · " .. tostring(r.reason)) or ""
        lines[#lines + 1] = marks[r.status] .. " " .. r.name .. detail
    end
    if #results == 1 then
        local r = results[1]
        local text = r.status == "imported" and _("Character imported!")
            or r.status == "duplicate" and _("Already in your library.")
            or (_("Could not import this card.") .. "\n" .. tostring(r.reason))
        UIManager:show(InfoMessage:new{ text = text, timeout = r.status == "failed" and 4 or 2 })
    elseif #results > 1 then
        local t = CardImport.tally(results)
        if #lines > 12 then
            local extra = #lines - 12
            for _i = 1, extra do table.remove(lines) end
            lines[#lines + 1] = "… +" .. extra
        end
        require("ktui/modals").info(
            _("Imported: %d · Already there: %d · Failed: %d"):format(t.imported, t.duplicate, t.failed)
            .. "\n\n" .. table.concat(lines, "\n"))
    end
    return results
end

-- Every card in a folder, in one go.
function App:show_import_folder()
    local _ = require("kt/core/i18n").t
    local lfs = require("libs/libkoreader-lfs")
    local self_ref = self
    self:choose_export_dir(function(dir)
        local paths = {}
        for name in lfs.dir(dir) do
            local ext = name:lower():match("%.([^%.]+)$")
            if (ext == "png" or ext == "json" or ext == "charx") and lfs.attributes(dir .. "/" .. name, "mode") == "file" then
                paths[#paths + 1] = dir .. "/" .. name
            end
        end
        table.sort(paths)
        if #paths == 0 then
            Notify.toast(_("No character cards found in this folder."), "notice")
            return
        end
        self_ref:import_cards(paths)
    end)
end

function App:import_charx(file_path)
    local _ = require("kt/core/i18n").t
    local dir = Storage.characters_dir()
    require("libs/libkoreader-lfs").mkdir(dir)
    local path, err = require("kt/files/charx").import(file_path, dir)
    if not path then
        Notify.toast(_("Could not parse character card.") .. "\n" .. tostring(err), "problem")
        return
    end
    self:refresh_characters()
    self:refresh(true)
    Notify.toast(_("Character imported!"), "done")
    return path
end

function App:show_import_chat()
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("kt/core/i18n").t
    self:choose_file_path(function(file_path)
        local ext = file_path:lower():match("%.([^%.]+)$")
        if ext == "jsonl" then
            self:import_chat(file_path)
        else
            Notify.toast(_("Please select a .jsonl chat file."), "notice")
        end
    end)
end

-- === Connection Management ===

-- Connection editor is a canvas page (like the preset editor). The draft
-- lives in `state.editing_connection`; CONNECTION_FIELDS drives the rows.
-- The model can be typed manually OR fetched from the endpoint's /models
-- (SillyTavern "Custom (OpenAI-compatible)" model dropdown parity).
App.CONNECTION_FIELDS = {
    { key = "name", title = N_("Connection name") },
    { key = "base_url", title = N_("API URL (e.g. https://api.openai.com/v1)") },
    { key = "api_key", title = N_("API Key (optional)") },
    { key = "model_id", title = N_("Model ID (manual)") },
    { key = "temperature", title = N_("Temperature (0-2)") },
    { key = "max_tokens", title = N_("Max tokens") },
    { key = "stop", title = N_("Stop strings (comma-separated)") },
    { key = "extra_headers", title = N_("Extra headers (JSON map)") },
    { key = "start_reply_with", title = N_("Start reply with (experimental)") },
    { key = "post_processing", title = N_("Post-processing"), choices = {
        "none", "merge", "semi_strict", "strict", "single_user", } },
    { key = "extended_samplers", title = N_("Extended samplers (top_k/top_a/min_p)"), choices = {
        "on", "off" } },
    { key = "function_calling", title = N_("Function calling (extension tools)"), choices = {
        "on", "off" } },
    { key = "streaming", title = N_("Streaming"), boolean = true },
}

App.PROVIDER_PRESETS = require("kt/providers/presets")

-- One tap fills the address (and the name when empty); the chips of the editor
-- and the full provider list share it.
-- After a provider is chosen the next empty thing is the key: go straight to
-- it instead of handing the user back to the list (local servers need none).
function App:_after_provider_pick(needs_key)
    local draft = self.state.editing_connection
    self:refresh(true)
    if draft and needs_key and (draft.api_key == nil or draft.api_key == "") then
        require("ui/uimanager"):scheduleIn(0.1, function() self:edit_connection_field("api_key") end)
    end
end

function App:apply_provider_preset(p)
    local draft = self.state.editing_connection
    if not draft then return end
    draft.base_url, draft.provider = p.url, nil
    if not draft.name or draft.name == "" then draft.name = (p.name:gsub(" %(.-%)", "")) end
    self:_after_provider_pick(require("kt/providers/client").requires_api_key(p.url))
end

-- One place to choose the provider: grouped by where the model runs, with
-- the fact that decides (does it need a key?).
function App:pick_provider()
    local Sheets = require("ktui/sheets")
    local _ = require("kt/core/i18n").t

    local draft = self.state.editing_connection
    if not draft then return end
    local self_ref = self
    local Client = require("kt/providers/client")
    local cloud, localhost = {}, {}
    local function entry(label, key_needed, checked, on_tap)
        return { label = label, value = key_needed and _("needs a key") or nil, checked = checked, on_tap = on_tap }
    end
    -- Providers with an API of their own come with their address.
    for _i, spec in ipairs(require("kt/providers/registry").list()) do
        if spec.id ~= "openai" and spec.base_url then
            local group = Client.is_loopback(spec.base_url) and localhost or cloud
            local needs_key = Client.requires_api_key(spec.base_url)
            group[#group + 1] = entry(spec.title or spec.id, needs_key, draft.provider == spec.id, function()
                draft.base_url, draft.provider = spec.base_url, spec.id
                if not draft.name or draft.name == "" then draft.name = spec.title or spec.id end
                self_ref:_after_provider_pick(needs_key)
            end)
        end
    end
    for _i, p in ipairs(App.PROVIDER_PRESETS) do
        local needs_key = Client.requires_api_key(p.url)
        local list = Client.is_loopback(p.url) and localhost or cloud
        local label = p.name:gsub(" %(.-%)", "")
        if p.name == "Gemini (OpenAI-compat)" then label = "Gemini · " .. _("OpenAI-compatible") end
        list[#list + 1] = entry(label, needs_key,
            -- Normalized so a hand-typed URL (trailing slash, pasted
            -- /chat/completions) still shows its preset as checked.
            not draft.provider and Client.provider_name(draft.base_url) == p.name,
            function() self_ref:apply_provider_preset(p) end)
    end
    local items = { { header = true, label = _("Remote services") } }
    for _i, item in ipairs(cloud) do items[#items + 1] = item end
    items[#items + 1] = { header = true, label = _("On this device") }
    for _i, item in ipairs(localhost) do items[#items + 1] = item end
    items[#items + 1] = { header = true, label = _("Other") }
    items[#items + 1] = { label = _("Custom address"), value = _("any OpenAI-compatible API"), chevron = true,
        on_tap = function()
            draft.provider = nil
            self_ref:refresh(true)
            require("ui/uimanager"):scheduleIn(0.1, function() self_ref:edit_connection_field("base_url") end)
        end }
    Sheets.show(self, { title = _("Providers"), actions = items })
end

-- A draft of a saved connection. Every field is kept, including the ones this
-- version does not edit (provider, imported or extension fields).
function App:present_connection(c)
    local draft = {}
    for key, value in pairs(c) do draft[key] = value end
    return draft
end

-- Which API family the draft speaks; only offered when more than one exists.
function App:pick_api_type()
    local Sheets = require("ktui/sheets")
    local Providers = require("kt/providers/registry")
    local _ = require("kt/core/i18n").t

    local draft = self.state.editing_connection
    if not draft then return end
    local current = Providers.for_connection(draft).id
    local items = {}
    for _i, spec in ipairs(Providers.list()) do
        items[#items + 1] = {
            label = spec.title or (spec.id == "openai" and _("OpenAI-compatible")) or spec.id,
            checked = spec.id == current,
            on_tap = function()
                draft.provider = spec.id ~= "openai" and spec.id or nil
                self:refresh(true)
            end,
        }
    end
    Sheets.show(self, { title = _("API type"), actions = items })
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
    local _ = require("kt/core/i18n").t

    local draft = self.state.editing_connection
    if not draft then return end
    if key == "function_calling" and not require("kt/providers/registry").supports_tools(draft) then return end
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
    Modals.input(_(field.title), current_text, _(field.title), _("Save"), function(text)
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
    local _ = require("kt/core/i18n").t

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
    client:list_models(draft, function(models, err)
        if not models then
            local status = (Client.last_http or {}).status
            local reason = status == 404 and _("No model list at this address. Enter the model ID manually.")
                or require("ktui/screens/connections").reason(err, status, true)
            Notify.toast(self_ref:report_api_error{
                    prefix = _("Could not list models: "),
                    connection = { base_url = draft.base_url, api_key = draft.api_key },
                    model = draft.model_id,
                    backend = "curl_sync(models)",
                    message = reason,
                }, "problem")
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
    local _ = require("kt/core/i18n").t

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
    local _ = require("kt/core/i18n").t

    local conn
    for _, c in ipairs(Storage.list_connections()) do
        if c.id == pr.connection_id then conn = c break end
    end
    if not conn then
        Notify.toast(_("This profile's connection no longer exists."), "problem")
        return
    end
    self.state.current_connection = conn
    self.state.current_chat_preset_id = pr.preset_id
    -- Persist both selections into the open chat's metadata.
    local path = self.state.current_chat_path
    if path then
        Repo.update(path, function(chat)
            local meta = chat.header and chat.header.chat_metadata
            if not meta then return false end
            meta.connection_id = conn.id
            if pr.preset_id then
                meta.preset_id = pr.preset_id
            end
        end)
    end
    self:refresh(true)
end

function App:switch_profile()
    local Sheets = require("ktui/sheets")
    local InfoMessage = require("ui/widget/infomessage")
    local _ = require("kt/core/i18n").t

    local profiles = Storage.list_profiles()
    if #profiles == 0 then
        Notify.toast(_("No profiles yet - save one from this menu first."), "notice")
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
    local _ = require("kt/core/i18n").t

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
    local _ = require("kt/core/i18n").t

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
            pending.after, function(ok, notes)
                if not is_current() then return end
                if ok and type(notes) == "table" then
                    notes.repo = pending.repo
                    pending.notes = Notice.notes_for_transition(
                        notes, pending.before, pending.after, pending.repo)
                    local repo = Util.trim(tostring(s.update_repo or ""))
                    if repo == "" then repo = Update.default_repo() end
                    local reuse = repo == pending.repo and Update.normalize_channel(s.update_channel) == notes.channel
                    if reuse then
                        notes.fetched_at = os.time()
                        s.update_notes_cache = notes
                    end
                    if pending.notes or reuse then Storage.save_settings(s) end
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

-- A Stable check already received the release body, even if there is no update.
local function cache_checked_release(settings, repo, entry, installed, newer)
    if entry.channel ~= "stable" or type(entry.body) ~= "string"
        or (not newer and entry.version ~= installed.version) then return end
    settings.update_notes_cache = {
        channel = "stable",
        repo = repo,
        target = newer and "new" or "installed",
        title = (entry.name and entry.name ~= "") and entry.name or entry.tag,
        version = entry.version,
        tag = "v" .. entry.version,
        body = entry.body,
        items = {},
        truncated = false,
        fetched_at = os.time(),
    }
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
                    entry = { channel = res.channel, version = res.version, commit = res.commit, full_commit = res.full_commit },
                }
            end
        end
        record_update_check(s, channel)
        record_update_entry(s, channel, {
            channel = res.channel,
            version = res.version,
            commit = res.commit,
            full_commit = res.full_commit,
            tag = Update.entry_tag(res),
        })
        cache_checked_release(s, repo, res, installed, Update.is_newer(res, installed))
        Storage.save_settings(s)
        local prompt = comparison and Update.should_prompt(res, comparison, s)
        if not prompt then return end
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
    local Update = require("kt/update/update")
    local s = self.state.settings
    local old_build, old_expected = s.installed_build, s.build_expected_install
    local previous_build = Update.installed_build(old_build)
    local previous_identity = s.build_fingerprint
    local interrupted_scan = self._build_notice_scanning
    if interrupted_scan then
        self._build_notice_token = (self._build_notice_token or 0) + 1
        self._build_notice_scanning = false
    end
    local data_dir = Storage.data_dir()
    local function persist(version)
        s.installed_build = {
            channel = entry.channel,
            version = version,
            commit = entry.commit,
            full_commit = entry.full_commit,
        }
        s.build_expected_install = nil
        local identity = require("kt/update/build_identity").fingerprint(Constants.PLUGIN_DIR, nil, data_dir)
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
        return Storage.save_settings(s)
    end
    Modals.status(_("Downloading update…"))
    UIManager:forceRePaint()
    local ok, ver = Update.install(entry, { data_dir = data_dir, persist = persist })
    Modals.close_status()
    if not ok then
        s.installed_build, s.build_expected_install = old_build, old_expected
        if interrupted_scan and self._opened then self:_start_build_notice() end
        self.state.update_status = tostring(ver)
        Notify.toast(tostring(ver), "problem")
        self:refresh(true)
        if on_done then on_done(false, tostring(ver)) end
        return
    end
    self.state.update_status = _("Up to date")
    self:_confirm_install(ver)
    if on_done then on_done(true, tostring(ver)) end
end

-- The restart offer. Over the native reader the canvas sheet would be
-- painted UNDER it (invisible), so the native dialog is used there.
function App:_confirm_install(version)
    local _ = require("kt/core/i18n").t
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
    local _ = require("kt/core/i18n").t
    local Update = require("kt/update/update")
    if Update.normalize_channel(self.state.settings and self.state.settings.update_channel) == "commits" then
        return _("Commits")
    end
    return _("Stable")
end

function App:choose_update_channel()
    local _ = require("kt/core/i18n").t
    local Update = require("kt/update/update")
    self:choose_setting("update_channel", _("KOTavern updates"), {
        { label = _("Stable releases"), value = "stable", icon = "check" },
        { label = _("Latest commits"), value = "commits", icon = "bolt" },
    }, function()
        self.state.update_status = nil
        if self.state.settings.update_auto_check ~= false then
            self:_schedule_update_check()
        end
    end, Update.normalize_channel(self.state.settings.update_channel))
end

function App:prompt_update_repo()
    local Modals = require("ktui/modals")
    local _ = require("kt/core/i18n").t
    local self_ref = self
    local Update = require("kt/update/update")
    local current = Util.trim(tostring(self.state.settings.update_repo or ""))
    if current == "" then
        current = Update.default_repo()
    end
    Modals.input(_("Repository"), current,
        "owner/name", _("Save"), function(text)
        text = Util.trim(tostring(text or ""))
        local repo = text ~= "" and text or Update.default_repo()
        if repo ~= current then
            local settings = self_ref.state.settings
            settings.update_checked_by_channel = nil
            settings.update_entries_by_channel = nil
            settings.update_last_entry = nil
            settings.update_notes_cache = nil
            settings.update_skip_version = nil
            settings.update_snooze_until = nil
            self_ref.state.update_status = nil
        end
        self_ref.state.settings.update_repo = text
        Storage.save_settings(self_ref.state.settings)
        self_ref:refresh(true)
    end)
end

function App:check_updates_now()
    local Modals = require("ktui/modals")
    local InfoMessage = require("ui/widget/infomessage")
    local Sheets = require("ktui/sheets")
    local _ = require("kt/core/i18n").t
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
        Notify.toast(tostring(res), "problem")
        self:refresh(true)
        return
    end
    record_update_check(s, Update.normalize_channel(s.update_channel))
    record_update_entry(s, Update.normalize_channel(s.update_channel), {
        channel = res.channel,
        version = res.version,
        commit = res.commit,
        full_commit = res.full_commit,
        tag = Update.entry_tag(res),
    })
    local installed = Update.installed_build(s.installed_build)
    local newer = Update.is_newer(res, installed)
    cache_checked_release(s, repo, res, installed, newer)
    Storage.save_settings(s)
    if not newer then
        self.state.update_status = _("Up to date")
        Notify.toast(_("Up to date"), "done")
        self:refresh(true)
        return
    end
    local tag = res.channel == "commits" and ("commits " .. tostring(res.commit or ""))
        or ("v" .. tostring(res.version or "?"))
    self.state.update_status = tag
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
        local checks = settings.update_checked_by_channel
        local checked = type(checks) == "table" and tonumber(checks[want_channel])
        local fetched = tonumber(cache.fetched_at)
        -- A history fetch can see a newer head than our last update check.
        if not (checked and fetched and fetched > checked) and tostring(cache.tag or "") ~= entry.tag then
            return true
        end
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
    local draft = self.state.appearance_draft
    if draft and draft.kind == "book" and draft_page(self.state.page) then
        return BookTheme.normalize(draft.theme)
    end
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

-- An extension task changed its static status line, not the document.
function App:refresh_task_indicator(path)
    if not self.view or path ~= self.state.current_chat_path then return end
    if self.state.book_active then
        local session = require("kt/modes/book/session")
        if session.app() == self and session.chat_path() == path then
            require("kt/modes/book/bar").refresh(session.ui())
        end
    elseif self.state.page == "chat" and self.view.dimen then
        local r = self.view.dimen
        self:refresh(false, { x = r.x, y = r.y, w = r.w, h = require("ktui/header").height(self.view) })
    end
end

-- Extension-owned data may affect a display hook, book HTML or live bar.
-- Use the normal Book debounce instead of rebuilding underneath generation.
function App:refresh_extension_display()
    self:bump_display()
    self:refresh(true)
    local Session = require("kt/modes/book/session")
    if Session.is_active() and Session.chat_path() == self.state.current_chat_path then
        Session.on_chat_changed(Session.chat_path(), { kind = "mutation", tail = false, refresh_chrome = true })
    end
end

-- Dynamic extension theme data may change the document or its live bar.
function App:invalidate_book_theme()
    local Session = require("kt/modes/book/session")
    if Session.is_active() and require("kt/platform/ext_api").theme(self.state.settings, "book") then
        Session.on_chat_changed(Session.chat_path(), { kind = "theme", tail = false })
    end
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
    local _ = require("kt/core/i18n").t
    local self_ref = self
    self:choose_file_path(function(file_path)
        local ext = (file_path:lower():match("%.([^%.]+)$") or "")
        if ext ~= "png" and ext ~= "jpg" and ext ~= "jpeg" and ext ~= "webp" then
            Notify.toast(_("Please select an image file (.png, .jpg, .webp)."), "notice")
            return
        end
        local draft = self_ref.state.appearance_draft
        if draft and draft.kind == "book" and draft_page(self_ref.state.page) then
            local src = io.open(file_path, "rb")
            if not src then Notify.toast(_("Could not read the image."), "problem"); return end
            src:close()
            draft.cover_source = file_path
            self_ref:appearance_draft_set("cover_image_custom", file_path)
            self_ref:appearance_draft_set("cover_image", "custom")
            return
        end
        local dest = Storage.covers_dir() .. "/" .. Util.uuid() .. "." .. ext
        local src = io.open(file_path, "rb")
        if not src then
            Notify.toast(_("Could not read the image."), "problem")
            return
        end
        local content = src:read("*a")
        src:close()
        local out = io.open(dest, "wb")
        if not out then
            Notify.toast(_("Could not save the image."), "problem")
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
    if self.state.appearance_draft and self.state.appearance_draft.kind == "book" and draft_page(self.state.page) then
        return self:appearance_draft_set(key, value)
    end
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
            local applied
            if self.state.current_chat_book_theme_id
                and self.state.current_chat_book_theme_id ~= "" then
                applied = self:set_chat_book_theme(copy_id)
            else
                applied = self:apply_book_theme_id(copy_id)
            end
            if applied then self:set_book_theme_key(key, value) end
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
    local old = self.state.settings.book_theme_id
    self.state.settings.book_theme_id = id
    if not Storage.save_settings(self.state.settings) then
        self.state.settings.book_theme_id = old
        Notify.toast(_("Could not save theme."), "problem")
        return false
    end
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
    local path = self.state.current_chat_path
    if path and not Repo.update(path, function(chat)
        local meta = chat.header and chat.header.chat_metadata
        if not meta then return false end
        meta.book_theme_id = (theme_id ~= "" and theme_id) or nil
    end) then
        Notify.toast(_("Could not save theme."), "problem")
        return false
    end
    self.state.current_chat_book_theme_id = theme_id
    self:refresh_book_theme()
    self:refresh(true)
    return true
end

-- === Appearance: scope-aware hub (the redesign) ==========================
-- A draft is independent of the active theme. Applying a saved theme to
-- this chat or setting the default is an explicit, separate action.

function App:appearance_has_chat()
    return self.state.current_chat_path ~= nil and (self.state.page == "chat"
        or self.state.in_chat_context == true)
end

function App:_chat_scope_look(scope)
    local id = scope == "chat" and self:active_bubble_theme_id() or self.state.settings.bubble_theme_id
    return ChatTheme.normalize(id and self:find_chat_theme(id) or {})
end

function App:_book_scope_look(scope)
    local BookTheme = require("kt/modes/book/theme")
    local id = scope == "chat" and self:active_book_theme_id() or self.state.settings.book_theme_id
    local entry = id and self:find_book_theme(id)
    return entry and BookTheme.normalize(entry.theme) or BookTheme.from_settings(self.state.settings)
end

-- A draft never writes settings, conversation metadata or the theme store.
-- Built-ins and packages are immutable; a new named copy can be saved.
local function draft_schema(kind)
    return kind == "book" and require("kt/modes/book/theme") or ChatTheme
end

local function draft_store(kind)
    if kind == "book" then return Storage.list_book_themes, Storage.save_book_themes end
    return Storage.list_chat_themes, Storage.save_chat_themes
end

function App:appearance_edit_candidate(kind, entry, scope, force_copy)
    if kind ~= "book" and kind ~= "chat" then return false end
    scope = scope or (self:appearance_has_chat() and "chat" or "global")
    if scope == "chat" and not self:appearance_has_chat() then scope = "global" end
    local schema = draft_schema(kind)
    entry = entry or {}
    local theme = schema.normalize(entry.theme or (kind == "book" and self:_book_scope_look(scope) or self:_chat_scope_look(scope)))
    local id = entry.id
    local list = draft_store(kind)
    local editable = false
    for _, item in ipairs(list() or {}) do if item.id == id then editable = true; break end end
    local base_name = entry.name or (theme.name ~= "" and theme.name) or _("Default look")
    local copy = not editable or force_copy == true
    local name = copy and (base_name .. " " .. _("(copy)")) or base_name
    if not id then name = _("My theme") end
    theme.name = name
    local draft = {kind=kind, id=not copy and id or nil, base_name=base_name,
        name=name, theme=theme, scope=scope, copy=copy, page=1}
    self:navigate(kind == "book" and "appearance_book_edit" or "appearance_chat_edit", {appearance_draft=draft})
    return true
end

function App:appearance_open_editor(kind, scope, id, force_copy)
    scope = scope or (self:appearance_has_chat() and "chat" or "global")
    if scope == "chat" and not self:appearance_has_chat() then scope = "global" end
    local explicit = id ~= nil
    local scoped_id
    if kind == "book" then
        scoped_id = scope == "chat" and self:active_book_theme_id() or self.state.settings.book_theme_id
    else
        scoped_id = scope == "chat" and self:active_bubble_theme_id() or self.state.settings.bubble_theme_id
    end
    id = id or scoped_id
    if scope == "chat" and not explicit then force_copy = true end
    local entry
    if kind == "book" then entry = id and self:find_book_theme(id)
    elseif id then
        local theme, name = self:find_chat_theme(id)
        if theme then entry = { id=id, theme=theme, name=name } end
    end
    return self:appearance_edit_candidate(kind, entry, scope, force_copy)
end

function App:appearance_draft_set(key, value)
    local d = self.state.appearance_draft
    if not d or not draft_page(self.state.page) then return false end
    local schema = draft_schema(d.kind)
    local theme = schema.normalize(d.theme)
    local color = key:match("^colors%.([%w_]+)$")
    if color and d.kind == "chat" then theme.colors[color] = value
    else theme[key] = value end
    if d.kind == "book" and key ~= "preset" and key ~= "name" then theme.preset = "custom" end
    d.theme = schema.normalize(theme)
    d.name = d.theme.name
    if key == "cover_image_custom" and value ~= d.cover_source then d.cover_source = nil end
    self:refresh(true)
    return true
end

function App:appearance_draft_apply_book_preset(id)
    local d = self.state.appearance_draft
    if not d or d.kind ~= "book" or not draft_page(self.state.page) then return false end
    local BookTheme = require("kt/modes/book/theme")
    for _, preset in ipairs(BookTheme.PRESETS()) do
        if preset.id == id then
            local theme = BookTheme.normalize(preset.theme)
            theme.name, theme.labels, theme.preset = d.name, d.theme.labels, id
            d.theme, d.cover_source = theme, nil
            self:refresh(true)
            return true
        end
    end
    return false
end

function App:appearance_draft_reset(key)
    local d = self.state.appearance_draft
    if not d then return false end
    local schema = draft_schema(d.kind)
    if key then
        local color = key:match("^colors%.([%w_]+)$")
        return self:appearance_draft_set(key, color and schema.DEFAULTS.colors[color] or schema.DEFAULTS[key])
    end
    local theme = schema.normalize({})
    theme.name = d.name
    if d.kind == "book" then theme.labels = d.theme.labels end
    d.theme, d.cover_source = theme, nil
    self:refresh(true)
    return true
end

function App:appearance_draft_cancel()
    self.state.appearance_draft = nil
    return self:go_back(true)
end

local function save_draft_cover(d, theme)
    if d.kind ~= "book" or not d.cover_source or theme.cover_image_custom ~= d.cover_source then return true end
    if theme.cover_image ~= "custom" then theme.cover_image_custom = ""; return true end
    local src = io.open(d.cover_source, "rb")
    if not src then return false end
    local ext = d.cover_source:lower():match("%.([%w]+)$")
    if not ext or not ({png=true,jpg=true,jpeg=true,webp=true})[ext] then src:close(); return false end
    local dest = Storage.covers_dir() .. "/" .. Util.uuid() .. "." .. ext
    local out = io.open(dest, "wb")
    if not out then src:close(); return false end
    local ok = true
    while true do
        local chunk = src:read(65536)
        if not chunk then break end
        if not out:write(chunk) then ok = false; break end
    end
    src:close()
    if not out:close() then ok = false end
    if not ok then os.remove(dest); return false end
    theme.cover_image_custom = dest
    return true, dest
end

function App:appearance_draft_save()
    local d = self.state.appearance_draft
    if not d or not draft_page(self.state.page) then return false end
    local schema = draft_schema(d.kind)
    local theme = schema.normalize(d.theme)
    theme.name = tostring(d.name or theme.name):gsub("^%s+", ""):gsub("%s+$", "")
    if theme.name == "" then Notify.toast(_("Theme name"), "notice"); return false end
    local ok, cover = save_draft_cover(d, theme)
    if not ok then Notify.toast(_("Could not save the image."), "problem"); return false end
    local list, save = draft_store(d.kind)
    local items, found = {}, false
    local id = d.id or Util.uuid()
    for _, item in ipairs(list() or {}) do
        if item.id == id then
            items[#items+1] = {id=id, name=theme.name, theme=theme}
            found = true
        else items[#items+1] = item end
    end
    if d.id and not found then
        if cover then os.remove(cover) end
        Notify.toast(_("Theme not found."), "problem")
        return false
    end
    if not found then items[#items+1] = {id=id,name=theme.name,theme=theme} end
    if not save(items) then
        if cover then os.remove(cover) end
        Notify.toast(_("Could not save theme."), "problem")
        return false
    end
    self.state.appearance_draft = nil
    -- Existing themes may already be referenced. Saving them updates those references;
    -- a new theme is never applied until the user chooses Apply separately.
    if d.kind == "book" and self:active_book_theme_id() == id then self:refresh_book_theme()
    elseif d.kind == "chat" and self:active_bubble_theme_id() == id then self:refresh_bubble_theme() end
    require("ktui/screens/appearance").open_details(self, d.kind, id, d.scope)
    return true
end

-- Apply a named look in a scope (the chooser rows).
function App:appearance_apply(kind, id, scope)
    scope = scope or "global"
    if scope == "chat" and not self:appearance_has_chat() then return false end
    if kind == "book" then
        if not self:find_book_theme(id) then return false end
    elseif kind == "chat" then
        if not self:find_chat_theme(id) then return false end
    else return false end
    if kind == "book" then
        if scope == "chat" then return self:set_chat_book_theme(id) end
        return self:apply_book_theme_id(id)
    end
    if scope == "chat" then return self:set_chat_bubble_theme(id) end
    local old = self.state.settings.bubble_theme_id
    self.state.settings.bubble_theme_id = id
    if not Storage.save_settings(self.state.settings) then
        self.state.settings.bubble_theme_id = old
        Notify.toast(_("Could not save theme."), "problem")
        return false
    end
    self:refresh_bubble_theme()
    self:refresh(true)
    return true
end

function App:appearance_follow_default(kind)
    if not self:appearance_has_chat() then return false end
    if kind == "book" then return self:set_chat_book_theme("") end
    return self:set_chat_bubble_theme("")
end

-- New themes start from the current native appearance, but exist only on save.
function App:appearance_new(kind, scope)
    return self:appearance_edit_candidate(kind, nil, scope, true)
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
    local _ = require("kt/core/i18n").t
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
    local _ = require("kt/core/i18n").t
    local self_ref = self
    self:choose_file_path(function(file_path)
        if not tostring(file_path):lower():match("%.json$") then
            Notify.toast(_("Please select a .json theme file."), "notice")
            return
        end
        local ok, data = pcall(function()
            local f = io.open(file_path, "r")
            if not f then return nil end
            local content = f:read("*a")
            f:close()
            return Util.decode_json(content)
        end)
        if not ok or type(data) ~= "table" then
            Notify.toast(_("Import failed: invalid theme file."), "problem")
            return
        end
        local BookTheme = require("kt/modes/book/theme")
        local theme = BookTheme.normalize(type(data.theme) == "table" and data.theme or data)
        if theme.name == "" then
            theme.name = tostring(file_path):match("([^/\\]+)%.json$") or ""
        end
        if theme.name == "" then
            Notify.toast(_("Import failed: invalid theme file."), "problem")
            return
        end
        local themes = Storage.list_book_themes() or {}
        themes[#themes + 1] = { id = Util.uuid(), name = theme.name, theme = theme }
        Storage.save_book_themes(themes)
        self_ref:refresh(true)
        Notify.toast(_("Theme imported!") .. " (" .. theme.name .. ")", "done")
    end)
end

-- Export one book look as a .json (our own format: the full schema).
function App:export_book_theme(id)
    local _ = require("kt/core/i18n").t
    local entry = self:find_book_theme(id)
    if not entry then
        Notify.toast(_("Theme not found."), "problem")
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
            Notify.toast(_("Theme exported to ") .. res, "done")
        else
            Notify.toast(_("Export failed.") .. " " .. tostring(res), "problem")
        end
    end)
end

-- The global default look (Appearance > Book appearance > Default look).
function App:choose_default_book_theme()
    local Sheets = require("ktui/sheets")
    local _ = require("kt/core/i18n").t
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

-- Same draft editor for new book themes.
function App:create_book_theme()
    return self:appearance_new("book", "global")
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
    local _ = require("kt/core/i18n").t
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
            self_ref:appearance_open_editor("book", "global", id, true)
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
    local _ = require("kt/core/i18n").t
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
                self_ref:appearance_open_editor("book", "global", id, true)
            end,
        },
        {
            label = _("Export theme"), icon = "upload",
            on_tap = function() self_ref:export_book_theme(id) end,
        },
    }
    local names = { ["builtin:default"] = _("Default"), ["builtin:novel"] = _("Novel"),
        ["builtin:compact"] = _("Compact") }
    Sheets.show(self, { title = names[id] or builtin.name or _("Theme"), actions = actions })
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
    local _ = require("kt/core/i18n").t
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
    local _ = require("kt/core/i18n").t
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
    local _ = require("kt/core/i18n").t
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
            if rel == Backup.MANIFEST_NAME then
                -- A previous restore left its manifest in this data folder.
            elseif rel:sub(-1) == "/" then
                entries[#entries + 1] = { name = rel }
            else
                entries[#entries + 1] = { name = rel, path = root .. "/" .. rel }
            end
        end
        local file_count = 0
        for _, rel in ipairs(files) do
            if rel ~= Backup.MANIFEST_NAME and rel:sub(-1) ~= "/" then file_count = file_count + 1 end
        end
        entries[#entries + 1] = { name = Backup.MANIFEST_NAME, data = Backup.manifest(file_count) }
        local zip = dir .. "/kotavern-backup-" .. os.date("%Y-%m-%d-%H%M") .. ".zip"
        local ok, err = Backup.zip_write(zip, entries)
        Modals.close_status()
        if not ok then
            Notify.problem{ what = _("Export failed: ") .. tostring(err),
                kept = _("Your data was not changed."),
                next_step = _("Check the free space on the device and try again.") }
        else
            Notify.toast(_("Backup complete") .. "\n" .. zip, "done")
        end
        self_ref:refresh(true)
    end)
end

function App:import_backup()
    local Modals = require("ktui/modals")
    local InfoMessage = require("ui/widget/infomessage")
    local Sheets = require("ktui/sheets")
    local _ = require("kt/core/i18n").t
    local self_ref = self
    self:choose_import_file(function(path)
        if not path:lower():match("%.zip$") then
            Notify.toast(_("Invalid backup file."), "problem")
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
            Notify.toast(_("Invalid backup file."), "problem")
            return
        end
        -- Keep the selected archive identifiable at the destructive step.
        -- Bound the display only (not the path used to restore); keep the
        -- suffix too, since backups with similar names may differ by date.
        local name = (path:match("[^/]+$") or path):gsub("%c", " ")
        if #name > 70 then
            local tail = name:sub(-25):gsub("^[\128-\191]+", "")
            name = require("ktui/widgets").truncate(name, 45) .. tail
        end
        local details = name
        if type(manifest.date) == "string"
            and manifest.date:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$") then
            details = details .. "\n" .. manifest.date:gsub("T", " "):gsub("Z$", " UTC")
        end
        Sheets.confirm(self_ref, {
            title = _("Import backup"),
            text = details .. "\n\n" .. _("Replace all current data with this backup?"),
            ok_label = _("Restore"),
            danger = true,
            on_ok = function()
                local backup_dir = parent .. "/kotavern.backup"
                os.execute("rm -rf '" .. backup_dir:gsub("'", "'\"'\"'") .. "'")
                if not os.rename(root, backup_dir) then
                    Notify.problem{ what = _("Operation failed: ") .. root,
                        kept = _("Your current data was not changed."),
                        next_step = _("Check the free space on the device and try again.") }
                    return
                end
                if not os.rename(stage, root) then
                    os.rename(backup_dir, root)
                    Notify.problem{ what = _("Operation failed: ") .. root,
                        kept = _("Your current data was restored."),
                        next_step = _("Check the free space on the device and try again.") }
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
    local _ = require("kt/core/i18n").t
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
            elseif err == "occupied" then
                msg = _("The destination already contains KOTavern data.")
            elseif err == "copy" then
                msg = _("Operation failed: ") .. dir
            end
            Notify.toast(msg, err == "same" and "notice" or "problem")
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
    if appearance_page(self.state.page) then
        leave_appearance(self)
        self.state.editing_theme_id, self.state.editing_book_theme_id = nil, nil
        self.state.in_chat_context = false
    end
    Modes.leave(self, "navigation")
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
    self:navigate("chats")
end

-- Debug Mode gate: triple-tapping "Installed" on Updates arms debug mode.
function App:show_settings()
    self:navigate("settings")
end

function App:show_library()
    self:navigate("library")
end

-- Library > Characters: the full list, with search, filters and paging.
function App:show_characters()
    self:navigate("characters")
end

-- Cards and chats share a picker. Other formats use their own Library sections.
function App:show_import_menu()
    local Sheets = require("ktui/sheets")
    Sheets.show(self, { title = _("Import"), actions = {
        { label = _("Character card or chat"), sublabel = _("Card: PNG, JSON, CHARX · Chat: JSONL"),
          icon = "download", on_tap = function() self:show_import() end },
        { label = _("Folder of cards"), icon = "folder", on_tap = function() self:show_import_folder() end },
        { header = true, label = _("Library → Lorebooks / Presets") },
    } })
end

function App:show_connections()
    self:navigate("connections")
end

return App
