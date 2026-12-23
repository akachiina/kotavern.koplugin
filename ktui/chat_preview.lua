-- The preview contains a private, two-message List view, not a live chat.
-- Only the last bitmap survives the paint. No timers, history or height-cache writes.
local BB = require("ffi/blitbuffer")
local Bubbles = require("ktui/chat_bubbles")
local Look = require("ktui/chat_theme")
local Theme = require("ktui/theme")
local I18n = require("kt/core/i18n")
local ExtApi = require("kt/platform/ext_api")
local Preview = {}
local cached

function Preview.clear()
    if cached then cached.bb:free(); cached = nil end
end

function Preview.render(app, bb, x, y, w, h, look, renderer)
    w, h = math.floor(w), math.floor(h)
    if w < 32 or h < 24 or w*h > 2*1024*1024 then return false end
    local s = app.state.settings
    look = Look.normalize(renderer and renderer.look or look)
    local kind = bb:getType()
    local key = table.concat({ w,h,kind,Look.sig(look),look.custom_css,Theme.state_version,
        Theme.get_base_font_size(), Theme.get_density(), Theme.get_theme(), I18n.get_lang() or "",
        ExtApi.theme_epoch, tostring(s.show_inline_images), require("ktui/kthtml").css_hex(Theme.chat_palette(look.style).bg,"#ffffff") }, "|")
    if not cached or cached.key ~= key or cached.renderer ~= renderer then
        Preview.clear()
        local sample = BB.new(w,h,kind)
        local fake = { state={settings={density=s.density, show_inline_images=s.show_inline_images},
            chat_theme_applied=look, scroll={} }, scroll_key=function() return "preview" end }
        -- Preview failures must not disable a live extension's renderer.
        local isolated = renderer and {fn=renderer.fn, dir=renderer.dir, owner=renderer.owner, failures=0}
        fake.view = { app=fake, hitboxes={}, preview_mode=true, preview_renderer=isolated }
        local ok, err = Theme.with_chat_look(look, function()
            sample:fill(Theme.chat_bg)
            if look.skin then require("ktui/theme_pack").background(sample,0,0,w,h,look.skin) end
            local user, char = I18n.t("You"), "Seraphina"
            local line = h < Theme.scale(218) and I18n.t("Sit by the fire.")
                or I18n.t("The rain has not let up all evening. Sit by the fire.")
            local messages = {
                {id="sample-a",role="assistant",name=char,send_date=946717200,
                    content=line},
                {id="sample-b",role="user",name=user,send_date=946717260,
                    content=I18n.t("Is there anything warm?")},
            }
            Bubbles.draw(fake.view,sample,0,0,w,h,0,messages,char,false,user)
        end)
        Bubbles.free_all(fake)
        if not ok or (isolated and isolated.failures > 0) then
            sample:free()
            return false, err or "theme_renderer_failed"
        end
        cached = { key=key, renderer=renderer, bb=sample }
    end
    bb:blitFrom(cached.bb,x,y,0,0,w,h)
    return true
end

return Preview
