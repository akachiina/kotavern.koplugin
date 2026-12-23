-- Public generation behavior, without network or a running reader.
package.loaded["kt/core/i18n"] = { t = function(s) return s end }
package.loaded.json = {}
local Models = require("kt/domain/models")
local OAI = require("kt/providers/openai")
local Group = require("kt/domain/group")
local RE = require("kt/domain/regex_engine")

local input = {
    { role = "system", content = "setup" }, { role = "user", name = "A", content = "question" },
    { role = "system", content = "note" }, { role = "assistant", name = "B", content = "reply" },
    { role = "system", content = "final instruction" },
}
for _, mode in ipairs({ "strict", "semi_strict" }) do
    local out = Models.post_process_messages(input, mode)
    assert(#out == 4 and out[2].content == "A: question\n\nnote" and out[3].content == "B: reply")
    assert(out[4].role == "user" and out[4].content == "final instruction")
    assert(input[3].role == "system" and input[2].content == "question")
end
local picture = { mime = "image/png", data = "AA==" }
for _, mode in ipairs({ "merge", "single_user", "strict" }) do
    local merged = Models.post_process_messages({
        { role = "user", content = "A", images = { picture } },
        { role = "user", content = "B", images = { picture } },
    }, mode)
    local parts = OAI.payload(merged, {model_id="x"}).messages[1].content
    assert(#parts == 4 and parts[1].text == "A" and parts[3].text == "B")
    assert(parts[2].image_url and parts[4].image_url)
end
local cast = {{id="a", name="Ada", talkativeness=0},{id="b", name="Bia", talkativeness=1}}
local picks = Group.next_speakers({}, cast, {{role="user", content="Ada, hello!"}}, function() return .5 end)
assert(table.concat(picks,",") == "a,b")
picks = Group.next_speakers({activation_strategy=3},cast,{{role="user"},{role="assistant",speaker_id="a"},
    {role="assistant",speaker_id="b"}},function() return .99 end)
assert(picks[1] == "a")
assert(RE.apply("Ada", {{findRegex="/Ada/", replaceString="[{{MATCH}}]", placement={2}}},
    "prompt", {role="assistant"}) == "[Ada]")
local preset = {prompts = {}, prompt_order = {{character_id=100001,order={}}}}
local function slot(id, props)
    props.identifier = id
    preset.prompts[#preset.prompts + 1] = props
    local row = { identifier=id, enabled=true }
    table.insert(preset.prompt_order[1].order, row)
    return row
end
slot("l", {content="Low",injection_position=1,injection_depth=1,injection_order=100})
slot("h", {content="High",injection_position=1,injection_depth=1,injection_order=10})
slot("s", {content="Tie",injection_position=1,injection_depth=1,injection_order=100})
slot("continue", {content="Only continue",injection_trigger={"continue"}})
local marker = slot("chatHistory", {marker=true})
local history = {{role="user",content="A"},{role="assistant",content="B"},{role="user",content="C"}}
local function contents(ctx)
    local texts = {}
    for _, m in ipairs(Models.build_messages({}, "", history, ctx)) do texts[#texts+1]=m.content end
    return table.concat(texts,"|")
end
assert(contents({preset=preset}) == "A|B|High|Low\nTie|C")
marker.enabled = false
assert(contents({preset=preset}) == "")
assert(contents({preset=preset,trigger="continue"}) == "Only continue")
marker.enabled = true
for _, layout in ipairs({false, preset}) do
    for pos=0,2 do
        local ctx = {preset=layout, note_prompt="test-note", note_position=pos,note_interval=2}
        assert(contents(ctx):find("test-note",1,true))
        ctx.note_interval=0
        assert(not contents(ctx):find("test-note",1,true))
    end
end
local trace = {}
local out = Models.enforce_context_budget({{role="system",content=string.rep("x",120)},
    {role="user",content=string.rep("x",200)},{role="assistant",content=string.rep("x",200)}},
    {openai_max_context=100,openai_max_tokens=20,inspection=trace})
assert(#out==2 and trace.estimated==80 and not trace.budget_exceeded)
Models.enforce_context_budget({{role="user",content="abc"}},{openai_max_context=4,openai_max_tokens=4,inspection=trace})
assert(trace.budget_exceeded and trace.budget==0)
assert(Models.expand_macros("<CHAR>",{char="Ada"})=="Ada")
assert(Models.expand_macros("{{CHAR}} {{charIfNotGroup}} {{ISODATE}}",
    {char="Ada",group="Ada, Bia"}) == "Ada Ada, Bia "..os.date("%Y-%m-%d"))
local f={name="Ada",mes_example="<START>\n{{user}}: Hello\n{{char}}: Hi"}
slot("dialogueExamples",{marker=true})
slot("extras",{content="{{lastUserMessage}} {{outlet::scene}}"})
local rows=Models.build_messages(f, "", history, {preset=preset,user_name="Jo",
    wi_slots={note_before="world-note",outlets={scene="castle"}}})
local mapped={}
for _,m in ipairs(rows) do mapped[m.content]=m end
assert(mapped["Hello"].name=="example_user" and mapped.Hi.name=="example_assistant")
assert(mapped["C castle"] and mapped["world-note"])
assert(Group.card({generation_mode=1,generation_mode_join_prefix="{{char}} <FIELDNAME>: ",
    generation_mode_join_suffix=";"},{id="a"},{{id="a",name="Ada",description="tea"}}).description=="Ada Description: tea;")
assert(Models.expand_macros([[{{RANDOM::arrive\, today}}]])=="arrive, today")
assert(Models.expand_macros("{{pick::12:30}}")=="12:30")
local options = "{{PICK::first, second}} {{PICK::first, second}}"
local picks = Models.expand_macros(options, {pick_seed="stable"})
assert(picks:match("^%a+ %a+$") and picks==Models.expand_macros(options,{pick_seed="stable"}))
print("Prompt parity checks passed.")
