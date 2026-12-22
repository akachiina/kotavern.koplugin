-- Geometry for the original Lua/e-ink recreation of a VN stage.
local Stage = {}
local function clamp(n,lo,hi) return math.max(lo,math.min(hi,n)) end

function Stage.layout(w,h,opts)
    local wide=w>h*1.10
    local edge=math.max(8,math.floor(math.min(w,h)*0.025))
    local matte=clamp(tonumber(opts.matte) or 0,0,15)/100
    local mx=opts.matte_axis=="vertical" and math.floor(w*matte) or 0
    local my=opts.matte_axis~="vertical" and math.floor(h*matte) or 0
    local x,y,bw,bh=mx,my,w-2*mx,h-2*my
    local max_box=math.max(1,bh-2*edge)
    local ratio=opts.nvl and 0.70 or (wide and 0.48 or 0.39)
    local percent=tonumber(opts.dialogue_percent)
    if percent and percent>0 then ratio=clamp(percent,25,70)/100 end
    local minimum=math.min(math.max(196,tonumber(opts.min_dialogue_h) or 0),max_box)
    local box_h=clamp(math.floor(bh*ratio),minimum,math.min(max_box,math.max(minimum,bh-76)))
    local dx,dy,dw,dh=x+edge,y+bh-box_h-edge,bw-2*edge,box_h
    return {x=x,y=y,w=bw,h=bh,dx=dx,dy=dy,dw=dw,dh=dh,edge=edge,wide=wide}
end

function Stage.fit(img,x,y,w,h)
    if not img or not img.w or not img.h or img.w<=0 or img.h<=0 or w<=0 or h<=0 then return end
    local ratio=math.min(w/img.w,h/img.h)
    local iw,ih=math.floor(img.w*ratio),math.floor(img.h*ratio)
    if iw<=0 or ih<=0 then return end
    return x+math.floor((w-iw)/2),y+h-ih,iw,ih
end

function Stage.sprites(g,opts,user_speaking,has_persona)
    local scale=clamp((tonumber(opts.scale) or 100)/100,0.5,1.5)
    local height=math.min(g.h,math.floor(g.h*.88*scale))
    local bottom=g.y+g.h
    local both=has_persona and opts.persona_visible
    local function slot(center,active)
        local focus=opts.focus and not active and 0.88 or 1
        local sw=math.min(g.w,math.floor(g.w*(both and 0.69 or 0.94)*scale*focus))
        local sh=math.floor(height*focus)
        local left=clamp(math.floor(center-sw/2),g.x,g.x+g.w-sw)
        return {x=left,y=bottom-sh,w=sw,h=sh,active=active}
    end
    local c=slot(g.x+g.w*(both and .66 or .5),not user_speaking)
    if not both then return c end
    local u=slot(g.x+g.w*.30,user_speaking)
    return c,u
end
-- Multiple actors use stable horizontal slots in the public participant
-- order. Actor x is a horizontal center percentage and y a vertical foot
-- anchor percentage. Local scale multiplies the existing global scale.
-- Return paint order (inactive first, active last) without altering actors.
function Stage.cast(g,opts,actors,positions)
    opts,positions=opts or {},positions or {}
    local count=#actors
    if count==0 or g.w<=0 or g.h<=0 then return {} end
    local slots={}
    local persona_index,assistant_index
    if count==2 then
        for i,actor in ipairs(actors) do
            if actor.role=="user" then persona_index=i
            elseif actor.role=="assistant" then assistant_index=i end
        end
    end
    for i,actor in ipairs(actors) do
        local actual=type(positions[actor.id])=="table" and positions[actor.id] or {}
        local center=(i-.5)/count
        local width=math.min(.72,1.35/count)
        if count==1 then center,width=.5,.94
        elseif persona_index and assistant_index then
            center,width=(i==persona_index and .30 or .66),.69
        end
        local scale=clamp((tonumber(opts.scale) or 100)/100,.5,1.5)
        local local_scale=clamp((tonumber(actual.scale) or 100)/100,.5,1.5)
        local focus=opts.focus and not actor.active and .88 or 1
        scale=scale*local_scale
        local sw=math.min(g.w,math.max(1,math.floor(g.w*width*scale*focus)))
        -- Match Stage.sprites: clamp the scaled base height before applying
        -- focus, rather than changing its silhouette on large magnification.
        local sh=math.max(1,math.floor(math.min(g.h,math.floor(g.h*.88*scale))*focus))
        local cx=g.x+g.w*clamp((tonumber(actual.x) or center*100)/100,0,1)
        local by=g.y+g.h*clamp((tonumber(actual.y) or 100)/100,0,1)
        local left=clamp(math.floor(cx-sw/2),g.x,g.x+g.w-sw)
        local top=clamp(math.floor(by-sh),g.y,g.y+g.h-sh)
        slots[#slots+1]={actor=actor,x=left,y=top,w=sw,h=sh,active=not not actor.active,order=i}
    end
    table.sort(slots,function(a,b)
        if a.active~=b.active then return not a.active end
        return a.order<b.order
    end)
    return slots
end

return Stage
