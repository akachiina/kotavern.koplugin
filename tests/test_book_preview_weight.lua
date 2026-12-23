-- Book themes use CSS weights; KOReader sidecars store 100-weight increments
-- relative to regular. Reapplying the selected look repairs old CSS-unit values.
local Look=require("kt/modes/book/theme")
local saved={kotavern_live_bar_margin=true,copt_font_base_weight=600}
local ds={
    readSetting=function(_,k)return saved[k]end,
    saveSetting=function(_,k,v)saved[k]=v end,
    delSetting=function(_,k)saved[k]=nil end,
    flush=function()end,
}
package.loaded.docsettings={open=function()return ds end}
for _,case in ipairs({{600,2},{700,3},{400,0},{0,nil}}) do
    assert(Look.apply_reader_settings("sample.html",{font_weight=case[1]}))
    assert(saved.copt_font_base_weight==case[2],"incorrect sidecar font weight")
end
assert(Look.reader_weight(0,600)==2 and Look.reader_weight(0,-0.5)==-0.5 and Look.reader_weight(0,nil)==nil)
print("Book theme font weight: 7 cases passed")

-- Model a native DocView whose defaults restore a landscape page spread.
-- Neither the live document nor its settings are needed to paint the sample.
local noop=function() end
local view={SCROLL=0}
function view:readDefaults() error("preview must not apply or write global reader defaults") end
function view:setViewMode(mode) self.mode=mode end
function view:setVisiblePageCount(n) self.pages=n end
function view:renderDocument()
    assert(self.mode==self.expected_mode and self.pages==1,"unexpected view mode or split")
end
function view:gotoLink(anchor) self.anchor=anchor end
setmetatable(view,{__index=function() return noop end})
view.loadDocument=function() return true end
local called=0
local size=450
local cre={PAGE_VIEW_MODE=1,SCROLL_VIEW_MODE=0,engineInit=function() return {newDocView=function(w,h,mode)
    assert((w==size and h==180) or (w==600 and h==800));called=called+1
    view.expected_mode=w==600 and 1 or 0;view.mode,view.pages,view.anchor=mode,2,nil;return view
end} end}
cre.setupFallbackFontFaces=function(v) assert(v._document==view) end
package.loaded["apps/reader/readerui"]={}
package.loaded["document/credocument"]=cre
package.loaded["kt/modes/book/book"]={dir=function() return "/tmp" end,build=function()
    return "<html><body><p id='m1'>hello</p></body></html>"
end}
package.loaded["libs/libkoreader-lfs"]={attributes=function() return "directory" end}
local ffi=require("ffi")
ffi.cdef[[int mkstemps(char *, int); long write(int, const void *, unsigned long); int close(int);]]
package.loaded["ffi/posix_h"]=true
package.loaded["kt/core/constants"]={ASSET_DIR="/sample"}
package.loaded["document/canvascontext"]={is_color_rendering_enabled=false}
local pixels={free=noop,getType=noop,getPixel=noop,fill=noop,blitFrom=noop};pixels.scale=function() return pixels end
package.loaded["ui/renderimage"]={scaleBlitBuffer=function(_,p) return p end}
package.loaded["ffi/blitbuffer"]={new=function() return pixels end}
package.loaded["device"]={screen={getWidth=function()return 600 end,getHeight=function()return 800 end,scaleBySize=function(_,v) return v end,getDPI=function() return 96 end}}
package.loaded["ktui/theme"]={scale=function(v) return v end}
package.loaded["kt/core/i18n"]={t=function(v)return v end,get_lang=function()return "en" end}
package.loaded["kt/platform/ext_api"]={theme_epoch=0}
G_reader_settings={readSetting=function() return nil end}
G_defaults={readSetting=function() return 20 end}
local preview=require("ktui/book_preview")
local app={state={settings={}}}
local sink={blitFrom=noop}
for _,section in ipairs({"messages","cover","compact"}) do
    assert(preview.render(app,sink,0,0,size,180,{font_face="Noto Serif",margin="wide"},false,section))
    assert((section=="cover" and rawget(view,"anchor")==nil) or (section~="cover" and view.anchor=="#m1"))
end
assert(called==3)
preview.clear(app)
print("Book preview: one-column view and separate cover/message anchors")
