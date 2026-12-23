-- The layout uses measured labels, not locale tables or a screen-width threshold.
local captured, measured, action = nil, 0, nil
local function widget() return {new=function(_,v) return v end} end
for _,name in ipairs({"confirmbox","infomessage","inputdialog","multiinputdialog"}) do
    package.loaded["ui/widget/"..name]=widget()
end
package.loaded["ui/widget/buttondialog"]=widget()
package.loaded["ui/uimanager"]={show=function(_,d) captured=d end, nextTick=function(_,f) f() end, close=function()end}
package.loaded["kt/core/i18n"]={t=function(s)return s end}
package.loaded["ktui/icons"]={}
local w,h=480,640
package.loaded.device={screen={getWidth=function()return w end,getHeight=function()return h end}}
local face={}; local function fake_face(n) return {orig_size=n,wants_bold=face.wants_bold} end
local button={text_font_face="active-face",text_font_size=21,text_font_bold=true}
package.loaded["ui/widget/button"]=button
package.loaded["ui/widget/buttontable"]={sep_width=2}
package.loaded["ui/size"]={border={window=2},padding={button=2,large=6}}
package.loaded["ui/font"]={getFace=function(_,name,size)
    assert(name==button.text_font_face and size<=button.text_font_size);return fake_face(size) end,
    getAdjustedFace=function(_,raw)
        return fake_face(face.wants_bold and raw.orig_size==20 and 21 or raw.orig_size)
    end}
local widths={}
package.loaded["ui/widget/textwidget"]={new=function(_,s)
    assert(s.face.orig_size and s.bold==button.text_font_bold)
    return {getSize=function()return {w=assert(widths[s.text])*s.face.orig_size/button.text_font_size}end, free=function()measured=measured+1 end}
end}
local modals=require("ktui/modals")
local group={}
for i,text in ipairs({"Nova","Histórico","Contexto","Ramificar","Personificar"}) do
    group[i]={text=text,enabled=i~=4,callback=function()action=text end};widths[text]=50
end
local function check(expected,wrap)
    measured=0;modals.actions("Book",{{buttons=group}},{wrap_shortcuts=wrap,show_cancel=false})
    assert(#captured.buttons==#expected and measured==(wrap and 5 or 0))
    local k=0
    for i,row in ipairs(captured.buttons) do
        assert(#row==expected[i])
        for _,b in ipairs(row) do
            k=k+1;assert(b.text==group[k].text and b.enabled==group[k].enabled)
            assert(wrap and b.avoid_text_truncation==false or not wrap and b.avoid_text_truncation==nil)
            b.callback();assert(action==b.text)
        end
    end
end
check({5},true)
widths.Personificar=95;check({3,2},true)
w,h=640,480;check({3,2},true) -- ButtonDialog uses the smaller dimension
w,h=900,1200;check({5},true)
w,h=480,640;widths.Personificar=600;check({4,1},true) -- single label ellipsizes safely
for _,v in ipairs(group)do widths[v.text]=190 end
check({2,2,1},true)
check({5},false) -- unrelated menus keep their original nesting and native defaults
widths["Connection with a long name"]=470; widths.Cancel=45
for _,synthetic in ipairs({false,true}) do
    face.wants_bold=synthetic
    modals.actions("Book",{{buttons=group},{text="Connection with a long name"}},
        {wrap_shortcuts=true})
    local single=captured.buttons[#captured.buttons-1][1]
    assert(synthetic and single.avoid_text_truncation==false or not synthetic and single.avoid_text_truncation==nil)
    if synthetic then assert(single.font_size==18) end
    assert(captured.buttons[#captured.buttons][1].avoid_text_truncation==nil)
end
print("Book menu: measured shortcuts, localized labels, wrapping, callbacks and native fallback passed")
