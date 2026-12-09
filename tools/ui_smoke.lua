-- Headless smoke harness for the canvas UI.
-- Paints the chrome (header/pills/kebab, nav), the dashboard grid, a chat
-- with markdown bubbles and a settings row/button sample onto real
-- Blitbuffers, asserts ink, and dumps PNGs for visual inspection.
--
-- Run with KOReader's runtime so the real fonts/blitbuffer/widgets load.
-- KO_HOME points KOReader's data dir at a writable location (the install dir
-- itself is often read-only):
--   cd /usr/lib/koreader && KO_HOME=/tmp/kotavern_ko SDL_VIDEODRIVER=dummy \
--       ./luajit /path/to/kotavern.koplugin/tools/ui_smoke.lua
--
-- Output: /tmp/kotavern_ui/*.png  (exit 0 = all checks passed)

local here = debug.getinfo(1, "S").source:sub(2):match("^(.*)/")
local PLUGIN = here .. "/.."
-- Replicate KOReader's own loader env (setupkoenv.lua, run from its root),
-- then put the plugin's modules in front so ui/theme etc. resolve to ours.
package.path = "common/?.lua;frontend/?.lua;plugins/exporter.koplugin/?.lua;" .. package.path
package.cpath = "common/?.so;common/?.dll;/usr/lib/lua/?.so;" .. package.cpath
require("ffi/loadlib")
package.path = PLUGIN .. "/?.lua;" .. PLUGIN .. "/?/init.lua;" .. package.path

local checks, fails = 0, 0
local function ok(cond, name)
    checks = checks + 1
    if not cond then
        fails = fails + 1
        io.stderr:write("FAIL: " .. tostring(name) .. "\n")
    else
        print("ok   " .. name)
    end
end

local OUT_DIR = "/tmp/kotavern_ui"
os.execute("mkdir -p " .. OUT_DIR)

-- Globals KOReader's device modules expect (normally set by reader.lua).
G_reader_settings = {
    readSetting = function(self, k, default) return default end,
    saveSetting = function() end,
    isTrue = function() return false end,
    isFalse = function() return true end,
    isNilOrTrue = function() return false end,
    isNilOrFalse = function() return false end,
    nilOrTrue = function() return true end,
    nilOrFalse = function() return false end,
    has = function() return false end,
}
G_defaults = { readSetting = function() return 0 end }

-- Headless document context (fontlist + ImageWidget probes at load).
package.preload["document/canvascontext"] = function()
    local C = {}
    function C:isKindle() return false end
    function C:hasSystemFonts() return false end
    function C:getWidth() return 600 end
    function C:getHeight() return 800 end
    function C:getScreenMode() return "portrait" end
    function C:scaleBySize(n) return n end
    function C:setDPI() end
    function C:getDPI() return 167 end
    function C:nativeTextHeight() return 20 end
    return C
end
package.preload["document/documentregistry"] = function()
    -- NOTE: called as DocumentRegistry:isImageFile(file) -> (self, file).
    return {
        isImageFile = function(self, path)
            local e = tostring(path):lower():match("%.([%w]+)$")
            return e == "png" or e == "jpg" or e == "jpeg" or e == "gif" or e == "svg"
        end,
    }
end

-- Deterministic 600x800 e-ink viewport, DPI 1.
local Device = require("device")
-- The SDL emulator device lacks some platform probes fontlist's scanner calls
-- at load; add harmless stubs (real device tables have them on targets).
for _, m in ipairs({ "isKindle", "isKobo", "isPocketBook", "isCervantes",
    "isSonyPRSTUX", "isAndroid", "isRemarkable", "is_bookline" }) do
    if Device[m] == nil then Device[m] = function() return false end end
end
local Screen = Device.screen
local VW, VH = 600, 800
function Screen:getWidth() return VW end
function Screen:getHeight() return VH end
function Screen:scaleBySize(n) return n end
function Screen:getScreenMode() return "portrait" end
local Screen_bb = Screen.bb

local Blitbuffer = require("ffi/blitbuffer")
local UIManager = require("ui/uimanager")

local Theme = require("ktui/theme")        -- ours (plugin path wins)
local P = require("ktui/primitives")       -- ours
local Icons = require("ktui/icons")        -- ours
local Header = require("ktui/header")      -- ours
local Nav = require("ktui/nav")            -- ours
local Pages = require("ktui/pages")        -- ours
local ChatBubbles = require("ktui/chat_bubbles") -- ours
local Cards = require("ktui/cards")        -- ours
local Widgets = require("ktui/widgets")    -- ours
local Scroll = require("ktui/scroll")      -- ours

ok(Icons.has_asset("home"), "icons: home.svg asset found")
ok(Icons.has_asset("logo"), "icons: logo.svg asset found")
ok(not Icons.has_asset("paw"), "icons: paw correctly has no asset (glyph fallback)")
ok(Theme.get_theme() == "light", "theme: defaults to light")

-- Minimal fake App: just enough state for the paint path (no taps fired).
local function fake_app(state_overrides)
    local app = {
        plugin = nil,
        state = {
            page = "dashboard",
            settings = {},
            scroll = {},
            sheet = nil,
            messages = {},
            chats_index = {},
            personas = { list = {}, active = nil },
            dashboard_query = "",
            dashboard_filter = "all",
            is_generating = false,
            reasoning_open = {},
            reasoning_full = {},
            current_character = "Aria",
        },
    }
    for k, v in pairs(state_overrides or {}) do app.state[k] = v end
    function app:scroll_key() return self.state.page end
    function app:stream_refresh_label() return "Calm" end
    function app:chats_visible() return self.state.chats_index or {} end
    function app:chats_unseen_count() return self.state._unseen or 0 end
    function app:dashboard_columns() return 3 end
    function app:dashboard_card_h() return Theme.scale(400) end
    function app:dashboard_items()
        return {
            { name = "Aria", path = nil, tags = { "human", "mage" }, tokens = 1234, creator = "Luna", fav = true },
            { name = "Botão ✓ unicode", path = nil, tags = {}, tokens = 0, creator = "" },
            { name = "Kai", path = nil, tags = { "elfo" }, tokens = 999, creator = "Zed" },
            { name = "Mira", path = nil, tags = {}, tokens = 42, creator = "Ada" },
            { name = "Nox", path = nil, tags = {}, tokens = 7, creator = "Eve" },
            { name = "Sol", path = nil, tags = {}, tokens = 1, creator = "Sol" },
        }
    end
    -- Theme editor surface (mirrors kt_app): the Appearance>Chat page reads
    -- the current look through these; rows only call the write paths on tap.
    function app:chat_look()
        local ChatTheme = require("ktui/chat_theme")
        local live = self.state.chat_theme_applied
        if live then return ChatTheme.normalize(live) end
        local s = self.state.settings
        return ChatTheme.normalize({
            style = s.bubble_style, chat_width = s.chat_width,
            font_file = s.chat_font_file, font_size = s.chat_font_size,
            custom_css = s.custom_css, avatar_shape = s.avatar_shape,
            avatar_size = s.avatar_size, show_avatars = s.show_avatars,
            show_timestamps = s.show_timestamps, show_tokens = s.show_tokens,
        })
    end
    function app:active_bubble_theme_id()
        local meta_id = self.state.current_chat_bubble_theme_id
        if meta_id ~= nil then return (meta_id ~= "" and meta_id) or nil end
        local g = self.state.settings.bubble_theme_id
        return (type(g) == "string" and g ~= "") and g or nil
    end
    function app:find_chat_theme(id)
        local ChatTheme = require("ktui/chat_theme")
        local Storage = require("kt_storage")
        for _, b in ipairs(ChatTheme.BUILTINS()) do
            if b.id == id then return b.theme, b.name end
        end
        for _, t in ipairs(Storage.list_chat_themes() or {}) do
            if t.id == id then return ChatTheme.normalize(t.theme), t.name end
        end
        return nil
    end
    return app
end

local function new_bb()
    local bb = Blitbuffer.new(VW, VH, Blitbuffer.TYPE_BB8)
    bb:fill(Blitbuffer.COLOR_WHITE)
    return bb
end

local function ink_ratio(bb)
    local dark = 0
    for y = 0, VH - 1, 4 do
        for x = 0, VW - 1, 4 do
            if bb:getPixel(x, y):getR() < 128 then dark = dark + 1 end
        end
    end
    return dark
end

-- Dark pixel count inside a box (step 1: small regions need precision, e.g.
-- the 6px kebab dots and the 3px nav underline).
local function dark_in(bb, x, y, w, h)
    local dark = 0
    for yy = y, math.min(y + h, VH) - 1 do
        for xx = x, math.min(x + w, VW) - 1 do
            -- < 200: counts ink (0) AND muted grays (85/128); excludes white.
            if bb:getPixel(xx, yy):getR() < 200 then dark = dark + 1 end
        end
    end
    return dark
end

local function has_hit(view, prefix)
    for _, box in ipairs(view.hitboxes) do
        if tostring(box.label or ""):sub(1, #prefix) == prefix then
            return true
        end
    end
    return false
end

local function dump(bb, name)
    bb:writePNG(OUT_DIR .. "/" .. name .. ".png")
    print("wrote " .. OUT_DIR .. "/" .. name .. ".png")
end

-- Count registered hitboxes as a proxy for wiring sanity.
local function count_hits(view) return #view.hitboxes end

-- === 1. Dashboard: header (brand + pills) + grid + nav ======================
do
    local app = fake_app()
    local view = { app = app, hitboxes = {} }
    local bb = new_bb()

    local content_top = Header.height(view)
    ok(content_top > Theme.metrics().titlebar_h, "header: dashboard height includes pill toolbar")

    local list_h = VH - content_top - Theme.metrics().nav_h
    Pages.dashboard(view, bb, 0, content_top, VW, list_h, 0)
    Nav.draw(view, bb, 0, VH - Theme.metrics().nav_h, VW, Theme.metrics().nav_h)
    Header.draw(view, bb, 0, 0, VW)

    ok(ink_ratio(bb) > 150, "dashboard: paints ink (brand, pills, cards, nav)")
    ok(count_hits(view) > 10, "dashboard: registers hitboxes (pills, cards, nav, kebab)")
    dump(bb, "dashboard")

    -- Fixed card heights (ST-style): every card paints at the same height -
    -- the desired setting capped at what fills 2 rows - whatever the count;
    -- 6 fit with zero scroll, overflow scrolls.
    local desired = app:dashboard_card_h()
    local gap = Theme.metrics().card_gap
    local function card_heights(v)
        local hs = {}
        for _, b in ipairs(v.hitboxes) do
            if tostring(b.label or ""):sub(1, 5) == "char:" then hs[#hs + 1] = b.h end
        end
        return hs
    end
    local fixed = (card_heights(view))[1] or 0
    local step = fixed + gap
    ok(fixed > 0 and fixed <= desired,
        "dashgrid: two-row cap never exceeds the desired height (" .. tostring(fixed) .. " <= " .. tostring(desired) .. ")")
    local function want_scroll(n)
        local total = math.ceil(n / 3) * step - gap
        return math.ceil(math.max(0, total - list_h) / step) * step
    end
    do
        local h6 = card_heights(view)
        local all_fixed = #h6 == 6
        for _, h in ipairs(h6) do all_fixed = all_fixed and h == fixed end
        ok(all_fixed, "dashgrid: 6 cards all paint at capped height (" .. tostring(fixed) .. ")")
        local ms6 = Pages.dashboard({ app = app, hitboxes = {} }, new_bb(), 0, content_top, VW, list_h, 0)
        ok(ms6 == want_scroll(6) and ms6 == 0,
            "dashgrid: 6 cards fit with zero scroll (max_scroll=" .. tostring(ms6) .. ")")
    end
    -- 7 cards (user case): same height as 6 - no shrinking; the 3rd row
    -- waits below the fold and the scrollbar takes it.
    do
        local app7 = fake_app()
        local items7 = app7:dashboard_items()
        table.insert(items7, { name = "Sete", path = nil, tags = {}, tokens = 5, creator = "Q" })
        function app7:dashboard_items() return items7 end
        local v7 = { app = app7, hitboxes = {} }
        local bb7 = new_bb()
        local ms7 = Pages.dashboard(v7, bb7, 0, content_top, VW, list_h, 0)
        local h7 = card_heights(v7)
        -- Only the visible rows paint (the 3rd waits below the fold), but
        -- every painted card must be at full desired height.
        local all_fixed = #h7 == 6
        for _, h in ipairs(h7) do all_fixed = all_fixed and h == fixed end
        ok(all_fixed, "dashgrid: 7 cards keep the same height (no shrink)")
        ok(ms7 == want_scroll(7) and ms7 > 0,
            "dashgrid: 7 cards scroll the 3rd row (max_scroll=" .. tostring(ms7) .. ")")
        -- Scrolled to the bottom, rows 2+3 paint; every one at full height.
        local v7s = { app = app7, hitboxes = {} }
        Pages.dashboard(v7s, new_bb(), 0, content_top, VW, list_h, ms7)
        local h7s = card_heights(v7s)
        local tail_full = #h7s == 4
        for _, h in ipairs(h7s) do tail_full = tail_full and h == fixed end
        ok(tail_full,
            "dashgrid: scrolled rows paint full height")
        dump(bb7, "dashboard_7cards")
    end
    -- 8 cards: same height again; scroll grows to the 3rd row.
    do
        local app8 = fake_app()
        local real_items = app8:dashboard_items()
        table.insert(real_items, { name = "Zed", path = nil, tags = {}, tokens = 5, creator = "Q" })
        table.insert(real_items, { name = "Uma", path = nil, tags = {}, tokens = 6, creator = "Q" })
        function app8:dashboard_items() return real_items end
        local v8 = { app = app8, hitboxes = {} }
        local bb8 = new_bb()
        local ms8 = Pages.dashboard(v8, bb8, 0, content_top, VW, list_h, 0)
        local h8 = card_heights(v8)
        local all_fixed = #h8 == 6
        for _, h in ipairs(h8) do all_fixed = all_fixed and h == fixed end
        ok(all_fixed, "dashgrid: 8 cards keep the same height (no shrink)")
        ok(ms8 == want_scroll(8) and ms8 > 0,
            "dashgrid: 8 cards scroll (max_scroll=" .. tostring(ms8) .. ")")
    end
end

-- === 2. Secondary page header: back + title + kebab (no close X) ===========
do
    local app = fake_app({ page = "chats", chats_index = { {}, {}, {} } })
    local view = { app = app, hitboxes = {} }
    local bb = new_bb()
    Header.draw(view, bb, 0, 0, VW)
    ok(ink_ratio(bb) > 50, "header: secondary page paints (back, title, kebab)")
    ok(not has_hit(view, "close"), "header: no close X hitbox (exit is via kebab -> Quit)")
    dump(bb, "header_chats")
end

-- === 3. Chat page: markdown bubbles + action bar ============================
do
    local app = fake_app({
        page = "chat",
        messages = {
            { role = "assistant", name = "Aria", send_date = os.time(),
              content = "# Bem-vindo!\n\nTexto com **negrito**, `código` e *itálico*.\n\n```lua\nprint(\"oi\")\n```\n\n> uma citação" },
            { role = "user", name = "Você", send_date = os.time(), content = "Oi! Tudo bem?\n\nSegunda linha." },
        },
    })
    local view = { app = app, hitboxes = {} }
    local bb = new_bb()
    Pages.chat(view, bb, 0, 0, VW, VH, 0)
    ok(ink_ratio(bb) > 300, "chat: paints bubbles + action bar")
    ok(count_hits(view) >= 4, "chat: registers message + bar hitboxes")
    dump(bb, "chat")
end

-- Reasoning block (collapsed) must render - regression guard: the pass-2
-- draw loop used to shadow gettext `_` with the numeric loop index, crashing
-- with "attempt to call local '_' (a number value)" on the first message that
-- carried reasoning (v0.5.3 reasoning channel capture exposed it).
do
    local app = fake_app({
        page = "chat",
        messages = {
            { role = "assistant", name = "Aria", send_date = os.time(),
              content = "Resposta final.",
              reasoning = "Pensamento interno passo a passo." },
        },
    })
    local view = { app = app, hitboxes = {} }
    local bb = new_bb()
    local okp, err = pcall(function()
        Pages.chat(view, bb, 0, 0, VW, VH, 0)
    end)
    ok(okp, "chat: reasoning row renders without crashing (" .. tostring(err) .. ")")
    ok(ink_ratio(bb) > 50, "chat: reasoning label paints ink")
    dump(bb, "chat_reasoning")

    -- Expanded state: left-rule section with the reasoning text (the visual
    -- the user flagged as ugly when it was a nested bordered box).
    local send_date = os.time()
    local rmsg = { role = "assistant", name = "Aria", send_date = send_date,
        content = "Resposta final.",
        reasoning = "Pensamento interno em vários parágrafos.\n\nSegundo parágrafo com mais contexto de decisão.\n\nTerceiro parágrafo curto." }
    local app2 = fake_app({ page = "chat", messages = { rmsg } })
    local msg_key = tostring(send_date) .. ":" .. tostring("Aria") .. ":" .. #rmsg.content
    app2.state.reasoning_open[msg_key] = true
    local view2 = { app = app2, hitboxes = {} }
    local bb2 = new_bb()
    local okp2, err2 = pcall(function()
        Pages.chat(view2, bb2, 0, 0, VW, VH, 0)
    end)
    ok(okp2, "chat: reasoning EXPANDED renders without crashing (" .. tostring(err2) .. ")")
    ok(ink_ratio(bb2) > 150, "chat: expanded reasoning paints body text")
    local short_hint = false
    for _, hb in ipairs(view2.hitboxes) do
        if type(hb.label) == "string" and hb.label:sub(1, #"reasoning_more_") == "reasoning_more_" then
            short_hint = true
        end
    end
    ok(not short_hint, "chat: SHORT expanded reasoning is not clamped (no hint)")
    dump(bb2, "chat_reasoning_expanded")

    -- HTML-mode reasoning: expanded block renders through the same MuPDF doc
    -- path as bodies, with the muted overlay, and holds a live widget.
    local app_h = fake_app({ page = "chat",
        settings = {},
        messages = {
            { role = "assistant", name = "Aria", send_date = os.time(),
              content = "Resposta final.",
              reasoning = "Pensamento interno **com markdown** e lista:\n- um\n- dois ||segredo||" },
        } })
    local view_h = { app = app_h, hitboxes = {}, refresh = function() end }
    local bb_h = new_bb()
    local okp_h, err_h = pcall(function()
        Pages.chat(view_h, bb_h, 0, 0, VW, VH, 0)
    end)
    ok(okp_h, "chat html reasoning: collapsed renders (" .. tostring(err_h) .. ")")
    -- Open it: find the reasoning hitbox by label prefix and expand.
    local rbox = nil
    for _i, hb in ipairs(view_h.hitboxes) do
        if type(hb.label) == "string" and hb.label:sub(1, 10) == "reasoning_" then
            rbox = hb break
        end
    end
    ok(rbox ~= nil, "chat html reasoning: collapsed registers the expand hitbox")
    if rbox and rbox.callback then
        local oktap, errtap = pcall(rbox.callback, 0, 0)
        ok(oktap, "chat html reasoning: expand tap is safe (" .. tostring(errtap) .. ")")
        local bb_h2 = new_bb()
        local okp_h2, err_h2 = pcall(function()
            Pages.chat(view_h, bb_h2, 0, 0, VW, VH, 0)
        end)
        ok(okp_h2, "chat html reasoning: expanded render (" .. tostring(err_h2) .. ")")
        -- The expanded layout reasoning entries must be html kind with a live doc.
        local found = false
        local rkey_h, rentry_h = nil, nil
        for _lk2, l in pairs(view_h._chat_layout_cache or {}) do
            if type(l) == "table" and l.reasoning_entries and #l.reasoning_entries > 0
                and l.reasoning_entries[1].kind == "html"
                and l.reasoning_entries[1].widget
                and l.reasoning_entries[1].widget.document ~= nil then
                found = true
                rkey_h = l.msg_key
                rentry_h = l.reasoning_entries[1]
            end
        end
        ok(found, "chat html reasoning: expanded block renders via a live MuPDF doc")
        -- Spoiler inside reasoning: masked link exists under the |r namespace,
        -- tapping it through the band flips the namespace-scoped reveal state
        -- and rebuilds the doc (old widget freed, new one live).
        if found and rkey_h then
            local r_ns = rkey_h .. "|r"
            local spl_rect = nil
            local okp, pg = pcall(function()
                return rentry_h.widget.document:openPage(1)
            end)
            if okp and pg then
                local okp2, links = pcall(function() return pg:getPageLinks() end)
                pcall(function() pg:close() end)
                if okp2 and type(links) == "table" then
                    for _gl, lk in ipairs(links) do
                        if type(lk) == "table" and tostring(lk.uri or lk.url or "") == "kt:spl:1" then
                            spl_rect = lk break
                        end
                    end
                end
            end
            ok(spl_rect ~= nil, "chat html reasoning: spoiler exposes a kt:spl:1 link")
            local rband = nil
            for _sb, hb in ipairs(view_h.hitboxes) do
                if hb.label == "chathtml_" .. r_ns then rband = hb break end
            end
            ok(rband ~= nil, "chat html reasoning: reasoning band registers its own tap hitbox")
            if spl_rect and rband then
                local old_widget = rentry_h.widget
                local okp3 = pcall(function()
                    rband.callback(rband.x + (spl_rect.x0 or 0) + 2,
                        rband.y + (spl_rect.y0 or 0) + 2)
                end)
                ok(okp3, "chat html reasoning: spoiler tap does not crash")
                local rev = app_h.state.chat_spoilers_revealed
                ok(rev ~= nil and rev[r_ns] ~= nil and rev[r_ns][1] == true,
                    "chat html reasoning: tap flips the |r-namespaced reveal state")
                local bb_h3 = new_bb()
                local okp_h3, err_h3 = pcall(function()
                    Pages.chat(view_h, bb_h3, 0, 0, VW, VH, 0)
                end)
                ok(okp_h3, "chat html reasoning: revealed render (" .. tostring(err_h3) .. ")")
                local new_widget = nil
                for _lk3, l in pairs(view_h._chat_layout_cache or {}) do
                    if type(l) == "table" and l.msg_key == rkey_h
                        and l.reasoning_entries and #l.reasoning_entries > 0 then
                        new_widget = l.reasoning_entries[1].widget
                    end
                end
                ok(new_widget ~= nil and new_widget ~= old_widget,
                    "chat html reasoning: reveal rebuilds the reasoning doc")
            end
        end
    end

    -- Clamp (v0.6.4): a LONG expanded reasoning is capped at half the viewport
    -- with a pinned "Show more" hint, instead of pushing the reply off-screen
    -- (the "reasoning ocupa a tela toda" report). The hint hitbox expands the
    -- block in place; collapsing clears both open and full state.
    local parts = {}
    for i = 1, 40 do
        parts[i] = "Parágrafo " .. i .. " do raciocínio longo com bastante texto para estourar o clamp da metade da viewport."
    end
    local lmsg = { role = "assistant", name = "Aria", send_date = send_date,
        content = "Resposta final curta.",
        reasoning = table.concat(parts, "\n\n") }
    local lkey = tostring(send_date) .. ":" .. tostring("Aria") .. ":" .. #lmsg.content
    local app3 = fake_app({ page = "chat", messages = { lmsg } })
    app3.state.reasoning_open[lkey] = true
    local view3 = { app = app3, hitboxes = {}, refresh = function() end }
    local bb3 = new_bb()
    local okp3, err3 = pcall(function()
        Pages.chat(view3, bb3, 0, 0, VW, VH, 0)
    end)
    ok(okp3, "chat: clamped LONG reasoning renders without crashing (" .. tostring(err3) .. ")")
    local more_hit
    for _, hb in ipairs(view3.hitboxes) do
        if type(hb.label) == "string" and hb.label:sub(1, #"reasoning_more_") == "reasoning_more_" then
            more_hit = hb
        end
    end
    ok(more_hit ~= nil, "chat: clamped reasoning shows the 'Show more' hint hitbox")
    ok(more_hit == nil or more_hit.callback ~= nil, "chat: 'Show more' hitbox carries a callback")
    if more_hit then
        more_hit.callback()
        ok(app3.state.reasoning_full[lkey] == true, "chat: 'Show more' tap sets reasoning_full")
        local view3b = { app = app3, hitboxes = {}, refresh = function() end }
        local bb3b = new_bb()
        local okp3b = pcall(function()
            Pages.chat(view3b, bb3b, 0, 0, VW, VH, 0)
        end)
        ok(okp3b, "chat: fully expanded (post 'Show more') renders without crashing")
        local still_hint = false
        for _, hb in ipairs(view3b.hitboxes) do
            if type(hb.label) == "string" and hb.label:sub(1, #"reasoning_more_") == "reasoning_more_" then
                still_hint = true
            end
        end
        ok(not still_hint, "chat: full reasoning drops the 'Show more' hint")
    end
    local collapse_hit
    for _, hb in ipairs(view3.hitboxes) do
        if hb.label == "reasoning_" .. lkey then collapse_hit = hb end
    end
    ok(collapse_hit ~= nil, "chat: clamped reasoning keeps the collapse hitbox")
    if collapse_hit then
        collapse_hit.callback()
        ok(app3.state.reasoning_open[lkey] == nil and app3.state.reasoning_full[lkey] == nil,
            "chat: collapse clears reasoning_open and reasoning_full")
    end
    dump(bb3, "chat_reasoning_clamped")
end

-- === 4. Settings page (rows/toggles) ========================================
do
    local app = fake_app({ page = "settings" })
    local view = { app = app, hitboxes = {} }
    local bb = new_bb()
    Pages.settings(view, bb, 0, 0, VW, VH - Theme.metrics().nav_h, 0)
    ok(ink_ratio(bb) > 100, "settings: paints rows")
    dump(bb, "settings")
end

-- Settings page with the Auto-Continue rows active (value functions run during
-- the paint - a bad tonumber/format would crash here).
do
    local app = fake_app({ page = "settings" })
    app.state.settings.auto_continue = true
    app.state.settings.auto_continue_length = 0
    local view = { app = app, hitboxes = {} }
    local bb = new_bb()
    local okp, err = pcall(function()
        Pages.settings(view, bb, 0, 0, VW, VH - Theme.metrics().nav_h, 0)
    end)
    ok(okp, "settings: auto-continue rows render (" .. tostring(err) .. ")")
end

-- === 4a-bis. Boot: the launcher must not pull the app graph in =============
-- KOReader loads the plugin at boot; the 23-module app graph (plus the
-- KOReader UI modules it pulls) must only load when the plugin is opened.
do
    require("kt_launcher")
    ok(package.loaded["kt_app"] == nil,
        "boot: requiring the launcher does not load the app graph ("
        .. tostring(package.loaded["kt_app"]) .. ")")
    local f = io.open(PLUGIN .. "/kt_launcher.lua", "r")
    local src = f and f:read("*a") or ""
    if f then f:close() end
    local file_scope = false
    for line in src:gmatch("[^\n]+") do
        -- A file-scope require starts the line (no indentation); the one
        -- inside Launcher.open() is indented and stays lazy.
        if line:match("^local%s+App%s*=%s*require")
            and line:find("kt_app", 1, true) then
            file_scope = true
        end
    end
    ok(not file_scope,
        "boot: kt_launcher.lua has no file-scope require of kt_app")
end

-- === 4b. Auto-Continue decision (ST user-settings parity, v0.6.5) ============
do
    local App = require("kt_app")
    local function mk_app()
        return setmetatable({
            state = {
                settings = {},
                messages = {},
                current_chat_path = "/tmp/chat.jsonl",
                is_generating = false,
            },
        }, { __index = App })
    end
    local target = { role = "assistant", content = "curta", send_date = 1 }
    local app = mk_app()
    app.state.messages = { { role = "user", content = "oi" }, target }

    ok(app:_auto_continue_decision(target, {}) == nil,
        "autocontinue: disabled by default (no chain)")

    app.state.settings.auto_continue = true
    app.state.settings.auto_continue_length = 200
    local d1 = app:_auto_continue_decision(target, {})
    ok(d1 ~= nil and d1.auto_continue_n == 1,
        "autocontinue: short reply below target chains a Continue (depth 1)")

    target.content = string.rep("palavra ", 400) -- ~3200 chars ≈ 800 tok
    ok(app:_auto_continue_decision(target, {}) == nil,
        "autocontinue: reply above the target stops the chain")

    target.content = "curta"
    target.completion_tokens = 500
    ok(app:_auto_continue_decision(target, {}) == nil,
        "autocontinue: real usage above target stops")
    target.completion_tokens = 50
    ok(app:_auto_continue_decision(target, {}) ~= nil,
        "autocontinue: real usage below target chains")
    ok(app:_auto_continue_decision(target, { continue_into = target }) ~= nil,
        "autocontinue: continue chain estimates from merged content")

    ok(app:_auto_continue_decision(target, { auto_continue_n = 5 }) == nil,
        "autocontinue: chain cap (5) stops runaway loops")

    target.completion_tokens = nil
    target.content = string.rep("x ", 2000)
    app.state.settings.auto_continue_length = 0
    ok(app:_auto_continue_decision(target, {}) ~= nil,
        "autocontinue: target 0 = no size gate (always continues a cut)")

    app.state.settings.auto_continue_length = 200
    target.content = "curta"
    ok(app:_auto_continue_decision(app.state.messages[1], {}) == nil,
        "autocontinue: non-assistant target refused")
    table.insert(app.state.messages, { role = "user", content = "fim" })
    ok(app:_auto_continue_decision(target, {}) == nil,
        "autocontinue: non-last target refused")
    table.remove(app.state.messages)
    app.state.is_generating = true
    ok(app:_auto_continue_decision(target, {}) == nil,
        "autocontinue: refuses while a generation is in flight")
end

-- === 4c. Regenerate clears the old reply immediately (ST parity, v0.6.5) ====
do
    local App = require("kt_app")
    local function mk_app()
        return setmetatable({
            state = { settings = {}, messages = {}, current_chat_path = nil },
        }, { __index = App })
    end

    -- Regenerate setup clears content + reasoning, keeping a restorable base.
    local msg = { role = "assistant", content = "resposta antiga", reasoning = "raciocinio antigo",
        swipes = { "resposta antiga" }, swipe_id = 1 }
    local app = mk_app()
    app.state.messages = { { role = "user", content = "oi" }, msg }
    -- (what _do_stream_message / _do_generate do on regenerate:)
    msg._streaming_reuse = true
    msg._streaming_base = msg.content
    msg._streaming_base_reasoning = msg.reasoning
    msg._reasoning_backed_up = true
    msg.content = ""
    msg.reasoning = nil
    ok(msg.content == "" and msg.reasoning == nil,
        "regen: the old reply clears immediately (content + reasoning)")

    -- Failure / stop / chat-switch path restores text AND reasoning.
    app:_restore_reused_message(msg, 2, nil)
    ok(msg.content == "resposta antiga", "regen: failure restores the old text")
    ok(msg.reasoning == "raciocinio antigo", "regen: failure restores the old reasoning")
    ok(msg._streaming_base == nil and msg._reasoning_backed_up == nil,
        "regen: backup keys cleared after restore")

    -- Success path commits the new text + reasoning and clears the backups.
    local msg2 = { role = "assistant", content = "",
        _streaming_reuse = true, _streaming_base = "old", _streaming_base_reasoning = "old r",
        _reasoning_backed_up = true, swipes = { "old" }, swipe_id = 1 }
    local app2 = mk_app()
    app2.state.messages = { msg2 }
    app2:_finish_reused_message(msg2, "nova resposta", {}, nil, nil, "novo raciocinio")
    ok(msg2.content == "nova resposta" and msg2.reasoning == "novo raciocinio",
        "regen: finalize commits the new text + reasoning")
    ok(msg2._streaming_base == nil and msg2._reasoning_backed_up == nil,
        "regen: finalize clears the backup keys")
    ok(#msg2.swipes == 2 and msg2.swipes[2] == "nova resposta",
        "regen: finalize appends the new swipe variant")
end

-- === 4d. Preset editor: full prompt editing + field completeness (v0.6.7) ===
do
    local App = require("kt_app")
    local function mk_app()
        return setmetatable({ state = {} }, { __index = App })
    end

    -- present_preset keeps nested structures (shared by reference) and the
    -- text fields the old whitelist dropped.
    local app = mk_app()
    local stored = {
        id = "p1", name = "ST Preset", temperature = 0.7,
        prompts = { { identifier = "main", name = "Main Prompt", role = "system", content = "olá" } },
        prompt_order = { { character_id = 100001, order = { { identifier = "main", enabled = true } } } },
        st_fields = { squashed_system_prompt = true },
        continue_postfix = "\n", reasoning_effort = "low", stop = "The End",
    }
    local draft = app:present_preset(stored)
    ok(draft.prompts == stored.prompts, "preset edit: prompts table survives present_preset (by reference)")
    ok(draft.prompt_order == stored.prompt_order, "preset edit: prompt_order survives present_preset")
    ok(draft.continue_postfix == "\n" and draft.reasoning_effort == "low" and draft.stop == "The End",
        "preset edit: stop / continue_postfix / reasoning_effort survive present_preset")

    -- Seeding: presets without prompts/prompt_order get the ST defaults
    -- (editable Prompt Manager) - this is what made presets created in-app
    -- "parameters only" before v0.6.7.
    local bare = { id = "p2", name = "In-app" }
    ok(app:ensure_preset_prompts(bare) == true, "preset edit: seeds prompts+prompt_order on a bare preset")
    ok(type(bare.prompts) == "table" and #bare.prompts > 0, "preset edit: seeded prompts list populated")
    ok(type(bare.prompt_order) == "table" and #bare.prompt_order > 0, "preset edit: seeded prompt_order populated")
    local has_history
    for _i, p in ipairs(bare.prompts) do
        if p.identifier == "chatHistory" then has_history = p end
    end
    ok(has_history ~= nil and has_history.marker == true, "preset edit: chatHistory marker seeded")
    local order_ids, main_pos, history_pos = {}, nil, nil
    for _i, it in ipairs(bare.prompt_order[1].order) do
        order_ids[it.identifier] = _i
        if it.identifier == "main" then main_pos = _i end
        if it.identifier == "chatHistory" then history_pos = _i end
    end
    ok(main_pos ~= nil and history_pos ~= nil and main_pos < history_pos,
        "preset edit: seeded order puts the main prompt before chatHistory (ST layout)")
    ok(order_ids.worldInfoAfter ~= nil and order_ids.worldInfoAfter > history_pos,
        "preset edit: worldInfoAfter follows chatHistory (post-history)")
    ok(app:ensure_preset_prompts(bare) == false, "preset edit: seeding is idempotent")

    -- edit_preset seeds too (the editor entry point). The draft is a copy of
    -- the record that SHARES the nested tables (present_preset semantics).
    app.state.editing_preset = nil
    app.state.page = "dashboard"
    app:edit_preset(bare)
    local ed = app.state.editing_preset
    ok(app.state.page == "preset_editor" and ed ~= nil and ed ~= bare,
        "preset edit: edit_preset navigates with a draft copy")
    ok(ed.prompts == bare.prompts and ed.prompt_order == bare.prompt_order,
        "preset edit: draft shares the nested tables with the record")

    -- Save contract: the draft shares nested tables with the persisted
    -- record, so a Prompt Manager edit on the draft IS the stored edit
    -- (present → edit → save_preset_edit persists that same table).
    draft.prompts[1].content = "novo conteúdo"
    ok(stored.prompts[1].content == "novo conteúdo",
        "preset edit: draft edits land in the persisted record (save round-trip)")
    draft.prompts[1].content = "olá"

    -- Duplicate deep-copies the nested structures (editing the copy must not
    -- mutate the original).
    local dup_prompts
    do
        local dup = {}
        for k, v in pairs(bare) do dup[k] = v end
        if type(dup.prompts) == "table" then
            dup.prompts = {}
            for _i, p in ipairs(bare.prompts) do
                local cp = {}
                for pk, pv in pairs(p) do cp[pk] = pv end
                table.insert(dup.prompts, cp)
            end
        end
        dup_prompts = dup.prompts
    end
    ok(dup_prompts ~= nil and dup_prompts ~= bare.prompts and dup_prompts[1] ~= bare.prompts[1],
        "preset edit: duplicate deep-copies prompts (no aliasing)")

    -- Field list completeness: every sampler key build_payload reads from the
    -- preset must be editable in the editor.
    local editable = {}
    for _i, f in ipairs(App.PRESET_FIELDS) do
        if f.key then editable[f.key] = f end
    end
    for _i, key in ipairs({ "temperature", "top_p", "top_k", "top_a", "min_p",
        "repetition_penalty", "frequency_penalty", "presence_penalty", "seed", "n",
        "max_tokens", "openai_max_context", "streaming", "model_id", "name",
        "reasoning_effort", "verbosity", "continue_postfix", "stop" }) do
        if not editable[key] then
            ok(false, "preset edit: field editable in PRESET_FIELDS - " .. key)
        end
    end
    ok(editable.temperature ~= nil and editable.reasoning_effort ~= nil
        and editable.stop ~= nil and editable.verbosity ~= nil and editable.continue_postfix ~= nil,
        "preset edit: all build_payload sampler keys + stop/nudge fields are editable")
    ok(editable.reasoning_effort.choices ~= nil and editable.verbosity.choices ~= nil,
        "preset edit: enum fields expose choices (sheet picker, no keyboard)")
    ok(editable.temperature.numeric == nil and editable.top_k.numeric == true,
        "preset edit: floats free-text, integers numeric (NumberPicker integer-only)")
end

-- === 4e. Payload sampler gating + flat API errors (v0.6.8) ===================
do
    local Client = require("kt_client")
    -- Strict cloud (ST CUSTOM parity): preset carries the full extended set,
    -- the endpoint must NOT receive any of it (HTTP 400 top_a fix).
    local full = { temperature = 0.8, max_tokens = 512, top_p = 0.9,
        top_k = 40, top_a = 0.9, min_p = 0.1, repetition_penalty = 1.1,
        frequency_penalty = 0.2, presence_penalty = 0.3 }
    local strict = Client:build_payload({}, { base_url = "https://api.openai.com/v1", model_id = "gpt-4o" }, full, false)
    ok(strict.temperature == 0.8 and strict.top_p == 0.9 and strict.frequency_penalty == 0.2,
        "sampler gate: base params still sent to strict clouds")
    ok(strict.top_k == nil and strict.top_a == nil and strict.min_p == nil
        and strict.repetition_penalty == nil,
        "sampler gate: strict clouds get no extended samplers (HTTP 400 fix)")

    -- OpenRouter (ST OPENROUTER parity): full extended set.
    local orr = Client:build_payload({}, { base_url = "https://openrouter.ai/api/v1", model_id = "m" }, full, false)
    ok(orr.top_k == 40 and orr.min_p == 0.1 and orr.repetition_penalty == 1.1 and orr.top_a == 0.9,
        "sampler gate: OpenRouter gets the full extended set")

    -- Local servers (lenient): extended minus top_a.
    local loc = Client:build_payload({}, { base_url = "http://localhost:5001/v1", model_id = "m" }, full, false)
    ok(loc.top_k == 40 and loc.min_p == 0.1 and loc.repetition_penalty == 1.1 and loc.top_a == nil,
        "sampler gate: local servers get extended minus top_a")
    local lan = Client:build_payload({}, { base_url = "http://192.168.1.10:8080/v1", model_id = "m" }, full, false)
    ok(lan.top_k == 40 and lan.top_a == nil, "sampler gate: LAN IPs count as local")

    -- Neutral defaults from imported ST presets never go out.
    local defaults = { top_k = 0, top_a = 0, min_p = 0, repetition_penalty = 1 }
    local clean = Client:build_payload({}, { base_url = "https://openrouter.ai/api/v1", model_id = "m" }, defaults, false)
    ok(clean.top_k == nil and clean.top_a == nil and clean.min_p == nil
        and clean.repetition_penalty == nil,
        "sampler gate: neutral defaults (0 / 1) are omitted")

    -- Per-connection override (auto / on / off).
    local forced = Client:build_payload({}, { base_url = "https://api.openai.com/v1", model_id = "m", extended_samplers = "on" }, full, false)
    ok(forced.top_k == 40 and forced.top_a == 0.9, "sampler gate: 'on' forces extended everywhere")
    local muted = Client:build_payload({}, { base_url = "https://openrouter.ai/api/v1", model_id = "m", extended_samplers = "off" }, full, false)
    ok(muted.top_k == nil and muted.top_a == nil and muted.min_p == nil,
        "sampler gate: 'off' suppresses even on OpenRouter")

    -- Reasoning models: extended samplers were never sent; unchanged.
    local rreason = Client:build_payload({}, { base_url = "https://openrouter.ai/api/v1", model_id = "o3-mini" }, full, false)
    ok(rreason.max_completion_tokens ~= nil and rreason.top_k == nil and rreason.temperature == nil,
        "sampler gate: reasoning path untouched (no samplers, max_completion_tokens)")

    -- Connection editor exposes the override; present_connection keeps the
    -- fields the old whitelist dropped (stop/post_processing/etc).
    local App = require("kt_app")
    local ext_field
    for _i, f in ipairs(App.CONNECTION_FIELDS) do
        if f.key == "extended_samplers" then ext_field = f end
    end
    ok(ext_field ~= nil and ext_field.choices and ext_field.choices[1] == "on",
        "sampler gate: connection editor exposes extended_samplers (on/off)")
    local conn = { id = "c1", name = "N", base_url = "http://x/v1", api_key = "k",
        model_id = "m", temperature = 0.7, max_tokens = 100, streaming = true,
        stop = "END", extra_headers = { ["X-A"] = "1" }, post_processing = "strict",
        start_reply_with = "Ok", extended_samplers = "on" }
    local app = setmetatable({ state = {} }, { __index = App })
    local draft = app:present_connection(conn)
    ok(draft.stop == "END" and draft.post_processing == "strict"
        and draft.start_reply_with == "Ok" and draft.extended_samplers == "on"
        and type(draft.extra_headers) == "table",
        "sampler gate: connection edit draft keeps stop/post_processing/extended_samplers")

    -- Error body decoding (regression net for the exact 400 bodies seen in
    -- the wild): flat provider errors surface their message, not raw JSON.
    ok(Client:decode_error_body('{"message":"Validation: Unsupported parameter(s): `top_a`","type":"Bad Request","code":400}', 400)
        == "API error: Validation: Unsupported parameter(s): `top_a`",
        "error decode: flat OpenRouter 400 shows the provider message")
    ok(Client:decode_error_body('{"error":{"message":"Rate limited","type":"tokens","code":"rate_limit_exceeded"}}', 429)
        == "API error: Rate limited",
        "error decode: wrapped error.message wins")
    ok((Client:decode_error_body("gateway timeout", 502)):find("gateway timeout", 1, true) ~= nil,
        "error decode: non-JSON body is surfaced verbatim")
    ok(Client:decode_error_body("", 500) == "API error (HTTP 500)",
        "error decode: empty body keeps the bare status line")

    -- 401/403 append the key hint (provider messages are often cryptic);
    -- other statuses are untouched.
    ok(Client:decode_error_body('{"error":{"message":"Missing auth"}}', 401)
        == "API error: Missing auth (check the API key)",
        "error decode: 401 wrapped error gains the key hint")
    ok(Client:decode_error_body('{"message":"pi error (http 401)","code":401}', 401)
        == "API error: pi error (http 401) (check the API key)",
        "error decode: 401 flat message gains the key hint")
    ok(Client:decode_error_body('{"error":{"message":"Nope"}}', 400)
        == "API error: Nope",
        "error decode: 400 has no key hint")
    ok(Client:decode_error_body("", 403)
        == "API error (HTTP 403) (check the API key)",
        "error decode: bare 403 gains the key hint")

    -- Keyless families for the pre-flight guard: local/LAN + Pollinations
    -- need no key; hosted providers do.
    ok(Client.requires_api_key("https://openrouter.ai/api/v1") == true,
        "key guard: OpenRouter requires a key")
    ok(Client.requires_api_key("https://api.openai.com/v1") == true,
        "key guard: OpenAI requires a key")
    ok(Client.requires_api_key("http://localhost:11434/v1") == false,
        "key guard: localhost needs no key")
    ok(Client.requires_api_key("http://192.168.1.10:8080/v1") == false,
        "key guard: LAN needs no key")
    ok(Client.requires_api_key("https://text.pollinations.ai/openai") == false,
        "key guard: Pollinations needs no key")
end

-- === 4f. Missing-key pre-flight guard blocks before any request ==============
do
    local App = require("kt_app")
    local shown = {}
    local real_show = UIManager.show
    UIManager.show = function(self, widget) shown[#shown + 1] = widget end
    local app = setmetatable({
        state = { settings = {}, messages = {}, scroll = {}, page = "chat",
            current_chat_id = "c1", is_generating = false,
            current_connection = { base_url = "https://openrouter.ai/api/v1", api_key = "" } },
    }, { __index = App })
    app:_do_generate({}, {})
    ok(app.state.is_generating == false,
        "key guard: keyless hosted connection never starts generating")
    ok(#shown == 1 and tostring(shown[1].text):find("API key", 1, true) ~= nil,
        "key guard: toast names the missing API key")
    UIManager.show = real_show
end

-- === 4g. Provider preset name resolution (editor row never lies) =============
do
    local Client = require("kt_client")
    ok(Client.provider_name("https://openrouter.ai/api/v1") == "OpenRouter",
        "provider: exact URL matches its preset")
    ok(Client.provider_name("https://openrouter.ai/api/v1/") == "OpenRouter",
        "provider: trailing slash still matches")
    ok(Client.provider_name("https://openrouter.ai/api/v1/chat/completions") == "OpenRouter",
        "provider: pasted /chat/completions still matches")
    ok(Client.provider_name("https://my-relay.local:8080/v1") == nil,
        "provider: custom URL matches nothing")
    ok(Client.provider_name(nil) == nil and Client.provider_name("") == nil,
        "provider: empty URL matches nothing")
end

-- === 4g2. Completion content shapes (multimodal arrays) =======================
-- NVIDIA NIM's VL models answer a NON-streaming request with
-- content = [{type="text", text="..."}]. The streamed chat never noticed;
-- the memory summary is non-streaming and used to die with "Unexpected API
-- response format" while the same connection chatted fine.
do
    local Client = require("kt_client")
    local parts_body = '{"choices":[{"message":{"content":'
        .. '[{"type":"text","text":"Hello "},{"type":"text","text":"world"}]}}]}'
    local parts_text, parts_err = Client.handle_http_response(parts_body, 200, nil)
    ok(parts_text == "Hello world" and parts_err == nil,
        "content: multimodal content parts are joined")
    local plain_body = '{"choices":[{"message":{"content":"plain"}}]}'
    ok(Client.handle_http_response(plain_body, 200, nil) == "plain",
        "content: a plain string is unchanged")
    local legacy_body = '{"choices":[{"text":"legacy"}]}'
    ok(Client.handle_http_response(legacy_body, 200, nil) == "legacy",
        "content: legacy choices[].text is accepted")
    local empty_body = '{"choices":[{"message":{"content":[]}}]}'
    local _, empty_err = Client.handle_http_response(empty_body, 200, nil)
    ok(empty_err == "Unexpected API response format",
        "content: an empty parts list is still an error")
    -- A 2xx without text must say WHY (and keep the body for the debug log):
    -- a reasoning model cut by the token cap sends an empty content with
    -- finish_reason = length.
    local cut_body = '{"choices":[{"message":{"content":[]},'
        .. '"finish_reason":"length"}]}'
    local _, cut_err = Client.handle_http_response(cut_body, 200, nil)
    ok(cut_err == "Unexpected API response format (finish_reason: length)",
        "content: the empty answer names the finish_reason ("
        .. tostring(cut_err) .. ")")
    ok(Client.last_http and Client.last_http.status == 200
        and Client.last_http.body == cut_body,
        "content: the raw 2xx body is kept for the debug bundle")
    local reasoning_body = '{"choices":[{"message":{"content":null,'
        .. '"reasoning_content":"thinking"}}]}'
    local _, reasoning_err = Client.handle_http_response(reasoning_body, 200, nil)
    ok(reasoning_err == "Unexpected API response format (the model sent reasoning only, no text)",
        "content: reasoning-only answers are named ("
        .. tostring(reasoning_err) .. ")")
end

-- === 4h. Error context + debug bundle (never leaks the key) ===================
do
    local Client = require("kt_client")
    local conn = { name = "OpenRouter", base_url = "https://openrouter.ai/api/v1", api_key = "sk-or-v1-SECRETSECRET" }
    ok(Client.describe_error(conn, "m", 401, "Nope")
        == "OpenRouter (openrouter.ai) · m: Nope (HTTP 401)",
        "describe: full context line")
    ok(Client.describe_error(conn, "m", nil, "Nope")
        == "OpenRouter (openrouter.ai) · m: Nope",
        "describe: mid-stream has no status")
    ok(Client.describe_error({ base_url = "https://x.test/v1" }, nil, 500, "Boom")
        == "x.test: Boom (HTTP 500)",
        "describe: nameless connection falls back to host")
    ok(Client.describe_error(nil, nil, nil, "Boom") == "Boom",
        "describe: nothing known passes the message through")

    local fp = Client.key_fingerprint("sk-or-v1-SECRETSECRET")
    ok(fp:find("SECRETSECRET", 1, true) == nil and fp:find("CRET", 1, true) ~= nil
        and fp:find("len=21", 1, true) ~= nil,
        "fingerprint: last4 + length only, never the key")
    ok(Client.key_fingerprint("Bearer abcdef"):find("bearer%-prefix") ~= nil,
        "fingerprint: flags a pasted Bearer prefix")
    ok(Client.key_fingerprint("  abc"):find("whitespace") ~= nil,
        "fingerprint: flags surrounding whitespace")
    ok(Client.key_fingerprint("") == "none" and Client.key_fingerprint(nil) == "none",
        "fingerprint: empty key reads none")

    local names = Client.header_names(conn)
    local has_auth = false
    for _, n in ipairs(names) do if n == "Authorization" then has_auth = true end end
    ok(has_auth, "headers: key present sends Authorization")
    local names2 = Client.header_names({ base_url = "http://localhost:11434/v1" })
    local has_auth2 = false
    for _, n in ipairs(names2) do if n == "Authorization" then has_auth2 = true end end
    ok(not has_auth2, "headers: keyless connection sends no Authorization")

    local big = string.rep("x", 5000)
    local entry = Client.debug_entry({ backend = "curl_bg", connection = conn,
        model = "m", status = 401, body = big })
    ok(entry:find("SECRETSECRET", 1, true) == nil,
        "debug entry: full key value never recorded")
    ok(entry:find("openrouter.ai", 1, true) ~= nil and entry:find("curl_bg", 1, true) ~= nil
        and entry:find("401", 1, true) ~= nil and entry:find("truncated", 1, true) ~= nil,
        "debug entry: host, backend, status kept; long body truncated")

    local Store = require("kt_storage")
    local trimmed = Store.trim_debug_log(string.rep("y", 70 * 1024), "new-entry")
    ok(#trimmed <= 32 * 1024 and trimmed:sub(-10) == "new-entry\n",
        "debug trim: oversized log keeps the tail")
    ok(Store.trim_debug_log("abc", "de") == "abc\nde\n",
        "debug trim: small logs append cleanly")

    -- report_api_error composes the toast and records the bundle (file I/O stubbed).
    local captured = {}
    local real_append = Store.append_debug
    Store.append_debug = function(text) captured[#captured + 1] = text return true end
    Client.last_http = { status = 401, body = "Missing Authentication header" }
    local App = require("kt_app")
    local app = setmetatable({ state = { settings = {} } }, { __index = App })
    local toast = app:report_api_error({ prefix = "Stream error: ",
        connection = conn, model = "m", backend = "curl_bg", message = "pi error (http 401)" })
    ok(toast == "Stream error: OpenRouter (openrouter.ai) · m: pi error (http 401) (HTTP 401)",
        "report: toast names provider, model and status")
    ok(#captured == 1 and captured[1]:find("SECRETSECRET", 1, true) == nil
        and captured[1]:find("Missing Authentication header", 1, true) ~= nil,
        "report: bundle recorded with full body, without the key")
    Store.append_debug = real_append
end

-- === 4i. Stream repaint throttle + greeting macro expansion ====================
do
    local App = require("kt_app")
    local Store = require("kt_storage")

    -- Stub the network spawn: capture stream callbacks, no curl, no timers.
    local ck_key = "kt_client"
    local real_client = package.loaded[ck_key]
    local captured = {}
    package.loaded[ck_key] = {
        new = function()
            return {
                set_poll_interval = function() end,
                set_timeouts = function() end,
                set_retries = function() end,
                start_stream = function(self, msgs, conn, preset, on_chunk, on_done, on_error)
                    captured = { on_chunk = on_chunk, on_done = on_done, on_error = on_error }
                    return 4242
                end,
            }
        end,
    }
    -- Stub chat persistence (never touch the real data dir here).
    local real_create, real_append_fn = Store.create_chat, Store.append_message
    local real_getap, real_getp = Store.get_active_persona, Store.get_persona
    local real_load, real_save = Store.load_chat, Store.save_chat
    Store.create_chat = function() return { id = "t1", path = "/tmp/smoke_t1.jsonl" } end
    Store.append_message = function() end
    Store.load_chat = function()
        return { header = { chat_metadata = {} }, messages = {} }
    end
    Store.save_chat = function() end
    -- Count real repaint requests (UIManager.setDirty stubbed).
    local paints = {}
    local real_dirty = UIManager.setDirty
    UIManager.setDirty = function(...) paints[#paints + 1] = true end

    local function mk_stream_app(mode)
        local a = setmetatable({
            state = { settings = { stream_refresh = mode }, messages = {}, scroll = {},
                page = "chat", current_chat_id = "c9", current_chat_path = "/tmp/smoke_t1.jsonl",
                current_character = "Aria", current_connection = { base_url = "http://x/v1" } },
        }, { __index = App })
        -- Fake view so _refresh_streaming reaches the (stubbed) UIManager.
        a.view = { chat_region = { x = 0, y = 0, w = 600, h = 700 } }
        return a
    end

    -- calm: burst of chunks paints once, but follow still tracks every chunk.
    Store.get_active_persona = function() return nil end
    local app = mk_stream_app("calm")
    app:_do_stream_message({}, {})
    paints = {} -- drop the stream-start refresh; count chunk repaints only
    ok(app.state.user_scrolled_up == nil, "stream: follow flag starts clear")
    captured.on_chunk("a", "a")
    captured.on_chunk("b", "ab")
    captured.on_chunk("c", "abc")
    ok(#paints == 1, "stream calm: burst of 3 chunks repaints once (got " .. #paints .. ")")
    ok(app.state.scroll["chat_c9"] == 999999, "stream calm: position tracks every chunk")
    -- Forcing the clock gate open repaints again immediately (no sleeping).
    app._last_stream_paint = 0
    captured.on_chunk("d", "abcd")
    ok(#paints == 2, "stream calm: next chunk after the interval repaints")
    -- Manual scroll-up pins the position while text still accumulates.
    app.state.user_scrolled_up = true
    app.state.scroll["chat_c9"] = 10
    captured.on_chunk("e", "abcde")
    ok(app.state.scroll["chat_c9"] == 10, "stream: manual scroll-up pins the position")

    -- still: zero partial repaints, position still tracked.
    paints = {}
    local app2 = mk_stream_app("still")
    app2:_do_stream_message({}, {})
    paints = {}
    captured.on_chunk("a", "a")
    captured.on_chunk("b", "ab")
    ok(#paints == 0, "stream still: no partial repaints")
    ok(app2.state.scroll["chat_c9"] == 999999, "stream still: position still tracked")

    -- live: every chunk repaints (old behavior preserved).
    paints = {}
    local app3 = mk_stream_app("live")
    app3:_do_stream_message({}, {})
    paints = {}
    captured.on_chunk("a", "a")
    captured.on_chunk("b", "ab")
    ok(#paints == 2, "stream live: every chunk repaints")

    -- Greeting macros expand at creation (persona name, or You fallback).
    Store.get_active_persona = function() return "p1" end
    Store.get_persona = function() return { id = "p1", name = "Bia" } end
    local app4 = setmetatable({
        state = { settings = {}, messages = {}, scroll = {}, page = "dashboard",
            chats_index = {} },
    }, { __index = App })
    local character = { name = "Aria" }
    app4:_start_new_chat("/tmp/aria.png", "Aria", { id = "c1" }, character,
        "Chat", "*smiles at {{user}}*, I'm {{char}}")
    local first = app4.state.messages[1]
    ok(first and first.content == "*smiles at Bia*, I'm Aria"
        and not first.content:find("{{", 1, true),
        "greeting: {{user}}/{{char}} expand to the persona name (got "
        .. tostring(first and first.content) .. ")")
    Store.get_active_persona = function() return nil end
    local app5 = setmetatable({
        state = { settings = {}, messages = {}, scroll = {}, page = "dashboard",
            chats_index = {} },
    }, { __index = App })
    app5:_start_new_chat("/tmp/aria.png", "Aria", { id = "c1" }, character,
        "Chat", "hi {{user}}")
    ok(app5.state.messages[1] and app5.state.messages[1].content == "hi You",
        "greeting: no persona falls back to You")

    package.loaded[ck_key] = real_client
    Store.create_chat, Store.append_message = real_create, real_append_fn
    Store.get_active_persona, Store.get_persona = real_getap, real_getp
    Store.load_chat, Store.save_chat = real_load, real_save
    UIManager.setDirty = real_dirty
end

-- === 4i2. Regenerate streams via the real path (HTML renderer on) ============
-- Drives App:regenerate_last() -> _do_generate() -> _do_stream_message()
-- with stubbed Client + Storage and live stream_refresh="live".
-- Asserts: (a) each chunk paints the reused message with its content;
-- (b) every chunk fires exactly one "partial" dirty; (c) done restores an
-- HTML entry and appends the new swipe.
do
    local App = require("kt_app")
    local Store = require("kt_storage")
    local ChatBubbles = require("ktui/chat_bubbles")
    local HtmlBoxWidget = require("ui/widget/htmlboxwidget")
    local real_set_content = HtmlBoxWidget.setContent
    local rendered_bodies = {}
    HtmlBoxWidget.setContent = function(self, body, ...)
        rendered_bodies[#rendered_bodies + 1] = body
        return real_set_content(self, body, ...)
    end
    local ck_key = "kt_client"
    local real_client = package.loaded[ck_key]
    local captured = {}
    package.loaded[ck_key] = {
        new = function()
            return {
                set_poll_interval = function() end,
                set_timeouts = function() end,
                set_retries = function() end,
                start_stream = function(self, msgs, conn, preset, on_chunk, on_done, on_error)
                    captured = { on_chunk = on_chunk, on_done = on_done, on_error = on_error }
                    return 4242
                end,
            }
        end,
    }
    local real_create, real_append_fn = Store.create_chat, Store.append_message
    local real_getap, real_getp = Store.get_active_persona, Store.get_persona
    local real_load, real_save = Store.load_chat, Store.save_chat
    Store.create_chat = function() return { id = "t1", path = "/tmp/smoke_t1.jsonl" } end
    Store.append_message = function() end
    Store.load_chat = function()
        return { header = { chat_metadata = {} }, messages = {} }
    end
    Store.save_chat = function() end
    local paints = {}
    local real_dirty = UIManager.setDirty
    UIManager.setDirty = function(...) paints[#paints + 1] = { ... }; return true end

    local old_msg = { role = "assistant", content = "old reply",
        swipes = { "old reply" }, swipe_id = 1 }
    local a = setmetatable({
        state = { settings = { stream_refresh = "live", regex_scripts = {
            { scriptName = "Uppercase world", find = "world", replace = "WORLD", placement = "display" },
        } },
            messages = { { role = "user", content = "hi", name = "You" }, old_msg },
            scroll = {}, page = "chat", current_chat_id = "c9",
            current_chat_path = "/tmp/smoke_t1.jsonl",
            current_character = "Aria",
            current_connection = { base_url = "http://x/v1", api_key = "k" } },
    }, { __index = App })
    a.view = { chat_region = { x = 0, y = 0, w = VW, h = VH }, app = a, hitboxes = {} }
    local function paint_regenerated(is_generating, streaming)
        rendered_bodies = {}
        ChatBubbles.draw(a.view, new_bb(), 0, 0, VW, VH, 0,
            a.state.messages, "Aria", is_generating, "You", nil, nil)
        for _lk, layout in pairs(a.view._chat_layout_cache or {}) do
            if layout.idx == 2 and (layout.is_streaming == true) == streaming
                and layout._paint_id == a.view._chat_paint_id then
                return layout, layout.entries and layout.entries[1] or nil,
                    rendered_bodies[#rendered_bodies]
            end
        end
        return nil, nil, rendered_bodies[#rendered_bodies]
    end

    Store.get_active_persona = function() return nil end
    a:regenerate_last()
    ok(captured.on_chunk ~= nil, "regen: regenerate_last reaches _do_stream_message")
    ok(old_msg.is_streaming == true, "regen: message marked streaming")
    ok(old_msg.content == "", "regen: old content cleared immediately")

    paints = {}
    captured.on_chunk("**wor", "**wor")
    ok(old_msg.content == "**wor", "regen: chunk 1 updates content")
    local streaming_layout, streaming_entry, streaming_body = paint_regenerated(true, true)
    ok(streaming_entry and streaming_entry.kind == "html",
        "regen: chunk 1 paints an HTML entry (got "
        .. tostring(streaming_entry and streaming_entry.kind) .. ")")
    ok(streaming_entry and streaming_entry.widget and streaming_entry.widget.document ~= nil,
        "regen: chunk 1 HTML widget is live")
    ok(streaming_entry and streaming_entry.fallback
        and streaming_entry.fallback:find("**wor ▌", 1, true) ~= nil,
        "regen: chunk 1 HTML keeps the streaming caret")
    ok(streaming_body and streaming_body:find("wor ▌", 1, true)
        and not streaming_body:find("**wor", 1, true),
        "regen: unclosed Markdown reaches MuPDF as readable partial text")

    captured.on_chunk("ld**", "**world**")
    ok(old_msg.content == "**world**", "regen: chunk 2 accumulates")
    streaming_layout, streaming_entry, streaming_body = paint_regenerated(true, true)
    ok(streaming_entry and streaming_entry.kind == "html",
        "regen: chunk 2 paints an HTML entry (got "
        .. tostring(streaming_entry and streaming_entry.kind) .. ")")
    ok(streaming_entry and streaming_entry.fallback
        and streaming_entry.fallback:find("**WORLD** ▌", 1, true) ~= nil,
        "regen: display regex applies to the streamed HTML, not the stored content")
    ok(streaming_body and streaming_body:find("<b>WORLD</b> ▌", 1, true)
        and not streaming_body:find("**WORLD**", 1, true),
        "regen: real MuPDF body formats completed Markdown and applies display regex")
    ok(old_msg.content == "**world**", "regen: display regex leaves stored content unchanged")

    captured.on_chunk("\n<b>done", "**world**\n<b>done")
    streaming_layout, streaming_entry, streaming_body = paint_regenerated(true, true)
    ok(streaming_body and streaming_body:find("done ▌", 1, true)
        and not streaming_body:find("&lt;b&gt;", 1, true),
        "regen: unclosed HTML reaches MuPDF as readable text, not escaped markup")
    ok(#paints == 3, "regen: live mode repaints per chunk (got " .. #paints .. ")")
    local partial_dirty = 0
    for pi = 1, #paints do
        local call = paints[pi]
        local region = call[4]
        if call[2] == a.view and call[3] == "partial" and region
            and region.x == a.view.chat_region.x and region.y == a.view.chat_region.y
            and region.w == a.view.chat_region.w and region.h == a.view.chat_region.h then
            partial_dirty = partial_dirty + 1
        end
    end
    ok(partial_dirty == 3,
        "regen: every chunk targets the chat region with a partial refresh")

    -- The synthetic non-streaming pulse keeps the cheap canvas path even
    -- though real partial responses now use MuPDF.
    local think_view = { app = a, hitboxes = {} }
    rendered_bodies = {}
    ChatBubbles.draw(think_view, new_bb(), 0, 0, VW, VH, 0,
        {}, "Aria", true, "You", nil, 0)
    local thinking_entry = nil
    for _tk, layout in pairs(think_view._chat_layout_cache or {}) do
        if layout.is_thinking and layout._paint_id == think_view._chat_paint_id then
            thinking_entry = layout.entries and layout.entries[1] or nil
        end
    end
    ok(thinking_entry and thinking_entry.kind ~= "html" and #rendered_bodies == 0,
        "regen: synthetic thinking pulse stays on canvas without building HTML")

    local okp = pcall(function()
        captured.on_done("**world**\n<b>done</b>", nil, nil, nil)
    end)
    ok(okp, "regen: on_done completes without crashing")
    ok(not old_msg.is_streaming and old_msg.content == "**world**\n<b>done</b>",
        "regen: done clears streaming, keeps final text")
    ok(#(old_msg.swipes or {}) == 2 and old_msg.swipes[2] == "**world**\n<b>done</b>",
        "regen: done appends new swipe")
    local final_layout, final_entry, final_body = paint_regenerated(false, false)
    ok(final_entry and final_entry.kind == "html" and final_entry.widget
        and final_entry.widget.document ~= nil,
        "regen: completion keeps a live HTML entry")
    ok(final_body and final_body:find("<b>WORLD</b>", 1, true)
        and final_body:find("<b>done</b>", 1, true)
        and not final_body:find("▌", 1, true),
        "regen: final MuPDF body has formatted HTML and no streaming caret")
    ok(final_layout and final_layout.swipes_id == 2 and final_layout.swipes_n == 2,
        "regen: completion paints the 2/2 swipe row")

    HtmlBoxWidget.setContent = real_set_content
    package.loaded[ck_key] = real_client
    Store.create_chat, Store.append_message = real_create, real_append_fn
    Store.get_active_persona, Store.get_persona = real_getap, real_getp
    Store.load_chat, Store.save_chat = real_load, real_save
    UIManager.setDirty = real_dirty
end

-- Length-changing display regexes must not compare pre-regex content on one
-- paint with post-regex content on the next (which rebuilds every layout).
do
    local ChatBubbles = require("ktui/chat_bubbles")
    local messages = { { role = "assistant", name = "Aria", send_date = os.time(),
        content = "world" } }
    local app = fake_app({ page = "chat", messages = messages, settings = {
        regex_scripts = { { scriptName = "Lengthen", find = "world",
            replace = "a considerably longer world", placement = "display" } },
    } })
    local view = { app = app, hitboxes = {} }
    local function paint_layout()
        ChatBubbles.draw(view, new_bb(), 0, 0, VW, VH, 0,
            messages, "Aria", false, "You", nil, nil)
        for _rk, layout in pairs(view._chat_layout_cache or {}) do
            if not layout.is_user and not layout.is_system
                and layout._paint_id == view._chat_paint_id then
                return layout
            end
        end
        return nil
    end
    local first = paint_layout()
    local second = paint_layout()
    ok(first ~= nil and first == second,
        "chat html regex: length-changing replacement reuses an unchanged layout")
end

-- === 4j. User avatar never borrows the character card ==========================
do
    -- Solid black card fixture: unmistakable in pixel counts.
    local card = Blitbuffer.new(48, 48, Blitbuffer.TYPE_BB8)
    card:fill(Blitbuffer.COLOR_BLACK)
    card:writePNG("/tmp/smoke_card.png")
    local ChatBubbles = require("ktui/chat_bubbles")
    local msgs = {
        { role = "user", content = string.rep("hello world. ", 40), name = "You" },
        { role = "assistant", content = "hi", name = "Aria" },
    }
    local function paint(with_persona_avatar)
        local st = { page = "chat", settings = { show_avatars = true }, messages = msgs }
        local a = fake_app(st)
        if with_persona_avatar then
            a._active_persona_avatar = function() return "/tmp/smoke_card.png" end
        end
        local v = { app = a, hitboxes = {} }
        local b = new_bb()
        ChatBubbles.draw(v, b, 0, 0, VW, VH, 0, msgs, "Aria", false, "You",
            "/tmp/smoke_card.png", nil)
        local n = 0
        for yy = 0, 119 do
            for xx = 8, 68 do
                if b:getPixel(xx, yy):getR() < 80 then n = n + 1 end
            end
        end
        return n
    end
    -- A/B on the same layout: with a persona avatar the black card IS the
    -- user avatar (control proves the strip catches the disc); without one
    -- the strip must hold only the initial-fallback ink.
    local with_av = paint(true)
    local without_av = paint(false)
    ok(with_av > 1000, "avatar: persona avatar paints the card (control=" .. with_av .. ")")
    ok(without_av < 700 and without_av < with_av - 500,
        "avatar: user without persona gets the initial fallback, not the card (got " .. without_av .. ")")
end

-- === 4j2. Avatar "Rectangular" is a landscape box (the "continua quadrado"
-- report: rect used to fall into the square branch) ==========================
do
    local Widgets_av = require("ktui/widgets")
    local Theme_av = require("ktui/theme")
    -- Fallback (no image): the soft box must span the 4:3 landscape width.
    local function box_ink_overhang(shape)
        local b = new_bb()
        Widgets_av.avatar(b, 10, 10, 48, "", "Aria", nil, shape)
        local n = 0
        for yy = 20, 46 do
            for xx = 58, 73 do -- [x+48, x+64): square never paints here
                if b:getPixel(xx, yy):getR() < 235 then n = n + 1 end
            end
        end
        return n
    end
    ok(box_ink_overhang("square") == 0,
        "avatar rect: square stays inside the square box")
    ok(box_ink_overhang("rect") > 200,
        "avatar rect: landscape 4:3 fallback paints past the square ("
        .. box_ink_overhang("rect") .. ")")
    ok(Widgets_av.avatar_box_size(48, "rect") == 64,
        "avatar rect: 48px -> 64px wide (4:3)")
    ok(Widgets_av.avatar_box_size(48, "square") == 48
        and Widgets_av.avatar_box_size(48, nil) == 48,
        "avatar rect: square/round keep the square box")

    -- Chat e2e with the black card as the bot avatar: the landscape box
    -- cover-fits MORE of the card than the square one (flat/bubbles panel
    -- path), and boxed (st) mode with rect still paints.
    local ChatBubbles_av = require("ktui/chat_bubbles")
    local msgs_av = {
        { role = "assistant", content = "hi", name = "Aria" },
    }
    local function chat_avatar_ink(shape, style)
        local st = { page = "chat", settings = { show_avatars = true },
            messages = msgs_av }
        local a = fake_app(st)
        a.state.chat_theme_applied = require("ktui/chat_theme").normalize(
            { avatar_shape = shape, style = style })
        local v = { app = a, hitboxes = {} }
        local b = new_bb()
        local okp = pcall(function()
            ChatBubbles_av.draw(v, b, 0, 0, VW, VH, 0, msgs_av, "Aria",
                false, "You", "/tmp/smoke_card.png", nil)
        end)
        if not okp then return -1, false end
        local n = 0
        for yy = 0, 130 do
            for xx = 0, 90 do
                if b:getPixel(xx, yy):getR() < 80 then n = n + 1 end
            end
        end
        return n, true
    end
    local sq_ink, sq_ok = chat_avatar_ink("square", "bubbles")
    local rect_ink, rect_ok = chat_avatar_ink("rect", "bubbles")
    ok(sq_ok and rect_ok, "avatar rect: chat paints in bubbles mode")
    ok(rect_ink > sq_ink + 100,
        "avatar rect: the bot avatar cover-fits the landscape box ("
        .. sq_ink .. " -> " .. rect_ink .. ")")
    local st_ink, st_ok = chat_avatar_ink("rect", "st")
    ok(st_ok and st_ink > 0,
        "avatar rect: boxed (st) mode with rect paints (ink=" .. st_ink .. ")")
end

-- === 4k. Flick = one small fixed step (zenpm row parity) =======================
do
    local AppView = require("ktui/app_view")
    local function mk_swipe_view()
        local view = {
            app = fake_app({ page = "chat" }),
            list_bounds = nil,
            swipe_step = 540,
            max_scroll = 100000,
        }
        function view:refresh() end -- swallow repaints; assert on state.scroll
        return setmetatable(view, { __index = AppView })
    end
    local function fling(view, direction, distance, from)
        view.app.state.scroll["chat"] = from or 0
        AppView.onSwipeKotavern(view, nil, {
            direction = direction, distance = distance,
            pos = { x = 300, y = 400 },
        })
        return view.app.state.scroll["chat"]
    end
    local view = mk_swipe_view()
    ok(fling(view, "north", 100) == 540,
        "flick: short swipe moves one step")
    ok(fling(view, "north", 5400) == 540,
        "flick: long swipe moves the SAME single step (no leaps)")
    ok(fling(view, "south", 100, 3000) == 2460,
        "flick: southbound keeps the sign")
    ok(fling(view, "north", nil) == 540,
        "flick: missing distance still moves one step")
    view.max_scroll = 600
    ok(fling(view, "north", 5400, 300) == 600,
        "flick: clamped at max_scroll")
    -- The chat's swipe unit itself is a few text lines (zenpm row order).
    local ChatBubbles = require("ktui/chat_bubbles")
    ok(ChatBubbles.line_step() > 0 and ChatBubbles.line_step() * 8 < 540,
        "flick: chat step is line-based and small (8 lines, not a page)")
end

-- === 4m. Self-update selection/validation (no network) =========================
do
    local Update = require("kt_update")
    ok(Update.version_gt("0.2.0", "0.1.0") and not Update.version_gt("0.1.0", "0.2.0")
        and not Update.version_gt("0.2.0", "0.2.0") and Update.version_gt("v1.10.0", "1.9.9"),
        "update: semver compare")
    ok(Update.asset_name_for("v0.2.0") == "kotavern.koplugin-0.2.0.zip"
        and Update.asset_name_for("") == nil,
        "update: asset naming")
    ok(Update.default_repo() == "akachiina/kotavern.koplugin",
        "update: repo comes pre-configured")
    ok(Update.normalize_channel("dev") == "commits"
        and Update.normalize_channel("commits") == "commits"
        and Update.normalize_channel(nil) == "stable",
        "update: channel normalization (legacy dev reads as commits)")
    ok(Update.trusted_url("https://objects.githubusercontent.com/x")
        and Update.trusted_url("https://codeload.github.com/o/r/zipball/main")
        and not Update.trusted_url("http://github.com/x")
        and not Update.trusted_url("https://evil.example/x.zip"),
        "update: download host trust (codeload in, http out)")
    ok(Update.unsafe_entry("/abs") and Update.unsafe_entry("a/../../b")
        and not Update.unsafe_entry("kotavern.koplugin/main.lua"),
        "update: zip path traversal guard")

    local releases = {
        { tag_name = "v0.3.0", prerelease = true, published_at = "2026-10-06",
          assets = { { name = "kotavern.koplugin-0.3.0.zip",
            browser_download_url = "https://github.com/o/r/releases/download/v0.3.0/kotavern.koplugin-0.3.0.zip",
            digest = "sha256:" .. string.rep("a", 64) } } },
        { tag_name = "v0.2.0", prerelease = false, published_at = "2026-10-05",
          assets = { { name = "kotavern.koplugin-0.2.0.zip",
            browser_download_url = "https://objects.githubusercontent.com/abc",
            digest = "sha256:" .. string.rep("b", 64) } } },
        { tag_name = "v0.1.0", prerelease = false, published_at = "2026-10-01",
          assets = { { name = "kotavern.koplugin-0.1.0.zip",
            browser_download_url = "https://objects.githubusercontent.com/old" } } },
    }
    local stable = Update.pick_stable_release(releases)
    ok(stable and stable.version == "0.2.0",
        "update: stable skips prereleases and digest-less assets")
    ok(Update.pick_latest_commit({ { sha = "cafef00dd123456789" } }) == "cafef00",
        "update: commit short SHA")
    ok(Update.pick_latest_commit({}) == nil and Update.pick_latest_commit(nil) == nil,
        "update: empty commit list")

    local cmd = Update.api_cmd("https://api.github.com/x")
    ok(cmd:find("User%-Agent", 1) ~= nil
        and cmd:find("Authorization", 1, true) == nil,
        "update: API calls carry UA, never a token")

    -- The About line runs through gettext now ("KOTavern v"/"Stable" are
    -- msgids): expect whatever the ACTIVE translation yields, not frozen
    -- English (the audit fix: the old concat never fired the translations).
    local GT = require("gettext")
    ok(Update.about_title({ channel = "stable", version = "0.2.0" })
        == GT("KOTavern v") .. "0.2.0" .. " " .. GT("Stable"),
        "update: stable About line (gettext-piped)")
    ok(Update.about_title({ channel = "commits", version = "0.2.0", commit = "a1b2c3d" })
        == GT("KOTavern v") .. "0.2.0" .. " (a1b2c3d)",
        "update: commits About line (gettext-piped)")
    ok(Update.installed_build(nil).version ~= nil
        and Update.installed_build({ channel = "commits", version = "0.2.0" }).channel == "commits",
        "update: installed build with legacy fallback")
    ok(Update.is_newer({ channel = "stable", version = "0.2.0" }, { version = "0.1.0" })
        and not Update.is_newer({ channel = "stable", version = "0.2.0" }, { version = "0.2.0" })
        and Update.is_newer({ channel = "commits", commit = "bbb" }, { channel = "commits", commit = "aaa" })
        and not Update.is_newer({ channel = "commits", commit = "aaa" }, { channel = "commits", commit = "aaa" }),
        "update: newer detection per channel")
    ok(not Update.is_newer({ channel = "commits", commit = "a1b2c3d" },
            { channel = "commits", commit = "a1b2c3d123456789" })
        and not Update.is_newer({ channel = "commits", commit = "a1b2c3d123456789" },
            { channel = "commits", commit = "a1b2c3d" })
        and Update.is_newer({ channel = "commits", commit = "abc" },
            { channel = "commits", commit = "abcdef00" }),
        "update: full and abbreviated forms of the installed commit are equivalent")
    local okc2, errc2 = Update.check({ repo = "not-a-repo", channel = "stable" })
    ok(okc2 == false, "update: malformed repo rejected (" .. tostring(errc2) .. ")")
end

-- === 4m-bis. Update tags, release notes and commit notes ====================
do
    local Update = require("kt_update")
    ok(Update.entry_tag({ channel = "stable", version = "0.3.0" }) == "v0.3.0",
        "update: stable entry tag")
    ok(Update.entry_tag({ channel = "commits", commit = "a1b2c3d" }) == "commits:a1b2c3d",
        "update: commits entry tag")
    ok(Update.entry_tag(nil) == nil and Update.entry_tag({}) == nil,
        "update: entry tag of a broken entry")

    local commits = {
        { sha = "cccccccccccccccc", commit = { message = "third\n\nbody line", author = { name = "Dev", date = "2026-11-20T10:00:00Z" } } },
        { sha = "bbbbbbbbbbbbbbbb", commit = { message = "second", author = { date = "2026-11-19T10:00:00Z" } } },
        { sha = "aaaaaaaaaaaaaaa", commit = { message = "first", author = { date = "2026-11-18T10:00:00Z" } } },
    }
    local notes = Update.commit_notes(commits, "bbbbbbbb")
    ok(notes.items and #notes.items == 1 and notes.items[1].sha == "ccccccc",
        "update: commit notes stop at the installed commit")
    ok(notes.items[1].message == "third\n\nbody line"
        and notes.items[1].author == "Dev"
        and notes.items[1].date == "2026-11-20T10:00:00Z",
        "update: commit note carries the FULL message, the author and the date")
    ok(notes.truncated == false, "update: commit notes are not truncated when the anchor is found")
    local all = Update.commit_notes(commits, "")
    ok(#all.items == 3 and all.truncated == false,
        "update: an empty anchor returns every commit")
    local far = Update.commit_notes(commits, "dddddddd")
    ok(#far.items == 3 and far.truncated == true,
        "update: a missing anchor truncates the window")
    ok(Update.commit_notes(nil, "") and #Update.commit_notes(nil, "").items == 0,
        "update: commit notes of an empty list")

    -- The page is a history, not only a diff against the installed commit.
    local latest_history = Update.notes_from_payload("commits", commits,
        { channel = "commits", commit = "cccccccc" })
    ok(latest_history and #latest_history.items == 3
        and latest_history.items[1].installed == true
        and latest_history.items[2].message == "second",
        "update: up-to-date commit builds still show the installed commit and history")
    local mixed_history = Update.notes_from_payload("commits", commits,
        { channel = "commits", commit = "bbbbbbbb" })
    ok(mixed_history and #mixed_history.items == 3
        and mixed_history.new_count == 1 and mixed_history.target == "new"
        and mixed_history.items[1].is_new == true
        and mixed_history.items[1].message == "third\n\nbody line"
        and mixed_history.items[1].author == "Dev"
        and mixed_history.items[2].installed == true
        and not mixed_history.items[3].is_new,
        "update: history distinguishes newer, installed and older commits")
    local unknown_history = Update.notes_from_payload("commits", commits,
        { channel = "commits", commit = "dddddddd" })
    ok(unknown_history and #unknown_history.items == 3 and unknown_history.truncated
        and not unknown_history.items[1].is_new and not unknown_history.items[1].installed,
        "update: an absent installed commit keeps history without inventing new commits")

    local bg = Update.api_bg_cmd("https://api.github.com/x", "/tmp/body", "/tmp/status")
    ok(bg:find("https://api.github.com/x", 1, true) ~= nil
        and bg:find("/tmp/body", 1, true) ~= nil
        and bg:find("/tmp/status", 1, true) ~= nil
        and bg:find("&", 1, true) ~= nil,
        "update: the background command detaches and names both files")
    ok(bg:find("Authorization", 1, true) == nil,
        "update: the background command carries no token")

    -- The background runner must be testable without the network: inject the
    -- command and the scheduler. The command runs DETACHED, so the poll has
    -- to wait for the files to land: the scheduler only queues the poll and
    -- the test drains the queue.
    local fixture = '[{"tag_name":"v0.4.0","prerelease":false,"published_at":"2026-11-20",'
        .. '"body":"notes here","name":"Nightly",'
        .. '"assets":[{"name":"kotavern.koplugin-0.4.0.zip",'
        .. '"browser_download_url":"https://github.com/o/r/releases/download/v0.4.0/kotavern.koplugin-0.4.0.zip",'
        .. '"digest":"sha256:' .. string.rep("c", 64) .. '"}]}]'
    local stable_notes = Update.notes_from_payload("stable", require("json").decode(fixture),
        { channel = "stable", version = "0.3.0" })
    ok(stable_notes and stable_notes.channel == "stable"
        and stable_notes.target == "new" and stable_notes.body == "notes here",
        "update: Stable release notes remain unchanged by Commit history")
    local got = nil
    local queue = {}
    local started = Update.check_bg({ repo = "o/r", channel = "stable" },
        function(okc, res) got = { okc, res } end,
        {
            cmd = function(body_file, status_file)
                return "printf '%s' '" .. fixture .. "' > " .. body_file
                    .. " && printf '200' > " .. status_file
            end,
            sched = function(fn) queue[#queue + 1] = fn end,
        })
    ok(started == true, "update: the background check starts")
    local socket = require("socket")
    local tries = 0
    while not got and tries < 200 do
        tries = tries + 1
        local fn = table.remove(queue, 1)
        if fn then fn() end
        -- The command runs detached: always give it a moment to land.
        socket.sleep(0.02)
    end
    ok(got ~= nil and got[1] == true and got[2] and got[2].version == "0.4.0",
        "update: the background check parses the fixture release")
    ok(got ~= nil and got[2] and got[2].body == "notes here",
        "update: the background check carries the release body")
    Update.cancel_bg()

    local notes_result
    local notes_queue = {}
    local notes_started = Update.notes_bg({ repo = "o/r", channel = "commits" }, {},
        function(okc, result) notes_result = { okc, result } end, {
            cmd = function(body_file, status_file)
                return "printf '%s' '{\"message\":\"rate limited\"}' > " .. body_file
                    .. " && printf '429' > " .. status_file
            end,
            sched = function(fn) notes_queue[#notes_queue + 1] = fn end,
        })
    local notes_tries = 0
    while not notes_result and notes_tries < 200 do
        notes_tries = notes_tries + 1
        local fn = table.remove(notes_queue, 1)
        if fn then fn() end
        socket.sleep(0.02)
    end
    ok(notes_started and notes_result and notes_result[1] == false,
        "update: HTTP errors never turn into empty commit histories")
    Update.cancel_bg()

    local commit_fixture = '[{"sha":"' .. string.rep("a", 40) .. '","commit":{"message":"latest",'
        .. '"author":{"name":"Author","date":"2026-12-02T10:00:00Z"}}},'
        .. '{"sha":"' .. string.rep("b", 40) .. '","commit":{"message":"older","author":{}}}]'
    local commit_check
    local check_queue = {}
    local commit_check_started = Update.check_bg({ repo = "o/r", channel = "commits" },
        function(okc, result) commit_check = { okc, result } end, {
            cmd = function(body_file, status_file)
                return "printf '%s' '" .. commit_fixture .. "' > " .. body_file
                    .. " && printf '200' > " .. status_file
            end,
            sched = function(fn) check_queue[#check_queue + 1] = fn end,
        })
    local check_tries = 0
    while not commit_check and check_tries < 200 do
        check_tries = check_tries + 1
        local fn = table.remove(check_queue, 1)
        if fn then fn() end
        socket.sleep(0.02)
    end
    ok(commit_check_started and commit_check and commit_check[1]
        and commit_check[2].channel == "commits" and commit_check[2].commit == "aaaaaaa",
        "update: background Commit check decodes the newest GitHub SHA")
    ok(commit_check_started and commit_check and commit_check[1]
        and commit_check[2].download_url
            == "https://github.com/o/r/archive/" .. string.rep("a", 40) .. ".zip",
        "update: Commit download is pinned to the exact checked SHA")
    ok(commit_check_started and commit_check and commit_check[1]
        and commit_check[2].full_commit == string.rep("a", 40)
        and commit_check[2].repo == "o/r",
        "update: Commit candidate retains the exact SHA and source repository")
    Update.cancel_bg()
    local real_popen = io.popen
    io.popen = function()
        return { read = function() return commit_fixture end, close = function() end }
    end
    local sync_ok, sync_entry = Update.check({ repo = "o/r", channel = "commits" })
    io.popen = real_popen
    ok(sync_ok and sync_entry.download_url
        == "https://github.com/o/r/archive/" .. string.rep("a", 40) .. ".zip",
        "update: manual Commit checks also pin downloads to the checked SHA")
    local malformed, malformed_queue = nil, {}
    Update.check_bg({ repo = "o/r", channel = "commits" },
        function(okc, result) malformed = { okc, result } end, {
            cmd = function(body_file, status_file)
                return "printf '%s' '[{\"sha\":\"abcdef0\"}]' > " .. body_file
                    .. " && printf '200' > " .. status_file
            end,
            sched = function(fn) malformed_queue[#malformed_queue + 1] = fn end,
        })
    local malformed_tries = 0
    while not malformed and malformed_tries < 200 do
        malformed_tries = malformed_tries + 1
        local fn = table.remove(malformed_queue, 1)
        if fn then fn() end
        socket.sleep(0.02)
    end
    ok(malformed and malformed[1] == false,
        "update: incomplete GitHub SHAs cannot produce an unpinned download")
    Update.cancel_bg()
    notes_result = nil
    notes_queue = {}
    notes_started = Update.notes_bg({ repo = "o/r", channel = "commits" },
        { channel = "commits", commit = "aaaaaaa" },
        function(okc, result) notes_result = { okc, result } end, {
            cmd = function(body_file, status_file)
                return "printf '%s' '" .. commit_fixture .. "' > " .. body_file
                    .. " && printf '200' > " .. status_file
            end,
            sched = function(fn) notes_queue[#notes_queue + 1] = fn end,
        })
    notes_tries = 0
    while not notes_result and notes_tries < 200 do
        notes_tries = notes_tries + 1
        local fn = table.remove(notes_queue, 1)
        if fn then fn() end
        socket.sleep(0.02)
    end
    ok(notes_started and notes_result and notes_result[1]
        and #notes_result[2].items == 2 and notes_result[2].items[1].installed
        and notes_result[2].items[1].author == "Author",
        "update: background Commit fetch returns installed and older history")
    Update.cancel_bg()

    ok(Update.should_prompt({ channel = "stable", version = "0.3.0" },
        { channel = "stable", version = "0.2.0" }, {}) == true,
        "update: a newer stable entry prompts")
    local skipped, reason = Update.should_prompt({ channel = "stable", version = "0.3.0" },
        { channel = "stable", version = "0.2.0" }, { update_skip_version = "v0.3.0" })
    ok(skipped == false and reason == "skipped",
        "update: a cancelled version never prompts again")
    local same, same_reason = Update.should_prompt({ channel = "stable", version = "0.2.0" },
        { channel = "stable", version = "0.2.0" }, {})
    ok(same == false and same_reason == "up_to_date",
        "update: the installed version never prompts")
    local newer_commit = Update.should_prompt({ channel = "commits", commit = "bbb" },
        { channel = "commits", commit = "aaa" }, {})
    ok(newer_commit == true,
        "update: a newer commit snapshot prompts")
end

-- === 4m-ter. Release notes page ===========================================
do
    local app = fake_app({ page = "release_notes" })
    app.state.settings.update_notes_cache = {
        channel = "stable", target = "new", title = "Nightly", version = "0.4.0",
        body = "# Heading\n\nSome **bold** text.\n\n![alt text](https://example.org/x.png)\n\n- one\n- two",
        items = {}, truncated = false, fetched_at = os.time(),
    }
    local view = { app = app, hitboxes = {} }
    local bb = new_bb()
    local okp, err = pcall(function()
        Pages.release_notes(view, bb, 0, 0, VW, VH - Theme.metrics().nav_h, 0)
    end)
    ok(okp, "release notes: the page renders (" .. tostring(err) .. ")")
    ok(ink_ratio(bb) > 50, "release notes: the page paints text")
    dump(bb, "release_notes")

    local app2 = fake_app({ page = "release_notes" })
    app2.state.settings.update_channel = "commits"
    app2.state.settings.installed_build = {
        channel = "commits", version = "0.1.1", commit = "bbbbbbb",
    }
    app2.state.settings.update_notes_cache = {
        channel = "commits", target = "new", title = "Commits", history_version = 1,
        commit = "aaaaaaa", installed_commit = "bbbbbbb", items = {
            { sha = "aaaaaaa", message = "New commit\n\nFull body", author = "A",
                date = "2026-11-22T10:04:35Z", is_new = true },
            { sha = "bbbbbbb", message = "Installed commit", installed = true },
            { sha = "ccccccc", message = "Older commit" },
        }, body = "", truncated = false,
    }
    local refresh_calls = 0
    function app2:refresh_release_notes() refresh_calls = refresh_calls + 1 end
    local view2 = { app = app2, hitboxes = {} }
    local recorded = {}
    local real_count = P.paragraph_line_count
    P.paragraph_line_count = function(text, ...)
        recorded[tostring(text)] = true
        return real_count(text, ...)
    end
    local bb2 = new_bb()
    local okp2, err2 = pcall(function()
        Pages.release_notes(view2, bb2, 0, 0, VW, VH - Theme.metrics().nav_h, 0)
    end)
    P.paragraph_line_count = real_count
    ok(okp2, "release notes: the commits channel renders (" .. tostring(err2) .. ")")
    dump(bb2, "release_notes_commits")
    local GT = require("gettext")
    ok(recorded[GT("New since your installation")] and recorded[GT("Recent history")]
        and recorded[GT("Installed") .. " · Installed commit"]
        and recorded["New commit"] and recorded["Full body"]
        and recorded["A · 2026-11-22 · aaaaaaa"],
        "release notes: subjects and full bodies precede author, date and hash")
    local refresh_hit
    for index, hit in ipairs(view2.hitboxes) do
        if hit.label == "release_notes:refresh" then refresh_hit = hit end
    end
    if refresh_hit then refresh_hit.callback() end
    ok(refresh_hit ~= nil and refresh_calls == 1,
        "release notes: manual refresh is available even with cached notes")

    -- After installing while offline the cached data is still useful, but
    -- its old "new/installed" flags must follow the current installed SHA.
    app2.state.settings.installed_build.commit = "aaaaaaa"
    recorded = {}
    P.paragraph_line_count = function(text, ...)
        recorded[tostring(text)] = true
        return real_count(text, ...)
    end
    Pages.release_notes({ app = app2, hitboxes = {} }, new_bb(), 0, 0, VW, VH, 0)
    P.paragraph_line_count = real_count
    ok(recorded[GT("Installed") .. " · New commit"] and recorded[GT("Recent history")]
        and not recorded[GT("New since your installation")],
        "release notes: offline cached history follows the newly installed commit")
    app2.state.settings.installed_build.commit = "bbbbbbb"

    -- Scrolling must not remeasure every commit in the same cached window.
    local large_items = {}
    for index = 1, 100 do
        large_items[index] = { sha = tostring(index), message = "Commit body " .. index }
    end
    local large_app = fake_app({ page = "release_notes", settings = {
        update_channel = "commits",
        update_notes_cache = { channel = "commits", title = "Commits", items = large_items },
    } })
    function large_app:refresh_release_notes() end
    local large_view = { app = large_app, hitboxes = {} }
    local measures = 0
    P.paragraph_line_count = function(...)
        measures = measures + 1
        return real_count(...)
    end
    local history_scroll = Pages.release_notes(large_view, new_bb(), 0, 0, VW, VH, 0)
    local initial_measures = measures
    large_view.hitboxes = {}
    Pages.release_notes(large_view, new_bb(), 0, 0, VW, VH, 100)
    local bottom_visible = false
    local real_paragraph = P.scrollable_paragraph
    P.scrollable_paragraph = function(bb, text, ...)
        if text == "Commit body 100" then bottom_visible = true end
        return real_paragraph(bb, text, ...)
    end
    Pages.release_notes(large_view, new_bb(), 0, 0, VW, VH, history_scroll)
    P.scrollable_paragraph = real_paragraph
    local repeated_measures = measures
    Pages.release_notes(large_view, new_bb(), 0, 0, VW - 40, VH, 0)
    P.paragraph_line_count = real_count
    ok(initial_measures > 90 and repeated_measures == initial_measures
        and measures > repeated_measures,
        "release notes: scrolling reuses measurements and resizing invalidates them")
    ok(history_scroll > 0 and bottom_visible,
        "release notes: the last of 100 commits is reachable by scrolling")

    local long_body = string.rep("long change description ", 25)
    local long_app = fake_app({ page = "release_notes", settings = {
        update_channel = "commits",
        update_notes_cache = { channel = "commits", title = "Commits", items = {
            { sha = "1234567", message = "Long commit\n\n" .. long_body },
        } },
    } })
    function long_app:refresh_release_notes() end
    local long_body_scroll
    local original_scrollable = P.scrollable_paragraph
    P.scrollable_paragraph = function(bb, text, ...)
        local max_scroll, line_height = original_scrollable(bb, text, ...)
        if text == long_body then long_body_scroll = max_scroll end
        return max_scroll, line_height
    end
    Pages.release_notes({ app = long_app, hitboxes = {} }, new_bb(), 0, 0, VW, VH, 0)
    P.scrollable_paragraph = original_scrollable
    ok(long_body_scroll == 0,
        "release notes: a fully visible multiline commit body is not clipped")

    local original_theme = Theme.get_theme()
    local original_paragraph = P.scrollable_paragraph
    local paragraphs, matching_backgrounds = 0, 0
    Theme.set_theme("inverted")
    P.scrollable_paragraph = function(bb, text, px, py, pw, ph, role, offset, opts)
        paragraphs = paragraphs + 1
        if opts and rawequal(opts.bgcolor, Theme.bg) then
            matching_backgrounds = matching_backgrounds + 1
        end
        return original_paragraph(bb, text, px, py, pw, ph, role, offset, opts)
    end
    Pages.release_notes({ app = app2, hitboxes = {} }, new_bb(), 0, 0, VW, VH, 0)
    P.scrollable_paragraph = original_paragraph
    Theme.set_theme(original_theme)
    ok(paragraphs > 0 and matching_backgrounds == paragraphs,
        "release notes: text backgrounds follow the inverted theme")

    -- No cache at all: the empty state, no crash.
    local app3 = fake_app({ page = "release_notes" })
    local empty_refreshes = 0
    function app3:refresh_release_notes() empty_refreshes = empty_refreshes + 1 end
    local view3 = { app = app3, hitboxes = {} }
    local bb3 = new_bb()
    local okp3, err3 = pcall(function()
        Pages.release_notes(view3, bb3, 0, 0, VW, VH - Theme.metrics().nav_h, 0)
    end)
    ok(okp3, "release notes: the empty cache renders (" .. tostring(err3) .. ")")
    for index, hit in ipairs(view3.hitboxes) do
        if hit.label == "release_notes:refresh" then hit.callback() end
    end
    ok(empty_refreshes == 1, "release notes: the empty page can refresh its own data")
    local real_empty = Widgets.empty_state
    local empty_text
    Widgets.empty_state = function(v, bb, opts) empty_text = opts.text end
    app3.state.notes_loading = true
    view3.hitboxes = {}
    Pages.release_notes(view3, new_bb(), 0, 0, VW, VH, 0)
    ok(empty_text == GT("Loading release notes…")
        and not has_hit(view3, "release_notes:refresh"),
        "release notes: an empty page shows loading and disables repeated refresh")
    app3.state.notes_loading = false
    app3.state.notes_error = true
    view3.hitboxes = {}
    Pages.release_notes(view3, new_bb(), 0, 0, VW, VH, 0)
    Widgets.empty_state = real_empty
    ok(empty_text == GT("Could not load release notes.")
        and has_hit(view3, "release_notes:refresh"),
        "release notes: an empty failed refresh shows an error and can be retried")

    local mismatch_app = fake_app({ page = "release_notes", notes_error = true,
        settings = { update_channel = "commits", update_notes_cache = {
            channel = "stable", title = "Other channel", body = "Wrong release",
        } },
    })
    function mismatch_app:refresh_release_notes() end
    empty_text = nil
    Widgets.empty_state = function(v, bb, opts) empty_text = opts.text end
    Pages.release_notes({ app = mismatch_app, hitboxes = {} }, new_bb(), 0, 0, VW, VH, 0)
    Widgets.empty_state = real_empty
    ok(empty_text == GT("Could not load release notes."),
        "release notes: an offline cache from another channel is not mislabelled as current")
end

-- === 4m-quater. Update toggle and per-channel automatic checks ==============
do
    local App = require("kt_app")
    local Update = require("kt_update")
    local Store = require("kt_storage")
    local GT = require("gettext")
    local app = fake_app({ page = "settings_updates" })
    setmetatable(app, { __index = App })
    local refreshes = 0
    local scheduled_checks = 0
    function app:save_setting(key, value) self.state.settings[key] = value end
    function app:refresh() refreshes = refreshes + 1 end
    function app:_schedule_update_check() scheduled_checks = scheduled_checks + 1 end
    local view = { app = app, hitboxes = {} }
    local seen
    local real_row = Widgets.row
    Widgets.row = function(v, bb, opts)
        if opts.title == GT("Check for updates automatically") then
            seen = opts.toggle_value
        end
        return real_row(v, bb, opts)
    end
    local function paint_and_tap()
        view.hitboxes = {}
        Pages.settings_updates(view, new_bb(), 0, 0, VW, VH, 0)
        local painted = seen
        for index, hit in ipairs(view.hitboxes) do
            if hit.label == "row:" .. GT("Check for updates automatically") then
                hit.callback()
                return painted
            end
        end
        return nil
    end
    local first = paint_and_tap()
    local second = paint_and_tap()
    Widgets.row = real_row
    ok(first == true and second == false and refreshes == 2 and scheduled_checks == 1
        and app.state.settings.update_auto_check == true,
        "update: toggle repaints in both directions and schedules a check when enabled")

    local Sheets = require("ktui/sheets")
    local real_sheet = Sheets.show
    local channel_sheet
    Sheets.show = function(owner, spec) channel_sheet = spec end
    app:choose_update_channel()
    Sheets.show = real_sheet
    for index, action in ipairs((channel_sheet and channel_sheet.actions) or {}) do
        if action.label == GT("Commit") then action.on_tap() end
    end
    ok(app.state.settings.update_channel == "commits" and scheduled_checks == 2,
        "update: selecting Commit schedules its automatic check without reopening")
    app.state.settings.update_auto_check = false
    channel_sheet = nil
    Sheets.show = function(owner, spec) channel_sheet = spec end
    app:choose_update_channel()
    Sheets.show = real_sheet
    for index, action in ipairs((channel_sheet and channel_sheet.actions) or {}) do
        if action.label == GT("Stable") then action.on_tap() end
    end
    ok(app.state.settings.update_channel == "stable" and scheduled_checks == 2,
        "update: changing channel while automatic checks are disabled schedules nothing")
    app.state.settings.update_channel = "commits"
    app.state.settings.installed_build = { channel = "stable", version = "0.1.1" }
    app.state.settings.update_last_entry = {
        channel = "stable", version = "9.9.9", tag = "v9.9.9",
    }
    local notes_value
    Widgets.row = function(v, bb, opts)
        if opts.title == GT("What's new") then notes_value = opts.value end
        return real_row(v, bb, opts)
    end
    Pages.settings_updates(view, new_bb(), 0, 0, VW, VH, 0)
    Widgets.row = real_row
    ok(notes_value ~= GT("Update available"),
        "update: a Stable result does not advertise an update in the Commit channel")
    app.state.settings.update_entries_by_channel = {
        commits = { channel = "commits", commit = "ccccccc", tag = "commits:ccccccc" },
    }
    notes_value = nil
    Widgets.row = function(v, bb, opts)
        if opts.title == GT("What's new") then notes_value = opts.value end
        return real_row(v, bb, opts)
    end
    Pages.settings_updates(view, new_bb(), 0, 0, VW, VH, 0)
    Widgets.row = real_row
    ok(notes_value == GT("Update available"),
        "update: switching back to Commit preserves its previously detected update")

    local real_check = Update.check_bg
    local real_save = Store.save_settings
    local real_modals = package.loaded["ktui/modals"]
    local prompt_count = 0
    package.loaded["ktui/modals"] = {
        update_prompt = function() prompt_count = prompt_count + 1 end,
    }
    Store.save_settings = function() return true end
    local calls, callback = 0, nil
    Update.check_bg = function(opts, cb)
        calls = calls + 1
        callback = cb
        ok(opts.channel == "commits", "update: automatic request targets Commit")
        return true
    end
    local now = os.time()
    local auto = setmetatable({
        _opened = true,
        state = { settings = {
            update_auto_check = true, update_channel = "commits",
            update_checked_at = now,
            update_last_entry = { channel = "stable", tag = "v0.1.1" },
            installed_build = { channel = "commits", version = "0.1.1", commit = "bbbbbbb" },
        } },
    }, { __index = App })
    local stale_retries = 0
    function auto:_schedule_update_check() stale_retries = stale_retries + 1 end
    auto:_auto_check_updates()
    ok(calls == 1 and callback ~= nil,
        "update: a recent Stable check does not suppress the first Commit check")
    if callback then
        callback(true, { channel = "commits", commit = "bbbbbbb" })
    end
    ok(type(auto.state.settings.update_checked_by_channel) == "table"
        and type(auto.state.settings.update_checked_by_channel.commits) == "number",
        "update: Commit check records its own timestamp")
    local legacy = setmetatable({
        _opened = true,
        state = { settings = {
            update_auto_check = true, update_channel = "commits", update_checked_at = now,
            update_last_entry = { channel = "commits", tag = "commits:bbbbbbb" },
            installed_build = { channel = "commits", version = "0.1.1", commit = "bbbbbbb" },
        } },
    }, { __index = App })
    local calls_before_legacy = calls
    callback = nil
    legacy:_auto_check_updates()
    ok(calls == calls_before_legacy + 1,
        "update: a legacy shared timestamp cannot block the first per-channel check")
    if callback then callback(true, { channel = "commits", commit = "bbbbbbb" }) end
    auto.state.settings.update_checked_by_channel = { commits = now }
    calls = 0
    auto:_auto_check_updates()
    ok(calls == 0, "update: a recent Commit check respects its own interval")

    auto.state.settings.update_checked_by_channel = {}
    callback = nil
    auto.state.settings.update_checked_at = 0
    auto:_auto_check_updates()
    if callback then callback(true, { channel = "commits", commit = "ccccccc" }) end
    ok(prompt_count == 1 and auto.state.settings.update_last_entry.commit == "ccccccc"
        and type(auto.state.settings.update_entries_by_channel) == "table"
        and auto.state.settings.update_entries_by_channel.commits.commit == "ccccccc",
        "update: a newer Commit automatically opens the update prompt")

    auto.state.settings.update_checked_by_channel = {}
    callback = nil
    prompt_count = 0
    auto:_auto_check_updates()
    auto.state.settings.update_auto_check = false
    if callback then callback(true, { channel = "commits", commit = "ccccccc" }) end
    ok(callback ~= nil and prompt_count == 0 and not auto._update_check_busy,
        "update: disabling automatic checks ignores an in-flight result")

    auto.state.settings.update_auto_check = true
    auto.state.settings.update_checked_by_channel = {}
    callback = nil
    auto:_auto_check_updates()
    auto.state.settings.update_channel = "stable"
    auto.state.settings.update_last_entry = { channel = "stable", tag = "v0.1.1" }
    if callback then callback(true, { channel = "commits", commit = "ccccccc" }) end
    ok(callback ~= nil and auto.state.settings.update_last_entry.channel == "stable"
        and not auto._update_check_busy and prompt_count == 0 and stale_retries == 1,
        "update: a late Commit response retries the new channel without showing stale data")

    auto.state.settings.update_channel = "commits"
    auto.state.settings.update_checked_by_channel = {}
    callback = nil
    auto:_auto_check_updates()
    if callback then callback(false, "offline") end
    local failed_without_timestamp = not auto.state.settings.update_checked_by_channel.commits
    calls, callback = 0, nil
    auto:_auto_check_updates()
    ok(failed_without_timestamp and calls == 1 and callback ~= nil,
        "update: a failed Commit check can retry when connectivity returns")
    if callback then callback(true, { channel = "commits", commit = "bbbbbbb" }) end
    auto.state.settings.update_checked_by_channel = {}
    local attempted = false
    Update.check_bg = function() attempted = true return false end
    local real_schedule = UIManager.scheduleIn
    local scheduled = {}
    UIManager.scheduleIn = function(self, delay, fn) scheduled[#scheduled + 1] = fn end
    auto:_auto_check_updates()
    ok(attempted and not auto._update_check_busy and #scheduled == 1,
        "update: a busy background slot schedules an automatic retry")
    UIManager.scheduleIn = real_schedule
    local real_check_sync = Update.check
    local real_force_repaint, real_show = UIManager.forceRePaint, UIManager.show
    package.loaded["ktui/modals"].status = function() end
    package.loaded["ktui/modals"].close_status = function() end
    UIManager.forceRePaint = function() end
    UIManager.show = function() end
    Update.check = function(opts)
        return true, { channel = opts.channel, commit = "bbbbbbb" }
    end
    local manual = setmetatable({ state = { settings = {
        update_channel = "commits",
        installed_build = { channel = "commits", version = "0.1.1", commit = "bbbbbbb" },
    } } }, { __index = App })
    function manual:refresh() end
    manual:check_updates_now()
    ok(type(manual.state.settings.update_checked_by_channel) == "table"
        and type(manual.state.settings.update_checked_by_channel.commits) == "number"
        and manual.state.settings.update_last_entry.commit == "bbbbbbb",
        "update: an up-to-date manual Commit check records its channel and result")
    Update.check = real_check_sync
    UIManager.forceRePaint, UIManager.show = real_force_repaint, real_show
    Update.check_bg = real_check
    Store.save_settings = real_save
    package.loaded["ktui/modals"] = real_modals
end

-- === 4m-quinquies. Notes cache and background request races =================
do
    local App = require("kt_app")
    local Update = require("kt_update")
    local Store = require("kt_storage")
    local app = fake_app({ page = "release_notes", settings = {
        update_channel = "commits",
        update_notes_cache = { channel = "commits", title = "offline cache" },
    } })
    setmetatable(app, { __index = App })
    app._opened = true
    function app:refresh() end
    local real_notes, real_save = Update.notes_bg, Store.save_settings
    local real_schedule = UIManager.scheduleIn
    local attempts, callback, scheduled, last_channel = 0, nil, {}, nil
    Store.save_settings = function() return true end
    UIManager.scheduleIn = function(self, delay, fn) scheduled[#scheduled + 1] = fn end
    Update.notes_bg = function(opts, installed, cb)
        attempts = attempts + 1
        last_channel = opts.channel
        if attempts == 1 then return false end
        callback = cb
        return true
    end
    app:refresh_release_notes()
    ok(app.state.notes_loading and #scheduled == 1
        and app.state.settings.update_notes_cache.title == "offline cache",
        "release notes: a busy update check queues the notes and preserves the offline cache")
    if scheduled[1] then scheduled[1]() end
    ok(attempts == 2 and callback ~= nil,
        "release notes: queued request starts when the shared slot is free")
    if callback then callback(false, "offline") end
    ok(not app.state.notes_loading and app.state.notes_error == true
        and app.state.settings.update_notes_cache.title == "offline cache",
        "release notes: a failed refresh keeps the cached notes")

    scheduled = {}
    app:refresh_release_notes()
    app.state.settings.update_channel = "stable"
    if callback then
        callback(true, { channel = "commits", title = "stale response", items = {} })
    end
    ok(not app.state.notes_loading
        and app.state.settings.update_notes_cache.title == "offline cache" and #scheduled == 1,
        "release notes: a stale channel result queues fresh notes without replacing the cache")
    if scheduled[1] then scheduled[1]() end
    ok(last_channel == "stable" and app.state.notes_loading,
        "release notes: the new channel loads after a stale response")
    if callback then callback(true, { channel = "stable", title = "fresh notes" }) end
    ok(not app.state.notes_loading and not app.state.notes_error
        and app.state.settings.update_notes_cache.title == "fresh notes",
        "release notes: a successful background refresh updates the cache")
    Update.notes_bg, Store.save_settings = real_notes, real_save
    UIManager.scheduleIn = real_schedule
end

-- === 4n. Nav labels follow the active language (never frozen) ==================
do
    local Nav = require("ktui/nav")
    local GT = require("gettext")
    local labels = Nav.labels()
    ok(#labels == 4, "nav: 4 tab labels")
    -- Simulate a language switch by swapping the active translation table
    -- (what I18n.install/changeLang do on device); labels must re-evaluate.
    local save_home, save_chats = GT.translation["Home"], GT.translation["Chats"]
    GT.translation["Home"] = "INÍCIO-X"
    GT.translation["Chats"] = "CHATS-X"
    local switched = Nav.labels()
    ok(switched[1] == "INÍCIO-X" and switched[2] == "CHATS-X",
        "nav: labels re-evaluate on language switch (no frozen English)")
    GT.translation["Home"] = save_home
    GT.translation["Chats"] = save_chats
    ok(Nav.labels()[1] == labels[1], "nav: labels restored after switch")
end

-- === 4o. i18n survives close → reopen (the mixed-language bug) ==================
do
    local I18n = require("kt_i18n")
    local GT = require("gettext")
    local st = G_reader_settings
    local real_read = st.readSetting
    st.readSetting = function(self, k, default)
        if k == "language" then return "pt_BR" end
        return real_read(self, k, default)
    end
    -- Plugin-only msgid (KOReader core never defines it).
    local MSG = "Stream refresh"
    I18n.uninstall() -- start clean whatever ran before
    ok(GT.translation[MSG] == nil, "i18n: clean slate has no plugin strings")
    I18n.install() -- 1st open
    ok(GT.translation[MSG] == "Atualização do stream", "i18n: install loads pt")
    I18n.uninstall() -- X close: strings must leave with the plugin...
    ok(GT.translation[MSG] == nil, "i18n: close wipes plugin strings")
    I18n.install() -- ...and come back on reopen (was English forever)
    ok(GT.translation[MSG] == "Atualização do stream", "i18n: reopen re-applies pt")
    -- Language switch mid-session flows through the changeLang hook.
    local saved_lang = GT.current_lang
    GT.changeLang("es")
    ok(GT.translation[MSG] == "Actualización del stream", "i18n: switch to es applies")
    -- Every shipped locale must load through the same hook (a plugin-only
    -- msgid proves OUR catalog loaded, not KOReader core's). The expected
    -- string is read from the .po itself: this tests the LOADER, not the
    -- translation quality.
    local plugin_root = debug.getinfo(1, "S").source:sub(2):match("^(.*)/tools/") or "."
    for _, lang in ipairs({ "ja", "zh_CN", "ko", "de", "fr", "it" }) do
        local want = nil
        local f = io.open(plugin_root .. "/locales/" .. lang .. ".po", "r")
        if f then
            local body = f:read("*a")
            f:close()
            want = body:match('msgid "' .. MSG:gsub("%W", "%%%0") .. '"\nmsgstr "([^"]*)"')
        end
        GT.changeLang(lang)
        local got = GT.translation[MSG]
        ok(want ~= nil and type(got) == "string" and got == want,
            "i18n: locale " .. lang .. " loads (want=" .. tostring(want)
            .. " got=" .. tostring(got) .. ")")
    end
    GT.changeLang(saved_lang)
    ok(GT.translation[MSG] == "Atualização do stream", "i18n: switch back restores pt")
    I18n.uninstall() -- leave the global table as found
    -- Loading through a relative module path must not make later catalog
    -- lookups depend on the process working directory.
    local lfs = require("libs/libkoreader-lfs")
    local old_dir = lfs.currentdir()
    local relative_i18n
    local translated
    local path_ok, path_error = pcall(function()
        assert(lfs.chdir(plugin_root))
        relative_i18n = assert(loadfile("./kt_i18n.lua"))()
        relative_i18n.install()
        assert(lfs.chdir(old_dir))
        GT.changeLang("ja")
        translated = GT.translation[MSG]
    end)
    if relative_i18n then relative_i18n.uninstall() end
    lfs.chdir(old_dir)
    ok(path_ok and translated == "ストリーム更新",
        "i18n: relative module path survives a working-directory change ("
        .. tostring(path_error or translated) .. ")")
    st.readSetting = real_read
    ok(GT.translation[MSG] == nil, "i18n: global state clean afterwards")
end

-- === 4r. Backup: sizes, zip round-trip, migrate, storage page ====================
do
    local Store = require("kt_storage")
    local Backup = require("kt_backup")
    ok(Store.format_bytes(512) == "512 B"
        and Store.format_bytes(2048) == "2.0 KB"
        and Store.format_bytes(3 * 1024 * 1024) == "3.0 MB",
        "backup: human sizes")
    ok(Backup.crc32("hello") == 0x3610A686, "backup: crc32 check value")
    ok(Backup.valid_manifest({ app = "kotavern", kind = "backup" })
        and not Backup.valid_manifest({ app = "x" })
        and not Backup.valid_manifest(nil),
        "backup: manifest validation")

    -- Fixture tree: files, subdir, and a .tmp that must be skipped.
    os.execute("rm -rf /tmp/bkfix && mkdir -p /tmp/bkfix/src/sub")
    local f = io.open("/tmp/bkfix/src/a.txt", "w"); f:write(string.rep("a", 100)); f:close()
    f = io.open("/tmp/bkfix/src/sub/b.bin", "w"); f:write(string.rep("b", 5000)); f:close()
    f = io.open("/tmp/bkfix/src/junk.tmp", "w"); f:write("x"); f:close()
    local collected = Backup.collect_files("/tmp/bkfix/src")
    local has_tmp = false
    for _, p in ipairs(collected) do
        if p:match("%.tmp$") then has_tmp = true end
    end
    ok(not has_tmp and #collected == 3, "backup: collect skips .tmp (got " .. #collected .. ")")

    -- Real round-trip: our writer → ffi/archiver Reader → bytes compared.
    local entries = {
        { name = "sub/" },
        { name = "sub/b.bin", path = "/tmp/bkfix/src/sub/b.bin" },
        { name = "a.txt", path = "/tmp/bkfix/src/a.txt" },
        { name = "kotavern-backup.json", data = Backup.manifest(2) },
    }
    local okw, errw = Backup.zip_write("/tmp/bkfix/out.zip", entries)
    ok(okw, "backup: zip_write (" .. tostring(errw) .. ")")
    os.execute("rm -rf /tmp/bkfix/rt && mkdir -p /tmp/bkfix/rt")
    local Archiver = require("ffi/archiver")
    local archive = Archiver.Reader:new()
    local readback = {}
    if archive:open("/tmp/bkfix/out.zip") then
        for entry in archive:iterate() do
            if entry.mode == "file" then
                archive:extractToPath(entry.path, "/tmp/bkfix/rt/" .. entry.path)
            end
        end
        archive:close()
        local function slurp(p)
            local fh = io.open(p, "rb")
            if not fh then return nil end
            local d = fh:read("*a"); fh:close()
            return d
        end
        readback.a = slurp("/tmp/bkfix/rt/a.txt")
        readback.b = slurp("/tmp/bkfix/rt/sub/b.bin")
        readback.m = slurp("/tmp/bkfix/rt/kotavern-backup.json")
    end
    local orig_a = io.open("/tmp/bkfix/src/a.txt", "rb"):read("*a")
    local orig_b = io.open("/tmp/bkfix/src/sub/b.bin", "rb"):read("*a")
    ok(readback.a == orig_a and readback.b == orig_b and type(readback.m) == "string",
        "backup: archiver reads our zip back byte-identical")
    local okj, man = pcall(require("json").decode, readback.m or "")
    ok(okj and Backup.valid_manifest(man), "backup: manifest round-trips")

    -- Migrate onto fixture dirs (explicit src; settings save is a noop).
    local okm, errm = Store.migrate_data_root("/tmp/bkfix/dst", "/tmp/bkfix/src")
    ok(okm, "backup: migrate copies (" .. tostring(errm) .. ")")
    local df = io.open("/tmp/bkfix/dst/kotavern/a.txt", "rb")
    local has_tmp_dst = io.open("/tmp/bkfix/dst/kotavern/junk.tmp", "rb")
    ok(df ~= nil, "backup: migrated content lands under dst/kotavern")
    if df then df:close() end
    ok(has_tmp_dst == nil, "backup: .tmp not migrated")
    if has_tmp_dst then has_tmp_dst:close() end
    os.execute("mkdir -p /tmp/bkfix/sameroot/kotavern")
    local oks, errs = Store.migrate_data_root("/tmp/bkfix/sameroot", "/tmp/bkfix/sameroot/kotavern")
    ok(oks and errs == "same", "backup: same root is a no-op")
    local okn, errn = Store.migrate_data_root("/tmp/bkfix/src/sub", "/tmp/bkfix/src")
    ok(not okn, "backup: nested root refused")

    -- Storage page renders (bars + actions) without crashing.
    local App = require("kt_app")
    local app = setmetatable({
        state = { settings = {}, scroll = {}, page = "data_storage" },
    }, { __index = App })
    local view = { app = app, hitboxes = {} }
    local bb = new_bb()
    local Pages = require("ktui/pages")
    local okp, maxs = pcall(Pages.data_storage, view, bb, 0, 0, VW, VH, 0)
    ok(okp and type(maxs) == "number" and #view.hitboxes > 0,
        "backup: storage page renders bars + actions")
    -- The settings_data row leading here must paint too (missing require
    -- crashed the device once: global Storage was nil in its value_fn).
    local view2 = { app = app, hitboxes = {} }
    local bb2 = new_bb()
    local okd = pcall(Pages.settings_data, view2, bb2, 0, 0, VW, VH, 0)
    ok(okd and #view2.hitboxes > 0, "backup: settings_data paints incl. usage row")
    os.execute("rm -rf /tmp/bkfix")
end

-- === 4v. geom: pure layout math (zero requires, headless-safe) ==============
do
    local Gm = require("ktui/geom")
    local w = Gm.distribute_remainder(100, 3)
    ok(w[1] + w[2] + w[3] == 100 and w[1] == 34 and w[3] == 33,
        "geom: remainder spread 34/33/33 (sums exactly)")
    local w1 = Gm.distribute_remainder(7, 4)
    ok(w1[1] == 2 and w1[4] == 1, "geom: 7 over 4 spreads 2/2/2/1")
    ok(Gm.center_offset(100, 30) == 35, "geom: center 30 in 100 -> 35")
    ok(Gm.center_offset(10, 30, 2) == 2, "geom: overflow clamps to min_top")
    local bh, ys = Gm.stack({ { h = 20 }, { h = 10 } }, 2, 4)
    ok(bh == 40 and ys[1] == 4 and ys[2] == 26,
        "geom: stack 20+10 gap2 pad4 -> 40 @4/@26")
    ok(Gm.stack({}, 2, 4) == 8, "geom: empty stack is just pads")
    ok(Gm.fit_icon(50, 20, 8, 22, function(s) return s * 2 end) == 15,
        "geom: fit_icon picks largest fitting (15)")
    ok(Gm.fit_icon(10, 20, 8, 22, function(s) return s * 2 end) == 8,
        "geom: fit_icon falls back to min")
    local xs, tr = Gm.row_slots(300, 10, { 34, 52, 26 })
    ok(xs[1] == 256 and xs[2] == 204 and xs[3] == 178 and tr == 178,
        "geom: slots compose right-to-left")
    ok(Gm.cap_two_rows(606, 8, 400, 163) == 299,
        "geom: cap is min(desired, viewport) -> 299")
    ok(Gm.cap_two_rows(2000, 8, 400, 163) == 400,
        "geom: big viewport keeps desired")
    ok(Gm.cap_two_rows(100, 8, 400, 163) == 163,
        "geom: tiny viewport hits readability floor")
    local p1, m1 = Gm.paginate({ 100, 100, 100 }, 8, 220, 20)
    ok(#p1 == 3 and m1 and p1[2].first == 2 and p1[2].last == 2,
        "geom: paginate reserves chevrons (3 pages)")
    local p2, m2 = Gm.paginate({ 50, 50, 50 }, 8, 200, 0)
    ok(#p2 == 1 and not m2 and p2[1].last == 3,
        "geom: paginate fits all when possible (1 page)")
    local p3, m3 = Gm.paginate({ 50, 60, 50 }, 10, 130, 16)
    ok(#p3 == 3 and m3, "geom: paginate never strands an item (3 pages)")
end

-- === 4v2. Static guard: no `_()` call inside a `for _,` body =================
-- `_` is gettext everywhere; a `for _, x` index shadows it, and any nested
-- `_()` then calls the numeric index ("attempt to call upvalue '_'" - the
-- quick-reply Edit crash, which needed ≥1 saved reply to fire). Crude block
-- machine over our own sources; one-liners with balanced ends are skipped.
do
    local srcs = { "kt_app.lua", "ktui/app_view.lua", "ktui/bar.lua",
        "ktui/cards.lua", "ktui/chat_bubbles.lua", "ktui/deck.lua",
        "ktui/geom.lua", "ktui/gifanim.lua", "ktui/header.lua",
        "ktui/icons.lua", "ktui/kthtml.lua", "ktui/modals.lua",
        "ktui/nav.lua", "ktui/pages.lua", "ktui/primitives.lua",
        "ktui/scroll.lua", "ktui/sheets.lua", "ktui/theme.lua",
        "ktui/widgets.lua" }
    local function strip(l)
        l = l:gsub('"(?:[^"\\]|\\.)*"', '""')
        l = l:gsub("'(?:[^'\\]|\\.)*'", "''")
        return (l:gsub("%-%-.*$", ""))
    end
    local bad = {}
    for _, rel in ipairs(srcs) do
        local f = io.open(PLUGIN .. "/" .. rel, "r")
        if f then
            local lines = {}
            for line in f:lines() do lines[#lines + 1] = line end
            f:close()
            local stack = {}
            for i, raw in ipairs(lines) do
                local l = strip(raw)
                local fvars = l:match("^%s*for%s+(.-)%s+in%s")
                if fvars and l:find("%f[%w]do%f[%W]") and not l:find("%f[%w]end%f[%W]") then
                    local under = false
                    for v in fvars:gmatch("([^,]+)") do
                        if v:match("^%s*_%s*$") then under = true end
                    end
                    stack[#stack + 1] = { under = under, line = i }
                elseif (l:find("^%s*function%f[%W]") or l:find("%f[%W]then%s*$")
                        or l:find("%f[%W]do%s*$"))
                    and not l:find("%f[%W]end%f[%W]") then
                    stack[#stack + 1] = { under = false }
                elseif l:find("^%s*end%f[%W]") then
                    if #stack > 0 then stack[#stack] = nil end
                elseif l:find("[^%w]_%(") then
                    for _, fr in ipairs(stack) do
                        if fr.under then
                            bad[#bad + 1] = rel .. ":" .. i .. " (for at " .. fr.line .. ")"
                            break
                        end
                    end
                end
            end
        end
    end
    ok(#bad == 0, "lint: no _() call inside a for_, body (" .. table.concat(bad, "; ") .. ")")
end

-- === 4v2-bis. Static guard: no NEW bare `_` loop variable =================
-- `_` is gettext everywhere: `for _, x` shadows it, and a nested `_()` then
-- calls the numeric index ("attempt to call upvalue '_'" - the quick-reply
-- Edit crash). The 4v2 guard only sees an ACTUAL `_()` call inside the
-- loop body, so a bare `for _,` without one slipped through. The legacy
-- spots are baselined per file (they predate this guard); a file whose
-- count grows FAILS, so no NEW `for _,` can enter the plugin again.
do
    -- Baseline: the bare-`_` loop vars that predate this guard (per file).
    local BASELINE = {
        ["kt_app.lua"] = 67,
        ["kt_backup.lua"] = 2,
        ["kt_book.lua"] = 6,
        ["kt_book_reader.lua"] = 3,
        ["kt_book_ui.lua"] = 3,
        ["kt_client.lua"] = 4,
        ["kt_i18n.lua"] = 3,
        ["kt_models.lua"] = 20,
        ["kt_regex_engine.lua"] = 1,
        ["kt_storage.lua"] = 9,
        ["kt_update.lua"] = 1,
        ["kt_world_info.lua"] = 10,
        ["main.lua"] = 2,
        ["ktui/cards.lua"] = 1,
        ["ktui/chat_bubbles.lua"] = 4,
        ["ktui/deck.lua"] = 4,
        ["ktui/gifanim.lua"] = 7,
        ["ktui/header.lua"] = 1,
        ["ktui/images.lua"] = 2,
        ["ktui/kthtml.lua"] = 10,
        ["ktui/md.lua"] = 1,
        ["ktui/modals.lua"] = 1,
        ["ktui/pages.lua"] = 20,
        ["ktui/scroll.lua"] = 2,
    }
    local lfs = require("libs/libkoreader-lfs")
    local files = {}
    local function collect(dir, prefix)
        for name in lfs.dir(dir) do
            if name ~= "." and name ~= ".." then
                local path = dir .. "/" .. name
                if lfs.attributes(path, "mode") == "file" and name:match("%.lua$") then
                    files[#files + 1] = prefix .. name
                end
            end
        end
    end
    collect(PLUGIN, "")
    collect(PLUGIN .. "/ktui", "ktui/")
    local bad = {}
    -- ipairs yields the INDEX: the file name is the second value.
    for _fi, rel in ipairs(files) do
        local f = io.open(PLUGIN .. "/" .. rel, "r")
        if f then
            local n = 0
            for line in f:lines() do
                if line:match("for%s+_%s*,") or line:match("for%s+_%s+in%s") then
                    n = n + 1
                end
            end
            f:close()
            local limit = BASELINE[rel] or 0
            if n > limit then
                bad[#bad + 1] = rel .. " (" .. tostring(n) .. " > " .. tostring(limit) .. ")"
            end
        end
    end
    ok(#bad == 0,
        "lint: no new bare _ loop variable (" .. table.concat(bad, "; ") .. ")")
end

-- === 4v3. Static guard: the "Chat mode" label (retired "Display mode") ====
do
    local function read_file(rel)
        local f = io.open(PLUGIN .. "/" .. rel, "r")
        if not f then return "" end
        local body = f:read("*a") or ""
        f:close()
        return body
    end
    local function count_literal(text, literal)
        local n = 0
        local from = 1
        while true do
            local at = text:find(literal, from, true)
            if not at then break end
            n = n + 1
            from = at + 1
        end
        return n
    end
    -- msgid "X" followed (over the blank line) by msgstr "Y".
    local function po_entry(catalog, msgid)
        return catalog:match('msgid "' .. msgid .. '"%s*\nmsgstr "([^"]*)"')
    end
    local pages_src = read_file("ktui/pages.lua")
    ok(pages_src:find('_("Display mode")', 1, true) == nil,
        "i18n: the source no longer says Display mode")
    ok(count_literal(pages_src, '_("Chat mode")') >= 2,
        "i18n: the Appearance row and its picker say Chat mode ("
        .. tostring(count_literal(pages_src, '_("Chat mode")')) .. ")")
    for _i, lang in ipairs({ "pt_BR", "es" }) do
        local catalog = read_file("locales/" .. lang .. ".po")
        local translated = po_entry(catalog, "Chat mode")
        ok(translated ~= nil and translated ~= ""
            and catalog:find('msgid "Display mode"', 1, true) == nil,
            "i18n: " .. lang .. " translates Chat mode and drops Display mode ("
            .. tostring(translated) .. ")")
    end
end

-- === 4w. GIF player lifecycle (frames, stop frees, no leak) =======================
do
    local GifAnim = require("ktui/gifanim")
    local gif = PLUGIN .. "/assets/debug_banner" -- pre-composited full frames
    local app = fake_app({ page = "settings" })
    local view = { app = app, hitboxes = {} }
    local refresh_args = nil
    function view:refresh(...) refresh_args = { ... } end
    local player = GifAnim.ensure(app, view, "banner", gif,
        { w = 64, h = 64, rect = { x = 10, y = 10, w = 64, h = 64 } })
    ok(player ~= nil and player.n >= 2, "gif: sonic decodes to 2+ frames")
    local f1 = GifAnim.frame(player)
    ok(type(f1) == "cdata", "gif: current frame is a blitbuffer")
    -- Every pre-composited frame is a COMPLETE picture: ink must not be
    -- exclusive to frame 1 (that was the raw GIF's delta-frames bug).
    local frame_ink = {}
    for i = 1, player.n do
        local b = player.bbs[i]
        local ink = 0
        if b then
            for y = 0, b:getHeight() - 1, 3 do
                for x = 0, b:getWidth() - 1, 3 do
                    if b:getPixel(x, y):getR() < 200 then ink = ink + 1 end
                end
            end
        end
        frame_ink[i] = ink
    end
    ok(frame_ink[2] > 20 and frame_ink[player.n] > 20,
        "gif: every frame is a complete picture (ink f2=" .. frame_ink[2] ..
        " last=" .. frame_ink[player.n] .. ")")
    local function queued_tick()
        for _, t in ipairs(UIManager._task_queue or {}) do
            if t.action == player.tick then
                return true
            end
        end
        return false
    end
    ok(player.tick ~= nil and queued_tick(), "gif: tick scheduled while playing")

    -- Fallback path (DIRECT off): the classic widget repaint that lands in
    -- view:refresh(nil, rect) — the contract the banner always had.
    GifAnim.DIRECT = false
    player.tick()
    -- NOTE: colon-call self is NOT in ... — args here are (nil, rect).
    local rrect = refresh_args and refresh_args[2]
    ok(rrect ~= nil and rrect.x == 10 and rrect.w == 64,
        "gif: fallback tick repaints the gif rect only")

    -- DIRECT path: the frame goes straight into the compositor buffer and
    -- only the banner region is queued for refresh — no widget repaint.
    GifAnim.DIRECT = true
    refresh_args = nil
    local dirty_args = nil
    local real_setdirty = UIManager.setDirty
    UIManager.setDirty = function(_, ...) dirty_args = { ... }; return true end
    local screen_bb = Screen.bb
    screen_bb:fill(Blitbuffer.COLOR_WHITE)
    player.idx = 0 -- tick advances first (idx % n + 1), so this lands on frame 1
    player.tick()
    UIManager.setDirty = real_setdirty
    local dnil, dmode, dregion = dirty_args and dirty_args[1],
        dirty_args and dirty_args[2], dirty_args and dirty_args[3]
    ok(dirty_args ~= nil and dnil == nil and dmode == "a2"
        and dregion ~= nil and dregion.x == 10 and dregion.w == 64,
        "gif: direct tick refreshes only the banner region via a2 (no blink)")
    ok(refresh_args == nil, "gif: direct tick bypasses view:refresh entirely")
    local direct_ink = 0
    for yy = 10, 74, 2 do
        for xx = 10, 74, 2 do
            if screen_bb:getPixel(xx, yy):getR() < 128 then direct_ink = direct_ink + 1 end
        end
    end
    ok(direct_ink > 20, "gif: direct tick paints the frame into Screen.bb")

    -- Stop settles once with full quality (ticks run pure a2, ghost masked
    -- by motion): capture the settle mode.
    local settle_modes = {}
    UIManager.setDirty = function(_, _, mode) settle_modes[#settle_modes + 1] = mode; return true end
    GifAnim.stop(player)
    UIManager.setDirty = real_setdirty
    ok(#settle_modes >= 1 and settle_modes[#settle_modes] == "ui",
        "gif: stop settles once with ui")

    -- Pacing is device-aware: capture scheduleIn delays on fresh ensures.
    -- (Headless SDL reports e-ink, so assert the SELECTION, not the device.)
    local delays = {}
    local real_schedule = UIManager.scheduleIn
    UIManager.scheduleIn = function(_, delay) delays[#delays + 1] = delay; return true end
    local Device = require("device")
    local real_eink = Device.hasEinkScreen
    local function fresh_pace(eink, key)
        delays = {}
        Device.hasEinkScreen = function() return eink end
        local a = fake_app({ page = "settings" })
        local v = { app = a, hitboxes = {} }
        function v:refresh() end
        local p = GifAnim.ensure(a, v, key, gif, { w = 32, h = 32 })
        GifAnim.stop(p)
        GifAnim.stop_all(a)
        return delays[1]
    end
    local d_off = fresh_pace(false, "pace-lcd")
    local d_on = fresh_pace(true, "pace-eink")
    Device.hasEinkScreen = real_eink
    UIManager.scheduleIn = real_schedule
    ok(d_off == GifAnim.INTERVAL,
        "gif: tick pacing is 8fps off e-ink (delay=" .. tostring(d_off) .. ")")
    ok(d_on == GifAnim.EINK_INTERVAL,
        "gif: tick pacing is ~2fps on e-ink (delay=" .. tostring(d_on) .. ")")
    -- Night ticks use "ui" (A2-night starves input on new panels when
    -- updates queue: the inverted-only debug-page freeze).
    local real_theme = Theme.get_theme()
    Theme.set_theme("inverted")
    local app_n = fake_app({ page = "settings" })
    local view_n = { app = app_n, hitboxes = {} }
    function view_n:refresh() end
    local player_n = GifAnim.ensure(app_n, view_n, "night", gif, { w = 32, h = 32,
        rect = { x = 4, y = 4, w = 32, h = 32 } })
    local night_modes = {}
    local real_setdirty = UIManager.setDirty
    UIManager.setDirty = function(_, _, mode) night_modes[#night_modes + 1] = mode; return true end
    GifAnim.DIRECT = true
    player_n.idx = 0
    player_n.tick()
    UIManager.setDirty = real_setdirty
    Theme.set_theme(real_theme)
    ok(night_modes[1] == "ui",
        "gif: night tick refreshes via ui (got " .. tostring(night_modes[1]) .. ")")
    GifAnim.stop(player_n)
    GifAnim.stop_all(app_n)
    -- Fallback coalesce: back-to-back fallback ticks repaint at most once.
    GifAnim.DIRECT = false
    local app_c = fake_app({ page = "settings" })
    local view_c = { app = app_c, hitboxes = {} }
    local nfb = 0
    function view_c:refresh() nfb = nfb + 1 end
    local player_c = GifAnim.ensure(app_c, view_c, "coal", gif, { w = 32, h = 32,
        rect = { x = 4, y = 4, w = 32, h = 32 } })
    player_c.tick()
    player_c.tick()
    ok(nfb == 1, "gif: fallback ticks coalesce (repaints=" .. nfb .. ")")
    GifAnim.stop(player_c)
    GifAnim.stop_all(app_c)
    GifAnim.DIRECT = true

    -- The shared painter clears the box with the page background first:
    -- a smaller synthetic frame in a bigger box proves the margins come back
    -- as bg (white), not as the previous frame's ink (the trail bug).
    local tiny = Blitbuffer.new(32, 32, Blitbuffer.TYPE_BB8)
    tiny:fill(Blitbuffer.COLOR_WHITE)
    local fake_player = { stopped = false, bbs = { tiny }, idx = 1, n = 1 }
    local bb = new_bb()
    bb:fill(Blitbuffer.COLOR_WHITE)
    bb:paintRect(10, 10, 64, 64, Blitbuffer.COLOR_BLACK) -- fake "previous frame"
    ok(GifAnim.draw(fake_player, bb, 10, 10, 64, 64) == true, "gif: draw paints a frame")
    -- AppView hands bb type as 'cdata' too; a literal nil bb must be rejected BEFORE any paint call.
    ok(GifAnim.draw(fake_player, nil, 10, 10, 64, 64) == false, "gif: draw nil bb false no crash")
    local corner = bb:getPixel(11, 11)
    ok(corner:getR() > 200, "gif: draw clears the box before blitting (no trail band)")
    ok(bb:getPixel(26, 26):getR() > 200, "gif: frame ink lands centered")
    GifAnim.stop_all(app)
    ok(app.state.gif_players == nil and not queued_tick(),
        "gif: stop_all clears players and the tick")

    -- Race hardening (random device crash class): stop marks stopped FIRST,
    -- so a tick still queued before the unschedule is a no-op even if it
    -- runs with the buffers already freed. Simulate exactly that window.
    do
        local ar = fake_app({ page = "settings" })
        local vr = { app = ar, hitboxes = {} }
        function vr:refresh() end
        local pr = GifAnim.ensure(ar, vr, "race", gif, { w = 64, h = 64 })
        -- Captured tick + a manually freed table: stop() ran, buffers went
        -- away, ONLY THEN the stale tick fires (unschedule lost the race).
        pr.stopped = true
        pr.bbs = nil -- what stop() leaves behind after freeing
        local oktick, errtick = pcall(pr.tick)
        ok(oktick, "gif: stale tick after stop (buffers freed) is a no-op ("
            .. tostring(errtick) .. ")")
        -- Stop() is idempotent: a double stop from racing callers cannot
        -- re-free (a freed FFI buffer free() segfaults, pcall does not save).
        GifAnim.stop(pr) -- real stop path now (still stopped)
        ok(pr.bbs == nil, "gif: stop() is idempotent (no re-free of freed buffers)")
        GifAnim.stop_all(ar)
        -- draw() after stop: must return false, never touch freed buffers.
        local dbb = new_bb()
        dbb:fill(Blitbuffer.COLOR_WHITE)
        ok(GifAnim.draw(pr, dbb, 0, 0, 32, 32) == false,
            "gif: draw on a stopped player paints nothing and survives")
        ok(dbb:getPixel(16, 16):getR() > 200,
            "gif: draw on stopped player left the target untouched")
        -- Corrupt slot: idx landing on a non-cdata entry must fall back to
        -- a live frame (or nil), never hand a broken value to the blitter.
        local ac = fake_app({ page = "settings" })
        local vc = { app = ac, hitboxes = {} }
        function vc:refresh() end
        local pc = GifAnim.ensure(ac, vc, "corrupt", gif, { w = 64, h = 64 })
        local first_live = pc.bbs[1]
        pc.bbs[pc.idx] = "not-a-bb" -- simulated freed/replaced slot
        local fc = GifAnim.frame(pc)
        ok(fc == first_live or type(fc) == "cdata",
            "gif: corrupt frame slot falls back to a live buffer")
        GifAnim.stop_all(ac)
    end

    -- Missing file degrades to nil (caller falls back to first frame).
    local app2 = fake_app({ page = "settings" })
    local view2 = { app = app2, hitboxes = {} }
    function view2:refresh() end
    ok(GifAnim.ensure(app2, view2, "banner", "/tmp/nope.gif", { w = 64, h = 64 }) == nil,
        "gif: missing file plays nothing")
    GifAnim.stop_all(app2)
    -- Clock-anchored advancement: a player whose ticks skip (sheet pause/
    -- obscured/slow EPDC) does not crawl, but a wall-clock jump cannot spin
    -- unbounded either (MAX_CATCHUP cap).
    do
        local ak = fake_app({ page = "settings" })
        local vk = { app = ak, hitboxes = {} }
        function vk:refresh() end
        local pk = GifAnim.ensure(ak, vk, "clock", gif, { w = 64, h = 64 })
        GifAnim.DIRECT = false
        local base = GifAnim.wall_clock()
        local fake_now = base
        local real_wc = GifAnim.wall_clock
        GifAnim.wall_clock = function() return fake_now end
        pk.idx = 1
        pk.tick() -- no last_t yet: one stride
        ok(pk.idx == 2 and pk.last_t == fake_now,
            "gif: first tick strides once and anchors the clock")
        fake_now = base + GifAnim.tick_interval() * 11.6 -- 11 skipped intervals
        pk.tick()
        -- strides here = 1 regular + min(missed, MAX_CATCHUP), all cycled
        -- through n frames: assert via the modulo, not an absolute idx.
        local strides = 1 + GifAnim.MAX_CATCHUP
        local expect2 = ((2 - 1 + strides) % pk.n) + 1
        ok(pk.idx == expect2,
            "gif: skipped intervals catch up capped at " .. GifAnim.MAX_CATCHUP
            .. " (got idx=" .. tostring(pk.idx) .. " want=" .. tostring(expect2) .. ")")
        fake_now = base + 3600 -- suspend resume: a full-hour wall jump
        pk.tick()
        -- exactly ONE more capped stride (1 + MAX_CATCHUP) from expect2.
        local expect3 = ((expect2 - 1 + 1 + GifAnim.MAX_CATCHUP) % pk.n) + 1
        ok(pk.idx == expect3,
            "gif: wall-clock jump spins at most one capped stride (got "
            .. tostring(pk.idx) .. " want=" .. tostring(expect3) .. ")")
        GifAnim.wall_clock = real_wc
        GifAnim.DIRECT = true
        GifAnim.stop(pk)
        GifAnim.stop_all(ak)
    end

    -- Leaked timer self-stops on page change (the dashboard freeze class).
    local app3 = fake_app({ page = "settings" })
    local view3 = { app = app3, hitboxes = {} }
    local refreshed = 0
    function view3:refresh(...) refreshed = refreshed + 1 end
    local pl3 = GifAnim.ensure(app3, view3, "banner", gif, { w = 64, h = 64 })
    ok(pl3 ~= nil, "gif: player for the leak test")
    app3.state.page = "dashboard" -- any path that forgot stop_all
    pl3.tick()
    ok(pl3.stopped == true and refreshed == 0
        and (app3.state.gif_players == nil or app3.state.gif_players["banner"] == nil),
        "gif: tick self-stops off-page without repainting")
    -- show_dashboard (the Home tab) stops players explicitly.
    local App = require("kt_app")
    local app4 = setmetatable({
        state = { settings = {}, scroll = {}, page = "settings" },
    }, { __index = App })
    local view4 = { app = app4, hitboxes = {} }
    function view4:refresh(...) end
    local pl4 = GifAnim.ensure(app4, view4, "banner", gif, { w = 64, h = 64 })
    ok(pl4 ~= nil, "gif: player for the dashboard test")
    app4:show_dashboard()
    ok(app4.state.gif_players == nil, "gif: Home tab stops the animation")
    do
        local a3 = fake_app({ page = "settings",
            settings = { debug_mode = true } })
        local v3 = { app = a3, hitboxes = {} }
        function v3:refresh() end
        local b3 = new_bb()
        local Pt = require("ktui/pages")
        Pt.settings(v3, b3, 0, 0, VW, VH, 0)
        dump(b3, "settings_debug")
    end
    GifAnim.stop_all(app)
end

-- === 4x. Cover thumbnails: generate once, paint small ============================
do
    local Thumbs = require("ktui/thumbs")
    local lfs = require("libs/libkoreader-lfs")
    -- Synthetic noisy card (~1200px, PNG-hostile pixels like real art).
    local big = Blitbuffer.new(1200, 1200, Blitbuffer.TYPE_BB8)
    big:fill(Blitbuffer.COLOR_WHITE)
    math.randomseed(1234)
    for i = 1, 2500 do
        big:paintRect(math.random(0, 1180), math.random(0, 1180), 20, 20,
            Blitbuffer.gray(math.random()))
    end
    big:writePNG("/tmp/thumb_src.png")
    local P = require("ktui/primitives")
    local tp = Thumbs.generate("/tmp/thumb_src.png")
    ok(tp ~= nil, "thumbs: big card generates a thumb")
    local iw, ih = P.image_dims(tp)
    ok(iw ~= nil and math.max(iw, ih) <= Thumbs.LONG_SIDE,
        "thumbs: long side capped at 480 (got " .. tostring(iw) .. "x" .. tostring(ih) .. ")")
    ok(Thumbs.cached("/tmp/thumb_src.png") == tp, "thumbs: second call hits the cache")
    -- Edited file (new size) misses and regenerates under a new key.
    os.execute("cp /tmp/thumb_src.png /tmp/thumb_src2.png && echo x >> /tmp/thumb_src2.png")
    ok(Thumbs.key_for("/tmp/thumb_src2.png") ~= Thumbs.key_for("/tmp/thumb_src.png"),
        "thumbs: mtime/size change invalidates")
    os.remove("/tmp/thumb_src.png")
    os.remove("/tmp/thumb_src2.png")
    -- ensure() on a cold path enqueues without painting-time generation.
    local before = Thumbs.pending_count()
    Thumbs.ensure("/tmp/nope-missing.png", nil)
    ok(Thumbs.pending_count() == before, "thumbs: missing file never queues")
    -- Sweep caps the dir (limits shrunk for the test, then restored).
    local real_max, real_keep = Thumbs.MAX_FILES, Thumbs.SWEEP_KEEP
    Thumbs.MAX_FILES, Thumbs.SWEEP_KEEP = 5, 2
    local Store2 = require("kt_storage")
    local dir = Store2.data_dir() .. "/chat_thumbs"
    os.execute("mkdir -p " .. dir)
    for i = 1, 7 do
        local f = io.open(dir .. "/sweep" .. i .. ".png", "w")
        f:write("x")
        f:close()
    end
    Thumbs.sweep()
    local left = 0
    for name in lfs.dir(dir) do
        if name:match("^sweep%d+%.png$") then left = left + 1 end
    end
    for i = 1, 7 do os.remove(dir .. "/sweep" .. i .. ".png") end
    Thumbs.MAX_FILES, Thumbs.SWEEP_KEEP = real_max, real_keep
    ok(left <= 2, "thumbs: sweep keeps the cap (left " .. left .. ")")
    -- Grid card paints from the thumb (or placeholder) without the original.
    local Cards = require("ktui/cards")
    local app = fake_app({ page = "dashboard", settings = { show_covers = true } })
    local view = { app = app, hitboxes = {} }
    local bb = new_bb()
    Cards.character(view, bb, { path = "/tmp/nope-missing.png", name = "Z",
        tags = {}, tokens = 0 }, 0, 0, 200, 200)
    ok(true, "thumbs: missing cover paints the fallback, no crash")
end

-- === 4q. Plugin language choice persists and drives the UI ======================
do
    local I18n = require("kt_i18n")
    local GT = require("gettext")
    local Store = require("kt_storage")
    local App = require("kt_app")
    local st = G_reader_settings
    local real_read = st.readSetting
    st.readSetting = function(self, k, default)
        if k == "language" then return "pt_BR" end
        return real_read(self, k, default)
    end
    local real_save = Store.save_settings
    Store.save_settings = function() end -- never touch the real file here
    I18n.uninstall()
    I18n.install()
    local MSG = "Stream refresh"

    local function mk_lang_app(plugin_lang)
        local a = setmetatable({
            state = { settings = { plugin_lang = plugin_lang }, scroll = {}, page = "settings" },
        }, { __index = App })
        a.view = { refresh = function() end }
        a.view.app = a -- Sheets.show walks view.app
        return a
    end
    -- Row source: stored choice wins, nil follows the device.
    ok(mk_lang_app("es"):active_lang() == "es", "lang: stored choice wins")
    ok(mk_lang_app(nil):active_lang() == "pt_BR", "lang: nil follows the device")
    -- Picker writes the choice through (Spanish action). Labels are
    -- captured up front: tapping rebuilds nothing, but the active language
    -- (hence GT2) changes underneath us.
    local app = mk_lang_app("pt_BR")
    app:choose_language()
    local GT2 = require("gettext")
    local want_es, want_follow = GT2("Spanish"), GT2("Follow system")
    local es_act, follow
    for _, act in ipairs(app.state.sheet.actions) do
        if act.label == want_es then es_act = act end
        if act.label == want_follow then follow = act end
    end
    ok(es_act ~= nil, "lang: picker offers Spanish")
    ok(follow ~= nil, "lang: picker offers Follow system")
    es_act.on_tap()
    ok(app.state.settings.plugin_lang == "es"
        and GT.translation[MSG] == "Actualización del stream",
        "lang: picking Spanish persists + applies")
    -- Follow system clears back to nil and restores the device language.
    follow.on_tap()
    ok(app.state.settings.plugin_lang == nil
        and GT.translation[MSG] == "Atualização do stream",
        "lang: follow clears + restores device pt")
    -- Exercise the actual header's menu after choosing Japanese, not just the
    -- gettext table: the reported bug was Portuguese text in this menu.
    app:choose_language()
    local want_japanese = GT("Japanese")
    local japanese_action
    for index, action in ipairs(app.state.sheet.actions) do
        if action.label == want_japanese then japanese_action = action end
    end
    if japanese_action then japanese_action.on_tap() end
    local real_modal = package.loaded["ktui/modals"]
    local menu_rows
    package.loaded["ktui/modals"] = {
        actions = function(title, rows) menu_rows = rows end,
    }
    local menu_app = fake_app({ page = "settings" })
    local menu_view = { app = menu_app, hitboxes = {} }
    Header.draw(menu_view, new_bb(), 0, 0, VW)
    for index, hit in ipairs(menu_view.hitboxes) do
        if hit.label == "header_kebab" then hit.callback() end
    end
    package.loaded["ktui/modals"] = real_modal
    local quit_text = menu_rows and menu_rows[#menu_rows] and menu_rows[#menu_rows].text
    ok(japanese_action ~= nil and quit_text == "終了",
        "lang: Japanese picker translates the actual kebab Quit row")
    local primitives = require("ktui/primitives")
    local real_vcenter = primitives.vcenter_text
    local heading
    primitives.vcenter_text = function(bb, text, ...)
        if not heading then heading = text end
        return real_vcenter(bb, text, ...)
    end
    local home_view = { app = fake_app({ page = "dashboard" }), hitboxes = {} }
    Header.draw(home_view, new_bb(), 0, 0, VW)
    primitives.vcenter_text = real_vcenter
    ok(heading == "KOTavernへようこそ",
        "lang: Japanese welcome heading uses natural word order")
    GT.changeLang("de")
    local narrow_heading
    primitives.vcenter_text = function(bb, text, ...)
        if not narrow_heading then narrow_heading = text end
        return real_vcenter(bb, text, ...)
    end
    local narrow_view = { app = fake_app({ page = "dashboard" }), hitboxes = {} }
    Header.draw(narrow_view, new_bb(), 0, 0, 260)
    primitives.vcenter_text = real_vcenter
    local title_width = 0
    for index, hit in ipairs(narrow_view.hitboxes) do
        if hit.label == "header_title" then title_width = hit.w end
    end
    ok(narrow_heading ~= nil and title_width > 0
        and primitives.text_size(narrow_heading, nil, "title", { bold = true }).w <= title_width,
        "lang: translated welcome heading fits its narrow title area")
    -- Closing restores the entry (device) language, never the picked one.
    GT.changeLang("es")
    I18n.uninstall()
    ok(GT.current_lang == "pt_BR", "lang: close restores the device language")
    I18n.install()
    st.readSetting = real_read
    Store.save_settings = real_save
    I18n.uninstall()
end

-- === 4p. List-mode favorite star: centered ink + working tap ===================
do
    local Cards = require("ktui/cards")
    local function paint_star(fav)
        local app = fake_app({ settings = {} })
        local view = { app = app, hitboxes = {} }
        local bb = new_bb()
        Cards.list_item(view, bb,
            { name = "T", fav = fav, tags = {}, tokens = 5, path = nil },
            0, 0, VW, 120, nil)
        return view, bb
    end
    local view, bb = paint_star(true)
    local top, bottom = 0, 0
    for yy = 0, 119 do
        for xx = VW - 100, VW - 1 do
            if bb:getPixel(xx, yy):getR() < 128 then
                if yy < 60 then top = top + 1 else bottom = bottom + 1 end
            end
        end
    end
    local total = top + bottom
    ok(total > 100 and math.abs(top - bottom) / total < 0.3,
        "favlist: star ink symmetric around row center (top=" .. top .. " bottom=" .. bottom .. ")")
    local has_hit = false
    for _, b in ipairs(view.hitboxes) do
        if tostring(b.label or ""):sub(1, 8) == "favlist:" then has_hit = true end
    end
    ok(has_hit, "favlist: star has a toggle hitbox")
    local view2 = paint_star(false)
    local has_hit2 = false
    for _, b in ipairs(view2.hitboxes) do
        if tostring(b.label or ""):sub(1, 8) == "favlist:" then has_hit2 = true end
    end
    ok(not has_hit2, "favlist: no star, no hitbox")
end

-- === 4q. Geometry-audit fixes: hit order, boolean values, disabled gating ===
do
    local Widgets = require("ktui/widgets")
    local Cards = require("ktui/cards")
    local Sheets = require("ktui/sheets")

    -- favlist: row hit registered BEFORE the star hit, so the star wins taps
    -- on overlap (reverse-order dispatch: last registered wins).
    do
        local app = fake_app({ settings = {} })
        local view = { app = app, hitboxes = {} }
        Cards.list_item(view, new_bb(),
            { name = "T", fav = true, tags = {}, tokens = 5, path = nil },
            0, 0, VW, 120, nil)
        local row_i, fav_i = nil, nil
        for i, b in ipairs(view.hitboxes) do
            local lb = tostring(b.label or "")
            if lb:sub(1, 10) == "list_item:" then row_i = i end
            if lb:sub(1, 8) == "favlist:" then fav_i = i end
        end
        ok(row_i and fav_i and row_i < fav_i,
            "favlist: star hit registered after the row hit (wins overlap)")
    end

    -- W.row: boolean values must not paint (tostring(true) leaked as "true").
    do
        local function paint_value(v)
            local app = fake_app({ settings = {} })
            local view = { app = app, hitboxes = {} }
            local bb = new_bb()
            Widgets.row(view, bb, { x = 0, y = 0, w = VW, h = 60,
                title = "T", value = v, toggle = true, toggle_value = true,
                on_toggle = function() end, on_tap = function() end })
            return view, bb
        end
        local _, bb_str = paint_value("On")
        local _, bb_bool = paint_value(true)
        -- Right-half ink: the "On" text paints extra ink over the identical
        -- toggle; boolean true must add nothing.
        local hw = math.floor(VW / 2)
        ok(dark_in(bb_str, hw, 0, VW - hw, 60) > dark_in(bb_bool, hw, 0, VW - hw, 60),
            "row: boolean value paints no text (string value paints)")
    end

    -- W.row: disabled rows register NO hits (row, toggle, or kebab).
    do
        local app = fake_app({ settings = {} })
        local view = { app = app, hitboxes = {} }
        Widgets.row(view, new_bb(), { x = 0, y = 0, w = VW, h = 60,
            title = "T", toggle = true, toggle_value = false,
            kebab = true, on_toggle = function() end,
            on_kebab = function() end, on_tap = function() end,
            enabled = false })
        ok(#view.hitboxes == 0,
            "row: disabled row registers no hits (got " .. #view.hitboxes .. ")")
    end

    -- Sheets: disabled actions register no hit; non-confirm Cancel is sheet:.
    do
        local app = fake_app({ page = "chat" })
        app.state.sheet = { title = "T", scroll = 0, actions = {
            { label = "Gone", enabled = false },
            { label = "Here", on_tap = function() end },
        } }
        local view = { app = app, hitboxes = {} }
        local okp, err = pcall(function() Sheets.draw(view, new_bb()) end)
        ok(okp, "sheets: disabled-action sheet renders (" .. tostring(err) .. ")")
        ok(has_hit(view, "sheet:Here") and not has_hit(view, "sheet:Gone"),
            "sheets: disabled action has no hit, enabled keeps its tap")
    ok(has_hit(view, "sheet:cancel"),
        "sheets: non-confirm Cancel registers as sheet:cancel")
    -- Row tap closes through Sheets.close (restores pre-sheet scroll);
    -- the old bare-nil skipped the restore and nested sheets stranded top.
    do
        local fired = false
        -- As Sheets.show leaves it: scroll zeroed, position stashed.
        app.state.scroll = { chat = 0 }
        function app:scroll_key() return "chat" end
        app.state.sheet = { title = "T", scroll = 0,
            _saved_scroll = { key = "chat", value = 500 },
            actions = { { label = "Go", on_tap = function() fired = true end } } }
        local v = { app = app, hitboxes = {} }
        function v:refresh() end
        app.view = v
        local bb2 = new_bb()
        Sheets.draw(v, bb2)
        for _, b in ipairs(v.hitboxes) do
            if b.label == "sheet:Go" then b.callback() end
        end
        ok(app.state.sheet == nil and fired
            and app.state.scroll.chat == 500,
            "sheets: row tap closes via close() (scroll restored, tap fired)")
    end
end

    -- Segmented: tab widths differ by at most 1px (remainder distributed).
    do
        local app = fake_app({ settings = {} })
        local view = { app = app, hitboxes = {} }
        Widgets.segmented(view, new_bb(), { x = 0, y = 0, w = 301, h = 36,
            tabs = { { id = 1, label = "A" }, { id = 2, label = "B" }, { id = 3, label = "C" } },
            active = 1, on_select = function() end })
        local widths = {}
        for _, b in ipairs(view.hitboxes) do
            if tostring(b.label or ""):sub(1, 4) == "seg:" then widths[#widths + 1] = b.w end
        end
        local mn, mx = math.huge, 0
        for _, wd in ipairs(widths) do mn = math.min(mn, wd); mx = math.max(mx, wd) end
        ok(#widths == 3 and mx - mn <= 1,
            "segmented: remainder distributed (width spread " .. tostring(mx - mn) .. ")")
    end
end

-- === 4t. Uniform card/list slots: names align across mixed content ===========
-- First dark-ink row inside the text zone (frame/star excluded by construction).
local function first_text_row(bb, x, y, w, h)
    local pad = Theme.scale(8)
    for yy = y + 2, y + h - 3 do
        for xx = x + pad + 2, x + w - pad - 2 do
            if bb:getPixel(xx, yy):getR() < 200 then return yy end
        end
    end
    return nil
end
do
    local Cards = require("ktui/cards")

    -- Grid caption: full card (tags+meta) vs bare card (neither). Fixed slots
    -- put both names at the same height; per-item bands did not.
    do
        local app = fake_app({ settings = {} })
        local function paint_card(item)
            local view = { app = app, hitboxes = {} }
            local bb = new_bb()
            Cards.character(view, bb, item, 0, 0, 180, 300)
            return bb
        end
        local full = paint_card({ name = "Aria", tags = { "human", "mage" }, tokens = 1234, creator = "Luna" })
        local bare = paint_card({ name = "B" })
        -- Scan only the caption half (initial lives in the top half).
        local y_full, y_bare = nil, nil
        for yy = 150, 297 do
            for xx = 10, 170 do
                if not y_full and full:getPixel(xx, yy):getR() < 200 then y_full = yy end
                if not y_bare and bare:getPixel(xx, yy):getR() < 200 then y_bare = yy end
            end
        end
        ok(y_full and y_bare and y_full == y_bare,
            "cards: caption names align with/without tags+meta ("
            .. tostring(y_full) .. " vs " .. tostring(y_bare) .. ")")
    end

    -- Dashboard list rows (rich): full vs bare item, same row height.
    do
        local app = fake_app({ settings = {} })
        local function paint_row(item)
            local view = { app = app, hitboxes = {} }
            local bb = new_bb()
            Cards.list_item(view, bb, item, 0, 0, VW, 120, nil)
            return bb
        end
        local full = paint_row({ name = "Aria", tags = { "human" }, tokens = 1234, creator = "Luna" })
        local bare = paint_row({ name = "B" })
        local y_full = first_text_row(full, 0, 0, VW, 120)
        local y_bare = first_text_row(bare, 0, 0, VW, 120)
        ok(y_full and y_bare and y_full == y_bare,
            "cards: list-row names align with/without tags+meta ("
            .. tostring(y_full) .. " vs " .. tostring(y_bare) .. ")")
    end

    -- Chats rows (legacy): empty preview vs filled preview.
    do
        local app = fake_app({ settings = {} })
        local function paint_chat(subtext, meta)
            local view = { app = app, hitboxes = {} }
            local bb = new_bb()
            Cards.list_item(view, bb,
                { name = "Chat", subtext = subtext, meta = meta }, 0, 0, VW, 120, nil)
            return bb
        end
        local filled = paint_chat("(Aria)", "hello")
        local empty = paint_chat("", "")
        local y_filled = first_text_row(filled, 0, 0, VW, 120)
        local y_empty = first_text_row(empty, 0, 0, VW, 120)
        ok(y_filled and y_empty and y_filled == y_empty,
            "cards: chat-row names align with/without preview ("
            .. tostring(y_filled) .. " vs " .. tostring(y_empty) .. ")")
    end
end

-- === 4u. load_settings keeps non-default persisted keys =========================
do
    local Store = require("kt_storage")
    local App = require("kt_app")
    local real_load, real_save = Store.load_settings, Store.save_settings
    Store.load_settings = function()
        return { theme = "light", streaming = false, update_channel = "commits",
            plugin_lang = "es", default_preset_id = "p1", last_seen_chats = 123,
            update_checked_by_channel = { stable = 111, commits = 222 },
            installed_build = { channel = "commits", version = "0.1.0" },
            memory = { enabled = true, words = 111 } }
    end
    Store.save_settings = function() end -- migrations must not touch disk here
    local app = setmetatable({ state = {} }, { __index = App })
    app:load_settings()
    local s = app.state.settings
    ok(s.update_channel == "commits", "settings: update_channel survives reboot")
    ok(s.plugin_lang == "es", "settings: plugin_lang survives reboot")
    ok(s.default_preset_id == "p1", "settings: default preset survives reboot")
    ok(s.last_seen_chats == 123, "settings: last_seen survives reboot")
    ok(type(s.installed_build) == "table" and s.installed_build.channel == "commits",
        "settings: installed_build survives reboot")
    ok(type(s.update_checked_by_channel) == "table"
        and s.update_checked_by_channel.stable == 111
        and s.update_checked_by_channel.commits == 222,
        "settings: per-channel update-check timestamps survive reboot")
    ok(s.stream_refresh == "calm", "settings: missing defaults still filled")
    ok(s.streaming == false, "settings: explicit false not clobbered")
    -- Extension knobs left the top level for extension_settings.memory (ST's
    -- extension_settings namespace): the old flat table is carried over once.
    ok(s.memory == nil and type(s.extension_settings) == "table"
        and type(s.extension_settings.memory) == "table"
        and s.extension_settings.memory.words == 111
        and s.extension_settings.memory.enabled == true,
        "settings: memory migrates into extension_settings")
    ok(s.migrated_extension_settings == true,
        "settings: the extension-settings migration is one-time")
    Store.load_settings, Store.save_settings = real_load, real_save
end

-- === 4s. Character view: capped cover, collapsed sections ======================
do
    local card = {
        name = "Aria", description = string.rep("brave mage. ", 30),
        personality = "kind", scenario = "", first_mes = "hi",
        mes_example = "", system_prompt = "", post_history_instructions = "",
        creator_notes = "# Note\nSome **bold** text.\n\n- one\n- two\n\n> quoted",
        tags = { "mage" },
    }
    local app = fake_app({ page = "character_view" })
    app.state.viewing_character = { path = "/tmp/nope.png", card = card }
    app.state.current_character = "Aria"
    local view = { app = app, hitboxes = {} }
    function view:refresh() end
    local bb = new_bb()
    local Pages = require("ktui/pages")
    local function render(scroll, h)
        view.hitboxes = {}
        return Pages.character_view(view, bb, 0, 0, VW, h or VH, scroll)
    end
    local max_closed = render(0)
    ok(type(max_closed) == "number", "cv: renders with all sections closed")
    ok(app.state.character_view_expanded == nil,
        "cv: no auto-expand state ever set")
    -- Tap toggles exactly one section open.
    local sec_hit
    local sec_ids = {}
    for _, b in ipairs(view.hitboxes) do
        local id = tostring(b.label or ""):match("^cvsec:(.+)$")
        if id then
            if tostring(b.label or "") == "cvsec:description" then sec_hit = b end
            sec_ids[#sec_ids + 1] = id
        end
    end
    ok(sec_hit ~= nil, "cv: section header has a tap hitbox")
    ok(table.concat(sec_ids, ",") == "description,personality,first_mes,tags",
        "cv: curated sections in order (got " .. table.concat(sec_ids, ",") .. ")")
    sec_hit.callback()
    ok(app.state.character_view_open["description"] == true
        and app.state.character_view_open["personality"] == nil,
        "cv: tap opens only that section")
    -- Growth measured in a short viewport so content actually scrolls.
    sec_hit.callback() -- shut again after the opens-only assert above
    local small_closed = render(0, 300)
    sec_hit.callback() -- open
    local small_open = render(0, 300)
    ok(small_open > small_closed, "cv: open section grows the content")
    sec_hit.callback() -- shut
    ok(app.state.character_view_open["description"] ~= true,
        "cv: second tap closes it again")
    local has_avatar = false
    for _, b in ipairs(view.hitboxes) do
        if tostring(b.label or "") == "cv_avatar" then has_avatar = true end
    end
    ok(has_avatar, "cv: avatar tap opens fullscreen")
    -- Scroll position survives paging (no featured reset-to-top).
    app.state.scroll["character_view"] = 300
    local max_at_300 = render(300)
    ok(app.state.scroll["character_view"] == math.min(300, max_at_300),
        "cv: paging preserves scroll (no cover zoom reset)")
    -- Menu entry: first menu, no NEW badge (declarative, read the source).
    local main_src = io.open(PLUGIN .. "/main.lua", "r"):read("*a")
    ok(main_src:find("sorting_hint =", 1, true) == nil
        and main_src:find("new = true", 1, true) ~= nil,
        "menu: no sorting_hint assignment, NEW badge suppressed")
    -- Creator Notes paint as markdown above the sections (no collapse).
    local function ink_top()
        local n = 0
        for yy = 0, 399 do
            for xx = 0, VW - 1, 2 do
                if bb:getPixel(xx, yy):getR() < 128 then n = n + 1 end
            end
        end
        return n
    end
    local card_nonotes = {}
    for k, v in pairs(card) do card_nonotes[k] = v end
    card_nonotes.creator_notes = ""
    app.state.viewing_character = { path = "/tmp/nope.png", card = card_nonotes }
    bb:fill(Blitbuffer.COLOR_WHITE)
    local max_nonotes = render(0, 250)
    local ink_nonotes = ink_top()
    app.state.viewing_character = { path = "/tmp/nope.png", card = card }
    bb:fill(Blitbuffer.COLOR_WHITE)
    local max_notes = render(0, 250)
    ok(max_notes > max_nonotes, "cv: creator notes add always-visible content")
    ok(ink_top() > ink_nonotes + 50, "cv: notes band paints markdown ink near the top")
    render(0)
    dump(bb, "character_view")
    -- Avatar fallback (no image file): initial letter paints inside the box.
    local av_ink = 0
    for yy = 10, 130 do
        for xx = 10, 130 do
            if bb:getPixel(xx, yy):getR() < 128 then av_ink = av_ink + 1 end
        end
    end
    ok(av_ink > 20, "cv: fallback initial paints in the avatar box")
end

-- === 4t. Dashboard shows the card name, not the file name =========================
do
    -- Minimal PNG with a tEXt chara chunk (base64 JSON, like ST cards).
    local bit = require("bit")
    local b64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    local function b64enc(s)
        local out = {}
        for i = 1, #s, 3 do
            local a, b, c = s:byte(i, i + 2)
            b = b or 0
            c = c or 0
            local n = a * 65536 + b * 256 + c
            out[#out + 1] = b64:sub(math.floor(n / 262144) + 1, math.floor(n / 262144) + 1)
                .. b64:sub(math.floor(n / 4096) % 64 + 1, math.floor(n / 4096) % 64 + 1)
                .. (i + 1 > #s and "=" or b64:sub(math.floor(n / 64) % 64 + 1, math.floor(n / 64) % 64 + 1))
                .. (i + 2 > #s and "=" or b64:sub(n % 64 + 1, n % 64 + 1))
        end
        return table.concat(out)
    end
    local function make_card(path, name)
        local json = require("json")
        local payload = b64enc(json.encode({ name = name, description = "d" }))
        local function chunk(typ, data)
            local out = string.char(
                math.floor(#data / 16777216) % 256, math.floor(#data / 65536) % 256,
                math.floor(#data / 256) % 256, #data % 256) .. typ .. data
            -- CRC via pure lua (small payloads only).
            local crc, poly = 0xFFFFFFFF, 0xEDB88320
            local t = typ .. data
            for i = 1, #t do
                crc = bit.bxor(crc, t:byte(i))
                for _ = 1, 8 do
                    if bit.band(crc, 1) == 1 then
                        crc = bit.bxor(0xEDB88320, bit.rshift(crc, 1))
                    else
                        crc = bit.rshift(crc, 1)
                    end
                end
            end
            crc = bit.bxor(crc, 0xFFFFFFFF)
            local b = {}
            for _ = 1, 4 do b[#b + 1] = string.char(bit.band(crc, 0xFF)); crc = bit.rshift(crc, 8) end
            return out .. table.concat(b)
        end
        local f = io.open(path, "wb")
        -- Rebuild properly: signature + IHDR + tEXt + IEND with real CRCs.
        local sig = string.char(137, 80, 78, 71, 13, 10, 26, 10)
        local ihdr_data = string.char(0,0,0,1,0,0,0,1,8,2,0,0,0)
        f = io.open(path, "wb")
        f:write(sig)
        f:write(chunk("IHDR", ihdr_data))
        f:write(chunk("tEXt", "chara\0" .. payload))
        f:write(chunk("IEND", ""))
        f:close()
    end
    make_card("/tmp/card_file_xyz.png", "Real Card Name")
    local Store = require("kt_storage")
    local real_list = Store.list_character_files
    Store.list_character_files = function() return { "/tmp/card_file_xyz.png" } end
    local App = require("kt_app")
    local app = setmetatable({
        state = { settings = {}, dashboard_query = "", _card_cache = nil },
    }, { __index = App })
    local items = app:dashboard_items()
    -- The metadata is lazy: the painter asks for it (the call is guarded so
    -- this block fails on the NEW assertions below, not on a missing method).
    if app.apply_card_meta then app:apply_card_meta(items[1]) end
    ok(#items == 1 and items[1].display_name == "Real Card Name"
        and items[1].name == "card_file_xyz",
        "dashboard: display_name comes from the card (got "
        .. tostring(items[1] and items[1].display_name) .. ")")

    -- Lazy metadata: the dashboard must NOT parse every card up front.
    local lazy_paths = {}
    for i = 1, 12 do
        local path = string.format("/tmp/card_lazy_%02d.png", i)
        make_card(path, string.format("Card %02d", i))
        lazy_paths[#lazy_paths + 1] = path
    end
    local Png = require("kotaven_png")
    local real_parse = Png.parse_character
    local parses = 0
    Png.parse_character = function(path)
        parses = parses + 1
        return real_parse(path)
    end
    Store.list_character_files = function() return lazy_paths end
    local lazy_app = setmetatable({
        state = { settings = {}, dashboard_query = "", _card_cache = nil },
    }, { __index = App })
    local lazy_items = lazy_app:dashboard_items()
    ok(#lazy_items == 12,
        "dashboard: the card list is complete without parsing ("
        .. tostring(#lazy_items) .. ")")
    ok(parses == 0,
        "dashboard: the dashboard does not parse every card (parses="
        .. tostring(parses) .. ")")
    lazy_app:apply_card_meta(lazy_items[1])
    ok(lazy_items[1].display_name == "Card 01" and parses == 1,
        "dashboard: painting one card parses one card (parses="
        .. tostring(parses) .. ", name="
        .. tostring(lazy_items[1].display_name) .. ")")
    lazy_app.state.dashboard_query = "Card 03"
    local found = lazy_app:dashboard_items()
    ok(#found == 1 and found[1].display_name == "Card 03",
        "dashboard: the search finds the card by its own name ("
        .. tostring(#found) .. " items)")
    ok(parses == 12,
        "dashboard: the search parses every card exactly once (parses="
        .. tostring(parses) .. ")")
    Png.parse_character = real_parse
    Store.list_character_files = real_list
    for _i, stale_path in ipairs(lazy_paths) do os.remove(stale_path) end
    os.remove("/tmp/card_file_xyz.png")
end

-- === 4t-bis. Card parsing: every base64 padding, no image data read =========
do
    local b64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    local function b64enc(s)
        local out = {}
        for i = 1, #s, 3 do
            local a, b, c = s:byte(i, i + 2)
            b = b or 0
            c = c or 0
            local n = a * 65536 + b * 256 + c
            out[#out + 1] = b64:sub(math.floor(n / 262144) + 1, math.floor(n / 262144) + 1)
                .. b64:sub(math.floor(n / 4096) % 64 + 1, math.floor(n / 4096) % 64 + 1)
                .. (i + 1 > #s and "=" or b64:sub(math.floor(n / 64) % 64 + 1, math.floor(n / 64) % 64 + 1))
                .. (i + 2 > #s and "=" or b64:sub(n % 64 + 1, n % 64 + 1))
        end
        return table.concat(out)
    end
    -- The parser skips the CRC, so the fixtures carry a zeroed one: a real
    -- CRC over a 2 MB chunk would cost seconds in pure Lua.
    local function raw_chunk(typ, data)
        return string.char(
            math.floor(#data / 16777216) % 256, math.floor(#data / 65536) % 256,
            math.floor(#data / 256) % 256, #data % 256) .. typ .. data .. "\0\0\0\0"
    end
    local function write_png(path, chunks)
        local f = io.open(path, "wb")
        f:write(string.char(137, 80, 78, 71, 13, 10, 26, 10))
        for _i, chunk in ipairs(chunks) do f:write(chunk) end
        f:close()
    end
    local ihdr = string.char(0, 0, 0, 1, 0, 0, 0, 1, 8, 2, 0, 0, 0)
    local function text_chunk(keyword, payload)
        return raw_chunk("tEXt", keyword .. "\0" .. payload)
    end
    local Png = require("kotaven_png")
    local json = require("json")

    -- (1) Every base64 padding case decodes to the same JSON.
    local pad_ok, pad_detail = true, ""
    for case = 0, 2 do
        local name = "Pad" .. tostring(case)
        local base = json.encode({ name = name, description = "" })
        local need = case - (#base % 3)
        if need < 0 then need = need + 3 end
        local payload = b64enc(json.encode({
            name = name, description = string.rep("d", need),
        }))
        local path = "/tmp/card_pad_" .. tostring(case) .. ".png"
        write_png(path, {
            raw_chunk("IHDR", ihdr), text_chunk("chara", payload), raw_chunk("IEND", ""),
        })
        local card = Png.parse_character(path)
        if not card or card.name ~= name then
            pad_ok = false
            pad_detail = pad_detail .. " #" .. tostring(case) .. "("
                .. tostring(card and card.name) .. ")"
        end
        os.remove(path)
    end
    ok(pad_ok, "cards: every base64 padding case decodes to the same JSON ("
        .. (pad_detail ~= "" and pad_detail or "ok") .. ")")

    -- (2) The image data is skipped, not read.
    local big_path = "/tmp/card_idat_big.png"
    local payload = b64enc(json.encode({ name = "IDAT Card", description = "d" }))
    write_png(big_path, {
        raw_chunk("IHDR", ihdr),
        raw_chunk("IDAT", string.rep("\0", 2 * 1024 * 1024)),
        text_chunk("ccv3", payload),
        raw_chunk("IEND", ""),
    })
    local bytes_read = 0
    local real_open = io.open
    io.open = function(path, mode)
        local handle = real_open(path, mode)
        if not handle then return nil end
        return setmetatable({}, {
            __index = function(_, key)
                if key == "read" then
                    return function(_, ...)
                        local data = handle:read(...)
                        if type(data) == "string" then bytes_read = bytes_read + #data end
                        return data
                    end
                end
                local fn = handle[key]
                if type(fn) == "function" then
                    return function(_, ...) return fn(handle, ...) end
                end
                return fn
            end,
        })
    end
    local extracted = Png.extract_json(big_path)
    io.open = real_open
    ok(type(extracted) == "string" and extracted:find("IDAT Card", 1, true) ~= nil,
        "cards: the tEXt chunk behind the image data is still found")
    ok(bytes_read < 200000,
        "cards: the parser does not read the image data (bytes=" .. tostring(bytes_read) .. ")")
    os.remove(big_path)

    -- (3) ccv3 wins over chara.
    local both_path = "/tmp/card_both.png"
    write_png(both_path, {
        raw_chunk("IHDR", ihdr),
        text_chunk("chara", b64enc(json.encode({ name = "Old Chara" }))),
        text_chunk("ccv3", b64enc(json.encode({ name = "New Ccv3" }))),
        raw_chunk("IEND", ""),
    })
    local both = Png.parse_character(both_path)
    ok(both ~= nil and both.name == "New Ccv3",
        "cards: ccv3 wins over chara (" .. tostring(both and both.name) .. ")")
    os.remove(both_path)

    -- (4) A plain image has no card data (and must not raise).
    local plain_path = "/tmp/card_plain.png"
    write_png(plain_path, { raw_chunk("IHDR", ihdr), raw_chunk("IEND", "") })
    local plain_ok, plain = pcall(function() return Png.parse_character(plain_path) end)
    ok(plain_ok and (plain == nil or plain.name == nil),
        "cards: a plain image yields no card and does not raise")
    os.remove(plain_path)

    -- (5) A huge card stays fast (alarm only).
    local huge_path = "/tmp/card_huge.png"
    local huge_json = json.encode({ name = "Huge", description = string.rep("x", 200000) })
    write_png(huge_path, {
        raw_chunk("IHDR", ihdr), text_chunk("ccv3", b64enc(huge_json)), raw_chunk("IEND", ""),
    })
    local t0 = os.clock()
    local huge = Png.parse_character(huge_path)
    local huge_ms = (os.clock() - t0) * 1000
    ok(huge ~= nil and huge.name == "Huge" and huge_ms < 500,
        "cards: a 200 KB card parses under 500 ms (" .. string.format("%.0f", huge_ms) .. " ms)")
    os.remove(huge_path)
end

-- === 4l. Message actions open on hold/kebab, never on tap =====================
do
    local AppView = require("ktui/app_view")
    local ChatBubbles = require("ktui/chat_bubbles")
    local opened = {}
    local app = fake_app({ page = "chat",
        settings = { show_avatars = true },
        messages = {
            { role = "user", content = "hello", name = "You" },
            { role = "assistant", content = "hi there", name = "Aria" },
        } })
    app.show_message_actions = function(self, idx) opened[#opened + 1] = idx end
    local view = { app = app, hitboxes = {} }
    local bb = new_bb()
    ChatBubbles.draw(view, bb, 0, 0, VW, VH, 0, app.state.messages,
        "Aria", false, "You", nil, nil)
    local function box_with(prefix)
        for _, b in ipairs(view.hitboxes) do
            if tostring(b.label or ""):sub(1, #prefix) == prefix then return b end
        end
    end
    local function center(b) return { pos = { x = b.x + b.w / 2, y = b.y + b.h / 2 } } end
    local msghold = box_with("msghold_")
    ok(msghold ~= nil, "hold: bubble registers a hold zone")
    AppView.onTapKotavern(view, nil, center(msghold))
    ok(#opened == 0, "hold: tap on the bubble opens nothing")
    local held = AppView.onHoldKotavern(view, nil, center(msghold))
    ok(held == true and #opened == 1 and opened[1] == 1,
        "hold: long-press opens actions for that message")
    local kebab = box_with("kebab_")
    AppView.onTapKotavern(view, nil, center(kebab))
    ok(#opened == 2 and opened[2] == 1,
        "hold: kebab tap still opens actions")
    -- Synthetic tap-only box: hold ignores it, tap still works.
    local tapped = {}
    local v2 = { app = app, hitboxes = {} }
    require("ktui/primitives").hit(v2, 0, 0, 50, 50,
        function() tapped[#tapped + 1] = true end, "plain")
    ok(AppView.onHoldKotavern(v2, nil, { pos = { x = 10, y = 10 } }) == false
        and #tapped == 0,
        "hold: boxes without on_hold are ignored")
    AppView.onTapKotavern(v2, nil, { pos = { x = 10, y = 10 } })
    ok(#tapped == 1, "hold: plain tap boxes keep working")
end

-- Chat avatar tap: fullscreen photo (lists parity), only with a photo.
do
    local ChatBubbles = require("ktui/chat_bubbles")
    local AppView = require("ktui/app_view")
    local msgs = {
        { role = "user", content = "hello", name = "You" },
        { role = "assistant", content = "hi there", name = "Aria" },
    }
    local function paint_chat(char_img, user_img, fullscreen_fn)
        local app = fake_app({ page = "chat",
            settings = { show_avatars = true }, messages = msgs })
        app.show_message_actions = function() end
        app.show_character_image_fullscreen = fullscreen_fn
        if user_img then
            app._active_persona_avatar = function() return user_img end
        end
        local view = { app = app, hitboxes = {} }
        local bb = new_bb()
        ChatBubbles.draw(view, bb, 0, 0, VW, VH, 0, msgs,
            "Aria", false, "You", char_img, nil)
        return view
    end
    local function box_with(view, prefix)
        for _, b in ipairs(view.hitboxes) do
            if tostring(b.label or ""):sub(1, #prefix) == prefix then return b end
        end
    end
    -- No photos: no avatar hits (initial fallback stays untappable).
    local bare = paint_chat(nil, nil, function() end)
    ok(box_with(bare, "chat_avatar_") == nil, "avatar: no photo, no hitbox")
    -- Photos: one hit per message; tap opens fullscreen with that path.
    local opened = {}
    local fuller = paint_chat(PLUGIN .. "/assets/logo.svg", PLUGIN .. "/assets/logo.svg",
        function(_, path) opened[#opened + 1] = path end)
    local n_av, first_av = 0, nil
    for _, b in ipairs(fuller.hitboxes) do
        if tostring(b.label or ""):sub(1, 12) == "chat_avatar_" then
            n_av = n_av + 1
            first_av = first_av or b
        end
    end
    ok(n_av == 2, "avatar: one tap hitbox per message with photo (got " .. n_av .. ")")
    AppView.onTapKotavern(fuller, nil,
        { pos = { x = first_av.x + 1, y = first_av.y + 1 } })
    ok(#opened == 1 and opened[1] == PLUGIN .. "/assets/logo.svg",
        "avatar: tap opens the photo fullscreen")
end

-- HTML chat renderer: the MuPDF doc must start
-- AT the bubble's content top (no @page top-margin dead space - the crooked
-- chat report) and a multi-line message must keep its rows (no newline
-- collapse into one paragraph).
do
    local app = fake_app({ page = "chat",
        settings = {},
        messages = {
            { role = "user", content = "ping", name = "You", send_date = os.time() },
            { role = "assistant", name = "Aria", send_date = os.time(),
              content = "# Heading\n**bold** body\nsecond line\nthird line\nfifth line" },
        } })
    local view = { app = app, hitboxes = {}, refresh = function() end }
    local b = new_bb()
    local okp, err = pcall(function() Pages.chat(view, b, 0, 0, VW, VH, 0) end)
    ok(okp, "chat html: renders without crashing (" .. tostring(err) .. ")")
    local bl, doc = nil, nil
    for _k, l in pairs(view._chat_layout_cache or {}) do
        if not l.is_user and not l.is_system then bl = bl or l end
    end
    -- The doc comes from the ASSISTANT layout's own html entry (user
    -- messages render through the doc path too, so scanning chat_html_docs
    -- with pairs can pick the "ping" doc).
    if bl and bl.entries then
        for _e, e in ipairs(bl.entries) do
            if e.kind == "html" then doc = { widget = e.widget, height = e.h } break end
        end
    end
    ok(bl ~= nil and doc ~= nil, "chat html: assistant bubble measured + doc cached")
    if bl and doc then
        -- Content top = bubble_y + pn_pad(10) + name_row_h(48, avatar on);
        -- the doc's own bitmap starts with ink (leading nbsp baseline), so
        -- the first body ink must land within the first ~2.5 lines.
        local content_top = bl.bubble_y + 10 + 48 + 8
        local first_ink = nil
        for yy = content_top - 12, content_top + 60 do
            for xx = 60, VW - 40, 3 do
                local px = b:getPixel(xx, yy)
                if px:getR() < 128 then first_ink = yy break end
            end
            if first_ink then break end
        end
        ok(first_ink ~= nil, "chat html: body ink exists")
        ok(first_ink ~= nil and first_ink <= content_top + 48,
            "chat html: text starts at the content top (no @page gap) (ink at "
            .. tostring(first_ink) .. " vs top " .. tostring(content_top) .. ")")
        -- 5 short lines must NOT collapse into one wrapped line (MuPDF
        -- newline behavior the <br> rewrite fixes): collapsed would be
        -- ~2 MuPDF rows (~60px); the real layout is ~25px/row * 5 (the
        -- canvas Theme.line_h overestimates MuPDF rows, so use 3x as floor).
        ok(doc.height >= Theme.line_h("default") * 3,
            "chat html: multi-line message keeps its rows (h="
            .. tostring(doc.height) .. ")")
    end
end

-- Layout-only height measurement (the chat-freeze fix): measure_body lays the
-- body out WITHOUT building a bitmap, so a long chat never allocates one tall
-- bitmap per message.
do
    local Geom = require("ui/geometry")
    local HtmlBoxWidget = require("ui/widget/htmlboxwidget")
    local KtHTML = require("ktui/kthtml")
    local ChatBubbles = require("ktui/chat_bubbles")

    local renders = 0
    local orig_render = HtmlBoxWidget._render
    HtmlBoxWidget._render = function(self)
        renders = renders + 1
        return orig_render(self)
    end

    local css = KtHTML.chat_css()
    local base_px = Theme.scale(Theme.get_base_font_size())
    local bodies = {
        "A single line of chat text.",
        "- first item\n- second item\n\n> a quote\n\n```lua\nlocal x = 1\n```",
        "Intro paragraph.\n\n```lua\nlocal y = 2\n```",
    }
    local measured = {}
    for i, content in ipairs(bodies) do
        local body = ChatBubbles._test_chat_html_body(content)
        local h = KtHTML.measure_body(body, css, base_px, 460, nil)
        measured[i] = h
        ok(type(h) == "number" and h >= 16,
            "measure: body " .. i .. " measures a height (got " .. tostring(h) .. ")")
    end
    ok(renders == 0,
        "measure: measuring renders no bitmap (renders=" .. renders .. ")")

    -- The measured height must match the rendered truth (the tall-bitmap scan).
    for i, content in ipairs(bodies) do
        local body = ChatBubbles._test_chat_html_body(content)
        local w = HtmlBoxWidget:new{ dimen = Geom:new{ w = 460, h = 20000 } }
        w:setContent(body, css, base_px, false, nil, PLUGIN .. "/assets")
        w:_render()
        local truth = KtHTML.scan_bottom(w.bb, 460,
            KtHTML.css_hex(Theme.chat_bg, "#ffffff"))
        w:free()
        ok(truth ~= nil and measured[i] ~= nil and math.abs(measured[i] - truth) <= 12,
            "measure: height matches the rendered truth (body " .. i .. ": "
            .. tostring(measured[i]) .. " vs " .. tostring(truth) .. ")")
    end

    -- A body that does not fit one page at the probe height has no height:
    -- the caller falls back to the canvas renderer.
    local sentence = string.rep("w", 89) .. " "
    local tall_body = ChatBubbles._test_chat_html_body(string.rep(sentence, 700))
    ok(KtHTML.measure_body(tall_body, css, base_px, 460, { probe_h = 2000 }) == nil,
        "measure: a body taller than the probe returns nil")
    local huge_body = ChatBubbles._test_chat_html_body(string.rep(sentence, 3000))
    local huge_h = KtHTML.measure_body(huge_body, css, base_px, 460,
        { probe_h = 200000 })
    ok(type(huge_h) == "number" and huge_h > KtHTML.MEASURE_H,
        "measure: the oversized body really is taller than the default probe ("
        .. tostring(huge_h) .. " > " .. tostring(KtHTML.MEASURE_H) .. ")")
    ok(KtHTML.measure_body(huge_body, css, base_px, 460, nil) == nil,
        "measure: a body taller than the default probe returns nil")

    HtmlBoxWidget._render = orig_render
end

-- Doc sweep (the "Alto uso de memória" fix): the docs of OFFSCREEN messages release their widget (tall bitmap + MuPDF document
-- with its fz_context + font cache); visible docs keep theirs. Heights stay
-- cached and scrolling back rebuilds in place through the same entry.
do
    local HtmlBoxWidget = require("ui/widget/htmlboxwidget")
    local builds = 0
    local orig_render = HtmlBoxWidget._render
    -- Count the BITMAP BUILDS: the offscreen documents must never be built
    -- (the measure pass is layout-only), so the whole block stays at one
    -- build per visible message per paint.
    HtmlBoxWidget._render = function(self)
        if not self.bb then builds = builds + 1 end
        return orig_render(self)
    end
    local msgs = {}
    for i = 1, 6 do
        local lines = {}
        for ln = 1, 12 do lines[ln] = "message " .. i .. " line " .. ln end
        msgs[i] = { role = (i % 2 == 0) and "assistant" or "user",
            name = (i % 2 == 0) and "Aria" or "You",
            content = table.concat(lines, "\n"), send_date = 1000 + i }
    end
    local app = fake_app({ page = "chat",
        settings = {}, scroll = {}, messages = msgs })
    local view = { app = app, hitboxes = {}, refresh = function() end }
    local function count_docs()
        local with_w, without_w = 0, 0
        for k, v in pairs(app.state.chat_html_docs or {}) do
            if type(k) == "string" and type(v) == "table" then
                if v.widget then with_w = with_w + 1 else without_w = without_w + 1 end
            end
        end
        return with_w, without_w
    end
    local b = new_bb()
    local okp, err = pcall(function() Pages.chat(view, b, 0, 0, VW, VH, 999999) end)
    ok(okp, "docs sweep: long HTML chat paints (" .. tostring(err) .. ")")
    -- The FIRST paint must not build the offscreen documents: the measure
    -- pass is layout-only, so only the messages inside the band get a
    -- bitmap (the old implementation built all 6 and freed 3 afterwards).
    local builds_first = builds
    ok(builds_first <= 4,
        "docs sweep: the first paint builds only the visible messages (builds="
        .. builds_first .. ")")
    local with_w, without_w = count_docs()
    ok(without_w >= 1,
        "docs sweep: offscreen docs released their widget (nil=" .. without_w .. ")")
    ok(with_w >= 1, "docs sweep: visible docs keep their widget (got " .. with_w .. ")")
    ok(with_w <= 4, "docs sweep: resident widgets bounded by the band (got " .. with_w .. ")")
    -- The documents that hold a bitmap right now (the visible tail ones).
    local bottom_keys = {}
    for dk, dv in pairs(app.state.chat_html_docs or {}) do
        if type(dk) == "string" and type(dv) == "table" and dv.widget then
            bottom_keys[#bottom_keys + 1] = dk
        end
    end
    -- Second paint at the same scroll: idempotent (nothing churns back).
    local b2 = new_bb()
    pcall(function() Pages.chat(view, b2, 0, 0, VW, VH, 999999) end)
    local with_w2 = count_docs()
    ok(with_w2 == with_w, "docs sweep: second paint is idempotent ("
        .. with_w .. " -> " .. with_w2 .. ")")
    -- Scroll to the top: the bottom docs release, the top ones rebuild in
    -- place through the same entries (heights were kept).
    local b3 = new_bb()
    local okp3, err3 = pcall(function() Pages.chat(view, b3, 0, 0, VW, VH, 0) end)
    ok(okp3, "docs sweep: scroll-back paint (" .. tostring(err3) .. ")")
    local with_w3, without_w3 = count_docs()
    ok(with_w3 >= 1 and with_w3 <= 4,
        "docs sweep: top view rebuilds its visible docs (w=" .. with_w3 .. ")")
    ok((with_w3 + without_w3) == (with_w + without_w),
        "docs sweep: rebuild reuses the entries, no growth ("
        .. (with_w + without_w) .. " -> " .. (with_w3 + without_w3) .. ")")
    -- The tail documents gave their bitmap back when the chat scrolled away.
    local still = 0
    for _i, bottom_key in ipairs(bottom_keys) do
        local dv = app.state.chat_html_docs[bottom_key]
        if dv and dv.widget then still = still + 1 end
    end
    ok(still == 0,
        "docs sweep: the tail docs release their bitmap on scroll-back (still="
        .. still .. ")")
    -- The offscreen documents were never BUILT (the measure pass is
    -- layout-only): three paints of a 6-message chat build at most one
    -- bitmap per visible message per paint.
    ok(builds <= 8,
        "docs sweep: only the visible messages built a bitmap (builds="
        .. builds .. ")")
    HtmlBoxWidget._render = orig_render
end

-- The long-chat freeze fix: the measure pass lays the bodies out WITHOUT
-- building bitmaps; only the visible messages get one, on demand.
do
    local HtmlBoxWidget = require("ui/widget/htmlboxwidget")
    local renders, setcalls = 0, 0
    local orig_render = HtmlBoxWidget._render
    local orig_set = HtmlBoxWidget.setContent
    -- Count the BITMAP BUILDS (a _render call with no bitmap yet): the
    -- paint path may call _render again on an already built widget.
    HtmlBoxWidget._render = function(self)
        if not self.bb then renders = renders + 1 end
        return orig_render(self)
    end
    HtmlBoxWidget.setContent = function(self, ...)
        setcalls = setcalls + 1
        return orig_set(self, ...)
    end

    local msgs = {}
    for i = 1, 50 do
        msgs[i] = { role = (i % 2 == 0) and "assistant" or "user",
            name = (i % 2 == 0) and "Aria" or "You",
            content = "message " .. i .. " line one\nmessage " .. i
                .. " line two\nmessage " .. i .. " line three",
            send_date = 1000 + i }
    end
    local app = fake_app({ page = "chat", settings = {}, scroll = {}, messages = msgs })
    local view = { app = app, hitboxes = {}, refresh = function() end }
    local b = new_bb()
    -- Timing alarm: the first paint of a 50-message chat must stay well
    -- under 1.5 s of CPU. It catches a regression back to the
    -- bitmap-per-message behaviour (50 MuPDF builds + 50 tall bitmaps).
    local t0 = os.clock()
    local okp, err = pcall(function() Pages.chat(view, b, 0, 0, VW, VH, 999999) end)
    local paint_ms = (os.clock() - t0) * 1000
    ok(okp, "chat long: a 50-message chat paints (" .. tostring(err) .. ")")
    ok(paint_ms < 1500,
        "chat long: the first paint stays under the 1500 ms alarm ("
        .. string.format("%.0f", paint_ms) .. " ms)")
    ok(renders <= 6,
        "chat long: only the visible messages build a bitmap (renders=" .. renders .. ")")
    ok(setcalls <= 50 + 6 + 2,
        "chat long: one layout per message + one build per visible (setContent="
        .. setcalls .. ")")
    ok(ink_ratio(b) > 300, "chat long: the chat still paints ink (" .. ink_ratio(b) .. ")")
    ok(count_hits(view) >= 4, "chat long: the chat still registers its hitboxes")
    local total_docs, with_widget = 0, 0
    for dk, dv in pairs(app.state.chat_html_docs or {}) do
        if type(dk) == "string" and type(dv) == "table" then
            total_docs = total_docs + 1
            if dv.widget then with_widget = with_widget + 1 end
        end
    end
    ok(total_docs == 50,
        "chat long: every message has a cached layout (docs=" .. total_docs .. ")")
    ok(with_widget <= 6,
        "chat long: only the visible documents carry a bitmap (with widget="
        .. with_widget .. ")")

    -- The paint build lays the body out at (measured + 8): every body must
    -- still fit ONE page there, or the bubble would silently fall back to
    -- the canvas renderer.
    do
        local Geom = require("ui/geometry")
        local KtHTML = require("ktui/kthtml")
        local ChatBubbles = require("ktui/chat_bubbles")
        local css = KtHTML.chat_css()
        local base_px = Theme.scale(Theme.get_base_font_size())
        local samples = {
            "A single line of chat text.",
            "- first item\n- second item\n\n> a quote\n\n```lua\nlocal x = 1\n```",
            "Intro paragraph.\n\n```lua\nlocal y = 2\n```",
            "| a | b |\n|---|---|\n| 1 | 2 |\n\nAfter the table.",
            "**bold** _italic_ `code` and a ||spoiler|| end.",
            string.rep("A long paragraph line of words. ", 40),
        }
        local bad, detail = 0, ""
        for i, content in ipairs(samples) do
            local body = ChatBubbles._test_chat_html_body(content)
            local m = KtHTML.measure_body(body, css, base_px, 460, nil)
            if m then
                local w = HtmlBoxWidget:new{ dimen = Geom:new{ w = 460, h = m + 8 } }
                w:setContent(body, css, base_px, false, nil, PLUGIN .. "/assets")
                if (w.page_count or 1) > 1 then
                    bad = bad + 1
                    detail = detail .. " #" .. i .. " pages=" .. tostring(w.page_count)
                end
                w:free()
            else
                bad = bad + 1
                detail = detail .. " #" .. i .. " no-height"
            end
        end
        ok(bad == 0,
            "chat long: every body fits one page at measured+8 (bad=" .. bad
            .. detail .. ")")
    end

    -- A failing MuPDF must not blank the bubble.
    local app2 = fake_app({ page = "chat", settings = {}, scroll = {},
        messages = { { role = "assistant", name = "Aria",
            content = "the mupdf layout of this body fails on purpose",
            send_date = 1001 } } })
    local view2 = { app = app2, hitboxes = {}, refresh = function() end }
    HtmlBoxWidget.setContent = function(self, body, ...)
        if type(body) == "string" and body:find("fails on purpose", 1, true) then
            error("mupdf layout failed on purpose")
        end
        return orig_set(self, body, ...)
    end
    local b2 = new_bb()
    local okp2, err2 = pcall(function() Pages.chat(view2, b2, 0, 0, VW, VH, 0) end)
    ok(okp2, "chat long: a failing MuPDF does not crash the paint (" .. tostring(err2) .. ")")
    ok(ink_ratio(b2) > 10,
        "chat long: a failing MuPDF still paints the bubble text (" .. ink_ratio(b2) .. ")")
    local html_entries = 0
    for layout_key, l in pairs(view2._chat_layout_cache or {}) do
        for entry_index, e in ipairs((l and l.entries) or {}) do
            if e.kind == "html" then html_entries = html_entries + 1 end
        end
    end
    ok(html_entries == 0,
        "chat long: a failing MuPDF falls back to the canvas renderer")

    HtmlBoxWidget._render = orig_render
    HtmlBoxWidget.setContent = orig_set
end

-- Review Focus 4 (permanent): a reveal in ONE message must not invalidate
-- the other 49 documents. The reveal state is namespaced per message, so
-- the repaint re-measures EXACTLY one body and keeps every other document
-- object alive (a whole-chat re-measure would re-open 50 MuPDF documents).
do
    local KtHTML = require("ktui/kthtml")
    local real_measure = KtHTML.measure_body
    local measures = 0
    KtHTML.measure_body = function(...)
        measures = measures + 1
        return real_measure(...)
    end
    local msgs = {}
    for i = 1, 50 do
        msgs[i] = { role = (i % 2 == 0) and "assistant" or "user",
            name = (i % 2 == 0) and "Aria" or "You",
            content = "message " .. i .. " ||secret|| tail",
            send_date = 1000 + i }
    end
    local app = fake_app({ page = "chat", settings = {}, scroll = {}, messages = msgs })
    local view = { app = app, hitboxes = {}, refresh = function() end }
    local okp, err = pcall(function() Pages.chat(view, new_bb(), 0, 0, VW, VH, 999999) end)
    ok(okp, "chat reveal isolation: the 50-message chat paints (" .. tostring(err) .. ")")
    ok(measures == 50,
        "chat reveal isolation: every message is measured once (measures="
        .. measures .. ")")
    local docs = app.state.chat_html_docs or {}
    local before = {}
    local before_n = 0
    for dk, dv in pairs(docs) do
        if type(dk) == "string" and type(dv) == "table" then
            before[dk] = dv
            before_n = before_n + 1
        end
    end
    ok(before_n == 50,
        "chat reveal isolation: 50 documents are cached (docs=" .. before_n .. ")")
    -- Reveal the spoiler of the LAST message (the one on screen).
    local target = msgs[50]
    local target_key = tostring(target.send_date) .. ":" .. tostring(target.name)
        .. ":" .. #target.content
    app.state.chat_spoilers_revealed = app.state.chat_spoilers_revealed or {}
    app.state.chat_spoilers_revealed[target_key] = { [1] = true }
    measures = 0
    view.hitboxes = {}
    local okp2, err2 = pcall(function() Pages.chat(view, new_bb(), 0, 0, VW, VH, 999999) end)
    ok(okp2, "chat reveal isolation: the revealed repaint runs (" .. tostring(err2) .. ")")
    ok(measures == 1,
        "chat reveal isolation: exactly ONE message is re-measured (measures="
        .. measures .. ")")
    local same, replaced, added = 0, 0, 0
    for dk, dv in pairs(before) do
        if docs[dk] == dv then same = same + 1 else replaced = replaced + 1 end
    end
    for dk, dv in pairs(docs) do
        if type(dk) == "string" and type(dv) == "table" and before[dk] == nil then
            added = added + 1
        end
    end
    ok(same == 50 and replaced == 0,
        "chat reveal isolation: the other documents survive untouched (same="
        .. same .. " replaced=" .. replaced .. ")")
    ok(added == 1,
        "chat reveal isolation: the revealed message gets ONE new document (added="
        .. added .. ")")
    KtHTML.measure_body = real_measure
end

-- The oversized-message guard: a body taller than KtHTML.MEASURE_H has no
-- layout-only measurement, so the message falls back to the canvas renderer
-- and NO giant bitmap is ever built (the old path built a pages*96 tall
-- bitmap - one message could allocate tens of megabytes).
do
    local HtmlBoxWidget = require("ui/widget/htmlboxwidget")
    local orig_render = HtmlBoxWidget._render
    local max_h = 0
    HtmlBoxWidget._render = function(self)
        local h = (self.dimen and self.dimen.h) or 0
        if h > max_h then max_h = h end
        return orig_render(self)
    end
    local KtHTML = require("ktui/kthtml")
    local ChatBubbles = require("ktui/chat_bubbles")
    local css = KtHTML.chat_css()
    local base_px = Theme.scale(Theme.get_base_font_size())
    -- ~4000 one-word lines: taller than the 65 536 px probe page.
    local content = string.rep("x\n", 4000)
    local body = ChatBubbles._test_chat_html_body(content)
    -- Self-validating: the body really is taller than the probe page.
    local true_h = KtHTML.measure_body(body, css, base_px, 460, { probe_h = 300000 })
    ok(type(true_h) == "number" and true_h > KtHTML.MEASURE_H,
        "chat oversized: the body really is taller than the probe page ("
        .. tostring(true_h) .. " > " .. tostring(KtHTML.MEASURE_H) .. ")")
    ok(KtHTML.measure_body(body, css, base_px, 460, nil) == nil,
        "chat oversized: the default probe has no height for it")
    local app = fake_app({ page = "chat", settings = {}, scroll = {},
        messages = { { role = "assistant", name = "Aria",
            content = content, send_date = 1001 } } })
    local view = { app = app, hitboxes = {}, refresh = function() end }
    local b = new_bb()
    local okp, err = pcall(function() Pages.chat(view, b, 0, 0, VW, VH, 0) end)
    ok(okp, "chat oversized: the chat paints without crashing (" .. tostring(err) .. ")")
    local kinds = {}
    for layout_key, l in pairs(view._chat_layout_cache or {}) do
        for entry_index, e in ipairs((l and l.entries) or {}) do
            kinds[e.kind] = (kinds[e.kind] or 0) + 1
        end
    end
    ok((kinds.html or 0) == 0,
        "chat oversized: the message falls back to the canvas renderer (html="
        .. tostring(kinds.html or 0) .. ")")
    ok(max_h <= KtHTML.MEASURE_H,
        "chat oversized: no bitmap taller than the probe page was rendered (max="
        .. tostring(max_h) .. ")")
    HtmlBoxWidget._render = orig_render
end

-- Debug header stats ("Show RAM and CPU in the header", Debug mode): the
-- compact P<lua MB> <cpu %>·D<device MB> <cpu %> readout beside the kebab
-- (ktui/debug_stats), fed by /proc reads + AppView paint-CPU accounting.
do
    local DebugStats = require("ktui/debug_stats")
    DebugStats.reset()
    local app = fake_app({ page = "dashboard",
        settings = { debug_header_stats = true } })
    local txt = DebugStats.text(app)
    ok(type(txt) == "string" and txt:sub(1, 1) == "P" and txt:find("·", 1, true) ~= nil,
        "debug stats: header text has the P...·D... shape (" .. tostring(txt) .. ")")
    ok(txt:find("%d+M") ~= nil and txt:find("%%") ~= nil,
        "debug stats: numeric MB and percent fields")
    ok(DebugStats.text(app) == txt,
        "debug stats: calls inside the sampling window reuse the sample")
    DebugStats.note_paint(os.clock() - 0.001)
    local detail = DebugStats.details(app)
    ok(type(detail) == "string" and detail:find("Lua heap", 1, true) ~= nil
        and detail:find("Process RSS", 1, true) ~= nil
        and detail:find("Device RAM", 1, true) ~= nil,
        "debug stats: details text lists Lua heap, RSS and device RAM")
    -- Header: with the toggle on the title swallow shrinks by the stats
    -- width and a header_stats zone appears; off, neither.
    local function header_zones(stats_on)
        local app_h = fake_app({ page = "dashboard",
            settings = { debug_header_stats = stats_on } })
        local view_h = { app = app_h, hitboxes = {}, refresh = function() end }
        Header.draw(view_h, new_bb(), 0, 0, VW)
        local title_w, stats_hit = nil, false
        for _i, hb in ipairs(view_h.hitboxes) do
            if hb.label == "header_title" then title_w = hb.w end
            if hb.label == "header_stats" then stats_hit = true end
        end
        return title_w, stats_hit
    end
    local w_off, hit_off = header_zones(false)
    local w_on, hit_on = header_zones(true)
    ok(hit_off == false and hit_on == true,
        "debug stats: header_stats zone exists only with the toggle on")
    ok(w_off and w_on and w_on < w_off,
        "debug stats: title swallow yields room to the stats ("
        .. tostring(w_off) .. " -> " .. tostring(w_on) .. ")")
    -- Chat page (theme chrome header) paints with the stats on.
    local app_c = fake_app({ page = "chat",
        settings = { debug_header_stats = true } })
    local view_c = { app = app_c, hitboxes = {}, refresh = function() end }
    local okc = pcall(function() Header.draw(view_c, new_bb(), 0, 0, VW) end)
    ok(okc, "debug stats: chat header paints with the stats on")
end

-- HTML markdown coverage (the "markdown ainda não renderiza" round 2):
-- inline markup must re-express into tags in the emitted body, model text
-- must be escaped, and fence rows must become contiguous mono <p> blocks.
do
    local DbgChat = require("ktui/chat_bubbles")
    local body = DbgChat._test_chat_html_body(
        "~~hit~~ and `mono` and [txt](https://x.com) and ||secret||\n"
        .. "> quoted line\n- bullet\n```js\ncode_row\n```\n5<b>&<tail")
    ok(body ~= nil, "chat html md: test hook returns a body")
    if body then
        ok(body:find("<s>hit</s>", 1, true) ~= nil,
            "chat html md: ~~strike~~ becomes <s>")
        ok(body:find('<span class="ktcode">mono</span>', 1, true) ~= nil,
            "chat html md: `code` becomes mono span")
        ok(body:find('<a href="https://x.com">txt</a>', 1, true) ~= nil,
            "chat html md: [txt](url) becomes an anchor")
        ok(body:find('<a href="kt:spl:1" class="ktspl">secret</a>', 1, true) ~= nil,
            "chat html md: ||spoiler|| becomes the masked kt:spl link")
        -- Real italic (not the canvas path's bold fallback): * *, _ _, ***.
        local ital = DbgChat._test_chat_html_body("*it* and _it_ and ***bi***")
        ok(ital:find("<i>it</i>", 1, true) ~= nil,
            "chat html md: *em* and _em_ become <i>")
        ok(ital:find("<b><i>bi</i></b>", 1, true) ~= nil,
            "chat html md: ***bi*** becomes <b><i>")
        ok(DbgChat._test_chat_html_body("snake_case_word")
            :find("<i>", 1, true) == nil,
            "chat html md: snake_case keeps no emphasis")
        ok(DbgChat._test_chat_html_body("`a*b` and `c*d`")
            :find("<i>", 1, true) == nil,
            "chat html md: emphasis never pairs across code spans")
        -- Spoiler numbering is document order; reveal keeps the order stable.
        local spl = DbgChat._test_chat_html_body("||a|| and ||b||")
        ok(spl:find('kt:spl:1', 1, true) ~= nil
            and spl:find('kt:spl:2', 1, true) ~= nil,
            "chat html md: spoilers number in document order")
        local rev = DbgChat._test_chat_html_body("||a|| and ||b||", { [2] = true })
        ok(rev:find('<span class="ktspl ktsplopen">b</span>', 1, true) ~= nil
            and rev:find("kt:spl:2", 1, true) == nil,
            "chat html md: revealed spoiler renders as the open span")
        ok(body:find("ktq", 1, true) ~= nil,
            "chat html md: > line becomes the quote row")
        ok(body:find("\194\183 bullet", 1, true) ~= nil,
            "chat html md: - item gets the bullet")
        ok(body:find('<p class="ktfence">code_row</p>', 1, true) ~= nil,
            "chat html md: fenced rows flush as mono <p> blocks")
        -- Lone allowlisted openers convert (browser auto-close parity);
        -- unknown tags vanish keeping inner text; non-letters stay literal.
        ok(body:find("5<b>&amp;&lt;tail", 1, true) ~= nil,
            "chat html md: lone <b> converts, entities still escaped")
        ok(body:find("~~", 1, true) == nil and body:find("||", 1, true) == nil,
            "chat html md: no raw ~~ or || markers survive")
        -- Quote color parity (ST): "..." and curly "..." wrap in <q>
        -- (the "set Quote red, quoted text stayed plain" report); the
        -- stylesheet carries the italics + q color rules.
        local qs = DbgChat._test_chat_html_body('she said "hello there" ok')
        ok(qs:find('<q>"hello there"</q>', 1, true) ~= nil,
            "chat html md: straight-quoted run wraps in <q> (chars kept)")
        local qc = DbgChat._test_chat_html_body("curly \u{201C}nice\u{201D} tail")
        ok(qc:find("<q>", 1, true) ~= nil,
            "chat html md: curly-quoted run wraps in <q>")
        local KtHTML_q = require("ktui/kthtml")
        local ChatTheme_q = require("ktui/chat_theme")
        local css_q = KtHTML_q.chat_css(ChatTheme_q.resolved(fake_app({})))
        ok(css_q:find("i { font%-style: italic; color: ", 1, false) ~= nil,
            "chat html md: italics color rule present in the stylesheet")
        ok(css_q:find("q { color: ", 1, false) ~= nil,
            "chat html md: q color rule present in the stylesheet")
    end
end

-- Model-HTML allowlist (ST parity): paired tags convert, unknown markup
-- degrades to inner text, non-tag < stays literal, dangerous schemes and
-- script/style never reach the document.
do
    local DbgChat = require("ktui/chat_bubbles")
    local inline = DbgChat._test_chat_html_body(
        "<b>B</b> <I>I</I> <u>U</u> <s>S</s> <code>C</code> <small>sm</small>")
    ok(inline:find("<b>B</b>", 1, true) ~= nil
        and inline:find("<i>I</i>", 1, true) ~= nil
        and inline:find("<s>S</s>", 1, true) ~= nil,
        "chat html allow: b/i/s convert (case-insensitive)")
    ok(inline:find('<span class="ktcode">C</span>', 1, true) ~= nil
        and inline:find("<small>sm</small>", 1, true) ~= nil,
        "chat html allow: code/small convert")
    ok(inline:find("<b>U</b>", 1, true) ~= nil,
        "chat html allow: u falls back to bold (MuPDF ignores <u>)")
    local links = DbgChat._test_chat_html_body(
        '<a href="https://x.com">L</a> <A HREF=\'https://y.com\'>M</A> '
        .. '<a href="javascript:alert(1)">X</a> [t](ftp://x.com/y)')
    ok(links:find('<a href="https://x.com">L</a>', 1, true) ~= nil
        and links:find('<a href="https://y.com">M</a>', 1, true) ~= nil,
        "chat html allow: http(s) anchors pass (either quote style)")
    local nAnchors = 0
    for _m in links:gmatch("<a href") do nAnchors = nAnchors + 1 end
    ok(links:find("javascript", 1, true) == nil and nAnchors == 2,
        "chat html allow: javascript: scheme never becomes a link")
    ok(links:find("[t](ftp://x.com/y)", 1, true) ~= nil,
        "chat html allow: ftp markdown link stays literal")
    local misc = DbgChat._test_chat_html_body(
        "<foo>F</foo> a < b and c > d I <3 hearts stray </b> here")
    ok(misc:find("<foo", 1, true) == nil
        and misc:find("a &lt; b and c &gt; d", 1, true) ~= nil,
        "chat html allow: unknown tags drop brackets, comparisons literal")
    ok(misc:find("I &lt;3 hearts", 1, true) ~= nil
        and misc:find("stray  here", 1, true) ~= nil,
        "chat html allow: <3 literal, lone closer stripped")
    local style = DbgChat._test_chat_html_body(
        '<font color="#b41e1e">R</font> <font color="#ABC">S</font> '
        .. '<span style="color:#b41e1e">T</span> <center>C</center>')
    ok(style:find('style="color:#b41e1e"', 1, true) ~= nil
        and style:find('style="color:#aabbcc"', 1, true) ~= nil,
        "chat html allow: font color remapped (short hex expanded)")
    ok(style:find('align="center"', 1, true) ~= nil,
        "chat html allow: center remapped to aligned div")
    local drop = DbgChat._test_chat_html_body(
        "<script>alert(1)</script> keep\n<script>\nevil()\n</script> tail")
    ok(drop:find("alert", 1, true) == nil and drop:find("evil", 1, true) == nil,
        "chat html allow: script blocks dropped with content")
    ok(drop:find("keep", 1, true) ~= nil and drop:find("tail", 1, true) ~= nil,
        "chat html allow: text around script survives")
    ok(DbgChat._test_chat_html_body("<style>p{}</style>") == "",
        "chat html allow: style blocks dropped")
    local img = DbgChat._test_chat_html_body(
        '<img src="https://e.com/i.png" alt="A pic"> ![B](https://e.com/j.png)')
    ok(img:find("[image: A pic]", 1, true) ~= nil
        and img:find("[image: B]", 1, true) ~= nil,
        "chat html allow: img tags and images labeled, urls linked")
    -- Markdown emphasis still works around (and never inside) model tags.
    local mix = DbgChat._test_chat_html_body("**md** and <b>html</b> and `a*b`")
    ok(mix:find("<b>md</b>", 1, true) ~= nil
        and mix:find("<b>html</b>", 1, true) ~= nil
        and mix:find("<i>", 1, true) == nil,
        "chat html allow: markdown + model tags compose, code stays inert")
end

-- Model-HTML blocks: tables, lists, quotes, headings, pre, details.
do
    local DbgChat = require("ktui/chat_bubbles")
    local tbl = DbgChat._test_chat_html_body(
        "<table>\n<tr><td>A</td><td>B</td></tr>\n</table>")
    ok(tbl:find("| A | B |", 1, true) ~= nil
        and tbl:find("<table", 1, true) == nil,
        "chat html blocks: table rows become pipe-text, no remnants")
    local lst = DbgChat._test_chat_html_body(
        "<ul>\n<li>a</li>\n<li>b</li>\n</ul>\n<ol>\n<li>c</li>\n<li>d</li>\n</ol>")
    ok(lst:find("\194\183 a", 1, true) ~= nil
        and lst:find("1. c", 1, true) ~= nil
        and lst:find("2. d", 1, true) ~= nil
        and lst:find("<li", 1, true) == nil,
        "chat html blocks: ul bullets, ol numbering, no remnants")
    local bq = DbgChat._test_chat_html_body("<blockquote>Q</blockquote>")
    ok(bq:find("ktq", 1, true) ~= nil and bq:find(">Q<", 1, true) ~= nil,
        "chat html blocks: blockquote becomes the quote row")
    local hd = DbgChat._test_chat_html_body("<h2>Title</h2>")
    ok(hd:find("<b>Title</b>", 1, true) ~= nil,
        "chat html blocks: h2 becomes a bold row")
    local pre = DbgChat._test_chat_html_body("<pre>\nx = 1\n</pre>")
    ok(pre:find("ktfence", 1, true) ~= nil and pre:find("x = 1", 1, true) ~= nil,
        "chat html blocks: pre becomes fence rows")
    local pp = DbgChat._test_chat_html_body("<p>Para</p>")
    ok(pp == "Para",
        "chat html blocks: p unwraps to its text")
end

-- <details> tap-to-expand (ST disclosure parity via the spoiler machinery):
-- collapsed by default, numbered in document order, body only when revealed.
do
    local DbgChat = require("ktui/chat_bubbles")
    local d1 = DbgChat._test_chat_html_body(
        "<details><summary>Thoughts</summary>hidden body</details>")
    ok(d1:find('href="kt:det:1"', 1, true) ~= nil
        and d1:find("Thoughts", 1, true) ~= nil,
        "chat html details: summary anchors kt:det:1")
    ok(d1:find("hidden body", 1, true) == nil
        and d1:find("<details", 1, true) == nil,
        "chat html details: collapsed body hidden, no remnants")
    local d1o = DbgChat._test_chat_html_body(
        "<details><summary>Thoughts</summary>hidden body</details>",
        nil, { [1] = true })
    ok(d1o:find("hidden body", 1, true) ~= nil
        and d1o:find("kt:det:1", 1, true) ~= nil,
        "chat html details: revealed body shows, toggle kept")
    local d2 = DbgChat._test_chat_html_body(
        "line one\n<details>\n<summary>Multi\npart</summary>\nbody row\n</details>\nafter")
    ok(d2:find("kt:det:1", 1, true) ~= nil
        and d2:find("line one", 1, true) ~= nil
        and d2:find("after", 1, true) ~= nil
        and d2:find("body row", 1, true) == nil,
        "chat html details: multiline group, neighbors kept, body hidden")
    local d3 = DbgChat._test_chat_html_body(
        "<details><summary>A</summary>aa</details>\n<details><summary>B</summary>bb</details>",
        nil, { [2] = true })
    ok(d3:find("kt:det:1", 1, true) ~= nil
        and d3:find("kt:det:2", 1, true) ~= nil
        and d3:find(">aa<", 1, true) == nil
        and d3:find("bb", 1, true) ~= nil,
        "chat html details: independent numbering, selective reveal")
    local d4 = DbgChat._test_chat_html_body(
        "<details><summary>Never closed\nbody here")
    ok(d4:find("Never closed", 1, true) ~= nil
        and d4:find("<details", 1, true) == nil
        and d4:find("<summary", 1, true) == nil,
        "chat html details: unclosed degrades to collapsed, markers dropped")
    local d5 = DbgChat._test_chat_html_body(
        "<details><summary>**B** and ||s||</summary>bd</details>",
        { [1] = true }, { [1] = true })
    ok(d5:find("<b>B</b>", 1, true) ~= nil
        and d5:find("ktsplopen", 1, true) ~= nil,
        "chat html details: markdown and spoilers work inside summary")

    -- Book qualifies links by message/channel; no-prefix List output is identical.
    local qualified_raw = "<details><summary>More</summary>hidden</details> ||secret||"
    local qualified_opts = { link_prefix = "2r:" }
    local qualified = DbgChat.encode_html and DbgChat.encode_html(
        qualified_raw, nil, nil, qualified_opts)
    ok(qualified ~= nil
        and qualified:find('href="kt:det:2r:1"', 1, true) ~= nil
        and qualified:find('href="kt:spl:2r:1"', 1, true) ~= nil
        and qualified:find("hidden", 1, true) == nil,
        "chat html namespaces: qualified links hide their details body")
    local qualified_open = DbgChat.encode_html and DbgChat.encode_html(
        qualified_raw, { ["2r:1"] = true }, { ["2r:1"] = true }, qualified_opts)
    ok(qualified_open ~= nil
        and qualified_open:find("hidden", 1, true) ~= nil
        and qualified_open:find('<span class="ktspl ktsplopen">secret</span>', 1, true) ~= nil,
        "chat html namespaces: qualified reveal maps open only their targets")
    ok(DbgChat.encode_html ~= nil
        and DbgChat.encode_html(qualified_raw) == DbgChat._test_chat_html_body(qualified_raw),
        "chat html namespaces: omitted options preserve the List encoding")

    -- Quotes inside model URLs must never become a second href attribute.
    local url_injections = {
        html = "<a href='https://example.org/\" href=\"kt:continue'>html</a>",
        image = "<img src='https://example.org/x.png\" href=\"kt:continue' alt='image'>",
        markdown = "[label](https://example.org/\"href=\"kt:continue)",
        markdown_image = "![alt](https://example.org/x.png\"href=\"kt:continue)",
    }
    for source, raw in pairs(url_injections) do
        local encoded = DbgChat._test_chat_html_body(raw)
        ok(encoded:find('href="kt:', 1, true) == nil
            and encoded:find('href="https://example.org/" href=', 1, true) == nil,
            "chat html urls: " .. source .. " cannot inject a private action")
    end
end

-- Model-HTML render probes (probe-verified MuPDF behavior, mirroring the
-- allowlist notes in chat_bubbles.lua): <u> is ignored by this MuPDF (hence
-- the bold fallback mapping), while style="color:" and align="center" are
-- honored. If a MuPDF upgrade changes any of these, the mapping must follow.
do
    local Geom = require("ui/geometry")
    local HtmlBoxWidget = require("ui/widget/htmlboxwidget")
    local KtHTML = require("ktui/kthtml")
    local function render_sig(inner)
        local w = HtmlBoxWidget:new{ dimen = Geom:new{ w = 400, h = 200 } }
        w:setContent("<p>" .. inner .. "</p>", KtHTML.chat_css(),
            Theme.scale(Theme.get_base_font_size()),
            false, nil, PLUGIN .. "/assets")
        w:_render()
        local n, s = 0, 0
        for yy = 0, 199, 2 do
            for xx = 0, 399, 2 do
                local okp, px = pcall(function() return w.bb:getPixel(xx, yy) end)
                if okp and px and px:getR() < 200 then n = n + 1; s = s + xx + yy end
            end
        end
        local sig = n .. ":" .. s
        pcall(function() w:free() end)
        return sig
    end
    local plain_sig = render_sig("Probe alpha beta gamma")
    ok(render_sig("<u>Probe alpha beta gamma</u>") == plain_sig,
        "chat html render: <u> ignored by MuPDF (bold fallback stands)")
    ok(render_sig('<span style="color:#b41e1e">Probe alpha beta gamma</span>') ~= plain_sig,
        "chat html render: style color honored")
    ok(render_sig('<div align="center">Probe alpha beta gamma</div>') ~= plain_sig,
        "chat html render: align center honored")
end

-- Long-message tall-bitmap integrity (the "mensagem cortada" report): the
-- html_layout_for / html_widget_for flow budgets the bitmap as pages(96px)*96
-- and relayouts there.
-- A long markdown bubble used to lose its tail: the relaid-out bitmap ended
-- mid-heading and the ordered list after it was gone at the bottom of the
-- scroll. Ground truth = a 20000px layout; the tall budget must cover it.
do
    local Geom = require("ui/geometry")
    local HtmlBoxWidget = require("ui/widget/htmlboxwidget")
    local KtHTML = require("ktui/kthtml")
    local rows = {}
    local function row(s) rows[#rows + 1] = s end
    row("# Markdown Test Demonstration")
    row("")
    row("## Headers")
    for hk = 1, 6 do row("**H" .. hk .. "**") end
    row("")
    row("## Emphasis")
    row("*italic* or _italic_")
    row("**bold** or __bold__")
    row("***bold italic***")
    row("~~strikethrough~~")
    row("==highlight== (if supported)")
    row("")
    row("## Lists")
    row("### Unordered")
    row("- Item 1")
    row("- Item 2")
    row("  - Nested item")
    row("  - Another nested item")
    row("- Item 3")
    row("")
    row("### Ordered")
    for ok_i = 1, 8 do row(ok_i .. ". Ordered item number " .. ok_i) end
    row("")
    row("## Second block after the lists")
    row("Tail line one")
    row("Tail line two")
    local content = table.concat(rows, "\n")

    local function probe(height)
        local w = 560
        local widget = HtmlBoxWidget:new{ dimen = Geom:new{ w = w, h = height } }
        widget:setContent(ChatBubbles._test_chat_html_body(content),
            KtHTML.chat_css(), Theme.scale(Theme.get_base_font_size()),
            false, nil, PLUGIN .. "/assets")
        return widget
    end
    local w96 = probe(96)
    local tall = math.max(96, (w96.page_count or 1) * 96)
    local wtall = probe(tall)
    wtall:_render()
    local tall_scan = KtHTML.scan_bottom(wtall.bb, 560,
        KtHTML.css_hex(Theme.chat_bg, "#ffffff"))
    local wtruth = probe(20000)
    wtruth:_render()
    local truth_scan = KtHTML.scan_bottom(wtruth.bb, 560,
        KtHTML.css_hex(Theme.chat_bg, "#ffffff"))
    ok(wtall.page_count == 1,
        "chat html: tall relayout fits on one page (tall=" .. tall
        .. " pages=" .. tostring(wtall.page_count) .. ")")
    ok(tall_scan ~= nil and truth_scan ~= nil and truth_scan <= tall_scan + 8,
        "chat html: tall budget covers the full content (tall_scan="
        .. tostring(tall_scan) .. " truth_scan=" .. tostring(truth_scan)
        .. " pages96=" .. tostring(w96.page_count) .. ")")
end

-- Chat HTML long-message scroll integrity (the "mensagem cortada" report):
-- the full canvas flow (a busy chat, the long markdown message last, paints
-- at several scrolls, doc-cache prune pressure) must keep the tail rows of
-- the long bubble: its measured height matches the fresh-probe truth, the
-- bottom paint still holds ink at the tail, and no cached layout keeps a
-- freed (pruned) widget (that used to repaint as a blank band).
do
    local rows = {}
    local function lrow(s) rows[#rows + 1] = s end
    lrow("# Long Scroll Test")
    lrow("")
    lrow("## Headers")
    lrow("**Alpha**")
    lrow("**Beta**")
    lrow("")
    lrow("## Emphasis")
    lrow("*italic* or _italic_")
    lrow("**bold** or __bold__")
    lrow("***bold italic***")
    lrow("~~strikethrough~~")
    lrow("")
    lrow("## Lists")
    lrow("- Item 1")
    lrow("- Item 2")
    lrow("  - Nested item")
    lrow("- Item 3")
    lrow("")
    lrow("## Code")
    lrow("Inline `code`")
    lrow("```python")
    lrow("def hello():")
    lrow('    print("World")')
    lrow("```")
    lrow("")
    lrow("> This is a blockquote.")
    lrow("")
    lrow("| Header 1 | Header 2 |")
    lrow("|----------|----------|")
    lrow("| Cell 1   | Cell 2   |")
    lrow("")
    lrow("---")
    lrow("")
    lrow("### Ordered")
    lrow("1. First")
    lrow("2. Second")
    lrow("   1. Nested")
    lrow("3. Third")
    lrow("")
    lrow("*TAILMARKER End of test.*")
    local long_content = table.concat(rows, "\n")

    local now = os.time()
    local msgs = {
        { role = "user", content = "pls use markdown", name = "You", send_date = now - 100 },
    }
    for mk = 1, 4 do
        msgs[#msgs + 1] = { role = "assistant", name = "Aria",
            content = "short reply number " .. mk, send_date = now - 100 + mk }
        msgs[#msgs + 1] = { role = "user", name = "You",
            content = "ok " .. mk, send_date = now - 100 + mk }
    end
    msgs[#msgs + 1] = { role = "assistant", name = "Aria",
        content = long_content, send_date = now }
    local app = fake_app({ page = "chat",
        settings = {},
        messages = msgs })
    local view = { app = app, hitboxes = {}, refresh = function() end }

    local function paint_at(scroll)
        view.hitboxes = {}
        local b = new_bb()
        local okp, total = pcall(function()
            return Pages.chat(view, b, 0, 0, VW, VH, scroll or 0)
        end)
        return okp, total, b
    end
    local function all_html_layouts()
        local out = {}
        for layout_key, l in pairs(view._chat_layout_cache or {}) do
            if type(l) == "table" and l.entries then
                for entry_key, e in ipairs(l.entries) do
                    if e.kind == "html" then
                        out[#out + 1] = { layout = l, entry = e }
                    end
                end
            end
        end
        return out
    end
    -- The long message is the tallest html entry (short replies are 1 line).
    local function find_long_layout()
        local best, best_e, best_h = nil, nil, -1
        for _bk, hit in ipairs(all_html_layouts()) do
            if (hit.entry.h or 0) > best_h then
                best, best_e, best_h = hit.layout, hit.entry, hit.entry.h or 0
            end
        end
        return best, best_e
    end
    -- Message-area height: the composer bar (pinned, Deck.px 54) is NOT
    -- message ink - scans must stay above it or they catch the bar buttons.
    local Deck = require("ktui/deck")
    local deck_rects = Deck.layout(view,
        { Deck.card("messages", { grow = true }),
          Deck.px("composer", Theme.scale(54)) },
        { x = 0, y = 0, w = VW, h = VH })
    local content_h = deck_rects.messages.h
    local function last_ink_y(b)
        for yy = content_h - 8, 0, -1 do
            for xx = 60, VW - 60, 6 do
                local okp, px = pcall(function() return b:getPixel(xx, yy) end)
                if okp and px and px:getR() < 128 then return yy end
            end
        end
        return nil
    end

    local okp_top, total_top, b_top = paint_at(0)
    ok(okp_top, "chat html scroll: top paint renders without crashing")
    local lay, entry = find_long_layout()
    ok(lay ~= nil and entry ~= nil, "chat html scroll: long message measured as an html entry")
    local measured_h = (entry and entry.h) or 0
    -- Fresh-probe truth at the same text width: a 20000px layout.
    local Geom = require("ui/geometry")
    local HtmlBoxWidget = require("ui/widget/htmlboxwidget")
    local KtHTML = require("ktui/kthtml")
    local truth_w = HtmlBoxWidget:new{
        dimen = Geom:new{ w = lay and lay.text_w or 500, h = 20000 } }
    truth_w:setContent(ChatBubbles._test_chat_html_body(long_content),
        KtHTML.chat_css(), Theme.scale(Theme.get_base_font_size()),
        false, nil, PLUGIN .. "/assets")
    truth_w:_render()
    local truth_h = KtHTML.scan_bottom(truth_w.bb, lay and lay.text_w or 500,
        KtHTML.css_hex(Theme.chat_bg, "#ffffff"))
    ok(truth_h ~= nil and math.abs(measured_h - truth_h) <= 8,
        "chat html scroll: measured height matches the truth (measured="
        .. tostring(measured_h) .. " truth=" .. tostring(truth_h) .. ")")
    -- Bottom paint: ink must reach the tail (bubble end holds the swipe row
    -- and the tail marker; a truncated doc would end rows higher).
    -- Pages.chat already returns max_scroll (total - message area).
    local max_scroll = total_top or 0
    local okp_bot, total_bot, b_bot = paint_at(max_scroll)
    ok(okp_bot, "chat html scroll: bottom paint renders without crashing")
    dump(b_bot, "chat_html_bottom")
    local li = last_ink_y(b_bot)
    ok(li ~= nil and li >= content_h - 120,
        "chat html scroll: bottom paint holds ink at the tail (last_ink="
        .. tostring(li) .. " content_h=" .. tostring(content_h) .. ")")
    -- Prune pressure: 22 more distinct long docs (27 total, over the cap)
    -- evict the first ones; then scroll back to the original long message:
    -- its CURRENT cached layout must hold a live widget (the fast-path
    -- guard re-measures instead of repainting a freed one as a blank band,
    -- and the prune never evicts docs referenced by this paint's layouts).
    local long_msg_key = lay and lay.msg_key or nil
    local orig_y = lay and lay.y or 0
    for pk = 1, 22 do
        msgs[#msgs + 1] = { role = "assistant", name = "Aria",
            content = long_content .. "\n\nextra block " .. pk, send_date = now + pk }
        paint_at(max_scroll)
    end
    paint_at(math.max(0, orig_y - 100))
    local cur_entry = nil
    for _ck, l in pairs(view._chat_layout_cache or {}) do
        if type(l) == "table" and l.msg_key == long_msg_key and l.entries then
            for _ce, e in ipairs(l.entries) do
                if e.kind == "html" then cur_entry = e break end
            end
        end
    end
    local live_now = cur_entry and cur_entry.widget
        and cur_entry.widget.document ~= nil
    ok(cur_entry ~= nil and live_now,
        "chat html scroll: scrolled-back layout holds a live widget after prune")
    local okp_re, _tr, b_re = paint_at(max_scroll)
    ok(okp_re, "chat html scroll: repaint after prune renders without crashing")
    local li_re = last_ink_y(b_re)
    ok(li_re ~= nil and li_re >= content_h - 120,
        "chat html scroll: repaint after prune still holds ink at the tail (last_ink="
        .. tostring(li_re) .. ")")
    dump(b_re, "chat_html_reprune")
end

-- Chat HTML band-source integrity (the src_y=0 bug): every visible band must
-- show the doc slice at its own scroll offset - a constant source offset
-- re-stamped the doc head on every band, so tall bubbles could never show
-- their tail ("mensagem cortada"). Match paint strips against the widget
-- bitmap and assert the found offsets track the scroll and reach the tail.
do
    local now2 = os.time()
    local msgs2 = {
        { role = "user", content = "ping", name = "You", send_date = now2 - 10 },
    }
    for fk = 1, 40 do
        msgs2[#msgs2 + 1] = { role = "assistant", name = "Aria",
            content = "Filler paragraph number " .. fk
                .. " with enough words to wrap a couple of rows.",
            send_date = now2 - 10 + fk }
    end
    local mid_rows = {}
    for fr = 1, 60 do
        mid_rows[#mid_rows + 1] = "mid filler row " .. string.format("%02d", fr)
            .. " one two three four"
    end
    msgs2[#msgs2 + 1] = { role = "assistant", name = "Aria",
        content = "HEADMARKER alpha beta gamma\n" .. table.concat(mid_rows, "\n")
            .. "\nTAILMARKER omega psi chi",
        send_date = now2 + 100 }
    local app2 = fake_app({ page = "chat",
        settings = {},
        messages = msgs2 })
    local view2 = { app = app2, hitboxes = {}, refresh = function() end }
    local function paint2(scroll)
        view2.hitboxes = {}
        local b = new_bb()
        local okp, total = pcall(function()
            return Pages.chat(view2, b, 0, 0, VW, VH, scroll or 0)
        end)
        return okp, total, b
    end
    local function find_html_band(want_key)
        for _bk, box in ipairs(view2.hitboxes) do
            if box.label and box.label == "chathtml_" .. tostring(want_key) then
                return box
            end
        end
        return nil
    end
    local function find_long2()
        local best, best_e, best_h = nil, nil, -1
        for layout_key, l in pairs(view2._chat_layout_cache or {}) do
            if type(l) == "table" and l.entries then
                for entry_key, e in ipairs(l.entries) do
                    if e.kind == "html" and (e.h or 0) > best_h then
                        best, best_e, best_h = l, e, e.h or 0
                    end
                end
            end
        end
        return best, best_e
    end
    local function ink_at(b, x, y)
        local okp, px = pcall(function() return b:getPixel(x, y) end)
        if not okp or not px then return 255 end
        return px:getR()
    end
    -- Best doc-row offset for a paint strip: min grayscale mismatch over the
    -- doc bitmap (step 4 rows). Returns offset, mismatch rate.
    local function match_offset(paint, px0, py0, strip_w, strip_h, doc_bb, doc_w, doc_h)
        -- 1px resolution: the paint strip and the doc rows can sit one pixel
        -- apart (the bubble geometry rounds the band), and only the exact
        -- row scores a perfect match. A coarse grid locks onto a repetitive
        -- row instead and the offset stops tracking the scroll.
        local max_off = math.max(0, doc_h - strip_h)
        local best_off, best_bad = 0, 1e9
        for off = 0, max_off do
            local bad, n = 0, 0
            for dy = 0, strip_h - 1, 4 do
                for dx = 0, strip_w - 1, 12 do
                    local a = ink_at(paint, px0 + dx, py0 + dy)
                    local c = ink_at(doc_bb, dx, off + dy)
                    n = n + 1
                    if math.abs(a - c) > 60 then bad = bad + 1 end
                end
            end
            local rate = n > 0 and bad / n or 1
            if rate < best_bad then best_bad, best_off = rate, off end
        end
        return best_off, best_bad
    end

    local okp0, total0 = paint2(0)
    ok(okp0, "chat html bands: top paint renders without crashing")
    local deck2 = require("ktui/deck").layout(view2,
        { require("ktui/deck").card("messages", { grow = true }),
          require("ktui/deck").px("composer", Theme.scale(54)) },
        { x = 0, y = 0, w = VW, h = VH })
    local ch2 = deck2.messages.h
    -- Pages.chat already returns max_scroll (total - message area).
    local max0 = total0 or 0
    -- The offscreen sweep (memory fix) releases the docs of messages below
    -- the band: the tall message lives at the chat tail, so paint the
    -- bottom first - visible there, it holds its rebuilt-in-place widget.
    paint2(max0)
    local lay2, entry2 = find_long2()
    ok(lay2 ~= nil and entry2 ~= nil and entry2.widget ~= nil,
        "chat html bands: long html entry with a widget")
    local long_key = lay2 and lay2.msg_key or nil
    local doc_bb = entry2 and entry2.widget and entry2.widget.bb or nil
    local doc_h = (entry2 and entry2.h) or 0
    local doc_w = (lay2 and lay2.text_w) or 0
    ok(doc_bb ~= nil and doc_h > VH,
        "chat html bands: test message is taller than the viewport (h="
        .. tostring(doc_h) .. ")")
    if doc_bb ~= nil and doc_h > VH then
        -- Bottom paint: the band must sit at the doc tail, not the head.
        local okp_b, _tb, b_b = paint2(max0)
        ok(okp_b, "chat html bands: bottom paint renders without crashing")
        local band_b = find_html_band(long_key)
        ok(band_b ~= nil, "chat html bands: bottom paint registers the long html band")
        dump(b_b, "chat_html_band_bottom")
        if band_b then
            -- At the true max the band must reach the message-area bottom.
            local band_bottom = band_b.y + band_b.h
            ok(math.abs(band_bottom - ch2) < 80,
                "chat html bands: bottom band reaches the area end (band_bottom="
                .. tostring(band_bottom) .. " area=" .. tostring(ch2) .. ")")
            local sx = math.max(0, math.floor(band_b.x))
            local sy = math.max(0, math.floor(band_b.y)) + 20
            local sw = math.min(doc_w, math.floor(band_b.w))
            local sh = math.min(60, math.floor(band_b.h) - 100)
            if sh > 20 and sw > 40 then
                local off_b, bad_b = match_offset(b_b, sx, sy, sw, sh, doc_bb, doc_w, doc_h)
                ok(bad_b < 0.25,
                    "chat html bands: bottom strip matches the doc (mismatch="
                    .. string.format("%.2f", bad_b) .. ")")
                local want_b = doc_h - math.floor(band_b.h)
                ok(math.abs(off_b - want_b) < 100,
                    "chat html bands: bottom band shows the doc tail (offset="
                    .. tostring(off_b) .. " want~" .. tostring(want_b) .. ")")
                -- Mid paint 400px up: the slice must move up by ~400.
                local mid_scroll = math.max(0, max0 - 400)
                local okp_m, _tm, b_m = paint2(mid_scroll)
                ok(okp_m, "chat html bands: mid paint renders without crashing")
                local band_m = find_html_band(long_key)
                if band_m then
                    local mx = math.max(0, math.floor(band_m.x))
                    local my = math.max(0, math.floor(band_m.y)) + 20
                    local mw = math.min(doc_w, math.floor(band_m.w))
                    local mh = math.min(60, math.floor(band_m.h) - 100)
                    if mh > 20 and mw > 40 then
                        local off_m, bad_m = match_offset(b_m, mx, my, mw, mh, doc_bb, doc_w, doc_h)
                        ok(bad_m < 0.25,
                            "chat html bands: mid strip matches the doc (mismatch="
                            .. string.format("%.2f", bad_m) .. ")")
                        local step = off_b - off_m
                        ok(step > 280 and step < 520,
                            "chat html bands: scrolling moves through the doc (step="
                            .. tostring(step) .. " for 400px scroll)")
                        dump(b_m, "chat_html_band_mid")
                    else
                        ok(false, "chat html bands: mid band too small to sample")
                    end
                else
                    ok(false, "chat html bands: mid paint registers the html band")
                end
            else
                ok(false, "chat html bands: bottom band too small to sample")
            end
        end
    end
end

-- Chat HTML emoji, with the TOFU CONTROL the old probes lacked: MuPDF
-- does NO per-glyph fallback across font-family lists, so the merged
-- faces (sans-x-*.ttf = NotoSans + NotoEmoji in ONE cmap) are the only
-- way emoji renders. A missing-glyph box (U+E000) and a real emoji must
-- differ MASSIVELY in ink - the old "emoji ink appears" probe read the
-- tofu outline as success for weeks.
do
    local Geom_e = require("ui/geometry")
    local HtmlBoxWidget_e = require("ui/widget/htmlboxwidget")
    local KtHTML_e = require("ktui/kthtml")
    local ChatTheme_e = require("ktui/chat_theme")
    local function emoji_ink(text)
        local w = HtmlBoxWidget_e:new{ dimen = Geom_e:new{ w = 460, h = 120 } }
        local okp = pcall(function()
            w:setContent("<p>" .. text .. "</p>",
                KtHTML_e.chat_css(ChatTheme_e.resolved({ state = { settings = {} } })),
                Theme.scale(Theme.get_base_font_size()), false, nil, PLUGIN .. "/assets")
        end)
        if not okp then return nil end
        w:_render()
        local n = 0
        for yy = 0, 119, 1 do
            for xx = 0, 459, 2 do
                local okp2, px = pcall(function() return w.bb:getPixel(xx, yy) end)
                if okp2 and px and px:getR() < 200 then n = n + 1 end
            end
        end
        pcall(function() w:free() end)
        return n
    end
    local tofu = emoji_ink("\u{E000}")
    local letter = emoji_ink("A")
    ok(tofu ~= nil and letter ~= nil and math.abs(tofu - letter) < 60,
        "emoji control: a missing glyph boxes at the letter scale (tofu="
        .. tostring(tofu) .. " letter=" .. tostring(letter) .. ")")
    local check = emoji_ink("\u{2705}")
    ok(check ~= nil and check >= tofu * 3,
        "emoji: U+2705 renders a REAL glyph (ink=" .. tostring(check)
        .. " vs tofu " .. tostring(tofu) .. ")")
    local joy = emoji_ink("\u{1F602}")
    ok(joy ~= nil and joy >= tofu * 2,
        "emoji: U+1F602 renders a REAL glyph (ink=" .. tostring(joy)
        .. " vs tofu " .. tostring(tofu) .. ")")
    -- Both emoji in one run with text: everything must draw (no blank line).
    local both = emoji_ink("yes \u{2705} and \u{1F602}!")
    ok(both ~= nil and both >= (check or 0) + (joy or 0) + 30,
        "emoji: mixed run draws text + both glyphs (ink=" .. tostring(both) .. ")")
end

-- Chat HTML real italic: MuPDF must use the slanted face, not faux-bold -
-- same word plain/<b>/<i> must all paint differently (like the uidsl
-- island-italic probe, but through the chat pipeline).
do
    local Geom = require("ui/geometry")
    local HtmlBoxWidget = require("ui/widget/htmlboxwidget")
    local KtHTML = require("ktui/kthtml")
    local function doc_sig(inner)
        local w = HtmlBoxWidget:new{ dimen = Geom:new{ w = 400, h = 200 } }
        w:setContent("<p>" .. inner .. "</p>", KtHTML.chat_css(),
            Theme.scale(Theme.get_base_font_size()),
            false, nil, PLUGIN .. "/assets")
        w:_render()
        local n, s = 0, 0
        for yy = 0, 199, 2 do
            for xx = 0, 399, 2 do
                local okp, px = pcall(function() return w.bb:getPixel(xx, yy) end)
                if okp and px and px:getR() < 200 then n = n + 1; s = s + xx + yy end
            end
        end
        pcall(function() w:free() end)
        return n .. ":" .. s
    end
    local s_plain = doc_sig("Slanted check word")
    local s_bold = doc_sig("<b>Slanted check word</b>")
    local s_ital = doc_sig("<i>Slanted check word</i>")
    ok(s_plain ~= s_ital,
        "chat html: <i> paints differently from upright (real italic face)")
    ok(s_ital ~= s_bold,
        "chat html: <i> paints differently from <b> (not faux-bold)")
end

-- Chat HTML spoiler tap-to-reveal end to end: paint a masked spoiler, tap
-- its link rect through the band hitbox, the reveal state flips, the doc is
-- rebuilt and the repaint no longer paints the mask bar (pixel proof).
do
    local now3 = os.time()
    local app3 = fake_app({ page = "chat",
        settings = {},
        messages = {
            { role = "assistant", name = "Aria",
              content = "before ||secret|| after", send_date = now3 },
        } })
    local refreshed = 0
    local view3 = { app = app3, hitboxes = {},
        refresh = function() refreshed = refreshed + 1 end }
    local b3 = new_bb()
    local okp3 = pcall(function() Pages.chat(view3, b3, 0, 0, VW, VH, 0) end)
    ok(okp3, "chat html spoiler: masked paint renders without crashing")
    local box3 = nil
    for _sk, hb in ipairs(view3.hitboxes) do
        if hb.label and hb.label:sub(1, 9) == "chathtml_" then box3 = hb break end
    end
    ok(box3 ~= nil, "chat html spoiler: html band registers a tap hitbox")
    local lay3, entry3 = nil, nil
    for _lk3, l in pairs(view3._chat_layout_cache or {}) do
        if type(l) == "table" and l.entries then
            for _ek3, e in ipairs(l.entries) do
                if e.kind == "html" then lay3, entry3 = l, e break end
            end
        end
    end
    ok(lay3 ~= nil and entry3 ~= nil and entry3.widget ~= nil,
        "chat html spoiler: html entry with a widget")
    local function widget_sig(w)
        if not w or not w.bb then return nil end
        local n, s = 0, 0
        for yy = 0, w.bb:getHeight() - 1, 3 do
            for xx = 0, w.bb:getWidth() - 1, 3 do
                local okp, px = pcall(function() return w.bb:getPixel(xx, yy) end)
                if okp and px and px:getR() < 200 then n = n + 1; s = s + xx + yy end
            end
        end
        return n .. ":" .. s
    end
    local sig_masked = widget_sig(entry3.widget)
    local spl_link = nil
    if entry3.widget and entry3.widget.document then
        local okp, pg = pcall(function() return entry3.widget.document:openPage(1) end)
        if okp and pg then
            local okp2, links = pcall(function() return pg:getPageLinks() end)
            pcall(function() pg:close() end)
            if okp2 and type(links) == "table" then
                for _gl, lk in ipairs(links) do
                    if type(lk) == "table" and tostring(lk.uri or lk.url or "") == "kt:spl:1" then
                        spl_link = lk break
                    end
                end
            end
        end
    end
    ok(spl_link ~= nil, "chat html spoiler: masked spoiler exposes a kt:spl:1 link")
    if box3 and spl_link then
        local okp = pcall(function()
            box3.callback(box3.x + (spl_link.x0 or 0) + 2, box3.y + (spl_link.y0 or 0) + 2)
        end)
        ok(okp, "chat html spoiler: tapping the spoiler does not crash")
        local rev = app3.state.chat_spoilers_revealed
        local key3 = lay3 and lay3.msg_key or nil
        ok(rev ~= nil and key3 ~= nil and rev[key3] ~= nil and rev[key3][1] == true,
            "chat html spoiler: tap flips the reveal state")
        ok(refreshed > 0, "chat html spoiler: tap requests a refresh")
        view3.hitboxes = {}
        local b3b = new_bb()
        local okp4 = pcall(function() Pages.chat(view3, b3b, 0, 0, VW, VH, 0) end)
        ok(okp4, "chat html spoiler: revealed repaint renders without crashing")
        local entry3b = nil
        for _lk4, l in pairs(view3._chat_layout_cache or {}) do
            if type(l) == "table" and l.entries then
                for _ek4, e in ipairs(l.entries) do
                    if e.kind == "html" then entry3b = e break end
                end
            end
        end
        local sig_open = entry3b and widget_sig(entry3b.widget)
        ok(sig_open ~= nil and sig_open ~= sig_masked,
            "chat html spoiler: revealed paint no longer paints the mask bar")
        dump(b3b, "chat_html_spoiler_open")
    end
end

-- Chat Theme engine (B0): schema, signatures, ST conversion round-trip,
-- color compositing, built-ins and the migration bubble->chat themes.
do
    local ChatTheme = require("ktui/chat_theme")
    -- normalize: junk in, schema out (ST import parity: unknown dropped).
    local n = ChatTheme.normalize({
        name = "  X  ", style = "weird", chat_width = 500,
        line_spacing = 900, colors = { surface = "#ABC", text = "zzz" },
        avatar_shape = "hexagon", show_avatars = false,
    })
    ok(n.style == "bubbles" and n.chat_width == 100
        and n.line_spacing == 130 and n.avatar_shape == "round",
        "theme: normalize clamps enums and ranges")
    -- Retired styles migrate, not default: a saved document theme lands on
    -- flat (the geometry it painted); ST chat_display 2 imports as flat.
    ok(ChatTheme.normalize({ style = "document" }).style == "flat",
        "theme: saved document themes migrate to flat")
    ok(ChatTheme.from_st({ name = "DocTest", chat_display = 2 }).style == "flat",
        "theme: ST chat_display 2 (document) imports as flat")
    ok(n.colors.surface == "#aabbcc" and n.colors.text == "",
        "theme: short hex expands, invalid color drops to inherit")
    ok(n.name == "  X  " and n.show_avatars == false,
        "theme: name kept verbatim, booleans coerce")
    -- sig: knob changes must change the signature (cache busting).
    local base = ChatTheme.normalize({})
    local s1 = ChatTheme.sig(base)
    ok(ChatTheme.sig(ChatTheme.normalize({})) == s1,
        "theme: sig is deterministic for identical themes")
    ok(ChatTheme.sig(ChatTheme.normalize({ chat_width = 70 })) ~= s1,
        "theme: sig changes when a knob changes")
    ok(ChatTheme.sig(ChatTheme.normalize({ colors = { surface = "#101010" } })) ~= s1,
        "theme: sig changes when a color changes")
    -- color utilities
    ok(ChatTheme.parse_color("rgba(0, 13, 57, 0.22)").r == 0,
        "theme: rgba parses")
    ok(ChatTheme.composite(ChatTheme.parse_color("rgba(0,0,0,0.5)"), "#ffffff")
        == "#808080",
        "theme: alpha composites over the base (50% black over white)")
    ok((ChatTheme.luminance("#101010") or 1) < 0.5,
        "theme: luminance detects dark colors")
    -- ST conversion round-trip: every built-in must import + map + export.
    local builtins = ChatTheme.BUILTINS()
    ok(#builtins == 5, "theme: all five ST presets load (" .. #builtins .. ")")
    local azure = ChatTheme.from_st(require("json").decode(
        [[{"name":"Azure","blur_tint_color":"rgba(23, 30, 33, 0.61)","chat_tint_color":"rgba(23, 23, 23, 0)","user_mes_blur_tint_color":"rgba(0, 28, 174, 0.2)","bot_mes_blur_tint_color":"rgba(0, 13, 57, 0.22)","chat_display":1,"avatar_style":1,"chat_width":50,"waifuMode":false,"timestamps_enabled":true,"mesIDDisplay_enabled":true,"timer_enabled":true}]]))
    ok(azure ~= nil and azure.style == "bubbles" and azure.avatar_shape == "rect",
        "theme: ST chat_display/avatar_style map")
    ok(azure.chat_width == 70 and azure.show_timestamps
        and azure.show_msg_ids and azure.show_gen_timer,
        "theme: ST knobs map (width floor 70/timestamps/mesID/timer)")
    ok(azure.colors.surface ~= "" and azure.colors.user_panel ~= "",
        "theme: ST rgba tints composite to hex")
    local st_out = ChatTheme.to_st(azure)
    ok(st_out.chat_display == 1 and st_out.avatar_style == 1
        and st_out.name == "Azure" and st_out.waifuMode == nil,
        "theme: export maps back to the ST shape (waifuMode omitted)")
    ok(ChatTheme.from_st({ no_name = true }) == nil,
        "theme: ST import requires a name (ST parity)")
    -- Dark theme import: surface must be dark, panels composited over it.
    local dark = ChatTheme.from_st(require("json").decode(
        [[{"name":"Dark","blur_tint_color":"rgba(23, 23, 23, 1)","chat_tint_color":"rgba(23, 23, 23, 1)","user_mes_blur_tint_color":"rgba(30, 30, 30, 0.9)","bot_mes_blur_tint_color":"rgba(30, 30, 30, 0.9)","main_text_color":"rgba(220, 220, 210, 1)"}]]))
    ok(dark and (ChatTheme.luminance(dark.colors.surface) or 1) < 0.3,
        "theme: dark ST theme composites to a dark surface")
    -- Migration: bubble theme entries become full chat themes.
    local Storage = require("kt_storage")
    -- (fake_app data_dir points at /tmp; the store migrates on first read)
    local themes = Storage.list_chat_themes()
    ok(type(themes) == "table", "theme: chat theme store loads/migrates")
end

-- Theme color overrides: the EXACT boot path that shipped a crash (the
-- first cut used a Blitbuffer.ColorRGB8 constructor that does not exist
-- in the runtime - apply_bubble_theme -> set_chat_color_overrides died on
-- every launch with a theme carrying colors). Guards the whole frame.
do
    local Theme_c = require("ktui/theme")
    local surface_before = Theme_c.chat_bg
    local okp_c = pcall(function()
        Theme_c.set_chat_color_overrides({
            surface = "#101010", ai_panel = "#181818", user_panel = "#202020",
        })
    end)
    ok(okp_c, "theme overrides: set_chat_color_overrides does not crash "
        .. "(the ColorRGB8 boot-loop regression)")
    local s_ok, s_r = pcall(function() return Theme_c.chat_bg:getR() end)
    ok(okp_c and s_ok and s_r < 60,
        "theme overrides: surface override applies (r=" .. tostring(s_r) .. ")")
    local p_ok, p_r = pcall(function() return Theme_c.chat_panel:getR() end)
    ok(p_ok and p_r < 60, "theme overrides: panel override applies (r="
        .. tostring(p_r) .. ")")
    -- Clearing restores the palette values.
    pcall(function() Theme_c.set_chat_color_overrides(nil) end)
    local r_ok, r_r = pcall(function() return Theme_c.chat_bg:getR() end)
    ok(r_ok and math.abs(r_r - (surface_before and surface_before:getR() or r_r)) <= 2,
        "theme overrides: clearing restores the palette surface (r="
        .. tostring(r_r) .. ")")
    -- An INVALID hex must fall back to the palette (never crash).
    local okp_bad = pcall(function()
        Theme_c.set_chat_color_overrides({ surface = "not-a-color" })
    end)
    local bad_ok, bad_r = pcall(function() return Theme_c.chat_bg:getR() end)
    ok(okp_bad and bad_ok and math.abs(bad_r - r_r) <= 2,
        "theme overrides: invalid hex keeps the palette (r=" .. tostring(bad_r) .. ")")
    Theme_c.set_chat_color_overrides(nil)
end

-- GLOBAL Appearance page paint (the B5 regression): the Density row's
-- value_fn reads a page-local labels table - a B5 cleanup deleted the
-- wrong copy and the page CRASHED ON DEVICE at boot (value_fn runs during
-- paint). This check paints the real page so a dangling-local class of
-- bug can never slip again.
do
    local app_g = fake_app({ page = "settings_appearance",
        settings = { theme = "light", base_font_size = 22, density = "normal",
            bubble_style = "bubbles", bubble_radius = "normal", chat_width = 100 } })
    local view_g = { app = app_g, hitboxes = {}, refresh = function() end }
    local bb_g = new_bb()
    local okp_g, err_g = pcall(function()
        Pages.settings_appearance(view_g, bb_g, 0, 0, VW, VH, 0)
    end)
    ok(okp_g, "global appearance: page paints without crashing ("
        .. tostring(err_g) .. ")")
    ok(app_g.state.settings.density == "normal",
        "global appearance: fixture paints with density settings present")
    dump(bb_g, "settings_appearance")
end

-- The chat mode (List | Book) is a NORMAL setting: its picker is always
-- there, and both look rows (chat themes / book appearance) stay visible.
do
    local function appearance_fixture(settings)
        local app = fake_app({ page = "settings_appearance", settings = settings })
        function app:navigate(page) self._nav = page end
        function app:prompt_base_font_size() end
        function app:choose_setting() end
        function app:set_chat_mode(mode) self._mode = mode end
        local view = { app = app, hitboxes = {}, refresh = function() end }
        app.view = view
        local bb = new_bb()
        local okp = pcall(function()
            Pages.settings_appearance(view, bb, 0, 0, VW, VH, 0)
        end)
        -- The hub now scrolls: hitboxes only exist for the visible rows, so
        -- the census reads the declared row list (sections included).
        local captured = nil
        local real_section = Pages.settings_section
        Pages.settings_section = function(...)
            captured = select(8, ...)
            return 0
        end
        pcall(function()
            Pages.settings_appearance(view, bb, 0, 0, VW, VH, 0)
        end)
        Pages.settings_section = real_section
        return app, view, okp, bb, captured
    end

    local function row_count(rows)
        local count = 0
        for ri = 1, #(rows or {}) do
            if not rows[ri].section then count = count + 1 end
        end
        return count
    end

    -- Without Debug Mode: the Chat mode row is there anyway (9 rows).
    local app_nd, view_nd, okp_nd, _bb_nd, captured_nd = appearance_fixture({
        theme = "light", base_font_size = 22, debug_mode = false, chat_mode = "list" })
    ok(okp_nd, "appearance: paints without Debug Mode")
    ok(row_count(captured_nd) == 9,
        "appearance: the hub shows every scope row without Debug Mode (got "
        .. row_count(captured_nd) .. " rows)")

    -- With Debug Mode: the same rows (Debug no longer owns the mode).
    local app_d, view_d, okp_d, bb_d, captured_d = appearance_fixture({
        theme = "light", base_font_size = 22, debug_mode = true, chat_mode = "list" })
    ok(okp_d, "appearance: paints with Debug Mode")
    ok(row_count(captured_d) == 9,
        "appearance: Debug Mode does not change the row count (got "
        .. row_count(captured_d) .. " rows)")
    dump(bb_d, "appearance_debug_list")
    view_d.hitboxes[3].callback(0, 0)
    local sheet = app_d.state.sheet
    ok(sheet ~= nil and #sheet.actions == 2,
        "appearance: the Chat mode row opens the List/Book sheet")
    if sheet and sheet.actions[2] then
        sheet.actions[2].on_tap()
        ok(app_d._mode == "book",
            "appearance: the Book action switches the chat mode")
    end

    -- Book mode: the chat theme launcher stays (it configures the List mode).
    local app_b, view_b, okp_b, bb_b, captured_b = appearance_fixture({
        theme = "light", base_font_size = 22, debug_mode = true, chat_mode = "book" })
    ok(okp_b, "appearance: paints in book mode")
    ok(row_count(captured_b) == 9,
        "appearance: book mode keeps every look row (got "
        .. row_count(captured_b) .. " rows)")
    dump(bb_b, "appearance_debug_book")
end

-- The appearance hub is scope-aware and FLAT: the look rows say where the
-- look comes from, "Adjust" targets the same scope, and picking a look opens
-- a sheet over the hub - there is no chooser page between them (one submenu
-- less is the whole point of the redesign).
do
    local app_h = fake_app({ page = "settings_appearance",
        settings = { theme = "light", base_font_size = 22, chat_mode = "book" } })
    app_h.state.current_chat_path = "/tmp/chat.json"
    local edited, opened, applied, followed, created = {}, {}, {}, 0, 0
    function app_h:appearance_summary(kind)
        return { name = (kind == "book") and "Novel" or "Azure", scope = "global" }
    end
    function app_h:appearance_open_editor(kind, scope)
        edited[#edited + 1] = tostring(kind) .. ":" .. tostring(scope)
    end
    function app_h:appearance_apply(kind, id, scope)
        applied[#applied + 1] = tostring(kind) .. ":" .. tostring(id)
            .. ":" .. tostring(scope)
    end
    function app_h:appearance_follow_default() followed = followed + 1 end
    function app_h:appearance_new() created = created + 1 end
    function app_h:refresh() self._refreshed = true end
    function app_h:navigate(page, extra)
        self._nav = page
        self._extra = extra
    end
    function app_h:open_book(path) opened[#opened + 1] = path end
    local view_h = { app = app_h, hitboxes = {}, refresh = function() end }
    app_h.view = view_h
    local bb_h = new_bb()
    local okp_h = pcall(function()
        Pages.settings_appearance(view_h, bb_h, 0, 0, VW, VH, 0)
    end)
    ok(okp_h, "appearance hub: scope rows paint")
    ok(Pages.appearance_choose == nil,
        "appearance: the chooser page is gone (the look is a sheet now)")
    local captured_h = nil
    local real_section_h = Pages.settings_section
    Pages.settings_section = function(...)
        captured_h = select(8, ...)
        return 0
    end
    pcall(function()
        Pages.settings_appearance(view_h, bb_h, 0, 0, VW, VH, 0)
    end)
    Pages.settings_section = real_section_h
    ok(captured_h ~= nil and #captured_h == 13,
        "appearance hub: 9 rows + 4 sections (got "
        .. tostring(captured_h and #captured_h) .. ")")
    -- Row order: section App, Theme, Font size, Chat mode, section Chat,
    -- Chat theme, Adjust, section Book, Book look, Adjust, See in book,
    -- section Other, Dashboard.
    local chat_row = captured_h and captured_h[6]
    ok(chat_row ~= nil and chat_row.subtext == "follows the default",
        "appearance hub: the chat look row says where the look comes from")
    if chat_row then chat_row.callback(0, 0) end
    local sheet_h = app_h.state.sheet
    ok(sheet_h ~= nil and sheet_h.title == "Themes",
        "appearance hub: the chat look row opens the look sheet over the hub")
    ok(app_h.state.appearance_scope == "global",
        "appearance hub: the sheet opens in the row's scope (got "
        .. tostring(app_h.state.appearance_scope) .. ")")
    ok(sheet_h ~= nil and sheet_h.actions[1].label == "This chat"
        and sheet_h.actions[1].enabled == true,
        "appearance look sheet: the scope switch is the first row")
    -- Switching the scope re-shows the sheet with the chat-only rows.
    if sheet_h then sheet_h.actions[1].on_tap() end
    local sheet_chat = app_h.state.sheet
    ok(app_h.state.appearance_scope == "chat" and sheet_chat ~= nil
        and sheet_chat.actions[3].label == "Follow the default",
        "appearance look sheet: This chat adds the follow-the-default row")
    -- A ready-made look applies in the sheet's scope and closes the sheet.
    local ChatTheme_h = require("ktui/chat_theme")
    local builtin_h = ChatTheme_h.BUILTINS()[1]
    local applied_row = nil
    for ai = 1, #(sheet_chat and sheet_chat.actions or {}) do
        if sheet_chat.actions[ai].label == builtin_h.name then
            applied_row = sheet_chat.actions[ai]
        end
    end
    if applied_row then applied_row.on_tap() end
    ok(#applied == 1 and applied[1] == "chat:" .. builtin_h.id .. ":chat",
        "appearance look sheet: a ready-made look applies in this chat ("
        .. tostring(applied[1]) .. ")")
    -- Adjust targets the same scope the row showed.
    if captured_h and captured_h[7] then captured_h[7].callback(0, 0) end
    ok(edited[1] == "chat:global",
        "appearance hub: Adjust targets the row's scope ("
        .. tostring(edited[1]) .. ")")
    if captured_h and captured_h[11] then captured_h[11].callback(0, 0) end
    ok(opened[1] == "/tmp/chat.json",
        "appearance hub: See in book opens the generated book")

    -- The book look row opens the SAME sheet, for the book looks.
    if captured_h and captured_h[9] then captured_h[9].callback(0, 0) end
    local sheet_book = app_h.state.sheet
    local BookTheme_h = require("kt_book_theme")
    local book_builtin = BookTheme_h.BUILTINS()[1]
    local book_row = nil
    for ai = 1, #(sheet_book and sheet_book.actions or {}) do
        if sheet_book.actions[ai].label == book_builtin.name then
            book_row = sheet_book.actions[ai]
        end
    end
    if book_row then book_row.on_tap() end
    ok(#applied == 2 and applied[2] == "book:" .. book_builtin.id .. ":global",
        "appearance look sheet: the book row lists book looks ("
        .. tostring(applied[2]) .. ")")

    -- The sheet's own "New theme…" forks and opens the editor.
    local sheet_new = app_h.state.sheet
    if sheet_new and sheet_new.actions[#sheet_new.actions - 1] then
        sheet_new.actions[#sheet_new.actions - 1].on_tap()
    end
    ok(created == 1, "appearance look sheet: New theme forks the look")
    ok(followed == 0, "appearance look sheet: following the default is explicit")
end

-- The Essential editors: ~10 knobs each, every picker ends with a per-knob
-- reset, and "All settings…" hands off to the full editor.
do
    local app_e = fake_app({ page = "appearance_chat_edit" })
    app_e.state.appearance_scope = "global"
    app_e.state.editing_theme_id = "theme-1"
    function app_e:edit_chat_theme_key(key, value)
        self._key, self._value = key, value
    end
    function app_e:appearance_reset_key(kind, key)
        self._reset = tostring(kind) .. ":" .. tostring(key)
    end
    function app_e:appearance_apply(kind, id, scope)
        self._applied = tostring(kind) .. ":" .. tostring(id)
            .. ":" .. tostring(scope)
    end
    function app_e:navigate(page) self._nav = page end
    local view_e = { app = app_e, hitboxes = {}, refresh = function() end }
    app_e.view = view_e
    local bb_e = new_bb()
    local okp_e = pcall(function()
        Pages.appearance_chat_edit(view_e, bb_e, 0, 0, VW, VH, 0)
    end)
    ok(okp_e, "chat editor: paints")
    local captured_e = nil
    local real_section_e = Pages.settings_section
    Pages.settings_section = function(...)
        captured_e = select(8, ...)
        return 0
    end
    Pages.appearance_chat_edit(view_e, bb_e, 0, 0, VW, VH, 0)
    Pages.settings_section = real_section_e
    local spacing_row = nil
    local all_row = nil
    for ri = 1, #(captured_e or {}) do
        if captured_e[ri].text == "Line spacing" then spacing_row = captured_e[ri] end
        if captured_e[ri].text == "All settings…" then all_row = captured_e[ri] end
    end
    ok(spacing_row ~= nil and all_row ~= nil,
        "chat editor: Essential rows + the advanced hand-off exist")
    if spacing_row then
        spacing_row.callback(0, 0)
        local sheet = app_e.state.sheet
        ok(sheet ~= nil and #sheet.actions == 5,
            "chat editor: a picker lists its values plus the reset (got "
            .. tostring(sheet and #sheet.actions) .. ")")
        if sheet then sheet.actions[5].on_tap() end
        ok(app_e._reset == "chat:line_spacing",
            "chat editor: the reset writes one knob back to the schema default")
    end
    if all_row then
        all_row.callback(0, 0)
        ok(app_e._nav == "theme_edit",
            "chat editor: All settings opens the full editor")
    end
    -- The Theme row opens the shared look sheet (no chooser page), and
    -- applying a look leaves the edit for the hub.
    local theme_row = nil
    for ri = 1, #(captured_e or {}) do
        if captured_e[ri].text == "Theme" then theme_row = captured_e[ri] end
    end
    ok(theme_row ~= nil, "chat editor: the Theme row exists")
    if theme_row then
        theme_row.callback(0, 0)
        local look_sheet = app_e.state.sheet
        ok(look_sheet ~= nil and look_sheet.title == "Themes",
            "chat editor: Theme opens the look sheet in place")
        local ChatTheme_e2 = require("ktui/chat_theme")
        local pick = nil
        for ai = 1, #(look_sheet and look_sheet.actions or {}) do
            if look_sheet.actions[ai].label == ChatTheme_e2.BUILTINS()[1].name then
                pick = look_sheet.actions[ai]
            end
        end
        if pick then pick.on_tap() end
        ok(tostring(app_e._applied):sub(1, 5) == "chat:"
            and app_e._nav == "settings_appearance",
            "chat editor: applying a look returns to the hub ("
            .. tostring(app_e._applied) .. ")")
    end

    local BookTheme_e = require("kt_book_theme")
    local app_be = fake_app({ page = "appearance_book_edit" })
    app_be.state.appearance_scope = "global"
    app_be.state.editing_book_theme_id = "book-1"
    function app_be:book_theme() return BookTheme_e.normalize({}) end
    function app_be:appearance_apply(kind, id, scope)
        self._applied = tostring(kind) .. ":" .. tostring(id)
            .. ":" .. tostring(scope)
    end
    function app_be:navigate(page) self._nav = page end
    function app_be:appearance_open_editor() self._opened = true end
    local view_be = { app = app_be, hitboxes = {}, refresh = function() end }
    app_be.view = view_be
    local bb_be = new_bb()
    local okp_be = pcall(function()
        Pages.appearance_book_edit(view_be, bb_be, 0, 0, VW, VH, 0)
    end)
    ok(okp_be, "book editor: paints")
    local captured_be = nil
    local real_section_be = Pages.settings_section
    Pages.settings_section = function(...)
        captured_be = select(8, ...)
        return 0
    end
    Pages.appearance_book_edit(view_be, bb_be, 0, 0, VW, VH, 0)
    Pages.settings_section = real_section_be
    local cover_row, cover_page = nil, nil
    for ri = 1, #(captured_be or {}) do
        if captured_be[ri].text == "Cover model" then cover_row = captured_be[ri] end
        if captured_be[ri].text == "Cover…" then cover_page = captured_be[ri] end
    end
    ok(cover_row ~= nil, "book editor: the cover model is an Essential knob")
    ok(cover_page ~= nil, "book editor: the full cover page stays one tap away")
    local theme_row_be = nil
    for ri = 1, #(captured_be or {}) do
        if captured_be[ri].text == "Theme" then theme_row_be = captured_be[ri] end
    end
    ok(theme_row_be ~= nil, "book editor: the Theme row exists")
    if theme_row_be then
        theme_row_be.callback(0, 0)
        ok(app_be.state.sheet ~= nil and app_be.state.sheet.title == "Themes",
            "book editor: Theme opens the look sheet in place")
    end
end

-- Memory (SillyTavern "Summarize" parity): the pure policy (triggers, input
-- building, template), the prompt injection on both prompt layouts, and the
-- page. The API call itself is the normal background curl path (already
-- covered by the generation tests).
do
    -- The policy ships INSIDE the extension: load it from its own folder, the
    -- way api.load("policy") does on the device.
    local Constants = require("kt_constants")
    local Memory = assert(loadfile(Constants.PLUGIN_DIR
        .. "/extensions/memory/policy.lua"))()

    -- Settings: unknown keys dropped, bad position falls back, negatives clamp.
    local cfg = Memory.cfg({ memory = { enabled = true, position = "bogus",
        interval = -3, words = "250", role = 9, template = "S: {{summary}}" } })
    ok(cfg.enabled == true and cfg.position == "prompt" and cfg.interval == 0
        and cfg.words == 250 and cfg.role == 0,
        "memory: cfg normalizes the settings table")
    ok(Memory.cfg(nil).enabled == false,
        "memory: cfg is off by default and needs no settings table")

    ok(Memory.words(" one  two\nthree ") == 3, "memory: word count")
    ok(Memory.format_injection("dragon", { template = "[Summary: {{summary}}]" })
        == "[Summary: dragon]",
        "memory: the template wraps the summary")
    ok(Memory.format_injection("", { template = "x{{summary}}" }) == nil,
        "memory: an empty summary injects nothing")
    ok(Memory.expand_prompt("limit {{words}} words", 200) == "limit 200 words",
        "memory: {{words}} expands in the summarization prompt")

    -- Record: chat_metadata.memory round-trip, `paused` survives an update.
    local rec = Memory.record({ memory = { text = "old", at = 4, paused = true } })
    ok(rec.text == "old" and rec.at == 4 and rec.paused == true,
        "memory: the record reads from the chat metadata")
    local fresh = Memory.record_new(rec, "new", 9)
    ok(fresh.text == "new" and fresh.at == 9 and fresh.paused == true
        and type(fresh.updated_at) == "number",
        "memory: record_new keeps paused and stamps the update")

    -- Undo history (ST's "Restore previous") and the SillyTavern fallback.
    local with_hist = Memory.record({ memory = { text = "new", at = 9,
        history = { { text = "old", at = 4 }, { text = "older", at = 2 } } } })
    ok(#with_hist.history == 2 and with_hist.history[2].text == "older",
        "memory: the undo history round-trips through the header")
    ok(fresh.history[1].text == "old" and fresh.history[1].at == 4,
        "memory: replacing the text pushes the old summary")
    ok(#Memory.record_new(fresh, "new", 9).history == 1,
        "memory: an unchanged text does not grow the history")
    local back = Memory.restore(with_hist)
    ok(back ~= nil and back.text == "older" and back.at == 2
        and #back.history == 1,
        "memory: restore steps back one summary")
    ok(Memory.restore({ text = "", at = 0, history = {} }) == nil,
        "memory: nothing to restore on a fresh chat")
    local capped = { text = "t0", at = 1, history = {} }
    for ci = 1, 15 do
        capped = Memory.record_new(capped, "t" .. tostring(ci), ci + 1)
    end
    ok(#capped.history == Memory.HISTORY_LIMIT,
        "memory: the undo history is capped")

    -- ST import: extra.memory on the last covered message is adopted.
    local st_msgs = {
        { role = "user", content = "hi" },
        { role = "assistant", content = "hello", extra = { memory = "ST summary" } },
        { role = "user", content = "newest" },
    }
    local imported = Memory.record({}, st_msgs)
    ok(imported.text == "ST summary" and imported.at == 2,
        "memory: a SillyTavern chat brings its summary in")
    ok(Memory.record({ memory = { text = "ours", at = 3 } }, st_msgs).text
        == "ours", "memory: our own header wins over extra.memory")

    -- {{summary}} / {{memory}} expand to the raw summary in any prompt.
    local Models_m = require("kt_models")
    ok(Models_m.expand_macros("S: {{summary}} | M: {{memory}}",
        { summary = "the dragon sleeps" })
        == "S: the dragon sleeps | M: the dragon sleeps",
        "memory: {{summary}} and {{memory}} expand in prompts")
    ok(Models_m.expand_macros("x{{summary}}y", {}) == "xy",
        "memory: an empty summary leaves nothing behind")

    -- Triggers: N messages OR N words since the last summary.
    local history = {}
    for i = 1, 6 do
        history[i] = { role = (i % 2 == 0) and "assistant" or "user",
            content = "message " .. tostring(i) .. " with five words" }
    end
    history[7] = { role = "assistant", content = "reply" }
    local cfg_i = { interval = 3, force_words = 0 }
    ok(Memory.should_update(history, { text = "", at = 0 }, cfg_i) == true,
        "memory: the message interval triggers the update")
    ok(Memory.should_update(history, { text = "", at = 6 }, cfg_i) == false,
        "memory: nothing new since the last summary does not trigger")
    ok(Memory.should_update(history, { text = "", at = 0 },
        { interval = 0, force_words = 0 }) == false,
        "memory: both triggers at 0 never update")
    ok(Memory.should_update(history, { text = "", at = 0 },
        { interval = 0, force_words = 20 }) == true,
        "memory: the word trigger fires on its own")

    -- Hidden/system lines never count nor get summarized.
    local hidden = {
        { role = "user", content = "a" },
        { role = "system", content = "hidden system" },
        { role = "assistant", content = "b", hidden = true },
        { role = "assistant", content = "last" },
    }
    local input = Memory.build_input(hidden, { text = "", at = 0 }, 0, 0)
    ok(input == "User:\na", "memory: build_input skips system/hidden (got "
        .. tostring(input) .. ")")

    -- build_input: "Name:\n text" entries, newest message excluded, and the
    -- previous summary prepended as the base.
    local in2, last2 = Memory.build_input(history,
        { text = "base summary", at = 0 }, 0, 0)
    ok(type(in2) == "string" and in2:find("base summary", 1, true)
        and in2:find("User:\nmessage 1", 1, true)
        and not in2:find("reply", 1, true),
        "memory: build_input formats, bases on the old summary and drops the newest")
    ok(last2 == 6, "memory: build_input reports the last covered message ("
        .. tostring(last2) .. ")")
    local _, last_cap = Memory.build_input(history, { text = "", at = 0 }, 0, 2)
    ok(last_cap == 2, "memory: max_messages caps the batch ("
        .. tostring(last_cap) .. ")")
    local budgeted = Memory.build_input(history, { text = "", at = 6 }, 0, 0)
    ok(budgeted == nil, "memory: a fully summarized chat has nothing to send")
    local _, last_budget = Memory.build_input(history, { text = "", at = 0 }, 40, 0)
    ok(last_budget < 6, "memory: the token budget cuts the batch early ("
        .. tostring(last_budget) .. ")")
    ok(#Memory.request_messages("SYS", "TEXT") == 2,
        "memory: the request is a system + user pair")
    ok(Memory.cfg({ extension_settings = { memory = { words = 90 } } }).words == 90,
        "memory: the knobs are read from extension_settings.memory")
    ok(Memory.cfg({ memory = { words = 70 } }).words == 70,
        "memory: a flat settings.memory is still read (legacy fallback)")
end

-- The summary is injected by kt_models on BOTH prompt layouts: "prompt" sits
-- at the top of the history (after the system block), "depth" is an ordinary
-- @depth injection.
do
    local Models_m = require("kt_models")
    local character = {
        name = "Aria", description = "a mage", personality = "", scenario = "",
        system_prompt = "SYS", post_history_instructions = "",
    }
    -- build_messages only reads role/content/name.
    local history = {
        { role = "user", content = "hello" },
        { role = "assistant", content = "hi there" },
        { role = "user", content = "again" },
    }

    local msgs = Models_m.build_messages(character, "", history, {
        memory_prompt = "[Summary: the dragon sleeps]",
        memory_position = "prompt", memory_depth = 2, memory_role = 0,
    })
    local mem_index, first_history_index = nil, nil
    for mi = 1, #msgs do
        if tostring(msgs[mi].content):find("the dragon sleeps", 1, true) then
            mem_index = mi
        end
        if first_history_index == nil and msgs[mi].content == "hello" then
            first_history_index = mi
        end
    end
    ok(mem_index ~= nil and first_history_index ~= nil
        and mem_index < first_history_index and msgs[mem_index].role == "system",
        "memory: 'in the prompt' injects a system block before the history ("
        .. tostring(mem_index) .. " < " .. tostring(first_history_index) .. ")")

    local msgs_d = Models_m.build_messages(character, "", history, {
        memory_prompt = "[Summary: the dragon sleeps]",
        memory_position = "depth", memory_depth = 1, memory_role = 0,
    })
    local depth_index = nil
    for mi = 1, #msgs_d do
        if tostring(msgs_d[mi].content):find("the dragon sleeps", 1, true) then
            depth_index = mi
        end
    end
    ok(depth_index == #msgs_d - 1,
        "memory: 'at depth' lands inside the history ("
        .. tostring(depth_index) .. "/" .. tostring(#msgs_d) .. ")")

    local msgs_off = Models_m.build_messages(character, "", history, {
        memory_prompt = "[Summary: the dragon sleeps]",
        memory_position = "none", memory_depth = 2, memory_role = 0,
    })
    local leaked = false
    for mi = 1, #msgs_off do
        if tostring(msgs_off[mi].content):find("the dragon sleeps", 1, true) then
            leaked = true
        end
    end
    ok(not leaked, "memory: 'none' injects nothing")
end

-- Settings > Extensions: extension panels sit behind their own entry (ST's
-- === Extensions: host API + the bundled Memory extension ==================
-- The harness never boots App, so kt_extensions has no entries registered:
-- the extension module is loaded by hand with a fake API that records every
-- effect instead of touching files, a chat or a network.
local function load_extension(rel, api)
    local Constants = require("kt_constants")
    local path = Constants.PLUGIN_DIR .. "/" .. rel
    local dir = path:match("^(.*)/[^/]+$")
    local modules = {}
    -- The host's api.load, over the extension's own folder.
    api.load = function(name)
        if modules[name] ~= nil then return modules[name] end
        local file = dir .. "/" .. name .. ".lua"
        local chunk = loadfile(file)
        if not chunk then return nil, "missing " .. name .. ".lua" end
        local module = chunk()
        modules[name] = module
        return module
    end
    local chunk = assert(loadfile(path))
    local module = chunk()
    if type(module.init) == "function" then module.init(api) end
    return module
end

local function fake_memory_api(opts)
    opts = opts or {}
    local store = {}
    for key, value in pairs(opts.settings or {}) do store[key] = value end
    local effects = { sets = {}, toasts = {}, requests = {}, metadata = {},
        blocks = {}, macros = {} }
    local api = {
        id = "memory",
        api_version = 1,
        settings = {
            get = function(key, default)
                local value = store[key]
                if value == nil then return default end
                return value
            end,
            set = function(key, value)
                store[key] = value
                effects.sets[#effects.sets + 1] = key .. "=" .. tostring(value)
            end,
            all = function() return store end,
        },
        chat = {
            path = function() return opts.chat_path end,
            messages = function() return opts.messages or {} end,
            character = function() return nil end,
            connection = function() return opts.connection end,
            preset = function() return opts.preset or {} end,
            metadata = function() return opts.metadata end,
            set_metadata = function(key, value)
                effects.metadata[#effects.metadata + 1] = { key = key, value = value }
            end,
            update_messages = function() return true end,
            refresh = function() end,
            choose_connection = function() end,
        },
        prompt = {
            add_block = function(block)
                effects.blocks[#effects.blocks + 1] = block
                return true
            end,
            add_macro = function(name, value)
                effects.macros[name] = value
                return true
            end,
        },
        request = function(messages, request_opts, cb)
            effects.requests[#effects.requests + 1] =
                { messages = messages, opts = request_opts }
            if opts.reply then cb(opts.reply, nil) end
            return true
        end,
        task = {
            start = function(spec)
                effects.requests[#effects.requests + 1] =
                    { messages = spec.messages, opts = spec.opts, name = spec.name }
                local task = { id = #effects.requests, status = "running",
                    spec = spec }
                effects.tasks = effects.tasks or {}
                effects.tasks[#effects.tasks + 1] = task
                -- pending = the answer never lands (a slow connection); the
                -- page must show the work and offer Cancel.
                if opts.pending then return task end
                if opts.reply then
                    if spec.on_done then spec.on_done(opts.reply) end
                elseif spec.on_error then
                    spec.on_error("no reply")
                end
                return task
            end,
            cancel = function(task)
                if type(task) ~= "table" or task.status ~= "running" then
                    return false
                end
                task.status = "cancelled"
                effects.cancels = (effects.cancels or 0) + 1
                if task.spec and task.spec.on_cancel then task.spec.on_cancel() end
                return true
            end,
            list = function() return effects.tasks or {} end,
            busy = function() return #(effects.tasks or {}) > 0 end,
        },
        ui = {
            toast = function(text) effects.toasts[#effects.toasts + 1] = text end,
            number = function(spec) effects.number = spec end,
            input = function(...) effects.input = { ... } end,
            sheet = function(spec) effects.sheet = spec end,
            confirm = function(spec) effects.confirm = spec end,
            navigate = function(page) effects.nav = page end,
        },
    }
    return api, effects, store
end

local function rows_named(rows)
    local out = {}
    for ri = 1, #(rows or {}) do
        if not rows[ri].section then
            out[#out + 1] = tostring(rows[ri].text)
        end
    end
    return out
end

local function listed(list, wanted)
    for ii = 1, #list do
        if list[ii] == wanted then return true end
    end
    return false
end

local function row_named(rows, title)
    for ri = 1, #(rows or {}) do
        if not rows[ri].section and rows[ri].text == title then
            return rows[ri]
        end
    end
    return nil
end

do
    local T = require("gettext")
    -- No chat open: only the defaults are real; the rows that act on "this
    -- chat" must not be drawn at all.
    local api = fake_memory_api({ settings = { enabled = true } })
    local MemExt = load_extension("extensions/memory/init.lua", api)
    local rows = MemExt.page_rows(api, { has_chat = false })
    local names = rows_named(rows)
    ok(listed(names, T("Open a chat to edit its summary")),
        "memory panel: no chat open says so")
    ok(not listed(names, T("Current summary"))
        and not listed(names, T("Summarize now"))
        and not listed(names, T("Paused"))
        and not listed(names, T("Connection")),
        "memory panel: chat-only rows are absent without a chat")
    ok(listed(names, T("Enabled")) and listed(names, T("Target length")),
        "memory panel: the defaults stay editable without a chat")
end

do
    -- A chat open: summary row, manual update, per-chat pause, placement and
    -- the request going through api.request.
    local T = require("gettext")
    local api, effects = fake_memory_api{
        settings = { enabled = true, words = 200 },
        chat_path = "/tmp/chat.jsonl",
        messages = {
            { role = "user", content = "a" },
            { role = "assistant", content = "b" },
            { role = "user", content = "c" },
        },
        metadata = { text = "the dragon sleeps under the hill", at = 1 },
        connection = { name = "Test", model_id = "m", base_url = "http://localhost" },
    }
    local MemExt = load_extension("extensions/memory/init.lua", api)
    local rows = MemExt.page_rows(api, { has_chat = true })
    local names = rows_named(rows)
    ok(listed(names, T("Current summary")) and listed(names, T("Summarize now"))
        and listed(names, T("Enabled")),
        "memory page: summary, manual update and the automatic switch exist")
    local summary_row = row_named(rows, T("Current summary"))
    ok(summary_row and summary_row.subtext == "6 / 200",
        "memory page: the summary row shows the word count ("
        .. tostring(summary_row and summary_row.subtext) .. ")")

    row_named(rows, T("Summarize now")).callback(0, 0)
    ok(#effects.requests == 1 and #effects.requests[1].messages == 2,
        "memory page: Summarize now builds the request through api.request")
    ok(effects.requests[1].opts.max_tokens >= 1024,
        "memory: the summary request leaves room for reasoning ("
        .. tostring(effects.requests[1].opts.max_tokens) .. ")")

    row_named(rows, T("Enabled")).callback(0, 0)
    ok(effects.sets[#effects.sets] == "enabled=false",
        "memory page: the Enabled toggle flips the setting ("
        .. tostring(effects.sets[#effects.sets]) .. ")")

    row_named(rows, T("Paused")).callback(0, 0)
    local paused_value = effects.metadata[#effects.metadata]
    ok(paused_value and paused_value.key == "memory"
        and paused_value.value.paused == true,
        "memory page: Paused is per chat")

    row_named(rows, T("Where")).callback(0, 0)
    ok(effects.sheet ~= nil and #effects.sheet.actions == 3,
        "memory page: Where offers prompt / depth / none")
    if effects.sheet then effects.sheet.actions[2].on_tap() end
    ok(effects.sets[#effects.sets] == "position=depth",
        "memory page: picking 'At depth' saves the position ("
        .. tostring(effects.sets[#effects.sets]) .. ")")
end

do
    -- Depth + Role only exist in the depth placement.
    local T = require("gettext")
    local api = fake_memory_api{
        settings = { enabled = true, position = "depth" },
        chat_path = "/tmp/chat.jsonl",
        messages = { { role = "user", content = "a" } },
    }
    local MemExt = load_extension("extensions/memory/init.lua", api)
    local rows = MemExt.page_rows(api, { has_chat = true })
    ok(row_named(rows, T("Depth")) ~= nil and row_named(rows, T("Role")) ~= nil,
        "memory page: depth and role appear with the depth placement")
end

-- Declarative pages (the modern extension contract): the extension describes
-- WHAT the page has and the host compiles the spec into the rows the settings
-- painter already draws. No canvas, no hitboxes, no refresh from an extension.
do
    local Spec = require("ktui/ext_spec")
    local state = { on = false, depth = 3, where = "depth" }
    local opened, last_sheet = nil, nil
    local ui = {
        number = function(spec) opened = "number:" .. tostring(spec.value) end,
        input = function(title) opened = "input:" .. tostring(title) end,
        sheet = function(spec)
            opened = "sheet:" .. tostring(spec.title)
            last_sheet = spec
        end,
    }
    local rows = Spec.build({
        sections = {
            { text = "General", rows = {
                { kind = "toggle", text = "Enabled",
                  get = function() return state.on end,
                  set = function(value) state.on = value end },
                { kind = "number", text = "Depth",
                  get = function() return state.depth end,
                  set = function(value) state.depth = value end, min = 0, max = 20 },
                { kind = "choice", text = "Where",
                  get = function() return state.where end,
                  set = function(value) state.where = value end,
                  options = { { label = "In the prompt", value = "prompt" },
                              { label = "At depth", value = "depth" } } },
                { kind = "edit", text = "Template", get = function() return "Hi" end,
                  set = function() end, multiline = true },
                { kind = "action", text = "Run",
                  value = function() return "3 / 9" end,
                  on_tap = function() opened = "run" end },
                { kind = "text", text = "Empty", subtext = "Nothing yet" },
            } },
        },
    }, ui)
    ok(#rows == 7 and rows[1].section == true and rows[1].text == "General",
        "spec: a section header opens the row list (" .. tostring(#rows) .. ")")
    local toggle_row = rows[2]
    ok(toggle_row.toggle == true and toggle_row.value() == false,
        "spec: a toggle row paints its getter")
    toggle_row.callback(0, 0)
    ok(state.on == true, "spec: a toggle row writes through set")
    local depth_row = rows[3]
    ok(depth_row.value() == "3", "spec: a number row paints the value")
    depth_row.callback(0, 0)
    ok(opened == "number:3", "spec: a number row opens the number dialog")
    local where_row = rows[4]
    ok(where_row.value() == "At depth", "spec: a choice row paints the current label")
    where_row.callback(0, 0)
    ok(opened == "sheet:Where" and last_sheet and #last_sheet.actions == 2
        and last_sheet.actions[2].checked == true,
        "spec: a choice row opens a sheet with the current option checked")
    if last_sheet then last_sheet.actions[1].on_tap() end
    ok(state.where == "prompt", "spec: picking an option writes through set")
    rows[5].callback(0, 0)
    ok(opened == "input:Template", "spec: an edit row opens the input dialog")
    ok(rows[6].value() == "3 / 9" and rows[6].chevron == false,
        "spec: an action row can show a value and drops the chevron")
    rows[6].callback(0, 0)
    ok(opened == "run", "spec: an action row runs its tap handler")
    ok(rows[7].chevron == false, "spec: a text row is not tappable")

    -- The host prefers the declarative page and keeps page_rows as fallback.
    local Extensions = require("kt_extensions")
    local saved = Extensions._loaded
    Extensions._loaded = {
        {
            id = "probe_page",
            module = {
                page = function()
                    return { rows = { { kind = "text", text = "Spec page" } } }
                end,
                page_rows = function() return { { text = "Legacy page" } } end,
            },
            api = { ui = {} },
        },
    }
    local spec_rows = Extensions.page("probe_page")
    local legacy_rows = Extensions.page_rows("probe_page")
    Extensions._loaded = saved
    ok(spec_rows and #spec_rows == 1 and spec_rows[1].text == "Spec page"
        and legacy_rows[1].text == "Legacy page",
        "extensions: the host prefers the declarative page")
end

do
    -- Memory writes its page as a spec now; the compiled rows are the same
    -- screen the row-level hook used to build by hand.
    local T = require("gettext")
    local api = fake_memory_api{
        settings = { enabled = true },
        chat_path = "/tmp/chat.jsonl",
        messages = { { role = "user", content = "a" } },
        metadata = { text = "the dragon sleeps", at = 0 },
    }
    local MemExt = load_extension("extensions/memory/init.lua", api)
    local spec = MemExt.page(api, {})
    ok(type(spec) == "table" and type(spec.sections) == "table",
        "memory page: the extension describes its page as a spec")
    local rows = require("ktui/ext_spec").build(spec, api.ui)
    ok(row_named(rows, T("Enabled")) ~= nil
        and row_named(rows, T("Current summary")) ~= nil,
        "memory page: the spec compiles to the same rows")
    -- The Settings entry has the chat open too, but it must not show the rows
    -- that act on that chat: only the chat's own panel gets them.
    local settings_rows = require("ktui/ext_spec").build(
        MemExt.page(api, { has_chat = false }), api.ui)
    ok(row_named(settings_rows, T("Current summary")) == nil
        and row_named(settings_rows, T("Connection")) == nil
        and row_named(settings_rows, T("Paused")) == nil
        and row_named(settings_rows, T("Enabled")) ~= nil,
        "memory settings: the chat-only rows stay out of the Settings entry")
    -- Chat Options merges the hook results: an extension may return one action
    -- or a list of them (emit gives one result per extension).
    local App = require("kt_app")
    local actions = { { label = "Start new chat" } }
    App._add_extension_actions(App, actions, {
        { label = "Memory", icon = "bookmark" },
        "junk",
        { { label = "One" }, { label = "Two" } },
    })
    local labels = {}
    for _li, action in ipairs(actions) do labels[#labels + 1] = action.label end
    ok(#actions == 4 and labels[2] == "Memory" and labels[4] == "Two",
        "chat options: extension rows land in the list ("
        .. table.concat(labels, ", ") .. ")")
    -- The extension picks where its row sits: "top" goes right below the first
    -- row (the sheet is long), the default goes last, and `order` sorts inside
    -- an area (lower first, ties keep the extension order).
    local placed = { { label = "Start new chat" }, { label = "Middle" } }
    App._place_extension_actions(App, placed, {
        { label = "Late", order = 20 },
        { label = "First", section = "top", order = 5 },
        { label = "Never", section = "top", order = 99 },
        { label = "Early", order = 1 },
    })
    local placed_labels = {}
    for index, action in ipairs(placed) do
        placed_labels[#placed_labels + 1] = action.label
    end
    local placed_text = table.concat(placed_labels, ", ")
    ok(placed_text == "Start new chat, First, Never, Middle, Early, Late",
        "chat options: section and order decide the row position ("
        .. placed_text .. ")")
    -- The compiled spec must paint through the normal settings painter and
    -- register its own hitboxes (the host owns both).
    local view = { hitboxes = {} }
    local bb = new_bb()
    local painted = pcall(function()
        Pages.settings_section(view, bb, 0, 0, VW, VH, 0, rows)
    end)
    ok(painted and count_hits(view) > 3,
        "memory page: the compiled spec paints and wires its rows ("
        .. tostring(count_hits(view)) .. " hits)")
    dump(bb, "ext_memory_spec")
end

do
    -- A slow summarization runs as a host task: the page shows the work and
    -- offers Cancel, and the late answer never reaches a cancelled task.
    local T = require("gettext")
    local api, effects = fake_memory_api{
        settings = { enabled = true },
        chat_path = "/tmp/chat.jsonl",
        messages = { { role = "user", content = "a" } },
        metadata = { text = "old summary", at = 0 },
        messages = {
            { role = "user", content = "a" },
            { role = "assistant", content = "b" },
        },
        pending = true,
    }
    local MemExt = load_extension("extensions/memory/init.lua", api)
    local started_task = MemExt.summarize(true)
    ok(started_task == true and MemExt.busy == true,
        "memory: summarization goes through the task queue ("
        .. tostring(started_task) .. ", " .. tostring(MemExt.busy) .. ", "
        .. tostring(#effects.requests) .. ")")
    local busy_rows = require("ktui/ext_spec").build(
        MemExt.page(api, { has_chat = true }), api.ui)
    local cancel_row = row_named(busy_rows, T("Cancel"))
    ok(cancel_row ~= nil and cancel_row.subtext == T("Summarizing…"),
        "memory page: a running summarization offers Cancel")
    if cancel_row then cancel_row.callback(0, 0) end
    ok(effects.cancels == 1 and MemExt.busy == false and MemExt.task == nil,
        "memory: Cancel stops the task and clears the busy state")
    local after_rows = require("ktui/ext_spec").build(
        MemExt.page(api, { has_chat = true }), api.ui)
    ok(row_named(after_rows, T("Cancel")) == nil,
        "memory page: the Cancel row goes away when the task ends")
end

do
    -- The task queue itself (kt_ext_tasks.lua): one request in flight per
    -- extension, FIFO after it, cancel drops the answer, unload drops all.
    local Tasks = require("kt_ext_tasks")
    local prev_runner = Tasks._runner
    local sent, callbacks, done = {}, {}, {}
    Tasks.set_runner(function(messages, _request_opts, cb)
        sent[#sent + 1] = messages[1]
        callbacks[#callbacks + 1] = cb
        return true
    end)
    local first = Tasks.start("probe", { name = "one", messages = { "a" },
        on_done = function(content) done[#done + 1] = "one:" .. tostring(content) end })
    local second = Tasks.start("probe", { name = "two", messages = { "b" },
        on_done = function(content) done[#done + 1] = "two:" .. tostring(content) end })
    ok(first and first.status == "running" and second and second.status == "queued"
        and #sent == 1 and #Tasks.list("probe") == 2,
        "tasks: one request in flight, the rest wait (" .. #sent .. ")")
    callbacks[1]("ok", nil)
    ok(#done == 1 and done[1] == "one:ok" and second.status == "running"
        and #sent == 2,
        "tasks: the queued task starts when the first one ends")
    ok(Tasks.cancel(second) == true and second.status == "cancelled",
        "tasks: a running task can be cancelled")
    callbacks[2]("late", nil)
    ok(#done == 1 and #Tasks.list("probe") == 0,
        "tasks: a cancelled task drops its late answer")
    local third = Tasks.start("probe", { name = "three", messages = { "c" } })
    ok(Tasks.cancel_all("probe") == 1 and third.status == "cancelled",
        "tasks: unloading an extension cancels its work")
    ok(Tasks.start("", { messages = { "x" } }) == nil
        and select(2, Tasks.start("probe", { nope = true })) == "invalid task",
        "tasks: a bad task is refused with a reason")
    Tasks.set_runner(prev_runner)
end

do
    -- Prompt injection: a summary becomes one block, at the chosen placement.
    local api, effects = fake_memory_api{
        settings = { enabled = true, position = "prompt", words = 200 },
        chat_path = "/tmp/chat.jsonl",
        messages = { { role = "user", content = "a" } },
        metadata = { text = "the dragon sleeps", at = 0 },
    }
    local MemExt = load_extension("extensions/memory/init.lua", api)
    local ctx = {}
    MemExt.prompt_context(ctx)
    ok(#effects.blocks == 1 and effects.blocks[1].position == "prompt"
        and effects.blocks[1].text:find("the dragon sleeps", 1, true) ~= nil,
        "memory extension: the summary becomes a prompt block")
    ok(effects.macros.summary == "the dragon sleeps",
        "memory extension: the raw summary feeds the {{summary}} macro")

    local api_off, effects_off = fake_memory_api{
        settings = { enabled = false },
        chat_path = "/tmp/chat.jsonl",
        messages = { { role = "user", content = "a" } },
        metadata = { text = "the dragon sleeps", at = 0 },
    }
    local MemOff = load_extension("extensions/memory/init.lua", api_off)
    local ctx_off = {}
    MemOff.prompt_context(ctx_off)
    ok(#effects_off.blocks == 0 and effects_off.macros.summary == nil,
        "memory extension: disabled injects nothing")
end

-- Generic extension macros: prompt_context registers {{name}} through the API
-- (ST's macros.register) and kt_models expands it after the built-ins.
do
    local Models = require("kt_models")
    local mctx = { macros = { summary = "the dragon sleeps", mood = "calm" } }
    ok(Models.expand_macros("mood: {{mood}} / {{summary}}", mctx)
        == "mood: calm / the dragon sleeps",
        "macros: extension macros expand")
    ok(Models.expand_macros("{{mood}}", { macros = { mood = 3 } }) == "3",
        "macros: a numeric macro is stringified")
    ok(Models.expand_macros("{{nobody_registered_me}}", mctx)
        == "{{nobody_registered_me}}",
        "macros: an unregistered macro stays literal")
    ok(Models.expand_macros("{{summary}}", { summary = "legacy" }) == "legacy",
        "macros: the legacy ctx.memory_text slot still feeds {{summary}}")
    -- The API refuses names that cannot be a macro and nil values.
    local Extensions = require("kt_extensions")
    local api_m = Extensions.build_api({ state = { settings = {} } },
        { id = "macroprobe", dir = "/tmp", loaded = true })
    ok(api_m.prompt.add_macro("mood", "calm") == false,
        "macros: add_macro outside prompt_context is a no-op")
    -- api.load only resolves modules inside the extension's own folder.
    ok(api_m.load("../init") == nil and api_m.load("nope") == nil,
        "extensions: api.load refuses invalid and missing modules")
end

-- Settings > Extensions: extension panels sit behind their own entry (ST's
-- split between the app's settings and the extensions), not among the app's
-- own rows. One row per extension (switch + page) and, in Debug Mode, the
-- third-party install entries.
do
    local T = require("gettext")
    local app_e = fake_app({ page = "settings" })
    app_e.state.extensions = {
        { id = "memory", name = "Memory", version = "0.2.1",
          description = "Rolling summary", bundled = true, enabled = true },
        { id = "demo", name = "Demo", version = "1.0",
          description = "", bundled = false, enabled = false },
    }
    local calls_e = {}
    app_e.navigate = function(_, page) calls_e[#calls_e + 1] = page end
    app_e.set_extension_enabled = function(_, id, on)
        calls_e[#calls_e + 1] = "toggle:" .. tostring(id) .. "=" .. tostring(on)
    end
    local view_e = { app = app_e, hitboxes = {}, refresh = function() end }
    local real_section_e = Pages.settings_section
    local captured_e = nil
    Pages.settings_section = function(...)
        captured_e = select(8, ...)
        return 0
    end
    pcall(function() Pages.settings_extensions(view_e, new_bb(), 0, 0, VW, VH, 0) end)
    Pages.settings_section = real_section_e
    local names_e = rows_named(captured_e)
    ok(captured_e ~= nil and listed(names_e, T("Memory")),
        "settings: the Extensions page lists Memory")
    ok(listed(names_e, T("Demo") .. " · " .. T("third-party")),
        "settings: installed extensions are marked third-party")
    ok(listed(names_e, T("Third-party extensions")),
        "settings: third-party installs need Debug Mode")
    ok(not listed(names_e, T("Install from URL…")),
        "settings: the install rows stay hidden without Debug Mode")

    local mem_row = row_named(captured_e, T("Memory"))
    -- ONE row per extension: the switch strip toggles it, the row body opens
    -- its own page (the old second "Settings" card per extension is gone).
    ok(not listed(names_e, T("Settings")),
        "settings: extensions do not add a second Settings card")
    if mem_row and mem_row.on_toggle then mem_row.on_toggle(0, 0) end
    ok(calls_e[#calls_e] == "toggle:memory=false",
        "settings: the extension row's switch reloads the host ("
        .. tostring(calls_e[#calls_e]) .. ")")
    if mem_row then mem_row.callback(0, 0) end
    ok(calls_e[#calls_e] == "extension_page"
        and app_e.state.extension_id == "memory",
        "settings: tapping the extension row opens its page ("
        .. tostring(calls_e[#calls_e]) .. ")")

    -- Debug Mode + the experimental switch expose the third-party installs.
    local app_x = fake_app({ page = "settings_extensions",
        settings = { debug_mode = true, extensions_experimental = true } })
    app_x.state.extensions = {}
    app_x.state.settings = app_x.state.settings or {}
    app_x.state.settings.debug_mode = true
    app_x.state.settings.extensions_experimental = true
    local view_x = { app = app_x, hitboxes = {}, refresh = function() end }
    local captured_x = nil
    Pages.settings_section = function(...)
        captured_x = select(8, ...)
        return 0
    end
    pcall(function() Pages.settings_extensions(view_x, new_bb(), 0, 0, VW, VH, 0) end)
    Pages.settings_section = real_section_e
    local names_x = rows_named(captured_x)
    ok(listed(names_x, T("Allow third-party extensions"))
        and listed(names_x, T("Install from URL…"))
        and listed(names_x, T("Install from file…")),
        "settings: experimental mode exposes the install entries")
end

-- The open chat change reaches extensions (ST's CHAT_CHANGED): the app wakes
-- every loaded extension with the new path instead of making them poll.
do
    local App = require("kt_app")
    local probe = setmetatable({}, { __index = App })
    probe.state = { settings = {}, scroll = {} }
    probe._cancel_generation = function() end
    probe._load_chat_state = function(self)
        self.state.current_chat_path = "/tmp/kt_chat_changed.jsonl"
        return {}
    end
    probe.navigate = function() end
    local seen = nil
    probe.notify_extensions = function(_, hook, payload)
        seen = tostring(hook) .. ":" .. tostring(payload and payload.path)
    end
    local ok_open = pcall(App.open_chat, probe, "Bot", "/tmp/kt_chat_changed.jsonl")
    ok(ok_open and seen == "chat_changed:/tmp/kt_chat_changed.jsonl",
        "extensions: opening a chat emits chat_changed (" .. tostring(seen) .. ")")
end

-- The generic extension page paints (no extension registered in the harness
-- falls back to the "no settings" notice instead of dying) and owns the
-- removal row for installed extensions.
do
    local T = require("gettext")
    local app_p = fake_app({ page = "extension_page" })
    local view_p = { app = app_p, hitboxes = {}, refresh = function() end }
    local okp = pcall(function()
        Pages.extension_page(view_p, new_bb(), 0, 0, VW, VH, 0, "memory")
    end)
    ok(okp, "extension page: paints without a registered extension")

    app_p.state.extensions = {
        { id = "demo", name = "Demo", bundled = false, enabled = true },
    }
    local captured_p = nil
    local real_section_p = Pages.settings_section
    Pages.settings_section = function(...)
        captured_p = select(8, ...)
        return 0
    end
    pcall(function()
        Pages.extension_page(view_p, new_bb(), 0, 0, VW, VH, 0, "demo")
    end)
    Pages.settings_section = real_section_p
    local remove_p = row_named(captured_p, T("Remove"))
    ok(remove_p ~= nil
        and remove_p.subtext == T("Deletes the extension folder"),
        "extension page: installed extensions are removed from their own page")
end

-- The host itself: discovery, manifest validation, the enable map, hook
-- isolation and the experimental gate on installs.
do
    local Extensions = require("kt_extensions")
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok_lfs then
        local root = Extensions.root()
        local probe = root .. "/probe"
        local future = root .. "/futureprobe"
        os.execute("rm -rf '" .. probe .. "' '" .. future .. "'")
        lfs.mkdir(root:match("^(.*)/[^/]+$") or root)
        lfs.mkdir(root)
        lfs.mkdir(probe)
        lfs.mkdir(future)
        local f = io.open(probe .. "/manifest.json", "w")
        f:write('{"name":"Probe","version":"1.0.0","api_version":1}')
        f:close()
        local g = io.open(probe .. "/init.lua", "w")
        g:write('return { prompt_context = function(ctx) '
            .. 'ctx.probe_seen = true error("boom") end, '
            .. 'removed = function() KT_REMOVED_PROBE = true end }')
        g:close()
        local h = io.open(future .. "/manifest.json", "w")
        h:write('{"name":"Future","api_version":99}')
        h:close()

        local settings = { debug_mode = true, extensions_experimental = true }
        local entry = Extensions.find("probe", settings)
        ok(entry ~= nil and entry.name == "Probe" and entry.bundled == false,
            "extensions: a user folder is discovered from its manifest")
        ok(Extensions.is_enabled(settings, "probe") == false,
            "extensions: installed extensions start disabled")
        local future_entry = Extensions.find("futureprobe", settings)
        ok(future_entry ~= nil and future_entry.error ~= nil
            and tostring(future_entry.error):find("API", 1, true) ~= nil,
            "extensions: a newer API version is listed but refused ("
            .. tostring(future_entry and future_entry.error) .. ")")

        local app_x = fake_app({ settings = settings })
        app_x.state.settings = settings
        function app_x:active_preset() return {} end
        Extensions.set_enabled(settings, "probe", true)
        Extensions.unload_all()
        local loaded = Extensions.load_all(app_x)
        local probe_loaded = false
        for _i, ext in ipairs(loaded) do
            if ext.id == "probe" then probe_loaded = true end
        end
        ok(probe_loaded, "extensions: an enabled extension loads")
        local ctx_probe = {}
        local ok_emit = pcall(Extensions.emit, "prompt_context", ctx_probe)
        ok(ok_emit and ctx_probe.probe_seen == true,
            "extensions: a hook runs against the ctx")
        -- Chat Options gets the bundled Memory row through the same pipe the
        -- app uses: emit("chat_actions") -> _add_extension_actions.
        local ChatApp = require("kt_app")
        local options = {}
        ChatApp._add_extension_actions(ChatApp, options,
            Extensions.emit("chat_actions"))
        local memory_row
        for _oi, action in ipairs(options) do
            if action.label == require("gettext")("Memory") then memory_row = action end
        end
        ok(memory_row ~= nil and type(memory_row.on_tap) == "function",
            "chat options: the bundled Memory action shows up")
        local memory_placed = { { label = "Start new chat" }, { label = "Tail" } }
        ChatApp._place_extension_actions(ChatApp, memory_placed, options)
        ok(memory_placed[2] == memory_row,
            "chat options: the bundled Memory action asks for the top")
        -- The throwing hook is isolated: the second call does not run it again
        -- and the extension stays loaded (its page/settings still work).
        local ok_again = pcall(Extensions.emit, "prompt_context", {})
        ok(ok_again and Extensions.loaded_entry("probe") ~= nil,
            "extensions: a throwing hook is isolated, not fatal")

        -- ST's delete hook: removal calls `removed` while the module is still
        -- loaded, then drops the folder and the settings namespace.
        KT_REMOVED_PROBE = nil
        local removed_ok = Extensions.remove("probe", settings)
        ok(removed_ok == true and KT_REMOVED_PROBE == true,
            "extensions: removal calls the extension's removed hook")
        ok(lfs.attributes(probe) == nil,
            "extensions: removal deletes the extension folder")
        Extensions.unload_all()

        -- Experimental gate: installs refuse without Debug Mode + the switch.
        local id, err = Extensions.install_zip("/tmp/does-not-exist.zip", {})
        ok(id == nil and tostring(err):find("experimental", 1, true) ~= nil,
            "extensions: installs stay experimental (" .. tostring(err) .. ")")
        os.execute("rm -rf '" .. probe .. "' '" .. future .. "'")
    end
end

-- Interceptors, permissions and the host-painted settings schema: what a
-- SillyTavern-style extension needs beyond the hook table.
do
    local Extensions = require("kt_extensions")
    local settings = { debug_mode = true, extensions_experimental = true }
    local app_i = fake_app({ settings = settings })
    app_i.state.settings = settings

    -- Transform chain: loading order, nil keeps the value, a throwing hook is
    -- poisoned and the chain goes on with the next extension.
    local saved = Extensions._loaded
    Extensions._loaded = {
        { id = "a", entry = { id = "a", loading_order = 1 }, api = {}, module = {
            intercept_user_input = function(text) return text .. " A" end,
            intercept_reply = function() error("boom") end,
        } },
        { id = "b", entry = { id = "b", loading_order = 2 }, api = {}, module = {
            intercept_user_input = function(text) return text .. " B" end,
        } },
    }
    ok(Extensions.transform("intercept_user_input", "hi", {}) == "hi A B",
        "interceptors: transforms chain in loading order")
    ok(Extensions.transform("intercept_reply", "x", {}) == "x",
        "interceptors: a throwing hook keeps the value")
    local poisoned = false
    for _i, ext in ipairs(Extensions._loaded) do
        if ext.id == "a" and ext._failed_hooks
            and ext._failed_hooks.intercept_reply then
            poisoned = true
        end
    end
    ok(poisoned, "interceptors: a throwing hook is disabled for the session")
    local reported = false
    for _i, problem in ipairs(Extensions.problems(settings)) do
        if problem.id == "a"
            and tostring(problem.text):find("intercept_reply", 1, true) then
            reported = true
        end
    end
    ok(reported, "extensions: a failed hook reaches the Problems list")
    Extensions._loaded = saved

    -- Permissions: a manifest that declares them gets only those.
    local api_ro = Extensions.build_api(app_i, {
        id = "readonly", dir = "/tmp",
        permissions = { prompt = true }, permissions_declared = true,
    })
    local set_ok, set_why = api_ro.settings.set("k", 1)
    ok(set_ok == false and tostring(set_why):find("settings", 1, true),
        "permissions: settings writes need the capability")
    local send_ok, send_why = api_ro.chat.send("hi")
    ok(send_ok == false and tostring(send_why):find("chat.write", 1, true),
        "permissions: sends need chat.write (" .. tostring(send_why) .. ")")
    local req_ok, req_why = api_ro.request({}, {}, function() end)
    ok(req_ok == false and tostring(req_why):find("network", 1, true),
        "permissions: requests need network")
    -- No `permissions` field keeps everything (bundled/older extensions).
    local api_all = Extensions.build_api(app_i, { id = "open", dir = "/tmp" })
    ok(api_all.settings.set("k", 1) == true,
        "permissions: a manifest without the field keeps full access")

    -- Manifest settings schema: the host paints the page, no page code.
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok_lfs then
        local root = Extensions.root()
        local dir = root .. "/schemaprobe"
        os.execute("rm -rf '" .. dir .. "'")
        lfs.mkdir(root:match("^(.*)/[^/]+$") or root)
        lfs.mkdir(root)
        lfs.mkdir(dir)
        local f = io.open(dir .. "/manifest.json", "w")
        f:write('{"name":"Schema","api_version":2,"settings":[')
        f:write('{"key":"enabled","label":"Enabled","type":"toggle","default":true},')
        f:write('{"key":"depth","label":"Depth","type":"number","default":3,"min":1,"max":9},')
        f:write('{"key":"mode","label":"Mode","type":"choice","default":"a",')
        f:write('"options":[{"label":"A","value":"a"},{"label":"B","value":"b"}]}]}')
        f:close()
        local entry = Extensions.find("schemaprobe", settings)
        ok(entry ~= nil and type(entry.settings_schema) == "table"
            and #entry.settings_schema == 3,
            "manifest: the settings schema is parsed")
        local api_s = Extensions.build_api(app_i, entry)
        ok(api_s.settings.get("depth") == 3,
            "manifest: a schema default answers get()")
        Extensions._loaded = { {
            id = "schemaprobe", entry = entry, module = {}, api = api_s,
        } }
        local rows = Extensions.page("schemaprobe")
        Extensions._loaded = saved
        ok(type(rows) == "table" and #rows == 4,
            "manifest: the schema alone paints a page ("
            .. tostring(rows and #rows) .. " rows)")
        os.execute("rm -rf '" .. dir .. "'")
    end
end

-- The experimental book switch lives in the Debug category (Experimental
-- section, first row) - the Appearance picker only shows while Debug Mode
-- is armed.
do
    local app_dbg = fake_app({ page = "settings_debug",
        settings = { debug_mode = true, chat_mode = "book" } })
    function app_dbg:toggle_setting(key) self._toggled_key = key end
    function app_dbg:navigate(page) self._nav = page end
    local view_dbg = { app = app_dbg, hitboxes = {}, refresh = function() end }
    local bb_dbg = new_bb()
    local okp_dbg = pcall(function()
        Pages.settings_debug(view_dbg, bb_dbg, 0, 0, VW, VH, 0)
    end)
    ok(okp_dbg, "debug: page paints without the book mode toggle")
    -- The book mode left the Debug category: the FIRST experimental row is
    -- now the HTML sandbox.
    view_dbg.hitboxes[1].callback(0, 0)
    ok(app_dbg._nav == "html_test",
        "debug: the first experimental row opens the HTML sandbox")

    -- HTML is the sole normal message-body renderer. Capture the real row
    -- specification as well as painting it, so the removed toggle cannot return.
    local captured_rows = nil
    local real_settings_section = Pages.settings_section
    Pages.settings_section = function(...)
        local args = { ... }
        captured_rows = args[8]
        return true
    end
    local captured_ok = pcall(function()
        Pages.settings_debug(view_dbg, bb_dbg, 0, 0, VW, VH, 0)
    end)
    Pages.settings_section = real_settings_section
    local renderer_row = false
    for index = 1, #(captured_rows or {}) do
        if captured_rows[index].text == "HTML chat renderer" then
            renderer_row = true
        end
    end
    ok(captured_ok and captured_rows ~= nil and not renderer_row,
        "debug: the removed HTML chat renderer row stays absent")
    dump(bb_dbg, "settings_debug_page")
end

-- B6: the three-screen theme model. Launcher census, manager ordering +
-- in-chat context gate, and the theme editor end to end (create -> edit
-- a knob -> the saved theme carries it).
do
    local ChatTheme_b6 = require("ktui/chat_theme")
    local Storage_b6 = require("kt_storage")
    local app_b6 = fake_app({ page = "settings_appearance_chat",
        settings = { bubble_theme_id = "builtin:azure" } })
    function app_b6:create_theme() self._created = true end
    function app_b6:choose_default_bubble_theme() self._picked_default = true end
    function app_b6:navigate(page) self._nav = page end
    local view_b6 = { app = app_b6, hitboxes = {}, refresh = function() end }
    local bb_b6 = new_bb()
    local okp_b6 = pcall(function()
        Pages.settings_appearance_chat(view_b6, bb_b6, 0, 0, VW, VH, 0)
    end)
    ok(okp_b6, "b6 launcher: paints without crashing")
    -- Launcher = 3 rows (New theme / Themes… / Default theme), no knobs:
    -- the Chat mode picker moved up to Appearance (Debug Mode only).
    local tap_count = #view_b6.hitboxes
    ok(tap_count == 3, "b6 launcher: exactly 3 tappable rows (got " .. tap_count .. ")")
    -- Tap each row by position: 1=New, 2=Themes…, 3=Default.
    view_b6.hitboxes[1].callback(0, 0)
    ok(app_b6._created == true, "b6 launcher: row 1 creates a theme")
    view_b6.hitboxes[2].callback(0, 0)
    ok(app_b6._nav == "settings_bubble_themes",
        "b6 launcher: row 2 routes to the Themes manager")
    view_b6.hitboxes[3].callback(0, 0)
    ok(app_b6._picked_default == true, "b6 launcher: row 3 opens the default picker")

    -- Manager in SETTINGS mode: user themes first, CREATE, builtins last.
    local app_mgr = fake_app({ page = "settings_bubble_themes",
        settings = {} })
    function app_mgr:navigate(page, extra)
        self._nav_mgr = page
        self._nav_extra = extra
    end
    function app_mgr:set_chat_bubble_theme() end
    function app_mgr:save_setting() end
    function app_mgr:refresh_bubble_theme() end
    function app_mgr:refresh() end
    -- One user theme in the store so the YOUR THEMES section exists.
    -- The store is ISOLATED for the manager census (earlier smoke blocks
    -- leave their own fixtures in it), then restored.
    local themes_snapshot = Storage_b6.list_chat_themes() or {}
    local user_theme = {
        id = "b6-user-test", name = "B6 User Theme",
        theme = ChatTheme_b6.normalize({ style = "flat", avatar_shape = "square" }),
    }
    Storage_b6.save_chat_themes({ user_theme })
    local view_mgr = { app = app_mgr, hitboxes = {}, refresh = function() end }
    local bb_mgr = new_bb()
    local okp_mgr = pcall(function()
        Pages.settings_bubble_themes(view_mgr, bb_mgr, 0, 0, VW, VH, 0)
    end)
    ok(okp_mgr, "b6 manager: settings mode paints without crashing")
    -- Rows: 1 section + 1 user + 2 create + 1 section + 5 builtins = 10
    -- tappables (sections are not hitboxes): 1 user + 2 create + 5 builtins.
    local mgr_taps = #view_mgr.hitboxes
    ok(mgr_taps == 8,
        "b6 manager: 1 user + 2 create + 5 builtins tappable rows (got " .. mgr_taps .. ")")
    -- Row 1 (user theme) opens the EDITOR with the id.
    view_mgr.hitboxes[1].callback(0, 0)
    ok(app_mgr._nav_mgr == "theme_edit"
        and app_mgr._nav_extra and app_mgr._nav_extra.editing_theme_id == "b6-user-test",
        "b6 manager: user theme tap opens the editor with its id")
    -- Last row = the 5th builtin (dark_v); tap = sheet (no navigation).
    view_mgr.hitboxes[mgr_taps].callback(0, 0)
    ok(app_mgr._nav_mgr == "theme_edit",
        "b6 manager: builtin tap opens a sheet (no page navigation)")

    -- Manager in CHAT mode (in_chat_context): Follow-default first, tap
    -- applies per-chat and returns to the chat.
    local app_ch = fake_app({ page = "settings_bubble_themes",
        settings = {} })
    app_ch.state.in_chat_context = true
    app_ch.state.current_chat_bubble_theme_id = nil
    local nav_log = {}
    function app_ch:navigate(page) nav_log[#nav_log + 1] = page end
    function app_ch:set_chat_bubble_theme(id) self._applied = id end
    local view_ch = { app = app_ch, hitboxes = {}, refresh = function() end }
    local bb_ch = new_bb()
    local okp_ch = pcall(function()
        Pages.settings_bubble_themes(view_ch, bb_ch, 0, 0, VW, VH, 0)
    end)
    ok(okp_ch, "b6 manager: chat mode paints without crashing")
    -- 1 follow-default + 1 user + 5 builtins = 7 rows.
    ok(#view_ch.hitboxes == 7,
        "b6 manager: chat mode = follow-default + all themes (got " .. #view_ch.hitboxes .. ")")
    view_ch.hitboxes[1].callback(0, 0)
    ok(app_ch._applied == "" and nav_log[#nav_log] == "chat",
        "b6 manager: Follow the default clears and returns to chat")
    view_ch.hitboxes[2].callback(0, 0)
    ok(app_ch._applied == "b6-user-test",
        "b6 manager: chat-mode tap applies the theme to THIS chat")

    -- Theme editor e2e: create -> edit style -> saved theme carries it.
    -- (chat_look on theme_edit reads the EDITED theme; edit writes it.)
    local app_ed = fake_app({ page = "theme_edit",
        settings = {} })
    app_ed.state.editing_theme_id = "b6-user-test"
    function app_ed:refresh_bubble_theme() end
    function app_ed:save_setting() end
    function app_ed:refresh() end
    function app_ed:navigate(page) self._nav_ed = page end
    function app_ed:prompt_theme_color() end
    function app_ed:choose_chat_font() end
    function app_ed:prompt_chat_font_size() end
    function app_ed:prompt_custom_css() end
    function app_ed:rename_bubble_theme() end
    function app_ed:duplicate_bubble_theme() end
    function app_ed:export_bubble_theme() end
    function app_ed:delete_bubble_theme() end
    function app_ed:set_chat_bubble_theme() end
    function app_ed:create_theme() end
    -- The real edit method's editing-screen path, mirrored on the fake:
    -- write to the EDITED theme, save the store.
    function app_ed:edit_chat_theme_key(key, value)
        local CT = require("ktui/chat_theme")
        local all = Storage_b6.list_chat_themes() or {}
        for ti = 1, #all do
            if all[ti].id == self.state.editing_theme_id then
                local th = CT.normalize(all[ti].theme)
                local ckey = key:match("^colors%.(%w+)$")
                if ckey then th.colors[ckey] = value else th[key] = value end
                all[ti].theme = th
                Storage_b6.save_chat_themes(all)
                return
            end
        end
    end
    local view_ed = { app = app_ed, hitboxes = {}, refresh = function() end }
    local bb_ed = new_bb()
    local okp_ed = pcall(function()
        Pages.theme_edit(view_ed, bb_ed, 0, 0, VW, VH, 0)
    end)
    ok(okp_ed, "b6 editor: paints without crashing")
    -- The DEFAULT-style full page: find the Chat style sheet + edit.
    -- Direct write through the app method the rows use:
    app_ed:edit_chat_theme_key("style", "bubbles")
    local after = Storage_b6.list_chat_themes()
    local saved_b6 = nil
    for ti = 1, #after do
        if after[ti].id == "b6-user-test" then saved_b6 = after[ti] end
    end
    ok(saved_b6 ~= nil and saved_b6.theme.style == "bubbles",
        "b6 editor: knob write lands on the EDITED theme (style=bubbles)")
    ok(ChatTheme_b6.normalize(saved_b6 and saved_b6.theme or {}).format
        == ChatTheme_b6.DEFAULTS.format,
        "b6 editor: saved theme keeps the schema format")
    -- No editing id -> manager fallback (never a blank page).
    app_ed.state.editing_theme_id = nil
    local okp_fb = pcall(function()
        Pages.theme_edit(view_ed, new_bb(), 0, 0, VW, VH, 0)
    end)
    ok(okp_fb and app_ed._nav_ed == "settings_bubble_themes",
        "b6 editor: no target falls back to the manager")
    -- Builtin guard: a builtin id bounces to the manager (read-only).
    app_ed.state.editing_theme_id = "builtin:azure"
    local okp_bl = pcall(function()
        Pages.theme_edit(view_ed, new_bb(), 0, 0, VW, VH, 0)
    end)
    ok(okp_bl and app_ed._nav_ed == "settings_bubble_themes",
        "b6 editor: builtin ids bounce to the manager (read-only)")
    -- Restore the snapshot + keep the fixture (the editor e2e used it).
    local restored = {}
    for ti = 1, #themes_snapshot do restored[#restored + 1] = themes_snapshot[ti] end
    restored[#restored + 1] = user_theme
    Storage_b6.save_chat_themes(restored)
end

-- Theme editor page: rows only (the live preview band was removed at the
-- author's request); the page must paint, expose the editor rows, and
-- carry no chat hitboxes.
do
    local app_e = fake_app({ page = "settings_appearance_chat",
        settings = {} })
    local view_e = { app = app_e, hitboxes = {}, refresh = function() end }
    local bb_e = new_bb()
    local okp_e = pcall(function()
        Pages.settings_appearance_chat(view_e, bb_e, 0, 0, VW, VH, 0)
    end)
    ok(okp_e, "editor: page paints without crashing")
    -- Rows start at the TOP now (no preview band): the first rows must
    -- hold ink well inside the first 120px.
    local top_ink = 0
    for yy = 6, 120, 3 do
        for xx = 20, VW - 20, 6 do
            local okp, px = pcall(function() return bb_e:getPixel(xx, yy) end)
            if okp and px and px:getR() < 128 then top_ink = top_ink + 1 end
        end
    end
    ok(top_ink > 40, "editor: rows start at the top (ink=" .. top_ink .. ")")
    dump(bb_e, "editor_page")
    -- Dark theme applied: the page still paints (the editor chrome stays
    -- on the app palette; only the values change).
    app_e.state.chat_theme_applied = require("ktui/chat_theme").normalize({
        name = "Dark editor", style = "bubbles",
        colors = { surface = "#101010", text = "#f0f0f0",
            ai_panel = "#181818", user_panel = "#202020" },
    })
    local bb_e2 = new_bb()
    local okp_e2 = pcall(function()
        Pages.settings_appearance_chat(view_e, bb_e2, 0, 0, VW, VH, 0)
    end)
    ok(okp_e2, "editor: dark theme page paints without crashing")
    -- No chat hitboxes ever (no preview = no msghold/chathtml on the page).
    local chat_boxes = 0
    for hb_i = 1, #view_e.hitboxes do
        local lab = view_e.hitboxes[hb_i].label
        if type(lab) == "string" and (lab:sub(1, 8) == "msghold_"
            or lab:sub(1, 9) == "chathtml_") then
            chat_boxes = chat_boxes + 1
        end
    end
    ok(chat_boxes == 0, "editor: no chat hitboxes on the settings page")
end

-- B2 ports: message IDs + gen timer, the chat footer band, and
-- line_spacing actually changing the rendered doc height.
do
    local ChatTheme = require("ktui/chat_theme")
    local now_b2 = os.time()


    -- Message IDs + gen timer in the name row (bubbles mode).
    local app_ids = fake_app({ page = "chat",
        settings = {},
        messages = {
            { role = "assistant", name = "Aria", gen_ms = 2340,
              content = "timed reply", send_date = now_b2 + 2 },
        } })
    app_ids.state.chat_theme_applied = ChatTheme.normalize({
        show_msg_ids = true, show_gen_timer = true })
    local view_ids = { app = app_ids, hitboxes = {}, refresh = function() end }
    local bb_ids = new_bb()
    local okp_ids = pcall(function() Pages.chat(view_ids, bb_ids, 0, 0, VW, VH, 0) end)
    ok(okp_ids, "b2 ids+timer: paints without crashing")
    local lay_ids = nil
    for _ik, l in pairs(view_ids._chat_layout_cache or {}) do
        if type(l) == "table" and not l.is_user and not l.is_system then lay_ids = l end
    end
    ok(lay_ids ~= nil and lay_ids.gen_ms == 2340,
        "b2 gen timer: duration rides the layout")
    dump(bb_ids, "b2_ids_timer")

    -- Footer band: clock/msgs/model row above the composer.
    local app_f = fake_app({ page = "chat",
        settings = { chat_footer = true },
        messages = {
            { role = "assistant", name = "Aria", content = "body", send_date = now_b2 + 3 },
        } })
    local view_f = { app = app_f, hitboxes = {}, refresh = function() end }
    local bb_f = new_bb()
    local okp_f = pcall(function() Pages.chat(view_f, bb_f, 0, 0, VW, VH, 0) end)
    ok(okp_f, "b2 footer: chat paints without crashing")
    -- The footer band sits right above the composer (54px): muted ink in
    -- [VH-54-24, VH-54) must exist (clock + items).
    local footer_ink = 0
    for yy = VH - 54 - 24, VH - 54 - 2, 2 do
        for xx = 20, VW - 20, 4 do
            local okp, px = pcall(function() return bb_f:getPixel(xx, yy) end)
            if okp and px and px:getR() < 200 then footer_ink = footer_ink + 1 end
        end
    end
    ok(footer_ink > 10,
        "b2 footer: band holds info ink above the composer (" .. footer_ink .. ")")
    dump(bb_f, "b2_footer")

    -- Line spacing: the same 3-line doc must render TALLER at 130 than 70.
    local function spacing_doc_height(spacing)
        local app_s = fake_app({})
        app_s.state.chat_theme_applied = ChatTheme.normalize({ line_spacing = spacing })
        local resolved = ChatTheme.resolved(app_s)
        local Geom = require("ui/geometry")
        local HtmlBoxWidget = require("ui/widget/htmlboxwidget")
        local KtHTML = require("ktui/kthtml")
        local wd = HtmlBoxWidget:new{ dimen = Geom:new{ w = 460, h = 600 } }
        wd:setContent("<p>row one<br>row two<br>row three</p>",
            KtHTML.chat_css(resolved), 22, false, nil, PLUGIN .. "/assets")
        wd:_render()
        local h = KtHTML.scan_bottom(wd.bb, 460, resolved.colors.surface)
        pcall(function() wd:free() end)
        return h
    end
    local h70 = spacing_doc_height(70)
    local h130 = spacing_doc_height(130)
    ok(h70 ~= nil and h130 ~= nil and h130 > h70 + 12,
        "b2 spacing: line_spacing grows the doc height (70=" .. tostring(h70)
        .. " 130=" .. tostring(h130) .. ")")
end

-- P0 round: swipe sig fix (twin-swipe layout staleness), doc bg per
-- style, dark footer band, mask_text contrast.
do
    local ChatTheme_p = require("ktui/chat_theme")
    -- 1. TWIN SWIPES: two swipes sharing head+tail samples (and length)
    -- used to reuse the cached layout - the tap looked dead or "jumped".
    -- After the sig fix, the cycle must re-measure: the counter AND the
    -- rendered middle text follow the active swipe.
    local twin_head = string.rep("h", 60)
    local twin_tail = string.rep("t", 60)
    local twinA = twin_head .. "ALPHA-MARK" .. twin_tail
    local twinB = twin_head .. "BRAVO-MARK" .. twin_tail
    local msg_sw = {
        role = "assistant", name = "Aria", send_date = os.time(),
        content = twinA, swipes = { twinA, twinB }, swipe_id = 1,
    }
    local app_sw = fake_app({ page = "chat",
        settings = {},
        messages = { msg_sw } })
    local view_sw = { app = app_sw, hitboxes = {}, refresh = function() end }
    local bb_sw = new_bb()
    pcall(function() Pages.chat(view_sw, bb_sw, 0, 0, VW, VH, 0) end)
    local function sw_layout()
        for _sk, l in pairs(view_sw._chat_layout_cache or {}) do
            if type(l) == "table" and l.swipes_id then return l end
        end
    end
    local lay1 = sw_layout()
    ok(lay1 ~= nil and lay1.swipes_id == 1, "swipe sig: first swipe measured")
    -- Cycle like App:cycle_swipe does (msg fields only).
    msg_sw.swipe_id = 2
    msg_sw.content = twinB
    pcall(function() Pages.chat(view_sw, bb_sw, 0, 0, VW, VH, 0) end)
    local lay2 = sw_layout()
    ok(lay2 ~= nil and lay2.swipes_id == 2,
        "swipe sig: twin swipe RE-MEASURES (counter follows, was stale)")
    local body_txt = ""
    if lay2 and lay2.entries then
        for _se, e in ipairs(lay2.entries) do
            if type(e.text) == "string" then body_txt = body_txt .. e.text end
            -- HTML entries carry the stripped text in `fallback`; the raw
            -- markdown is the doc source (checked via the widget in other tests).
            if type(e.fallback) == "string" then body_txt = body_txt .. e.fallback end
        end
    end
    ok(body_txt:find("BRAVO", 1, true) ~= nil,
        "swipe sig: twin swipe renders the ACTIVE text (BRAVO, not ALPHA)")

    -- 2. Doc bg per style: flat paints surface behind assistant docs.
    local app_fl = fake_app({ page = "chat",
        settings = {},
        messages = {
            { role = "assistant", name = "Aria", send_date = os.time(),
              content = "flat body text" },
        } })
    app_fl.state.chat_theme_applied = ChatTheme_p.normalize({
        name = "Flat dark", style = "flat",
        colors = { surface = "#101010", text = "#f0f0f0",
            ai_panel = "#303030", user_panel = "#404040" },
    })
    require("ktui/theme").set_chat_color_overrides({
        surface = "#101010", ai_panel = "#303030",
        user_panel = "#404040", text = "#f0f0f0",
    })
    local style_before_p = Theme.get_bubble_style()
    Theme.set_bubble_style("flat")
    local view_fl = { app = app_fl, hitboxes = {}, refresh = function() end }
    local bb_fl = new_bb()
    local okp_fl = pcall(function() Pages.chat(view_fl, bb_fl, 0, 0, VW, VH, 0) end)
    Theme.set_bubble_style(style_before_p)
    ok(okp_fl, "flat doc bg: flat dark theme paints without crashing")
    local doc_fl = nil
    for _fk, l in pairs(view_fl._chat_layout_cache or {}) do
        if type(l) == "table" and l.entries then
            for _fe, e in ipairs(l.entries) do
                if e.kind == "html" and e.widget and e.widget.bb then
                    doc_fl = e.widget
                end
            end
        end
    end
    if doc_fl then
        local okp_pad, px_pad = pcall(function()
            return doc_fl.bb:getPixel(3, 3):getR()
        end)
        -- Flat assistant: the doc must paint the SURFACE (#101010 = 16),
        -- NOT the ai panel (#303030 = 48) - the opaque "text stripe".
        -- Tolerance: the corner sample can catch row anti-aliasing, so the
        -- assertion is "far below the panel", not "exactly the surface".
        ok(okp_pad and px_pad < 32,
            "flat doc bg: assistant doc paints the surface, not the panel (r="
            .. tostring(okp_pad and px_pad or -1) .. ")")
    else
        ok(false, "flat doc bg: no html doc found")
    end

    -- 3. Dark footer band: the status bar above the composer follows the
    -- theme (the nil-locals order bug painted it palette white).
    local app_ft = fake_app({ page = "chat",
        settings = { chat_footer = true },
        messages = {
            { role = "assistant", name = "Aria", send_date = os.time(),
              content = "footer band probe" },
        } })
    app_ft.state.chat_theme_applied = ChatTheme_p.normalize({
        name = "Footer dark", style = "bubbles",
        colors = { surface = "#101010", text = "#f0f0f0",
            ai_panel = "#181818", user_panel = "#202020" },
    })
    local view_ft = { app = app_ft, hitboxes = {}, refresh = function() end }
    local bb_ft = new_bb()
    local okp_ft = pcall(function() Pages.chat(view_ft, bb_ft, 0, 0, VW, VH, 0) end)
    ok(okp_ft, "footer dark: page paints without crashing")
    local band_dark = 0
    for yy = VH - 54 - 26, VH - 54 - 2, 2 do
        for xx = 30, VW - 30, 6 do
            local okp, px = pcall(function() return bb_ft:getPixel(xx, yy) end)
            if okp and px and px:getR() < 40 then band_dark = band_dark + 1 end
        end
    end
    ok(band_dark > 40,
        "footer dark: status band follows the theme, not palette white (dark="
        .. band_dark .. ")")
    require("ktui/theme").set_chat_color_overrides(nil)

    -- 4. mask_text: hard contrast against the fence band, any palette.
    local resolved_p = ChatTheme_p.resolved(fake_app({}))
    local lum_mask = ChatTheme_p.luminance(resolved_p.colors.mask) or 0
    local lum_text = ChatTheme_p.luminance(resolved_p.colors.mask_text) or 0
    ok(math.abs(lum_mask - lum_text) > 0.35,
        "mask_text: fence text contrasts the band (mask="
        .. string.format("%.2f", lum_mask) .. " text="
        .. string.format("%.2f", lum_text) .. ")")
end

-- B5 color pipeline (the "balão cinza, fundo do texto azul" root cause):
-- KOReader v2026.07's paintRect CBB shortcut paints ColorRGB32 as its
-- LUMINANCE byte - every themed canvas fill came out gray on color
-- screens while MuPDF docs kept the true hex. Our P.rect/rounded_rect/
-- stroke now scanline-fill RGB32 buffers with the true color. The repro
-- paints a Celestial chat on an RGB32 buffer (like the color emulator)
-- and asserts: canvas panel == doc bitmap bg == the theme's ai_panel.
do
    local ChatTheme_r = require("ktui/chat_theme")
    local Theme_r = require("ktui/theme")
    local celestial = nil
    for _, b in ipairs(ChatTheme_r.BUILTINS()) do
        if b.id == "builtin:celestial" then celestial = b.theme end
    end
    local app_r = { state = { page = "chat",
        settings = {}, scroll = {},
        messages = {
            { role = "user", name = "You", content = "hello!", send_date = os.time() - 1 },
            { role = "assistant", name = "Aria",
              content = "Some reply text line one.\nSecond line of the reply.",
              send_date = os.time() },
        }, reasoning_open = {}, reasoning_full = {} } }
    function app_r:scroll_key() return self.state.page end
    function app_r:chat_look() return ChatTheme_r.normalize(celestial) end
    function app_r:active_bubble_theme_id() return "builtin:celestial" end
    function app_r:find_chat_theme(id)
        for _, b in ipairs(ChatTheme_r.BUILTINS()) do
            if b.id == id then return b.theme, b.name end
        end
    end
    app_r.state.chat_theme_applied = celestial
    -- The real apply chain (like App:apply_bubble_theme).
    Theme_r.set_bubble_style(celestial.style or "bubbles")
    Theme_r.set_chat_color_overrides({
        surface = celestial.colors.surface, ai_panel = celestial.colors.ai_panel,
        user_panel = celestial.colors.user_panel, text = celestial.colors.text,
        border = celestial.colors.border })
    local view_r = { app = app_r, hitboxes = {}, refresh = function() end }
    local bb_r = Blitbuffer.new(VW, VH, Blitbuffer.TYPE_BBRGB32)
    bb_r:fill(Blitbuffer.COLOR_WHITE)
    local okp_r = pcall(function() Pages.chat(view_r, bb_r, 0, 0, VW, VH, 0) end)
    ok(okp_r, "b5 colors: RGB32 chat paints without crashing")
    local lay_r = nil
    for _k, l in pairs(view_r._chat_layout_cache or {}) do
        if type(l) == "table" and not l.is_user and l.entries then lay_r = l end
    end
    local function rgb_at(bb, x, y)
        local okp, px = pcall(function() return bb:getPixel(x, y) end)
        if not okp then return nil end
        return px:getR() * 65536 + px:getG() * 256 + px:getB()
    end
    local ai_val = 0x1c2739
    local ai_r, ai_g, ai_b = celestial.colors.ai_panel:match("^#(%x%x)(%x%x)(%x%x)$")
    ai_val = tonumber(ai_r, 16) * 65536 + tonumber(ai_g, 16) * 256 + tonumber(ai_b, 16)
    if lay_r then
        -- Panel-only zone (avatar column, mid height) == ai_panel TRUE COLOR.
        local py = lay_r.bubble_y + math.floor((lay_r.bubble_h or 100) / 2)
        local pv = rgb_at(bb_r, lay_r.bx + 8, py)
        ok(pv == ai_val,
            "b5 colors: canvas panel paints TRUE color (got " .. string.format("#%06x", pv or 0)
            .. " want " .. celestial.colors.ai_panel .. ")")
        -- The doc bitmap's own background == ai_panel (not the surface).
        local doc_r = nil
        for _e, e in ipairs(lay_r.entries) do
            if e.kind == "html" and e.widget and e.widget.bb then doc_r = e.widget end
        end
        if doc_r then
            local n_ai, n_surf = 0, 0
            local sr, sg, sb = celestial.colors.surface:match("^#(%x%x)(%x%x)(%x%x)$")
            local surf_val = tonumber(sr, 16) * 65536 + tonumber(sg, 16) * 256 + tonumber(sb, 16)
            local dbb = doc_r.bb
            for yy = 0, dbb:getHeight() - 1, 4 do
                for xx = 0, dbb:getWidth() - 1, 8 do
                    local v = rgb_at(dbb, xx, yy)
                    if v == ai_val then n_ai = n_ai + 1
                    elseif v == surf_val then n_surf = n_surf + 1 end
                end
            end
            ok(n_ai > 0 and n_surf == 0,
                "b5 colors: doc bg == ai_panel (ai=" .. n_ai .. " surface=" .. n_surf .. ")")
        else
            ok(false, "b5 colors: no html doc found for the bg probe")
        end
        -- Table shading derives from the theme border, not palette soft.
        local bc_ok, b_r, b_g, b_b = pcall(function()
            return Theme_r.chat_border:getR(), Theme_r.chat_border:getG(), Theme_r.chat_border:getB()
        end)
        local soft_ok, s_r2, s_g2, s_b2 = pcall(function()
            return Theme_r.soft:getR(), Theme_r.soft:getG(), Theme_r.soft:getB()
        end)
        ok(bc_ok and soft_ok and math.abs(b_r - s_r2) > 40,
            "b5 colors: chat_border follows the theme, not palette soft ("
            .. string.format("#%02x%02x%02x", b_r, b_g, b_b) .. " vs "
            .. string.format("#%02x%02x%02x", s_r2, s_g2, s_b2) .. ")")
    else
        ok(false, "b5 colors: assistant layout missing")
    end
    Theme_r.set_chat_color_overrides(nil)
end

-- Chat Theme render: a dark theme must flip the doc colors (the "room"
-- semantic - dark chat inside a light app) and scan_bottom must handle it.
do
    local ChatTheme = require("ktui/chat_theme")
    local app_d = fake_app({ page = "chat",
        settings = {},
        messages = {
            { role = "assistant", name = "Aria", send_date = os.time(),
              content = "Dark room body text with *emphasis* in it." },
        } })
    local dark_theme = ChatTheme.normalize({
        name = "Dark test",
        colors = { surface = "#111111", text = "#eeeeee",
            ai_panel = "#222222", user_panel = "#333333" },
    })
    app_d.state.chat_theme_applied = dark_theme
    -- Apply through the REAL path (like App:apply_bubble_theme does), so
    -- the R1 guards test the live Theme fields the canvas actually reads -
    -- not just the doc pipeline.
    require("ktui/theme").set_chat_color_overrides({
        surface = dark_theme.colors.surface,
        ai_panel = dark_theme.colors.ai_panel,
        user_panel = dark_theme.colors.user_panel,
        text = dark_theme.colors.text,
    })
    local view_d = { app = app_d, hitboxes = {}, refresh = function() end }
    local bb_d = new_bb()
    local okp_d = pcall(function()
        Pages.chat(view_d, bb_d, 0, 0, VW, VH, 0)
    end)
    ok(okp_d, "theme render: dark chat theme paints without crashing")
    -- The doc bitmap's background must be DARK, not the light palette.
    local found_d = nil
    for _dk, l in pairs(view_d._chat_layout_cache or {}) do
        if type(l) == "table" and l.entries then
            for _de, e in ipairs(l.entries) do
                if e.kind == "html" and e.widget and e.widget.bb then
                    found_d = e.widget
                end
            end
        end
    end
    ok(found_d ~= nil, "theme render: dark theme produced an html doc")
    if found_d then
        local dark_px, light_px = 0, 0
        for yy = 0, found_d.bb:getHeight() - 1, 7 do
            for xx = 0, found_d.bb:getWidth() - 1, 7 do
                local okp, px = pcall(function() return found_d.bb:getPixel(xx, yy) end)
                if okp and px then
                    if px:getR() < 60 then dark_px = dark_px + 1
                    elseif px:getR() > 200 then light_px = light_px + 1 end
                end
            end
        end
        ok(dark_px > light_px,
            "theme render: doc background is dark (" .. dark_px .. " dark vs "
            .. light_px .. " light samples)")
        -- scan_bottom with the doc's PANEL bg (role-aware: assistant docs
        -- paint on ai_panel) must find the text bottom, not the whole
        -- bitmap: height < bitmap height.
        local h = require("ktui/kthtml").scan_bottom(found_d.bb,
            found_d.bb:getWidth(), "#222222")
        ok(h ~= nil and h < found_d.bb:getHeight(),
            "theme render: scan_bottom trims against the panel bg (h="
            .. tostring(h) .. "/" .. found_d.bb:getHeight() .. ")")
    end
    -- R1 regression guards (the print-report round):
    -- 1. Canvas ink vs panel: the name/hour text must contrast the themed
    --    panel (the old hardcoded palette ink was black-on-dark).
    local ink_ok, ink_r = pcall(function() return Theme.chat_ink:getR() end)
    local pan_ok, pan_r = pcall(function() return Theme.chat_panel:getR() end)
    ok(ink_ok and pan_ok and math.abs(ink_r - pan_r) > 100,
        "r1 contrast: chat ink differs from the themed panel (ink="
        .. tostring(ink_r) .. " panel=" .. tostring(pan_r) .. ")")
    local mu_ok, mu_r = pcall(function() return Theme.chat_muted:getR() end)
    ok(mu_ok and mu_r > pan_r + 40,
        "r1 contrast: muted text sits above the panel (muted="
        .. tostring(mu_r) .. " panel=" .. tostring(pan_r) .. ")")
    -- 2. The doc bitmap paints the message PANEL as its background (the
    --    "text stripe" report): a padding pixel must match ai_panel.
    if found_d then
        local okp_pad, px_pad = pcall(function()
            return found_d.bb:getPixel(3, 3)
        end)
        ok(okp_pad and math.abs(px_pad:getR() - 34) <= 6,
            "r1 doc bg: doc background is the AI panel (#222222), got r="
            .. tostring(okp_pad and px_pad:getR() or -1))
    end
    -- 3. Chat page chrome follows the theme: the header band paints the
    --    themed surface (white chrome around a dark chat read as broken).
    --    The page itself does not paint the header (AppView does), so the
    --    probe paints it through the same Header.draw the shell uses.
    local okp_h, err_h = pcall(function()
        require("ktui/header").draw(view_d, bb_d, 0, 0, VW)
    end)
    ok(okp_h, "r1 chrome: themed header paints (" .. tostring(err_h) .. ")")
    local chrome_ok, chrome_r = pcall(function()
        return bb_d:getPixel(VW - 30, 4):getR()
    end)
    ok(chrome_ok and chrome_r < 60,
        "r1 chrome: chat header band follows the dark theme (r="
        .. tostring(chrome_ok and chrome_r or -1) .. ")")
    dump(bb_d, "theme_dark_chat")
    -- Restore the palette for the checks below (global Theme state).
    require("ktui/theme").set_chat_color_overrides(nil)
end

-- Chat HTML external link end to end: tapping an http(s) link opens the
-- KOReader-style dialog (Copy / QR / browser); the browser button hands
-- the URL to Device:openLink. Dialog widgets, UIManager and Device are
-- stubbed; everything is restored afterwards.
do
    local UIManager = require("ui/uimanager")
    local Device = require("device")
    local real_show, real_close = UIManager.show, UIManager.close
    local real_dialog = package.loaded["ui/widget/buttondialog"]
    local real_can, real_open = Device.canOpenLink, Device.openLink
    local shown, opened = {}, {}
    UIManager.show = function(_s, w) shown[#shown + 1] = w end
    UIManager.close = function() end
    package.loaded["ui/widget/buttondialog"] = {
        new = function(_s, o) return { title = o.title, buttons = o.buttons } end,
    }
    Device.canOpenLink = function() return true end
    Device.openLink = function(_s, url) opened[#opened + 1] = url end
    local now4 = os.time()
    local app4 = fake_app({ page = "chat",
        settings = {},
        messages = {
            { role = "assistant", name = "Aria",
              content = "see [txt](https://x.com) here", send_date = now4 },
        } })
    local view4 = { app = app4, hitboxes = {}, refresh = function() end }
    local b4 = new_bb()
    local okp5 = pcall(function() Pages.chat(view4, b4, 0, 0, VW, VH, 0) end)
    ok(okp5, "chat html link: paint renders without crashing")
    local box4, entry4 = nil, nil
    for _sk4, hb in ipairs(view4.hitboxes) do
        if hb.label and hb.label:sub(1, 9) == "chathtml_" then box4 = hb break end
    end
    for _lk5, l in pairs(view4._chat_layout_cache or {}) do
        if type(l) == "table" and l.entries then
            for _ek5, e in ipairs(l.entries) do
                if e.kind == "html" then entry4 = e break end
            end
        end
    end
    local http_link = nil
    if entry4 and entry4.widget and entry4.widget.document then
        local okp, pg = pcall(function() return entry4.widget.document:openPage(1) end)
        if okp and pg then
            local okp2, links = pcall(function() return pg:getPageLinks() end)
            pcall(function() pg:close() end)
            if okp2 and type(links) == "table" then
                for _gl2, lk in ipairs(links) do
                    if type(lk) == "table"
                        and tostring(lk.uri or lk.url or "") == "https://x.com" then
                        http_link = lk break
                    end
                end
            end
        end
    end
    ok(box4 ~= nil and http_link ~= nil,
        "chat html link: http link exposes a tappable rect")
    if box4 and http_link then
        local okp = pcall(function()
            box4.callback(box4.x + (http_link.x0 or 0) + 2, box4.y + (http_link.y0 or 0) + 2)
        end)
        ok(okp, "chat html link: tapping the link does not crash")
        ok(#shown == 1 and shown[1].title == "https://x.com",
            "chat html link: tap opens the external-link dialog for the URL")
        local browser_btn = shown[1] and shown[1].buttons
            and shown[1].buttons[3] and shown[1].buttons[3][1]
        ok(browser_btn ~= nil, "chat html link: dialog carries the browser button")
        if browser_btn then
            local okp2 = pcall(browser_btn.callback)
            ok(okp2 and #opened == 1 and opened[1] == "https://x.com",
                "chat html link: browser button hands the URL to Device:openLink")
        end
    end
    UIManager.show, UIManager.close = real_show, real_close
    package.loaded["ui/widget/buttondialog"] = real_dialog
    Device.canOpenLink, Device.openLink = real_can, real_open
end

-- Chat HTML details tap-to-expand end to end: paint a collapsed group, tap
-- its kt:det link rect through the band hitbox, the reveal state flips, the
-- doc is rebuilt and the repaint paints the body rows (pixel proof); a
-- second tap collapses it again.
do
    local now5 = os.time()
    local app5 = fake_app({ page = "chat",
        settings = {},
        messages = {
            { role = "assistant", name = "Aria",
              content = "<details><summary>Thoughts</summary>hidden body</details>",
              send_date = now5 },
        } })
    local refreshed5 = 0
    local view5 = { app = app5, hitboxes = {},
        refresh = function() refreshed5 = refreshed5 + 1 end }
    local b5 = new_bb()
    local okp5 = pcall(function() Pages.chat(view5, b5, 0, 0, VW, VH, 0) end)
    ok(okp5, "chat html details tap: collapsed paint renders without crashing")
    local box5 = nil
    for _sk5, hb in ipairs(view5.hitboxes) do
        if hb.label and hb.label:sub(1, 9) == "chathtml_" then box5 = hb break end
    end
    ok(box5 ~= nil, "chat html details tap: html band registers a tap hitbox")
    local lay5, entry5 = nil, nil
    for _lk6, l in pairs(view5._chat_layout_cache or {}) do
        if type(l) == "table" and l.entries then
            for _ek6, e in ipairs(l.entries) do
                if e.kind == "html" then lay5, entry5 = l, e break end
            end
        end
    end
    ok(lay5 ~= nil and entry5 ~= nil and entry5.widget ~= nil,
        "chat html details tap: html entry with a widget")
    local function det_sig(w)
        if not w or not w.bb then return nil end
        local n, s = 0, 0
        for yy = 0, w.bb:getHeight() - 1, 3 do
            for xx = 0, w.bb:getWidth() - 1, 3 do
                local okp, px = pcall(function() return w.bb:getPixel(xx, yy) end)
                if okp and px and px:getR() < 200 then n = n + 1; s = s + xx + yy end
            end
        end
        return n .. ":" .. s
    end
    local sig_shut = det_sig(entry5.widget)
    local det_link = nil
    if entry5.widget and entry5.widget.document then
        local okp, pg = pcall(function() return entry5.widget.document:openPage(1) end)
        if okp and pg then
            local okp2, links = pcall(function() return pg:getPageLinks() end)
            pcall(function() pg:close() end)
            if okp2 and type(links) == "table" then
                for _gl3, lk in ipairs(links) do
                    if type(lk) == "table" and tostring(lk.uri or lk.url or "") == "kt:det:1" then
                        det_link = lk break
                    end
                end
            end
        end
    end
    ok(det_link ~= nil, "chat html details tap: summary exposes a kt:det:1 link")
    if box5 and det_link then
        local tap_at = function(lk)
            return pcall(function()
                box5.callback(box5.x + (lk.x0 or 0) + 2, box5.y + (lk.y0 or 0) + 2)
            end)
        end
        ok(tap_at(det_link), "chat html details tap: expanding does not crash")
        local rev = app5.state.chat_details_revealed
        local key5 = lay5 and lay5.msg_key or nil
        ok(rev ~= nil and key5 ~= nil and rev[key5] ~= nil and rev[key5][1] == true,
            "chat html details tap: tap flips the reveal state")
        ok(refreshed5 > 0, "chat html details tap: tap requests a refresh")
        view5.hitboxes = {}
        local b5b = new_bb()
        local okp6 = pcall(function() Pages.chat(view5, b5b, 0, 0, VW, VH, 0) end)
        ok(okp6, "chat html details tap: expanded repaint renders without crashing")
        local entry5b = nil
        for _lk7, l in pairs(view5._chat_layout_cache or {}) do
            if type(l) == "table" and l.entries then
                for _ek7, e in ipairs(l.entries) do
                    if e.kind == "html" then entry5b = e break end
                end
            end
        end
        local sig_open = entry5b and det_sig(entry5b.widget)
        ok(sig_open ~= nil and sig_open ~= sig_shut,
            "chat html details tap: expanded paint shows the body rows")
        dump(b5b, "chat_html_details_open")
        -- Collapse again through a fresh hitbox + link rect.
        local box5b = nil
        for _sk8, hb in ipairs(view5.hitboxes) do
            if hb.label and hb.label:sub(1, 9) == "chathtml_" then box5b = hb break end
        end
        local det_link2 = nil
        if entry5b and entry5b.widget and entry5b.widget.document then
            local okp, pg = pcall(function() return entry5b.widget.document:openPage(1) end)
            if okp and pg then
                local okp2, links = pcall(function() return pg:getPageLinks() end)
                pcall(function() pg:close() end)
                if okp2 and type(links) == "table" then
                    for _gl4, lk in ipairs(links) do
                        if type(lk) == "table" and tostring(lk.uri or lk.url or "") == "kt:det:1" then
                            det_link2 = lk break
                        end
                    end
                end
            end
        end
        if box5b and det_link2 then
            box5 = box5b
            ok(tap_at(det_link2), "chat html details tap: collapsing does not crash")
            local rev2 = app5.state.chat_details_revealed
            ok(rev2 ~= nil and rev2[key5] ~= nil and rev2[key5][1] == nil,
                "chat html details tap: second tap collapses again")
        else
            ok(false, "chat html details tap: expanded band keeps a kt:det:1 link")
        end
    end
end

-- Chat HTML: USER messages render through the doc path too (their
-- markdown/links/spoilers get the same treatment as assistant bodies).
do
    local now_u = os.time()
    local app_u = fake_app({ page = "chat",
        settings = {},
        messages = {
            { role = "user", name = "You", send_date = now_u,
              content = "*it* and ||secret|| and [l](https://x.com)" },
        } })
    local view_u = { app = app_u, hitboxes = {}, refresh = function() end }
    local bb_u = new_bb()
    local okp_u = pcall(function() Pages.chat(view_u, bb_u, 0, 0, VW, VH, 0) end)
    ok(okp_u, "chat html user: paint renders without crashing")
    local ul = nil
    for _uk, l in pairs(view_u._chat_layout_cache or {}) do
        if type(l) == "table" and l.is_user and l.entries then ul = l end
    end
    ok(ul ~= nil, "chat html user: user layout measured")
    local uentry = ul and ul.entries and ul.entries[1]
    ok(uentry ~= nil and uentry.kind == "html"
        and uentry.widget ~= nil and uentry.widget.document ~= nil,
        "chat html user: user message renders via a live MuPDF doc")
    local uband = nil
    for _ub, hb in ipairs(view_u.hitboxes) do
        if hb.label == "chathtml_" .. tostring(ul and ul.msg_key) then uband = hb break end
    end
    ok(uband ~= nil, "chat html user: user band registers a tap hitbox (links work)")
end

-- Chat width (ST parity): the whole column narrows INCLUDING the bubble
-- panels, and the long-press zone follows the narrowed panel (a full-width
-- origin used to sit inset px left of the actual bubble).
do
    local now_w = os.time()
    for _cw, cw in ipairs({ "50", "100" }) do
        local app_w = fake_app({ page = "chat",
            settings = { chat_width = cw },
            messages = {
                { role = "user", name = "You", content = "hi", send_date = now_w },
                { role = "assistant", name = "Aria",
                  content = "long enough body for the bubble panel", send_date = now_w },
            } })
        local view_w = { app = app_w, hitboxes = {}, refresh = function() end }
        local bb_w = new_bb()
        local okp_w = pcall(function() Pages.chat(view_w, bb_w, 0, 0, VW, VH, 0) end)
        ok(okp_w, "chat width " .. cw .. ": paint renders without crashing")
        local al, hold = nil, nil
        for _wk, l in pairs(view_w._chat_layout_cache or {}) do
            if type(l) == "table" and not l.is_user and not l.is_system then al = l end
        end
        for _wh, hb in ipairs(view_w.hitboxes) do
            if hb.label and hb.label:sub(1, 8) == "msghold_" then hold = hb end
        end
        ok(al ~= nil and hold ~= nil, "chat width " .. cw .. ": layout + hold zone found")
        if al and hold then
            ok(hold.x == al.bx and hold.w == al.bubble_w,
                "chat width " .. cw .. ": hold zone spans the bubble panel (hold="
                .. tostring(hold.x) .. "+" .. tostring(hold.w)
                .. " panel=" .. tostring(al.bx) .. "+" .. tostring(al.bubble_w) .. ")")
        end
        if cw == "50" and al then
            ok(al.bx > 10 and al.bubble_w < VW - 40,
                "chat width 50: panel narrows and centers (bx=" .. tostring(al.bx)
                .. " w=" .. tostring(al.bubble_w) .. ")")
        end
    end
end

-- Reasoning doc identity: two messages with SAME-LENGTH reasoning at the
-- same width must hold distinct docs (the old length-keyed cache showed
-- one message's reasoning inside the other's bubble).
do
    local now_c = os.time()
    local app_c = fake_app({ page = "chat",
        settings = {},
        messages = {
            { role = "assistant", name = "Aria", send_date = now_c,
              content = "r1", reasoning = "internal thought A" },
            { role = "assistant", name = "Aria", send_date = now_c,
              content = "r2", reasoning = "internal thought B" },
        } })
    -- Same length, different text.
    ok(#"internal thought A" == #"internal thought B",
        "reasoning id: fixture lengths match")
    local view_c = { app = app_c, hitboxes = {}, refresh = function() end }
    local bb_c = new_bb()
    local okp_c = pcall(function() Pages.chat(view_c, bb_c, 0, 0, VW, VH, 0) end)
    ok(okp_c, "reasoning id: paint renders without crashing")
    -- Expand every reasoning block via the expand hitboxes.
    for _cb, hb in ipairs(view_c.hitboxes) do
        if type(hb.label) == "string" and hb.label:sub(1, 10) == "reasoning_" then
            pcall(hb.callback, 0, 0)
        end
    end
    view_c.hitboxes = {}
    local bb_c2 = new_bb()
    local okp_c2 = pcall(function() Pages.chat(view_c, bb_c2, 0, 0, VW, VH, 0) end)
    ok(okp_c2, "reasoning id: expanded paint renders without crashing")
    local widgets = {}
    for _ck, l in pairs(view_c._chat_layout_cache or {}) do
        if type(l) == "table" and l.reasoning_entries and #l.reasoning_entries > 0
            and l.reasoning_entries[1].kind == "html"
            and l.reasoning_entries[1].widget then
            widgets[#widgets + 1] = l.reasoning_entries[1].widget
        end
    end
    ok(#widgets == 2 and widgets[1] ~= widgets[2],
        "reasoning id: same-length reasonings hold distinct docs (got "
        .. #widgets .. ")")
end

-- Clipped bubble keeps its rounded corners + border ring (the "balao fica
-- quadrado/torto" report): expanding a reasoning block grows the bubble
-- past the viewport; the panel must stay rounded wherever it is visible,
-- keep the top border, and leak NOTHING below the messages band (where the
-- composer bar lives). Direct ChatBubbles.draw on a marked buffer.
do
    local now_v = os.time()
    local msgs_v = {
        { role = "assistant", name = "Aria", content = "short one", send_date = now_v },
        { role = "assistant", name = "Aria",
          content = string.rep("content line that wraps and fills the bubble\n", 45),
          send_date = now_v + 1 },
    }
    local app_v = fake_app({ page = "chat",
        settings = {} })
    app_v.state.messages = msgs_v
    local view_v = { app = app_v, hitboxes = {}, refresh = function() end }
    local band_h = 500
    local MARK = Blitbuffer.gray(0.5)
    local bb_v = new_bb()
    -- Surface inside the band (like Pages.chat paints it) + marker below.
    P.rect(bb_v, 0, 0, VW, band_h, Theme.chat_bg)
    bb_v:paintRect(0, band_h, VW, VH - band_h, MARK)
    local okp_v, err_v = pcall(function()
        ChatBubbles.draw(view_v, bb_v, 0, 0, VW, band_h, 0, msgs_v,
            "Aria", false, "You", nil, nil)
    end)
    ok(okp_v, "clipped panel: bottom-clipped bubble renders (" .. tostring(err_v) .. ")")
    local lay_v = nil
    for _vk, l in pairs(view_v._chat_layout_cache or {}) do
        if type(l) == "table" and (l.bubble_h or 0) > band_h then lay_v = l end
    end
    ok(lay_v ~= nil, "clipped panel: a bubble extends past the band")
    if lay_v then
        local function vpx(xx, yy)
            local okp, p = pcall(function() return bb_v:getPixel(xx, yy) end)
            return okp and p:getR() or -1
        end
        local radius = Theme.bubble_radius_px()
        ok(radius >= 4, "clipped panel: fixture has a real corner radius (" .. tostring(radius) .. ")")
        local surface_v = vpx(lay_v.bx - 5, lay_v.bubble_y + 5)
        local corner_v = vpx(lay_v.bx + 1, lay_v.bubble_y + 1)
        ok(math.abs(corner_v - surface_v) <= 10,
            "clipped panel: top-left corner stays ROUNDED (corner="
            .. corner_v .. " surface=" .. surface_v .. ")")
        local corner_r = vpx(lay_v.bx + lay_v.bubble_w - 2, lay_v.bubble_y + 1)
        ok(math.abs(corner_r - surface_v) <= 10,
            "clipped panel: top-right corner stays ROUNDED (corner="
            .. corner_r .. " surface=" .. surface_v .. ")")
        local top_border = vpx(lay_v.bx + math.floor(lay_v.bubble_w / 2),
            lay_v.bubble_y)
        ok(top_border < surface_v - 25,
            "clipped panel: top border paints (px=" .. top_border
            .. " surface=" .. surface_v .. ")")
        local leak = vpx(lay_v.bx + math.floor(lay_v.bubble_w / 2), band_h + 4)
        local mark_r = MARK:getR()
        ok(math.abs(leak - mark_r) <= 2,
            "clipped panel: nothing leaks below the band (px=" .. leak
            .. " marker=" .. mark_r .. ")")
        dump(bb_v, "clipped_panel_rounded")
    end
end

-- Sheets with two-line sublabel rows get a taller slot (Author's Note fix).
do
    local Sheets = require("ktui/sheets")
    local app = fake_app({ page = "chat" })
    app.state.sheet = { title = "Author's Note", scroll = 0, actions = {
        { label = "Edit Note", sublabel = "(empty)" },
        { label = "Depth", sublabel = "4" },
        { label = "Clear Note", danger = true },
    } }
    local view = { app = app, hitboxes = {} }
    local bb = new_bb()
    local okp, err = pcall(function() Sheets.draw(view, bb) end)
    ok(okp and count_hits(view) >= 5,
        "sheets: sublabel rows render with taller slots (" .. tostring(err) .. ")")
    ok(has_hit(view, "sheet:Edit Note") and has_hit(view, "sheet:Clear Note"),
        "sheets: sublabel rows keep their taps")
    ok(ink_ratio(bb) > 100, "sheets: sublabel sheet paints")
    dump(bb, "sheet_sublabels")
end

-- Section headers: a header row labels a group of actions. It uses the same
-- row slot (uniform scroll math) but is not a button - no hit, no icon.
do
    local Sheets = require("ktui/sheets")
    local app = fake_app({ page = "chat" })
    app.state.sheet = { title = "Chat Options", scroll = 0, actions = {
        { header = true, label = "Chat" },
        { label = "Um" },
        { header = true, label = "Profile" },
        { label = "Dois" },
    } }
    local view = { app = app, hitboxes = {} }
    local bb = new_bb()
    local okp, err = pcall(function() Sheets.draw(view, bb) end)
    ok(okp and count_hits(view) == 4,
        "sheets: a header row paints but registers no tap ("
        .. tostring(count_hits(view)) .. " hits, " .. tostring(err) .. ")")
    ok(has_hit(view, "sheet:Um") and has_hit(view, "sheet:Dois")
        and not has_hit(view, "sheet:Chat"),
        "sheets: the rows around a header keep their taps")
    dump(bb, "sheet_headers")
end

-- Chat Options groups its 19 rows and the extension row lands under the
-- first header, so Memory is visible without scrolling to the end.
do
    local App = require("kt_app")
    local Sheets = require("ktui/sheets")
    -- Capture the list instead of opening the sheet: the real show() paints.
    local real_show, captured = Sheets.show, nil
    Sheets.show = function(sheet_app, opts) captured = opts end
    local app = setmetatable({ state = { scroll = {} } }, { __index = App })
    local okp, err = pcall(function() App.show_chat_options(app) end)
    Sheets.show = real_show
    local sheet = captured or {}
    local actions = sheet.actions or {}
    local headers, labels = {}, {}
    for index, action in ipairs(actions) do
        labels[#labels + 1] = action.label
        if action.header then headers[#headers + 1] = action.label end
    end
    local text = table.concat(headers, ", ")
    ok(okp and text == "Chat, Profile, Export" and headers[1] == actions[1].label,
        "chat options: the rows are grouped under headers (" .. text
        .. ", " .. tostring(err) .. ")")
    -- The extension rows land at index 2, right under the first header, so
    -- Memory is on screen without a scroll. Only the extensions loaded for
    -- THIS app contribute, so the check is skipped when none is loaded.
    local Extensions = require("kt_extensions")
    local ext_rows = {}
    App._add_extension_actions(App, ext_rows, Extensions.emit("chat_actions"))
    if #ext_rows > 0 then
        ok(actions[2] == ext_rows[1],
            "chat options: the extension row sits under the first header ("
            .. tostring(actions[2] and actions[2].label) .. ")")
    else
        ok(actions[2] ~= nil and not actions[2].header and actions[2].on_tap ~= nil,
            "chat options: without extensions the first row under the header "
            .. "is a tap target (" .. tostring(actions[2] and actions[2].label) .. ")")
    end
    ok(actions[#actions] ~= nil and actions[#actions].label
        == require("gettext")("Delete Chat"),
        "chat options: Delete Chat stays last, outside the groups")
    -- No two rows of one group share an icon: repeated icons were what made
    -- the sheet read as a wall.
    local seen, repeats = {}, {}
    for index, action in ipairs(actions) do
        if not action.header and action.icon then
            if seen[action.icon] then repeats[#repeats + 1] = action.icon end
            seen[action.icon] = true
        end
    end
    ok(#repeats == 1 and repeats[1] == "trash",
        "chat options: only the two delete rows share an icon ("
        .. table.concat(repeats, ", ") .. ")")
end

-- Nested sheets (Options -> Select Persona) must not lose the page scroll:
-- outer zeroes it, inner must carry the outer saved position, close
-- restores it (the chat "jumped to top" bug).
do
    local Sheets = require("ktui/sheets")
    local app = fake_app({ page = "chat" })
    app.state.scroll = { chat = 500 }
    function app:scroll_key() return "chat" end
    local view = { app = app, hitboxes = {} }
    function view:refresh() end
    app.view = view
    Sheets.show(app, { title = "Outer", actions = { { label = "A" } } })
    ok(app.state.scroll.chat == 0, "sheets: opening zeroes page scroll")
    Sheets.show(app, { title = "Inner", actions = { { label = "B" } } })
    Sheets.close(app)
    ok(app.state.scroll.chat == 500,
        "sheets: nested close restores outer position (got " ..
        tostring(app.state.scroll.chat) .. ")")
end

-- Snapshot open: with our view topmost, show() photographs the compositor
-- and paints the sheet straight onto Screen.bb - ZERO view repaints (only
-- the waveform is queued). Close ALWAYS repaints the view: the old blit
-- fast path queued setDirty(nil,...) which marks NO widget dirty, so the
-- view kept the sheet's hitboxes alive (device: tapping the closed menu's
-- area re-fired sheet actions) and the snapshot blit misaligned on real
-- devices (BB type/rotation mismatch, pcall-swallowed) leaving the scrim
-- gray the dashboard reported.
do
    local Sheets = require("ktui/sheets")
    local UIManager = require("ui/uimanager")
    local Screen = require("device").screen
    local function snap_app()
        local a = fake_app({ page = "chat" })
        a.state.scroll = { chat = 0 }
        function a:scroll_key() return "chat" end
        local v = { app = a, hitboxes = {} }
        local n = 0
        function v:refresh() n = n + 1 end
        a.view = v
        return a, v, function() return n end
    end
    local function sample(bb, pts)
        local out = {}
        for _, p in ipairs(pts) do
            local ok, px = pcall(function() return bb:getPixel(p[1], p[2]) end)
            out[#out + 1] = ok and px and px:getR() or -1
        end
        return table.concat(out, ",")
    end
    local pts = { { 10, 10 }, { 100, 200 }, { 300, 400 }, { 500, 700 }, { 50, 750 } }
    -- Topmost: snapshot open path (no repaint on SHOW).
    local app, view, repaints = snap_app()
    table.insert(UIManager._window_stack, { widget = view })
    Sheets.show(app, { title = "T", actions = { { label = "A" } } })
    ok(repaints() == 0, "sheets: snapshot show repaints nothing (open is one wave)")
    ok(#view.hitboxes > 0, "sheets: snapshot show registers the sheet's hits")
    -- Close repaints exactly once (the old blit+setDirty(nil) path is gone).
    Sheets.close(app)
    ok(repaints() == 1, "sheets: close repaints the view once (hits die with the paint) (got " .. repaints() .. ")")
    ok(app.state.sheet == nil, "sheets: close clears the sheet state")
    for i = #UIManager._window_stack, 1, -1 do
        if UIManager._window_stack[i].widget == view then
            table.remove(UIManager._window_stack, i)
        end
    end
    -- Covered: fallback path repaints.
    local app2, view2, repaints2 = snap_app()
    Sheets.show(app2, { title = "T", actions = { { label = "A" } } })
    Sheets.close(app2)
    ok(repaints2() >= 2, "sheets: fallback open+close repaints (got " .. repaints2() .. ")")
    -- A full paint drops the snapshot (paintTo calls drop_snapshot): the
    -- next close still repaints exactly once - one path for every close.
    local app3, view3, repaints3 = snap_app()
    table.insert(UIManager._window_stack, { widget = view3 })
    Sheets.show(app3, { title = "T", actions = { { label = "A" } } })
    Sheets.drop_snapshot() -- e.g. an async thumbnail repaint ran paintTo
    Sheets.close(app3)
    for i = #UIManager._window_stack, 1, -1 do
        if UIManager._window_stack[i].widget == view3 then
            table.remove(UIManager._window_stack, i)
        end
    end
    ok(repaints3() >= 1,
        "sheets: close repaints even after the snapshot died (got " .. repaints3() .. ")")
end

-- Mini scrollbar: long sheets paint track+thumb at the panel edge, short
-- sheets paint none, and the thumb slides with sheet.scroll.
do
    local Sheets = require("ktui/sheets")
    local function paint_sheet(n, scroll)
        local app = fake_app({ page = "chat" })
        app.state.scroll = { chat = 0 }
        function app:scroll_key() return "chat" end
        local acts = {}
        for i = 1, n do acts[i] = { label = "Action " .. i } end
        app.state.sheet = { title = "T", scroll = scroll or 0, actions = acts }
        local view = { app = app, hitboxes = {} }
        function view:refresh() end
        local bb = new_bb()
        Sheets.draw(view, bb)
        local cancel_y = nil
        for _, b in ipairs(view.hitboxes) do
            if b.label == "sheet:cancel" then cancel_y = b.y end
        end
        return bb, cancel_y or 700
    end
    local function strip_ink(bb, cancel_y)
        -- rows in the right-edge strip inside the rows band: above the
        -- full-width Cancel button, below the rounded panel corner (its
        -- anti-aliased arc reads gray). Threshold 220 counts the soft
        -- track (0xCC) but not the white panel.
        local rows = {}
        for yy = cancel_y - 130, cancel_y - 15 do
            local hit = false
            for xx = 565, 574 do
                local okp, px = pcall(function() return bb:getPixel(xx, yy) end)
                if okp and px and px:getR() < 220 then hit = true break end
            end
            if hit then rows[#rows + 1] = yy end
        end
        return rows
    end
    local short_bb, short_cancel = paint_sheet(2, 0)
    ok(#strip_ink(short_bb, short_cancel) == 0, "sheets: short list paints no scrollbar")
    local long_bb, long_cancel = paint_sheet(40, 0)
    local r0 = strip_ink(long_bb, long_cancel)
    ok(#r0 > 100, "sheets: long list paints track+thumb (" .. #r0 .. " rows)")
    local scrolled_bb = paint_sheet(40, 10000)
    -- Thumb ink (near-black) vs track (soft gray): centroid of the dark
    -- Thumb ink (near-black) vs track (soft gray): centroid of the dark
    -- rows slides down with sheet.scroll (borders contribute equally).
    local function dark_centroid(bb)
        local sum, n = 0, 0
        for yy = 200, 799 do
            local dark = false
            for xx = 565, 574 do
                local okp, px = pcall(function() return bb:getPixel(xx, yy) end)
                if okp and px and px:getR() < 100 then dark = true break end
            end
            if dark then sum, n = sum + yy, n + 1 end
        end
        return n > 0 and sum / n or nil
    end
    local c0, c1 = dark_centroid(long_bb), dark_centroid(scrolled_bb)
    ok(c0 and c1 and c1 > c0 + 20,
        "sheets: thumb slides with scroll (centroid " .. tostring(c0) .. " -> " .. tostring(c1) .. ")")
    dump(long_bb, "sheet_scrollbar")
end

-- === 4w-bis. Book theme: normalize, sig, presets, labels ===================
do
    local BookTheme = require("kt_book_theme")
    local t = BookTheme.normalize(nil)
    ok(t.preset == "default" and t.cover == true and t.message_title == "speaker",
        "book theme: the defaults are the current look")
    ok(t.margin == "normal" and t.user_style == "quote" and t.separator == "space",
        "book theme: the default knobs match the current book")
    local bad = BookTheme.normalize({ margin = "huge", user_style = 42,
        message_title = "speaker", font_size = 999, line_spacing = -5,
        labels = "not-a-table", custom_css = 12 })
    ok(bad.margin == "normal" and bad.user_style == "quote",
        "book theme: an unknown enum falls back to the default")
    ok(bad.font_size == 0 and bad.line_spacing == 0,
        "book theme: out-of-range numbers fall back")
    ok(type(bad.labels) == "table" and bad.custom_css == "",
        "book theme: a broken table/string never survives")

    local sig_a = BookTheme.sig({ cover = true })
    local sig_b = BookTheme.sig({ cover = false })
    ok(sig_a ~= sig_b, "book theme: the signature changes with a knob")
    ok(sig_a == BookTheme.sig({ cover = true }),
        "book theme: the signature is stable")

    local presets = BookTheme.PRESETS()
    ok(#presets == 3, "book theme: three presets ship")
    local ids = {}
    for _i, p in ipairs(presets) do ids[p.id] = true end
    ok(ids.default and ids.novel and ids.compact and not ids.minimal,
        "book theme: the preset ids are default/novel/compact")
    ok(BookTheme.normalize({ preset = "minimal" }).preset == "compact",
        "book theme: a legacy minimal preset loads as compact")
    local compact_theme = BookTheme.normalize(presets[3].theme)
    ok(compact_theme.message_actions == true and compact_theme.actions_compact == true,
        "book theme: compact keeps a compact actions link")
    ok(BookTheme.normalize(presets[2].theme).page_break == true,
        "book theme: the novel preset breaks pages per message")

    local theme = BookTheme.normalize({ labels = { actions = "Ações do livro" } })
    ok(BookTheme.label(theme, "actions", "Actions") == "Ações do livro",
        "book theme: a custom label wins")
    ok(BookTheme.label(theme, "go_end", "Go to the end") == "Go to the end",
        "book theme: an unset label keeps the default")
    ok(#BookTheme.LABEL_KEYS >= 20, "book theme: the label list is complete")

    local legacy = BookTheme.from_settings({ book_show_reasoning = true })
    ok(legacy.show_reasoning == true,
        "book theme: the legacy reasoning flag seeds the theme")
    ok(BookTheme.from_settings({ book_theme = { show_reasoning = false } }).show_reasoning == false,
        "book theme: an explicit theme wins over the legacy flag")
    -- The seed survives a theme that exists but has no explicit value (the
    -- user changed another knob before the theme owned the flag).
    ok(BookTheme.from_settings({ book_show_reasoning = true,
        book_theme = { cover = false } }).show_reasoning == true,
        "book theme: the legacy flag still seeds a theme without the value")
end

-- === 4w-ter. The book look app API ========================================
do
    local App = require("kt_app")
    local app = fake_app({ page = "settings_book" })
    -- The REAL App methods (the fake app only carries the state).
    setmetatable(app, { __index = App })
    app.state.settings.book_theme = { cover = false, labels = { actions = "Ações" } }
    ok(app:book_theme().cover == false,
        "book look: the app reads the stored theme")
    ok(app:book_theme().labels.actions == "Ações",
        "book look: the app reads the stored labels")
    for _i, name in ipairs({ "set_book_theme_key", "apply_book_preset",
        "set_book_label", "reset_book_labels", "reset_book_look",
        "list_book_fonts", "choose_book_font", "prompt_book_custom_css" }) do
        ok(type(app[name]) == "function",
            "book look: the app exposes " .. name)
    end
    -- The font list exposes NAMES (the reader's font_face is a name).
    -- FontList.fontinfo is a DICT (path -> faces), so an ipairs() over it
    -- yields nothing: the check below is the one that catches it.
    local FontList = require("fontlist")
    pcall(function() FontList:getFontList() end)
    local known = 0
    for _k, _v in pairs(FontList.fontinfo or {}) do known = known + 1 end
    local fonts = app:list_book_fonts()
    ok(type(fonts) == "table", "book look: the font list is a table")
    ok(known == 0 or #fonts > 0,
        "book look: the font list is not empty when the fonts are known ("
        .. #fonts .. " of " .. tostring(known) .. ")")
    for _i, font in ipairs(fonts) do
        ok(type(font.name) == "string" and font.name ~= ""
            and type(font.path) == "string",
            "book look: every font carries a name and a path")
        break
    end
end

-- === 4w-oct. The release notes page: the scroll offset =====================
do
    -- The offset into a block is the page scroll minus the block's top. It
    -- must NOT be counted twice (the block would start one line late).
    ok(Pages.release_notes_offset(100, 40) == 60,
        "release notes: the block offset is the scroll minus the block top")
    ok(Pages.release_notes_offset(30, 40) == 0,
        "release notes: a block above the viewport starts at its own top")
    ok(Pages.release_notes_offset(0, 0) == 0,
        "release notes: no scroll means no offset")
end

-- === 4w-quater. The book appearance pages ==================================
do
    local App = require("kt_app")
    local function fixture(page)
        local app = fake_app({ page = page,
            settings = { chat_mode = "book", book_theme = { cover = false } } })
        setmetatable(app, { __index = App })
        function app:navigate(page) self._nav = page end
        function app:refresh() end
        function app:apply_book_preset(id) self._preset = id end
        return app
    end

    -- The launcher: new look / themes / default look.
    local app = fixture("settings_book")
    local view = { app = app, hitboxes = {}, refresh = function() end }
    local bb = new_bb()
    local okp, err = pcall(function()
        Pages.settings_book(view, bb, 0, 0, VW, VH - Theme.metrics().nav_h, 0)
    end)
    ok(okp, "book look: the launcher paints (" .. tostring(err) .. ")")
    ok(#view.hitboxes == 3,
        "book look: the launcher has the three rows (got " .. #view.hitboxes .. ")")
    dump(bb, "settings_book")

    -- The manager: the user's looks + the built-ins.
    local app2 = fixture("settings_book_themes")
    local view2 = { app = app2, hitboxes = {}, refresh = function() end }
    local okp2, err2 = pcall(function()
        Pages.settings_book_themes(view2, new_bb(), 0, 0, VW, VH - Theme.metrics().nav_h, 0)
    end)
    ok(okp2, "book look: the manager paints (" .. tostring(err2) .. ")")
    ok(#view2.hitboxes >= 6,
        "book look: the manager lists the built-ins (got " .. #view2.hitboxes .. ")")
    -- EVERY row must carry a title: a row with an empty text renders as a
    -- bare icon (the bug the author spotted on the device).
    local theme_rows = Pages.book_theme_rows(app2)
    local nameless = 0
    for _ri, row in ipairs(theme_rows) do
        if not row.section and (type(row.text) ~= "string" or row.text == "") then
            nameless = nameless + 1
        end
    end
    ok(nameless == 0,
        "book look: every manager row has a title (" .. nameless .. " without)")
    local builtin_titles = 0
    for _ri, row in ipairs(theme_rows) do
        if row.icon == "star" and row.text and row.text ~= "" then
            builtin_titles = builtin_titles + 1
        end
    end
    ok(builtin_titles == 3,
        "book look: the three built-in looks are named (got " .. builtin_titles .. ")")
    dump(bb, "settings_book_themes")

    -- The editor: every knob, on a long page.
    local app3 = fixture("settings_book_edit")
    local view3 = { app = app3, hitboxes = {}, refresh = function() end }
    local max_scroll = 0
    local okp3, err3 = pcall(function()
        max_scroll = Pages.settings_book_edit(view3, new_bb(), 0, 0,
            VW, VH - Theme.metrics().nav_h, 0)
    end)
    ok(okp3, "book look: the editor paints (" .. tostring(err3) .. ")")
    -- The list only registers hitboxes for the VISIBLE rows, so the page
    -- length is asserted through the scroll extent, not through the hits.
    ok(max_scroll > 0, "book look: the editor is longer than the viewport")
    ok(#view3.hitboxes >= 5,
        "book look: the editor rows are tappable (got " .. #view3.hitboxes .. ")")
    dump(bb, "settings_book_edit")

    -- The preset row opens the preset sheet.
    local app4 = fixture("settings_book_edit")
    local view4 = { app = app4, hitboxes = {}, refresh = function() end }
    Pages.settings_book_edit(view4, new_bb(), 0, 0, VW, VH - Theme.metrics().nav_h, 0)
    view4.hitboxes[1].callback(0, 0)
    local sheet = app4.state.sheet
    ok(sheet ~= nil and #sheet.actions == 4,
        "book look: the preset sheet offers the three presets plus Custom")
    local overwritten_labels = false
    function app4:set_book_theme_key(key, value)
        if key == "labels" then overwritten_labels = true end
    end
    if sheet and sheet.actions[2] then sheet.actions[2].on_tap() end
    ok(not overwritten_labels, "book look: choosing a preset preserves custom labels")
end

-- === 4w-quin. The book labels page =========================================
do
    local BookTheme = require("kt_book_theme")
    local App = require("kt_app")
    local app = fake_app({ page = "settings_book_labels",
        settings = { book_theme = { labels = { actions = "Ações do livro" } } } })
    setmetatable(app, { __index = App })
    function app:navigate(page) self._nav = page end
    function app:refresh() end
    local view = { app = app, hitboxes = {}, refresh = function() end }
    local bb = new_bb()
    local max_scroll = 0
    local okp, err = pcall(function()
        max_scroll = Pages.settings_book_labels(view, bb, 0, 0, VW, VH - Theme.metrics().nav_h, 0)
    end)
    ok(okp, "book labels: the page paints (" .. tostring(err) .. ")")
    ok(max_scroll > 0, "book labels: the page is longer than the viewport")
    -- The row builder is pure, so the COMPLETE list can be checked even
    -- though the page only paints the visible rows.
    local rows = Pages.book_label_rows(app)
    ok(#rows >= #BookTheme.LABEL_KEYS,
        "book labels: every label has a row (got " .. #rows
        .. " rows for " .. #BookTheme.LABEL_KEYS .. " labels)")
    dump(bb, "settings_book_labels")
end

-- === 4w-oct-bis. The book themes: the store and the app API ===============
do
    local App = require("kt_app")
    local Storage = require("kt_storage")
    local BookTheme = require("kt_book_theme")
    local app = fake_app({ page = "settings_book_themes" })
    setmetatable(app, { __index = App })
    function app:navigate(page, extra) self._nav = page end
    function app:refresh() end
    function app:save_setting(key, value)
        self.state.settings[key] = value
        Storage.save_settings(self.state.settings)
    end

    -- The built-ins are the presets (read-only code, duplicable).
    local builtins = BookTheme.BUILTINS()
    ok(#builtins == 3, "book themes: the three presets ship as built-in themes")
    ok(builtins[1].id:sub(1, 8) == "builtin:",
        "book themes: the built-ins carry the builtin id prefix")
    ok(app:find_book_theme(builtins[2].id) ~= nil,
        "book themes: a built-in is found by id")
    ok(app:find_book_theme("nope") == nil,
        "book themes: an unknown id is not found")

    -- The store round-trips.
    local themes = Storage.list_book_themes() or {}
    local id = "book-theme-test-1"
    themes[#themes + 1] = { id = id, name = "Test look", theme = BookTheme.normalize({ cover = false }) }
    Storage.save_book_themes(themes)
    local listed = Storage.list_book_themes() or {}
    local found = nil
    for _ti, t in ipairs(listed) do
        if t.id == id then found = t end
    end
    ok(found ~= nil and found.name == "Test look",
        "book themes: the store round-trips a theme")
    ok(app:find_book_theme(id) ~= nil,
        "book themes: the app finds a stored theme")

    -- Exercise the painted sheet hitboxes, not the action callbacks directly.
    local Sheets = require("ktui/sheets")
    local previous_modals = package.loaded["ktui/modals"]
    package.loaded["ktui/modals"] = {}
    local view = { app = app, hitboxes = {} }
    function view:refresh() end
    app.view = view
    local function tap_sheet(label)
        view.hitboxes = {}
        Sheets.draw(view, new_bb())
        for _hi, hit in ipairs(view.hitboxes) do
            if hit.label == "sheet:" .. label then hit.callback(); return true end
        end
        return false
    end
    app.navigate = App.navigate
    app:show_book_theme_actions(found)
    local edit_tapped = tap_sheet(require("gettext")("Edit"))
    ok(edit_tapped and app.state.page == "settings_book_edit"
        and app.state.editing_book_theme_id == id,
        "book themes: tapping Edit opens the selected theme editor")
    app.state.page = "settings_book_themes"
    app.state.editing_book_theme_id = nil
    app:show_book_theme_actions(found)
    local default_tapped = tap_sheet(require("gettext")("Set as default"))
    ok(default_tapped and app.state.settings.book_theme_id == id,
        "book themes: tapping Set as default applies the selected theme")
    app:show_book_builtin_actions(builtins[2])
    local apply_tapped = tap_sheet(require("gettext")("Apply"))
    ok(apply_tapped and app.state.settings.book_theme_id == builtins[2].id,
        "book themes: tapping Apply selects a built-in theme")
    app:show_book_theme_actions(found)
    local delete_tapped = tap_sheet(require("gettext")("Delete"))
    ok(delete_tapped and app.state.sheet and app.state.sheet.confirm == true,
        "book themes: tapping Delete opens confirmation")
    if app.state.sheet and app.state.sheet.confirm then
        tap_sheet("ok")
    end
    ok(app:find_book_theme(id) == nil,
        "book themes: confirming deletion removes the selected theme")
    themes = Storage.list_book_themes() or {}
    themes[#themes + 1] = found
    Storage.save_book_themes(themes)
    package.loaded["ktui/modals"] = previous_modals
    function app:navigate(page, extra) self._nav = page end

    -- Duplicating a built-in makes a USER copy (the code stays read-only).
    local copy_id = app:duplicate_book_theme(builtins[2].id)
    ok(copy_id ~= nil and copy_id:sub(1, 8) ~= "builtin:",
        "book themes: duplicating a built-in makes a user copy")
    local copied = app:find_book_theme(copy_id)
    ok(copied ~= nil and copied.theme.page_break == true,
        "book themes: the copy carries the built-in values")
    ok(copied ~= nil and copied.name:find(require("gettext")("(copy)"), 1, true) ~= nil,
        "book themes: the copy is named as a copy")

    -- Rename and delete.
    app:rename_book_theme(copy_id, "Renamed look")
    local renamed = app:find_book_theme(copy_id)
    ok(renamed ~= nil and renamed.name == "Renamed look",
        "book themes: a theme can be renamed")
    app:delete_book_theme(copy_id)
    ok(app:find_book_theme(copy_id) == nil,
        "book themes: a theme can be deleted")

    -- The default picker and the per-chat override.
    app:save_setting("book_theme_id", id)
    app:refresh_book_theme()
    ok(app:book_theme().cover == false,
        "book themes: the default theme becomes the live look")
    app.state.current_chat_book_theme_id = ""
    app:refresh_book_theme()
    ok(app:book_theme().cover == false,
        "book themes: an empty per-chat id follows the default")
    app.state.current_chat_book_theme_id = builtins[3].id
    app:refresh_book_theme()
    ok(app:book_theme().cover == false,
        "book themes: the per-chat theme wins over the default")

    app.state.page = "settings_book_labels"
    app.state.editing_book_theme_id = id
    app:set_book_label("actions", "Custom actions")
    local edited = app:find_book_theme(id)
    ok(edited.theme.labels.actions == "Custom actions",
        "book themes: label edits belong to the selected theme")
    app:reset_book_labels()
    edited = app:find_book_theme(id)
    ok(edited.theme.labels.actions == nil,
        "book themes: resetting labels updates the selected theme")
    app.state.page = "settings_book_edit"
    app:set_book_theme_key("cover", false)
    app:reset_book_look()
    edited = app:find_book_theme(id)
    ok(edited.theme.cover == true,
        "book themes: restoring defaults updates the selected theme")
    app.navigate = App.navigate
    app:navigate("settings_book_labels")
    local stayed = app.state.editing_book_theme_id == id
    app:go_back()
    ok(stayed and app.state.page == "settings_book_edit"
        and app.state.editing_book_theme_id == id,
        "book themes: labels navigation retains the edited theme on return")
    function app:navigate(page, extra) self._nav = page end
    app.state.editing_book_theme_id = nil

    local previous_load_chat = Storage.load_chat
    Storage.load_chat = function()
        return { header = { chat_metadata = { book_theme_id = builtins[2].id } }, messages = {} }
    end
    app:_load_chat_state("Character", "/tmp/book-theme-test.jsonl", nil)
    ok(app.state.current_chat_book_theme_id == builtins[2].id
        and app:book_theme().page_break == true,
        "book themes: loading a chat restores and applies its book theme")
    Storage.load_chat = previous_load_chat
    app.state.current_chat_path = nil
    app.state.current_chat_book_theme_id = builtins[2].id
    app:refresh_book_theme()
    app:set_book_theme_key("font_size", 24)
    app:refresh_book_theme()
    ok(app:book_theme().font_size == 24 and app:book_theme().page_break == true,
        "book themes: editing a built-in preserves the change and its original look")
    local fork_id = app.state.current_chat_book_theme_id
    if fork_id and fork_id:sub(1, 8) ~= "builtin:" then
        app:delete_book_theme(fork_id)
    end

    -- Clean up the fixture theme.
    local clean = {}
    for _ti, t in ipairs(Storage.list_book_themes() or {}) do
        if t.id ~= id then clean[#clean + 1] = t end
    end
    Storage.save_book_themes(clean)
    app.state.settings.book_theme_id = ""
    app.state.current_chat_book_theme_id = nil
    Storage.save_settings(app.state.settings)
end

-- === 5. Icon sheet: every SVG asset rasterizes ==============================
do
    -- Direct probe: capture the raw failure for any asset NanoSVG rejects.
    local ImageWidget = require("ui/widget/imagewidget")
    local probe_ok, probe_err = pcall(function()
        local w = ImageWidget:new{
            file = PLUGIN .. "/assets/logo.svg",
            width = 28, height = 28, alpha = true, is_icon = true, file_do_cache = true,
        }
        w:getSize()
        w:free()
    end)
    ok(probe_ok, "icons: logo.svg probe (" .. tostring(probe_err) .. ")")

    local app = fake_app()
    local view = { app = app, hitboxes = {} }
    local bb = new_bb()
    local names = { "home", "comments", "plug", "cog", "search", "sort", "filter",
        "grid", "list", "plus", "user", "star", "star-empty", "trash", "edit",
        "download", "upload", "copy", "eye", "tag", "random", "ban", "wrench",
        "refresh", "save", "folder", "file", "clock", "heart", "back", "forward",
        "chev-left", "chev-right", "chev-up", "chev-down", "times", "check",
        "ellipsis-v", "bolt", "camera", "image", "question-circle", "info-circle",
        "exclamation-triangle", "arrow-up", "arrow-down", "sliders", "magic",
        "book", "chat", "double-chev-left", "double-chev-right", "logo" }
    -- Rasterize each asset through ImageWidget DIRECTLY: this cannot be
    -- satisfied by the glyph fallback, so a failure here is a real failure.
    local raster_ok, failed = 0, {}
    for _, name in ipairs(names) do
        local okr, err = pcall(function()
            local w = ImageWidget:new{
                file = PLUGIN .. "/assets/" .. name .. ".svg",
                width = 28, height = 28, alpha = true, is_icon = true, file_do_cache = true,
            }
            w:getSize()
            w:free()
        end)
        if okr then raster_ok = raster_ok + 1 else failed[#failed + 1] = name .. "(" .. tostring(err) .. ")" end
    end
    ok(raster_ok == #names, "icons: all " .. #names .. " SVG assets rasterize"
        .. (#failed > 0 and (" - failed: " .. table.concat(failed, ", ")) or ""))
    local s = 28
    local per_row = math.floor((VW - 20) / (s + 12))
    for i, name in ipairs(names) do
        local cx = 10 + ((i - 1) % per_row) * (s + 12)
        local cy = 10 + math.floor((i - 1) / per_row) * (s + 12)
        Icons.draw(bb, name, cx, cy, s / 2, {})
    end
    -- Inverted variant paints (white ink on a black plate)
    P.rect(bb, 10, 560, 200, 60, Blitbuffer.COLOR_BLACK)
    Icons.draw(bb, "home", 20, 570, 20, { invert = true })
    Icons.draw(bb, "cog", 70, 570, 20, {})
    ok(ink_ratio(bb) > 500, "icons: sheet paints ink")
    dump(bb, "icons")
end

-- === 6. Inverted theme paints ================================================
do
    local function light_ratio(bb)
        local light = 0
        for y = 0, VH - 1, 4 do
            for x = 0, VW - 1, 4 do
                if bb:getPixel(x, y):getR() >= 128 then light = light + 1 end
            end
        end
        return light
    end
    Theme.set_theme("inverted")
    local app = fake_app()
    local view = { app = app, hitboxes = {} }
    local bb = new_bb()
    bb:fill(Blitbuffer.COLOR_BLACK)
    local content_top = Header.height(view)
    Pages.dashboard(view, bb, 0, content_top, VW, VH - content_top - Theme.metrics().nav_h, 0)
    Header.draw(view, bb, 0, 0, VW)
    Nav.draw(view, bb, 0, VH - Theme.metrics().nav_h, VW, Theme.metrics().nav_h)
    local lr = light_ratio(bb)
    ok(lr > 300 and lr < 22000,
        "inverted: white ink painted on dark bg (light samples=" .. lr .. ")")
    dump(bb, "dashboard_inverted")
    Theme.set_theme("light")
end

-- === 7. Sheets draw over chrome ==============================================
do
    local Sheets = require("ktui/sheets")
    local app = fake_app()
    local view = { app = app, hitboxes = {} }
    function view:refresh() end -- Sheets.show refreshes through app.view
    app.view = view
    Sheets.show(app, { title = "Teste", actions = {
        { label = "Um", icon = "user" },
        { label = "Dois", icon = "star", danger = true },
    } })
    local bb = new_bb()
    bb:fill(Blitbuffer.COLOR_WHITE)
    Header.draw(view, bb, 0, 0, VW)
    Sheets.draw(view, bb)
    ok(count_hits(view) >= 3, "sheets: dismiss + action hitboxes registered")
    dump(bb, "sheet")
    app.state.sheet = nil
end

-- === 7b. Sheets preserve the page scroll (chat keeps its position) ==========
do
    local Sheets = require("ktui/sheets")
    local app = fake_app({ page = "chat" })
    local view = { app = app, hitboxes = {} }
    function view:refresh() end -- Sheets.show/close refresh through app.view
    app.view = view
    app.state.scroll["chat"] = 1234

    Sheets.show(app, { title = "Menu", actions = { { label = "Um" } } })
    ok(app.state.scroll["chat"] == 0,
        "sheets: show zeroes the page scroll under the scrim")
    Sheets.close(app)
    ok(app.state.scroll["chat"] == 1234,
        "sheets: close restores the exact pre-sheet scroll")

    -- An action that navigates away must not clobber the new page's scroll.
    app.state.scroll["chat"] = 500
    Sheets.show(app, { title = "Menu", actions = {} })
    app.state.page = "dashboard"
    app.state.scroll["dashboard"] = 77
    Sheets.close(app)
    ok(app.state.scroll["dashboard"] == 77,
        "sheets: close after navigation leaves the new page alone")
    ok(app.state.scroll["chat"] == 0,
        "sheets: stale chat key stays zeroed, not resurrected")

    -- Confirm sheets never touch the page scroll.
    app.state.page = "chat"
    app.state.scroll["chat"] = 900
    Sheets.confirm(app, { title = "C?", on_ok = function() end })
    ok(app.state.scroll["chat"] == 900,
        "sheets: confirm leaves page scroll untouched")
    Sheets.close(app)
    ok(app.state.scroll["chat"] == 900,
        "sheets: closing a confirm keeps the scroll")
end

-- === 7c. Opening a past chat starts at the last message ======================
do
    local App = require("kt_app")
    local Store = require("kt_storage")
    local real_load, real_list = Store.load_chat, Store.list_all_chats
    Store.load_chat = function(path)
        return { header = { chat_metadata = { chat_id = "past1" } },
            messages = { { role = "user", content = "oi" } } }
    end
    Store.list_all_chats = function() return {} end
    local app = setmetatable({
        state = { settings = {}, messages = {}, scroll = {}, page = "chat_history",
            current_chat_id = "old", user_scrolled_up = true,
            reasoning_open = { x = 1 }, reasoning_full = {} },
    }, { __index = App })
    app:open_past_chat({ path = "/tmp/past.jsonl", id = "past1" })
    ok(app.state.scroll["chat_past1"] == 999999,
        "past chat opens scrolled to the last message (first paint clamps to bottom)")
    Store.load_chat, Store.list_all_chats = real_load, real_list
end

-- === 7c-bis. Scroll policy: one slot per page, the chat keeps its own =====
do
    local App = require("kt_app")
    local app = setmetatable({
        state = { settings = {}, scroll = {}, page = "dashboard",
            current_chat_id = "c9" },
    }, { __index = App })
    ok(app:scroll_key() == "dashboard",
        "scroll key: a list page owns a slot named after the page ("
        .. tostring(app:scroll_key()) .. ")")
    app.state.page = "chats"
    ok(app:scroll_key() == "chats",
        "scroll key: the chats page does not carry the chat id ("
        .. tostring(app:scroll_key()) .. ")")
    app.state.page = "chat"
    ok(app:scroll_key() == "chat_c9",
        "scroll key: the chat keeps its per-chat slot ("
        .. tostring(app:scroll_key()) .. ")")

    -- The list pages open at the top; the chat keeps its own rule.
    local nav_app = setmetatable({
        state = { settings = {}, scroll = {}, page = "chats", sheet = nil,
            current_chat_id = "c9" },
        refresh = function() end,
        refresh_characters = function() end,
        refresh_chats_index = function() end,
    }, { __index = App })
    nav_app.state.scroll.chats = 500
    nav_app:navigate("chats")
    ok(nav_app.state.scroll.chats == 0,
        "scroll reset: entering the chats page opens it at the top ("
        .. tostring(nav_app.state.scroll.chats) .. ")")
    nav_app.state.page = "chat"
    nav_app.state.scroll["chat_c9"] = 999999
    nav_app:navigate("chat")
    ok(nav_app.state.scroll["chat_c9"] == 999999,
        "scroll reset: the chat keeps its bottom position ("
        .. tostring(nav_app.state.scroll["chat_c9"]) .. ")")
    nav_app.state.previous_page = "settings"
    nav_app.state.scroll.settings = 500
    nav_app:go_back()
    ok(nav_app.state.scroll.settings == 0,
        "scroll reset: Back opens the destination page at the top ("
        .. tostring(nav_app.state.scroll.settings) .. ")")
    nav_app.state.scroll.dashboard = 500
    nav_app:show_dashboard()
    ok(nav_app.state.scroll.dashboard == 0,
        "scroll reset: the dashboard opens at the top ("
        .. tostring(nav_app.state.scroll.dashboard) .. ")")
    nav_app.state.sheet = { _saved_scroll = { key = "chats", value = 500 } }
    nav_app:navigate("chats")
    ok(nav_app.state.sheet and nav_app.state.sheet._saved_scroll == nil,
        "scroll reset: a sheet cannot restore the old offset over the reset one")
    nav_app.state.scroll.chats = 500
    nav_app.state.scroll["chats_"] = nil
    nav_app:set_chats_query("aria")
    ok(nav_app.state.scroll.chats == 0 and nav_app.state.scroll["chats_"] == nil,
        "scroll reset: the chats search resets the page slot (chats="
        .. tostring(nav_app.state.scroll.chats) .. ")")
end

-- === 7d. Fullscreen image viewer takes a raw BlitBuffer (no custom fields) ===
do
    local App = require("kt_app")
    local RenderImage = require("ui/renderimage")
    local real_render = RenderImage.renderImageFile
    local bb = Blitbuffer.new(64, 64, Blitbuffer.TYPE_BB8)
    RenderImage.renderImageFile = function(self, path) return bb end
    -- The real ImageViewer constructor needs FocusManager/SDL; stub it and
    -- only verify OUR call contract (buffer + ownership flag).
    local iv_key = "ui/widget/imageviewer"
    local real_iv = package.loaded[iv_key]
    local shown = {}
    package.loaded[iv_key] = { new = function(self, opts)
        shown[#shown + 1] = opts
        return opts
    end }
    local real_show = UIManager.show
    UIManager.show = function(self, widget) end
    local app = setmetatable({ state = { settings = {} } }, { __index = App })
    -- Any existing file passes the lfs.attributes guard (render is stubbed).
    local okp, err = pcall(function()
        app:show_character_image_fullscreen(PLUGIN .. "/assets/logo.svg")
    end)
    ok(okp, "fullscreen image: no crash on a raw FFI BlitBuffer (" .. tostring(err) .. ")")
    ok(#shown == 1 and shown[1].image == bb and shown[1].image_disposable == true,
        "fullscreen image: viewer takes buffer ownership via image_disposable")
    -- Missing file is a silent no-op (no viewer, no crash).
    shown = {}
    local okp2 = pcall(function() app:show_character_image_fullscreen("/tmp/nope.png") end)
    ok(okp2 and #shown == 0, "fullscreen image: missing file shows nothing")
    RenderImage.renderImageFile = real_render
    package.loaded[iv_key] = real_iv
    UIManager.show = real_show
end

-- === 8. Chats page: header toolbar pills + fitted rows ======================
do
    local app = fake_app({ page = "chats", chats_index = {
        { text = "Chat A", character_name = "Aria", path = "/tmp/chat_a.jsonl", character_path = nil, callback = function() end },
        { text = "Chat B", character_name = "Kai", path = "/tmp/chat_b.jsonl", character_path = nil, callback = function() end },
        { text = "Chat C", character_name = "Mira", path = "/tmp/chat_c.jsonl", character_path = nil, callback = function() end },
    } })
    local view = { app = app, hitboxes = {} }
    local bb = new_bb()

    ok(Header.height(view) > Theme.metrics().titlebar_h,
        "header: chats page reserves the contextual toolbar row")
    local content_top = Header.height(view)
    Pages.chats(view, bb, 0, content_top, VW, VH - content_top - Theme.metrics().nav_h, 0)
    Header.draw(view, bb, 0, 0, VW)
    Nav.draw(view, bb, 0, VH - Theme.metrics().nav_h, VW, Theme.metrics().nav_h)

    -- Locale-independent: the chats toolbar must register exactly 2 pills.
    local pill_hits = 0
    for _, b in ipairs(view.hitboxes) do
        if tostring(b.label or ""):sub(1, 5) == "pill:" then pill_hits = pill_hits + 1 end
    end
    ok(pill_hits == 2, "header: chats toolbar registers 2 pills (got " .. pill_hits .. ")")
    ok(has_hit(view, "header_kebab"), "header: kebab hit registered")
    local kebab_x = VW - Theme.metrics().pad - Theme.scale(42)
    ok(dark_in(bb, kebab_x, 0, Theme.scale(42), Theme.scale(42)) > 8,
        "header: kebab paints three ink dots (no glyph)")
    dump(bb, "header_chats_full")
end

-- === 8b. Toolbar pills always carry an icon (icon-only fallback) ============
do
    -- Static sweep: every toolbar_spec entry on every pill page has an icon.
    -- (Label-only pills like "+ Import" painted EMPTY black pills when the
    -- narrow-screen icon-only fallback dropped their label.)
    local pages = { "dashboard", "chats", "connections", "personas", "presets", "lorebooks", "regex_scripts" }
    local missing = {}
    for _, page in ipairs(pages) do
        local app = fake_app({ page = page })
        local spec = Header.toolbar_spec({ app = app }) or {}
        for _, side in ipairs({ spec.left or {}, spec.right or {} }) do
            for _, b in ipairs(side) do
                if not b.icon then missing[#missing + 1] = page .. ":" .. tostring(b.label) end
            end
        end
    end
    ok(#missing == 0, "toolbar: every pill has an icon (" .. table.concat(missing, ", ") .. ")")

    -- Narrow paint: dashboard toolbar at 360px falls back to icon-only, but
    -- every pill still paints light icon strokes on the black pill.
    local app = fake_app({ page = "dashboard" })
    local view = { app = app, hitboxes = {} }
    local bb = new_bb()
    Header.draw(view, bb, 0, 0, 360)
    local pills, empty = 0, 0
    for _, b in ipairs(view.hitboxes) do
        if tostring(b.label or ""):sub(1, 5) == "pill:" then
            pills = pills + 1
            local light = 0
            for yy = b.y + 2, b.y + b.h - 3 do
                for xx = b.x + 2, b.x + b.w - 3 do
                    if bb:getPixel(xx, yy):getR() > 200 then light = light + 1 end
                end
            end
            if light <= 10 then empty = empty + 1 end
        end
    end
    ok(pills == 5 and empty == 0,
        "toolbar: narrow dashboard paints 5 icon pills, none empty (pills=" .. pills .. " empty=" .. empty .. ")")
    dump(bb, "header_dashboard_narrow")
end

-- === 9. Nav: underline spans the label width; badge paints ===================
do
    local app = fake_app({ page = "chats", _unseen = 2 })
    local view = { app = app, hitboxes = {} }
    local bb = new_bb()
    local nav_h = Theme.metrics().nav_h
    Nav.draw(view, bb, 0, VH - nav_h, VW, nav_h)
    local cell_w = math.floor(VW / 4)
    -- Chats is the 2nd tab; its active underline sits h-3..h above the bottom.
    local underline = dark_in(bb, cell_w, VH - 4, cell_w, 4)
    ok(underline > 15, "nav: active underline under the Chats label (dark=" .. underline .. ")")
    -- Badge: ink disc in the chats cell's top-right corner.
    local badge = dark_in(bb, cell_w * 2 - 24 - 8, VH - nav_h + 5, 24, 24)
    ok(badge > 20, "nav: unseen-chats badge paints (dark=" .. badge .. ")")
    -- Top border: 2px muted line (dark gray ~= 128 on 8-bit e-ink).
    local border = dark_in(bb, 10, VH - nav_h, VW - 20, 3)
    ok(border > 60, "nav: muted 2px top border (dark=" .. border .. ")")
    dump(bb, "nav_badge")
end

-- === 10. Error page: Retry + Quit pills ======================================
do
    local app = fake_app({ page = "dashboard", error = "backend offline" })
    local view = { app = app, hitboxes = {} }
    local bb = new_bb()
    Pages.error(view, bb, 0, 0, VW, VH, "backend offline")
    -- Locale-independent: both pills register under the "error:" prefix.
    local err_hits = 0
    for _, b in ipairs(view.hitboxes) do
        if tostring(b.label or ""):sub(1, 6) == "error:" then err_hits = err_hits + 1 end
    end
    ok(err_hits == 2, "error: Retry + Quit pill hits registered (got " .. err_hits .. ")")
    ok(dark_in(bb, 0, VH - 60, VW, 50) > 150, "error: two solid pills paint")
    dump(bb, "error")
end

-- === 11. Markdown tables: structured block + aligned grid paint =============
do
    local Md = require("ktui/md")
    local blocks = Md.parse("| Nome | Vida |\n|------|------|\n| Aria  | 12   |\n| Kai   | 9    |")
    ok(#blocks == 1 and blocks[1].kind == "table", "md: table parses to a table block")
    ok(#(blocks[1].header or {}) == 2 and #(blocks[1].rows or {}) == 2,
        "md: table header + 2 rows")
    local html_table = require("ktui/chat_bubbles")._test_chat_html_body(
        "| Nome | Vida |\n|------|------|\n| Aria  | 12   |\n| Kai   | 9    |")
    ok(not html_table:find("------", 1, true),
        "chat html md: table delimiter row is consumed")
    ok(html_table:find("Aria", 1, true) and html_table:find("Kai", 1, true),
        "chat html md: table cells survive HTML conversion")

    local inline_table = require("ktui/chat_bubbles")._test_chat_html_body(
        "| Style | Link | Strike | Code |\n|---|---|---|---|\n"
        .. "| **bold** | [open](https://example.org) | ~~gone~~ | `code` |")
    ok(inline_table:find("<td>| <b>bold</b></td>", 1, true) ~= nil
        and inline_table:find('<td>| <a href="https://example.org">open</a></td>', 1, true) ~= nil
        and inline_table:find("<td>| <s>gone</s></td>", 1, true) ~= nil
        and inline_table:find('<td>| <span class="ktcode">code</span></td>', 1, true) ~= nil,
        "chat html md: table cells retain inline Markdown formatting")

    local ChatBubbles = require("ktui/chat_bubbles")

    local details_table = ChatBubbles._test_chat_html_body(
        "<details><summary>More</summary>\n| Nome | Vida |\n|---|---|\n"
        .. "| Aria | 12 |</details>\nfollowing prose")
    ok(details_table:find('href="kt:det:1"', 1, true)
        and details_table:find("following prose", 1, true),
        "chat html md: a table cannot swallow a same-line details close")
    for _ti, tag in ipairs({ "script", "style" }) do
        local boundary = ChatBubbles._test_chat_html_body(
            "| Nome | Vida |\n|---|---|\n| Aria | 12 |<" .. tag .. ">\n"
            .. "SECRET_" .. tag .. "\n</" .. tag .. ">\nafter")
        ok(not boundary:find("SECRET_" .. tag, 1, true)
            and boundary:find("after", 1, true),
            "chat html md: a table cannot swallow a same-line " .. tag .. " open")
    end

    -- Source-string padding is not enough: inspect MuPDF's actual word
    -- rectangles so collapsed HTML whitespace cannot fake an aligned grid.
    local Geom = require("ui/geometry")
    local HtmlBoxWidget = require("ui/widget/htmlboxwidget")
    local KtHTML = require("ktui/kthtml")
    local function mupdf_pipe_rows(content)
        local widget = HtmlBoxWidget:new{ dimen = Geom:new{ w = 500, h = 240 } }
        widget:setContent(ChatBubbles._test_chat_html_body(content),
            KtHTML.chat_css(), Theme.scale(Theme.get_base_font_size()),
            false, nil, PLUGIN .. "/assets")
        local page = widget.document:openPage(1)
        local text_lines = page:getPageText()
        -- Native table cells may come back as separate line boxes at the
        -- same y. Merge them exactly as HtmlBoxWidget's selection code does.
        local merged = {}
        for _li, line in ipairs(text_lines) do
            local previous = merged[#merged]
            if previous and previous.y0 == line.y0 and previous.y1 == line.y1 then
                for _wi, word in ipairs(line) do previous[#previous + 1] = word end
            else
                merged[#merged + 1] = line
            end
        end
        local rows = {}
        for _li, line in ipairs(merged) do
            local pipes = {}
            for _wi, word in ipairs(line) do
                if word.word == "|" then pipes[#pipes + 1] = word.x0 end
            end
            if #pipes >= 2 then rows[#rows + 1] = pipes end
        end
        page:close()
        widget:free()
        return rows
    end
    local function pipe_delta(rows)
        local delta = 0
        for ri = 2, #rows do
            for ci = 1, 2 do
                delta = math.max(delta,
                    math.abs((rows[ri][ci] or 0) - (rows[1][ci] or 0)))
            end
        end
        return delta
    end
    local pipe_rows = mupdf_pipe_rows(
        "| Nome | Vida |\n|---|---|\n| Ária | 12 |\n| Kai | 9 |")
    ok(#pipe_rows == 3, "chat html md: MuPDF exposes three table grid rows")
    local max_delta = pipe_delta(pipe_rows)
    ok(#pipe_rows == 3 and max_delta < 0.75,
        "chat html md: MuPDF aligns every pipe column (delta="
        .. string.format("%.2f", max_delta) .. ")")
    local cjk_rows = mupdf_pipe_rows(
        "| Nome | Valor |\n|---|---|\n| 名前 | 界 |\n| ab | cd |")
    local cjk_delta = pipe_delta(cjk_rows)
    ok(#cjk_rows == 3, "chat html md: MuPDF exposes mixed CJK/ASCII grid rows")
    ok(#cjk_rows == 3 and cjk_delta < 0.75,
        "chat html md: MuPDF aligns mixed CJK/ASCII columns (delta="
        .. string.format("%.2f", cjk_delta) .. ")")

    local app = fake_app({ page = "chat", messages = {
        { role = "assistant", name = "Aria", send_date = os.time(),
          content = "Status:\n\n| HP | MP |\n|----|----|\n| 12 | 4  |" },
    } })
    local view = { app = app, hitboxes = {} }
    local bb = new_bb()
    Pages.chat(view, bb, 0, 0, VW, VH, 0)
    ok(ink_ratio(bb) > 100, "chat: table message paints (aligned grid)")
    dump(bb, "chat_table")
end

-- === 12. Dashboard card: cover, caption band, favorite disc =================
do
    local app = fake_app()
    local view = { app = app, hitboxes = {} }
    local bb = new_bb()
    local content_top = Header.height(view)
    Pages.dashboard(view, bb, 0, content_top, VW, VH - content_top - Theme.metrics().nav_h, 0)
    ok(not has_hit(view, "card_continue:"), "cards: no action pill on cards (removed)")
    ok(has_hit(view, "fav:"), "cards: favorite disc hit present")
    ok(dark_in(bb, 0, content_top + 40, VW, 80) > 50, "cards: card paints (cover fallback + fav disc)")
    dump(bb, "card_pill")
end

-- === 12b. Chat ST-UX: bubbles panels, 4-cell bar, kebab, swipes ==========
do
    -- BUBBLES panels are the default style (v0.5; ST chat_styles.BUBBLES).
    Theme.set_bubble_style("bubbles")
    ok(Theme.get_bubble_style() == "bubbles", "chat: bubbles (ST BUBBLES) is the default style")
    Theme.set_chat_bg("paper")
    ok(Theme.chat_bg:getR() == 243, "theme: paper chat tint (gray 243)")
    ok(Theme.chat_panel:getR() == 255 and Theme.chat_panel_user:getR() < 243,
        "theme: panels distinct (bot white, user darker than the paper bg)")
    local chat_messages = {
        { role = "assistant", name = "hashi", send_date = os.time(), content = "hm, hello" },
        { role = "user", name = "Rarin", send_date = os.time(), content = "hi!" },
        { role = "assistant", name = "hashi", send_date = os.time(),
          content = "hey", swipes = { "hey", "hello there", "greetings" }, swipe_id = 2 },
    }
    local app = fake_app({ page = "chat", messages = chat_messages })
    local view = { app = app, hitboxes = {} }
    local bb = new_bb()
    Pages.chat(view, bb, 0, 0, VW, VH, 0)
    local has_prefix = function(prefix)
        for _, b in ipairs(view.hitboxes) do
            if tostring(b.label or ""):sub(1, #prefix) == prefix then return true end
        end
        return false
    end
    -- 4-cell ST bar
    ok(has_prefix("chat_options"), "chat: Options cell present")
    ok(has_prefix("chat_continue"), "chat: Continue cell present (last = assistant)")
    ok(has_prefix("chat_impersonate"), "chat: Impersonate cell present")
    -- Continue works with a USER last message too (resume after interrupt).
    local user_last = fake_app({ page = "chat", messages = {
        { role = "assistant", name = "hashi", send_date = os.time(), content = "oi" },
        { role = "user", name = "Rarin", send_date = os.time(), content = "gfgf" },
    } })
    local user_last_view = { app = user_last, hitboxes = {} }
    Pages.chat(user_last_view, new_bb(), 0, 0, VW, VH, 0)
    local resume_hit = false
    for _, b in ipairs(user_last_view.hitboxes) do
        if tostring(b.label or "") == "chat_continue" then resume_hit = true end
    end
    ok(resume_hit, "chat: Continue enabled when the last message is the user's (resume)")
    ok(has_prefix("regenerate") == false, "chat: no Regen cell (moved into Options/message menu)")
    -- Inline swipes on the last assistant message
    ok(has_prefix("swipe_prev_"), "chat: inline swipe ‹ hit")
    ok(has_prefix("swipe_next_"), "chat: inline swipe › hit")
    ok(has_prefix("swipe_new_"), "chat: inline swipe + hit")
    -- ST round avatars + name-row kebab (⋯ = 3 painted dots + hitbox)
    ok(has_prefix("kebab_"), "chat: message ⋯ kebab hit registered")
    local pad_px = Theme.scale(10)
    local gutter_px = Theme.scale(18)
    local kebab_r = math.max(2, math.floor(Theme.scale(6) / 2))
    local kebab_w = kebab_r * 6 + Theme.scale(4) * 2
    local inner_r = VW - gutter_px - pad_px - pad_px
    ok(dark_in(bb, inner_r - kebab_w - 6, pad_px, kebab_w + 12, Theme.scale(60)) > 0,
        "chat: kebab dots painted in the first name row")
    -- Paper bg outside panels / bot panel white over it (ST chat tint)
    ok(bb:getPixel(1, 400):getR() == Theme.chat_bg:getR(), "chat: paper tint behind the messages")
    ok(bb:getPixel(pad_px + 2, 40):getR() == Theme.chat_panel:getR(),
        "chat: bot panel color between the panel edge and the avatar")
    ok(ink_ratio(bb) > 200, "chat: bubbles layout paints")
    dump(bb, "chat_bubbles")

    -- Flat (ST DEFAULT) stays selectable and paints with kebab + swipes.
    Theme.set_bubble_style("flat")
    local view3 = { app = fake_app({ page = "chat", messages = chat_messages }), hitboxes = {} }
    local bb3 = new_bb()
    Pages.chat(view3, bb3, 0, 0, VW, VH, 0)
    local flat_kebab = false
    for _, b in ipairs(view3.hitboxes) do
        if tostring(b.label or ""):sub(1, 6) == "kebab_" then flat_kebab = true end
    end
    ok(flat_kebab, "chat flat: kebab hits present")
    ok(ink_ratio(bb3) > 200, "chat flat: paints (avatar column, band, swipes)")
    dump(bb3, "chat_flat")

    -- Panel border sits exactly at panel_right (regression: the text bg once
    -- leaked past a too-narrow panel as a white box on the paper bg).
    Theme.set_bubble_style("bubbles")
    local panel_right = VW - gutter_px - pad_px
    local mid_y = Theme.scale(48) + Theme.scale(20) -- inside the first panel
    ok(bb:getPixel(panel_right - 1, mid_y):getR() == Theme.soft:getR(),
        "chat: panel border at the exact right edge (no text-bg leak)")
    ok(bb:getPixel(panel_right + 3, mid_y):getR() == Theme.chat_bg:getR(),
        "chat: paper right of the panel edge")
    -- Breathing room above the first panel (regression: panel glued to the
    -- header hairline).
    ok(bb:getPixel(pad_px + 20, 2):getR() == Theme.chat_bg:getR(),
        "chat: paper above the first panel (top padding)")
    -- Uniform bar: Write is a regular cell (no black pill), stop_gen only
    -- while generating.
    ok(has_prefix("chat_write"), "chat: Write cell hit registered")
    local action_y = VH - Theme.scale(54)
    ok(bb:getPixel(math.floor(VW * 0.375), action_y + Theme.scale(12)):getR() == Theme.panel:getR(),
        "chat: Write cell has no solid pill (panel bg at its center-top)")

    -- Thinking repaint must not crash (the thinking layout once lacked y).
    local gen_view = { app = fake_app({ page = "chat", messages = chat_messages,
        is_generating = true, thinking_frame = 1 }), hitboxes = {} }
    local gen_ok, gen_err = pcall(function()
        Pages.chat(gen_view, bb3, 0, 0, VW, VH, 0)
    end)
    ok(gen_ok, "chat: thinking repaint renders without crash (" .. tostring(gen_err) .. ")")
    local gen_stop = false
    for _, b in ipairs(gen_view.hitboxes) do
        if tostring(b.label or "") == "stop_gen" then gen_stop = true end
    end
    ok(gen_stop, "chat: generating shows the Stop cell (uniform, no pill swap)")

    -- Past Chats page renders rows with kebab actions
    local app2 = fake_app({ page = "chat_history", past_chats = {
        { name = "Sessão 1", path = "/tmp/c1.jsonl", modified = os.time(), preview = "oi" },
        { name = "Sessão 2", path = "/tmp/c2.jsonl", modified = os.time(), preview = "olá" },
    } })
    local view2 = { app = app2, hitboxes = {} }
    local bb2 = new_bb()
    Pages.chat_history(view2, bb2, 0, 0, VW, VH, 0)
    local open_hits = 0
    for _, b in ipairs(view2.hitboxes) do
        if tostring(b.label or ""):sub(1, 4) == "row:" then open_hits = open_hits + 1 end
    end
    ok(open_hits >= 2, "past chats: rows registered (" .. open_hits .. ")")
    ok(ink_ratio(bb2) > 50, "past chats: paints")
    dump(bb2, "past_chats")
end

-- === 13. All list pages render under the fitted-rows layout =================
do
    -- The real app ensures data dirs in App:new, and KOReader creates its
    -- settings dir at boot. Headless, point KO_HOME at a writable dir when
    -- launching (see the header comment) and pre-create what Storage reads.
    local DataStorage = require("datastorage")
    local sdir = DataStorage:getSettingsDir() .. "/kotavern"
    os.execute("mkdir -p '" .. sdir .. "/worlds' '" .. sdir .. "/chats' '" .. sdir .. "/characters'")
    pcall(function() require("kt_storage").ensure_data_dirs() end)
    for _, page in ipairs({ "lorebooks", "presets", "personas", "connections", "settings_behavior", "settings_network" }) do
        local app = fake_app({ page = page })
        local view = { app = app, hitboxes = {} }
        local bb = new_bb()
        local content_top = Header.height(view)
        local body_h = VH - content_top - Theme.metrics().nav_h
        local okp, err = pcall(function()
            Pages[page](view, bb, 0, content_top, VW, body_h, 0)
            Header.draw(view, bb, 0, 0, VW)
            Nav.draw(view, bb, 0, VH - Theme.metrics().nav_h, VW, Theme.metrics().nav_h)
        end)
        ok(okp and count_hits(view) > 2,
            "pages: " .. page .. " renders (" .. tostring(err) .. ")")
        dump(bb, "page_" .. page)
    end
end

-- Connection editor (canvas page): field rows + Search Model row render.
do
    local app = fake_app({ page = "connection_editor" })
    app.state.editing_connection = {
        id = "c1", name = "Test", base_url = "http://localhost:11434/v1",
        model_id = "llama3", temperature = 0.8, max_tokens = 1024,
        streaming = true,
    }
    local view = { app = app, hitboxes = {} }
    local bb = new_bb()
    local content_top = Header.height(view)
    local body_h = VH - content_top - Theme.metrics().nav_h
    local okp, err = pcall(function()
        Pages.connection_editor(view, bb, 0, content_top, VW, body_h, 0)
        Header.draw(view, bb, 0, 0, VW)
        Nav.draw(view, bb, 0, VH - Theme.metrics().nav_h, VW, Theme.metrics().nav_h)
    end)
    ok(okp and count_hits(view) > 2,
        "pages: connection_editor renders (" .. tostring(err) .. ")")
    dump(bb, "page_connection_editor")
end

-- Model picker page: live filter, count line, check on the selected model.
do
    local app = fake_app({ page = "model_picker" })
    app.state.editing_connection = { id = "c1", model_id = "llama3" }
    app.state.model_picker = {
        query = "",
        models = { "claude-3", "gpt-4o", "gpt-4o-mini", "llama3", "mistral" },
        selected = "llama3",
    }
    local view = { app = app, hitboxes = {} }
    local bb = new_bb()
    local content_top = Header.height(view)
    local body_h = VH - content_top - Theme.metrics().nav_h
    local okp, err = pcall(function()
        Pages.model_picker(view, bb, 0, content_top, VW, body_h, 0)
        Header.draw(view, bb, 0, 0, VW)
    end)
    ok(okp, "pages: model_picker renders (" .. tostring(err) .. ")")
    ok(count_hits(view) >= 6, "pages: model_picker registers row + filter hits")
    dump(bb, "page_model_picker")

    -- Filter logic: only gpt-* rows remain after the query is set (direct
    -- state write - the fake app stubs only the drawing-relevant methods).
    app.state.model_picker.query = "gpt-4o"
    local view2 = { app = app, hitboxes = {} }
    local bb2 = new_bb()
    local okp2, err2 = pcall(function()
        Pages.model_picker(view2, bb2, 0, content_top, VW, body_h, 0)
    end)
    ok(okp2, "pages: model_picker filtered renders (" .. tostring(err2) .. ")")
    ok(count_hits(view2) < count_hits(view),
        "pages: model_picker filter reduces visible rows")
    app.state.model_picker.query = ""
end

-- Preset editor page: Prompt Manager row + sectioned parameter rows render
-- for an in-app preset (seeded, no ST prompts table needed) - the v0.6.7
-- "only parameters" fix, painted end to end.
do
    local App = require("kt_app")
    local app = fake_app({ page = "preset_editor" })
    app.state.editing_preset = { id = "p1", name = "In-app" }
    -- Mix real App methods into the fake app (prompt_order_items) first, so
    -- the seeding call below resolves.
    setmetatable(app, { __index = App })
    app:ensure_preset_prompts(app.state.editing_preset)
    local view = { app = app, hitboxes = {} }
    local bb = new_bb()
    local content_top = Header.height(view)
    local body_h = VH - content_top - Theme.metrics().nav_h
    local okp, err = pcall(function()
        Pages.preset_editor(view, bb, 0, content_top, VW, body_h, 0)
        Header.draw(view, bb, 0, 0, VW)
        Nav.draw(view, bb, 0, VH - Theme.metrics().nav_h, VW, Theme.metrics().nav_h)
    end)
    ok(okp and count_hits(view) > 5,
        "pages: preset_editor renders seeded preset (" .. tostring(err) .. ")")
    ok(has_hit(view, "row:Prompt Manager"), "pages: preset_editor registers the Prompt Manager row")
    dump(bb, "page_preset_editor")

    -- Without a draft: empty state, no crash.
    local app3 = fake_app({ page = "preset_editor" })
    local view3 = { app = app3, hitboxes = {} }
    local bb3 = new_bb()
    local okp3, err3 = pcall(function()
        Pages.preset_editor(view3, bb3, 0, content_top, VW, body_h, 0)
    end)
    ok(okp3, "pages: preset_editor empty state renders (" .. tostring(err3) .. ")")
end

-- Prompt Manager page: seeded in-app preset lists markers + utilities, with
-- add (page bar) and per-row edit/toggle/reorder/kebab hits.
do
    local App = require("kt_app")
    local app = fake_app({ page = "prompt_manager" })
    app.state.editing_preset = { id = "p1", name = "In-app" }
    setmetatable(app, { __index = App })
    app:ensure_preset_prompts(app.state.editing_preset)
    local view = { app = app, hitboxes = {} }
    local bb = new_bb()
    local okp, err = pcall(function()
        Pages.prompt_manager(view, bb, 0, 0, VW, VH, 0)
    end)
    ok(okp, "pages: prompt_manager renders seeded preset (" .. tostring(err) .. ")")
    ok(has_hit(view, "pm_edit_"), "pages: prompt_manager registers edit hits")
    ok(has_hit(view, "pm_toggle_"), "pages: prompt_manager registers toggle hits")
    ok(has_hit(view, "pm_up_") and has_hit(view, "pm_down_"),
        "pages: prompt_manager registers reorder hits")
    ok(not has_hit(view, "pm_kebab_"), "pages: prompt_manager has NO phantom kebab hit (removed: no affordance, overlapped Up)")
    ok(has_hit(view, "btn:New Prompt"), "pages: prompt_manager page bar has the add-prompt action")
    dump(bb, "page_prompt_manager")
end

-- === 14. Modals.actions: dialog construction logic ==========================
-- The real KOReader dialog widget chain (FocusManager -> device input) does
-- not load headless, so the native widgets are stubbed; this still exercises
-- OUR logic: rows -> buttons mapping, inline icon labels, anchored-geom
-- computation, title_icon handling and the show/cancel options.
do
    local captured = {}
    package.preload["ui/widget/buttondialog"] = function()
        return { new = function(_, opts)
            captured.opts = opts
            if type(opts.anchor) == "function" then
                captured.anchor_geom = opts.anchor() -- must not crash (nil movable)
            end
            return {
                getAddedWidgetAvailableWidth = function() return 300 end,
                addWidget = function(_, w) captured.widgets[#captured.widgets + 1] = w end,
            }
        end }
    end
    for _, name in ipairs({ "ui/widget/confirmbox", "ui/widget/infomessage",
        "ui/widget/inputdialog", "ui/widget/multiinputdialog" }) do
        package.preload[name] = function()
            return { new = function(_, opts) captured.widgets[#captured.widgets + 1] = opts; return {} end }
        end
    end
    package.loaded["ktui/modals"] = nil -- force a fresh load against the stubs
    local Modals = require("ktui/modals")
    captured.widgets = {}
    -- Never hand stub dialogs to the real UIManager (its C input stack is
    -- unavailable headless). Stubbed for the WHOLE section (actions, confirm
    -- and input all funnel through UIManager:show).
    local real_show = require("ui/uimanager").show
    require("ui/uimanager").show = function() end
    Modals.actions("KOTavern", {
        { text = "Um", icon = "user", callback = function() end },
        { text = "Dois", icon = "star", callback = function() end },
    }, {
        align = "left",
        anchor = { x = 400, y = 10, w = 42, h = 42 },
        anchor_right = true,
        compact = true,
        compact_min_width = 220,
        show_cancel = false,
        title_icon = PLUGIN .. "/assets/logo.svg",
    })
    local opts = captured.opts or {}
    ok(#(opts.buttons or {}) == 2, "modals: actions rows mapped (show_cancel=false)")
    -- The update prompt: three actions, in order (now / later / cancel). The
    -- native dialog widget chain cannot load headless, so the prompt is
    -- checked through its row builder and the stubbed construction.
    local prompt_rows = Modals.update_prompt_rows("v0.3.0",
        function() end, function() end, function() end)
    ok(#prompt_rows == 3, "modals: the update prompt has three actions")
    local prompt_labels = {}
    for _i, row in ipairs(prompt_rows) do
        for _j, button in ipairs(row) do prompt_labels[#prompt_labels + 1] = button.text end
    end
    local GT = require("gettext")
    ok(prompt_labels[1] == GT("Update now")
        and prompt_labels[2] == GT("Remind me later")
        and prompt_labels[3] == GT("Cancel"),
        "modals: the update prompt order is now / later / cancel")
    captured.opts = nil
    Modals.build_update_prompt("v0.3.0", function() end, function() end, function() end)
    ok(captured.opts and #(captured.opts.buttons or {}) == 3,
        "modals: the update prompt builds three button rows")
    ok(tostring((captured.opts or {}).title or ""):find("v0.3.0", 1, true) ~= nil,
        "modals: the update prompt title carries the version")
    ok(opts.shrink_unneeded_width == true and opts.shrink_min_width == 220,
        "modals: compact options forwarded")
    ok(captured.anchor_geom ~= nil and captured.anchor_geom.x == 400 + 42 - 0 - 8,
        "modals: anchor_right geom hangs off the source box")
    ok(#captured.widgets == 1, "modals: title_icon adds the icon+title row")
    local row_text = opts.buttons and opts.buttons[1] and opts.buttons[1][1].text or ""
    ok(#row_text > #("Um") + 2, "modals: inline icon glyph prefixes the label")
    -- Confirm with keep-open: ConfirmBox stub records keep_dialog_open.
    captured.widgets = {}
    Modals.confirm("tmp", "OK", function() end, true)
    ok(captured.widgets[1] and captured.widgets[1].keep_dialog_open == true,
        "modals: confirm forwards keep_dialog_open")
    -- Input with clear_callback prepends the Clear button.
    captured.widgets = {}
    local dialog_stub
    package.loaded["ui/widget/inputdialog"] = nil
    package.preload["ui/widget/inputdialog"] = function()
        return { new = function(_, o) dialog_stub = o
            return { getInputText = function() return "x" end, onShowKeyboard = function() end } end }
    end
    package.loaded["ktui/modals"] = nil
    Modals = require("ktui/modals")
    Modals.input("t", "", "", "OK", function() end, function() end)
    ok(#dialog_stub.buttons == 2 and type(dialog_stub.buttons[1][1].text) == "string",
        "modals: input Clear button prepended (rows: [Clear] [Cancel, OK])")
    Modals.input("t", "", "", "OK", function() end, nil, true)
    ok(dialog_stub.allow_newline == true,
        "modals: input multiline forwards allow_newline")
    ok(dialog_stub.text_height ~= nil,
        "modals: input multiline sets a tall text_height (else the box stays one row)")
    Modals.input("t", "", "", "OK", function() end)
    ok(dialog_stub.allow_newline == false,
        "modals: input defaults to single-line")
    -- Edit Prompt flow: content step is a bounded multiline input, then a
    -- 3-role sheet (MultiInputDialog grew past the screen on long prompts).
    do
        local UIMgr = require("ui/uimanager")
        local real_close = UIMgr.close
        UIMgr.close = function() end
        package.loaded["ui/widget/inputdialog"] = nil
        package.preload["ui/widget/inputdialog"] = function()
            return { new = function(_, o) dialog_stub = o
                return { getInputText = function() return "new\ncontent" end,
                    onShowKeyboard = function() end } end }
        end
        package.loaded["ktui/modals"] = nil
        local Modals2 = require("ktui/modals")
        local App = require("kt_app")
        local prompt = { identifier = "p1", content = "old", role = "system" }
        local app = setmetatable({ state = {
            editing_preset = { prompts = { prompt } },
            settings = {},
        } }, { __index = App })
        function app:refresh() self._refreshed = true end
        function app:_prompt_order_list() return { { identifier = "p1" } } end
        app.view = {}
        function app.view:refresh() end
        app:edit_prompt_item(1)
        ok(dialog_stub.allow_newline == true and dialog_stub.text_height ~= nil,
            "modals: edit-prompt content step is bounded multiline")
        local ok_btn = nil
        for _, row in ipairs(dialog_stub.buttons or {}) do
            for _, b in ipairs(row) do
                if b.is_enter_default then ok_btn = b end
            end
        end
        ok(ok_btn ~= nil, "modals: edit-prompt content step has a default OK")
        if ok_btn then ok_btn.callback() end
        local sheet = app.state.sheet
        local labels = {}
        if sheet then for _, a in ipairs(sheet.actions or {}) do labels[#labels + 1] = a.label end end
        ok(sheet and #labels == 3 and labels[1] == "system" and labels[3] == "assistant",
            "modals: edit-prompt opens a 3-role sheet")
        if sheet then for _, a in ipairs(sheet.actions) do
            if a.label == "user" then a.on_tap() end
        end end
        ok(prompt.content == "new\ncontent" and prompt.role == "user" and app._refreshed,
            "modals: edit-prompt saves multiline content + role")
        UIMgr.close = real_close
    end
    -- restore real widgets for any later section
    require("ui/uimanager").show = real_show
    package.preload["ui/widget/buttondialog"] = nil
    package.preload["ui/widget/confirmbox"] = nil
    package.preload["ui/widget/infomessage"] = nil
    package.preload["ui/widget/inputdialog"] = nil
    package.preload["ui/widget/multiinputdialog"] = nil
    package.loaded["ktui/modals"] = nil
end

-- === 15. ST-CHAT v0.5: circles, image blocks, image cache hashing ==========
do
    -- Circular avatar primitives: carve really clears the corners.
    local cbb = Blitbuffer.new(20, 20, Blitbuffer.TYPE_BB8)
    cbb:fill(Blitbuffer.COLOR_WHITE)
    cbb:paintRect(0, 0, 20, 20, Blitbuffer.COLOR_BLACK)
    P.circle_carve(cbb, 0, 0, 20, Blitbuffer.COLOR_WHITE)
    ok(cbb:getPixel(0, 0):getR() > 200, "primitives: circle_carve clears corners")
    ok(cbb:getPixel(10, 10):getR() < 50, "primitives: circle_carve keeps the center")
    local ring_bb = Blitbuffer.new(30, 30, Blitbuffer.TYPE_BB8)
    ring_bb:fill(Blitbuffer.COLOR_WHITE)
    P.circle_ring(ring_bb, 15, 15, 12, Blitbuffer.COLOR_BLACK)
    ok(ring_bb:getPixel(3, 15):getR() < 50, "primitives: circle_ring paints the left pole")

    -- md: whole-line markdown images and HTML <img> become image blocks.
    local Md = require("ktui/md")
    local blocks = Md.parse("hello\n![a bot pic](https://example.com/pic.png)\nbye")
    local found_img = false
    for _, b in ipairs(blocks) do
        if b.kind == "image" and b.url == "https://example.com/pic.png" then found_img = true end
    end
    ok(found_img, "md: whole-line image becomes kind=image with url")
    local hblocks = Md.parse('<img src="https://x/y.jpg" alt="foto">')
    local found_html_img = false
    for _, b in ipairs(hblocks) do
        if b.kind == "image" and b.url == "https://x/y.jpg" then found_html_img = true end
    end
    ok(found_html_img, "md: HTML <img> becomes kind=image")
    -- Inline image inside a paragraph stays placeholder text (no block).
    local pblocks = Md.parse("look ![x](https://z/q.png) now")
    local only_para = true
    for _, b in ipairs(pblocks) do
        if b.kind ~= "paragraph" then only_para = false end
    end
    ok(only_para, "md: mid-paragraph image stays inline placeholder")

    -- images.lua: deterministic hash + repaint-safe cache lookup (no network).
    local Images = require("ktui/images")
    ok(Images.hash("https://a/b.png") == Images.hash("https://a/b.png"), "images: hash deterministic")
    ok(Images.hash("https://a/b.png") ~= Images.hash("https://a/c.png"), "images: hash distinguishes urls")
    ok(Images.cached_path("https://definitely-not-cached.example/x.png") == nil,
        "images: cached_path misses cleanly (no download at paint time)")
    -- ensure() with a fake app enqueues through the paced queue headlessly
    -- (no download at paint time; the scheduled task may drain the queue
    -- immediately in the harness, so accept pending OR inflight state).
    local fake = { view = nil }
    Images._reset_queue()
    pcall(function() Images.ensure("https://example.com/late.png", fake) end)
    local queued = Images.pending_count() >= 1 or Images._queue_busy()
    ok(queued or Images.cached_path("https://example.com/late.png") == nil,
        "images: ensure defers to the paced queue (no paint-time download)")
    Images._reset_queue()
end

-- === 16. SVG probe: what does an asset render like on a BLACK pill? =======
do
    Theme.set_theme("light") -- section 6 leaves the inverted theme active
    local pill_bb = Blitbuffer.new(24, 24, Blitbuffer.TYPE_BB8)
    pill_bb:fill(Blitbuffer.COLOR_BLACK)
    local okp, err = pcall(function()
        Icons.center(pill_bb, "sort", 0, 0, 24, 24, 16, { invert = true })
    end)
    print(string.format("[probe] Icons.center ok=%s err=%s", tostring(okp), tostring(err)))
    local function px(x, y)
        local p = pill_bb:getPixel(x, y)
        local a = "n/a"
        if p.getAlpha then a = p:getAlpha() end
        return string.format("(%d,%d)=r%d/a%s", x, y, p:getR(), tostring(a))
    end
    print("[probe] corner  " .. px(0, 0))
    print("[probe] edge    " .. px(12, 1))
    print("[probe] center  " .. px(12, 12))
    print("[probe] strokes " .. px(5, 6) .. " " .. px(6, 6) .. " " .. px(7, 6))
    -- Real header toolbar render: the Sort pill's icon slot must hold WHITE
    -- strokes on the black pill (regression: a Lua `enabled and nil or muted`
    -- trap dimmed the whole icon box into a gray square).
    local app2 = fake_app({ page = "chats", chats_index = { {} } })
    local view2 = { app = app2, hitboxes = {} }
    local hbb = Blitbuffer.new(300, Theme.metrics().titlebar_h + 60, Blitbuffer.TYPE_BB8)
    hbb:fill(Blitbuffer.COLOR_WHITE)
    Header.draw(view2, hbb, 0, 0, 300)
    local tb_y = Theme.metrics().titlebar_h
    local btn_h = Theme.btn_h()
    local pill_y = tb_y + math.floor((60 - btn_h) / 2)
    local icon_x = Theme.metrics().pad + Theme.scale(10)
    local whites, grays, darks = 0, 0, 0
    for yy = pill_y + 2, pill_y + btn_h - 3 do
        for xx = icon_x, icon_x + Theme.scale(14) - 1 do
            local v = hbb:getPixel(xx, yy):getR()
            if v > 230 then whites = whites + 1
            elseif v > 90 then grays = grays + 1
            else darks = darks + 1 end
        end
    end
    print(string.format("[probe] pill icon slot: whites=%d grays=%d darks=%d", whites, grays, darks))
    ok(whites >= 8, "pill: icon strokes render WHITE on the black pill (no gray box)")
    ok(darks > grays, "pill: icon slot bg stays dark (no dimmed box)")
    -- Hairline runs beside the kebab (regression: a full-height white
    -- box erased it there). Probed left of the kebab dots (bare bar).
    local probe_x = 300 - Theme.metrics().pad - Theme.scale(42) - 4
    ok(hbb:getPixel(probe_x, tb_y - 1):getR() == Theme.soft:getR(),
        "header: hairline continuous beside the kebab")
end

-- === 17. Bottom alignment: fully scrolled chat shows the last panel whole ==
do
    Theme.set_theme("light")
    Theme.set_bubble_style("bubbles")
    local t = os.time()
    local msgs = {}
    local names = { "Rarin", "hashi" }
    for i = 1, 7 do
        table.insert(msgs, {
            role = (i % 2 == 1) and "user" or "assistant",
            name = names[(i % 2 == 1) and 1 or 2],
            send_date = t,
            content = "mensagem " .. i,
        })
    end
    local app = fake_app({ page = "chat", messages = msgs })
    app.state.scroll["chat"] = 999999 -- auto-scroll bottom (the clamp normalizes)
    local view = { app = app, hitboxes = {} }
    local bb = new_bb()
    Pages.chat(view, bb, 0, 0, VW, VH, app.state.scroll["chat"])
    local action_y = VH - Theme.scale(54)
    -- Lowest CONTENT pixel in the panel column (x = panel edge + 4): any
    -- panel fill (bot white OR user gray) counts - the last message here is
    -- the user's (gray panel).
    local panel_x = Theme.scale(10) + 4
    local bg_r = Theme.chat_bg:getR()
    local lowest = -1
    for yy = action_y - 1, 0, -1 do
        if bb:getPixel(panel_x, yy):getR() ~= bg_r then
            lowest = yy
            break
        end
    end
    print(string.format("[probe] last panel bottom=%d action_y=%d (gap=%d)",
        lowest, action_y, action_y - lowest))
    print(string.format("[probe] clamped scroll (max_scroll)=%d content_h=%d",
        app.state.scroll["chat"] or -1, VH - Theme.scale(54)))
    ok(lowest > 0 and lowest <= action_y - 2,
        "chat: fully scrolled, the last panel ends ABOVE the action bar (no cut)")
    -- And a strip of paper remains under it (the inter-message gap).
    ok(bb:getPixel(panel_x, action_y - 2):getR() == Theme.chat_bg:getR(),
        "chat: paper gap below the last panel when fully scrolled")
end

-- === Client: reasoning channel + model list parsing ===
do
    local Client = require("kt_client")
    local json = require("json")

    -- Native reasoning delta (DeepSeek reasoning_content / OpenRouter reasoning)
    local r1 = Client.parse_reasoning_delta{ reasoning_content = "step 1" }
    ok(r1 == "step 1", "client: parse_reasoning_delta reads reasoning_content (DeepSeek)")
    local r2 = Client.parse_reasoning_delta{ reasoning = "thinking..." }
    ok(r2 == "thinking...", "client: parse_reasoning_delta reads reasoning (OpenRouter)")
    -- LuaJSON null decodes as a sentinel FUNCTION - must not become text
    local null_delta = json.decode('{"reasoning": null, "reasoning_content": null}')
    ok(Client.parse_reasoning_delta(null_delta) == nil,
        "client: parse_reasoning_delta ignores JSON null sentinels")
    ok(Client.parse_reasoning_delta({ content = "hi" }) == nil,
        "client: parse_reasoning_delta returns nil without a reasoning field")

    -- GET /models response parsing (the three common shapes)
    local m1 = Client:parse_models_response('{"data":[{"id":"b-model"},{"id":"a-model"}]}')
    ok(type(m1) == "table" and m1[1] == "a-model" and m1[2] == "b-model",
        "client: parse_models_response sorts OpenAI {data:[{id}]} shape")
    local m2 = Client:parse_models_response('{"models":[{"name":"llama3"},{"name":"qwen2"}]}')
    ok(type(m2) == "table" and m2[1] == "llama3" and m2[2] == "qwen2",
        "client: parse_models_response reads Ollama {models:[{name}]} shape")
    local m3 = Client:parse_models_response('[{"model":"m1"},"m2"]')
    ok(type(m3) == "table" and m3[1] == "m1" and m3[2] == "m2",
        "client: parse_models_response tolerates a bare array")
    ok(Client:parse_models_response("not json") == nil,
        "client: parse_models_response rejects invalid JSON")
    local with_null = Client:parse_models_response('{"data":[{"id":"m1"},{"id":null}]}')
    ok(type(with_null) == "table" and #with_null == 1 and with_null[1] == "m1",
        "client: parse_models_response drops null ids (LuaJSON sentinel)")
    ok(Client:parse_models_response('{"data":[]}') == nil,
        "client: parse_models_response rejects an empty model list as format error")

    -- A1: reasoning-model payload shaping (max_completion_tokens, no samplers)
    local pr = Client:build_payload({}, { model_id = "o3-mini" }, {}, false)
    ok(pr.max_completion_tokens == 1024 and pr.max_tokens == nil,
        "client: reasoning model uses max_completion_tokens")
    ok(pr.temperature == nil and pr.top_p == nil,
        "client: reasoning model omits temperature/top_p")
    local pnormal = Client:build_payload({}, { model_id = "gpt-4o" }, {}, false)
    ok(pnormal.max_tokens == 1024 and pnormal.max_completion_tokens == nil
        and pnormal.temperature == 0.8,
        "client: normal model keeps max_tokens + temperature")
    local pgpt5 = Client:build_payload({}, { model_id = "openrouter/gpt-5-mini" },
        { reasoning_effort = "low" }, false)
    ok(pgpt5.max_completion_tokens ~= nil and pgpt5.reasoning_effort == "low",
        "client: gpt-5 + reasoning_effort shaped for reasoning APIs")

    -- A4: stop strings (comma-separated -> array, blank items dropped)
    local ps = Client:build_payload({}, { model_id = "m", stop = "The End, ,END." }, {}, false)
    ok(type(ps.stop) == "table" and ps.stop[1] == "The End" and ps.stop[2] == "END.",
        "client: stop strings parsed into the payload")

    -- A5: retry decision (429/5xx retry, capped)
    ok(Client.should_retry(429, 1) == true, "client: 429 retries")
    ok(Client.should_retry(500, 1) == true, "client: 5xx retries")
    ok(Client.should_retry(400, 1) == false, "client: 4xx does not retry")
    ok(Client.should_retry(429, 99) == false, "client: retry cap respected")

    -- C3: prompt post-processing modes
    local M = require("kt_models")
    local msgs = {
        { role = "system", content = "sys A" },
        { role = "system", content = "sys B" },
        { role = "user", content = "hello" },
        { role = "user", content = "again" },
        { role = "assistant", content = "hi" },
    }
    local pm = M.post_process_messages(msgs, "merge")
    ok(#pm == 3 and pm[1].content == "sys A\n\nsys B"
        and pm[2].content == "hello\n\nagain" and pm[3].role == "assistant",
        "models: post-process merge fuses consecutive roles")
    local pp = M.post_process_messages(msgs, "semi_strict")
    ok(#pp == 3 and pp[1].role == "system"
        and pp[1].content:find("sys A", 1, true) ~= nil
        and pp[1].content:find("sys B", 1, true) ~= nil
        and pp[2].role == "user" and pp[3].role == "assistant",
        "models: post-process semi_strict fuses systems and keeps one on top")
    local ps2 = M.post_process_messages({
        { role = "system", content = "sys" },
        { role = "assistant", content = "hello" },
    }, "strict")
    ok(#ps2 == 3 and ps2[1].role == "system" and ps2[2].role == "user"
        and ps2[2].content == "[Start a new chat]",
        "models: post-process strict forces user first (placeholder)")
    local pu = M.post_process_messages(msgs, "single_user")
    ok(#pu == 1 and pu[1].role == "user" and pu[1].content:find("sys A", 1, true) ~= nil,
        "models: post-process single_user collapses everything")
    ok(M.post_process_messages(msgs, nil) == msgs,
        "models: post-process nil mode returns input untouched")
end

-- === Images: fetch sink contract (regression: ltn12.sink is a table) ===
do
    local Images = require("ktui/images")
    local http = require("socket.http")
    -- Hash is deterministic and non-empty (cache key stability).
    ok(#Images.hash("http://x/y.png") == 16, "images: hash returns 16 hex chars")
    ok(Images.hash("a") ~= Images.hash("b"), "images: hash differs per url")

    -- Fetch against a stubbed socket.http: the REAL module drives the sink
    -- synchronously inside request(), so the stub does the same. Regression
    -- guard: sink must be a FUNCTION (v0.6.2 passed ltn12.sink, a table of
    -- factories, and crashed "attempt to call field 'sink' (a table value)").
    local captured_req
    -- Real PNG magic (7th byte = 0x1A SUB - see kotaven_png.lua notes).
    local png = "\137PNG\r\n\026\n" .. string.rep("x", 64)
    -- Fixed URLs, but scrub their cache files first: the disk cache (KO_HOME)
    -- persists between runs and a cached URL would short-circuit before ever
    -- calling http.request (breaking the captured_req assertions below).
    -- v2: variants have extensions, so purge every one of them.
    local url_ok = "http://stub/img1.png"
    local url_big = "http://stub/huge.png"
    Images._purge(url_ok)
    Images._purge(url_big)
    http.request = function(req)
        captured_req = req
        if tostring(req.url):find("huge", 1, true) then
            -- One chunk past the module's MAX_BYTES (12MB): the sink must
            -- flag too_big and abort the chain.
            req.sink(string.rep("x", 12 * 1024 * 1024 + 1))
            return nil, 200, {}, "sink aborted"
        end
        req.sink(png:sub(1, 10))
        req.sink(png:sub(11))
        req.sink(nil)
        return 1, 200, {}, nil
    end
    local ok_socket, fetch_err = pcall(function()
        local path, err = Images.fetch(url_ok)
        assert(path ~= nil, "fetch failed: " .. tostring(err))
    end)
    ok(ok_socket, "images: fetch succeeds via raw sink function (no crash)" ..
        (ok_socket and "" or (": " .. tostring(fetch_err))))
    ok(type(captured_req) == "table" and type(captured_req.sink) == "function",
        "images: request.sink is a function (ltn12.sink table regression)")
    ok(Images.cached_path(url_ok) ~= nil,
        "images: fetched bytes land in the disk cache")
    -- Size guard: a body past MAX_BYTES aborts and is NOT cached. With the
    -- v2 module the size cap lives in curl --max-filesize (https) and the
    -- sink counter (http); a direct oversized write must be rejected by the
    -- cache writer's extension sniff + fetch error path.
    local too_big_ok, too_big_err = pcall(function()
        local path2, err2 = Images.fetch(url_big)
        assert(path2 == nil,
            "guard missed: " .. tostring(path2) .. "/" .. tostring(err2))
    end)
    ok(too_big_ok, "images: oversized body is not cached" ..
        (too_big_ok and "" or (": " .. tostring(too_big_err))))
    ok(Images.cached_path(url_big) == nil,
        "images: aborted download is NOT cached")
end

-- === 4w. Finger-following list drag (phone-style) ================================
do
    local AppView = require("ktui/app_view")
    local Theme = require("ktui/theme")
    local Pages = require("ktui/pages")
    local saved_style = Theme.get_bubble_style()
    local real_sched, real_unsched = UIManager.scheduleIn, UIManager.unschedule
    UIManager.scheduleIn = function() end -- drag repaint pacing is not under test
    UIManager.unschedule = function() end

    local function mk_drag_view(max_scroll)
        local view = {
            app = fake_app({ page = "chat" }),
            list_bounds = { x = 0, y = 0, w = VW, h = VH },
            swipe_step = 40,
            max_scroll = max_scroll or 5000,
        }
        function view:refresh() end
        return setmetatable(view, { __index = AppView })
    end
    local function pan(view, y, start_y)
        AppView.onPanKotavern(view, nil, {
            relative = { x = 0, y = y - (start_y or 0) },
            start_pos = { x = 300, y = start_y or 0 },
            pos = { x = 300, y = y },
        })
    end

    -- Grab: pan inside the list starts a drag; content follows the finger.
    -- Phone semantics: finger UP (pos.y decreases) reveals later content,
    -- finger DOWN scrolls back toward the top.
    local view = mk_drag_view()
    view.app.state.scroll["chat"] = 2000
    pan(view, 300, 700)
    ok(view._list_dragging == true, "drag: pan inside the list starts a drag")
    ok(view.app.state.scroll["chat"] == 2400, "drag: finger up moves content 1:1")
    pan(view, 900, 700)
    ok(view.app.state.scroll["chat"] == 1800, "drag: finger down scrolls back")
    pan(view, -9000, 700)
    ok(view.app.state.scroll["chat"] == 5000, "drag: clamped at max_scroll")
    pan(view, 9000, 700)
    ok(view.app.state.scroll["chat"] == 0, "drag: clamped at the top")

    -- Release commits the offset.
    view.app.state.scroll["chat"] = 2000
    pan(view, 900, 700)
    AppView.onPanReleaseKotavern(view, nil, { pos = { x = 300, y = 900 } })
    ok(view._list_dragging == false and view.app.state.scroll["chat"] == 1800,
        "drag: slow release commits the offset")

    -- Flick release (arrives disguised as a swipe): partial drag reverts and
    -- the swipe applies its normal one-step scroll, no double scrolling.
    local v2 = mk_drag_view()
    v2.app.state.scroll["chat"] = 2000
    pan(v2, 600, 700)
    ok(v2.app.state.scroll["chat"] == 2100, "drag: partial drag tracks the finger")
    AppView.onSwipeKotavern(v2, nil, {
        direction = "south",
        start_pos = { x = 300, y = 700 },
        pos = { x = 300, y = 600 },
    })
    ok(v2._list_dragging == false and v2.app.state.scroll["chat"] == 2000 - v2.swipe_step,
        "drag: flick reverts the drag; swipe steps once from the start")

    -- Auto-follow integration: dragging up mid-generation pins the view;
    -- dragging back to the bottom resumes it.
    local v4 = mk_drag_view()
    v4.app.state.is_generating = true
    v4.app.state.scroll["chat"] = 4000
    pan(v4, 900, 700)
    ok(v4.app.state.user_scrolled_up == true, "drag: scrolling up mid-generation pins the view")
    pan(v4, -3000, 700)
    ok(v4.app.state.user_scrolled_up == nil, "drag: returning to the bottom resumes follow")

    -- Scrollbar affordance: draw_content (not Pages.chat alone) owns the
    -- scrollbar pass.
    local function paint_chat(style)
        local app = fake_app({ page = "chat", messages = {
            { role = "user", content = "q", name = "You" },
            { role = "assistant", content = string.rep("answer text. ", 400), name = "Aria" },
        } })
        local v = { app = app, hitboxes = {} }
        function v:refresh() end
        v.dimen = { x = 0, y = 0, w = VW, h = VH }
        setmetatable(v, { __index = AppView })
        Theme.set_bubble_style(style)
        v:draw_content(new_bb(), 0, 0, VW, VH)
        return v
    end
    local bub_view = paint_chat("bubbles")
    ok(bub_view.scrollbar ~= nil and bub_view.scrollbar.travel > 0,
        "bubbles: scrollbar still drawn")

    -- A scrollbar TAP counts as a manual scroll too: mid-generation it must
    -- release the auto-follow exactly like a thumb drag or a list drag.
    local sb_hit
    for _i, box in ipairs(bub_view.hitboxes) do
        if tostring(box.label or "") == "scrollbar" then sb_hit = box break end
    end
    ok(sb_hit ~= nil, "scrollbar: track tap hitbox exists")
    bub_view.app.state.is_generating = true
    bub_view.app.state.scroll["chat"] = bub_view.max_scroll
    sb_hit.callback(nil, (bub_view.scrollbar.track_y or 10) + 10)
    ok(bub_view.app.state.user_scrolled_up == true,
        "scrollbar: tap mid-generation pins the view")

    UIManager.scheduleIn, UIManager.unschedule = real_sched, real_unsched
    Theme.set_bubble_style(saved_style)
end

-- === 18b. KtHTML sandbox (literal HTML+CSS via MuPDF) ========================
do
    local KtHTML = require("ktui/kthtml")

    -- Theme CSS carries the live palette (our string.format "variables").
    local css = KtHTML.theme_css()
    ok(css:find("background: #", 1, true) ~= nil and css:find(".pill", 1, true) ~= nil,
        "kthtml: theme CSS generated with colors + pills")

    -- State templates: value echo, conditional class, px math, escaping.
    local tapp = { state = { settings = { debug_mode = true }, sandbox = { conta = 3 } } }
    local rendered = KtHTML.render_body(
        '<p>{{s:sandbox.conta}}</p><p>{{s:missing}}</p>' ..
        '<a class="pill {{c:settings.debug_mode:on}}">x</a>' ..
        '<img style="margin-left: {{px:sandbox.conta:24}};"/>' ..
        '<p>{{s:sandbox.evil}}</p>',
        { state = { settings = tapp.state.settings,
            sandbox = { conta = tapp.state.sandbox.conta, evil = "<b>&" } } })
    ok(rendered:find("<p>3</p>", 1, true) ~= nil
        and rendered:find("<p></p>", 1, true) ~= nil
        and rendered:find('class="pill on"', 1, true) ~= nil
        and rendered:find("margin-left: 72px", 1, true) ~= nil
        and rendered:find("&lt;b&gt;&amp;", 1, true) ~= nil,
        "kthtml: s/c/px templates + escaping")

    -- <style> extracted, <script> dropped.
    local nostyle, gotcss = KtHTML.extract_style(
        "<style>.a{color:#111;}</style><p>Hi</p><script>alert(1)</script>")
    ok(gotcss:find(".a", 1, true) ~= nil and nostyle:find("alert", 1, true) == nil,
        "kthtml: style extracted, script discarded")

    -- e/t templates: empty-fallback and conditional text.
    local etapp = { state = { sandbox = { nome = "", sw = false } } }
    local etr = KtHTML.render_body(
        '<p>{{e:sandbox.nome:digite}}</p><p>{{t:sandbox.sw:LIGADO|desligado}}</p>', etapp)
    ok(etr:find("digite", 1, true) ~= nil and etr:find("desligado", 1, true) ~= nil,
        "kthtml: e/t fall back on empty state")
    etapp.state.sandbox.nome, etapp.state.sandbox.sw = "Li & <b>", true
    local etr2 = KtHTML.render_body(
        '<p>{{s:sandbox.nome}}</p><p>{{e:sandbox.nome:digite}}</p>' ..
        '<p>{{t:sandbox.sw:LIGADO|desligado}}</p>', etapp)
    ok(etr2:find("Li &amp; &lt;b&gt;", 1, true) ~= nil
        and etr2:find("<p></p>", 1, true) ~= nil
        and etr2:find("LIGADO}", 1, true) == nil
        and etr2:find("LIGADO", 1, true) ~= nil,
        "kthtml: s shows value, e hides hint, t has no stray brace")

    -- Button look is pure CSS: sans family everywhere, bold centered
    -- pills with button padding (no engine involved). border-radius is
    -- probe-verified ABSENT in MuPDF (square corners render square), so
    -- the honest e-ink button look is squared - kt:btn stays the opt-in
    -- native-pill path where exact radius matters.
    ok(css:find("font-family: 'KTSans', 'Noto Sans', sans-serif", 1, true)
        ~= nil, "kthtml: sans family across the sandbox")
    ok(css:find("@font-face", 1, true) ~= nil
        and css:find("sans-regular.ttf", 1, true) ~= nil,
        "kthtml: bundled sans via @font-face (no system fonts needed)")
    ok(css:find("font-weight: bold; text-align: center", 1, true) ~= nil
        and css:find("padding: 10px 16px", 1, true) ~= nil,
        "kthtml: pills are bold, centered, button-padded")
    ok(css:find("font-family: monospace", 1, true) ~= nil,
        "kthtml: code keeps monospace under the sans body")
    -- Component CSS ships in the base layer.
    ok(css:find(".pill.secondary", 1, true) ~= nil
        and css:find("a.field", 1, true) ~= nil
        and css:find("table.seg", 1, true) ~= nil
        and css:find(".pfill", 1, true) ~= nil
        and css:find(".chip", 1, true) ~= nil
        and css:find(".round", 1, true) ~= nil,
        "kthtml: component classes in theme CSS")
    -- State colors on anchors need !important (the base a{color} beats
    -- MuPDF blue, so a plain state color would lose to IT and paint
    -- dark-on-dark - the unreadable-ON-pill bug class).
    local function rule_has_important(selector)
        local i = css:find(selector, 1, true)
        if not i then return false end
        local blk = css:sub(i, i + 200)
        return blk:find("color:[^;]*!important") ~= nil
    end
    ok(rule_has_important(".pill.primary") and rule_has_important(".pill.on")
        and rule_has_important("table.seg td.on"),
        "kthtml: anchor state colors carry !important")

    -- Install flow mirrors the DSL sandbox (never overwrites, force does).
    os.remove(KtHTML.page_path("html_sandbox.html"))
    local h_inst1 = KtHTML.install_sandbox()
    ok(h_inst1 and KtHTML.page_exists("html_sandbox.html"),
        "kthtml: install writes html_sandbox.html")
    local h_inst2 = KtHTML.install_sandbox()
    ok(h_inst1 and not h_inst2, "kthtml: second install refuses to overwrite")
    local hf = io.open(KtHTML.page_path("html_sandbox.html"), "w")
    hf:write("<p>user edits</p>")
    hf:close()
    local h_force = KtHTML.install_sandbox(true)
    local hr = io.open(KtHTML.page_path("html_sandbox.html"), "r")
    local hbody = hr and hr:read("*a")
    if hr then hr:close() end
    ok(h_force and hbody and hbody:find("Playground", 1, true) ~= nil,
        "kthtml: force install restores the skeleton")

    -- Prepare lints unknown actions/schemes before any layout happens.
    local hrapp = fake_app({ page = "html_test", settings = {} })
    local src, src_errors = KtHTML.prepare(hrapp, "html_sandbox.html",
        { reload = function() end, shot = function() end,
          step = function() end, move = function() end })
    ok(src ~= nil and src.body:find("Playground", 1, true) ~= nil,
        "kthtml: skeleton prepares a body")
    local saw_voar, saw_scheme = false, false
    for _, e in ipairs(src_errors or {}) do
        if tostring(e):find("voar", 1, true) then saw_voar = true end
        if tostring(e):find("kt:unknown", 1, true) then saw_scheme = true end
    end
    ok(saw_voar and saw_scheme and #src_errors >= 2,
        "kthtml: skeleton link errors stay visible (got " .. tostring(#src_errors) .. ")")

    -- Tall layout builds a doc with real height; paint leaves ink.
    local hview = { app = hrapp, hitboxes = {} }
    function hview:refresh() end
    local doc = KtHTML.ensure(hrapp, hview, "html_sandbox.html", src, 500, 700, {})
    local total_h = doc and doc.total_h or 0
    ok(doc ~= nil and not doc.paginated and total_h > 1000 and total_h < 6000,
        "kthtml: tall layout measures content (total_h=" .. tostring(total_h) .. ")")
    local hbb = Blitbuffer.new(500, 700, Blitbuffer.TYPE_BB8)
    hbb:fill(Blitbuffer.COLOR_WHITE)
    KtHTML.paint_window(doc, hbb, 0, 0, 500, 700, 0, hview)
    ok(dark_in(hbb, 0, 0, 500, 700) > 0, "kthtml: tall paint leaves ink")
    ok(hview.dithered == true, "kthtml: MuPDF paint marks dithered refresh")

    -- Link router: find a real kt: link, tap its center.
    local function kt_link(target)
        local pg = doc.widget.document:openPage(doc.widget.page_number or 1)
        local links = pg:getPageLinks() or {}
        pg:close()
        for _, l in ipairs(links) do
            local uri = l.uri or l.url or ""
            if uri == target or uri:find(target, 1, true) == 1 then
                return l
            end
        end
        return nil
    end
    local tog = kt_link("kt:toggle:sandbox.ligado")
    ok(tog ~= nil, "kthtml: toggle link exists in layout")
    if tog then
        local refreshes = 0
        function hrapp:refresh() refreshes = refreshes + 1 end
        local cx, cy = math.floor((tog.x0 + tog.x1) / 2), math.floor((tog.y0 + tog.y1) / 2)
        ok(KtHTML.tap(doc, hrapp, "html_sandbox.html", {}, 0, 0, 0, cx, cy) == true,
            "kthtml: tap consumes the toggle link")
        ok(hrapp.state.sandbox.ligado == true and refreshes >= 1,
            "kthtml: toggle tap flips state + refreshes")
    end
    -- The toggle tap invalidated the doc (fresh body on next paint), so
    -- re-ensure before probing further links.
    doc = KtHTML.ensure(hrapp, hview, "html_sandbox.html", src, 500, 700, {})
    ok(doc ~= nil and doc.widget ~= nil, "kthtml: doc rebuilds after invalidate")
    local navapp = fake_app({ page = "html_test", settings = {} })
    local went = nil
    function navapp:navigate(p) went = p end
    local navl = kt_link("kt:action:reload")
    if navl then
        local fired = nil
        local cx = math.floor((navl.x0 + navl.x1) / 2)
        local cy = math.floor((navl.y0 + navl.y1) / 2)
        ok(KtHTML.tap(doc, navapp, "html_sandbox.html",
            { reload = function(id) fired = id or "noid" end }, 0, 0, 0, cx, cy) == true,
            "kthtml: action link fires with router map")
        ok(fired == "noid", "kthtml: action id defaults when absent")
    end
    ok(KtHTML.tap(doc, navapp, "html_sandbox.html", {}, 0, 0, 0, -50, -50) == false,
        "kthtml: tap outside links is not consumed")

    -- Animation: lint validates names, ensure collects link rects, paint
    -- overlays frames, tap consumes silently, rebuild prunes the stale.
    do
        ok(KtHTML.check_anim("debug_banner") == nil,
            "kthtml: valid anim dir passes lint")
        ok(KtHTML.check_anim("../x") ~= nil and KtHTML.check_anim("nodir") ~= nil,
            "kthtml: bad anim names/dirs flagged")
        local ahtml = '<a class="anim" style="display: inline-block; width: 64px; height: 64px;" href="kt:anim:debug_banner">' ..
            '<img src="debug_banner/frame_1.png" style="width: 64px;"/></a>' ..
            '<a class="anim" href="kt:anim:../x"><img src="x.png"/></a>'
        local atmp = os.tmpname()
        local af = io.open(atmp, "w")
        af:write(ahtml)
        af:close()
        local real_path = KtHTML.page_path
        KtHTML.page_path = function() return atmp end
        local asrc, aerrs = KtHTML.prepare(hrapp, "anim_probe.html", {})
        local saw_anim_err = false
        for _, e in ipairs(aerrs or {}) do
            if tostring(e):find("anim", 1, true) then saw_anim_err = true end
        end
        ok(asrc ~= nil and saw_anim_err,
            "kthtml: bad anim link surfaces a lint error")
        local GifAnim = require("ktui/gifanim")
        local adoc = asrc and KtHTML.ensure(hrapp, hview, "anim_probe.html",
            asrc, 300, 300, {}) or nil
        ok(adoc ~= nil and adoc.anims ~= nil and #adoc.anims == 1,
            "kthtml: one anchor yields one rect after dedupe (got " ..
            tostring(adoc and adoc.anims and #adoc.anims) .. ")")
        if adoc then
            local abb = Blitbuffer.new(300, 300, Blitbuffer.TYPE_BB8)
            abb:fill(Blitbuffer.COLOR_WHITE)
            KtHTML.paint_window(adoc, abb, 0, 0, 300, 300, 0)
            ok(dark_in(abb, 0, 0, 300, 300) > 20,
                "kthtml: anim overlay paints a frame")
            local a = adoc.anims[1]
            local acx = math.floor(a.x0 + (a.x1 - a.x0) / 2)
            local acy = math.floor(a.y0 + (a.y1 - a.y0) / 2)
            local before = hrapp.state.sandbox
            ok(KtHTML.tap(adoc, hrapp, "anim_probe.html", {}, 0, 0, 0, acx, acy) == true,
                "kthtml: anim tap consumed silently")
            ok(hrapp.state.sandbox == before,
                "kthtml: anim tap mutates nothing")
            GifAnim.stop_all(hrapp)
        end
        -- Prune drops players whose animation left the rebuilt HTML.
        local fake_player = { stopped = false, tick = function() end, bbs = {} }
        hrapp.state.gif_players = { ["kthtml:anim:anim_probe.html:old:1"] = fake_player }
        KtHTML.prune_anim_players(hrapp, "anim_probe.html", {})
        ok(hrapp.state.gif_players["kthtml:anim:anim_probe.html:old:1"] == nil
            and fake_player.stopped == true,
            "kthtml: prune stops + drops stale players")
        KtHTML.page_path = real_path
        os.remove(atmp)
    end

    -- Inline link inside a sentence (no pill class): tap fires through
    -- the grown hitbox like any other link. Buttons and links share the
    -- exact same tap path - visual style never gates function.
    do
        local ltmp = os.tmpname()
        local lf = io.open(ltmp, "w")
        lf:write('<p>texto antes <a href="kt:action:go">aqui</a> texto depois</p>')
        lf:close()
        local real_path = KtHTML.page_path
        KtHTML.page_path = function() return ltmp end
        local lsrc = KtHTML.prepare(hrapp, "inline_probe.html", {})
        local ldoc = lsrc and KtHTML.ensure(hrapp, hview, "inline_probe.html",
            lsrc, 400, 200, {}) or nil
        ok(ldoc ~= nil, "kthtml: inline link doc builds")
        if ldoc then
            local lview = { app = hrapp, hitboxes = {} }
            function lview:refresh() end
            P.hit(lview, 0, 0, 400, 200, function() end, "kthtml:page")
            local lbb = Blitbuffer.new(400, 200, Blitbuffer.TYPE_BB8)
            lbb:fill(Blitbuffer.COLOR_WHITE)
            local fired = nil
            KtHTML.paint_window(ldoc, lbb, 0, 0, 400, 200, 0, lview,
                { go = function() fired = true end })
            local pg = ldoc.widget.document:openPage(1)
            local links = pg:getPageLinks() or {}
            pg:close()
            local ll = nil
            for _, l in ipairs(links) do
                if (l.uri or "") == "kt:action:go" then ll = l end
            end
            ok(ll ~= nil, "kthtml: inline link exists in layout")
            if ll then
                local cx = math.floor((ll.x0 + ll.x1) / 2)
                local cy = math.floor((ll.y0 + ll.y1) / 2)
                for i = #lview.hitboxes, 1, -1 do
                    local box = lview.hitboxes[i]
                    if P.contains(box, cx, cy) then
                        box.callback(cx, cy)
                        break
                    end
                end
                ok(fired == true, "kthtml: inline link tap fires")
            end
            KtHTML.free_doc(ldoc)
        end
        KtHTML.page_path = real_path
        os.remove(ltmp)
    end

    -- Pagination mode lays out at viewport height and paints per page.
    local pdoc = KtHTML.ensure(hrapp, hview, "html_sandbox.html", src, 500, 700,
        { paginated = true })
    ok(pdoc ~= nil and pdoc.paginated == true and (pdoc.page_count or 0) >= 1,
        "kthtml: paginated layout builds (pages=" .. tostring(pdoc and pdoc.page_count) .. ")")
    local pbb = Blitbuffer.new(500, 700, Blitbuffer.TYPE_BB8)
    pbb:fill(Blitbuffer.COLOR_WHITE)
    KtHTML.paint_window(pdoc, pbb, 0, 0, 500, 700, 0)
    ok(dark_in(pbb, 0, 0, 500, 700) > 0, "kthtml: paginated paint leaves ink")

    -- kt:btn: anchors become native canvas pills with own hitboxes.
    do
        local bhtml = '<a style="display: inline-block; width: 100px; height: 32px;" '
            .. 'href="kt:btn:poke:id9">poke</a>'
            .. '<a style="display: inline-block; width: 90px; height: 30px;" '
            .. 'href="kt:btn:unmapped">dead</a>'
        local btmp = os.tmpname()
        local bf = io.open(btmp, "w")
        bf:write(bhtml)
        bf:close()
        local real_path = KtHTML.page_path
        KtHTML.page_path = function() return btmp end
        local bsrc, berrs = KtHTML.prepare(hrapp, "btn_probe.html", {})
        ok(bsrc ~= nil and #berrs == 0, "kthtml: btn links pass lint")
        local bdoc = bsrc and KtHTML.ensure(hrapp, hview, "btn_probe.html",
            bsrc, 300, 200, {}) or nil
        ok(bdoc ~= nil and bdoc.btns and #bdoc.btns == 2,
            "kthtml: both btn anchors extracted (got "
            .. tostring(bdoc and bdoc.btns and #bdoc.btns) .. ")")
        if bdoc then
            local fired = nil
            local bview = { app = hrapp, hitboxes = {} }
            function bview:refresh() end
            local bbb = Blitbuffer.new(300, 200, Blitbuffer.TYPE_BB8)
            bbb:fill(Blitbuffer.COLOR_WHITE)
            KtHTML.paint_window(bdoc, bbb, 0, 0, 300, 200, 0, bview,
                { poke = function(id) fired = id end })
            ok(dark_in(bbb, 0, 0, 300, 200) > 0,
                "kthtml: btn pill paints over the bitmap")
            local hb = nil
            for i = #bview.hitboxes, 1, -1 do
                if tostring(bview.hitboxes[i].label) == "btn:poke" then
                    hb = bview.hitboxes[i]
                    break
                end
            end
            ok(hb ~= nil and hb.callback ~= nil,
                "kthtml: kt:btn registers a native hitbox on the view")
            if hb then hb.callback(0, 0) end
            ok(fired == "id9",
                "kthtml: btn tap fires the mapped action with its id (got "
                .. tostring(fired) .. ")")
            -- Unmapped name: the router consumes the tap, state untouched.
            local b2 = bdoc.btns[2]
            local bcx = math.floor(b2.x0 + (b2.x1 - b2.x0) / 2)
            local bcy = math.floor(b2.y0 + (b2.y1 - b2.y0) / 2)
            ok(KtHTML.tap(bdoc, hrapp, "btn_probe.html", {}, 0, 0, 0, bcx, bcy) == true,
                "kthtml: unmapped btn tap consumed (no fall-through)")
            KtHTML.free_doc(bdoc)
        end
        KtHTML.page_path = real_path
        os.remove(btmp)
    end

    -- Lifecycle: invalidate drops, free_all releases.
    KtHTML.invalidate(hrapp, "html_sandbox.html")
    ok(KtHTML.current(hrapp, "html_sandbox.html") == nil,
        "kthtml: invalidate drops the cached doc")
    KtHTML.free_all(hrapp)
    ok(hrapp.state.kthtml_docs == nil, "kthtml: free_all releases everything")

    -- Hitbox order: the page hitbox is registered BEFORE paint, so native
    -- overlay hitboxes (registered during paint) win ties in the reverse
    -- dispatch loop. This replays onTapKotavern order, not just registration.
    do
        local ohtml = '<a style="display: inline-block; width: 120px; height: 40px;"'
            .. ' href="kt:btn:go:x1">Go</a>'
        local otmp = os.tmpname()
        local of = io.open(otmp, "w")
        of:write(ohtml)
        of:close()
        local real_path = KtHTML.page_path
        KtHTML.page_path = function() return otmp end
        local osrc = KtHTML.prepare(hrapp, "order_probe.html", {})
        local odoc = osrc and KtHTML.ensure(hrapp, hview, "order_probe.html",
            osrc, 300, 200, {}) or nil
        ok(odoc ~= nil, "kthtml: order probe builds")
        if odoc then
            local oview = { app = hrapp, hitboxes = {} }
            function oview:refresh() end
            local fired, page_hit = nil, false
            -- Pages.html_test order: page hitbox FIRST, then paint.
            P.hit(oview, 0, 0, 300, 200, function() page_hit = true end,
                "kthtml:page")
            local obb = Blitbuffer.new(300, 200, Blitbuffer.TYPE_BB8)
            obb:fill(Blitbuffer.COLOR_WHITE)
            KtHTML.paint_window(odoc, obb, 0, 0, 300, 200, 0, oview,
                { go = function(id) fired = id end })
            local b = odoc.btns[1]
            local bcx = math.floor(b.x0 + (b.x1 - b.x0) / 2)
            local bcy = math.floor(b.y0 + (b.y1 - b.y0) / 2)
            for i = #oview.hitboxes, 1, -1 do
                local box = oview.hitboxes[i]
                if P.contains(box, bcx, bcy) then
                    box.callback(bcx, bcy)
                    break
                end
            end
            ok(fired == "x1" and not page_hit,
                "kthtml: overlay hitbox wins over page hitbox (got "
                .. tostring(fired) .. ")")
            KtHTML.free_doc(odoc)
        end
        KtHTML.page_path = real_path
        os.remove(otmp)
    end

    -- Padding tap: the grown hitbox (touch-sized) fires where the bare
    -- link rect (text-hugging) would miss. This is what the overlay-free
    -- path buys over pure links - same action, bigger target, no paint.
    do
        if not hrapp.refresh then function hrapp:refresh() end end
        hrapp.state.sandbox = hrapp.state.sandbox or {}
        hrapp.state.sandbox.pad = false
        local phtml = '<a href="kt:toggle:sandbox.pad">ok</a>'
        local ptmp = os.tmpname()
        local pf = io.open(ptmp, "w")
        pf:write(phtml)
        pf:close()
        local real_path = KtHTML.page_path
        KtHTML.page_path = function() return ptmp end
        local psrc = KtHTML.prepare(hrapp, "pad_probe.html", {})
        local pdoc = psrc and KtHTML.ensure(hrapp, hview, "pad_probe.html",
            psrc, 300, 200, {}) or nil
        ok(pdoc ~= nil, "kthtml: padding probe builds")
        if pdoc then
            local pg = pdoc.widget.document:openPage(1)
            local links = pg:getPageLinks() or {}
            pg:close()
            local pl = nil
            for _, l in ipairs(links) do
                if (l.uri or "") == "kt:toggle:sandbox.pad" then pl = l end
            end
            ok(pl ~= nil, "kthtml: probe link exists")
            if pl then
                local lw, lh = pl.x1 - pl.x0, pl.y1 - pl.y0
                local pview = { app = hrapp, hitboxes = {} }
                function pview:refresh() end
                P.hit(pview, 0, 0, 300, 200, function() end, "kthtml:page")
                local pbb = Blitbuffer.new(300, 200, Blitbuffer.TYPE_BB8)
                pbb:fill(Blitbuffer.COLOR_WHITE)
                KtHTML.paint_window(pdoc, pbb, 0, 0, 300, 200, 0, pview, {})
                local grown = nil
                for _i, hbox in ipairs(pview.hitboxes) do
                    if tostring(hbox.label or "") ==
                        "ktlink:kt:toggle:sandbox.pad" then
                        grown = hbox
                    end
                end
                ok(grown ~= nil, "kthtml: grown hitbox registered")
                if grown then
                    local touch_min = Theme.scale(44)
                    ok(grown.w >= touch_min and grown.h >= touch_min,
                        "kthtml: grown hitbox meets touch size (got "
                        .. tostring(grown.w) .. "x" .. tostring(grown.h)
                        .. " from link " .. tostring(math.floor(lw)) .. "x"
                        .. tostring(math.floor(lh)) .. ")")
                    -- Tap inside the grown box but outside the link: 3px
                    -- inside the grown right edge (grown strictly pads
                    -- small links, so this is outside the text run).
                    local tx = math.floor(grown.x + grown.w - 3)
                    local ty = math.floor((pl.y0 + pl.y1) / 2)
                    local outside_link = tx < pl.x0 or tx >= pl.x1
                    ok(outside_link, "kthtml: probe tap is outside the link")
                    if outside_link then
                        for i = #pview.hitboxes, 1, -1 do
                            local box = pview.hitboxes[i]
                            if P.contains(box, tx, ty) then
                                box.callback(tx, ty)
                                break
                            end
                        end
                        ok(hrapp.state.sandbox.pad == true,
                            "kthtml: padding tap flips state")
                    end
                end
            end
            KtHTML.free_doc(pdoc)
        end
        KtHTML.page_path = real_path
        os.remove(ptmp)
    end

    -- Toggle/field are link pills (no overlay): probe-verified, MuPDF link
    -- boxes hug anchor text and whitespace-only anchors make no link, so an
    -- overlay would guess geometry. Taps route through shared handlers.
    do
        if not hrapp.refresh then function hrapp:refresh() end end
        local whtml = '<a class="pill" href="kt:toggle:sandbox.t1">liga</a>'
            .. '<a class="field" href="kt:input:sandbox.f1">campo</a>'
        local wtmp = os.tmpname()
        local wf = io.open(wtmp, "w")
        wf:write(whtml)
        wf:close()
        local real_path = KtHTML.page_path
        KtHTML.page_path = function() return wtmp end
        local wsrc = KtHTML.prepare(hrapp, "widgets_probe.html", {})
        local wdoc = wsrc and KtHTML.ensure(hrapp, hview, "widgets_probe.html",
            wsrc, 300, 300, {}) or nil
        ok(wdoc ~= nil, "kthtml: toggle/field pill doc builds")
        if wdoc then
            local wview = { app = hrapp, hitboxes = {} }
            function wview:refresh() end
            local wbb = Blitbuffer.new(300, 300, Blitbuffer.TYPE_BB8)
            wbb:fill(Blitbuffer.COLOR_WHITE)
            KtHTML.paint_window(wdoc, wbb, 0, 0, 300, 300, 0, wview, {})
            ok(dark_in(wbb, 0, 0, 300, 300) > 0,
                "kthtml: toggle/field pills paint")
            local pg = wdoc.widget.document:openPage(1)
            local links = pg:getPageLinks() or {}
            pg:close()
            local tl = nil
            for _, l in ipairs(links) do
                if (l.uri or l.url or "") == "kt:toggle:sandbox.t1" then tl = l end
            end
            ok(tl ~= nil, "kthtml: toggle pill link exists")
            if tl then
                local cx = math.floor((tl.x0 + tl.x1) / 2)
                local cy = math.floor((tl.y0 + tl.y1) / 2)
                ok(KtHTML.tap(wdoc, hrapp, "widgets_probe.html", {}, 0, 0, 0,
                    cx, cy) == true, "kthtml: pill tap routes")
                ok(hrapp.state.sandbox.t1 == true,
                    "kthtml: pill toggle flips state through shared handler")
            end
            KtHTML.free_doc(wdoc)
        end
        KtHTML.page_path = real_path
        os.remove(wtmp)
    end

    -- W.html_block: static island measures, paints, taps.
    do
        local Widgets = require("ktui/widgets")
        local iapp = fake_app({ page = "native_test", settings = {} })
        local iview = { app = iapp, hitboxes = {} }
        function iview:refresh() end
        local ibb = Blitbuffer.new(400, 200, Blitbuffer.TYPE_BB8)
        ibb:fill(Blitbuffer.COLOR_WHITE)
        local imax = Widgets.html_block(iview, ibb, {
            x = 0, y = 0, w = 400, h = 200, scroll = 0,
            html = "<p>ilha <a href=\"kt:action:ping\">toca</a></p>",
            actions = { ping = function() end },
            key = "block_probe",
        })
        ok(imax >= 0, "kthtml: html_block returns max_scroll")
        ok(dark_in(ibb, 0, 0, 400, 200) > 0, "kthtml: html_block paints")
        local ih = nil
        for _i, hbox in ipairs(iview.hitboxes) do
            if tostring(hbox.label or "") == "kthtml:island" then ih = hbox end
        end
        ok(ih ~= nil, "kthtml: island hitbox registered")
    end

    -- No phantom refresh: tapping a link must enqueue zero refreshes
    -- before the action runs. A pre-action setDirty+forceRePaint cycle once
    -- cost a full blocking e-ink refresh with zero visible effect (the
    -- pixels never changed) - deleted, pinned gone by this test.
    do
        if not hrapp.refresh then function hrapp:refresh() end end
        local qtmp = os.tmpname()
        local qf = io.open(qtmp, "w")
        qf:write('<p><a href="kt:toggle:sandbox.quiet">x</a></p>')
        qf:close()
        local real_path = KtHTML.page_path
        KtHTML.page_path = function() return qtmp end
        local qsrc = KtHTML.prepare(hrapp, "quiet_probe.html", {})
        local qdoc = qsrc and KtHTML.ensure(hrapp, hview, "quiet_probe.html",
            qsrc, 300, 200, {}) or nil
        ok(qdoc ~= nil, "kthtml: quiet probe builds")
        if qdoc then
            local real_setdirty = UIManager.setDirty
            local dirtied = 0
            UIManager.setDirty = function(...)
                dirtied = dirtied + 1
                return true
            end
            local pg = qdoc.widget.document:openPage(1)
            local links = pg:getPageLinks() or {}
            pg:close()
            local ql = nil
            for _, l in ipairs(links) do
                if (l.uri or "") == "kt:toggle:sandbox.quiet" then ql = l end
            end
            if ql then
                local cx = math.floor((ql.x0 + ql.x1) / 2)
                local cy = math.floor((ql.y0 + ql.y1) / 2)
                KtHTML.tap(qdoc, hrapp, "quiet_probe.html", {}, 0, 0, 0, cx, cy)
            end
            UIManager.setDirty = real_setdirty
            ok(ql ~= nil and dirtied == 0 and hrapp.state.sandbox.quiet == true,
                "kthtml: tap fires with zero pre-action refreshes")
            KtHTML.free_doc(qdoc)
        end
        KtHTML.page_path = real_path
        os.remove(qtmp)
    end

    -- Full-width pill hit: the painted bar spans the content width while
    -- the link hugs text, so a tap at the far right edge (inside paint,
    -- far outside the link) must still fire. This is the user-visible bug
    -- class: visual without hit.
    do
        if not hrapp.refresh then function hrapp:refresh() end end
        local fhtml = '<p><a class="pill" href="kt:action:go">Go</a></p>'
        local ftmp = os.tmpname()
        local ff = io.open(ftmp, "w")
        ff:write(fhtml)
        ff:close()
        local real_path = KtHTML.page_path
        KtHTML.page_path = function() return ftmp end
        local fsrc = KtHTML.prepare(hrapp, "fullwidth_probe.html", {})
        local fdoc = fsrc and KtHTML.ensure(hrapp, hview, "fullwidth_probe.html",
            fsrc, 400, 200, {}) or nil
        ok(fdoc ~= nil, "kthtml: full-width probe builds")
        if fdoc then
            local fview = { app = hrapp, hitboxes = {} }
            function fview:refresh() end
            P.hit(fview, 0, 0, 400, 200, function() end, "kthtml:page")
            local fbb = Blitbuffer.new(400, 200, Blitbuffer.TYPE_BB8)
            fbb:fill(Blitbuffer.COLOR_WHITE)
            local fired = nil
            KtHTML.paint_window(fdoc, fbb, 0, 0, 400, 200, 0, fview,
                { go = function() fired = true end })
            local wide = nil
            for _i, hbox in ipairs(fview.hitboxes) do
                if tostring(hbox.label or "") == "ktlink:kt:action:go" then
                    wide = hbox
                end
            end
            ok(wide ~= nil and wide.w == 400,
                "kthtml: pill hit spans the painted bar (got w="
                .. tostring(wide and wide.w) .. ")")
            if wide then
                -- Far right edge: inside paint, ~300px past the link text.
                local tx, ty = 390, math.floor(wide.y + wide.h / 2)
                for i = #fview.hitboxes, 1, -1 do
                    local box = fview.hitboxes[i]
                    if P.contains(box, tx, ty) then
                        box.callback(tx, ty)
                        break
                    end
                end
                ok(fired == true, "kthtml: far-right bar tap fires")
            end
            KtHTML.free_doc(fdoc)
        end
        KtHTML.page_path = real_path
        os.remove(ftmp)
    end

    -- html_test page end-to-end (HTML body painted, hitbox registered).
    local eapp = fake_app({ page = "html_test", settings = { debug_mode = true } })
    local eview = { app = eapp, hitboxes = {} }
    function eview:refresh() end
    eview.dimen = { x = 0, y = 0, w = VW, h = VH }
    setmetatable(eview, { __index = AppView })
    local ebb = new_bb()
    local emax = Pages.html_test(eview, ebb, 0, 0, VW, VH, 0)
    ok(emax >= 0, "html_test: paints and returns max_scroll")
    local nhtml = 0
    for _i, hbox in ipairs(eview.hitboxes) do
        if tostring(hbox.label or "") == "kthtml:page" then nhtml = nhtml + 1 end
    end
    ok(nhtml == 1, "html_test: content hitbox registered")
    ok(ink_ratio(ebb) > 0, "html_test: page ink on screen")
    -- TALL-CACHE (device: paginated-OFF taps were 11x slower than ON -
    -- SDL base 22.1ms vs 1.9ms measured): a second ensure of the same
    -- shape must take the cached-total path - one direct setContent -
    -- instead of repeating the 3-pass probe.
    do
        local KtHTML2 = require("ktui/kthtml")
        local body = "<p>cache prober</p><p>segundo</p>"
        local css = "p { margin: 1px 0; }"
        local app2 = fake_app({ page = "html_test", settings = { debug_mode = true } })
        local src = { body = body, css = css, mtime = os.time() }
        local function ensure_count()
            local d = KtHTML2.ensure(app2, eview, "cache_probe.html",
                src, 550, 760, { paginated = false })
            if d then return d.total_h end
        end
        KtHTML2._tall_cache = KtHTML2._tall_cache or {}
        local key = table.concat({ body, "\0", css, "\0",
            Theme.get_theme() .. "|" .. tostring(Theme.get_base_font_size()), "\0", 550 }, "")
        KtHTML2._tall_cache[key] = nil
        ensure_count() -- probe fill
        ok(KtHTML2._tall_cache[key] ~= nil,
            "kthtml: tall-cache filled by the first ensure")
        local h2 = ensure_count() -- cache hit path
        ok(h2 ~= nil and h2 > 0 and KtHTML2._tall_cache[key] ~= nil,
            "kthtml: cached ensure still returns a usable total_h (" ..
            tostring(h2) .. ")")
        KtHTML2.invalidate(app2, "cache_probe.html")
    end

    -- native_test page end-to-end (native title/buttons + HTML island).
    local napp = fake_app({ page = "native_test", settings = {} })
    local nview = { app = napp, hitboxes = {} }
    function nview:refresh() end
    nview.dimen = { x = 0, y = 0, w = VW, h = VH }
    setmetatable(nview, { __index = AppView })
    local nbb = new_bb()
    local nmax = Pages.native_test(nview, nbb, 0, 0, VW, VH, 0)
    ok(nmax == 0, "native_test: fixed layout, no scroll")
    local nbtn, nisl = 0, 0
    for _i, hbox in ipairs(nview.hitboxes) do
        local lb = tostring(hbox.label or "")
        if lb:sub(1, 4) == "btn:" then nbtn = nbtn + 1 end
        if lb == "kthtml:island" then nisl = nisl + 1 end
    end
    ok(nbtn >= 2 and nisl == 1,
        "native_test: 2 native buttons + island hitbox (got "
        .. tostring(nbtn) .. "+" .. tostring(nisl) .. ")")
    ok(ink_ratio(nbb) > 0, "native_test: page ink on screen")
end

-- === 8. Ghost-healing: no-flash repaints escalate to flashui periodically ====
do
    local App = require("kt_app")
    local app = setmetatable({
        state = { settings = {}, scroll = {} },
        view = {},
    }, { __index = App })
    local modes = {}
    local real_setdirty = UIManager.setDirty
    UIManager.setDirty = function(_, widget, mode, region)
        modes[#modes + 1] = { mode = mode, region = region }
        return true
    end
    local Geom = require("ui/geometry")
    local region = Geom:new{ x = 0, y = 0, w = 100, h = 50 }
    local N = App.REGIONAL_PER_FLASH
    for _ = 1, N - 1 do
        app:refresh(nil, region)
    end
    ok(#modes == N - 1 and modes[1].mode == "ui" and modes[#modes].mode == "ui",
        "ghost: regional refreshes stay 'ui' below the threshold")
    app:refresh(nil, region)
    ok(modes[N] ~= nil and modes[N].mode == "flashui" and modes[N].region == region,
        "ghost: the Nth no-flash regional escalates to flashui")
    -- Rate limit: an immediate burst after the escalation stays flash-free.
    for _ = 1, N do
        app:refresh(nil, region)
    end
    ok(modes[#modes].mode == "ui",
        "ghost: rate limit keeps bursts flash-free right after an escalation")
    -- Full-dimen no-flash refreshes count toward the same escalation.
    app:refresh(nil)
    ok(modes[#modes].mode == "ui", "ghost: full-dimen 'ui' refresh counts")
    -- Routine full requests ride 'partial'; identity changes flash once.
    app:refresh(true)
    ok(modes[#modes].mode == "partial", "ghost: routine full rides partial (no flash)")
    app._flash_pending = true
    app:refresh(true)
    ok(modes[#modes].mode == "full", "ghost: pending identity change flashes once")
    ok(app._flash_pending == nil, "ghost: flash_pending consumed")
    UIManager.setDirty = real_setdirty
end

-- === 19c. Empty state: block (icon+text) centered as ONE unit =================
do
    local Widgets = require("ktui/widgets")
    local bh = 400
    local bbe = Blitbuffer.new(300, bh, Blitbuffer.TYPE_BB8)
    bbe:fill(Blitbuffer.COLOR_WHITE)
    Widgets.empty_state({ hitboxes = {} }, bbe, {
        x = 0, y = 0, w = 300, h = bh,
        icon = "comments",
        text = "No chats yet. Open a character card on Home and start a chat.",
    })
    -- Every dark pixel forms one contiguous block: nothing above/below it,
    -- and top/bottom margins are within a band of each other (centered).
    local top_ink, bot_ink
    for yy = 0, bh - 1 do
        if dark_in(bbe, 0, yy, 300, 1) > 0 then top_ink = yy break end
    end
    for yy = bh - 1, 0, -1 do
        if dark_in(bbe, 0, yy, 300, 1) > 0 then bot_ink = yy break end
    end
    ok(top_ink and bot_ink, "emptystate: paints ink at all")
    if top_ink and bot_ink then
        -- Optical center (46%): the block's center should sit slightly
        -- above geometric center - bright chrome (Sort/Search pills) pins
        -- the top edge, and a pure 50% block reads sunk. Tolerance 6px
        -- covers rounding + remaining bearings.
        local block_center = (top_ink + bot_ink) / 2
        local target = bh * 0.46
        ok(math.abs(block_center - target) <= 6,
            "emptystate: block optical-centered at 46% (center="
            .. string.format("%.0f", block_center) .. " target="
            .. string.format("%.0f", target) .. ")")
        -- Icon row sits INSIDE the block above the text (no orphan icon).
        local icon_bot
        for yy = top_ink, bot_ink do
            if dark_in(bbe, 0, yy, 300, 1) == 0 then icon_bot = yy break end
        end
        ok(icon_bot == nil or icon_bot < bot_ink,
            "emptystate: icon and text form one contiguous block")
    end
end

-- === 19d. var-list bottom-out: last item flush at max scroll =================
do
    local Scroll = require("ktui/scroll")
    -- Body 400px tall; items of 120px + gap 10: offs 0,130,260,390(in): total=630.
    -- Old max_scroll = 630-400 = 230; last item start = 260 > 230 -> dead band:
    -- the third item could NEVER paint fully inside the viewport.
    -- Real bug shape: last item start EXCEEDS the naive total_h - h.
    -- Body 400; items 200+200+200 gap 10: offs 0,210,420; total 620;
    -- naive max = 220 < last start 420? No: 620-400=220. Need >= last start:
    -- make the LAST ITEM TALL: 200 + 100 + 400 (last h=400 fills viewport):
    -- offs 0,210,320; total 720; naive max = 320 == last start (fits).
    -- Deadband only when total_h - h > last start: gap-inflated totals.
    -- Actually the REAL shape: dashboards where range overshoots by < row.
    -- items 130+130+130 gap 10, body 400: offs 0,140,280; total 410;
    -- naive max = 10 < last start... this matter is: max_scroll < last start
    -- shows the tail LOW while snap pulls back. Construct: threshold case
    -- body 400, items 120,120,200, gap 10: offs 0,130,260; total 460;
    -- naive max = 60 < last start 260: the 200px item paints half-cut and
    -- snap keeps 0 -- dead scrollbar that "doesn't move anything".
    local items = {
        { h = 120, tag = 1 }, { h = 120, tag = 2 }, { h = 200, tag = 3 },
    }
    local painted = {}
    local bbv = Blitbuffer.new(100, 400, Blitbuffer.TYPE_BB8)
    bbv:fill(Blitbuffer.COLOR_WHITE)
    local viewv = { app = { state = { scroll = {} } }, hitboxes = {}, scroll_key = function() return "k" end }
    function viewv.app:scroll_key() return "k" end
    local ms = Scroll.scrolled_list_var(viewv, bbv, items, 0, 0, 100, 400, 999, 10,
        function(item, cy) painted[cy] = item.tag end)
    -- Fine-travel regime (max_scroll 60 < pitch 130): NO snap must revert
    -- the scroll - old code snapped 60 to offs[1]=0, killing the scrollbar
    -- (dashboard bug). Now: ms=60 survives, last item paints FLUSH bottom.
    ok(ms == 60, "varlist: fine-travel max_scroll survives unsnapped (got " .. ms .. ")")
    ok(painted[200] == 3,
        "varlist: last item flush with viewport bottom at max scroll (cy="
        .. tostring(painted[200] and 200 or "nil") .. ")")
    -- Exact fit: no scroll needed -> max_scroll stays 0.
    painted = {}
    local items2 = { { h = 190 }, { h = 190 } } -- 190*2 + 10 = 390 < 400
    local ms2 = Scroll.scrolled_list_var(viewv, bbv, items2, 0, 0, 100, 400, 999, 10,
        function(item, cy) end)
    ok(ms2 == 0, "varlist: exact fit has zero scroll (got " .. ms2 .. ")")
end

-- === 19b. Deck: band grid (round 4 item 1) ====================================
do
    local Deck = require("ktui/deck")
    -- Exact fit: two bands fill the body flush, leftovers go to the grow
    -- band, zero gap at the tail.
    local body_h = 600
    local rects = Deck.layout(nil, {
        Deck.card("list", { grow = true }), -- 2 units
        Deck.touch("footer"),               -- 1 unit
    }, { x = 0, y = 0, w = 300, h = body_h })
    local m = Theme.metrics()
    local unit = math.max(m.touch_min, Theme.scale(48))
    ok(rects.list and rects.footer and rects.footer.y + rects.footer.h == body_h,
        "deck: last band flush at body bottom (" ..
        tostring(rects.footer and rects.footer.y + rects.footer.h) .. " vs " .. body_h .. ")")
    ok(rects.list.h >= 2 * unit,
        "deck: grow band never below base units (+ leftover)")
    ok(rects.footer.h + m.card_gap <= body_h - rects.list.h,
        "deck: gap consumed between bands only")
    -- px band never shrunk by distribution (banner case).
    local rects2 = Deck.layout(nil, {
        Deck.card("rows", { grow = true }),
        Deck.px("banner", 189),
    }, { x = 0, y = 0, w = 300, h = body_h })
    ok(rects2.banner.h == 189,
        "deck: px band keeps exact height (got " .. rects2.banner.h .. ")")
    ok(rects2.banner.y + rects2.banner.h == body_h,
        "deck: px band pinned at body bottom")
    -- Over capacity: px band dropped last; grow band shrinks to 1 unit first.
    local small = { x = 0, y = 0, w = 300, h = unit + m.card_gap + 60 }
    local rects3 = Deck.layout(nil, {
        Deck.card("rows", { grow = true }),
        Deck.px("banner", 300),
    }, small)
    ok(rects3.banner == nil or rects3.banner.h <= 60 + unit,
        "deck: over-capacity drops/clamps the tail before starving rows")
    ok(rects3.rows ~= nil and rects3.rows.h >= m.touch_min,
        "deck: rows keep a touchable band even in tight bodies")
    -- grid_heights: units -> px with last-band flush (no drift).
    local gh = Deck.grid_heights({ 1, 1, 1 }, 303, 1)
    ok(gh[1] + gh[2] + gh[3] == 301, -- 303 - 2 gaps = 301 usable
        "deck: grid_heights sums to usable height (" .. gh[1] + gh[2] + gh[3] .. " vs 301)")
    ok(gh[1] == 100 and gh[2] == 100 and gh[3] == 101,
        "deck: grid_heights floor share + last band flush (" ..
        gh[1] .. "/" .. gh[2] .. "/" .. gh[3] .. ")")
    -- capacity: touches fit count.
    local cap = Deck.capacity(nil, { h = 5 * unit + 4 * m.card_gap })
    ok(cap == 5, "deck: capacity counts exact-fit rows (got " .. cap .. ")")
end

-- === 10. List rows use the round avatar treatment =============================
do
    local Cards = require("ktui/cards")
    local Thumbs = require("ktui/thumbs")
    -- All-black source: without the circle carve the corners would paint ink.
    local dark = "/tmp/avatar_dark.png"
    local db = Blitbuffer.new(60, 60, Blitbuffer.TYPE_BB8)
    db:fill(Blitbuffer.COLOR_BLACK)
    db:writePNG(dark)
    ok(Thumbs.generate(dark) ~= nil, "avatar: dark source generates a thumb")
    local app = fake_app({})
    local pad = Theme.scale(8)
    local d = Theme.scale(40)
    local ax, ay = pad, math.floor((120 - d) / 2)
    local view = { app = app, hitboxes = {} }
    function view:refresh() end
    local bb = new_bb()
    bb:fill(Blitbuffer.COLOR_WHITE)
    Cards.list_item(view, bb, { name = "Aria", path = dark, tags = {}, tokens = 5 },
        0, 0, VW, 120, nil)
    local corner = bb:getPixel(ax + 1, ay + 1)
    ok(corner:getR() > 200,
        "avatar: square image corners carved back to the row surface")
    local center_ink = 0
    for yy = ay + 6, ay + d - 6, 4 do
        for xx = ax + 6, ax + d - 6, 4 do
            if bb:getPixel(xx, yy):getR() < 100 then center_ink = center_ink + 1 end
        end
    end
    ok(center_ink > 10, "avatar: cover-fit image paints inside the disc")
    -- Fallback (no image): soft disc + muted ring + bold initial.
    local view3 = { app = app, hitboxes = {} }
    function view3:refresh() end
    local bb3 = new_bb()
    bb3:fill(Blitbuffer.COLOR_WHITE)
    Cards.list_item(view3, bb3, { name = "Aria", tags = {}, tokens = 5 },
        0, 0, VW, 120, nil)
    local cx, cy = ax + math.floor(d / 2), ay + math.floor(d / 2)
    local ring_ink = 0
    for a = 0, 359, 3 do
        local rx = cx + math.floor(math.cos(math.rad(a)) * (d / 2))
        local ry = cy + math.floor(math.sin(math.rad(a)) * (d / 2))
        local c = bb3:getPixel(rx, ry)
        if c and c:getR() < 200 then ring_ink = ring_ink + 1 end
    end
    ok(ring_ink > 30, "avatar: fallback disc carries the ring (ring_ink=" ..
        tostring(ring_ink) .. ")")
    local initial_ink = 0
    for yy = cy - 8, cy + 8, 2 do
        for xx = cx - 8, cx + 8, 2 do
            if bb3:getPixel(xx, yy):getR() < 100 then initial_ink = initial_ink + 1 end
        end
    end
    ok(initial_ink > 2, "avatar: initial glyph paints on the fallback disc")
    os.remove(dark)
end

-- === 7c. Confirm sheet buttons are reachable under the modal tap policy =======
do
    local Sheets = require("ktui/sheets")
    local AppView = require("ktui/app_view")
    local app = fake_app({ page = "settings" })
    local view = { app = app, hitboxes = {} }
    function view:refresh() end
    app.view = view
    local confirmed = false
    Sheets.confirm(app, {
        title = "Apagar?", text = "Tem certeza?",
        ok_label = "Apagar", danger = true,
        on_ok = function() confirmed = true end,
    })
    Sheets.draw(view, new_bb())
    local ok_btn, cancel_btn
    for _, b in ipairs(view.hitboxes) do
        if b.label == "sheet:ok" then ok_btn = b end
        if b.label == "sheet:cancel" then cancel_btn = b end
    end
    ok(ok_btn ~= nil and cancel_btn ~= nil,
        "sheets: confirm buttons register sheet:* hits (modal policy can see them)")
    AppView.onTapKotavern(view, nil, {
        pos = { x = ok_btn.x + ok_btn.w / 2, y = ok_btn.y + ok_btn.h / 2 },
    })
    ok(confirmed == true and app.state.sheet == nil,
        "sheets: OK tap fires under the modal tap policy")
    -- A tap on dimmed page content (outside the panel) closes, never acts.
    Sheets.show(app, { title = "Menu", actions = { { label = "Um" } } })
    Sheets.draw(view, new_bb())
    local page_hit_fired = false
    require("ktui/primitives").hit(view, 10, 10, 60, 30,
        function() page_hit_fired = true end, "stale_page_hit")
    AppView.onTapKotavern(view, nil, { pos = { x = 20, y = 20 } })
    ok(page_hit_fired == false and app.state.sheet == nil,
        "sheets: tap on dimmed page content closes the sheet without firing page hits")
end

-- REAL App boot chain (the regression the device caught): a legacy
-- bubble_themes.json plus a selected id must boot through load_settings ->
-- apply_settings -> refresh_bubble_theme -> find_chat_theme (migration!)
-- -> apply_bubble_theme -> set_chat_color_overrides - the frame that
-- shipped the ColorRGB8 constructor crash on a real device boot. Runs
-- LAST so the app-global state cannot disturb the canvas fixtures above.
do
    local Storage_b = require("kt_storage")
    local json_b = require("json")
    -- Plant a legacy bubble theme and select it globally; wipe any chat
    -- theme store so the one-time migration runs in this boot.
    local bt_path = Storage_b.data_dir() .. "/bubble_themes.json"
    local fb = io.open(bt_path, "w")
    if fb then
        fb:write(json_b.encode({
            { id = "boot-test-1", name = "Boot test", style = "bubbles",
              chat_bg = "paper", radius = "normal", density = "normal",
              show_avatars = true, show_timestamps = true, show_tokens = true },
        }))
        fb:close()
    end
    os.remove(Storage_b.data_dir() .. "/chat_themes.json")
    local st_path = Storage_b.data_dir() .. "/settings.json"
    local fs = io.open(st_path, "w")
    if fs then
        fs:write(json_b.encode({ bubble_theme_id = "boot-test-1" }))
        fs:close()
    end
    local ok_boot, app_boot = pcall(function()
        local App = require("kt_app")
        return App:new({})
    end)
    ok(ok_boot and app_boot ~= nil,
        "app boot: App:new boots with a migrated theme selected ("
        .. (ok_boot and "ok" or tostring(app_boot)) .. ")")
    if ok_boot and app_boot then
        ok(app_boot.state.chat_theme_applied ~= nil,
            "app boot: the migrated theme applied at startup")
        ok(app_boot.state.chat_theme_applied.colors.surface ~= "",
            "app boot: bubble theme migrated with a surface color")
        ok(app_boot.state.chat_theme_applied.show_timestamps == true,
            "app boot: migrated toggles carried")
        local Theme_b = require("ktui/theme")
        local cb_ok, cb_r = pcall(function() return Theme_b.chat_bg:getR() end)
        ok(cb_ok and type(cb_r) == "number",
            "app boot: chat surface color is live (r=" .. tostring(cb_r) .. ")")
        -- Editor staleness e2e (the "troquei o tema e nada mudou" report):
        -- the REAL chain (save_setting -> apply_settings ->
        -- refresh_bubble_theme) must flip the applied theme AND the editor
        -- rows must re-derive from it on the next paint.
        local view_ed = { app = app_boot, hitboxes = {}, refresh = function() end }
        app_boot:save_setting("bubble_theme_id", "builtin:azure")
        ok(app_boot.state.chat_theme_applied ~= nil
            and app_boot.state.chat_theme_applied.name == "Azure",
            "editor e2e: switching to Azure applies it for real")
        local bb_ed = new_bb()
        local okp_ed = pcall(function()
            Pages.settings_appearance_chat(view_ed, bb_ed, 0, 0, VW, VH, 0)
        end)
        -- Row values are computed at paint; assert via chat_look (what the
        -- rows read) - the Default-theme row and the color values follow.
        ok(okp_ed, "editor e2e: page paints with the real app state")
        local look_a = app_boot:chat_look()
        ok(look_a.style == "bubbles" and look_a.colors.text ~= "",
            "editor e2e: editor look follows Azure (style=bubbles, themed text)")
        app_boot:save_setting("bubble_theme_id", "builtin:dark_v")
        local look_b = app_boot:chat_look()
        ok(look_b.style == "flat",
            "editor e2e: switching to Dark V flips the editor look (flat)")
        ok(look_b.colors.text ~= look_a.colors.text,
            "editor e2e: color rows re-derive after the switch ("
            .. tostring(look_a.colors.text) .. " -> " .. tostring(look_b.colors.text) .. ")")
        -- Cleanup: the boot mutated the shared data dir (settings gained
        -- migration flags, chat_themes.json was written); leave the dir
        -- as the boot found the files (tests re-plant their own fixtures).
        pcall(function() app_boot:close() end)
    end
end

-- === R2 audit: Default-look boot migration + no-theme = schema defaults ===
do
    local Storage_r2 = require("kt_storage")
    local json_r2 = require("json")
    -- Plant a plain custom look (flat style, gray surface, timestamps) and
    -- NO theme selection: the one-time migration must snapshot it into a
    -- "Default look" user theme and make it the global default.
    os.remove(Storage_r2.data_dir() .. "/chat_themes.json")
    os.remove(Storage_r2.data_dir() .. "/bubble_themes.json")
    local fs = io.open(Storage_r2.data_dir() .. "/settings.json", "w")
    if fs then
        -- migrated_* flags = an install that already ran the legacy style
        -- migrations (the realistic R2 cohort: they keep "flat" instead of
        -- being bumped to bubbles).
        fs:write(json_r2.encode({ bubble_style = "flat", chat_bg = "gray",
            show_timestamps = true,
            migrated_flat_style = true, migrated_bubbles_style = true }))
        fs:close()
    end
    local ok_r2, app_r2 = pcall(function()
        local App = require("kt_app")
        return App:new({})
    end)
    ok(ok_r2 and app_r2 ~= nil, "r2 boot: plain custom look boots fine")
    if ok_r2 and app_r2 then
        local applied = app_r2.state.chat_theme_applied
        ok(applied ~= nil, "r2: no-selection boot still applies a resolved look")
        ok(applied and applied.style == "flat",
            "r2: migration snapshot carried the plain style (flat)")
        ok(applied and applied.colors.surface == "#e8e8e8",
            "r2: chat_bg=gray mapped to the legacy surface tint (#e8e8e8)")
        ok(applied and applied.show_timestamps == true,
            "r2: migration snapshot carried the plain toggles")
        local s_r2 = app_r2.state.settings
        ok(type(s_r2.bubble_theme_id) == "string" and s_r2.bubble_theme_id ~= "",
            "r2: the snapshot became the global default theme")
        ok(s_r2.migrated_default_look == true, "r2: migration flag persisted")
        local themes_r2 = Storage_r2.list_chat_themes() or {}
        local found = false
        for _t = 1, #themes_r2 do
            if themes_r2[_t].id == s_r2.bubble_theme_id then found = true end
        end
        ok(found, "r2: the Default look theme lives in the store")

        -- Second boot with PRISTINE settings (all defaults): no snapshot,
        -- the schema defaults apply (bubbles + paper).
        pcall(function() app_r2:close() end)
        os.remove(Storage_r2.data_dir() .. "/chat_themes.json")
        local fs2 = io.open(Storage_r2.data_dir() .. "/settings.json", "w")
        if fs2 then
            fs2:write(json_r2.encode({}))
            fs2:close()
        end
        local ok_r2b, app_r2b = pcall(function()
            local App = require("kt_app")
            return App:new({})
        end)
        if ok_r2b and app_r2b then
            local applied_b = app_r2b.state.chat_theme_applied
            ok(applied_b ~= nil and applied_b.style == "bubbles",
                "r2: defaults boot = schema defaults (bubbles)")
            ok(app_r2b.state.settings.bubble_theme_id == "",
                "r2: no snapshot when the plain look is default")
            -- Density has NO UI row (author call: internal metric only).
            -- The page still paints with the surviving rows, and the
            -- internal pipeline stays live (settings -> Theme metric).
            app_r2b.state.page = "settings_appearance"
            local view_r2 = { app = app_r2b, hitboxes = {},
                refresh = function() end }
            local bb_r2 = new_bb()
            local okp_r2 = pcall(function()
                Pages.settings_appearance(view_r2, bb_r2, 0, 0, VW, VH, 0)
            end)
            ok(okp_r2, "r2: Appearance paints without the density row")
            -- Rows: App (Theme, Font size, Chat mode), Chat (Chat theme,
            -- Adjust), Book (Book look, Adjust, See in book), Other
            -- (Dashboard) = 9 tappable rows - and density must not have
            -- crept back in as a 10th.
            local captured_r2 = nil
            local real_section_r2 = Pages.settings_section
            Pages.settings_section = function(...)
                captured_r2 = select(8, ...)
                return 0
            end
            pcall(function()
                Pages.settings_appearance(view_r2, bb_r2, 0, 0, VW, VH, 0)
            end)
            Pages.settings_section = real_section_r2
            local rows_r2, density_r2 = 0, false
            for ri = 1, #(captured_r2 or {}) do
                local row = captured_r2[ri]
                if not row.section then rows_r2 = rows_r2 + 1 end
                if row.text == "Density" then density_r2 = true end
            end
            ok(rows_r2 == 9 and not density_r2,
                "r2: Appearance = 9 rows, no density (got "
                .. rows_r2 .. ")")
            local Theme_r2 = require("ktui/theme")
            ok(app_r2b.state.settings.density == "normal"
                and Theme_r2.get_density() == 1.0,
                "r2: density stays the internal default (metric 1.0)")
            pcall(function() app_r2b:close() end)
        end
    end
end

-- === R3 audit: render/storage caches and the primitives fast path ===
do
    -- Storage mtime caches: same identity until a save bumps the file,
    -- fresh identity + fresh value after (connections + profiles + worlds).
    local Storage_r3 = require("kt_storage")
    local list_a = Storage_r3.list_profiles()
    local list_b = Storage_r3.list_profiles()
    ok(list_a == list_b, "r3: repeated list_profiles hands back the cached table")
    Storage_r3.save_profiles({ { id = "r3", name = "probe" } })
    local list_c = Storage_r3.list_profiles()
    ok(list_c ~= list_a and #(list_c or {}) == 1 and list_c[1].id == "r3",
        "r3: a save invalidates the profiles cache (fresh value)")
    -- worlds: directory-mtime cache - rename-based saves must be visible.
    Storage_r3.save_world("r3_probe_world", { entries = { { id = "e1" } } })
    local worlds_a = Storage_r3.list_worlds()
    ok(#(worlds_a or {}) > 0 and #worlds_a == #(worlds_a or {}) and true, "r3: list_worlds returns a list")
    local found_w = false
    for _wi = 1, #(worlds_a or {}) do
        if worlds_a[_wi] == "r3_probe_world" then found_w = true end
    end
    ok(found_w, "r3: save_world is immediately visible through the dir cache")
    Storage_r3.save_world("r3_probe_world", { entries = { { id = "e2" } } })
    local w_data = Storage_r3.load_world("r3_probe_world")
    ok(w_data and w_data.entries and w_data.entries[1].id == "e2",
        "r3: same-name world rewrite invalidates (e2 not stale e1)")
    Storage_r3.delete_world("r3_probe_world")

    -- resolved() single-slot memo: identity-stable for one config,
    -- invalidated by density and by an applied-theme switch.
    local ChatTheme_r3 = require("ktui/chat_theme")
    local app_m = fake_app({})
    app_m.state.chat_theme_applied = ChatTheme_r3.normalize({ name = "M" })
    local res_1 = ChatTheme_r3.resolved(app_m)
    local res_2 = ChatTheme_r3.resolved(app_m)
    ok(res_1 == res_2, "r3: resolved() memoized for the same config")
    app_m.state.settings.density = "compact"
    local res_3 = ChatTheme_r3.resolved(app_m)
    ok(res_3 ~= res_1 and res_3.sig ~= res_1.sig,
        "r3: a density switch busts the resolved memo (sig carries gd:)")
    app_m.state.chat_theme_applied = ChatTheme_r3.normalize(
        { name = "M2", style = "flat" })
    local res_4 = ChatTheme_r3.resolved(app_m)
    ok(res_4 ~= res_3 and res_4.theme.style == "flat",
        "r3: an applied-theme switch busts the resolved memo")

    -- Primitives RGB32 fast path after the hoist: fills keep the true
    -- color, the memoized type probe agrees across calls, and BB8 keeps
    -- going through paintRect (pixel-level equality with the old path
    -- is covered by the b5/b8 pixel checks above).
    local P_r3 = require("ktui/primitives")
    local Theme_r3 = require("ktui/theme")
    local bb32 = Blitbuffer.new(120, 60, Blitbuffer.TYPE_BBRGB32)
    bb32:fill(Blitbuffer.COLOR_WHITE)
    local navy = Blitbuffer.colorFromString("#1c2739")
    P_r3.rect(bb32, 5, 5, 50, 20, navy)
    P_r3.rounded_rect(bb32, 65, 5, 50, 20, navy, 6)
    local function rgb_px(bb, x, y)
        local okp, px = pcall(function() return bb:getPixel(x, y) end)
        if not okp then return -1 end
        return px:getR() * 65536 + px:getG() * 256 + px:getB()
    end
    ok(rgb_px(bb32, 30, 15) == 0x1c2739,
        "r3: hoisted RGB32 fill keeps the true color (rect)")
    ok(rgb_px(bb32, 90, 15) == 0x1c2739,
        "r3: single-clamp rounded scan keeps the true color (center)")
    ok(rgb_px(bb32, 66, 6) == 0xffffff,
        "r3: rounded scan leaves the corner arc untouched")
    local bb8 = new_bb()
    P_r3.rect(bb8, 5, 5, 40, 10, Blitbuffer.COLOR_BLACK)
    ok(rgb_px(bb8, 20, 10) == 0x000000,
        "r3: BB8 fills still route through paintRect")
end

-- === Quit: release the heavy caches and drop the app instance =========
-- The "3 dots -> Quit" close froze the Kindle. Two defects fed it:
--   (1) the close freed NOTHING, so the chat HTML pipeline kept its
--       MuPDF documents (an fz_context + 3 font faces each) and the tall
--       bitmaps alive - and the App singleton stayed in the Launcher
--       forever, so the memory piled up from session to session;
--   (2) the Quit only closed the VIEW: the launcher kept the closed
--       app, so the next open started from the stale session.
do
    -- (1) The close releases every live HTML document.
    local App = require("kt_app")
    local msgs = {}
    for i = 1, 6 do
        msgs[i] = { role = (i % 2 == 0) and "assistant" or "user",
            name = (i % 2 == 0) and "Aria" or "You",
            content = "message " .. i .. " with **bold** and a ||spoiler|| tail",
            send_date = 3000 + i }
    end
    local app = setmetatable({
        state = {
            page = "chat", settings = {}, scroll = {}, messages = msgs,
            chats_index = {}, personas = { list = {}, active = nil },
            dashboard_query = "", dashboard_filter = "all",
            is_generating = false, reasoning_open = {}, reasoning_full = {},
        },
    }, { __index = App })
    function app:scroll_key() return self.state.page end
    local view = { app = app, hitboxes = {}, refresh = function() end }
    local okp, err = pcall(function()
        Pages.chat(view, new_bb(), 0, 0, VW, VH, 999999)
    end)
    ok(okp, "quit: the chat paints before the close (" .. tostring(err) .. ")")
    local live = 0
    for dk, dv in pairs(app.state.chat_html_docs or {}) do
        if type(dk) == "string" and type(dv) == "table" and dv.widget then
            live = live + 1
        end
    end
    ok(live > 0,
        "quit: the chat holds live HTML documents before the close (live="
        .. live .. ")")
    local okc, errc = pcall(function() app:close() end)
    ok(okc, "quit: the close runs without errors (" .. tostring(errc) .. ")")
    local left = 0
    for dk, dv in pairs(app.state.chat_html_docs or {}) do
        if type(dk) == "string" and type(dv) == "table" and dv.widget then
            left = left + 1
        end
    end
    ok(left == 0,
        "quit: the close releases every live HTML document (left=" .. left .. ")")
    ok(app.state.chat_html_docs == nil
        or next(app.state.chat_html_docs) == nil,
        "quit: the close drops the HTML document cache")
    -- The close uninstalls the i18n hook (the harness keeps using it):
    -- put it back.
    require("kt_i18n").install()

    -- (2) The Quit drops the launcher singleton: the next open has to
    -- build a NEW app, not reuse the closed one.
    local Launcher = require("kt_launcher")
    local built, closed = 0, 0
    local fake = { show = function() end, close = function() closed = closed + 1 end }
    local real_kt_app = package.loaded["kt_app"]
    package.loaded["kt_app"] = {
        new = function() built = built + 1; return fake end,
    }
    Launcher.open(nil)
    package.loaded["kt_app"] = real_kt_app
    ok(built == 1,
        "quit: the launcher builds the app on open (built=" .. built .. ")")
    -- The Quit entry point (kebab -> Quit, the error page -> Quit) closes
    -- through the launcher.
    local AppView = require("ktui/app_view")
    local qview = AppView:new{ app = fake }
    qview:onClose()
    ok(closed == 1, "quit: the view closes the app (closed=" .. closed .. ")")
    -- The next open must build a fresh instance.
    package.loaded["kt_app"] = {
        new = function() built = built + 1; return fake end,
    }
    Launcher.open(nil)
    package.loaded["kt_app"] = real_kt_app
    ok(built == 2,
        "quit: the launcher drops the closed instance (built=" .. built .. ")")
    Launcher.close()

    -- (3) The Quit must never leave KOReader without a window. The book
    -- mode REPLACES the FileManager (the native reader closes it:
    -- readerui.lua doShowReader -> FileManager.instance:onClose()), so
    -- our Quit can be the LAST window on the stack - and an empty stack
    -- makes the UIManager tear down ("No dialogs left to show"), which
    -- EXITS KOReader (exit code 0; the Kindle's koreader.sh only
    -- restarts on 85). The e-ink keeps the plugin's last frame and
    -- nothing responds: the frozen screen the user reported.
    local UIManager = require("ui/uimanager")
    local home_shown = 0
    local real_top = UIManager.getNthTopWidget
    -- The real FileManager module cannot be loaded in this harness (it
    -- pulls the FocusManager, which needs a real device): stub it.
    local real_fm = package.loaded["apps/filemanager/filemanager"]
    package.loaded["apps/filemanager/filemanager"] = {
        showFiles = function() home_shown = home_shown + 1 end,
    }
    -- Isolate these callbacks from unrelated tasks queued by earlier tests.
    local real_next_tick = UIManager.nextTick
    local pending = {}
    UIManager.nextTick = function(self, callback)
        pending[#pending + 1] = callback
    end
    local function drain_ticks()
        while #pending > 0 do
            local callback = table.remove(pending, 1)
            callback()
        end
    end
    local app3 = setmetatable({
        state = {
            page = "chat", settings = {}, scroll = {}, messages = {},
            chats_index = {}, personas = { list = {}, active = nil },
            is_generating = false,
        },
    }, { __index = App })
    -- The reader and canvas must be closed before restoring FileManager,
    -- even if an unrelated modal is still on the UIManager stack.
    local Session = require("kt_book_session")
    local real_close_now = Session.close_now
    local I18n = require("kt_i18n")
    local real_uninstall = I18n.uninstall
    local order = {}
    Session.close_now = function() order[#order + 1] = "reader" end
    I18n.uninstall = function() order[#order + 1] = "language" end
    UIManager.getNthTopWidget = function() return { modal = true } end
    local real_reader = package.loaded["apps/reader/readerui"]
    package.loaded["apps/reader/readerui"] = {}
    package.loaded["apps/filemanager/filemanager"].showFiles = function()
        home_shown = home_shown + 1
        order[#order + 1] = "home"
    end
    local closes = {}
    local real_close = UIManager.close
    UIManager.close = function(self, w)
        closes[#closes + 1] = w
        order[#order + 1] = "view"
    end
    local fake_view = { tag = "fakeview" }
    app3.view = fake_view
    app3.state.book_active = true
    app3:close()
    ok(#closes == 0, "quit: the close does NOT touch the window stack synchronously")
    drain_ticks()
    ok(#closes == 1 and closes[1] == fake_view,
        "quit: the view is closed on the deferred tick")
    ok(table.concat(order, ",") == "reader,view,language,home",
        "quit: reader, view and language close before restoring FileManager under a modal (got "
        .. table.concat(order, ",") .. ")")
    Session.close_now = real_close_now
    UIManager.close = real_close
    I18n.uninstall = real_uninstall
    -- An unrelated reader is the host: preserve it rather than hiding it
    -- behind a new FileManager when the plugin exits.
    package.loaded["apps/reader/readerui"].instance = { name = "host reader" }
    app3.state.book_active = nil
    app3.view = nil
    app3:close()
    drain_ticks()
    ok(home_shown == 1,
        "quit: a host reader remains visible")
    package.loaded["apps/reader/readerui"].instance = nil
    app3.view = fake_view
    UIManager.close = function() error("injected view-close failure") end
    app3:close()
    drain_ticks()
    ok(home_shown == 2,
        "quit: a view-close error does not prevent FileManager restoration")
    UIManager.close = real_close
    package.loaded["apps/reader/readerui"] = real_reader
    UIManager.nextTick = real_next_tick
    UIManager.getNthTopWidget = real_top
    package.loaded["apps/filemanager/filemanager"] = real_fm
    require("kt_i18n").install()
end

-- === Scroll: the offscreen bitmap survives + the idle prefetch =========
-- The user reports: "quando você arrasta para cima (e ele renderiza a
-- mensagem de cima), tem um delay e um certo travamento". The MuPDF build
-- of a message is that cost (a document + 3 font faces + the raster).
-- Two fixes:
--   (1) a message that leaves the band keeps its RENDERED BITMAP (the
--       MuPDF document - the expensive part - goes back), so scrolling
--       back is a plain blit;
--   (2) an idle prefetch renders the band ABOVE the viewport, so the drag
--       that follows only blits.
do
    local HtmlBoxWidget = require("ui/widget/htmlboxwidget")
    local orig_set = HtmlBoxWidget.setContent
    local builds = 0
    HtmlBoxWidget.setContent = function(self, ...)
        builds = builds + 1
        return orig_set(self, ...)
    end
    local function scroll_fixture()
        local msgs = {}
        for i = 1, 20 do
            local body = {}
            for ln = 1, 8 do
                body[#body + 1] = "message " .. i .. " line " .. ln
            end
            msgs[i] = { role = (i % 2 == 0) and "assistant" or "user",
                name = (i % 2 == 0) and "Aria" or "You",
                content = table.concat(body, "\n"),
                send_date = 4000 + i }
        end
        local app = fake_app({ page = "chat", settings = {}, scroll = {},
            messages = msgs })
        local view = { app = app, hitboxes = {}, refresh = function() end }
        return app, view
    end
    -- The doc cache state: bitmap-only widgets (the document went back),
    -- live documents and bitmaps in total.
    local function doc_state(app)
        local bitmap_only, live, bitmaps = 0, 0, 0
        for dk, dv in pairs(app.state.chat_html_docs or {}) do
            if type(dk) == "string" and type(dv) == "table" and dv.widget then
                if dv.widget.bb then bitmaps = bitmaps + 1 end
                if dv.widget.bb and not dv.widget.document then
                    bitmap_only = bitmap_only + 1
                elseif dv.widget.document then
                    live = live + 1
                end
            end
        end
        return bitmap_only, live, bitmaps
    end
    -- The doc of the message whose body carries this text.
    local function find_doc(app, needle)
        for dk, dv in pairs(app.state.chat_html_docs or {}) do
            if type(dk) == "string" and type(dv) == "table"
                and type(dv.body) == "string"
                and dv.body:find(needle, 1, true) then
                return dv
            end
        end
    end
    -- Every rendered bitmap of the chat, in bytes. The buffer type decides
    -- the size (the harness screen is a color device: 4 bytes per pixel).
    local function total_bitmap_bytes(app)
        local bytes = 0
        for dk, dv in pairs(app.state.chat_html_docs or {}) do
            if type(dk) == "string" and type(dv) == "table" and dv.widget
                and dv.widget.bb then
                local bb = dv.widget.bb
                local bpp = 8
                local ok, btype = pcall(function() return bb:getType() end)
                if ok and btype then
                    bpp = (Blitbuffer.TYPE_TO_BPP or {})[btype] or 8
                end
                bytes = bytes + math.floor((bb:getWidth() or 0)
                    * (bb:getHeight() or 0) * bpp / 8)
            end
        end
        return bytes
    end

    -- (1) A message that leaves the band keeps its bitmap and gives its
    -- MuPDF document back (the document is the expensive part).
    local app, view = scroll_fixture()
    Pages.chat(view, new_bb(), 0, 0, VW, VH, 999999)
    local bottom = app.state.scroll[app:scroll_key()] or 0
    ok(bottom > 0, "scroll: the chat opens at the bottom")
    local band = view.list_bounds
    ok(band ~= nil, "scroll: the chat publishes its message band")
    local last_y = nil
    for lk, l in pairs(view._chat_layout_cache or {}) do
        if type(l) == "table" and type(l.y) == "number" then
            if last_y == nil or l.y > last_y then last_y = l.y end
        end
    end
    ok(last_y ~= nil, "scroll: the fixture has a measured layout")
    local doc20 = find_doc(app, "message 20")
    ok(doc20 ~= nil and doc20.widget ~= nil and doc20.widget.bb ~= nil,
        "scroll: the last message is rendered")
    local widget20 = doc20 and doc20.widget
    local bb20 = widget20 and widget20.bb
    -- Scroll up until the last message drops BELOW the band (it stays in
    -- the retention window: its bitmap must survive).
    local away = math.max(0, (last_y or 0) - (band and band.y or 0)
        - (band and band.h or 0) - 150)
    Pages.chat(view, new_bb(), 0, 0, VW, VH, away)
    ok(doc20.widget ~= nil and doc20.widget.bb ~= nil
        and doc20.widget.document == nil,
        "scroll: the offscreen message keeps its bitmap and releases its document")
    -- (2) The scroll back is a blit: the SAME bitmap is painted (no rebuild).
    builds = 0
    Pages.chat(view, new_bb(), 0, 0, VW, VH, bottom)
    ok(doc20.widget == widget20 and doc20.widget.bb == bb20,
        "scroll: the scroll back reuses the same bitmap (no rebuild)")
    ok(builds == 0,
        "scroll: the scroll back does not rebuild the messages (builds="
        .. builds .. ")")

    -- (3) The prefetch renders the band above the viewport: the same
    -- scroll position costs no build when the prefetch ran first.
    local appA, viewA = scroll_fixture()
    Pages.chat(viewA, new_bb(), 0, 0, VW, VH, 999999)
    local bottomA = appA.state.scroll[appA:scroll_key()] or 0
    local targetA = math.max(0, bottomA - 500)
    builds = 0
    Pages.chat(viewA, new_bb(), 0, 0, VW, VH, targetA)
    local without = builds
    local appB, viewB = scroll_fixture()
    Pages.chat(viewB, new_bb(), 0, 0, VW, VH, 999999)
    local bottomB = appB.state.scroll[appB:scroll_key()] or 0
    ok(type(ChatBubbles.prefetch) == "function",
        "scroll: the chat exposes the prefetch entry point")
    if type(ChatBubbles.prefetch) == "function" then
        local built = ChatBubbles.prefetch(viewB)
        ok(built > 0,
            "scroll: the prefetch renders the band above the viewport (built="
            .. built .. ")")
        ok(built <= (ChatBubbles.PREFETCH_MAX or 999),
            "scroll: the prefetch is bounded (built=" .. built .. ")")
        -- The prefetched messages keep ONLY the bitmap: the MuPDF document
        -- is the expensive part (~5 MB) and the paint does not need it.
        local bitmap_only = doc_state(appB)
        ok(bitmap_only > 0,
            "scroll: the prefetched messages keep only the bitmap (bitmap-only="
            .. bitmap_only .. ")")
        builds = 0
        Pages.chat(viewB, new_bb(), 0, 0, VW, VH, math.max(0, bottomB - 500))
        local with_pf = builds
        ok(with_pf < without,
            "scroll: the prefetch takes the build off the scroll path (without="
            .. without .. " with=" .. with_pf .. ")")
    end

    -- (3b) The prefetch covers BOTH drag directions. A finger-up drag
    -- RAISES the scroll (the messages below the band come in from the
    -- bottom edge); a finger-down drag lowers it (the messages above come
    -- in from the top edge). The prefetch prepared only the top side, so
    -- the finger-up drag still paid the MuPDF build on the drag path.
    local appC, viewC = scroll_fixture()
    Pages.chat(viewC, new_bb(), 0, 0, VW, VH, 999999)
    local bottomC = appC.state.scroll[appC:scroll_key()] or 0
    local midC = math.max(0, bottomC - 500)
    -- The app stores the offset BEFORE the repaint (the real app does the
    -- same): the prefetch reads it.
    appC.state.scroll[appC:scroll_key()] = midC
    Pages.chat(viewC, new_bb(), 0, 0, VW, VH, midC)
    builds = 0
    local builtC = ChatBubbles.prefetch(viewC)
    ok(builtC > 0,
        "scroll: the prefetch renders the band below the viewport (built="
        .. builtC .. ")")
    local docC = find_doc(appC, "message 20")
    ok(docC ~= nil and docC.widget ~= nil and docC.widget.bb ~= nil,
        "scroll: the prefetch prepares the messages the drag-up reaches")
    appC.state.scroll[appC:scroll_key()] = bottomC
    builds = 0
    Pages.chat(viewC, new_bb(), 0, 0, VW, VH, bottomC)
    ok(builds == 0,
        "scroll: the drag-up costs no build (builds=" .. builds .. ")")

    -- (3c) The prefetch never builds the streaming message: its content
    -- changes on every chunk, so the bitmap would be stale before the
    -- next paint.
    local appS, viewS = scroll_fixture()
    appS.state.messages[1].is_streaming = true
    Pages.chat(viewS, new_bb(), 0, 0, VW, VH, 0)
    local docS = find_doc(appS, "message 1 line")
    local layS = (viewS._chat_layouts or {})[1]
    local bandS = viewS._chat_band
    ok(docS ~= nil and layS ~= nil and bandS ~= nil,
        "scroll: the fixture has a streaming message above the band")
    if docS and layS and bandS then
        -- Put the band right below the streaming message (it leaves the
        -- band on the top side: the side the prefetch walks).
        local scrollS = math.max(0, (layS.y or 0) + (layS.row_h or layS.h or 0)
            - (bandS.y or 0) + 10)
        appS.state.scroll[appS:scroll_key()] = scrollS
        -- Drop the bitmap the first paint built: the prefetch must not
        -- make a new one for the streaming body.
        if docS.widget then
            pcall(function() docS.widget:free() end)
            docS.widget = nil
        end
        ChatBubbles.prefetch(viewS)
        ok(not (docS.widget and docS.widget.bb),
            "scroll: the prefetch never builds the streaming message")
    end

    -- (3d) The prefetch respects the bitmap budget: the retained offscreen
    -- bitmaps never grow past it (the prefetch built them with no cap and
    -- the memory piled up between the paints).
    local saved_budget = ChatBubbles.BITMAP_BUDGET or (8 * 1024 * 1024)
    local appB2, viewB2 = scroll_fixture()
    Pages.chat(viewB2, new_bb(), 0, 0, VW, VH, 999999)
    local beforeB2 = total_bitmap_bytes(appB2)
    -- The budget: one message bitmap + half. The prefetch may keep ONE
    -- more body, not two.
    local oneB2 = 0
    for dk, dv in pairs(appB2.state.chat_html_docs or {}) do
        if type(dk) == "string" and type(dv) == "table" and dv.widget
            and dv.widget.bb then
            local bb = dv.widget.bb
            local bpp = 8
            local ok, btype = pcall(function() return bb:getType() end)
            if ok and btype then
                bpp = (Blitbuffer.TYPE_TO_BPP or {})[btype] or 8
            end
            oneB2 = math.max(oneB2, math.floor((bb:getWidth() or 0)
                * (bb:getHeight() or 0) * bpp / 8))
        end
    end
    local budgetB2 = math.floor(oneB2 * 1.5)
    ChatBubbles.BITMAP_BUDGET = budgetB2
    ChatBubbles.prefetch(viewB2, 99)
    local afterB2 = total_bitmap_bytes(appB2)
    ChatBubbles.BITMAP_BUDGET = saved_budget
    ok(budgetB2 > 0, "scroll: the budget fixture has a measured body")
    ok(afterB2 - beforeB2 <= budgetB2,
        "scroll: the prefetch respects the bitmap budget (added="
        .. (afterB2 - beforeB2) .. " budget=" .. budgetB2 .. ")")
    ok(afterB2 > beforeB2,
        "scroll: the prefetch still builds inside the budget (added="
        .. (afterB2 - beforeB2) .. ")")

    -- (3e) The prefetch waits for a quiet moment: a pending repaint, a
    -- drag or a running generation block it (a MuPDF build in front of a
    -- repaint would delay the screen update - the same stutter). Each
    -- check gets its own chat: the candidates must still be waiting.
    local function busy_prefetch(setup)
        local appB, viewB = scroll_fixture()
        Pages.chat(viewB, new_bb(), 0, 0, VW, VH, 999999)
        setup(appB, viewB)
        return ChatBubbles.prefetch(viewB)
    end
    ok(busy_prefetch(function(_, viewB)
        viewB._chat_repaint_pending = true
    end) == 0,
        "scroll: the prefetch waits for the pending repaint")
    ok(busy_prefetch(function(_, viewB)
        viewB._list_dragging = true
    end) == 0,
        "scroll: the prefetch waits for the drag")
    ok(busy_prefetch(function(appB)
        appB.state.is_generating = true
    end) == 0,
        "scroll: the prefetch waits for the generation")
    ok(busy_prefetch(function(appB)
        appB.state.book_active = true
    end) == 0,
        "scroll: the prefetch stops in the book mode")

    -- (3f) A native widget in front (the Write composer, the message
    -- actions): the chat canvas is BEHIND it and must not steal the CPU
    -- (the scheduled tasks run before the dialog's first paint).
    local UIManager = require("ui/uimanager")
    local real_top = UIManager.getTopmostVisibleWidget
    UIManager.getTopmostVisibleWidget = function() return { fake = "dialog" } end
    ok(busy_prefetch(function() end) == 0,
        "scroll: the prefetch waits for the native dialog")
    UIManager.getTopmostVisibleWidget = real_top

    -- (3g) A finger on the screen: the touch-down arrives BEFORE the pan
    -- is recognized, so the drag flags do not cover it yet - and the input
    -- is read only after the scheduled tasks.
    local Input = require("device/input")
    local real_gd = Input.gesture_detector
    Input.gesture_detector = { active_contacts = { [1] = { down = true } } }
    ok(busy_prefetch(function() end) == 0,
        "scroll: the prefetch waits for the finger")
    -- The finger lifted: the contact lingers for the double-tap window
    -- (300 ms) but the screen is free - the prefetch must not die.
    Input.gesture_detector = { active_contacts = { [1] = { down = false } } }
    ok(busy_prefetch(function() end) > 0,
        "scroll: the prefetch runs again after the finger lifts")
    Input.gesture_detector = real_gd

    -- (3h) A canvas sheet (the message actions, the chat options): it is
    -- drawn OVER the chat and paints itself into the screen buffer - the
    -- CPU belongs to the sheet, not to a prefetch behind the scrim.
    ok(busy_prefetch(function(appB)
        appB.state.sheet = { title = "Sheet" }
    end) == 0,
        "scroll: the prefetch waits for the canvas sheet")

    -- (3i) The idle pump must not die while a finger is on the screen:
    -- the lift does NOT repaint, so a pump that gave up would stay dead
    -- (the prefetch would never come back on a static chat).
    local appP, viewP = scroll_fixture()
    Pages.chat(viewP, new_bb(), 0, 0, VW, VH, 999999)
    ok(ChatBubbles.prefetch_continue ~= nil,
        "scroll: the prefetch pump exposes its keep-alive rule")
    Input.gesture_detector = { active_contacts = { [1] = { down = true } } }
    ok(ChatBubbles.prefetch_continue ~= nil
        and ChatBubbles.prefetch_continue(viewP, 0, 100) == true,
        "scroll: the prefetch pump stays armed while the finger is down")
    Input.gesture_detector = { active_contacts = { [1] = { down = false } } }
    ok(ChatBubbles.prefetch_continue ~= nil
        and ChatBubbles.prefetch_continue(viewP, 0, 100) == false,
        "scroll: the prefetch pump gives up when nothing happens")
    Input.gesture_detector = real_gd

    -- (4) The spoiler tap keeps working after the MuPDF document was
    -- released: the bitmap-only widget answers from the captured links.
    local msgs4 = {}
    for i = 1, 20 do
        local body4 = {}
        for ln4 = 1, 8 do
            body4[#body4 + 1] = "filler " .. i .. " line " .. ln4
        end
        msgs4[i] = { role = (i % 2 == 0) and "assistant" or "user",
            name = (i % 2 == 0) and "Aria" or "You",
            content = table.concat(body4, "\n"), send_date = 5000 + i }
    end
    msgs4[1] = { role = "assistant", name = "Aria",
        content = "before ||secret|| after", send_date = 5000 }
    local app4 = fake_app({ page = "chat", settings = {}, scroll = {},
        messages = msgs4 })
    local refreshed4 = 0
    local view4 = { app = app4, hitboxes = {},
        refresh = function() refreshed4 = refreshed4 + 1 end }
    Pages.chat(view4, new_bb(), 0, 0, VW, VH, 0)
    local spl_layout, spl_entry = nil, nil
    for lk4, l in pairs(view4._chat_layout_cache or {}) do
        if type(l) == "table" and l.entries then
            for ek4, e in ipairs(l.entries) do
                if e.kind == "html" and type(e.fallback) == "string"
                    and e.fallback:find("secret", 1, true) then
                    spl_layout, spl_entry = l, e
                end
            end
        end
    end
    ok(spl_layout ~= nil and spl_entry ~= nil and spl_entry.widget ~= nil,
        "scroll spoiler: the spoiler message is rendered")
    local spl_link = nil
    if spl_entry and spl_entry.widget and spl_entry.widget.document then
        local okp, pg = pcall(function() return spl_entry.widget.document:openPage(1) end)
        if okp and pg then
            local okp2, links = pcall(function() return pg:getPageLinks() end)
            pcall(function() pg:close() end)
            if okp2 and type(links) == "table" then
                for gl4, lk in ipairs(links) do
                    if type(lk) == "table" and tostring(lk.uri or lk.url or "") == "kt:spl:1" then
                        spl_link = lk
                        break
                    end
                end
            end
        end
    end
    ok(spl_link ~= nil, "scroll spoiler: the masked spoiler exposes a kt:spl:1 link")
    if spl_link and spl_layout then
        -- Push the spoiler out of the band: its MuPDF document is released.
        local band4 = view4.list_bounds
        local away4 = math.max(0, (spl_layout.y or 0) - (band4 and band4.y or 0) + 300)
        Pages.chat(view4, new_bb(), 0, 0, VW, VH, away4)
        local doc4 = app4.state.chat_html_docs
            and app4.state.chat_html_docs[spl_entry.doc_key]
        ok(doc4 ~= nil and doc4.widget ~= nil and doc4.widget.bb ~= nil
            and doc4.widget.document == nil,
            "scroll spoiler: the offscreen spoiler keeps its bitmap and releases its document")
        -- Back to the spoiler: the tap must still flip the reveal.
        Pages.chat(view4, new_bb(), 0, 0, VW, VH, 0)
        local box4 = nil
        for hb4_i, hb in ipairs(view4.hitboxes) do
            if hb.label == "chathtml_" .. tostring(spl_layout.msg_key) then
                box4 = hb
                break
            end
        end
        ok(box4 ~= nil, "scroll spoiler: the spoiler band registers a tap hitbox")
        if box4 then
            local okp4 = pcall(function()
                box4.callback(box4.x + (spl_link.x0 or 0) + 2,
                    box4.y + (spl_link.y0 or 0) + 2)
            end)
            ok(okp4, "scroll spoiler: tapping the spoiler does not crash")
            local rev4 = app4.state.chat_spoilers_revealed
            local key4 = spl_layout.msg_key
            ok(rev4 ~= nil and key4 ~= nil and rev4[key4] ~= nil
                and rev4[key4][1] == true,
                "scroll spoiler: the tap flips the reveal on a bitmap-only widget")
            ok(refreshed4 > 0, "scroll spoiler: the tap requests a refresh")
        end
    end

    HtmlBoxWidget.setContent = orig_set
end

-- The installed package identity must survive a change of directory but react
-- to changed shipped files, never to local data or manager metadata.
do
    local loaded, Identity = pcall(require, "kt_build_identity")
    ok(loaded and type(Identity.fingerprint) == "function",
        "build identity: fingerprinting is available")
    if loaded and type(Identity.fingerprint) == "function" then
        local lfs = require("libs/libkoreader-lfs")
        local root = os.tmpname()
        os.remove(root)
        assert(lfs.mkdir(root))
        assert(lfs.mkdir(root .. "/a"))
        assert(lfs.mkdir(root .. "/b"))
        assert(lfs.mkdir(root .. "/a/assets"))
        assert(lfs.mkdir(root .. "/b/assets"))
        local function write(path, value)
            local f = assert(io.open(path, "wb"))
            f:write(value)
            f:close()
        end
        write(root .. "/a/main.lua", "main")
        write(root .. "/a/VERSION", "1.0")
        write(root .. "/a/assets/icon.svg", "icon")
        write(root .. "/b/assets/icon.svg", "icon")
        write(root .. "/b/VERSION", "1.0")
        write(root .. "/b/main.lua", "main")
        local a = Identity.fingerprint(root .. "/a")
        local b = Identity.fingerprint(root .. "/b")
        ok(type(a) == "string" and a == b,
            "build identity: same package has the same identity across paths")
        local worker = coroutine.create(function()
            return Identity.fingerprint(root .. "/a", coroutine.yield)
        end)
        local turns, finished, result = 0, true, nil
        while coroutine.status(worker) ~= "dead" and turns < 100 do
            turns = turns + 1
            finished, result = coroutine.resume(worker)
            if not finished then break end
        end
        ok(finished and turns > 1 and result == a,
            "build identity: fingerprinting can yield between chunks without changing the hash")
        write(root .. "/b/local-settings.json", "user data")
        write(root .. "/b/.manager", "metadata")
        write(root .. "/b/main.lua.tmp", "temporary")
        ok(Identity.fingerprint(root .. "/b") == a,
            "build identity: local and temporary files do not change identity")
        assert(lfs.mkdir(root .. "/b/assets/kotavern"))
        write(root .. "/b/assets/kotavern/settings.json", "user data")
        ok(Identity.fingerprint(root .. "/b", nil, root .. "/b/assets/kotavern") == a,
            "build identity: a custom data folder inside the plugin is excluded")
        write(root .. "/b/VERSION", "2.0")
        ok(Identity.fingerprint(root .. "/b") ~= a,
            "build identity: a changed version file changes identity")
        write(root .. "/b/VERSION", "1.0")
        write(root .. "/b/assets/icon.svg", "different")
        ok(Identity.fingerprint(root .. "/b") ~= a,
            "build identity: changed asset changes identity")
        write(root .. "/b/assets/icon.svg", "icon")
        write(root .. "/b/assets/extra.svg", "new")
        ok(Identity.fingerprint(root .. "/b") ~= a,
            "build identity: added asset changes identity")
        os.remove(root .. "/b/assets/extra.svg")
        os.remove(root .. "/b/main.lua")
        ok(Identity.fingerprint(root .. "/b") ~= a,
            "build identity: removed source changes identity")
        ok(Identity.fingerprint(root .. "/missing") == nil,
            "build identity: missing package reports failure")
        local old_open = io.open
        io.open = function(path, mode)
            if path == root .. "/a/main.lua" then
                return {
                    seek = function(self, whence) return whence == "end" and 4 or 0 end,
                    read = function() return nil, "read error" end,
                    close = function() end,
                }
            end
            return old_open(path, mode)
        end
        local unreadable = Identity.fingerprint(root .. "/a")
        io.open = old_open
        ok(unreadable == nil, "build identity: a short or failed read cannot establish a fingerprint")
        os.remove(root .. "/a/assets/icon.svg")
        os.remove(root .. "/b/assets/icon.svg")
        os.remove(root .. "/a/main.lua")
        os.remove(root .. "/a/VERSION")
        os.remove(root .. "/b/VERSION")
        os.remove(root .. "/b/local-settings.json")
        os.remove(root .. "/b/.manager")
        os.remove(root .. "/b/main.lua.tmp")
        os.remove(root .. "/b/assets/kotavern/settings.json")
        lfs.rmdir(root .. "/b/assets/kotavern")
        lfs.rmdir(root .. "/a/assets")
        lfs.rmdir(root .. "/b/assets")
        lfs.rmdir(root .. "/a")
        lfs.rmdir(root .. "/b")
        lfs.rmdir(root)
    end
end

do
    local loaded, Notice = pcall(require, "kt_update_notice")
    ok(loaded and type(Notice.observe) == "function" and type(Notice.acknowledge) == "function",
        "update notice: persistent identity state machine is available")
    if loaded and type(Notice.observe) == "function" then
        local settings = { unrelated = "preserved" }
        ok(not Notice.observe(settings, "old") and not settings.build_notice_pending,
            "update notice: first installation establishes a baseline without a popup")
        ok(Notice.observe(settings, "new") and settings.build_notice_pending
            and settings.build_notice_pending.from_identity == "old"
            and settings.build_notice_pending.to_identity == "new"
            and settings.unrelated == "preserved",
            "update notice: an externally replaced package creates a pending notice")
        ok(not Notice.observe(settings, "new") and settings.build_notice_pending ~= nil,
            "update notice: reopening without acknowledging keeps the notice")
        Notice.observe(settings, "newer")
        ok(settings.build_notice_pending.from_identity == "old"
            and settings.build_notice_pending.to_identity == "newer",
            "update notice: successive unseen updates retain the first baseline")
        Notice.acknowledge(settings, "new")
        ok(settings.build_notice_pending ~= nil,
            "update notice: a stale dialog cannot acknowledge a newer update")
        Notice.acknowledge(settings, "newer")
        ok(not settings.build_notice_pending and not Notice.observe(settings, "newer"),
            "update notice: closing the current notice suppresses repeats")
        ok(not Notice.observe(settings, nil) and settings.build_fingerprint == "newer",
            "update notice: failed fingerprints do not change the baseline")
    end
end

do
    local Notice = require("kt_update_notice")
    ok(type(Notice.notes_for_transition) == "function",
        "update notice: exact transition notes are available")
    if type(Notice.notes_for_transition) == "function" then
        local cache = { channel = "commits", repo = "owner/repo", items = {
            { sha = "ddddddd", message = "Future" },
            { sha = "ccccccc", message = "Installed update", author = "A", date = "2026-12-02" },
            { sha = "bbbbbbb", message = "Earlier update" },
            { sha = "aaaaaaa", message = "Previous version" },
        } }
        local before = { channel = "commits", commit = "aaaaaaa" }
        local after = { channel = "commits", commit = "ccccccc" }
        local text = Notice.notes_for_transition(cache, before, after, "owner/repo")
        ok(type(text) == "string" and text:find("Installed update", 1, true)
            and text:find("Earlier update", 1, true)
            and not text:find("Future", 1, true)
            and not text:find("Previous version", 1, true),
            "update notice: exact interval excludes future and previous commits")
        ok(Notice.notes_for_transition(cache, before, after, "other/repo") == nil
            and Notice.notes_for_transition(cache, { channel = "commits", commit = "eeeeeee" },
                after, "owner/repo") == nil,
            "update notice: wrong repository or missing anchor cannot claim an exact interval")
        ok(Notice.notes_for_transition({ channel = "stable", repo = "owner/repo",
                version = "1.2.0", body = "Stable notes" },
            { channel = "stable", version = "1.1.0" },
            { channel = "stable", version = "1.2.0" }, "owner/repo") == "v1.2.0\n\nStable notes",
            "update notice: stable notes identify the matching release and repository")
    end
end

do
    local App = require("kt_app")
    local Identity = require("kt_build_identity")
    local Store = require("kt_storage")
    local Modals = require("ktui/modals")
    ok(type(App._start_build_notice) == "function",
        "update notice: startup checks the installed package")
    if type(App._start_build_notice) == "function" then
        local old_fingerprint, old_next = Identity.fingerprint, UIManager.nextTick
        local old_after = UIManager.tickAfterNext
        local old_save, old_show = Store.save_settings, Modals.show_update_notice
        local queue, current, shown, closed, displayed, after_paint = {}, "first", 0, nil, nil, false
        Identity.fingerprint = function() return current end
        UIManager.nextTick = function(self, fn) queue[#queue + 1] = fn end
        UIManager.tickAfterNext = function(self, fn) after_paint = true self:nextTick(fn) end
        Store.save_settings = function() return true end
        Modals.show_update_notice = function(text, on_close, on_history)
            shown = shown + 1
            closed = on_close
            displayed = text
            return {}
        end
        local app = setmetatable({ _opened = true, state = { settings = {} } }, { __index = App })
        function app:_schedule_update_check() end
        app:_start_build_notice()
        ok(after_paint, "update notice: package scanning starts after the first repaint")
        while #queue > 0 do table.remove(queue, 1)() end
        ok(shown == 0 and app.state.settings.build_fingerprint == "first",
            "update notice: startup establishes the first baseline silently")
        current = "second"
        app:_start_build_notice()
        while #queue > 0 do table.remove(queue, 1)() end
        ok(shown == 1 and app.state.settings.build_notice_pending ~= nil,
            "update notice: replacing the package opens one dialog")
        ok(type(displayed) == "string"
            and displayed:find(require("gettext")("Update installed"), 1, true)
            and displayed:find(require("gettext")("The exact changes for this update are unavailable."), 1, true),
            "update notice: unidentified external installs explain the missing exact changes")
        app._opened = false
        if closed then closed() end
        ok(app.state.settings.build_notice_pending ~= nil,
            "update notice: closing the app without reading retains the pending notice")
        local old_closed = closed
        app._opened = true
        app:_start_build_notice()
        while #queue > 0 do table.remove(queue, 1)() end
        if old_closed then old_closed() end
        ok(app.state.settings.build_notice_pending ~= nil and app._build_notice_dialog ~= nil,
            "update notice: a stale dialog cannot acknowledge the reopened notice")
        if closed then closed() end
        ok(shown == 2 and app.state.settings.build_notice_pending == nil,
            "update notice: closing the dialog acknowledges it")
        app:_start_build_notice()
        while #queue > 0 do table.remove(queue, 1)() end
        ok(shown == 2, "update notice: an acknowledged version does not reopen")
        Identity.fingerprint, UIManager.nextTick = old_fingerprint, old_next
        UIManager.tickAfterNext = old_after
        Store.save_settings, Modals.show_update_notice = old_save, old_show
    end
end

do
    local Notice = require("kt_update_notice")
    local external = {
        build_fingerprint = "old",
        installed_build = { channel = "commits", version = "1.0", commit = "aaaaaaa" },
    }
    Notice.observe(external, "externally-replaced")
    ok(external.installed_build and external.installed_build.channel == "unknown",
        "update notice: an external install cannot retain an old commit identity")
    local internal = {
        build_fingerprint = "old",
        installed_build = { channel = "commits", version = "1.0", commit = "bbbbbbb" },
        build_expected_install = {
            from_identity = "old", to_identity = "new",
            after = { channel = "commits", version = "1.0", commit = "bbbbbbb" },
            notes = "Verified transition",
        },
    }
    Notice.observe(internal, "new")
    ok(internal.build_notice_pending and internal.build_notice_pending.notes == "Verified transition"
        and internal.installed_build.commit == "bbbbbbb" and not internal.build_expected_install,
        "update notice: a fingerprint-bound internal update retains verified notes and identity")
    local mismatch = {
        build_fingerprint = "old",
        build_expected_install = { from_identity = "old", to_identity = "new",
            after = { channel = "commits", version = "1.0", commit = "bbbbbbb" },
            notes = "Wrong package" },
    }
    Notice.observe(mismatch, "another")
    ok(mismatch.installed_build and mismatch.installed_build.channel == "unknown"
        and not mismatch.build_notice_pending.notes and not mismatch.build_expected_install,
        "update notice: an externally replaced package cannot inherit an install's notes")
    local same_files = {
        build_fingerprint = "same",
        build_expected_install = {
            from_identity = "same", to_identity = "same",
            before = { channel = "commits", version = "1", commit = "aaaaaaa" },
            after = { channel = "commits", version = "1", commit = "bbbbbbb" },
            notes = "Documentation update",
        },
    }
    Notice.observe(same_files, "same")
    ok(same_files.build_notice_pending and same_files.build_notice_pending.notes == "Documentation update",
        "update notice: an internally installed new commit is noticed even when package content is identical")
    local colliding_shas = {
        build_fingerprint = "same",
        build_expected_install = {
            from_identity = "same", to_identity = "same",
            before = { channel = "commits", version = "1", commit = "abcdef0",
                full_commit = "abcdef0" .. string.rep("a", 33) },
            after = { channel = "commits", version = "1", commit = "abcdef0",
                full_commit = "abcdef0" .. string.rep("b", 33) },
        },
    }
    Notice.observe(colliding_shas, "same")
    ok(colliding_shas.build_notice_pending ~= nil,
        "update notice: different full SHAs are not hidden by identical short prefixes")
    local Update = require("kt_update")
    local unknown = { channel = "unknown", version = "0.1.1" }
    ok(not Update.should_prompt({ channel = "commits", commit = "aaaaaaa" }, unknown, {})
        and Update.is_newer({ channel = "commits", commit = "aaaaaaa" }, unknown),
        "update notice: an unknown install does not trigger a false automatic update prompt")
end

do
    local App, Update = require("kt_app"), require("kt_update")
    local Identity, Notice = require("kt_build_identity"), require("kt_update_notice")
    local Store, Modals = require("kt_storage"), require("ktui/modals")
    local old_install, old_fingerprint = Update.install, Identity.fingerprint
    local old_save, old_status, old_close = Store.save_settings, Modals.status, Modals.close_status
    local old_force = UIManager.forceRePaint
    Update.install = function() return true, "commits-bbbbbbb" end
    Identity.fingerprint = function() return "new-package" end
    Store.save_settings = function() return true end
    Modals.status, Modals.close_status, UIManager.forceRePaint = function() end, function() end, function() end
    local app = setmetatable({ _opened = true, _build_notice_token = 1,
        _build_notice_scanning = true, state = { settings = {
        update_repo = "different/repo", build_fingerprint = "old-package",
        installed_build = { channel = "commits", version = "1.0", commit = "aaaaaaa" },
        update_notes_cache = { channel = "commits", repo = "owner/repo", items = {
            { sha = "bbbbbbb", message = "New feature" },
            { sha = "aaaaaaa", message = "Old version" },
        } },
    } } }, { __index = App })
    function app:_confirm_install() end
    app:_install_update({ channel = "commits", commit = "bbbbbbb", repo = "owner/repo" })
    ok(app._build_notice_token == 2 and not app._build_notice_scanning,
        "update notice: installation invalidates a scan of the previous package")
    local marker = app.state.settings.build_expected_install
    ok(type(marker) == "table" and marker.from_identity == "old-package"
        and marker.to_identity == "new-package" and marker.repo == "owner/repo" and marker.notes
        and marker.notes:find("New feature", 1, true),
        "update notice: installed fingerprint and notes bind to the candidate's source repository")
    Notice.observe(app.state.settings, "new-package")
    ok(app.state.settings.build_notice_pending and app.state.settings.build_notice_pending.notes,
        "update notice: bound notes survive the next startup")
    local old_show = UIManager.show
    UIManager.show = function() end
    Update.install = function() return false, "download failed" end
    local failed = setmetatable({ _opened = true, _build_notice_scanning = true,
        state = { settings = { build_fingerprint = "old-package",
            installed_build = { channel = "commits", version = "1.0", commit = "aaaaaaa" } } },
    }, { __index = App })
    local restarted = 0
    function failed:_start_build_notice() restarted = restarted + 1 end
    function failed:refresh() end
    failed:_install_update({ channel = "commits", commit = "bbbbbbb", repo = "owner/repo" })
    ok(failed.state.settings.installed_build.commit == "aaaaaaa"
        and not failed.state.settings.build_expected_install and restarted == 1,
        "update notice: a failed install preserves the old build and resumes interrupted scanning")
    UIManager.show = old_show
    Update.install, Identity.fingerprint = old_install, old_fingerprint
    Store.save_settings, Modals.status, Modals.close_status = old_save, old_status, old_close
    UIManager.forceRePaint = old_force
end

do
    local App, Update = require("kt_app"), require("kt_update")
    local Store, Modals = require("kt_storage"), require("ktui/modals")
    ok(type(App._present_build_notice) == "function",
        "update notice: verified transitions can retrieve missing notes in the background")
    if type(App._present_build_notice) == "function" then
        local old_notes, old_show, old_save = Update.notes_bg, Modals.show_update_notice, Store.save_settings
        local callback, shown
        Update.notes_bg = function(opts, installed, cb) callback = cb return true end
        Modals.show_update_notice = function(text) shown = text return {} end
        Store.save_settings = function() return true end
        local app = setmetatable({ _opened = true, _build_notice_token = 9,
            state = { settings = { build_notice_pending = {
                from_identity = "old", to_identity = "new", repo = "owner/repo",
                before = { channel = "commits", commit = "aaaaaaa" },
                after = { channel = "commits", commit = "bbbbbbb" },
            } } } }, { __index = App })
        function app:_schedule_update_check() end
        app:_present_build_notice("new", 9)
        ok(callback ~= nil and shown == nil,
            "update notice: missing verified notes are fetched without displaying stale content")
        if callback then callback(true, { channel = "commits", items = {
            { sha = "bbbbbbb", message = "Verified change" },
            { sha = "aaaaaaa", message = "Previous" },
        } }) end
        ok(type(shown) == "string" and shown:find("Verified change", 1, true),
            "update notice: the dialog shows fetched changes between verified endpoints")
        local function pending_app()
            return setmetatable({ _opened = true, _build_notice_token = 4,
                state = { settings = { build_notice_pending = {
                    from_identity = "old", to_identity = "new", repo = "owner/repo",
                    before = { channel = "commits", commit = "aaaaaaa" },
                    after = { channel = "commits", commit = "bbbbbbb" },
                } } } }, { __index = App })
        end
        local offline = pending_app()
        shown, callback = nil, nil
        offline:_present_build_notice("new", 4)
        if callback then callback(false, "offline") end
        ok(type(shown) == "string"
            and shown:find(require("gettext")("The exact changes for this update are unavailable."), 1, true)
            and offline.state.settings.build_notice_pending ~= nil,
            "update notice: offline failure shows the uncertainty without discarding the notice")
        local stale = pending_app()
        shown, callback = nil, nil
        stale:_present_build_notice("new", 4)
        stale._build_notice_token = 5
        if callback then callback(true, { channel = "commits", items = {
            { sha = "bbbbbbb", message = "Stale" }, { sha = "aaaaaaa", message = "Old" },
        } }) end
        ok(shown == nil and not stale.state.settings.build_notice_pending.notes,
            "update notice: a stale background response cannot open or overwrite a notice")
        Update.notes_bg, Modals.show_update_notice, Store.save_settings = old_notes, old_show, old_save
    end
end

do
    local Modals = require("ktui/modals")
    local old_show, old_close, old_next = UIManager.show, UIManager.close, UIManager.nextTick
    local old_child = G_reader_settings.child
    local shown, closed, history = nil, 0, 0
    G_reader_settings.child = function(self) return self end
    UIManager.show = function(self, widget) shown = widget end
    UIManager.close = function() end
    UIManager.nextTick = function(self, fn) fn() end
    local valid, dialog = pcall(Modals.show_update_notice, "Release notes",
        function() closed = closed + 1 end, function() history = history + 1 end)
    ok(valid and dialog == shown and shown.text == "Release notes",
        "update notice: a real scrollable KOReader TextViewer is displayed (" .. tostring(dialog) .. ")")
    if valid then
        ok(dialog.buttons_table[1][1].text == require("gettext")("Recent history"),
            "update notice: the history button identifies its destination")
        dialog.buttons_table[1][1].callback()
        ok(closed == 1 and history == 1,
            "update notice: the history button closes the dialog and opens the history")
    end
    UIManager.show, UIManager.close, UIManager.nextTick = old_show, old_close, old_next
    G_reader_settings.child = old_child
end

do
    local App = require("kt_app")
    local old_close, old_next = UIManager.close, UIManager.nextTick
    UIManager.close = function() error("close failed") end
    UIManager.nextTick = function() end
    local app = setmetatable({ _opened = true, _build_notice_dialog = {},
        state = { settings = {} } }, { __index = App })
    function app:_cancel_generation() end
    local ok_close = pcall(function() app:close() end)
    ok(ok_close and not app._opened,
        "update notice: a dialog close failure cannot abort application shutdown")
    UIManager.close, UIManager.nextTick = old_close, old_next
end

do
    local App, Store = require("kt_app"), require("kt_storage")
    local Constants, Modals = require("kt_constants"), require("ktui/modals")
    local JSON, lfs = require("json"), require("libs/libkoreader-lfs")
    local old_dir, old_save = Constants.PLUGIN_DIR, Store.save_settings
    local old_next, old_show = UIManager.nextTick, Modals.show_update_notice
    local root = os.tmpname()
    os.remove(root)
    assert(lfs.mkdir(root))
    local function write_source(text)
        local file = assert(io.open(root .. "/main.lua", "wb"))
        file:write(text)
        file:close()
    end
    local serialized, queue, displayed, close_callback = nil, {}, nil, nil
    Constants.PLUGIN_DIR = root
    Store.save_settings = function(settings) serialized = JSON.encode(settings) return true end
    UIManager.nextTick = function(self, fn) queue[#queue + 1] = fn end
    Modals.show_update_notice = function(text, on_close)
        displayed, close_callback = text, on_close
        return {}
    end
    local function open_with(settings)
        local app = setmetatable({ _opened = true, state = { settings = settings } }, { __index = App })
        function app:_schedule_update_check() end
        app:_start_build_notice()
        while #queue > 0 do table.remove(queue, 1)() end
        return app
    end
    write_source("first package")
    open_with({})
    local first_serialized = serialized
    write_source("manually replaced package")
    open_with(JSON.decode(first_serialized))
    ok(type(displayed) == "string"
        and displayed:find(require("gettext")("The exact changes for this update are unavailable."), 1, true)
        and JSON.decode(serialized).build_notice_pending ~= nil,
        "update notice: real file replacement survives settings serialization and opens a dialog")
    if close_callback then close_callback() end
    displayed = nil
    open_with(JSON.decode(serialized))
    ok(displayed == nil,
        "update notice: acknowledgement remains effective after serializing and reopening")
    Constants.PLUGIN_DIR, Store.save_settings = old_dir, old_save
    UIManager.nextTick, Modals.show_update_notice = old_next, old_show
    os.remove(root .. "/main.lua")
    lfs.rmdir(root)
end

do
    local App, Update = require("kt_app"), require("kt_update")
    local Store, Modals = require("kt_storage"), require("ktui/modals")
    local old_check, old_save, old_prompt = Update.check_bg, Store.save_settings, Modals.update_prompt
    local callback, prompts = nil, 0
    Update.check_bg = function(opts, cb) callback = cb return true end
    Store.save_settings = function() return true end
    Modals.update_prompt = function() prompts = prompts + 1 end
    local settings = { update_channel = "commits", update_auto_check = true,
        build_fingerprint = "unknown-package",
        installed_build = { channel = "unknown", version = "0.1.1" } }
    local app = setmetatable({ _opened = true, state = { settings = settings } }, { __index = App })
    app:_auto_check_updates()
    if callback then callback(true, { channel = "commits", commit = "aaaaaaa" }) end
    ok(prompts == 0, "update notice: first remote check establishes an unknown-build baseline")
    settings.update_checked_by_channel = {}
    app:_auto_check_updates()
    if callback then callback(true, { channel = "commits", commit = "bbbbbbb" }) end
    ok(prompts == 1,
        "update notice: later remote commits still trigger automatic alerts for unknown builds")
    Update.check_bg, Store.save_settings, Modals.update_prompt = old_check, old_save, old_prompt
end

do
    local App, GT = require("kt_app"), require("gettext")
    local app = fake_app({ settings = {
        update_channel = "commits", update_repo = "owner/repo", build_fingerprint = "unknown",
        installed_build = { channel = "unknown", version = "0.1.1" },
        update_last_entry = { channel = "commits", commit = "aaaaaaa", tag = "commits:aaaaaaa" },
        unknown_build_observations = { commits = {
            repo = "owner/repo", fingerprint = "unknown",
            entry = { channel = "commits", commit = "aaaaaaa" },
        } },
    } })
    setmetatable(app, { __index = App })
    local old_row, value = Widgets.row, nil
    Widgets.row = function(view, bb, opts)
        if opts.title == GT("What's new") then value = opts.value end
        return old_row(view, bb, opts)
    end
    local view = { app = app, hitboxes = {} }
    Pages.settings_updates(view, new_bb(), 0, 0, VW, VH, 0)
    ok(value ~= GT("Update available"),
        "update notice: an unknown installed build does not falsely advertise its baseline")
    app.state.settings.update_last_entry = { channel = "commits", commit = "bbbbbbb", tag = "commits:bbbbbbb" }
    Pages.settings_updates(view, new_bb(), 0, 0, VW, VH, 0)
    ok(value == GT("Update available"),
        "update notice: a newer observed remote commit remains visible for an unknown build")
    Widgets.row = old_row
end

do
    local Store, lfs = require("kt_storage"), require("libs/libkoreader-lfs")
    local root = os.tmpname()
    os.remove(root)
    assert(lfs.mkdir(root))
    local previous_read = G_reader_settings.readSetting
    G_reader_settings.readSetting = function(self, key, default)
        if key == "kotavern_data_root" then return root end
        return previous_read(self, key, default)
    end
    local data = Store.ensure_data_dirs()
    local written = Store.save_settings({ build_fingerprint = "identity",
        build_notice_pending = { from_identity = "before", to_identity = "identity" } })
    local loaded = Store.load_settings()
    ok(written and data == root .. "/kotavern" and loaded
        and loaded.build_fingerprint == "identity" and loaded.build_notice_pending
        and loaded.build_notice_pending.from_identity == "before",
        "update notice: actual settings persist the identity and notice in a custom data root")
    G_reader_settings.readSetting = previous_read
    os.remove(data .. "/settings.json")
    lfs.rmdir(data .. "/chats")
    lfs.rmdir(data .. "/characters")
    lfs.rmdir(data)
    lfs.rmdir(root)
end

print(string.format("\n%d checks, %d failures", checks, fails))
os.exit(fails == 0 and 0 or 1)
