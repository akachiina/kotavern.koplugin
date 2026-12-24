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
package.loaded["ktui/widgets"] = {fit_text=function(s,w) return s:sub(1,math.floor(w/3)) end}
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

-- The host can opt into its normal action sheet rather than lose a tab.
-- Keep the checked option and reuse the callbacks, including overflow actions.
local opened
package.loaded["ktui/sheets"] = {show=function(app, opts) opened = opts end}
local function filters(w)
    local view={app={}}
    Kit.tabs(view, {}, {x=0,y=0,w=w,sheet_title="Filter",items={
        {label="Most recently created",active=true,id="recent",on_tap=function()selected="recent"end},
        {label="All character conversations",id="characters",on_tap=function()selected="characters"end},
        {label="Favorite conversations",id="favorites",on_tap=function()selected="favorites"end},
    },actions={
        {label="Search all",id="search",on_tap=function()selected="search"end},
        {label="View options",id="view",on_tap=function()selected="view"end},
    }})
    return view
end
local full=filters(1200)
assert(full.recent and full.characters and full.favorites and full.search and full.view and not full["tabs:choices"])
local narrow=filters(300)
assert(narrow["tabs:choices"] and narrow.search and narrow.view and not narrow.recent)
assert(narrow["tabs:choices"].x+narrow["tabs:choices"].w <= narrow.search.x)
narrow["tabs:choices"].fn()
assert(#opened.actions==3 and opened.actions[1].checked and not opened.actions[2].checked)
opened.actions[2].on_tap()
assert(selected=="characters")
local compact=filters(180)
assert(compact["tabs:choices"] and not compact.search and not compact.view)
compact["tabs:choices"].fn()
assert(#opened.actions==5)
opened.actions[4].on_tap()
assert(selected=="search")
print("Host tabs: normal, checked sheet and side actions retained at overflow")
