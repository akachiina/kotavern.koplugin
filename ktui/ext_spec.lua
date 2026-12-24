-- Declarative extension pages: the vocabulary an extension uses to describe a
-- settings screen, and the compiler that turns it into the rows the settings
-- painter already understands (Pages.settings_section).
--
-- Why: an extension never paints. It says WHAT the page has (a section, a
-- toggle, a number, a choice, an edit box, an action) and the host owns the
-- look, the layout, the hitboxes and the refresh. That keeps third-party code
-- out of the canvas and off the e-ink refresh path.
--
-- A spec is either a flat list of rows or:
--   { sections = { { text = "Summary", rows = { <row>, ... } }, ... } }
--
-- Row kinds:
--   text    { text, subtext, icon }                  read-only line
--   section { text }                                 header (only inside a list)
--   action  { text, subtext, icon, value, on_tap, chevron, danger, enabled }
--   toggle  { text, subtext, icon, get(), set(v) }
--   number  { text, subtext, icon, get(), set(v), min, max, step, unit }
--   choice  { text, subtext, icon, get(), set(v), options = { { label, value, icon } } }
--   edit    { text, subtext, icon, get(), set(v), multiline, hint, ok_label, preview(v) }
--
-- `ui` is the host adapter (api.ui): the kinds that need a dialog call it.
-- Without it the row still paints, it just does nothing on tap.

local Spec = {}

local function read(row)
    if type(row.get) == "function" then return row.get() end
    return row.get
end

local function write(row, value)
    if type(row.set) == "function" then row.set(value) end
end

local function option_for(options, value)
    for index = 1, #(options or {}) do
        local option = options[index]
        if option.value == value then return option end
    end
    return nil
end

local KINDS = {}

KINDS.text = function(row)
    return {
        text = row.text or row.label,
        subtext = row.subtext,
        icon = row.icon,
        enabled = row.enabled,
        chevron = false,
        paragraph = row.wrap == true,
    }
end

KINDS.section = function(row)
    return { section = true, text = row.text or row.label }
end

KINDS.action = function(row)
    local out = {
        text = row.text or row.label,
        subtext = row.subtext,
        icon = row.icon,
        danger = row.danger,
        enabled = row.enabled,
        callback = row.on_tap or row.callback,
    }
    local display = row.value
    if type(display) == "function" then
        out.value = display
    elseif type(display) == "string" and display ~= "" then
        out.value = function() return display end
    end
    -- A row that only shows text advertises nothing, so no chevron.
    out.chevron = (out.value == nil)
    if row.chevron ~= nil then out.chevron = row.chevron end
    return out
end

KINDS.toggle = function(row)
    return {
        text = row.text or row.label,
        subtext = row.subtext,
        icon = row.icon,
        enabled = row.enabled,
        toggle = true,
        value = function() return read(row) == true end,
        callback = function() write(row, read(row) ~= true) end,
    }
end

KINDS.number = function(row, ui)
    return {
        text = row.text or row.label,
        subtext = row.subtext,
        icon = row.icon,
        enabled = row.enabled,
        value = function()
            local value = read(row)
            if value == nil then return nil end
            return tostring(value) .. tostring(row.unit or "")
        end,
        callback = function()
            if not ui or type(ui.number) ~= "function" then return end
            ui.number{
                title = row.dialog_title or row.text or row.label,
                value = read(row),
                min = row.min,
                max = row.max,
                step = row.step,
                callback = function(value) write(row, value) end,
            }
        end,
    }
end

KINDS.choice = function(row, ui)
    return {
        text = row.text or row.label,
        subtext = row.subtext,
        icon = row.icon,
        enabled = row.enabled,
        value = function()
            local option = option_for(row.options, read(row))
            if not option then return nil end
            return tostring(option.label or option.value)
        end,
        callback = function()
            local current = read(row)
            local actions = {}
            for index = 1, #(row.options or {}) do
                local option = row.options[index]
                local value = option.value
                actions[#actions + 1] = {
                    label = tostring(option.label or value),
                    icon = option.icon,
                    checked = value == current,
                    on_tap = function() write(row, value) end,
                }
            end
            if not ui or type(ui.sheet) ~= "function" then return end
            ui.sheet{
                title = row.dialog_title or row.text or row.label,
                actions = actions,
            }
        end,
    }
end

KINDS.edit = function(row, ui)
    return {
        text = row.text or row.label,
        subtext = row.subtext,
        icon = row.icon,
        enabled = row.enabled,
        value = function()
            if type(row.preview) == "function" then return row.preview(read(row)) end
            return nil
        end,
        callback = function()
            if not ui or type(ui.input) ~= "function" then return end
            ui.input(row.dialog_title or row.text or row.label,
                tostring(read(row) or ""), row.hint or "", row.ok_label,
                function(value) write(row, value) end, row.multiline == true)
        end,
    }
end

-- Infer the kind for the short form (no explicit `kind`): a list of options is
-- a choice, a tap handler is an action, everything else is a line of text.
local function kind_of(row)
    local kind = row.kind or row.type
    if kind then return kind end
    if type(row.options) == "table" then return "choice" end
    if type(row.on_tap) == "function" or type(row.callback) == "function" then
        return "action"
    end
    return "text"
end

-- Compile a spec into the row list Pages.settings_section paints.
function Spec.build(spec, ui)
    if type(spec) ~= "table" then return nil end
    local rows = {}

    local function add(row)
        if type(row) ~= "table" then return end
        local handler = KINDS[kind_of(row)]
        if not handler then return end
        local out = handler(row, ui)
        if out then rows[#rows + 1] = out end
    end

    local sections = spec.sections
    if type(sections) == "table" then
        for index = 1, #sections do
            local section = sections[index]
            if type(section) == "table" then
                if section.text or section.title then
                    add{ kind = "section", text = section.text or section.title }
                end
                local list = section.rows
                if type(list) == "table" then
                    for row_index = 1, #list do add(list[row_index]) end
                end
            end
        end
    else
        local list = spec.rows or spec
        for index = 1, #list do add(list[index]) end
    end

    return rows
end

Spec.KINDS = KINDS

return Spec
