-- Public participant snapshots only; no KOReader/runtime dependencies.
local Cast = dofile("extensions/visual_novel/cast.lua")
local Stage = dofile("extensions/visual_novel/stage.lua")

local count = 0
local function check(ok, why)
    assert(ok, why)
    count = count + 1
end

local participants = {
    {id="user",role="user",name="Reader"},
    {id="a",role="assistant",name="Aqua",portrait="a.png",active=true},
    {id="b",role="assistant",name="Marine"},
    {id="c",role="assistant",name="Fubuki"},
    {id="d",role="assistant",name="Marine"},
    {id="e",role="assistant",name="Mio",muted=true},
    {id="f",role="assistant",name="Suisei"},
    {id="g",role="assistant",name="Korone"},
}
local function member(actors,id)
    for _,actor in ipairs(actors) do if actor.id==id then return actor end end
end
local user={role="user",name="Reader"}
local speaker={role="assistant",speaker_id="c",name="Fubuki"}
check(Cast.speaker(participants,user)=="user","user identity")
check(Cast.speaker(participants,speaker)=="c","stable speaker identity")
check(Cast.speaker(participants,{role="assistant",name="Fubuki"})=="c","legacy unique name")
check(Cast.speaker(participants,{role="assistant",name="Marine"})==nil,"ambiguous legacy name not guessed")
check(Cast.speaker(participants,{role="assistant",speaker_id="missing",name="Aqua"})==nil,"removed member not misattributed")
check(Cast.speaker(participants,{role="assistant",name="pending",is_streaming=true})=="a","streaming current speaker")
check(Cast.speaker(participants,{role="system",name="Aqua"})==nil,"system has no speaker")

local recent=Cast.recency(participants,{
    {role="assistant",speaker_id="b"},user,{role="assistant",speaker_id="f"},speaker,
},20)
check(recent.b==20 and recent.user==21 and recent.f==22 and recent.c==23,"chronological bounded batch")
check(Cast.recency(participants,{{role="assistant",speaker_id="c"}},4,recent).c==23,"older batch does not regress recency")
local selected=Cast.select(participants,speaker,{auto_hide=true,max_actors=3,persona_visible=true},recent)
check(#selected==3 and selected[1].id=="user" and selected[2].id=="c" and selected[3].id=="f",
    "recency limit in stable participant order")
check(member(selected,"c").active and not member(selected,"f").active,"correct active flags")
check(participants[2].active and participants[4].active==nil,"participant inputs immutable")
local hidden=Cast.select(participants,speaker,{auto_hide=true,max_actors=3,persona_visible=false},recent,{c=false,e=true})
check(#hidden==3 and not member(hidden,"c") and member(hidden,"e") and member(hidden,"f") and member(hidden,"b"),"explicit hide/pin and Persona option")
local early=Cast.select(participants,speaker,{auto_hide=true,max_actors=4,persona_visible=true},{})
check(#early==4 and member(early,"c"),"fill early chat cast")
check(#Cast.select(participants,speaker,{auto_hide=false,max_actors=2},recent)==6,"hard e-ink bound with auto-hide off")
check(#Cast.select(participants,speaker,{auto_hide=true,max_actors=100},recent)==6,"clamp oversized cap")
check(#Cast.select(participants,speaker,{auto_hide=true,max_actors=0},recent)==1,"clamp zero cap")
local one={participants[1],participants[2]}
check(#Cast.select(one,{role="assistant",name="Aqua"},{auto_hide=true,persona_visible=true})==1,"old one-character auto-hide")
check(#Cast.select(one,user,{auto_hide=true,persona_visible=true})==2,"old user-speaking Persona")
check(#Cast.select(one,user,{auto_hide=false,persona_visible=false})==1,"Persona globally disabled")
check(#Cast.select({},speaker,{})==0,"no participants")

for _,size in ipairs{{600,668},{668,532},{320,480},{960,1280}} do
    for _,axis in ipairs{"horizontal","vertical"} do
        local opts={matte=10,matte_axis=axis,scale=130,focus=true,persona_visible=true}
        local g=Stage.layout(size[1],size[2],opts)
        for _,message in ipairs{user,{role="assistant",speaker_id="a"}} do
            local pair=Cast.select(one,message,opts)
            local original_main,original_persona=Stage.sprites(g,opts,message.role=="user",true)
            local actual=Stage.cast(g,opts,pair)
            check(#actual==2 and actual[2].active,"focused actor rendered last")
            for _,slot in ipairs(actual) do
                local expected=slot.actor.id=="user" and original_persona or original_main
                check(slot.x==expected.x and slot.y==expected.y and slot.w==expected.w and slot.h==expected.h,
                    "exact original two-sprite geometry")
            end
        end
        opts.persona_visible=false
        local solo=Stage.cast(g,opts,Cast.select(one,user,opts))
        local original=Stage.sprites(g,opts,true,false)
        check(#solo==1 and solo[1].x==original.x and solo[1].y==original.y
            and solo[1].w==original.w and solo[1].h==original.h,"exact original solo geometry")
        opts.persona_visible=true
        local group=Cast.select(participants,speaker,opts,recent)
        local slots=Stage.cast(g,opts,group,{c={x=0,y=25,scale=150},f={x=100,y=100,scale=50}})
        check(#slots==6 and slots[#slots].actor.id=="c","group actor drawing order")
        for _,slot in ipairs(slots) do
            check(slot.x>=g.x and slot.y>=g.y and slot.x+slot.w<=g.x+g.w
                and slot.y+slot.h<=g.y+g.h and slot.w>0 and slot.h>0,"custom and automatic slots in bounds")
            if slot.actor.id=="c" then check(slot.x==g.x and slot.y==g.y,"left/top clamped") end
            if slot.actor.id=="f" then check(slot.x+slot.w==g.x+g.w and slot.y+slot.h==g.y+g.h,"right/bottom anchored") end
        end
        local normal=Stage.layout(size[1],size[2],opts)
        opts.dialogue_percent=70
        local larger=Stage.layout(size[1],size[2],opts)
        check(larger.dh>=normal.dh and larger.dy>=larger.y,"Sheld height increased")
        opts.dialogue_percent=25
        local compact=Stage.layout(size[1],size[2],opts)
        check(compact.dh<=larger.dh,"Sheld compact height")
        opts.min_dialogue_h=2000
        local large_font=Stage.layout(size[1],size[2],opts)
        check(large_font.dy>=large_font.y and large_font.dy+large_font.dh<=large_font.y+large_font.h,"adaptive font minimum bounded")
    end
end
check(Stage.fit({w=0,h=100},0,0,100,100)==nil,"invalid image dimensions")
print("Visual Novel cast:",count,"checks passed")
