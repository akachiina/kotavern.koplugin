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
    face=function()return {hash="small"..font} end,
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

-- The optical alignment probe uses only geometry. Palette changes must not
-- affect its bearings, or change which colours paint the actual screen.
local Theme, Icons = package.loaded["ktui/theme"], package.loaded["ktui/icons"]
local probes, freed, reads, text_tops, icon_tops = 0, 0, 0, {}, {}
local fail_read=false
local BB = { COLOR_BLACK = 0, COLOR_WHITE = 255, COLOR_DARK_GRAY = 85 }
function BB.new(w, h)
    probes = probes + 1
    local buf={w=w,h=h,fill=noop,free=function()freed=freed+1 end,rows={}}
    function buf:getPixel(x,y)
        assert(x>=0 and x<w and y>=0 and y<h)
        if fail_read then error("unavailable probe") end
        reads=reads+1
        return {getR=function()return self.rows[y] or 255 end}
    end
    return buf
end
package.loaded["ffi/blitbuffer"]=BB
function P.paragraph(buf,s,_,y,_,_,_,opts)
    if buf.rows then
        if s:find("%S") then buf.rows[4]=opts.color; buf.rows[20]=opts.color end
    else
        assert(opts.color==Theme.muted)
        text_tops[#text_tops+1]=y
    end
end
function Icons.draw(buf,_,_,y,_,opts)
    if buf.rows then
        local ink=opts.invert and 255 or opts.color
        buf.rows[2]=ink; buf.rows[18]=ink
    else
        assert(opts.color==Theme.muted)
        icon_tops[#icon_tops+1]=y
    end
end
local sample={x=0,y=0,w=320,h=400,icon="user",text="a\nb"}
local function paint() W.empty_state(view,bb,sample) end
Theme.muted=204
paint()
assert(probes==2 and reads>0)
Theme.muted=85
paint()
assert(probes==2 and text_tops[1]==text_tops[2] and icon_tops[1]==icon_tops[2])
assert(text_tops[1]+4-(icon_tops[1]+18)==11,"preserve 10 blank rows between ink")
sample.w=324
paint()
assert(probes==3,"text width matters even at the same line count")
sample.icon=nil
sample.text="   "
paint()
local blank_reads=reads
for _=1,128 do paint() end
assert(probes==4 and reads==blank_reads,"do not rescan whitespace on repaint")
sample.text="retry"
fail_read=true
paint()
assert(freed==probes,"temporary probe must be freed on failure")
fail_read=false
paint(); paint()
assert(probes==6 and freed==6,"retry failed probes, cache the success")
print("Empty-state ink bounds are palette-independent and cache blank results")
