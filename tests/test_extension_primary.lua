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

-- A public canvas paragraph uses the same paper and ink as declarative text.
package.loaded["ktui/canvas"].units=function()return 1,math.floor end
primitive.paragraph=function(_,_,_,_,_,_,_,opts) painted=opts and opts.bgcolor;return {w=80,h=24} end
painted=nil
rows={{kind="canvas",paint=function(p) p.paragraph("Choice",0,0,80,24,"serif") end}}
require("ktui/screens/extension").draw({app={state={}},hitboxes={}}, {},0,10,200,220,0)
assert(painted==theme.bg,"inverted canvas paragraph must use theme paper")

-- Collections reuse the pager and do not build off-page rows. Test with a
-- non-zero surface origin; clipped custom cells must not steal adjacent taps.
do
    local ui = require("ktui/screens/extension")
    local kit, registry = package.loaded["ktui/kit"], package.loaded["kt/platform/extensions"]
    package.loaded["ktui/scroll"].scrolled_list_var = Scroll.scrolled_list_var
    package.loaded["ktui/canvas"].units = function()return 1,math.floor end
    primitive.hit = function(v,x,y,w,h,fn,id)
        table.insert(v.hitboxes, {x=x,y=y,w=w,h=h,id=id,fn=fn})
    end
    kit.row = function(v,_,o) primitive.hit(v,o.x,o.y,o.w,o.h,o.on_tap,o.id) end
    kit.pager_h = function() return 40 end
    kit.pager = function(v,_,o) v.content_pager=o end
    local errors=0
    primitive.center_text_box = function()errors=errors+1 end
    local models, built={},{}
    for i=1,400 do models[i]=i end
    local collection={kind="collection",key="one",items=models,columns=3,min_width=90}
    collection.render=function(n,i)
        assert(n==i)
        built[#built+1]=i
        if i==1 or i==2 then
            return {kind="canvas",paint=function(p)
                p.tap(-10,-10,p.w+20,p.h+20,function()end,"tile")
                if i==2 then error("broken extension item") end
            end}
        end
        return {kind="row",title=tostring(i),on_tap=function()end}
    end
    local spec={id="ext.catalog",build=function()return {collection} end}
    local app={state={extension_screen=spec.id,scroll={}},scroll_key=function()return "fixture" end,refresh=function()end}
    local view={app=app}
    registry.screen=function(id) if id==spec.id then return spec end end
    local bb={viewport=function(_,x,y,w,h)
        assert(x>=12 and y>=15 and w>0 and h>0)
        return {}
    end}
    local function draw(w)
        built,view.hitboxes,view.content_pager={},{},nil
        ui.draw(view,bb,12,15,w or 360,240,0)
        return view.content_pager
    end
    local pager=draw()
    assert(#built==6 and built[6]==6 and pager.pages==67 and pager.page==1)
    assert(errors==1 and #view.hitboxes==5,"failed cell left touch targets")
    local cell=view.hitboxes[1]
    assert(cell.x==22 and cell.y==15 and cell.w==108 and cell.h==80,"unbounded cell hit")
    pager.on_page(67)
    pager=draw()
    assert(pager.page==67 and built[1]==397 and #built==4,"incomplete final grid row")
    collection.items={1,2,3,4,5,6,7}
    assert(draw().page==2 and built[1]==7,"shrinking must clamp the active page")
    local stale=view.content_pager
    collection.key="filtered"
    assert(draw().page==1)
    stale.on_page(2)
    assert(draw().page==1,"stale gesture target changed the new query")
    collection.items={}
    assert(not draw() and #built==0 and #view.hitboxes==0)
    collection.items=models
    local narrow=draw(150)
    assert(narrow.page==1 and #built==2 and narrow.pages==200,"one-column reflow")
    print("Extension collections: lazy cells, paging, filtering, resize, clipping and error isolation passed")
end

-- A dynamic getter failing in a normal component must not propagate into
-- ReaderUI or leave the partially drawn screen's controls active.
do
    local ui=require("ktui/screens/extension")
    local spec={id="bad",build=function()return {
        {kind="row",title="First",on_tap=function()error("stale hit")end},
        {kind="row",title="Broken",value=function()error("getter failed")end}
    }end}
    package.loaded["kt/platform/extensions"].screen=function()return spec end
    local app={state={extension_screen=spec.id,scroll={}},scroll_key=function()return "test" end}
    local view={app=app,hitboxes={{label="existing_host_control"}}}
    local message
    primitive.paragraph=function(_,str)message=str;return {w=1,h=1}end
    assert(ui.draw(view,{},0,0,200,220,0)==0)
    assert(message and message:match("getter failed"))
    assert(#view.hitboxes==1 and view.hitboxes[1].label=="existing_host_control")
    assert(not view.ext_canvas and not view.content_pager and not view.list_bounds)
    print("Extension renderer: dynamic getter errors clear stale hits; host Back survives")
end
