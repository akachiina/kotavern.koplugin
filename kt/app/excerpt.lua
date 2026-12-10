-- "Send to KOTavern" in the reader's selection menu: the passage goes, quoted,
-- to the chat used last. This runs before the app is open, so it translates
-- from the plugin's own catalogue.
local Excerpt = {}

local MAX = 4000

local function translator()
    local I18n = require("kt/core/i18n")
    local dir = require("kt/core/constants").PLUGIN_DIR
    local ok, catalogue = pcall(I18n.read_po, dir .. "/locales/" .. tostring(I18n.get_lang()) .. ".po")
    return function(msgid)
        local text = ok and catalogue and catalogue[msgid]
        if text and text ~= "" then return text end
        return msgid
    end
end

function Excerpt.compose(text, title)
    text = tostring(text or ""):match("^%s*(.-)%s*$")
    if text == "" then return nil end
    if #text > MAX then
        local cut = MAX
        while cut > 0 and (text:byte(cut + 1) or 0) >= 128 and text:byte(cut + 1) < 192 do
            cut = cut - 1
        end
        text = text:sub(1, cut) .. "…"
    end
    local lines = {}
    for line in text:gmatch("[^\n]+") do
        if line:find("%S") then lines[#lines + 1] = "> " .. line end
    end
    local quoted = table.concat(lines, "\n") .. "\n\n"
    if title and title ~= "" then
        local _ = translator()
        quoted = _("From %s:"):format(title) .. "\n" .. quoted
    end
    return quoted
end

-- Adds the button to a real book's selection menu.
function Excerpt.register(plugin)
    local ui = plugin.ui
    if not (ui and ui.highlight and ui.highlight.addToHighlightDialog) then return end
    ui.highlight:addToHighlightDialog("12_kotavern", function(highlight)
        local _ = translator()
        return {
            text = _("Send to KOTavern"),
            callback = function()
                local selected = highlight.selected_text and highlight.selected_text.text
                local props = ui.doc_props
                local quoted = Excerpt.compose(selected, props and (props.display_title or props.title))
                highlight:onClose()
                if quoted then require("kt/app/launcher").open(plugin):send_excerpt(quoted) end
            end,
        }
    end)
end

return Excerpt
