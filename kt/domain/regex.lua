-- A backtracking matcher for the JavaScript regex subset SillyTavern scripts
-- use: classes and escapes, greedy and lazy quantifiers, groups, alternation,
-- lookahead, backreferences and the g i m s u flags. Lookbehind and the y flag
-- are rejected. Text is matched by UTF-8 character.

local Regex = {}
Regex.__index = Regex

-- Matching steps allowed per gsub, so a pathological pattern cannot freeze:
-- a floor plus an allowance per character of text.
local STEP_FLOOR, STEPS_PER_CHAR = 200000, 600

local function split(text)
    local out = {}
    for ch in text:gmatch("[%z\1-\127\194-\244][\128-\191]*") do out[#out + 1] = ch end
    return out
end

local function is_digit(c) return c ~= nil and c:find("^%d") ~= nil end
local function is_word(c) return c ~= nil and c:find("^[%w_]") ~= nil end
local SPACE = { [" "] = true, ["\t"] = true, ["\n"] = true, ["\r"] = true,
    ["\f"] = true, ["\v"] = true, ["\194\160"] = true }
local function is_space(c) return SPACE[c] == true end

local CLASSES = {
    d = is_digit, w = is_word, s = is_space,
    D = function(c) return not is_digit(c) end,
    W = function(c) return not is_word(c) end,
    S = function(c) return not is_space(c) end,
}
local CONTROLS = { n = "\n", t = "\t", r = "\r", f = "\f", v = "\v", ["0"] = "\0" }

-- === Parser: source -> node tree ============================================

local function parse(source)
    local chars, at, groups = split(source), 1, 0
    local function peek(offset) return chars[at + (offset or 0)] end
    local function take()
        local c = chars[at]
        at = at + 1
        return c
    end
    local function fail(why) error({ why }) end

    -- A backslash escape, inside or outside a class: a character or a test.
    local function escape()
        local c = take()
        if not c then fail("trailing backslash") end
        if CLASSES[c] then return { kind = "test", test = CLASSES[c] } end
        if CONTROLS[c] then return { kind = "char", char = CONTROLS[c] } end
        if c == "x" or c == "u" then
            local len = c == "x" and 2 or 4
            local hex = table.concat(chars, "", at, math.min(#chars, at + len - 1))
            local code = #hex == len and tonumber(hex, 16)
            if not code then fail("unsupported escape \\" .. c) end
            at = at + len
            if code < 128 then return { kind = "char", char = string.char(code) } end
            if code < 2048 then
                return { kind = "char", char = string.char(192 + math.floor(code / 64), 128 + code % 64) }
            end
            return { kind = "char", char = string.char(224 + math.floor(code / 4096),
                128 + math.floor(code / 64) % 64, 128 + code % 64) }
        end
        return { kind = "char", char = c }
    end

    local function class()
        local negated = false
        if peek() == "^" then take() negated = true end
        local set, ranges, tests = {}, {}, {}
        while true do
            local c = take()
            if not c then fail("unterminated class") end
            if c == "]" then break end
            local item = c == "\\" and escape() or { kind = "char", char = c }
            if item.kind == "test" then
                tests[#tests + 1] = item.test
            elseif peek() == "-" and peek(1) and peek(1) ~= "]" then
                take()
                local last = take()
                if last == "\\" then last = escape().char end
                ranges[#ranges + 1] = { item.char, last }
            else
                set[item.char] = true
            end
        end
        return { kind = "test", test = function(ch)
            local hit = set[ch] == true
            for i = 1, #ranges do
                if hit then break end
                -- UTF-8 byte order is code point order.
                hit = ch >= ranges[i][1] and ch <= ranges[i][2]
            end
            for i = 1, #tests do
                if hit then break end
                hit = tests[i](ch)
            end
            if negated then return not hit end
            return hit
        end }
    end

    local alternation

    local function atom()
        local c = take()
        if c == "." then return { kind = "any" } end
        if c == "^" then return { kind = "bol" } end
        if c == "$" then return { kind = "eol" } end
        if c == "[" then return class() end
        if c == "\\" then
            local next_char = peek()
            if next_char == "b" or next_char == "B" then
                take()
                return { kind = "boundary", negated = next_char == "B" }
            end
            if next_char and next_char:find("^[1-9]") then
                take()
                return { kind = "backref", index = tonumber(next_char) }
            end
            return escape()
        end
        if c == "(" then
            local node
            if peek() == "?" then
                take()
                local mark = take()
                if mark == ":" then
                    node = { kind = "plain" }
                elseif mark == "=" or mark == "!" then
                    node = { kind = "look", negated = mark == "!" }
                elseif mark == "<" and peek() ~= "=" and peek() ~= "!" then
                    -- A named group counts as a numbered one.
                    while peek() and take() ~= ">" do end
                    groups = groups + 1
                    node = { kind = "group", index = groups }
                else
                    fail("lookbehind is not supported")
                end
            else
                groups = groups + 1
                node = { kind = "group", index = groups }
            end
            node.body = alternation()
            if take() ~= ")" then fail("unclosed group") end
            return node
        end
        if c == "*" or c == "+" or c == "?" then fail("nothing to repeat") end
        return { kind = "char", char = c }
    end

    local function quantified()
        local node = atom()
        local c = peek()
        local low, high
        if c == "*" then low, high = 0, math.huge
        elseif c == "+" then low, high = 1, math.huge
        elseif c == "?" then low, high = 0, 1
        elseif c == "{" then
            local close = at
            while chars[close] and chars[close] ~= "}" do close = close + 1 end
            local body = table.concat(chars, "", at + 1, close - 1)
            local a, comma, b = body:match("^(%d+)(,?)(%d*)$")
            if not a or not chars[close] then return node end -- a literal brace
            low = tonumber(a)
            high = comma == "" and low or tonumber(b) or math.huge
            at = close
        else
            return node
        end
        take()
        local lazy = false
        if peek() == "?" then take() lazy = true end
        return { kind = "repeat", body = node, low = low, high = high, lazy = lazy }
    end

    function alternation()
        local branches = {}
        local sequence = {}
        while true do
            local c = peek()
            if c == nil or c == ")" then break end
            if c == "|" then
                take()
                branches[#branches + 1] = { kind = "seq", items = sequence }
                sequence = {}
            else
                sequence[#sequence + 1] = quantified()
            end
        end
        branches[#branches + 1] = { kind = "seq", items = sequence }
        if #branches == 1 then return branches[1] end
        return { kind = "alt", branches = branches }
    end

    local tree = alternation()
    if peek() then fail("unmatched )") end
    return tree, groups
end

-- === Compiler: node -> function(state, position, continuation) ==============

local compile

local function single(node, flags)
    if node.kind == "char" then
        if flags.i then
            local lower = node.char:lower()
            return function(c) return c ~= nil and c:lower() == lower end
        end
        local char = node.char
        return function(c) return c == char end
    elseif node.kind == "any" then
        if flags.s then return function(c) return c ~= nil end end
        return function(c) return c ~= nil and c ~= "\n" and c ~= "\r" end
    elseif node.kind == "test" then
        local test = node.test
        if flags.i then
            return function(c) return c ~= nil and (test(c:lower()) or test(c:upper())) end
        end
        return function(c) return c ~= nil and test(c) end
    end
end

local function step(state)
    state.steps = state.steps + 1
    if state.steps > state.limit then error("regex step limit") end
end

function compile(node, flags)
    local one = single(node, flags)
    if one then
        return function(state, i, k)
            if one(state.text[i]) then return k(i + 1) end
        end
    end
    if node.kind == "seq" then
        local items = {}
        for i, item in ipairs(node.items) do items[i] = compile(item, flags) end
        local function run(n, state, i, k)
            local item = items[n]
            if not item then return k(i) end
            step(state)
            return item(state, i, function(j) return run(n + 1, state, j, k) end)
        end
        return function(state, i, k) return run(1, state, i, k) end
    elseif node.kind == "alt" then
        local branches = {}
        for i, branch in ipairs(node.branches) do branches[i] = compile(branch, flags) end
        return function(state, i, k)
            for n = 1, #branches do
                step(state)
                local result = branches[n](state, i, k)
                if result then return result end
            end
        end
    elseif node.kind == "plain" then
        return compile(node.body, flags)
    elseif node.kind == "group" then
        local body, index = compile(node.body, flags), node.index
        return function(state, i, k)
            return body(state, i, function(j)
                local from, to = state.from[index], state.to[index]
                state.from[index], state.to[index] = i, j - 1
                local result = k(j)
                if not result then state.from[index], state.to[index] = from, to end
                return result
            end)
        end
    elseif node.kind == "look" then
        local body, negated = compile(node.body, flags), node.negated
        return function(state, i, k)
            local found = body(state, i, function(j) return j end)
            if (found == nil) == negated then return k(i) end
        end
    elseif node.kind == "repeat" then
        local low, high, lazy = node.low, node.high, node.lazy
        local atom = single(node.body, flags)
        if atom then
            -- One character repeated: a loop, never a deep recursion.
            return function(state, i, k)
                local text = state.text
                local count = 0
                while count < low do
                    if not atom(text[i + count]) then return nil end
                    count = count + 1
                end
                if lazy then
                    while true do
                        step(state)
                        local result = k(i + count)
                        if result then return result end
                        if count >= high or not atom(text[i + count]) then return nil end
                        count = count + 1
                    end
                end
                while count < high and atom(text[i + count]) do count = count + 1 end
                for n = count, low, -1 do
                    step(state)
                    local result = k(i + n)
                    if result then return result end
                end
            end
        end
        local body = compile(node.body, flags)
        local function run(state, i, k, count)
            step(state)
            if count < low then
                return body(state, i, function(j) return run(state, j, k, count + 1) end)
            end
            if count >= high then return k(i) end
            local function more()
                return body(state, i, function(j)
                    if j == i then return nil end -- no progress
                    return run(state, j, k, count + 1)
                end)
            end
            if lazy then return k(i) or more() end
            return more() or k(i)
        end
        return function(state, i, k) return run(state, i, k, 0) end
    elseif node.kind == "bol" then
        return function(state, i, k)
            if i == 1 or (flags.m and state.text[i - 1] == "\n") then return k(i) end
        end
    elseif node.kind == "eol" then
        return function(state, i, k)
            if state.text[i] == nil or (flags.m and state.text[i] == "\n") then return k(i) end
        end
    elseif node.kind == "boundary" then
        return function(state, i, k)
            if (is_word(state.text[i - 1]) ~= is_word(state.text[i])) ~= node.negated then return k(i) end
        end
    elseif node.kind == "backref" then
        local index = node.index
        return function(state, i, k)
            local from, to = state.from[index], state.to[index]
            if not from then return k(i) end
            for n = 0, to - from do
                local a, b = state.text[from + n], state.text[i + n]
                if a ~= b and not (flags.i and b and a:lower() == b:lower()) then return nil end
            end
            return k(i + to - from + 1)
        end
    end
    error({ "unsupported construct" })
end

-- The most characters a node can consume.
local function max_width(node)
    if node.kind == "char" or node.kind == "any" or node.kind == "test" then return 1 end
    if node.kind == "group" or node.kind == "plain" then return max_width(node.body) end
    if node.kind == "repeat" then
        local width = max_width(node.body)
        return width == 0 and 0 or node.high * width
    end
    if node.kind == "seq" then
        local total = 0
        for _i, item in ipairs(node.items) do total = total + max_width(item) end
        return total
    end
    if node.kind == "alt" then
        local widest = 0
        for _i, branch in ipairs(node.branches) do widest = math.max(widest, max_width(branch)) end
        return widest
    end
    if node.kind == "backref" then return math.huge end
    return 0
end

-- A literal every match has at most `width` characters after its start, so
-- only the positions before an occurrence of it are tried.
local function anchor_of(node)
    if node.kind ~= "seq" then return nil end
    local width = 0
    for _i, item in ipairs(node.items) do
        if item.kind == "char" then return item.char, width end
        if item.kind == "repeat" and item.low > 0 and item.body.kind == "char" then
            return item.body.char, width
        end
        width = width + max_width(item)
        if width == math.huge then return nil end
    end
end

-- Literal runs every match must contain, so a text without one is skipped.
local function required_literals(node, out)
    if node.kind == "group" or node.kind == "plain" then
        required_literals(node.body, out)
    elseif node.kind == "repeat" and node.low > 0 then
        required_literals(node.body, out)
    elseif node.kind == "seq" then
        local run = {}
        local function flush()
            if #run > 0 then out[#out + 1] = table.concat(run) end
            run = {}
        end
        for _i, item in ipairs(node.items) do
            if item.kind == "char" then
                run[#run + 1] = item.char
            else
                flush()
                required_literals(item, out)
            end
        end
        flush()
    elseif node.kind == "char" then
        out[#out + 1] = node.char
    end
    return out
end

-- "/pattern/flags" or a bare pattern -> regex, or nil + reason.
function Regex.parse(source)
    source = tostring(source or "")
    local body, flag_text = source:match("^/(.*)/(%a*)$")
    if not body then body, flag_text = source, "" end
    local flags = {}
    for flag in flag_text:gmatch(".") do
        if not ("gimsu"):find(flag, 1, true) then return nil, "unsupported flag " .. flag end
        flags[flag] = true
    end
    local ok, result = pcall(function()
        local tree, groups = parse(body)
        local anchor, width = anchor_of(tree)
        local needs = required_literals(tree, {})
        if flags.i then
            for i = 1, #needs do needs[i] = needs[i]:lower() end
        end
        return setmetatable({
            needs = needs,
            run = compile(tree, flags), groups = groups, flags = flags,
            anchor = anchor and (flags.i and anchor:lower() or anchor), width = width,
        }, Regex)
    end)
    if not ok then return nil, type(result) == "table" and result[1] or tostring(result) end
    return result
end

-- replace(whole, captures) -> string. Returns the text and true, or the
-- untouched text and false when the pattern gave up.
function Regex:gsub(subject, replace)
    local haystack = self.flags.i and subject:lower() or subject
    for _i, literal in ipairs(self.needs) do
        if not haystack:find(literal, 1, true) then return subject, true end
    end
    local text = split(subject)
    local state = { text = text, steps = 0, limit = STEP_FLOOR + STEPS_PER_CHAR * #text }
    local out, copied, i = {}, 1, 1
    -- Where the anchor occurs, to jump over positions that cannot match.
    local anchors, nth = nil, 1
    if self.anchor then
        anchors = {}
        for n = 1, #text do
            local ch = self.flags.i and text[n]:lower() or text[n]
            if ch == self.anchor then anchors[#anchors + 1] = n end
        end
    end
    local ok = pcall(function()
        while i <= #text + 1 do
            if anchors then
                while anchors[nth] and anchors[nth] < i do nth = nth + 1 end
                if not anchors[nth] then break end
                i = math.max(i, anchors[nth] - self.width)
            end
            state.from, state.to = {}, {}
            local stop = self.run(state, i, function(j) return j end)
            if stop then
                local captures = {}
                for g = 1, self.groups do
                    local from = state.from[g]
                    captures[g] = from and table.concat(text, "", from, state.to[g]) or ""
                end
                out[#out + 1] = table.concat(text, "", copied, i - 1)
                out[#out + 1] = replace(table.concat(text, "", i, stop - 1), captures)
                copied = stop
                if not self.flags.g then break end
                if stop == i then i = i + 1 else i = stop end
            else
                i = i + 1
            end
        end
    end)
    if not ok then return subject, false end
    out[#out + 1] = table.concat(text, "", copied, #text)
    return table.concat(out), true
end

return Regex
