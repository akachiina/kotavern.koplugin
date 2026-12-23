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
print("Prompt parity checks passed.")
