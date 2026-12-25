-- A sample conversation rendered by Book.build and an independent CRengine
-- DocView. Never opens a ReaderUI or a document via KOReader's registry.
local Book = require("kt/modes/book/book")
local Look = require("kt/modes/book/theme")
local I18n = require("kt/core/i18n")
local _ = I18n.t
local M = {}

local function reader_options(t, screen)
    local function opt(key, default)
        return G_reader_settings:readSetting("copt_" .. key) or G_defaults:readSetting(default)
    end
    local margins = Look.margin_pair(t.margin) or opt("h_page_margins", "DCREREADER_CONFIG_H_MARGIN_SIZES_MEDIUM")
    local size = t.font_size > 0 and t.font_size or opt("font_size", "DCREREADER_CONFIG_DEFAULT_FONT_SIZE")
    local spacing = t.line_spacing > 0 and t.line_spacing or opt("line_spacing", "DCREREADER_CONFIG_LINE_SPACE_PERCENT_MEDIUM")
    local face = t.font_face ~= "" and t.font_face or G_reader_settings:readSetting("cre_font")
        or require("document/credocument").default_font
    return {face=face, size=screen:scaleBySize(size), spacing=spacing,
        left=screen:scaleBySize(margins[1]), right=screen:scaleBySize(margins[2]),
        weight=400+100*(Look.reader_weight(t.font_weight,G_reader_settings:readSetting("copt_font_base_weight")) or 0),
        css=G_reader_settings:readSetting("copt_css") or "./data/epub.css",
        embedded=G_reader_settings:readSetting("copt_embedded_css") or 1,
        block_mode=G_reader_settings:readSetting("copt_block_rendering_mode") or 3,
        dpi=screen:getDPI(), color=require("document/canvascontext").is_color_rendering_enabled, night=screen.night_mode==true}
end

-- CRengine's Lua binding only loads from a path. Create exclusively (0600)
-- beside generated Books, so their relative asset URLs resolve identically.
-- The caller closes the DocView and removes the scratch file, even on error.
local function temp_html(html)
    local ffi=require("ffi")
    require("ffi/posix_h")
    local dir=Book.dir()
    local lfs=require("libs/libkoreader-lfs")
    if lfs.attributes(dir,"mode")~="directory" then assert(lfs.mkdir(dir)) end
    local path=dir.."/.preview-XXXXXX.html"
    local buf=ffi.new("char[?]",#path+1,path)
    local fd=ffi.C.mkstemps(buf,5)
    assert(fd>=0,"could not create a temporary Book preview")
    path=ffi.string(buf)
    local n=ffi.C.write(fd,html,#html)
    local closed=ffi.C.close(fd)
    if closed~=0 or tonumber(n)~=#html then os.remove(path);error("could not write the Book preview") end
    return path
end

-- The thumbnail and viewer can share the same independently paginated
-- DocView. The page bitmap is borrowed by the viewer and reused at each turn.
local function dispose(source)
    if source and not source.cached and not source.showing then
        if source.page then source.page:free(); source.page=nil end
        if source.doc then pcall(source.doc.close,source.doc); source.doc=nil end
    end
end

function M.clear(app)
    local cached=app and app._book_appearance_preview
    if cached then
        if cached.image then cached.image:free() end
        if cached.source then cached.source.cached=false; dispose(cached.source) end
        app._book_appearance_preview=nil
    end
end

-- Presentation callbacks receive the same synthetic turn context as in a
-- book. A failing preview must not spend the live theme's failure budget.
local function sample_renderer(renderer)
    if not renderer then return end
    local copy={}
    for k,v in pairs(renderer) do copy[k]=v end
    for _,k in ipairs({"cover","separator"}) do
        if copy[k] then
            local hook={};for key,v in pairs(copy[k]) do hook[key]=v end
            hook.failures=0;copy[k]=hook
        end
    end
    copy.failures=0
    return copy
end

local function make_image(w,h,t,renderer,opts,section,live,full_only)
    local path,doc,bitmap,page,thumb,source
    local ok,err=pcall(function()
        renderer=sample_renderer(renderer)
        local short=section=="compact" or h<require("ktui/theme").scale(238)
        local sample=live or {
            character_name="Seraphina",persona_name=_("You"),chat_name=_("Preview"),
            character_image=require("kt/core/constants").ASSET_DIR.."/user.svg",
            created_at=1706700000,messages={
                {role="assistant",name="Seraphina",content=short and _("Sit by the fire.") or _("The rain has not let up all evening. Sit by the fire."),send_date=1706700000},
                {role="user",name=_("You"),content=_("Is there anything warm?"),send_date=1706700060},
            }}
        sample.theme,sample.labels,sample.lua_theme=t,t.labels,renderer
        sample.cover_only=section=="cover"
        local html=Book.build(sample)
        for _,hook in ipairs(renderer and {renderer,renderer.cover or {},renderer.separator or {}} or {}) do
            assert((hook.failures or 0)==0,"the selected theme could not render the preview")
        end
        assert(#html<=1024*1024,"sample book exceeds the preview limit")
        local CRE=require("document/credocument")
        local engine=CRE:engineInit()
        local BB=require("ffi/blitbuffer")
        path=temp_html(html)
        -- Scrolling crops to the first message without altering page breaks,
        -- covers or other markup returned by the selected theme.
        local vw,vh=w,h
        if section=="cover" then
            -- Scale a reader-shaped page, not its first few lines: cover art
            -- may occur below the title. Bound transient raster memory.
            vw,vh=opts.screen_w,opts.screen_h
            local scale=math.min(1,math.sqrt(2500000/(vw*vh)))
            vw,vh=math.max(1,math.floor(vw*scale)),math.max(1,math.floor(vh*scale))
        end
        doc=engine.newDocView(vw,vh,section=="cover" and CRE.PAGE_VIEW_MODE or CRE.SCROLL_VIEW_MODE)
        -- readDefaults is for the live reader: it applies global engine
        -- settings and can create cr3.ini. Keep this sample single-column.
        doc:setVisiblePageCount(1, false)
        if section=="cover" then doc:setIntProperty("window.status.line",1) end
        -- A cold engine has no reader fallback chain yet (e.g. ornaments
        -- become question marks). Never change the live document's fonts.
        local reader=require("apps/reader/readerui").instance
        if not (reader and reader.document) and CRE.setupFallbackFontFaces then
            CRE.setupFallbackFontFaces{_document=doc,fallback_fonts=CRE.fallback_fonts}
        end
        doc:setIntProperty("crengine.cache.filesize.min",2147483647)

        local block_flags={[0]=0,0x03030031,0x03375131,0x7FFFFFFF}
        doc:setIntProperty("crengine.render.block.rendering.flags",block_flags[opts.block_mode] or block_flags[3])
        doc:setIntProperty("crengine.doc.embedded.styles.enabled",opts.embedded)
        doc:setIntProperty("crengine.page.margin.left",opts.left)
        doc:setIntProperty("crengine.page.margin.right",opts.right)
        doc:setIntProperty("crengine.page.margin.top",2)
        doc:setIntProperty("crengine.page.margin.bottom",2)
        doc:setIntProperty("font.face.base.weight",opts.weight)
        doc:setStringProperty("font.face.default",opts.face)
        doc:setStyleSheet(opts.css,"")
        doc:adjustFontSizes(opts.dpi)
        doc:setFontSize(opts.size)
        doc:setDefaultInterlineSpace(opts.spacing)
        assert(doc:loadDocument(path,false),"CRengine could not open the sample book")
        os.remove(path) -- parsed into this view; never keep an HTML preview in the book library
        doc:renderDocument()
        if section~="cover" then doc:gotoLink("#m1") end
        local format=opts.color and BB.TYPE_BBRGB32 or BB.TYPE_BB8
        if not full_only then bitmap=BB.new(w,h,format) end
        if section=="cover" then
            page=BB.new(vw,vh,format)
            doc:drawCurrentPage(page,opts.color,opts.night,false,false)
            local count=assert(tonumber(doc:getPages()),"missing cover page count")
            assert(count>=1,"empty cover")
            if bitmap then
                local scale=math.min(w/vw,h/vh)
                local tw,th=math.max(1,math.floor(vw*scale)),math.max(1,math.floor(vh*scale))
                thumb=require("ui/renderimage"):scaleBlitBuffer(page,tw,th,false)
                bitmap:fill(page:getPixel(0,0))
                bitmap:blitFrom(thumb,math.floor((w-tw)/2),math.floor((h-th)/2),0,0,tw,th)
                if thumb~=page then thumb:free() end
                thumb=nil
            end
            source={doc=doc,page=page,current=1,count=count,color=opts.color,night=opts.night}
            doc,page=nil,nil -- handed to the cache or viewer
        else
            doc:drawCurrentPage(bitmap,opts.color,opts.night,false,false)
        end
    end)
    if thumb and thumb~=page then thumb:free() end
    if page then page:free() end
    if doc then pcall(doc.close,doc) end
    if path then os.remove(path) end
    if not ok then if bitmap then bitmap:free() end;return nil,err end
    return bitmap,nil,source
end

function M.render(app,bb,x,y,w,h,candidate,renderer,section)
    if w<=0 or h<=0 or w*h>2500000 then return nil,"unsupported preview dimensions" end
    local api=require("kt/platform/ext_api")
    if renderer == nil then renderer=api.theme(app.state.settings,"book") end -- false: explicit native look
    local t=renderer and renderer.look and Look.overlay(candidate,renderer.look) or Look.normalize(candidate)
    local screen=require("device").screen
    local opts=reader_options(t,screen)
    if section=="cover" then opts.screen_w,opts.screen_h=screen:getWidth(),screen:getHeight() end
    -- Include the entire stylesheet (BookTheme.sig only fingerprints its ends)
    -- and the extension invalidation epoch. Keep one preview entry: for a cover,
    -- its thumbnail plus a single page bitmap shared by all viewer pages.
    local key=table.concat({w,h,section or "messages",Look.sig(t),t.custom_css,I18n.get_lang() or "",api.theme_epoch,
        tostring(renderer),opts.face,opts.size,opts.spacing,opts.left,opts.right,opts.weight,
        opts.css,opts.embedded,opts.block_mode,opts.dpi,opts.screen_w or "",opts.screen_h or "",tostring(opts.color),tostring(opts.night)},"\0")
    local c=app._book_appearance_preview
    if not c or c.key~=key then
        M.clear(app)
        local image,err,source=make_image(w,h,t,renderer,opts,section)
        if source then source.cached=true end
        c={key=key,image=image,error=err,source=source}
        app._book_appearance_preview=c
    end
    if not c.image then return nil,c.error end
    bb:blitFrom(c.image,x,y,0,0,w,h)
    return true,c
end

local function unavailable()
    require("ktui/notify").toast(_("Preview unavailable"),"problem")
end

-- A tap on the thumbnail reuses its layout; a menu or the compact fallback
-- creates it on demand. A live Book supplies collect()'s fresh metadata.
function M.open_cover(app,candidate,renderer,cached,live)
    local source=cached and cached==app._book_appearance_preview and cached.source
    if not source then
        if renderer==nil then renderer=require("kt/platform/ext_api").theme(app.state.settings,"book") end
        local t=live and live.theme or (renderer and renderer.look and Look.overlay(candidate,renderer.look) or Look.normalize(candidate))
        if not t.cover or t.cover_model=="none" then
            require("ktui/notify").toast(_("This theme has no cover."))
            return
        end
        local screen=require("device").screen
        local opts=reader_options(t,screen)
        opts.screen_w,opts.screen_h=screen:getWidth(),screen:getHeight()
        local _,_,built=make_image(opts.screen_w,opts.screen_h,t,renderer,opts,"cover",live,true)
        source=built
    end
    if not source then unavailable(); return end
    if source.showing then return end
    local U=require("ui/uimanager")
    local Viewer=require("ui/widget/imageviewer")
    local viewer,failed
    local function read(n)
        if source.current~=n then
            local ok=pcall(function()
                source.doc:gotoPage(n)
                source.doc:drawCurrentPage(source.page,source.color,source.night,false,false)
            end)
            if ok then
                source.current=n
            elseif not failed then
                -- Native ImageViewer needs a valid bitmap for this paint.
                -- Dismiss after the turn, and never reuse an errored source.
                failed=true
                U:nextTick(function()
                    if viewer and source.showing then U:close(viewer) end
                    if cached and cached==app._book_appearance_preview then M.clear(app) end
                    unavailable()
                end)
            end
        end
        return source.page
    end
    local images=setmetatable({
        image_disposable=false,
        free=function() source.showing=false; dispose(source) end,
    },{__index=function(_,n)
        if type(n)=="number" and n>=1 and n<=source.count then
            return function() return read(n) end
        end
    end})
    source.showing=true
    local ok=pcall(function()
        viewer=Viewer:new{
            fullscreen=true,modal=true,image=images,images_list_nb=source.count,
            images_keep_pan_and_zoom=false,title_text=_("Cover preview"),
            caption=source.count>1 and _("Tap either side to turn the page.") or nil,
            -- These are rendered reader pages, not photographs that must
            -- retain their daytime colours when the screen is inverted.
            update=function(self)
                Viewer.update(self)
                self._image_wg.original_in_nightmode=false
            end,
        }
        U:show(viewer)
        if app.state.book_active then require("ktui/book_overlay").track(app,viewer) end
    end)
    if not ok then
        images.free()
        unavailable()
        return
    end
    return viewer
end

return M
