-- Memory — bundled extension (the first consumer of the extension API).
--
-- One rolling summary per chat, stored in the chat header
-- (chat_metadata.memory), refreshed in the background and injected into the
-- prompt. The policy (triggers, input, template) lives in the core library
-- kt_memory.lua; everything that touches the app goes through `api`:
--   api.settings  -> extension_settings.memory (global knobs)
--   api.chat      -> open chat state, header record, persistence
--   api.prompt    -> ctx injections
--   api.request   -> background completion on the chat's own connection
--   api.ui        -> dialogs, sheets, toasts and navigation
--
-- Disabling the extension in Settings → Extensions removes the injection,
-- the automatic updates, the chat action and the panel, without touching the
-- summaries already stored in the chats.

local Memory = require("kt_memory")
local _ = require("gettext")

local M = {}

M.api = nil
M.busy = false
M.DEFAULT_PROMPT = Memory.DEFAULT_PROMPT

-- === Settings =============================================================

function M.cfg()
    local api = M.api
    if not api then return Memory.cfg(nil) end
    return Memory.cfg({ extension_settings = { memory = api.settings.all() } })
end

function M.set(key, value)
    local api = M.api
    if not api then return end
    local cfg = M.cfg()
    cfg[key] = value
    -- Write the normalized table back so a bad value can never persist.
    local clean = Memory.cfg({ extension_settings = { memory = cfg } })
    api.settings.set(key, clean[key])
    api.chat.refresh()
end

-- === Per-chat record ======================================================

function M.record(path)
    local api = M.api
    if not api then return nil end
    local value = api.chat.metadata("memory", path)
    local is_open = path == nil or path == api.chat.path()
    -- The messages are only read for the SillyTavern import fallback
    -- (message.extra.memory) and to clamp `at` on the open chat.
    local messages = is_open and api.chat.messages() or nil
    local rec = Memory.record(type(value) == "table" and { memory = value } or {},
        messages)
    -- Only the open chat can clamp: a record read by path (a summary that
    -- lands after a chat switch) must keep the index it covered.
    if is_open then
        rec.at = math.min(rec.at, #(messages or {}))
    end
    return rec
end

-- Persist a record by PATH (a summary request can land after a chat switch)
-- and mirror the text into message.extra.memory, where SillyTavern keeps it.
function M._save(path, rec)
    local api = M.api
    if not api or not path then return false end
    api.chat.set_metadata("memory", rec, path)
    local at = math.max(0, math.floor(tonumber(rec.at) or 0))
    local text = tostring(rec.text or "")
    api.chat.update_messages(function(messages)
        for index, msg in ipairs(messages) do
            if type(msg) == "table" then
                local extra = type(msg.extra) == "table" and msg.extra or nil
                if index == at and text ~= "" then
                    extra = extra or {}
                    extra.memory = text
                    msg.extra = extra
                elseif extra and extra.memory ~= nil then
                    extra.memory = nil
                end
            end
        end
    end, path)
    return true
end

function M.set_text(text)
    local rec = M.record()
    if not rec then return end
    local clean = tostring(text or ""):match("^%s*(.-)%s*$") or ""
    M._save(M.api.chat.path(), Memory.record_new(rec, clean, rec.at))
    M.api.chat.refresh()
end

function M.set_paused(paused)
    local rec = M.record()
    if not rec then return end
    rec.paused = paused == true
    M._save(M.api.chat.path(), Memory.record_new(rec, rec.text, rec.at))
    M.api.chat.refresh()
end

function M.clear()
    local rec = M.record()
    if not rec then return end
    M._save(M.api.chat.path(), Memory.record_new(rec, "", 0))
    M.api.chat.refresh()
end

function M.restore()
    local rec = M.record()
    if not rec then return end
    local prev = Memory.restore(rec)
    if not prev then
        M.api.ui.toast(_("No previous summary."), 2)
        return
    end
    M._save(M.api.chat.path(), prev)
    M.api.chat.refresh()
end

-- === Summarization ========================================================

-- Build the request for the open chat: messages, response cap and the index
-- the new summary will cover. nil when there is nothing new to summarize.
function M.build_request()
    local api = M.api
    if not api then return nil end
    local cfg = M.cfg()
    local rec = M.record()
    if not rec then return nil end
    local preset = api.chat.preset() or {}
    local max_ctx = tonumber(preset.openai_max_context) or 0
    -- words*2 alone is not a budget a reasoning model can finish in: give
    -- the summary at least a normal reply's room (the "Unexpected API
    -- response format" device report was this request, not the replies).
    local out_tokens = math.max(1024, (cfg.words > 0 and cfg.words * 2) or 0)
    local budget = 6000
    if max_ctx > 0 then
        budget = math.max(512, max_ctx - out_tokens)
    end
    local input, last_index = Memory.build_input(api.chat.messages(), rec,
        budget, cfg.max_messages)
    if not input or input == "" then return nil end
    return {
        messages = Memory.request_messages(
            Memory.expand_prompt(cfg.prompt, cfg.words), input),
        max_tokens = out_tokens,
        last_index = last_index,
    }
end

function M.summarize(silent)
    local api = M.api
    if not api or M.busy then return false end
    local req = M.build_request()
    if not req then
        if not silent then api.ui.toast(_("Nothing new to summarize yet."), 2) end
        return false
    end
    local cfg = M.cfg()
    local path = api.chat.path()
    M.busy = true
    if not silent then api.ui.toast(_("Summarizing…"), 1) end
    local started, err = api.request(req.messages, { max_tokens = req.max_tokens },
        function(content, request_err)
            M.busy = false
            local text = type(content) == "string"
                and (content:match("^%s*(.-)%s*$") or "") or ""
            if text == "" then
                if not silent then
                    api.ui.toast(_("API Error: ") .. tostring(request_err
                        or _("Unknown error")), 5)
                end
                return
            end
            local rec = M.record(path)
            if not rec or rec.paused then return end
            M._save(path, Memory.record_new(rec, text, req.last_index))
            if api.chat.path() == path then api.chat.refresh() end
        end)
    if started == false then
        M.busy = false
        if not silent then
            api.ui.toast(tostring(err or _("No API connection configured.")), 4)
        end
        return false
    end
    return true
end

-- Automatic update (ST trigger): after a reply lands.
function M.maybe_update()
    local api = M.api
    if not api or M.busy then return end
    local cfg = M.cfg()
    if not cfg.enabled then return end
    if cfg.interval <= 0 and cfg.force_words <= 0 then return end
    local rec = M.record()
    if not rec or rec.paused then return end
    if not Memory.should_update(api.chat.messages(), rec, cfg) then return end
    M.summarize(true)
end

-- === Hooks ================================================================

function M.init(api)
    M.api = api
end

function M.disabled()
    M.busy = false
end

function M.prompt_context(ctx)
    local api = M.api
    if not api then return end
    local cfg = M.cfg()
    if not cfg.enabled then return end
    local rec = M.record()
    -- Raw summary for the {{summary}} / {{memory}} macros (works even when
    -- the injection position is "none": the user asked for it in a prompt).
    if rec.text ~= "" then api.prompt.add_macro("summary", rec.text) end
    local text = Memory.format_injection(rec.text, cfg)
    if not text then return end
    if cfg.position == "none" then return end
    api.prompt.add_block{
        text = text,
        position = cfg.position == "prompt" and "prompt" or "depth",
        depth = cfg.depth,
        role = cfg.role,
    }
end

function M.after_reply(info)
    if type(info) ~= "table" then return end
    if info.path and info.path ~= M.api.chat.path() then return end
    M.maybe_update()
end

function M.chat_actions()
    return {
        {
            label = _("Memory"),
            icon = "bookmark",
            on_tap = function()
                M.api.ui.navigate("chat_memory")
            end,
        },
    }
end

-- === Settings page =======================================================

local POSITION_LABELS = {
    prompt = _("In the prompt"),
    depth = _("At depth"),
    none = _("None"),
}
local POSITION_ORDER = { "prompt", "depth", "none" }
local ROLE_LABELS = { [0] = "system", [1] = "user", [2] = "assistant" }

local function number_row(api, text, current, key, min, max, step, subtext)
    return {
        text = text,
        subtext = subtext,
        value = function() return tostring(current) end,
        callback = function()
            api.ui.number{
                title = text,
                value = current,
                min = min,
                max = max,
                step = step,
                callback = function(value) M.set(key, value) end,
            }
        end,
    }
end

function M.page_rows(api, opts)
    local cfg = M.cfg()
    local has_chat = api.chat.path() ~= nil
    local rec = has_chat and M.record() or { text = "", at = 0, history = {} }
    local word_count = Memory.words(rec.text)

    local rows = { { section = true, text = _("Summary") } }
    if has_chat then
        rows[#rows + 1] = {
            text = _("Connection"),
            icon = "plug",
            value = function()
                local conn = api.chat.connection()
                if not conn then return _("None") end
                local preset = api.chat.preset() or {}
                local model = preset.model_id or conn.model_id or "?"
                return tostring(conn.name or "?") .. " (" .. tostring(model) .. ")"
            end,
            callback = function() api.chat.choose_connection() end,
        }
        rows[#rows + 1] = {
            text = _("Current summary"),
            subtext = rec.text ~= ""
                and (tostring(word_count) .. " / " .. tostring(cfg.words)
                    .. (rec.updated_at and
                        (" · " .. os.date("%d/%m %H:%M", rec.updated_at)) or ""))
                or _("Empty"),
            callback = function()
                api.ui.input(_("Summary"), rec.text or "",
                    _("Edit the summary by hand"), _("Save"),
                    function(text) M.set_text(text) end, true)
            end,
        }
        rows[#rows + 1] = {
            text = _("Summarize now"),
            icon = "bookmark",
            enabled = not M.busy,
            callback = function() M.summarize(false) end,
        }
        rows[#rows + 1] = {
            text = _("Restore previous"),
            icon = "refresh",
            enabled = #(rec.history or {}) > 0,
            callback = function() M.restore() end,
        }
        rows[#rows + 1] = {
            text = _("Clear summary"),
            icon = "trash",
            enabled = rec.text ~= "",
            callback = function()
                api.ui.confirm{
                    title = _("Clear summary"),
                    text = _("The summary is removed from this chat."),
                    ok_label = _("Clear"),
                    on_ok = function() M.clear() end,
                }
            end,
        }
    else
        rows[#rows + 1] = {
            text = _("Open a chat to edit its summary"),
            subtext = _("The options below are the defaults for every chat"),
        }
    end
    rows[#rows + 1] = { section = true, text = _("Automatic") }
    rows[#rows + 1] = {
        text = _("Enabled"),
        toggle = true,
        value = function() return cfg.enabled end,
        callback = function() M.set("enabled", not cfg.enabled) end,
    }
    if has_chat then
        rows[#rows + 1] = {
            text = _("Paused"),
            toggle = true,
            value = function() return rec.paused == true end,
            callback = function() M.set_paused(not rec.paused) end,
        }
    end
    rows[#rows + 1] = number_row(api, _("Summarize every N messages"),
        cfg.interval, "interval", 0, 100, 1, _("0 = off"))
    rows[#rows + 1] = number_row(api, _("Summarize after N words"),
        cfg.force_words, "force_words", 0, 20000, 50, _("0 = off"))
    rows[#rows + 1] = { section = true, text = _("Where") }
    rows[#rows + 1] = {
        text = _("Where"),
        value = function() return POSITION_LABELS[cfg.position] end,
        callback = function()
            local actions = {}
            for index = 1, #POSITION_ORDER do
                local value = POSITION_ORDER[index]
                actions[index] = {
                    label = POSITION_LABELS[value],
                    checked = cfg.position == value,
                    on_tap = function() M.set("position", value) end,
                }
            end
            api.ui.sheet({ title = _("Where"), actions = actions })
        end,
    }
    if cfg.position == "depth" then
        rows[#rows + 1] = number_row(api, _("Depth"), cfg.depth, "depth", 0, 20, 1)
        rows[#rows + 1] = {
            text = _("Role"),
            value = function() return ROLE_LABELS[cfg.role] or "system" end,
            callback = function()
                local actions = {}
                for role = 0, 2 do
                    local value = role
                    actions[#actions + 1] = {
                        label = ROLE_LABELS[value],
                        checked = cfg.role == value,
                        on_tap = function() M.set("role", value) end,
                    }
                end
                api.ui.sheet({ title = _("Role"), actions = actions })
            end,
        }
    end
    rows[#rows + 1] = { section = true, text = _("Insertion") }
    rows[#rows + 1] = number_row(api, _("Target length"), cfg.words, "words",
        50, 2000, 50, _("Words in the summary"))
    rows[#rows + 1] = {
        text = _("Template"),
        value = function() return cfg.template end,
        callback = function()
            api.ui.input(_("Template"), cfg.template, "", _("Save"),
                function(text) M.set("template", tostring(text or "")) end, true)
        end,
    }
    rows[#rows + 1] = {
        text = _("Summary prompt"),
        subtext = _("The instruction sent to the model"),
        callback = function()
            api.ui.input(_("Summary prompt"), cfg.prompt, "", _("Save"),
                function(text) M.set("prompt", tostring(text or "")) end, true)
        end,
    }
    rows[#rows + 1] = {
        text = _("Restore default prompt"),
        icon = "refresh",
        callback = function()
            api.ui.confirm{
                title = _("Restore default prompt"),
                text = _("The summary prompt goes back to the default text."),
                ok_label = _("Restore"),
                on_ok = function() M.set("prompt", Memory.DEFAULT_PROMPT) end,
            }
        end,
    }
    return rows
end

return M
