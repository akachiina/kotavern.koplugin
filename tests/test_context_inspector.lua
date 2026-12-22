-- Pure regression for the safe request projection and the one-pass trace.
local I = require("kt/domain/context_inspector")
local checks = 0
local function check(ok, label)
    assert(ok, label)
    checks = checks + 1
end
package.loaded["kt/core/util"] = { decode_json = function() return { ["X-Private"] = "header-secret" } end }
local payload = { model = "test", messages = {
    { role = "system", content = "Prompt with key-secret and header-secret" },
    { role = "user", content = { { type = "image_url", image_url = { url = "https://secret.invalid/photo" } },
        { type = "text", text = "Hello" } } },
}, api_key = "should-not-appear", stream = false, max_tokens = 100 }
local snapshot = I.capture(payload, 432, { api_key = "key-secret", extra_headers = "{}" }, {})
local text = table.concat(I.format(snapshot.payload), "\n")
check(snapshot.bytes == 432 and snapshot.redacted and not snapshot.truncated, "capture summary")
check(not text:find("key-secret", 1, true) and not text:find("header-secret", 1, true)
    and not text:find("should-not-appear", 1, true) and not text:find("secret.invalid", 1, true), "secrets and image URL omitted")
check(text:find("Hello", 1, true) and text:find("stream: false", 1, true), "message and settings preserved")
check(payload.messages[1].content:find("key-secret", 1, true) and payload.api_key == "should-not-appear", "original payload unchanged")
check(text:find("system", 1, true) < text:find("user", 1, true), "message order")
local huge = I.capture({ prompt = string.rep("あ", I.MAX_BYTES) }, 900000, {}, {})
check(huge.truncated and #huge.payload.prompt <= I.MAX_BYTES and #huge.payload.prompt % 3 == 0, "bounded UTF-8")
local pages = I.pages(string.rep("あ", 10001))
check(#pages == 3 and table.concat(pages) == string.rep("あ", 10001), "lossless bounded pages")
local E = require("kt/platform/events")
local applied = {}
E.add_hook("prompt.build", function(_, p) p.blocks[1] = { text = "memory" } end, { owner = "memory" })
E.add_hook("prompt.build", function(_, p) p.blocks[1].text = "rewritten" end, { owner = "extra", priority = 200 })
local result = E.run_hook("prompt.build", { blocks = {} }, {}, function(owner) applied[#applied+1] = owner end)
check(result.blocks[1].text == "rewritten" and table.concat(applied, ",") == "memory,extra", "one-pass ordered provenance")
E.reset()
package.loaded["kt/core/i18n"] = { t = function(s) return s end }
local Models = require("kt/domain/models")
local trace = { expanded_macros = {} }
local expanded = Models.expand_macros("{{summary}} {{weather}} {{unknown}}",
    { macros = { summary = "memory", weather = "rain" }, inspection = trace })
check(expanded == "memory rain {{unknown}}" and trace.expanded_macros.summary
    and trace.expanded_macros.weather and not trace.expanded_macros.unknown, "actual expanded extension macro names")
local budget_trace = {}
local messages, trimmed = Models.enforce_context_budget({
    { role = "system", content = "System" },
    { role = "user", content = string.rep("a", 2000) },
    { role = "assistant", content = "Answer" },
    { role = "user", content = "Next" },
}, { openai_max_context = 100, openai_max_tokens = 20, inspection = budget_trace })
check(trimmed and #messages == 3 and budget_trace.trimmed == 1 and budget_trace.budget == 80,
    "actual history trim count and budget")
print("Context Inspector:", checks, "checks passed")
