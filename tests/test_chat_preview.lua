-- The List sample owns its renderer state, buffers and interactions.
local function identity(x) return x end
local count, freed, draws, cleanups = 0, 0, 0, 0
local resized={}
local bb = { COLOR_WHITE="#fff", COLOR_BLACK="#000", gray=tostring,
    colorFromString=identity, new=function()
        count=count+1
        return {fill=function() end, free=function() freed=freed+1 end,
            scale=function(_,w,h)
                resized[#resized+1]={w=w,h=h}
                return {free=function() freed=freed+1 end}
            end}
    end }
package.loaded["ffi/blitbuffer"]=bb
package.loaded.device={screen={scaleBySize=function(_,n) return n end}}
package.loaded["ui/font"]={getFace=function(_,path,size) return {path=path,size=size} end}
package.loaded["kt/core/i18n"]={t=identity,get_lang=function() return nil end}
package.loaded["ktui/kthtml"]={css_hex=identity}
package.loaded["kt/platform/ext_api"]={theme_epoch=0}
local bubbles={free_all=function() cleanups=cleanups+1 end}
package.loaded["ktui/chat_bubbles"]=bubbles

local Look=require("ktui/chat_theme")
local Theme=require("ktui/theme")
local Preview=require("ktui/chat_preview")
local app={state={settings={},messages={{content="private"}}}}
local sink={getType=function() return 0 end, blitFrom=function() end}
local look=Look.normalize({style="balloons",font_size=19,colors={surface="#eeeeee"}})
local active=Look.normalize({style="script",font_size=15,colors={surface="#000000",text="#eeeeee"}})
Theme.apply_chat_look(active)
local initial, face, chrome=Theme.state_version,Theme.chat_face(),Theme.chat_chrome
local function preserved()
    assert(Theme.get_bubble_style()=="script" and Theme.chat_bg=="#000000")
    assert(Theme.state_version==initial and Theme.chat_face()==face and Theme.chat_chrome==chrome)
    assert(app.state.messages[1].content=="private" and not app.state.chat_theme_applied)
end
local renderer={look=look,failures=0,fn=function() end}
function bubbles.draw(view, _, _, _, _, _, _, messages)
    draws=draws+1
    assert(view.app~=app and view.app.state.settings~=app.state.settings)
    assert(not view.app.state.messages and not view.app.display_text and #messages==2)
    assert(messages[1].role=="assistant" and messages[2].role=="user")
    assert(Theme.get_bubble_style()=="balloons" and Theme.chat_bg=="#eeeeee")
    assert(Theme.chat_face().size==19)
    assert(view.preview_renderer~=renderer and view.preview_renderer.fn==renderer.fn)
    assert(view.preview_renderer.failures==0)
    view.hitboxes[1]={label="sample only"}
end
local function paint(w) return Preview.render(app,sink,5,5,w,250,active,renderer) end
assert(paint(300)); preserved()
assert(paint(300) and draws==1 and count==1 and freed==0); preserved()
assert(paint(320) and count==2 and freed==1 and cleanups==2); preserved()
assert(renderer.failures==0)
bubbles.draw=function() error("paint failed") end
local ok, err=paint(321)
assert(not ok and err:find("paint failed") and count==3 and freed==3 and cleanups==3); preserved()
bubbles.draw=function(view) view.preview_renderer.failures=1 end
ok, err=paint(322)
assert(not ok and err=="theme_renderer_failed" and renderer.failures==0)
assert(count==4 and freed==4 and cleanups==4); preserved()
Preview.clear(); assert(freed==4)
assert(not paint(1) and count==4)
-- A compact landscape frame must fit both speakers without changing aspect
-- ratio. Measure actual renderer output; only a cache miss repaints it.
local sizes={}
bubbles.draw=function(view, bitmap,x,y,w,h,scroll,messages)
    assert(messages[1].content=="Sit by the fire." and messages[2].role=="user")
    sizes[#sizes+1]={w=w,h=h}
    return 255
end
assert(Preview.render(app,sink,0,0,480,100,look,false,"compact"))
assert(#sizes==2 and sizes[2].h>=255 and math.abs(sizes[2].w/sizes[2].h-4.8)<0.05)
assert(#resized==1 and resized[1].w==480 and resized[1].h==100)
assert(Preview.render(app,sink,0,0,480,100,look,false,"compact") and #sizes==2)
Preview.clear();preserved()
print("List preview: isolation, cache, renderer override and failure cleanup passed")
