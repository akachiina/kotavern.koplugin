-- Bottom navigation bar: four text tabs, one per section of the app. The tab
-- of the current section is bold and underlined, also on its sub-pages.

local P = require("ktui/primitives")
local Theme = require("ktui/theme")
local Kit = require("ktui/kit")
local Geom = require("ktui/geom")
local _ = require("gettext")

local Nav = {}

-- msgids only here: translating at require time would freeze the labels in
-- the boot language forever (I18n.install runs later). Nav.labels()
-- resolves them at paint time so switching language updates the bar.
local NAV_ITEMS = {
    { id = "dashboard", msgid = "Home",     open = "show_dashboard" },
    { id = "chats",     msgid = "Chats",    open = "show_chats" },
    { id = "library",   msgid = "Library",  open = "show_library" },
    { id = "settings",  msgid = "Settings", open = "show_settings" },
}

-- Sub-pages that belong to a section other than Home.
local SECTION_OF = {
    chats = "chats", chat_history = "chats",
    library = "library", personas = "library", presets = "library",
    preset_editor = "library", prompt_manager = "library",
    lorebooks = "library", lorebook_editor = "library", lorebook_entry = "library",
    regex_scripts = "library",
    settings = "settings", connections = "settings", connection_editor = "settings",
    model_picker = "settings", release_notes = "settings", data_storage = "settings",
    theme_edit = "settings",
}

function Nav.section(page, history)
    page = tostring(page or "")
    if page == "extension_screen" then
        -- An extension screen belongs to wherever it was opened from.
        local from = history and history[#history]
        return from and Nav.section(from) or "settings"
    end
    if SECTION_OF[page] then return SECTION_OF[page] end
    if page:sub(1, 9) == "settings_" or page:sub(1, 11) == "appearance_" then
        return "settings"
    end
    return "dashboard"
end

-- Translated tab labels in item order (pure: follows the active language).
function Nav.labels()
    local out = {}
    for i, item in ipairs(NAV_ITEMS) do
        out[i] = _(item.msgid)
    end
    return out
end

local function open(view, item)
    view.app[item.open](view.app)
    if view.app.reset_history then view.app:reset_history() end
end

function Nav.rail_w()
    local widest = 0
    for _i, item in ipairs(NAV_ITEMS) do
        widest = math.max(widest, P.text_size(_(item.msgid), nil, "control_bold").w)
    end
    return widest + Theme.scale(56)
end

local function draw_badge(bb, count, x, y)
    local size = Theme.scale(24)
    P.box(bb, x, y, size, size, { border = false, background = Theme.ink, radius = math.floor(size / 2) })
    P.center_text_box(bb, count < 100 and tostring(count) or "99", x, y, size, size, "tiny",
        { color = Theme.bg })
end

function Nav.draw(view, bb, x, y, w, h)
    -- Spread the floor remainder 1px over the first tabs instead of
    -- dumping it all on the last tab (which came out visibly wider).
    local widths = Geom.distribute_remainder(w, #NAV_ITEMS)
    P.box(bb, x, y, w, h, { border = false, background = Theme.bg })
    local rule_h = Kit.double_rule(bb, x, y, w)

    local section = Nav.section(view.app.state.page, view.app.state.history)
    local ix = x
    for i, item in ipairs(NAV_ITEMS) do
        local iw = widths[i]
        local active = section == item.id
        local role = active and "control_bold" or "control"
        local label = _(item.msgid)
        local lw = math.min(P.text_size(label, nil, role).w, iw - Theme.scale(8))
        local lh = Theme.line_h(role)
        local lx = ix + math.floor((iw - lw) / 2)
        local ly = y + rule_h + math.floor((h - rule_h - lh) / 2)
        P.text(bb, label, lx, ly, lw, role)
        if active then
            P.rect(bb, lx, ly + lh + Theme.scale(2), lw, Theme.scale(3), Theme.ink)
        end
        P.hit(view, ix, y, iw, h, function() open(view, item) end, "nav:" .. item.id)

        -- Chats badge: chats modified since the list was last opened.
        if item.id == "chats" and view.app.chats_unseen_count then
            local unseen = view.app:chats_unseen_count()
            if unseen > 0 then
                draw_badge(bb, unseen, math.min(lx + lw + Theme.scale(4), ix + iw - Theme.scale(26)),
                    y + rule_h + Theme.scale(4))
            end
        end
        ix = ix + iw
    end
end

-- The same four sections stacked on the left, for landscape screens.
function Nav.draw_rail(view, bb, x, y, w, h)
    P.box(bb, x, y, w, h, { border = false, background = Theme.bg })
    local line = math.max(1, Theme.scale(1))
    P.rect(bb, x + w - line * 4, y, line, h, Theme.ink)
    P.rect(bb, x + w - line, y, line, h, Theme.ink)
    local section = Nav.section(view.app.state.page, view.app.state.history)
    local item_h = math.min(math.floor(h / #NAV_ITEMS), Theme.scale(64))
    local pad = Theme.scale(20)
    local iy = y + Theme.scale(8)
    for _i, item in ipairs(NAV_ITEMS) do
        local active = section == item.id
        local role = active and "control_bold" or "control"
        local label = _(item.msgid)
        local lw = math.min(P.text_size(label, nil, role).w, w - pad * 2)
        local lh = Theme.line_h(role)
        local ly = iy + math.floor((item_h - lh) / 2)
        P.text(bb, label, x + pad, ly, lw, role)
        if active then
            P.rect(bb, x + pad, ly + lh + Theme.scale(2), lw, Theme.scale(3), Theme.ink)
        end
        P.hit(view, x, iy, w - line * 4, item_h, function() open(view, item) end, "nav:" .. item.id)
        if item.id == "chats" and view.app.chats_unseen_count then
            local unseen = view.app:chats_unseen_count()
            if unseen > 0 then
                draw_badge(bb, unseen, x + w - Theme.scale(34), iy + math.floor((item_h - Theme.scale(24)) / 2))
            end
        end
        iy = iy + item_h
    end
end

return Nav
