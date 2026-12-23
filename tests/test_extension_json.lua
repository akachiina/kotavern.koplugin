-- Run with KOReader's LuaJIT and standard JSON modules.
local api = require("kt/platform/ext_json").create()
local value = assert(api.decode('{"name":"Aqua","emoji":"\\uD83D\\uDE03","optional":null,"array":[true,3]}'))
assert(value.name == "Aqua" and value.emoji == "\240\159\152\131")
assert(value.optional == api.null and value.array[2] == 3)
assert(api.decode(assert(api.encode(value))).optional == api.null)
assert(not api.decode('{"bad":undefined}'))
assert(not api.decode('not JSON'))
assert(not api.decode(string.rep("x", 256 * 1024 + 1)))
assert(not api.encode({ invalid = math.huge }))
local cycle = {}; cycle.self = cycle
assert(not api.encode(cycle))
local deep = {}; local cursor = deep
for _ = 1, 60 do cursor.child = {}; cursor = cursor.child end
assert(not api.encode(deep))
print("Extension JSON helpers: 9 checks passed")
