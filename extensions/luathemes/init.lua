-- Experimental API v3 examples. Positions are in canvas design units.
return function(api)
    local _ = api.t
    -- Declarative layouts: data only, compiled to the same recorder.
    api.themes.register{
        id = "irc", name = _("IRC"),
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

    api.themes.register{
        id = "minimal", name = _("Minimal"),
        list = { look = { style = "flat", show_avatars = false, show_timestamps = false },
            grid = { pad = 4, cols = { "1fr" }, areas = { { "body" } } } },
    }

    -- Overlap needs arithmetic, so this one stays a Lua callback: the portrait
    -- straddles the frame, on opposite sides per role.
    api.themes.register{
        id = "messenger", name = _("Messenger"),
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

    -- A grid plus logic: the same callback shape, with the Memory summary
    -- added below the last turn (a Lua-only concern, so not part of the grid).
    local journal = api.themes.grid{
        pad = 6, gap = 4, frame = true,
        cols = { "1fr" }, areas = { { "speaker" }, { "body" } },
        role = { user = { width = "88%", align = "right" } },
    }
    api.themes.register{
        id = "journal", name = _("RPG Journal"),
        list = { look = { style = "flat", show_avatars = false,
            colors = { surface = "#f1e8d0", text = "#3b2f1e", border = "#7a6a4a", ai_panel = "#f1e8d0", user_panel = "#f1e8d0", italics = "#5a4630" } },
            message = function(m)
            local y = journal(m)
            -- Reading Memory may copy the history. Ask once at the tail,
            -- never per turn or on every streamed token.
            if m.is_last and not m.is_streaming then
                local memory = api.services.require("memory", 1)
                local summary = memory and memory.summary()
                if summary and summary ~= "" then
                    y = y + 12
                    local top = y
                    y = y + 6 + m.text(_("Memory"), 8, y + 6, m.w - 16, "small", "center")
                    y = y + m.text(summary:gsub("%s+", " "), 8, y, m.w - 16, "small") + 8
                    m.frame(0, top, m.w, y - top, "ink")
                end
            end
            return y + 6
        end },
    }

    -- Page shells: the theme only says where the regions go. Messages stay
    -- native; the host keeps the composer (or a floating write button when
    -- the shell has none), so writing is always reachable.
    api.themes.register{
        id = "portrait", name = _("Portrait"),
        list = { look = { style = "flat", show_avatars = false,
            colors = { surface = "#1b2230", text = "#e8ecf4", ai_panel = "#1b2230", user_panel = "#1b2230", border = "#55607a", italics = "#c9d2e6" } },
            shell = {
            cols = { "1fr" }, rows = { 90, "1fr", 72 },
            areas = { { "portrait" }, { "messages" }, { "composer" } },
            when = { { landscape = true, cols = { "32%", "1fr" }, rows = { "1fr", 72 },
                areas = { { "portrait", "messages" }, { "portrait", "composer" } } } },
        } },
    }
    api.themes.register{
        id = "floating", name = _("Floating write"),
        list = { look = { style = "flat", show_avatars = false,
            colors = { surface = "#f6f1e7", text = "#222222", ai_panel = "#f6f1e7", user_panel = "#f6f1e7", border = "#8a8270" } },
            shell = { cols = { "1fr" }, rows = { "1fr" }, areas = { { "messages" } } } },
    }

    -- Scrapbook: arithmetic on the turn index (a zigzag), a filled plate behind
    -- the speaker, a frame and a tape image that overlaps the frame's edge.
    -- Exercises m.index, m.rect, m.image, m.frame and the per-turn recording.
    api.themes.register{
        id = "scrapbook", name = _("Scrapbook"),
        list = { look = { style = "flat", show_avatars = false, show_timestamps = true,
            colors = { surface = "#efe6d2", text = "#2f2a22", ai_panel = "#efe6d2",
                user_panel = "#efe6d2", border = "#8c7f66" } },
            message = function(m)
                if m.w < 200 then return m.body(0, 4, m.w) + 8 end
                local inset = (m.index % 2 == 0) and 22 or 0
                local w, x = m.w - 22, inset
                local head = m.label_h + 8
                local inner = w - 20
                local y = 14
                m.rect(x, y, w, head, "soft")
                m.speaker(x + 10, y + 4, inner - 56)
                if m.time then m.timestamp(x + w - 66, y + 4, 56) end
                local h = m.measure_body(inner)
                m.frame(x, y, w, head + h + 14, "ink")
                m.body(x + 10, y + head + 6, inner)
                m.image("assets/tape.png", x + (m.is_user and 6 or w - 42), 0, 36, 18)
                return y + head + h + 14 + 8
            end },
    }

    -- Dreamscape: the page is recomposed by a Lua function (a table the host
    -- validates), with a caption band, a portrait region that is the scene
    -- and no composer, so the host draws its floating write button.
    api.themes.register{
        id = "dreamscape", name = _("Dreamscape"),
        list = { look = { style = "flat", show_avatars = false,
            colors = { surface = "#14161f", text = "#eceff6", ai_panel = "#14161f",
                user_panel = "#14161f", border = "#6a7390", italics = "#b9c2dd" } },
            shell = function(s)
                if s.landscape then
                    return { cols = { "40%", "1fr" }, rows = { "1fr" },
                        areas = { { "portrait", "messages" } },
                        decor = { { kind = "rect", x = 0, y = 0, w = 6, h = s.h, color = "#6a7390" } } }
                end
                local band = math.floor(s.h * 0.44)
                return { cols = { "1fr" }, rows = { "44%", 30, "1fr" },
                    areas = { { "portrait" }, { "." }, { "messages" } },
                    decor = {
                        { kind = "rect", x = 0, y = band, w = s.w, h = 30, color = "#6a7390" },
                        { kind = "text", text = s.name, x = 0, y = band + 5, w = s.w,
                            role = "small", align = "center", color = "paper" },
                    } }
            end },
    }

    api.themes.register{
        id = "manuscript", name = _("Manuscript"),
        book = {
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
        id = "romance", name = _("Romance"),
        book = {
            look = { cover_model = "page", cover_title = "character", cover_image = "character",
                cover_ornament = "ornament", message_title = "speaker_time", separator = "none",
                drop_cap = true, paragraph_spacing = "airy", user_style = "panel" },
            css = [[
                .rom-cover { text-align: center; margin-top: 3em; }
                .rom-title { font-size: 1.8em; font-weight: bold; }
                .rom-sub { font-style: italic; margin-top: .6em; }
                .rom-sep { text-align: center; margin: 1.2em 0; }
                .rom-chap { text-align: center; font-variant: small-caps; margin: 1.5em 0 .3em; }
            ]],
            cover = function(c)
                local html = { '<div class="rom-cover"><p class="rom-title">', esc(c.title or ""), "</p>" }
                local who = {}
                if c.character then who[#who + 1] = esc(c.character) end
                if c.persona then who[#who + 1] = esc(c.persona) end
                if #who > 0 then html[#html + 1] = '<p class="rom-sub">' .. table.concat(who, " &amp; ") .. "</p>" end
                html[#html + 1] = "</div>"
                return table.concat(html)
            end,
            -- A new chapter when the speaker changes, a quiet mark otherwise.
            separator = function(m)
                if m.prev and m.prev.role ~= m.role then
                    return '<p class="rom-chap">' .. esc(m.speaker or "") .. "</p>"
                end
                return '<p class="rom-sep">&#8226; &#8226; &#8226;</p>'
            end,
        },
    }

    -- Teatro: the controls as stage directions, written as data only.
    api.themes.register{
        id = "teatro", name = _("Theatre"),
        book = {
            look = { cover_model = "minimal", message_title = "speaker", separator = "none", user_style = "plain" },
            -- Start from the host's own bar and change only what the play needs.
            bar = (function()
                local bar = api.themes.defaults("bar")
                bar.height = 76
                bar.decor = { { kind = "rect", x = 0, y = 0, w = "100%", h = 2, color = "ink" } }
                bar.style.status_left = { role = "tiny", inset = 12 }
                bar.style.status_right = { role = "tiny", inset = 12 }
                bar.style.write = { label = "(" .. _("Write") .. ")", bold = true, edge = "frame" }
                bar.style.previous, bar.style.next = { label = "(‹)" }, { label = "(›)" }
                bar.style.another = { label = "(" .. _("Another") .. ")" }
                bar.style.continue = { label = "(" .. _("Continue") .. ")" }
                bar.style.menu = { label = "(" .. _("Menu") .. ")" }
                return bar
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
    local memory_line, memory_at
    local function memory_text(count)
        -- Reading Memory may copy the history: once per message count, never per paint.
        if memory_at ~= count then
            memory_at = count
            local memory = api.services.require("memory", 1)
            local summary = memory and memory.summary()
            memory_line = summary and summary ~= "" and summary:gsub("%s+", " "):sub(1, 90) or nil
        end
        return memory_line
    end
    api.themes.register{
        id = "dossie", name = _("Dossier"),
        book = {
            look = { cover_model = "minimal", message_title = "number", separator = "none", user_style = "panel" },
            bar = { height = 108, draw = function(b)
                b.rect(0, 0, b.w, 2, "ink")
                local f = b.facts or {}
                local line = {}
                if f.model then line[#line + 1] = f.model end
                if f.tokens then line[#line + 1] = f.tokens .. " tok" end
                line[#line + 1] = b.page .. "/" .. b.pages
                b.text(table.concat(line, "  ·  "), 10, 6, b.w - 20, "tiny", "left")
                local note = memory_text(f.messages or 0)
                b.text(note and ("M: " .. note) or "M: —", 10, 28, b.w - 20, "tiny", "left", "muted")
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
