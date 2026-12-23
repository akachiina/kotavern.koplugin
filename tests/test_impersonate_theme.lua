-- Theme geometry and host dispatch only; no KOReader or generation required.
local Grid = require("kt/platform/theme_grid")
local shell = { cols={64,"1fr"}, rows={"1fr",72},
    areas={{"messages","messages"},{"impersonate","composer"}},
    style={impersonate={icon="edit"}} }
assert(not Grid.validate_shell(shell))
local rects = Grid.shell(shell,600,720,function(v)return v end,{})
assert(rects.impersonate.x==0 and rects.impersonate.w==64 and rects.composer.x==64)
shell.style.impersonate.icon="../invalid"; assert(Grid.validate_shell(shell))
shell.style={}; shell.areas[2]={"composer","composer"}
assert(not Grid.validate_shell(shell) and not Grid.shell(shell,600,720,function(v)return v end,{}).impersonate)
local bar={cols={"1fr","1fr","1fr"},rows={"1fr"},areas={{"write","impersonate","menu"}}}
bar.style={write={icon="edit"},impersonate={icon="user"}}
assert(not Grid.validate_surface(bar,"bar"))
bar.style.write.icon="../edit";assert(Grid.validate_surface(bar,"bar"))
bar.style.write.icon="edit"
local seen={}
Grid.compile_surface(bar,"bar")({w=600,h=80,slot=function(id,x,_,w) seen[id]={x=x,w=w} end})
assert(seen.impersonate.x==200 and seen.impersonate.w==200)
local original=Grid.default("bar")
for _,r in ipairs(original.areas) do for _,id in ipairs(r) do assert(id~="impersonate") end end
package.loaded["kt/core/i18n"]={t=function(t)return t end}
local Bar=require("kt/modes/book/bar"); local calls=0
local app={state={},impersonate=function()calls=calls+1 end}
Bar.run(app,"impersonate");app.state.is_generating=true;Bar.run(app,"impersonate")
app.state.is_generating=false;app.state.extension_session={};Bar.run(app,"impersonate");assert(calls==1)
print("Impersonation theme slots and dispatch: passed")
