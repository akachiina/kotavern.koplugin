-- Layout regression: before the fix the second destination disappeared when
-- the two localized labels could not share a row at the user's font size.
local drawn = {}
local function paint(_, text, x, y, w, h, role)
    drawn[#drawn+1] = {text=text,role=role,w=w}
end
package.loaded["ktui/primitives"] = {
    text_size=function(text) return {w=#text * 3} end,
    vcenter_text=paint, center_text_box=paint, rect=function() end,
    hit=function(view,x,y,w,h,fn,id) view[id]={x=x,y=y,w=w,h=h,fn=fn} end,
}
package.loaded["ktui/theme"] = {scale=function(x)return x end,line_h=function()return 20 end}
package.loaded["ktui/widgets"] = {}
local Kit=require("ktui/kit")
local selected
local function render(width,active,has_last,keep_all)
    drawn={}
    local items={{label="Current estimate",compact_label="Preview",active=active=="current",id="current",
        on_tap=function()selected="current"end}}
    if has_last then items[2]={label="Last request",compact_label="Request",active=active=="last",id="last",
        on_tap=function()selected="last"end} end
    local view={}
    assert(Kit.tabs(view,{}, {x=0,y=20,w=width,items=items,keep_all=keep_all})==Kit.tabs_h())
    return view
end
for _,active in ipairs({"current","last"}) do
    local view=render(300,active,true,true)
    assert(view.current and view.last,"both destinations must be reachable")
    assert(view.current.x+view.current.w < view.last.x and view.last.x+view.last.w<=300)
    assert(drawn[1].text=="Preview" and drawn[2].text=="Request")
    assert(drawn[active=="current" and 1 or 2].role=="control_bold")
    view.current.fn();assert(selected=="current");view.last.fn();assert(selected=="last")
end
local wide=render(700,"last",true,true)
assert(wide.current and wide.last and drawn[1].text==Kit.caps_text("Current estimate"))
local first=render(300,"current",false,true)
assert(first.current and not first.last and drawn[1].text==Kit.caps_text("Current estimate"))
local legacy=render(300,"current",true,false)
assert(legacy.current and not legacy.last and drawn[1].text==Kit.caps_text("Current estimate"))
print("Adaptive context tabs: both states, full-width labels and unchanged default layout passed")
