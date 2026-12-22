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
    local box_h=clamp(math.floor(bh*(opts.nvl and 0.70 or (wide and 0.48 or 0.39))),
        math.min(196,max_box),math.max(math.min(196,max_box),bh-76))
    local dx,dy,dw,dh=x+edge,y+bh-box_h-edge,bw-2*edge,box_h
    return {x=x,y=y,w=bw,h=bh,dx=dx,dy=dy,dw=dw,dh=dh,edge=edge,wide=wide}
end

function Stage.fit(img,x,y,w,h)
    if not img or w<=0 or h<=0 then return end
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
return Stage
