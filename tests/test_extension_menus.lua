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
print("Extension menu composition: "..n.." checks passed")
