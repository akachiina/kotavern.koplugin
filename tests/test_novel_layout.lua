-- Shipped defaults change, not the meaning of an author's saved theme.
local Look = require("kt/modes/book/theme")
local function preset(id)
    for _, p in ipairs(Look.BUILTINS()) do if p.id == id then return p.theme end end
end
local novel = assert(preset("builtin:novel"))
local saved = Look.normalize({avatars="small", page_break=true})
assert(novel.avatars=="none" and not novel.page_break and saved.avatars=="small" and saved.page_break)
local themes={}
dofile("extensions/luathemes/init.lua")({
    t=function(s)return s end, themes={
        register=function(t)themes[t.id]=t end,
        defaults=function()return {style={}} end,
        surface=function()return function()end end,
    },
})
local romance=themes.romance.book
assert(romance.look.avatars=="none" and romance.look.page_break==false)
package.loaded["kt/files/storage"]={data_dir=function()return "."end}
package.loaded["ffi/util"]={template=function(s)return s end}
package.loaded["kt/core/i18n"]={t=function(s)return s=="You" and "Você" or s end}
local Book=require("kt/modes/book/book")
local messages={
    {role="assistant",name="Mara",content="First line.",send_date=1},
    {role="user",content="Second line.",send_date=2},
    {role="assistant",name="Mara",content="Third line.",send_date=5000},
}
local function count(s,pat) local _,n=s:gsub(pat,"");return n end
local function check(theme,hooks,image)
    local d={messages=messages,theme=theme,lua_theme=hooks,character_name="Mara",
        character_image=image and "extensions/luathemes/icon.png" or nil}
    local html=Book.build(d)
    assert(count(html,'<img class="cover%-img"')==(image and 1 or 0))
    assert(not html:find('<img class="avatar"') and not html:find('style="page%-break%-before: always;'))
    assert(count(html,'href="kt:msg/%d+"')==3 and html:find("Você",1,true))
    d.persona_name="You";assert(Book.build(d):find(">You<",1,true))
    d.cover_only=true
    local cover=Book.build(d)
    assert(cover:find('class="cover',1,true) and not cover:find('id="m1"',1,true))
    assert(not cover:find('href="kt:msg/') and not cover:find('<div class="colophon">',1,true))
    assert(count(cover,'<img class="cover%-img"')==(image and 1 or 0))
    return html
end
-- Use an actual shipped file so the same file-existence path runs as on device.
assert(io.open("extensions/luathemes/icon.png","rb")):close()
check(novel,nil,true);check(novel,nil,false)
for _,base in ipairs({novel,preset("builtin:compact")}) do
    local look=Look.normalize(base)
    for k,v in pairs(romance.look) do look[k]=v end
    local hooks={failures=0,cover={fn=romance.cover,failures=0},separator={fn=romance.separator,failures=0}}
    local html=check(look,hooks,true)
    assert(count(html,'<p class="rom%-sep">')==1 and not html:find('<p class="rom%-chap">'))
    check(look,hooks,false)
end
print("Native and Lua novel: cover, continuity, speaker identity, links and custom settings passed")

-- Exercise both renderers without initializing a framebuffer.
for _, name in ipairs({"primitives","kit","theme_composer","theme","icons","widgets","images"}) do
    package.loaded["ktui/" .. name] = {}
end
package.loaded["kt/core/i18n"].t = function(s)
    return ({["[Image: %s]"]="[Imagem: %s]", Image="Imagem"})[s] or s
end
package.loaded["ktui/md"] = nil
local Md = require("ktui/md")
local Bubbles = require("ktui/chat_bubbles")
local url = "https://example.org/map"
for _, case in ipairs({
    {"![Mapa & A](" .. url .. ")", "Mapa &amp; A", true},
    {"Veja ![](" .. url .. ") hoje.", "Imagem", true},
    {'<img alt="A & B" src="' .. url .. '">', "A &amp; B", true},
    {'<img alt="" src="' .. url .. '">', "Imagem", true},
    {'<img alt="A & B">', "A &amp; B", false},
}) do
    local html = Bubbles.encode_html(case[1])
    assert(html:find("[Imagem: " .. case[2] .. "]", 1, true),html)
    assert((html:find('href="' .. url .. '"', 1, true) ~= nil) == case[3])
end
assert(Md.parse('<img alt="A & B">')[1].text=="[Imagem: A & B]")
assert(Md.parse('<img alt="">')[1].text=="[Imagem: Imagem]")
assert(Md.parse('![Lago](' .. url .. ')')[1].url==url)
print("Localized text-image labels preserve escaping, links and fallback")
