-- A partial last row must neither cover nor intercept a pinned primary.
local pixels,rows={},{}
local function paint(y,h,color) for i=math.max(0,y),math.min(239,y+h-1) do pixels[i]=color end end
local function hit(v,o) table.insert(v.hitboxes,{y=o.y,h=o.h,label=o.id}) end
package.loaded["ktui/primitives"]={rect=function(_,_,y,_,h,color) paint(y,h,color) end}
package.loaded["ktui/theme"]={bg="paper",btn_h=function()return 40 end}
package.loaded["ktui/kit"]={u=function(n)return n end,pad=function()return 10 end,row_h=function()return 80 end,
    row=function(v,_,o) paint(o.y,o.h,"row");hit(v,o) end,
    button=function(v,_,o) paint(o.y,o.h,"primary");hit(v,o) end}
package.loaded["ktui/canvas"]={}
package.loaded["ktui/scroll"]={scrolled_list_var=function(_,_,list,_,y,_,h,_,_,draw)
    local start=y-20
    for _,item in ipairs(list) do if start<y+h then draw(item,start) end;start=start+item.h end
    return 42
end}
package.loaded["kt/platform/extensions"]={screen=function()return {build=function()return rows end}end}
package.loaded["ktui/ext_spec"]={}
package.loaded["kt/core/i18n"]={t=function(s)return s end}
for i=1,3 do rows[i]={kind="row",title=tostring(i),on_tap=function()end} end
rows[4]={kind="primary",label="Apply",on_tap=function()end}
local view={app={state={}},hitboxes={}}
assert(require("ktui/screens/extension").draw(view,{},0,10,200,220,0)==42)
local footer=230-50-16
assert(pixels[footer+10]=="primary" and pixels[footer+1]=="paper","overpainted footer")
assert(view.hitboxes[#view.hitboxes].label=="ext:primary","footer hit priority")
for i=1,#view.hitboxes-1 do local r=view.hitboxes[i];assert(r.y>=10 and r.y+r.h<=footer,"overflowing row hitbox") end
print("Extension primary: fixed footer pixels and visible row touch bounds passed")

-- Measured rows can be taller than the whole reader; in a page with a
-- pinned footer all pixels, not only snapped row starts, must be reachable.
package.loaded.device={screen={}}
local Scroll=dofile("ktui/scroll.lua")
local offsets={}
local app={state={scroll=offsets},scroll_key=function()return "page" end}
local items={{h=50},{h=280},{h=60},{h=60}}
local function scroll_to(offset,free)
    return Scroll.scrolled_list_var({app=app},{},items,0,0,200,180,offset,0,function()end,free)
end
assert(scroll_to(130)==270 and offsets.page==50) -- legacy item snapping
assert(scroll_to(130,true)==270 and offsets.page==130,"could not read middle of tall row")
assert(scroll_to(270,true)==270 and offsets.page==270,"could not reach last controls")
print("Extension primary: full range scroll with oversized rows passed")

-- The extension page always paints Theme.bg; paragraph widgets need the
-- same explicit background, otherwise inverted app palettes use white ink
-- on the native TextBoxWidget's default white backing store.
local primitive=package.loaded["ktui/primitives"]
local theme=package.loaded["ktui/theme"]
local measured,painted
primitive.paragraph_height=function(_,_,_,opts) measured=opts and opts.bgcolor;return 24 end
primitive.paragraph=function(_,_,_,_,_,_,_,opts) painted=opts and opts.bgcolor end
theme.bg="inverted-paper"
rows={{kind="text",text="Readable proposal"}}
require("ktui/screens/extension").draw({app={state={}},hitboxes={}}, {},0,10,200,220,0)
assert(measured==theme.bg and painted==theme.bg,"extension paragraph background must match its surface")
print("Extension paragraph: measured and painted background follows the active palette")
