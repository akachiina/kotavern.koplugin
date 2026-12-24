-- Native menu composition without UI or network. Synthetic ids and callbacks.
local Menu = require("kt/platform/ext_menu")
local n, taps, current = 0, 0, true
local function check(v, label) assert(v, label); n = n + 1 end
local function tap() taps = taps + 1 end
local ctx = {owner="writer", profile="author", session_id="1", path="a"}
local quick = {{id="first", label="First", icon="edit", on_tap=tap}}
local rows = {{header=true,id="section",label="Section"},{id="native",label="Native",enabled=false,on_tap=tap}}
local extra = { {id="writer.review", owner="writer", label="Review", on_tap=tap},
    {id="other.secret",owner="other",label="Other",on_tap=tap} }
local function patch(fn, owner, profile, scope)
    return {fn=fn, owner=owner or "writer", failures=0, profile=profile, scope=scope or "owned"}
end
local function compose(patches)
    return Menu.compose(patches,ctx,quick,rows,extra,function() return current end)
end
local forbidden = patch(function() error("foreign owner") end,"other")
local wrong_profile = patch(function() error("wrong profile") end,nil,"test")
local normal = patch(function() error("not a roleplay chat") end,nil,nil,"chat")
local order = {}
local q, r = compose({forbidden,wrong_profile,normal,patch(function(c,m)
    check(not m.quick[1].on_tap and not m.sections[1].items[1].run,"detached descriptors")
    check(c.owner == ctx.owner and c.session_id == "1","scoped context"); c.owner="not the owner"
    table.insert(order, "producer")
    m.quick = {{id="writer.review", label="Project", icon="folder"}}
    m.sections = {{id="writer.section",label="Actions",items={{id="native",label="Updated",enabled=true}}}}
end), patch(function(_,m) table.insert(order, "observer"); check(m.quick[1].label=="Project","composition"); return m end)})
check(#order==2 and forbidden.failures==0 and wrong_profile.failures==0 and normal.failures==0,"scope filtering")
check(ctx.owner=="writer" and rows[2].label=="Native","snapshots isolated")
check(#q==1 and q[1].id=="writer.review" and q[1].icon=="folder","add and replace quick")
check(r[1].label=="Actions" and r[2].label=="Updated" and r[2].enabled==false,"native state preserved")
q[1].on_tap(); check(taps==1,"dispatch real handler")
current=false;q[1].on_tap();check(taps==1,"stale sheet")
for _, bad in ipairs({
    function(_,m) m.quick={false} end,
    function(_,m) m.quick[2]=m.quick[1] end,
    function(_,m) m.quick[1].label="discard";error("bad") end,
    function(_,m) m.quick={{id="other.secret"}} end,
    function(_,m) m.quick={{id="native",icon="../host"}};m.sections={} end,
    function(_,m) m.quick[7]={id="bogus"} end,
    function() return false end,
}) do
    local broken=patch(bad)
    q,r=compose({broken})
    check(broken.failures==1 and q[1].label=="First" and r[2].id=="native","bad contribution rolled back")
end
ctx.owner=nil
local global=patch(function(_,m) m.quick={} end,nil,nil,"chat")
q,r=compose({global});check(#q==0 and #r==2,"explicit normal chat scope")
-- The inspector is additive: a builder can customize the five native shortcuts.
local five = {}
for i, id in ipairs({"new","history","context_inspector","branch","impersonate"}) do
    five[i] = {id=id,label=id,on_tap=tap}
end
local rename=patch(function(_,m) m.quick[3].label="Context" end,nil,nil,"chat")
local add_six=patch(function(_,m) m.quick[6]={id="writer.review"} end,nil,nil,"chat")
q,r=Menu.compose({rename,add_six},ctx,five,rows,extra,function()return true end)
check(#q==5 and q[3].label=="Context" and q[5].id=="impersonate" and rename.failures==0,"five native shortcuts compose")
check(add_six.failures==1 and #r==2,"sixth shortcut rejected without dropping five")
print("Extension menu composition: "..n.." checks passed")

-- Optional contributed action visibility. Use a real registry and detached contexts.
package.loaded["kt/files/storage"]={};package.loaded["kt/files/chat_repo"]={};package.loaded["kt/core/i18n"]={t=function(s)return s end}
-- The action registry needs neither filesystem path resolution nor JSON I/O.
package.loaded["kt/core/constants"]={PLUGIN_DIR=".",VERSION="1.0.1"}
package.loaded.json={}
local E=require("kt/platform/extensions")
local A=require("kt/platform/ext_api")
local app={state={settings={},current_chat_path="a"}}
local api=A.build(app,{id="tour",dir="."})
local c,stage,runs={path="a",message_id="m",private={}},true,0
assert(api.has("actions.available") and api.has("ui.form.wrap"))
api.actions.add{id="guard",where={"chat_menu"},label="When ready",available=function(ctx)
    assert(ctx.path=="a" and ctx.message_id=="m" and ctx.private==nil)
    ctx.message_id="other"
    return stage
end,run=function(ctx) assert(ctx.message_id=="m");runs=runs+1 end}
api.actions.add{id="legacy",where={"chat_menu"},label="Always",run=function()end}
api.actions.add{id="bad",where={"chat_menu"},label="Broken",available=function()error("synthetic")end,run=function()error("not visible")end}
local function menu() local m={};for _,action in ipairs(E.actions("chat_menu",c))do m[action.id]=action end;return m end
local entries=menu();assert(entries["tour.guard"] and entries["tour.legacy"] and not entries["tour.bad"])
entries["tour.guard"].on_tap();assert(runs==1 and c.message_id=="m")
stage=false;entries["tour.guard"].on_tap();assert(runs==1 and not menu()["tour.guard"])
assert(not pcall(api.actions.add,{id="non_function",available=true,run=function()end}))
print("available: render/dispatch/mutation/failure/legacy passed")
