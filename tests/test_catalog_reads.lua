-- Repaint must reuse metadata, not rediscover packages or read favorites per card.
local function empty()return {}end
local cards,favorites,groups={}, {}, {}
local reads,group_reads,scans=0,0,0
local store={
    list_character_files=function()return cards end,
    list_favorites=function()reads=reads+1;return favorites end,
    list_groups=function()group_reads=group_reads+1;return groups end,
    list_personas=empty,list_presets=empty,list_worlds=empty,
}
local problems={}
package.loaded["kt/files/storage"]=store
package.loaded["kt/core/constants"]={}
package.loaded["kt/platform/events"]={problems=function()return problems end}
package.loaded["kt/platform/ext_tasks"]={}
package.loaded["kt/platform/ext_api"]={}
local Ext=require("kt/platform/extensions")
local snapshot={{id="test",name="Test",enabled=true}}
Ext.list=function()scans=scans+1;return snapshot end
local settings={extensions={}}
assert(#Ext.problems(settings,snapshot)==0 and scans==0)
problems[1]={owner="test",name="display",error="event failed"}
assert(Ext.problems(settings,snapshot)[1].text:find("event failed",1,true) and scans==0)
problems[1]=nil
Ext._errors.test="load failed"
assert(Ext.problems(settings,snapshot)[1].text=="load failed" and scans==0)
Ext._errors.test=nil
assert(#Ext.problems(settings)==0 and scans==1)
Ext.screens=empty
package.loaded["kt/core/i18n"]={t=function(s)return s end}
package.loaded["ktui/primitives"]={}
package.loaded["ktui/theme"]={line_h=function()return 14 end,get_density=function()return 1 end}
package.loaded["ktui/icons"]={}
package.loaded["ktui/kit"]={u=function(v)return v end,row_h=function()return 40 end}
local seen={}
package.loaded["ktui/scroll"]={scrolled_list=function(_,_,rows)
    for _,row in ipairs(rows) do seen[row.id]=row.subtitle end
end}
local lib=require("ktui/screens/library")
local function check(n,m,g)
    reads,group_reads=0,0
    lib.draw({app={state={settings=settings}}},nil,0,0,600,800,0)
    local a,b=seen.characters:match("(%d+)%D+(%d+)")
    assert(tonumber(a)==n and tonumber(b)==m)
    local count = seen.groups=="No groups" and 0 or tonumber(seen.groups:match("%d+"))
    assert(count==g)
    assert(reads==(n==0 and 0 or 1) and group_reads==1)
end
favorites[1]="gone"
check(0,0,0)
for i=1,400 do cards[i]="card"..i end
favorites={"gone","card1","card1","card400"}
groups={{},{}}
check(400,2,2)
cards[400]=nil; favorites[5]="card3";groups[1].name="renamed";groups[2]=nil
check(399,2,1)
cards[400]="new";favorites={"card1","new","card3"}
check(400,3,1)
print("Catalog repaint reads and live problems: OK")
