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
