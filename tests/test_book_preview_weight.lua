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
local drawn={}
local closed=0
function view:getPages() return 3 end
function view:gotoPage(n) self.current=n end
function view:drawCurrentPage()
    if self.current==self.fail_page and self.fail_page~=nil then error("failed page") end
    drawn[#drawn+1]=self.current or 1
end
function view:close() closed=closed+1 end
local called=0
local size=450
local cre={PAGE_VIEW_MODE=1,SCROLL_VIEW_MODE=0,engineInit=function() return {newDocView=function(w,h,mode)
    assert((w==size and h==180) or (w==600 and h==800));called=called+1
    view.expected_mode=w==600 and 1 or 0;view.mode,view.pages,view.anchor,view.current=mode,2,nil,1;return view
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
assert(closed==3)
print("Book preview: one-column view and separate cover/message anchors")

-- This native viewer contract gets a function per page. A draw reuses the
-- independent document and one page bitmap; closing a stale cache is safe.
local tick,notices
local U={show=noop,close=function(_,v) v.list:free() end,nextTick=function(_,fn) tick=fn end}
package.loaded["ui/uimanager"]=U
package.loaded["ktui/notify"]={toast=function() notices=(notices or 0)+1 end}
package.loaded["ui/widget/imageviewer"]={new=function(_,o)
    assert(o.fullscreen and o.images_list_nb==3)
    o.list=o.image
    o.image=o.list[1]()
    return o
end}
local ok,c=preview.render(app,sink,0,0,size,180,{font_face="Noto Serif",margin="wide"},false,"cover")
assert(ok and c.source and called==4)
local viewer=preview.open_cover(app,nil,false,c)
local first=viewer.image
assert(called==4 and drawn[#drawn]==1,"opening repaginated the thumbnail")
assert(viewer.list[2]()==first and drawn[#drawn]==2)
assert(viewer.list[3]()==first and drawn[#drawn]==3)
assert(viewer.list[2]()==first and drawn[#drawn]==2)
preview.clear(app)
assert(closed==3 and not app._book_appearance_preview)
U:close(viewer)
assert(closed==4 and c.source.doc==nil and c.source.page==nil)
local _,c2=preview.render(app,sink,0,0,size,180,{font_face="Noto Serif",margin="wide"},false,"cover")
viewer=preview.open_cover(app,nil,false,c2)
view.fail_page=3
assert(viewer.list[3]() and tick)
tick()
assert(notices==1 and closed==5 and not app._book_appearance_preview)
print("Cover viewer: reusable layout, lazy pages, retained ownership and late errors")
