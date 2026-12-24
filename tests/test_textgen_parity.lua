-- Exercise public extension registration, settings actions and provider formats.
local json = require("json")
local connection_type = "textgen.completions"
local saved, provider, screen, choice, imported = {}, nil, nil, nil, nil
local api = {
    t = function(s) return s end,
    store = {
        get = function(key, default) local v = saved[key]; if v == nil then return default end; return v end,
        set = function(key, value) saved[key] = value; return true end,
    },
    providers = { register = function(spec) provider = spec end },
    screens = { register = function(spec) screen = spec end },
    connections = { current = function() return { id = "c1", name = "Local", provider=connection_type } end },
    chat = { preset = function() return { id = "p1", name = "RP" } end },
    ui = {
        page = function(spec) return spec end,
        pick_file = function(cb) choice = cb end,
        confirm = function(spec) spec.on_ok() end,
        reload = function() imported = true end,
        toast = function(s) error(s) end,
    },
}
assert(loadfile("extensions/textgen/init.lua"))()(api)
local function eq(a, b) assert(a == b, string.format("expected %q, got %q", tostring(b), tostring(a))) end
local conn = { id = "c1", model_id = "model" }
local preset = { id = "p1" }
local messages = {
    { role = "system", content = "Rules" },
    { role = "user", content = "Hi", name = "User" },
}
local function prompt() return provider.payload(messages, conn, preset, false).prompt end
eq(prompt(), "<|im_start|>system\nRules<|im_end|>\n<|im_start|>user\nHi<|im_end|>\n<|im_start|>assistant\n")
connection_type="openai"
assert(#screen.build().sections==2,"only global templates and import available on another adapter")
connection_type="textgen.completions"
local page = screen.build()
page.sections[2].rows[1].set("llama3")
eq(prompt(), "<|begin_of_text|><|start_header_id|>system<|end_header_id|>\n\nRules<|eot_id|><|start_header_id|>user<|end_header_id|>\n\nHi<|eot_id|><|start_header_id|>assistant<|end_header_id|>\n\n")
page.sections[3].rows[1].set("plain")
eq(prompt(), "Rules\n\nUser: Hi\nAssistant:")
page.sections[3].rows[1].set("")
eq(prompt(), "<|begin_of_text|><|start_header_id|>system<|end_header_id|>\n\nRules<|eot_id|><|start_header_id|>user<|end_header_id|>\n\nHi<|eot_id|><|start_header_id|>assistant<|end_header_id|>\n\n")
page.sections[2].rows[1].set("")
saved.template = "mistral"
eq(prompt(), "<s>[INST] Rules\n\nHi [/INST]")
saved.template = "alpaca"
eq(prompt(), "Rules\n\n### Instruction:\nHi\n\n### Response:\n")

local function import(data)
    local path = os.tmpname()
    local f = assert(io.open(path, "wb"))
    f:write(json.encode(data)); f:close()
    page.sections[4].rows[1].on_tap()
    imported = false
    choice(path)
    os.remove(path)
    assert(imported)
end
import{
    name = "Test Instruct", input_sequence = "<user>", output_sequence = "<assistant>",
    system_sequence = "<sys>", system_suffix = "</sys>", input_suffix = "</user>",
    output_suffix = "</assistant>", last_output_sequence = "<reply>",
    first_input_sequence = "<first-user>", wrap = false, names_behavior = "always",
    stop_sequence = "</assistant>", sequences_as_stop_strings = true,
    story_string_prefix = "<story>", story_string_suffix = "</story>",
}
import{ name = "Test Context", story_string = "{{system}}", chat_start = "<chat>",
    use_stop_strings = true, names_as_stop_strings = true }
page = screen.build()
page.sections[3].rows[1].set("instruct:Test Instruct")
page.sections[3].rows[2].set("context:Test Context")
eq(prompt(), "<story>Rules</story><chat><first-user>User: Hi</user><reply>")
messages[#messages + 1] = { role = "assistant", content = "Part ", name = "Character" }
eq(prompt(), "<story>Rules</story><chat><first-user>User: Hi</user><reply>Character: Part ")
local body = provider.payload(messages, conn, { id = "p1", stop = {"</assistant>", "END"} }, true)
eq(#body.stop, 6)
eq(body.stop[1], "</assistant>")
eq(body.stop[#body.stop], "END")
eq(body.stream, true)
eq(provider.chat_url({base_url = "http://localhost/v1/completions/"}), "http://localhost/v1/completions")

-- Use the real JSON decoder and parser contract, including whitespace and
-- usage-only streaming events.
eq(provider.parse_response(json.decode('{"choices":[{"text":" continued","finish_reason":"stop"}]}')).content, " continued")
eq(provider.parse_event(json.decode('{"choices":[{"text":" continued"}]}')).text, " continued")
eq(provider.parse_event(json.decode('{"usage":{"completion_tokens":7}}')).usage.completion_tokens, 7)
eq(provider.parse_response(json.decode('{"error":"bad"}')).error, "bad")
assert(provider.parse_response(true).error)
assert(provider.continuation_prefill)

-- Native continuation uses the actual final history turn even when card
-- constraints or a new instruction come after the history.
local PromptBuilder = require("kt/domain/prompt_builder")
local request = PromptBuilder.build{
    character = {name = "Character", description = "Character test",
        post_history_instructions = "Stay in character"},
    history = {{role = "user", content = "Hi"}, {role = "assistant", content = "Partial "}},
    context = { injections = {{content = "Injected assistant", depth = 0, role = 2}} },
    start_reply_with = "ignored", instruction = "Additional constraint",
    continuation_prefill = true,
}
eq(request[#request].role, "assistant")
eq(request[#request].content, "Partial ")
eq(request[#request - 1].content, "Additional constraint")
local found
for _, message in ipairs(request) do if message.content == "Injected assistant" then found = true end end
assert(found)
saved.template = "chatml"
saved.template_presets = {}
saved.context_presets = {}
local built = provider.payload(request, conn, {}, false).prompt
assert(built:sub(-#"<|im_start|>assistant\nPartial ") == "<|im_start|>assistant\nPartial ")
print("text completion parity: OK")
