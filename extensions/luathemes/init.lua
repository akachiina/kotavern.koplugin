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
end
