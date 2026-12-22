-- Public-API consumer's pure geometry and catalog regression tests.
local Stage = dofile("extensions/visual_novel/stage.lua")
local Assets = dofile("extensions/visual_novel/assets.lua")
local checks = 0
local function check(ok, label)
    assert(ok, label)
    checks=checks+1
end
for _,size in ipairs{{600,668},{668,532},{320,480},{960,1280}} do
    for _,axis in ipairs{"horizontal","vertical"} do
        for _,matte in ipairs{0,5,15} do
            for _,nvl in ipairs{false,true} do
                local o={matte=matte,matte_axis=axis,nvl=nvl,scale=150,focus=true,persona_visible=true}
                local g=Stage.layout(size[1],size[2],o)
                check(g.x>=0 and g.y>=0 and g.x+g.w<=size[1] and g.y+g.h<=size[2],"matte bounds")
                check(g.dx>=g.x and g.dy>=g.y and g.dx+g.dw<=g.x+g.w and g.dy+g.dh<=g.y+g.h,"dialogue bounds")
                local a,b=Stage.sprites(g,o,false,true)
                for _,slot in ipairs{a,b} do
                    check(slot.x>=g.x and slot.y>=g.y and slot.x+slot.w<=g.x+g.w and slot.y+slot.h<=g.y+g.h,"sprite bounds")
                end
                check(a.active and not b.active,"assistant layering")
                a,b=Stage.sprites(g,o,true,true)
                check(not a.active and b.active,"persona layering")
                o.persona_visible=false
                check(select(2,Stage.sprites(g,o,true,true))==nil,"persona hidden")
            end
        end
    end
end
local x,y,w,h=Stage.fit({w=400,h=800},0,0,600,500)
check(w==250 and h==500 and x==175 and y==0,"aspect ratio")
check(Assets.valid_pack("Aurora/winter") and Assets.valid_pack("Aqua"),"costume paths")
for _,bad in ipairs{"../private","a/../private","/x","a//b","a/","a\\b",".hidden"} do
    check(not Assets.valid_pack(bad),"reject traversal or ambiguous pack")
end
local a,b,c={path="a"},{path="b"},{path="c"}
local bucket={neutral=a,["joy-1"]=b,["joy-2"]=c}
local ids={"neutral","joy-1","joy-2"}
check(Assets.known(bucket,ids,"joy"),"base expression from variants")
check(not Assets.known(bucket,ids,"../../private"),"reject model path")
check(Assets.resolve(bucket,ids,"joy","neutral",1)==b,"select first variant")
check(Assets.resolve(bucket,ids,"joy","neutral",2)==c,"select second variant")
check(Assets.resolve(bucket,ids,"absent","neutral",1)==a,"fallback")
print("Visual Novel stage:",checks,"checks passed")
