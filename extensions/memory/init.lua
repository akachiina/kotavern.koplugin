-- Memory — bundled extension (the first consumer of the extension API).
--
-- One rolling summary per chat, stored in the chat header
-- (chat_metadata.memory), refreshed in the background and injected into the
-- prompt. The policy (triggers, input, template) lives next to this file in
-- policy.lua and is loaded through api.load: the extension is self-contained.
-- Everything that touches the app goes through `api` (docs/extension-api.md):
--   api.store     -> the global knobs
--   api.chat      -> open chat state, header record, persistence
--   api.hooks     -> "prompt.build" injects the summary
--   api.generate  -> background completion on the chat's own connection
--   api.screens   -> the Memory panel
--
-- Disabling the extension in Settings → Extensions removes the injection,
-- the automatic updates, the chat action and the panel, without touching the
-- summaries already stored in the chats.

local function N_(msgid) return msgid end

local Memory          -- policy.lua, loaded in init(api)

local M = {}

M.api = nil
M.busy = false
M.task = nil
M.DEFAULT_PROMPT = nil

-- === Settings =============================================================

function M.cfg()
    local api = M.api
    if not api or not Memory then return nil end
    return Memory.cfg({ extension_settings = { memory = api.store.all() } })
end

-- Small policy helpers the native book dialog needs: the reader cannot host
-- the extension's page, so it renders these same values natively.
function M.words(text)
    return Memory and Memory.words(text) or 0
end

function M.default_prompt()
    return Memory and Memory.DEFAULT_PROMPT or ""
end

function M.set(key, value)
    local api = M.api
    if not api then return end
    local cfg = M.cfg()
    if not cfg then return end
    cfg[key] = value
    -- Write the normalized table back so a bad value can never persist.
    local clean = Memory.cfg({ extension_settings = { memory = cfg } })
    api.store.set(key, clean[key])
    api.chat.refresh()
end

-- === Per-chat record ======================================================

function M.record(path)
    local api = M.api
    if not api or not Memory then return nil end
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
        local _ = M.api.t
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
    local _ = api.t
    local req = M.build_request()
    if not req then
        if not silent then api.ui.toast(_("Nothing new to summarize yet."), 2) end
        return false
    end
    local path = api.chat.path()
    M.busy = true
    M.task = nil
    if not silent then api.ui.toast(_("Summarizing…"), 1) end
    local function settled()
        M.busy = false
        M.task = nil
    end
    -- The request goes through the host's task queue: it survives the page
    -- closing, it can be cancelled, and unloading the extension drops it.
    local task, err = api.generate{
        name = "memory:summarize",
        messages = req.messages,
        opts = { max_tokens = req.max_tokens },
        on_done = function(content)
            settled()
            local text = type(content) == "string"
                and (content:match("^%s*(.-)%s*$") or "") or ""
            if text == "" then
                if not silent then
                    api.ui.toast(_("API Error: ") .. tostring(_("Unknown error")), 5)
                end
                return
            end
            local rec = M.record(path)
            if not rec or rec.paused then return end
            M._save(path, Memory.record_new(rec, text, req.last_index))
            if api.chat.path() == path then api.chat.refresh() end
        end,
        on_error = function(request_err)
            settled()
            if not silent then
                api.ui.toast(_("API Error: ") .. tostring(request_err
                    or _("Unknown error")), 5)
            end
        end,
        on_cancel = settled,
    }
    if not task then
        settled()
        if not silent then
            api.ui.toast(tostring(err or _("No API connection configured.")), 4)
        end
        return false
    end
    M.task = task
    return true
end

-- Stop the running summarization. A late answer is dropped by the host.
function M.cancel()
    local api = M.api
    if not api or not M.task then return false end
    local cancelled = api.cancel(M.task)
    if cancelled and api.ui and api.ui.reload then api.ui.reload() end
    return cancelled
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

-- The summary goes into the prompt where the user asked for it.
function M.build_prompt(_ctx, prompt)
    local cfg = M.cfg()
    if not cfg or not cfg.enabled or cfg.position == "none" then return end
    local rec = M.record()
    local text = rec and Memory.format_injection(rec.text, cfg)
    if not text then return end
    prompt.blocks[#prompt.blocks + 1] = {
        text = text,
        position = cfg.position == "prompt" and "prompt" or "depth",
        depth = cfg.depth,
        role = cfg.role,
    }
    return prompt
end

-- {{summary}}: the raw text, even when the injection position is "none".
function M.summary()
    local cfg = M.cfg()
    if not cfg or not cfg.enabled then return nil end
    local rec = M.record()
    if rec and rec.text ~= "" then return rec.text end
end

function M.after_reply(info)
    if info.status ~= "done" or info.kind == "impersonate" then return end
    if info.path and info.path ~= M.api.chat.path() then return end
    M.maybe_update()
end

-- === Settings page ========================================================

-- The page is a SPEC (ktui/ext_spec.lua): Memory says WHAT the screen has and
-- the host owns the layout, the hitboxes and the refresh. No canvas here.
-- The chat panel opens with params.chat; the Settings entry does not, so the
-- rows that act on a chat are not drawn there.

local ROLE_OPTIONS = {
    { label = "system", value = 0 },
    { label = "user", value = 1 },
    { label = "assistant", value = 2 },
}

local function number_row(text, key, min, max, step, subtext)
    return {
        kind = "number",
        text = text,
        subtext = subtext,
        get = function() return M.cfg()[key] end,
        set = function(value) M.set(key, value) end,
        min = min,
        max = max,
        step = step,
    }
end

function M.page(api, opts)
    local _ = api.t
    local cfg = M.cfg()
    -- The rows that act on a chat belong to the chat's Memory panel only: the
    -- Settings entry passes has_chat = false and sees the defaults alone.
    local has_chat = api.chat.path() ~= nil
        and opts ~= nil and opts.params ~= nil and opts.params.chat == true
    local rec = has_chat and M.record() or { text = "", at = 0, history = {} }
    local word_count = M.words(rec.text)

    local summary = {}
    if has_chat then
        summary[#summary + 1] = {
            kind = "action",
            text = _("Connection"),
            icon = "plug",
            -- It opens the connection picker even though it shows a value.
            chevron = true,
            value = function()
                local conn = api.chat.connection()
                if not conn then return _("None") end
                local preset = api.chat.preset() or {}
                local model = preset.model_id or conn.model_id or "?"
                return tostring(conn.name or "?") .. " (" .. tostring(model) .. ")"
            end,
            on_tap = function() api.chat.choose_connection() end,
        }
        summary[#summary + 1] = {
            kind = "action",
            text = _("Current summary"),
            subtext = rec.text ~= ""
                and (tostring(word_count) .. " / " .. tostring(cfg.words)
                    .. (rec.updated_at and
                        (" · " .. os.date("%d/%m %H:%M", rec.updated_at)) or ""))
                or _("Empty"),
            on_tap = function()
                api.ui.input(_("Summary"), rec.text or "",
                    _("Edit the summary by hand"), _("Save"),
                    function(text) M.set_text(text) end, true)
            end,
        }
        summary[#summary + 1] = {
            kind = "action",
            text = _("Summarize now"),
            icon = "bookmark",
            enabled = not M.busy,
            on_tap = function() M.summarize(false) end,
        }
        -- The task queue lets the user stop a slow summarization without
        -- waiting for the connection to time out.
        if M.busy and M.task then
            summary[#summary + 1] = {
                kind = "action",
                text = _("Cancel"),
                subtext = _("Summarizing…"),
                icon = "times",
                on_tap = function() M.cancel() end,
            }
        end
        summary[#summary + 1] = {
            kind = "action",
            text = _("Restore previous"),
            icon = "refresh",
            enabled = #(rec.history or {}) > 0,
            on_tap = function() M.restore() end,
        }
        summary[#summary + 1] = {
            kind = "action",
            text = _("Clear summary"),
            icon = "trash",
            enabled = rec.text ~= "",
            on_tap = function()
                api.ui.confirm{
                    title = _("Clear summary"),
                    text = _("The summary is removed from this chat."),
                    ok_label = _("Clear"),
                    on_ok = function() M.clear() end,
                }
            end,
        }
    else
        summary[#summary + 1] = {
            kind = "text",
            text = _("Open a chat to edit its summary"),
            subtext = _("The options below are the defaults for every chat"),
        }
    end

    local automatic = {
        {
            kind = "toggle",
            text = _("Enabled"),
            get = function() return M.cfg().enabled end,
            set = function(value) M.set("enabled", value) end,
        },
    }
    if has_chat then
        automatic[#automatic + 1] = {
            kind = "toggle",
            text = _("Paused"),
            get = function() return M.record().paused == true end,
            set = function(value) M.set_paused(value) end,
        }
    end
    automatic[#automatic + 1] = number_row(_("Summarize every N messages"),
        "interval", 0, 100, 1, _("0 = off"))
    automatic[#automatic + 1] = number_row(_("Summarize after N words"),
        "force_words", 0, 20000, 50, _("0 = off"))

    local where_rows = {
        {
            kind = "choice",
            text = _("Where"),
            get = function() return M.cfg().position end,
            set = function(value) M.set("position", value) end,
            options = {
                { label = _("In the prompt"), value = "prompt" },
                { label = _("At depth"), value = "depth" },
                { label = _("None"), value = "none" },
            },
        },
    }
    if cfg.position == "depth" then
        where_rows[#where_rows + 1] = number_row(_("Depth"), "depth", 0, 20, 1)
        where_rows[#where_rows + 1] = {
            kind = "choice",
            text = _("Role"),
            get = function() return M.cfg().role end,
            set = function(value) M.set("role", value) end,
            options = ROLE_OPTIONS,
        }
    end

    local insertion = {
        number_row(_("Target length"), "words", 50, 2000, 50,
            _("Words in the summary")),
        {
            kind = "edit",
            text = _("Template"),
            get = function() return M.cfg().template end,
            set = function(value) M.set("template", tostring(value or "")) end,
            multiline = true,
        },
        {
            kind = "edit",
            text = _("Summary prompt"),
            subtext = _("The instruction sent to the model"),
            get = function() return M.cfg().prompt end,
            set = function(value) M.set("prompt", tostring(value or "")) end,
            multiline = true,
        },
        {
            kind = "action",
            text = _("Restore default prompt"),
            icon = "refresh",
            on_tap = function()
                api.ui.confirm{
                    title = _("Restore default prompt"),
                    text = _("The summary prompt goes back to the default text."),
                    ok_label = _("Restore"),
                    on_ok = function() M.set("prompt", M.default_prompt()) end,
                }
            end,
        },
    }

    return {
        sections = {
            { text = _("Summary"), rows = summary },
            { text = _("Automatic"), rows = automatic },
            { text = _("Where"), rows = where_rows },
            { text = _("Insertion"), rows = insertion },
        },
    }
end

-- === Entry ================================================================

return function(api)
    M.api, M.busy, M.task = api, false, nil
    local policy, err = api.load("policy")
    if not policy then
        error("cannot load policy.lua: " .. tostring(err))
    end
    Memory = policy
    M.DEFAULT_PROMPT = policy.DEFAULT_PROMPT

    api.hooks.add("prompt.build", M.build_prompt)
    api.macros.add("summary", M.summary)
    api.events.on("generation.finished", M.after_reply)
    api.screens.register{
        id = "panel",
        title = N_("Memory"), translate_title = true,
        where = { "settings" },
        build = function(ctx)
            return api.ui.page(M.page(api, ctx))
        end,
    }
    api.actions.add{
        id = "open", label = N_("Memory"), translate_label = true, icon = "bookmark", section = "top", order = 10,
        where = { "chat_menu" },
        run = function() api.screens.open("panel", { chat = true }) end,
    }
    -- The reader cannot host a canvas page over itself: the book menu shows a
    -- native panel built from these functions.
    api.services.provide("memory", 1, M)

    return function()
        M.busy, M.task = false, nil
    end
end
