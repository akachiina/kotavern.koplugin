-- Experimental API v3 examples. Positions are in canvas design units.
local function N_(msgid) return msgid end

return function(api)
    local _ = api.t
    -- Declarative layouts: data only, compiled to the same recorder.
    api.themes.register{
        id = "irc", name = N_("IRC"), translate_name = true,
        -- A look of its own: dark terminal colors, timestamps on.
        list = { look = { style = "flat", show_timestamps = true, show_avatars = false,
            colors = { surface = "#101010", text = "#d8d8d8", ai_panel = "#101010",
                user_panel = "#101010", border = "#505050", italics = "#d8d8d8" } },
            grid = {
            gap = 6, pad = 0,
            cols = { "auto", "auto", "1fr" },
            areas = { { "time", "speaker", "body" } },
            when = { { max_w = 320, cols = { "1fr" },
                areas = { { "speaker" }, { "body" } } } },
        } },
    }

    -- Overlap needs arithmetic, so this one stays a Lua callback: the portrait
    -- straddles the frame, on opposite sides per role.
    api.themes.register{
        id = "messenger", name = N_("Messenger"), translate_name = true,
        list = { look = { style = "bubbles", show_avatars = true, show_timestamps = true,
            colors = { surface = "#e4e9f0", text = "#111111", border = "#222222" } },
            message = function(m)
            if m.w < 210 then return m.body(0, 4, m.w) + 8 end
            local w = math.floor(m.w * 0.82)
            local inset = m.show_avatars and 20 or 0
            local x = m.is_user and m.w - w - inset or inset
            local inner = w - 24
            local header = math.max(40, m.label_h + 10)
            local h = m.measure_body(inner)
            m.frame(x, 4, w, header + h + 12, "ink")
            -- The portrait straddles the frame, on opposite sides per role.
            m.avatar(m.is_user and x + w - 20 or 0, 0, 40)
            local left = x + (m.show_avatars and not m.is_user and 28 or 12)
            local clock = m.time and w >= 240 and 72 or 0
            m.speaker(left, 10, w - 40 - clock)
            if clock > 0 then m.timestamp(left + w - 40 - clock, 10, clock) end
            m.body(x + 12, 4 + header, inner)
            return 4 + header + h + 12
        end },
    }

    -- Diário: the chat as a campaign log. A margin column (time, entry number),
    -- a bar on the user's entries, the narrator as a centred ornament.
    api.themes.register{
        id = "diario", name = N_("Journal"), translate_name = true,
        list = { look = { style = "flat", show_avatars = false, show_timestamps = true,
            colors = { surface = "#f4efe3", text = "#2b2418", ai_panel = "#f4efe3", user_panel = "#f4efe3",
                border = "#8a7f66", italics = "#5a4e38" } },
            shell = function(s)
                local rows = s.landscape and { 28, "1fr", 72 } or { 34, "1fr", 72 }
                return { cols = { "1fr" }, rows = rows,
                    areas = { { "." }, { "messages" }, { "composer" } },
                    decor = {
                        { kind = "text", text = (s.name or ""):upper(), x = 0, y = 6, w = s.w,
                            role = "small", align = "center", color = "ink" },
                        { kind = "rect", x = 0, y = rows[1] - 2, w = s.w, h = 2, color = "ink" },
                    } }
            end,
            message = function(m)
                if m.role == "system" then
                    local h = m.text("\194\183  \194\183  \194\183", 0, 8, m.w, "small", "center")
                    return 8 + h + m.body(12, 8 + h, m.w - 24) + 8
                end
                if m.w < 220 then return m.body(0, 4, m.w) + 8 end
                local margin = 54
                local x = margin + 8
                local inner = m.w - x - 4
                local head = m.label_h + 4
                local h = m.measure_body(inner)
                if m.time then m.timestamp(0, 6, margin) end
                m.text(string.format("n\194\186 %d", m.index), 0, 6 + m.label_h, margin, "tiny")
                if m.is_user then m.rect(margin + 2, 4, 3, head + h + 4, "ink") end
                m.speaker(x, 4, inner)
                m.body(x, 4 + head, inner)
                m.rect(0, 4 + head + h + 6, m.w, 1, "soft")
                return 4 + head + h + 10
            end },
    }

    -- Roteiro: the screenplay sheet. The speaker in capitals, centred over a
    -- narrow column of dialogue, a line number in the margin. The grid cannot
    -- uppercase, so the name is a Lua concern on top of the same recorder.
    api.themes.register{
        id = "roteiro", name = N_("Screenplay"), translate_name = true,
        list = { look = { style = "flat", show_avatars = false, show_timestamps = false,
            colors = { surface = "#fbfaf6", text = "#111111", ai_panel = "#fbfaf6", user_panel = "#fbfaf6",
                border = "#999999", italics = "#333333" } },
            shell = { cols = { "1fr" }, rows = { 30, "1fr", 72 },
                areas = { { "." }, { "messages" }, { "composer" } },
                decor = { { kind = "rect", x = 0, y = 28, w = "100%", h = 1, color = "ink" } } },
            message = function(m)
                if m.w < 220 then return m.body(0, 4, m.w) + 8 end
                local col = math.floor(m.w * 0.64)
                local x = math.floor((m.w - col) / 2)
                local y = 8
                m.text(tostring(m.index), 0, y, 36, "tiny", "right")
                if m.role ~= "system" then
                    y = y + m.text((m.name or ""):upper(), x, y, col, "small", "center", nil, true)
                end
                local h = m.measure_body(col)
                m.body(x, y, col)
                return y + h + 10
            end },
    }

    api.themes.register{
        id = "manuscript", name = N_("Manuscript"), translate_name = true,
        book = {
            bar = (function()
                local bar = api.themes.defaults("bar")
                bar.collapsed_height = 0 -- Restore from the native reader menu.
                return bar
            end)(),
            css = [[
                .manuscript { margin-top: 1em; }
                .byline { text-align: center; font-weight: bold; }
                .dialogue { margin-left: 1.5em; font-style: italic; }
            ]],
            -- Data only: placeholders for what the host prepared.
            template = '<div class="manuscript"><p class="byline">&#10087; {speaker}</p>{body}</div>',
            user_template = '<div class="dialogue">{body}</div>',
        },
    }

    local function esc(text)
        return (tostring(text):gsub("[&<>\"]", { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&quot;" }))
    end
    -- Book concepts that validate the API's Book half (each one a different door).
    -- Romance: the document itself. A cover and a separator written as HTML on
    -- top of a look of its own; the bar and the panel stay the host's.
    api.themes.register{
        id = "romance", name = N_("Romance"), translate_name = true,
        book = {
            look = { cover_model = "page", cover_title = "character", cover_image = "character",
                cover_ornament = "ornament", message_title = "speaker_time", separator = "none",
                drop_cap = true, paragraph_spacing = "airy", user_style = "panel", page_break = false },
            css = [[
                .rom-cover { text-align: center; margin: 3em 1em 0; padding: 1.5em .5em; border: 3px double black; }
                .rom-orn { font-size: 1.4em; margin: .5em 0; }
                .rom-title { font-size: 1.8em; font-weight: bold; }
                .rom-sub { font-style: italic; margin-top: .6em; }
                .rom-sep { text-align: center; margin: 1.2em 0; page-break-after: avoid; }
                .rom-chap { text-align: center; font-variant: small-caps; margin: 1.5em 0 .3em; page-break-after: avoid; }
            ]],
            cover = function(c)
                local html = { '<div class="rom-cover"><p class="rom-title">', esc(c.title or ""), '</p><p class="rom-orn">&#10087;</p>' }
                local who = {}
                if c.character then who[#who + 1] = esc(c.character) end
                if c.persona then who[#who + 1] = esc(c.persona) end
                if #who > 0 then html[#html + 1] = '<p class="rom-sub">' .. table.concat(who, " &amp; ") .. "</p>" end
                html[#html + 1] = "</div>"
                return table.concat(html)
            end,
            -- A new chapter when the speaker changes, a quiet mark otherwise.
            separator = function(m)
                local gap = (tonumber(m.date) or 0) - (tonumber(m.prev and m.prev.date) or 0)
                if m.prev and gap > 3600 then
                    return '<p class="rom-sep">&#8258;</p>'
                end
                if m.prev and m.prev.role ~= m.role then
                    return '<p class="rom-chap">' .. esc(m.speaker or "") .. "</p>"
                end
                return '<p class="rom-sep">&#8226; &#8226; &#8226;</p>'
            end,
        },
    }

    -- Teatro: the controls as stage directions, written as data only.
    api.themes.register{
        id = "teatro", name = N_("Theatre"), translate_name = true,
        book = {
            look = { cover_model = "minimal", message_title = "speaker", separator = "none", user_style = "plain", page_break = false },
            css = [[
                .tt-line { width: 100%; margin: .3em 0; border-collapse: collapse; }
                .tt-name { width: 22%; text-align: right; font-variant: small-caps; vertical-align: top; padding-right: .6em; border-right: 1px solid black; }
                .tt-say { padding-left: .6em; }
                .tt-act { page-break-after: avoid; text-align: center; font-weight: bold; letter-spacing: .15em; margin: 1.6em 0 .6em; }
            ]],
            -- One row per line of dialogue: speaker | speech.
            message = function(m)
                return '<table class="tt-line"><tr><td class="tt-name">' .. m.speaker_html
                    .. '</td><td class="tt-say">' .. m.body_html .. "</td></tr></table>"
            end,
            -- A new act when the day changes.
            separator = function(m)
                local a, b = tonumber(m.date), tonumber(m.prev and m.prev.date)
                if a and b and os.date("%Y-%m-%d", a) ~= os.date("%Y-%m-%d", b) then
                    return '<p class="tt-act">' .. esc(_("ACT")) .. " &#8212; " .. os.date("%Y-%m-%d", a) .. "</p>"
                end
                return ""
            end,
            -- Start from the host's own bar and change only what the play needs.
            bar = (function()
                local bar = api.themes.defaults("bar")
                bar.height = 76
                bar.decor = { { kind = "rect", x = 0, y = 0, w = "100%", h = 2, color = "ink" } }
                bar.style.status_left = { role = "tiny", inset = 12 }
                bar.style.status_right = { role = "tiny", inset = 12 }
                bar.style.write = { bold = true, edge = "frame" }
                bar.style.previous, bar.style.next = { label = "(‹)" }, { label = "(›)" }
                bar.style.another, bar.style["continue"], bar.style.menu = {}, {}, {}
                local draw = api.themes.surface("bar", bar)
                local lang
                return { height = bar.height, collapsed_height = 28,
                    collapsed = {
                        cols = { "1fr", "20%", "1fr" }, rows = { "1fr" },
                        areas = { { ".", "bar_toggle", "." } },
                        style = { bar_toggle = { edge = "frame", role = "tiny" } },
                    }, draw = function(ctx)
                    local current = api.language()
                    if current ~= lang then
                        lang = current
                        bar.style.write.label = "(" .. _("Write") .. ")"
                        bar.style.another.label = "(" .. _("Another") .. ")"
                        bar.style["continue"].label = "(" .. _("Continue") .. ")"
                        bar.style.menu.label = "(" .. _("Menu") .. ")"
                    end
                    draw(ctx)
                end }
            end)(),
            -- The curtain: an inverted panel, the preview in the dark.
            hud = (function()
                local hud = api.themes.defaults("hud")
                hud.height, hud.rows = 104, { 28, "1fr", 34 }
                hud.pad, hud.gap = 0, 0
                hud.decor = { { kind = "rect", x = 0, y = 0, w = "100%", h = "100%", color = "ink" } }
                hud.style = {
                    -- Live text paints on its own ground: say it is dark.
                    status = { fill = "ink", role = "tiny", bold = true, color = "paper", inset = 10 },
                    preview = { fill = "ink", role = "tiny", color = "paper", inset = 10 },
                    stop = { fill = "paper", color = "ink", role = "tiny", bold = true, edge = "frame" },
                    expand = { fill = "paper", color = "ink", role = "tiny", edge = "frame" },
                }
                return hud
            end)(),
        },
    }

    -- Dossiê: the Lua door for the parts. A status strip with what the host
    -- knows (model, tokens) and what an extension knows (the Memory summary).
    local memory_line, memory_at, memory_path, memory_service, memory_revision
    local function memory_text(count)
        local memory = api.services.require("memory", 1)
        local path = api.chat.path()
        local revision = memory and memory.revision and memory.revision()
        -- Reading Memory may copy the history. Cache by conversation and
        -- summary revision as well as message count, never just the count.
        if memory_at ~= count or memory_path ~= path or memory_service ~= memory
            or memory_revision ~= revision then
            memory_at, memory_path, memory_service, memory_revision = count, path, memory, revision
            local summary = memory and memory.summary()
            memory_line = summary and summary ~= "" and summary:gsub("%s+", " "):sub(1, 90) or nil
        end
        return memory_line
    end
    api.themes.register{
        id = "dossie", name = N_("Dossier"), translate_name = true,
        book = {
            look = { cover_model = "minimal", message_title = "number", separator = "none", user_style = "panel", page_break = false },
            css = [[
                .ds-file { width: 100%; border-collapse: collapse; margin: 1em 0; }
                .ds-file td { border: 1px solid black; padding: .25em .5em; }
                .ds-key { width: 28%; font-variant: small-caps; }
                .ds-day { page-break-after: avoid; text-align: center; border-top: 1px solid black; border-bottom: 1px solid black; margin: 1em 0; font-variant: small-caps; }
            ]],
            -- A record: number, speaker, text, and the send time as a footnote the
            -- reader can open in place (the theme writes its own notes).
            message = function(m)
                local note = os.date("%Y-%m-%d %H:%M", tonumber(m.date) or 0)
                return '<div class="ds-rec"><p class="ds-head">#' .. m.index .. " " .. m.speaker_html
                    .. '<a epub:type="noteref" href="#ds-fn' .. m.index .. '">*</a></p>' .. m.body_html
                    .. '<aside epub:type="footnote" id="ds-fn' .. m.index .. '">' .. esc(note) .. "</aside></div>"
            end,
            -- The campaign file before the records: what the host knows (title,
            -- count) and what the Memory extension knows.
            cover = function(c)
                local rows = { { _("File"), c.title }, { _("Records"), tostring(c.count or 0) } }
                local memory = api.services.require("memory", 1)
                local summary = memory and memory.summary()
                if summary and summary ~= "" then rows[#rows + 1] = { _("Memory"), summary } end
                local html = { '<table class="ds-file">' }
                for _i, row in ipairs(rows) do
                    html[#html + 1] = '<tr><td class="ds-key">' .. esc(row[1]) .. "</td><td>" .. esc(row[2] or "") .. "</td></tr>"
                end
                html[#html + 1] = "</table>"
                return table.concat(html)
            end,
            separator = function(m)
                local a, b = tonumber(m.date), tonumber(m.prev and m.prev.date)
                if a and b and os.date("%Y-%m-%d", a) ~= os.date("%Y-%m-%d", b) then
                    return '<p class="ds-day">' .. os.date("%Y-%m-%d", a) .. "</p>"
                end
                return ""
            end,
            bar = { height = 108, collapsed_height = 28, draw = function(b)
                b.rect(0, 0, b.w, 2, "ink")
                if b.collapsed then
                    b.slot("bar_toggle", 0, 0, b.w, b.h, { role = "tiny", align = "right", inset = 16 })
                    return
                end
                b.slot("bar_toggle", b.w - 54, 0, 54, 44, { role = "small", edge = "left" })
                local f = b.facts or {}
                local line = {}
                if f.model then line[#line + 1] = f.model end
                if f.tokens then line[#line + 1] = f.tokens .. " tok" end
                line[#line + 1] = b.page .. "/" .. b.pages
                b.text(table.concat(line, "  ·  "), 10, 6, b.w - 70, "tiny", "left")
                local note = memory_text(f.messages or 0)
                b.text(note and ("M: " .. note) or "M: —", 10, 28, b.w - 70, "tiny", "left", "muted")
                local y, h = 54, b.h - 54
                local names = { "write", "previous", "another", "next", "continue", "menu" }
                local w = math.floor(b.w / #names)
                for k, id in ipairs(names) do
                    local x = (k - 1) * w
                    b.slot(id, x, y, k == #names and b.w - x or w, h,
                        { edge = k > 1 and "left" or nil, role = "tiny", bold = id == "write",
                            fill = id == "write" and "ink" or nil, color = id == "write" and "paper" or nil })
                end
            end },
            hud = { height = 110, draw = function(b)
                b.frame(0, 0, b.w, b.h, "ink")
                b.slot("status", 8, 4, b.w - 16, 20, { role = "tiny", bold = true })
                b.rect(0, 26, b.w, 1, "ink")
                b.slot("preview", 8, 30, b.w - 16, b.h - 66, { role = "tiny" })
                b.slot("stop", 0, b.h - 34, math.floor(b.w / 2), 34, { edge = "top", role = "tiny", bold = true })
                b.slot("expand", math.floor(b.w / 2), b.h - 34, b.w - math.floor(b.w / 2), 34,
                    { edge = "left", role = "tiny" })
            end },
        },
    }
end
