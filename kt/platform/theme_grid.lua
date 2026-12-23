-- Declarative message layout for themes: a small grid of named slots that
-- compiles to the SAME callback an extension could write by hand
-- (`function(m) return height end`), so data themes and Lua themes share one
-- recorder, one painter and one cache (ktui/theme_composer.lua).
--
-- Closed vocabulary, on purpose. The grid describes WHERE slots go; it has no
-- variables, expressions, loops or inheritance. Anything that needs logic is
-- a Lua callback. A new capability lands in the context `m` first and is
-- exposed here only when two real themes need it.
--
--   spec = {
--     pad = 8, gap = 6,                     design units
--     width = "82%", align = "right",       box inside the message width
--     cols = { 40, "1fr", "auto" },         number | "N%" | "auto" | "Nfr"
--     areas = { {"avatar","speaker","time"}, {"avatar","body","body"} },
--     frame = true,                         ink frame around the box
--     role = { user = { <overrides> } },    "user" | "assistant"
--     when = { { max_w = 360, <overrides> } }, first match wins
--   }
-- Slots: avatar, speaker, time, body. "." is an empty cell.
-- Overrides may replace pad, gap, width, align, cols, areas, frame.

local Grid = {}

local SLOTS = { avatar = true, speaker = true, time = true, body = true }
local KEYS = { "pad", "gap", "width", "align", "cols", "areas", "frame" }
local ALIGNS = { left = true, center = true, right = true }
local MAX_ROWS, MAX_COLS = 8, 6

local function size_of(value)
    if type(value) == "number" then
        return value >= 0 and value <= 4096 and { kind = "px", n = value } or nil
    end
    if type(value) ~= "string" then return nil end
    if value == "auto" then return { kind = "auto" } end
    local pct = value:match("^(%d+%.?%d*)%%$")
    if pct then return { kind = "pct", n = math.min(100, tonumber(pct)) } end
    local fr = value:match("^(%d*%.?%d*)fr$")
    if fr then return { kind = "fr", n = fr == "" and 1 or tonumber(fr) } end
    return nil
end

-- Returns an error string or nil. Specs are untrusted data.
local function check_layer(spec, label)
    if type(spec.cols) ~= "table" or #spec.cols < 1 or #spec.cols > MAX_COLS then
        return label .. ": cols needs 1.." .. MAX_COLS .. " entries"
    end
    for i = 1, #spec.cols do
        if not size_of(spec.cols[i]) then return label .. ": bad column " .. i end
    end
    if type(spec.areas) ~= "table" or #spec.areas < 1 or #spec.areas > MAX_ROWS then
        return label .. ": areas needs 1.." .. MAX_ROWS .. " rows"
    end
    local seen = {}
    for r = 1, #spec.areas do
        local row = spec.areas[r]
        if type(row) ~= "table" or #row ~= #spec.cols then
            return label .. ": row " .. r .. " must have one name per column"
        end
        for c = 1, #row do
            local name = row[c]
            if name ~= "." and not SLOTS[name] then
                return label .. ": unknown slot " .. tostring(name)
            end
            if name ~= "." then
                local s = seen[name]
                if not s then
                    seen[name] = { r1 = r, r2 = r, c1 = c, c2 = c, n = 1 }
                else
                    s.r1, s.r2 = math.min(s.r1, r), math.max(s.r2, r)
                    s.c1, s.c2 = math.min(s.c1, c), math.max(s.c2, c)
                    s.n = s.n + 1
                end
            end
        end
    end
    for name, s in pairs(seen) do
        if (s.r2 - s.r1 + 1) * (s.c2 - s.c1 + 1) ~= s.n then
            return label .. ": slot " .. name .. " must be a rectangle"
        end
    end
    if not seen.body then return label .. ": a body slot is required" end
    if spec.align ~= nil and not ALIGNS[spec.align] then return label .. ": bad align" end
    if spec.width ~= nil and not size_of(spec.width) then return label .. ": bad width" end
    return nil
end

local function merged(base, over)
    local out = {}
    for i = 1, #KEYS do out[KEYS[i]] = base[KEYS[i]] end
    for i = 1, #KEYS do
        if over and over[KEYS[i]] ~= nil then out[KEYS[i]] = over[KEYS[i]] end
    end
    return out
end

function Grid.validate(spec)
    if type(spec) ~= "table" then return "grid spec must be a table" end
    local err = check_layer(merged(spec), "base")
    if err then return err end
    for role, over in pairs(spec.role or {}) do
        if role ~= "user" and role ~= "assistant" then return "unknown role " .. tostring(role) end
        err = check_layer(merged(spec, over), "role " .. role)
        if err then return err end
    end
    for i, over in ipairs(spec.when or {}) do
        err = check_layer(merged(spec, over), "when " .. i)
        if err then return err end
    end
    return nil
end

-- The effective layer for one message: base, then role, then first `when`.
function Grid.select(spec, m)
    local layer = merged(spec)
    local role = m.is_user and "user" or "assistant"
    if spec.role and spec.role[role] then layer = merged(layer, spec.role[role]) end
    for _i, rule in ipairs(spec.when or {}) do
        if (not rule.min_w or m.w >= rule.min_w) and (not rule.max_w or m.w <= rule.max_w)
            and (rule.landscape == nil or rule.landscape == (m.landscape == true)) then
            layer = merged(layer, rule)
            break
        end
    end
    return layer
end

local function span_of(areas, name)
    local s
    for r = 1, #areas do
        for c = 1, #areas[r] do
            if areas[r][c] == name then
                if not s then s = { r1 = r, r2 = r, c1 = c, c2 = c }
                else
                    s.r2, s.c2 = math.max(s.r2, r), math.max(s.c2, c)
                end
            end
        end
    end
    return s
end

-- Pure geometry: returns { slots = { name = {x,y,w,h} }, height, box_x, box_w }.
-- `natural(name, col_w)` gives the natural width of a slot for "auto" columns
-- (0 when the slot is absent); `heights(name, w)` gives the height a slot
-- needs at a width (0 when absent).
function Grid.resolve(layer, width, natural, heights)
    local pad, gap = layer.pad or 0, layer.gap or 0
    local box_w = width
    local wsize = layer.width and size_of(layer.width)
    if wsize then
        box_w = wsize.kind == "pct" and math.floor(width * wsize.n / 100) or math.min(width, wsize.n)
    end
    box_w = math.max(1, box_w)
    local box_x = 0
    if layer.align == "right" then box_x = width - box_w
    elseif layer.align == "center" then box_x = math.floor((width - box_w) / 2) end

    local inner = math.max(1, box_w - pad * 2)
    local ncols = #layer.cols
    local gaps = gap * (ncols - 1)
    local widths, fr_total, used = {}, 0, gaps
    for c = 1, ncols do
        local s = size_of(layer.cols[c])
        if s.kind == "px" then widths[c] = s.n
        elseif s.kind == "pct" then widths[c] = math.floor(inner * s.n / 100)
        elseif s.kind == "auto" then
            local w = 0
            for r = 1, #layer.areas do
                local name = layer.areas[r][c]
                local sp = name ~= "." and span_of(layer.areas, name)
                if sp and sp.c1 == sp.c2 then w = math.max(w, natural(name)) end
            end
            widths[c] = w
        else
            widths[c] = false
            fr_total = fr_total + s.n
        end
        if widths[c] then used = used + widths[c] end
    end
    local rest = math.max(0, inner - used)
    for c = 1, ncols do
        if widths[c] == false then
            widths[c] = fr_total > 0 and math.floor(rest * size_of(layer.cols[c]).n / fr_total) or 0
        end
    end
    local col_x, x = {}, 0
    for c = 1, ncols do
        col_x[c] = x
        x = x + widths[c] + gap
    end

    local function span_w(sp)
        local w = 0
        for c = sp.c1, sp.c2 do w = w + widths[c] end
        return w + gap * (sp.c2 - sp.c1)
    end

    local nrows = #layer.areas
    local row_h = {}
    for r = 1, nrows do row_h[r] = 0 end
    local names, spans = {}, {}
    for r = 1, nrows do
        for c = 1, ncols do
            local name = layer.areas[r][c]
            if name ~= "." and not spans[name] then
                spans[name] = span_of(layer.areas, name)
                names[#names + 1] = name
            end
        end
    end
    local need = {}
    for _i, name in ipairs(names) do
        local sp = spans[name]
        need[name] = heights(name, span_w(sp))
        if sp.r1 == sp.r2 then row_h[sp.r1] = math.max(row_h[sp.r1], need[name]) end
    end
    for _i, name in ipairs(names) do
        local sp = spans[name]
        if sp.r1 ~= sp.r2 then
            local have = 0
            for r = sp.r1, sp.r2 do have = have + row_h[r] end
            have = have + gap * (sp.r2 - sp.r1)
            if need[name] > have then row_h[sp.r2] = row_h[sp.r2] + need[name] - have end
        end
    end
    local row_y, y, first = {}, 0, true
    for r = 1, nrows do
        if row_h[r] > 0 and not first then y = y + gap end
        if row_h[r] > 0 then first = false end
        row_y[r] = y
        y = y + row_h[r]
    end

    local slots = {}
    for _i, name in ipairs(names) do
        local sp = spans[name]
        if need[name] > 0 then
            slots[name] = {
                x = box_x + pad + col_x[sp.c1], y = pad + row_y[sp.r1],
                w = span_w(sp), h = need[name],
            }
        end
    end
    return { slots = slots, height = y + pad * 2, box_x = box_x, box_w = box_w }
end

-- Compile a validated spec into a message callback over the context `m`
-- (see ktui/theme_composer.lua for what `m` offers).
function Grid.compile(spec)
    return function(m)
        local layer = Grid.select(spec, m)
        local plan = Grid.resolve(layer, m.w, function(name)
            if name == "speaker" then return m.text_width(m.name, "small") end
            if name == "time" then return m.time and m.text_width(m.time, "tiny") or 0 end
            if name == "avatar" then return m.show_avatars and (m.avatar_size or 40) or 0 end
            return 0
        end, function(name, w)
            if name == "body" then return m.measure_body(w) end
            if name == "avatar" then return m.show_avatars and w or 0 end
            if name == "time" then return m.time and m.label_h or 0 end
            return m.label_h
        end)
        if layer.frame then m.frame(plan.box_x, 0, plan.box_w, plan.height, "ink") end
        local s = plan.slots
        if s.avatar then m.avatar(s.avatar.x, s.avatar.y, s.avatar.w) end
        if s.speaker then m.speaker(s.speaker.x, s.speaker.y, s.speaker.w) end
        if s.time then m.timestamp(s.time.x, s.time.y, s.time.w) end
        if s.body then m.body(s.body.x, s.body.y, s.body.w) end
        return plan.height
    end
end

-- ===== Page shell ==========================================================
-- The same grid, one level up: it places the REGIONS of the chat page. The
-- host owns what lives in them (the scrolling message list, the composer, the
-- character portrait); the theme only says where. `messages` is required. A
-- shell without `composer` is allowed because the host then draws its own
-- floating write button, so writing never becomes unreachable.
--
--   shell = { pad = 0, gap = 0,
--     cols = { "30%", "1fr" }, rows = { "1fr", 72 },
--     areas = { { "portrait", "messages" }, { "portrait", "composer" } },
--     when = { { max_w = 520, cols = { "1fr" }, areas = { { "messages" }, { "composer" } } } } }
-- === Region surfaces =====================================================
-- One resolver, several vocabularies: the page shell (messages, composer,
-- portrait) and the Book's native parts (action bar, generation panel). The
-- host owns what each name MEANS; the spec only places and skins it.
local REGIONS = { messages = true, composer = true, portrait = true, impersonate = true }
local VOCAB = {
    page = { names = REGIONS, required = { "messages" } },
    bar = { names = { write = true, previous = true, another = true, next = true,
        continue = true, impersonate = true, menu = true, bar_toggle = true, status_left = true, status_right = true },
        required = { "write", "menu" }, height = { 40, 160 } },
    hud = { names = { status = true, preview = true, stop = true, expand = true },
        required = { "preview", "stop" }, height = { 60, 320 } },
}
Grid.VOCAB = VOCAB
local SHELL_KEYS = { "pad", "gap", "cols", "rows", "areas" }

local function shell_layer(spec, over)
    local out = {}
    for i = 1, #SHELL_KEYS do out[SHELL_KEYS[i]] = spec[SHELL_KEYS[i]] end
    for i = 1, #SHELL_KEYS do
        if over and over[SHELL_KEYS[i]] ~= nil then out[SHELL_KEYS[i]] = over[SHELL_KEYS[i]] end
    end
    return out
end

local function check_shell_layer(layer, label, vocab)
    for _i, key in ipairs({ "cols", "rows" }) do
        local list = layer[key]
        if type(list) ~= "table" or #list < 1 or #list > MAX_COLS then
            return label .. ": " .. key .. " needs 1.." .. MAX_COLS .. " entries"
        end
        for i = 1, #list do
            local sz = size_of(list[i])
            if not sz or sz.kind == "auto" then return label .. ": bad " .. key .. " " .. i end
        end
    end
    if type(layer.areas) ~= "table" or #layer.areas ~= #layer.rows then
        return label .. ": areas needs one row per entry of rows"
    end
    local seen = {}
    for r = 1, #layer.areas do
        local row = layer.areas[r]
        if type(row) ~= "table" or #row ~= #layer.cols then
            return label .. ": row " .. r .. " must have one name per column"
        end
        for c = 1, #row do
            local name = row[c]
            if name ~= "." and not vocab.names[name] then
                return label .. ": unknown region " .. tostring(name)
            end
            if name ~= "." then
                local s = seen[name]
                if not s then seen[name] = { r1 = r, r2 = r, c1 = c, c2 = c, n = 1 }
                else
                    s.r1, s.r2 = math.min(s.r1, r), math.max(s.r2, r)
                    s.c1, s.c2 = math.min(s.c1, c), math.max(s.c2, c)
                    s.n = s.n + 1
                end
            end
        end
    end
    for name, s in pairs(seen) do
        if (s.r2 - s.r1 + 1) * (s.c2 - s.c1 + 1) ~= s.n then
            return label .. ": region " .. name .. " must be a rectangle"
        end
    end
    for _i, name in ipairs(vocab.required) do
        if not seen[name] then return label .. ": a " .. name .. " region is required" end
    end
    return nil
end

local DECOR = { rect = true, frame = true, image = true, text = true }
local function check_decor(list)
    if list == nil then return nil end
    if type(list) ~= "table" or #list > 12 then return "decor needs at most 12 items" end
    for i, item in ipairs(list) do
        if type(item) ~= "table" or not DECOR[item.kind] then return "decor " .. i .. ": bad kind" end
        for _k, key in ipairs({ "x", "y", "w", "h" }) do
            local n = item[key]
            if (key == "w" or key == "h") and item.kind == "text" and key == "h" then n = n or 0 end
            -- A number is design units; "N%" is a share of the surface.
            if type(n) == "string" then
                local pct = tonumber(n:match("^(%d+%.?%d*)%%$"))
                n = pct and pct <= 100 and pct or nil
            end
            if type(n) ~= "number" or n < 0 or n > 4096 then return "decor " .. i .. ": bad " .. key end
        end
        if item.kind == "image" and (type(item.file) ~= "string" or item.file == "") then
            return "decor " .. i .. ": image needs a file"
        end
        if item.kind == "text" and type(item.text) ~= "string" then return "decor " .. i .. ": text needs a string" end
    end
    return nil
end

-- How a host-owned part LOOKS, per slot: the skin of a native component. A
-- closed list on purpose; anything that needs logic is the Lua door.
local STYLE_KEYS = { fill = "string", color = "string", bold = "boolean", label = "string",
    align = "string", edge = "string", role = "string", inset = "number" }
local EDGES = { left = true, right = true, top = true, bottom = true, frame = true }
local ROLES = { default = true, small = true, tiny = true }
local function check_style(styles, vocab)
    if styles == nil then return nil end
    if type(styles) ~= "table" then return "style must be a table" end
    for name, st in pairs(styles) do
        if not vocab.names[name] then return "style: unknown slot " .. tostring(name) end
        if type(st) ~= "table" then return "style " .. name .. " must be a table" end
        for key, value in pairs(st) do
            local icon_slot = (vocab == VOCAB.page and name == "impersonate")
                or (vocab.names == VOCAB.bar.names and name ~= "status_left" and name ~= "status_right")
            if key == "icon" and icon_slot then
                if type(value) ~= "string" or #value > 64 or not value:match("^[%w_-]+$") then
                    return "style " .. name .. ": bad icon"
                end
            elseif not STYLE_KEYS[key] or type(value) ~= STYLE_KEYS[key] then
                return "style " .. name .. ": bad " .. tostring(key)
            end
        end
        if st.align and not ALIGNS[st.align] then return "style " .. name .. ": bad align" end
        if st.edge and not EDGES[st.edge] then return "style " .. name .. ": bad edge" end
        if st.role and not ROLES[st.role] then return "style " .. name .. ": bad role" end
        if st.label and #st.label > 32 then return "style " .. name .. ": label too long" end
    end
    return nil
end

local function validate_regions(spec, vocab)
    if type(spec) ~= "table" then return "spec must be a table" end
    local err = check_decor(spec.decor) or check_style(spec.style, vocab)
    if err then return err end
    if vocab.height then
        local h = spec.height
        if h ~= nil and (type(h) ~= "number" or h < vocab.height[1] or h > vocab.height[2]) then
            return "height must be " .. vocab.height[1] .. ".." .. vocab.height[2]
        end
    end
    err = check_shell_layer(shell_layer(spec), "base", vocab)
    if err then return err end
    for i, over in ipairs(spec.when or {}) do
        err = check_shell_layer(shell_layer(spec, over), "when " .. i, vocab)
        if err then return err end
    end
    return nil
end

function Grid.validate_shell(spec) return validate_regions(spec, VOCAB.page) end
function Grid.validate_surface(spec, kind, collapsed)
    local vocab = assert(VOCAB[kind], "unknown surface")
    if kind == "bar" and collapsed then
        vocab = { names = vocab.names, required = { "bar_toggle" } }
    end
    return validate_regions(spec, vocab)
end

-- Rects by region name for w x h. `px` converts the spec's design units to
-- the result's unit (pass an identity to stay in design units).
local function region_rects(spec, w, h, px, ctx, vocab)
    local layer = shell_layer(spec)
    for _i, rule in ipairs(spec.when or {}) do
        if (not rule.min_w or w >= rule.min_w) and (not rule.max_w or w <= rule.max_w)
            and (rule.landscape == nil or rule.landscape == (ctx and ctx.landscape == true)) then
            layer = shell_layer(layer, rule)
            break
        end
    end
    local pad, gap = px(layer.pad or 0), px(layer.gap or 0)
    local function axis(sizes, total)
        local inner = total - pad * 2 - gap * (#sizes - 1)
        local out, fr, used = {}, 0, 0
        for i = 1, #sizes do
            local sz = size_of(sizes[i])
            if sz.kind == "px" then out[i] = px(sz.n)
            elseif sz.kind == "pct" then out[i] = math.floor(inner * sz.n / 100)
            else out[i] = false; fr = fr + sz.n end
            if out[i] then used = used + out[i] end
        end
        local rest = math.max(0, inner - used)
        local pos, at = {}, pad
        for i = 1, #sizes do
            if out[i] == false then out[i] = math.floor(rest * size_of(sizes[i]).n / fr) end
            pos[i] = at
            at = at + out[i] + gap
        end
        return out, pos
    end
    local cw, cx = axis(layer.cols, w)
    local rh, ry = axis(layer.rows, h)
    local rects = {}
    for name in pairs(vocab.names) do
        local sp = span_of(layer.areas, name)
        if sp then
            local width, height = 0, 0
            for c = sp.c1, sp.c2 do width = width + cw[c] end
            width = width + gap * (sp.c2 - sp.c1)
            for r = sp.r1, sp.r2 do height = height + rh[r] end
            height = height + gap * (sp.r2 - sp.r1)
            rects[name] = { x = cx[sp.c1], y = ry[sp.r1], w = width, h = height }
        end
    end
    local function dim(value, total)
        if type(value) == "string" then return math.floor(total * tonumber(value:match("^(%d+%.?%d*)%%$")) / 100) end
        return px(value)
    end
    local decor = {}
    for i, item in ipairs(spec.decor or {}) do
        decor[i] = { kind = item.kind, x = dim(item.x, w), y = dim(item.y, h), w = dim(item.w, w), h = dim(item.h or 0, h),
            color = item.color, file = item.file, text = item.text, role = item.role, align = item.align }
    end
    return rects, decor
end

-- Rects by region for a page of w x h pixels. `px` converts design units
-- (numbers in the spec) to pixels; ctx = { landscape = bool }.
-- Returns nil when the result is unusable, so the caller keeps the default page.
function Grid.shell(spec, w, h, px, ctx)
    local rects, decor = region_rects(spec, w, h, px, ctx, VOCAB.page)
    -- The list must stay usable: a tiny messages region means a bad spec.
    local m = rects.messages
    if not m or m.w < px(120) or m.h < px(120) then return nil end
    local c = rects.composer
    if c and (c.h < px(40) or c.w < px(160)) then return nil end
    return rects, decor
end

-- Rects for a native part (kind = "bar" | "hud"), in the unit `px` returns.
function Grid.surface(spec, kind, w, h, px, ctx)
    return region_rects(spec, w, h, px, ctx, assert(VOCAB[kind], "unknown surface"))
end

-- The native Book bar written in the vocabulary themes use: the same geometry
-- as the original painter (four quarters, the second split in previous /
-- another / next). A theme starts from a copy and changes what it wants.
Grid.DEFAULT_BAR = {
    height = 88, collapsed_height = 24,
    collapsed = {
        cols = { "1fr" }, rows = { "1fr" }, areas = { { "bar_toggle" } },
        style = { bar_toggle = { role = "tiny", edge = "top" } },
    },
    cols = { "25%", "7%", "11%", "7%", "25%", "25%" },
    rows = { 6, 26, "1fr" },
    areas = {
        { ".", ".", ".", ".", ".", "." },
        { "status_left", "status_left", "status_left", "bar_toggle", "status_right", "status_right" },
        { "write", "previous", "another", "next", "continue", "menu" },
    },
    decor = {
        { kind = "rect", x = 0, y = 0, w = "100%", h = 1, color = "ink" },
        { kind = "rect", x = 0, y = 3, w = "100%", h = 1, color = "ink" },
        { kind = "rect", x = 0, y = 32, w = "100%", h = 1, color = "ink" },
    },
    style = {
        status_left = { role = "tiny", inset = 20 },
        status_right = { role = "tiny", inset = 20 },
        write = { role = "tiny", fill = "ink", color = "paper", bold = true },
        previous = { role = "tiny", edge = "left" },
        another = { role = "tiny" },
        next = { role = "tiny" },
        continue = { role = "tiny", edge = "left" },
        menu = { role = "tiny", edge = "left" },
    },
}

-- The native generation panel as data: a frame, the status line, the live
-- preview and the Stop / Expand buttons.
Grid.DEFAULT_HUD = {
    height = 104,
    pad = 6, gap = 4,
    cols = { "1fr", "1fr" },
    rows = { 22, "1fr", 34 },
    areas = { { "status", "status" }, { "preview", "preview" }, { "stop", "expand" } },
    decor = { { kind = "frame", x = 0, y = 0, w = "100%", h = "100%", color = "ink" } },
    style = {
        status = { role = "tiny", bold = true },
        preview = { role = "tiny" },
        stop = { role = "tiny", edge = "frame" },
        expand = { role = "tiny", edge = "frame" },
    },
}

local function deep_copy(value)
    if type(value) ~= "table" then return value end
    local out = {}
    for k, v in pairs(value) do out[k] = deep_copy(v) end
    return out
end
-- A copy of the host's default spec for a part ("bar" | "hud"), or nil.
function Grid.default(kind)
    if kind == "bar" then return deep_copy(Grid.DEFAULT_BAR) end
    if kind == "hud" then return deep_copy(Grid.DEFAULT_HUD) end
end

-- The data door of a native part: compiles the spec to the same callback a
-- Lua theme writes. `b` is the host's context: its verbs (rect, text, image,
-- slot) draw; `slot(name, x, y, w, h, style)` is the host drawing the real
-- thing (an action button, the status line, the live preview) in a rect.
local ORDER = {
    bar = { "bar_toggle", "status_left", "status_right", "write", "previous", "another", "next", "continue", "impersonate", "menu" },
    hud = { "status", "preview", "stop", "expand" },
}
local function identity(n) return n end
function Grid.compile_surface(spec, kind)
    local vocab, order = assert(VOCAB[kind], "unknown surface"), ORDER[kind]
    return function(b)
        local rects, decor = region_rects(spec, b.w, b.h, identity, { landscape = b.landscape }, vocab)
        for _i, item in ipairs(decor) do
            if item.kind == "rect" then b.rect(item.x, item.y, item.w, item.h, item.color)
            elseif item.kind == "frame" then b.frame(item.x, item.y, item.w, item.h, item.color)
            elseif item.kind == "image" then b.image(item.file, item.x, item.y, item.w, item.h)
            else b.text(item.text, item.x, item.y, item.w, item.role, item.align) end
        end
        local styles = spec.style or {}
        for _i, name in ipairs(order) do
            local r = rects[name]
            if r then b.slot(name, r.x, r.y, r.w, r.h, styles[name]) end
        end
    end
end

return Grid
