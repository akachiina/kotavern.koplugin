-- Native reader views work both over the canvas chat and over ReaderUI.
-- No generation or storage writes happen when opening the inspector.
local Inspector = require("kt/domain/context_inspector")
local _ = require("kt/core/i18n").t
local M = {}

local function viewer(app, title, text, buttons)
    local dialog
    local row = {}
    for _, button in ipairs(buttons or {}) do
        row[#row + 1] = { text = button.text, callback = function()
            dialog:onClose()
            require("ui/uimanager"):nextTick(button.run)
        end }
    end
    row[#row + 1] = { text = _("Close"), callback = function() dialog:onClose() end }
    dialog = require("ui/widget/textviewer"):new{
        title = title, text = text, buttons_table = { row },
        close_callback = function()
            if app._context_dialog == dialog then app._context_dialog = nil end
        end,
    }
    app._context_dialog = dialog
    require("ui/uimanager"):show(dialog)
end

function M.close(app)
    local dialog = app._context_dialog
    app._context_dialog = nil
    if dialog then
        local U = require("ui/uimanager")
        pcall(U.close, U, dialog)
    end
end

local function line(lines, label, value)
    if value ~= nil and value ~= "" then lines[#lines + 1] = label .. ": " .. tostring(value) end
end

local function list(lines, title, values)
    if not values or #values == 0 then return end
    lines[#lines + 1] = ""
    lines[#lines + 1] = title
    for _, value in ipairs(values) do lines[#lines + 1] = "• " .. tostring(value) end
end

-- Also expose the exact role estimates as text: a short viewport may not
-- have enough space for the chart and its legend.
local function composition(out, counts)
    if not counts or not next(counts) then return end
    out[#out + 1] = ""
    out[#out + 1] = _("Context composition") .. " · " .. _("Estimated text tokens")
    for _, role in ipairs({{"system", _("System")}, {"user", _("User")},
            {"assistant", _("Assistant")}, {"other", _("Other")}}) do
        line(out, role[2], counts[role[1]])
    end
end

-- The configured window is a local generation setting, not a measurement
-- of the provider's actual capacity. Keep the full explanation in the
-- existing reader so narrow dashboards do not need an extra legend.
local function budget(out, sources)
    local window = sources and sources.window
    if not window or window <= 0 then
        out[#out + 1] = _("No context limit configured")
        return
    end
    local reserve = math.max(0, sources.response_reserve or 0)
    line(out, _("Configured context limit"), window)
    line(out, _("Reply reserve"), reserve)
    line(out, _("Input budget"), math.max(0, window - reserve))
    out[#out + 1] = _("The first bar compares input with the configured context limit. The shaded end is reserved for the reply; the rest is available for input.")
end

function M.show(app, captured)
    M.close(app)
    local record = app._context_inspection
    local path = app.state.current_chat_path
    local function valid() return path ~= nil and app.state.current_chat_path == path and app._opened ~= false end
    if not valid() then return end
    local has_last = record ~= nil and record.path == path
    local function switch(to_last)
        if valid() then M.show(app, to_last) end
    end
    if not captured or not has_last then
        local current = app:_preview_context()
        local dashboard
        dashboard = require("ktui/context_dashboard"):new{
            record=current, has_last=has_last, switch=switch,
            on_close=function() if app._context_dialog == dashboard then app._context_dialog=nil end end,
            on_details=function()
                if not valid() then return end
                M.close(app)
                local explanation = current.session and _("Only visible messages are counted here. The extension adds its own instructions when you send.")
                    or _("Includes static preset prompts, the character, Persona, notes and visible messages before trimming. Dynamic Lorebook entries, macros, group instructions, tools, images and extension changes are not counted.")
                local out = { explanation }
                budget(out, current.meta.sources)
                composition(out, current.meta.role_tokens)
                viewer(app, _("About this estimate"), table.concat(out, "\n"), {{text=_("Overview"),run=function() switch(false) end}})
            end,
        }
        app._context_dialog=dashboard
        -- A preceding dialog may have queued only its own rectangle. The
        -- dashboard paints the entire viewport, so request that region.
        require("ui/uimanager"):show(dashboard, "ui", dashboard.dimen)
        return
    end
    local meta = record.meta
    local statuses = {
        pending = _("Generating…"), done = _("Completed"), stopped = _("Stopped"),
        failed = _("Failed"), cancelled = _("Cancelled"), empty = _("The reply came back empty"),
    }
    local kinds = {
        reply = _("Generate reply"), regenerate = _("Regenerate"), continue = _("Continue"),
        impersonate = _("Impersonate"),
    }
    local overview = {}
    line(overview, _("Model"), meta.model)
    line(overview, _("Provider"), meta.provider)
    line(overview, _("Request"), kinds[meta.kind] or meta.kind)
    line(overview, _("Status"), statuses[record.status] or record.status)
    line(overview, _("Time"), os.date("%Y-%m-%d %H:%M:%S", meta.time))
    line(overview, _("Request round"), meta.round)
    overview[#overview + 1] = ""
    line(overview, _("Messages"), meta.messages)
    line(overview, _("Estimated text tokens"), "~" .. meta.estimate)
    line(overview, _("Provider-reported input tokens"), record.input_tokens)
    line(overview, _("Request size"), string.format("%.1f KiB", record.bytes / 1024))
    line(overview, _("Post-processing"), meta.post_processing or _("None"))
    budget(overview, meta.sources)
    composition(overview, meta.role_tokens)
    local sources = meta.sources or {}
    overview[#overview + 1] = ""
    line(overview, _("Preset"), sources.preset)
    line(overview, _("Character"), sources.character)
    line(overview, _("Persona"), sources.persona)
    line(overview, _("History messages removed"), sources.trimmed)
    line(overview, _("Lorebook entries selected"), sources.lore_count)
    line(overview, _("Extension prompt blocks"), sources.blocks)
    overview[#overview + 1] = ""
    overview[#overview + 1] = _("Last prepared request only. The provider may transform it further. The snapshot is cleared when switching conversations or closing KOTavern.")
    if record.redacted then overview[#overview + 1] = _("Credentials and binary attachments are omitted.") end
    if record.truncated then overview[#overview + 1] = _("Request exceeds the inspection limit; some content is omitted.") end

    local show_summary
    local function show_pages(title, text)
        local pages = Inspector.pages(text)
        local show
        show = function(index)
            if not valid() then return end
            local buttons = {}
            buttons[#buttons + 1] = { text = _("Overview"), run = show_summary }
            if index > 1 then buttons[#buttons + 1] = { text = "‹", run = function() show(index - 1) end } end
            if index < #pages then buttons[#buttons + 1] = { text = "›", run = function() show(index + 1) end } end
            local heading = #pages > 1 and (title .. " · " .. _("Block %d of %d"):format(index, #pages)) or title
            viewer(app, heading, pages[index], buttons)
        end
        show(1)
    end
    local function show_sources()
        local out = {}
        line(out, _("Preset"), sources.preset)
        line(out, _("Character"), sources.character)
        line(out, _("Persona"), sources.persona)
        line(out, _("Messages"), sources.history)
        line(out, _("History messages removed"), sources.trimmed)
        line(out, _("Author's Note"), sources.note and _("Configured") or _("None"))
        line(out, _("Depth prompt"), sources.depth_prompt and _("Configured") or _("None"))
        line(out, _("Regex scripts"), sources.regex)
        line(out, _("Lorebook"), sources.lorebook)
        line(out, _("Persona lorebook"), sources.persona_lorebook)
        list(out, _("Lorebook entries selected"), sources.lore)
        list(out, _("Extensions that changed prompt blocks"), sources.hooks)
        list(out, _("Available extension macros"), sources.macros)
        list(out, _("Expanded extension macros"), sources.expanded_macros)
        line(out, _("Extension prompt blocks"), sources.blocks)
        out[#out + 1] = ""
        out[#out + 1] = _("Sources describe prompt construction. The request body shows the final provider representation, including any transformations.")
        show_pages(_("Context sources"), table.concat(out, "\n"))
    end
    show_summary = function()
        if not valid() then return end
        M.close(app)
        local dashboard
        local function open_detail(fn)
            M.close(app)
            require("ui/uimanager"):nextTick(function() if valid() then fn() end end)
        end
        dashboard = require("ktui/context_dashboard"):new{
            record = record, has_last=true, switch=switch, status = statuses[record.status] or record.status,
            on_close = function() if app._context_dialog == dashboard then app._context_dialog = nil end end,
            on_sources = function() open_detail(show_sources) end,
            on_body = function() open_detail(function()
                show_pages(_("Request body"), table.concat(Inspector.format(record.payload), "\n"))
            end) end,
            on_details = function() open_detail(function()
                viewer(app, _("Request details"), table.concat(overview, "\n"), {
                    { text = _("Overview"), run = show_summary },
                })
            end) end,
        }
        app._context_dialog = dashboard
        -- A preceding dialog may have queued only its own rectangle. The
        -- dashboard paints the entire viewport, so request that region.
        require("ui/uimanager"):show(dashboard, "ui", dashboard.dimen)
    end
    show_summary()
end

return M
