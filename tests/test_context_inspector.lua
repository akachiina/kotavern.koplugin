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
local private = I.capture({ prompt = "Hello" }, 15, { api_key = "key-secret",
    extra_headers = { ["X-Private"] = "header-secret" } },
    { model = "key-secret", estimate = 4, sources = { lore = { "header-secret" } } })
check(private.redacted and private.meta.model == "[redacted]"
    and private.meta.sources.lore[1] == "[redacted]"
    and private.meta.estimate == 4, "metadata redaction and metrics")
local huge_key = string.rep("x", 256)
local clipped = I.capture({ [huge_key .. "a"] = "first", [huge_key .. "b"] = "second" }, 0, {}, {})
check(clipped.truncated and clipped.payload[huge_key] == "first", "key truncation and collision visible")
local credential_key = I.capture({ [string.rep("x", 250) .. "key-secret"] = "value" }, 0,
    { api_key = "key-secret" }, {})
check(credential_key.redacted and not table.concat(I.format(credential_key.payload), "\n"):find("key-se", 1, true),
    "credential crossing key boundary omitted")
local capped_sources = I.capture({ prompt = string.rep("p", I.MAX_BYTES) }, I.MAX_BYTES, {},
    { time = 123, estimate = 12, sources = { huge = string.rep("z", I.MAX_META_BYTES) } })
check(capped_sources.truncated and capped_sources.meta.time == 123
    and capped_sources.meta.estimate == 12 and #capped_sources.meta.sources.huge <= 1024,
    "body and source caps preserve basic request metrics")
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
check(budget_trace.window == 100 and budget_trace.response_reserve == 20, "captured configured window stays with the request")
local window, reserve = Models.context_limits({}, {max_tokens=55}, true)
check(window == 8192 and reserve == 55, "session defaults use the connection reply limit")
window, reserve = Models.context_limits({}, {max_tokens=55}, false)
check(window == nil and reserve == nil, "ordinary chat has no invented window")
window, reserve = Models.context_limits({openai_max_context="512",max_tokens=42}, {}, true)
check(window == 512 and reserve == 42, "configured preset overrides session defaults")
local vars = {global={flag="safe"}}
local previous_random=math.random
math.random=function() error("preview must not draw random numbers") end
local fixture={{role="user",content="Hello"},{role="assistant",hidden=true,content="hidden"}}
local visible=Models.build_messages({name="Ada",description="Chart keeper"}, "Traveler", fixture, {
    static_preview=true, variables=vars,
    preset={prompts={{identifier="main",role="system",content="Hi {{char}}{{setglobalvar::flag::changed}}{{roll:1d6}}"},
        {identifier="disabled",role="system",content="disabled"}, {identifier="charDescription",marker=true},
        {identifier="personaDescription",marker=true},{identifier="chatHistory",marker=true}},
        prompt_order={{character_id=100001,order={{identifier="main"},{identifier="disabled",enabled=false},
            {identifier="charDescription"},{identifier="personaDescription"},{identifier="chatHistory"}}}}},
    note_prompt="Note",note_position=1,note_interval=1,depth_prompt="Character note",
})
math.random=previous_random
local static=table.concat(I.format(visible),"\n")
check(static:find("Hi Ada",1,true) and static:find("Chart keeper",1,true) and static:find("Traveler",1,true)
    and static:find("Note",1,true) and static:find("Character note",1,true), "configured static prompt order and notes")
check(not static:find("disabled",1,true) and not static:find("hidden",1,true)
    and vars.global.flag=="safe" and fixture[2].hidden, "preview excludes disabled and hidden material without side effects")
local total,roles=I.text_counts(visible)
check(total==(roles.system or 0)+2 and roles.user==2, "role estimate matches visible components")
print("Context Inspector:", checks, "checks passed")
