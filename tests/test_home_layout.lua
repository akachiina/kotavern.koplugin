-- Exercise the real Home/widget geometry with deterministic font metrics.
-- Native SDL interaction is tested separately; these catch clipping and paint/
-- hitbox divergence before those slower tests.
local noop=function()end
local text, font={},32
local function width(s,role)
    return #s * (role == "label" and 4 or math.floor(font * .55))
end
local P=setmetatable({
    text_size=function(s,_,role)return {w=width(s,role)}end,
    text=function(_,s,x,y,w,role)
        text[#text+1]={text=s,x=x,y=y,w=math.min(width(s,role),w),h=font+2,role=role}
    end,
    paragraph_line_count=function()return 3 end,
    paragraph_height=function()return 3*(font+2)end,
    hit=function(view,x,y,w,h,cb,id)
        view.hitboxes[#view.hitboxes+1]={x=x,y=y,w=w,h=h,callback=cb,label=id}
    end,
},{__index=function()return noop end})
package.loaded["ktui/primitives"]=P
package.loaded["ktui/theme"]={
    scale=function(x)return x end,
    line_h=function()return font+2 end,
    btn_h=function()return font+20 end,
    get_theme=function()return "light" end,
}
package.loaded["ktui/icons"]={
    text_size=function(_,n)return {w=n,h=n}end,
    draw=function(_,_,_,_,n)return {w=n,h=n}end,
}
package.loaded["ktui/geom"]={}
package.loaded["ktui/cards"]={}
package.loaded["ktui/thumbs"]={}
package.loaded["ktui/scroll"]={set_list_bounds=noop}
package.loaded["kt/core/util"]={age=function()return "minutes",2 end}
package.loaded["kt/core/i18n"]={t=function(s)return s end}
local W=require("ktui/widgets")
local Home=require("ktui/screens/home")
local bb={viewport=function()return {free=noop}end}
local called={}
local view={hitboxes={}}
local function option(y,h,scroll)
    view.hitboxes={}
    return W.empty_state(view,bb,{
        x=113,y=y,w=500,h=h,fit_actions=true,scroll=scroll,
        icon="user",text="Wrapped empty-state text",
        action={label="Import card",icon="plus",on_tap=function()called[1]=true end},
        secondary={label="Create",icon="edit",on_tap=function()called[2]=true end},
    })
end
local function check_hits(y,h)
    assert(#view.hitboxes==2,"both actions are visible")
    for _,b in ipairs(view.hitboxes)do
        assert(b.x>=113 and b.x+b.w<=613 and b.y>=y and b.y+b.h<=y+h)
        assert(b.h==font+20,"full touch target")
        b.callback()
    end
    assert(called[1] and called[2])
end
assert(option(350,250)==0)
check_hits(350,250)
-- There is no room for even the condensed paragraph + action row.
local overflow=option(200,80,0)
assert(overflow>0)
for _,b in ipairs(view.hitboxes)do assert(b.y>=200 and b.y+b.h<=280) end
assert(option(200,80,999)==overflow)
check_hits(200,80)
local function overlap(a,b)
    return a.x+a.w>b.x and b.x+b.w>a.x and a.y+a.h>b.y and b.y+b.h>a.y
end
view.app={
    state={settings={dashboard_view="grid"},chats_index={{character_name=string.rep("Character ",10),modified=os.time()-120,callback=function()called[3]=true end}}},
    default_connection=function()return {}end,
    dashboard_items=function()return {}end,
}
for _,w in ipairs({450,650}) do
    view.hitboxes={};text={}
    Home.draw(view,bb,150,50,w,520,0)
    local resume
    for _,b in ipairs(view.hitboxes) do if b.label=="home:resume" then resume=b end end
    assert(resume and resume.x>=150 and resume.x+resume.w<=150+w)
    assert(text[1].role=="label" and text[2].role=="name")
    assert(not overlap(resume,text[1]) and not overlap(resume,text[2]),"resume covers text")
    resume.callback();assert(called[3])
end
print("Home measured CTA, clipped scroll fallback and non-overlapping Resume passed")
