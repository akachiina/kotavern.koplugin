-- Stable SillyTavern-compatible IDs, never model-supplied paths.
local Assets = {}
local defaults = "neutral, admiration, amusement, anger, annoyance, approval, caring, confusion, curiosity, desire, disappointment, disapproval, disgust, embarrassment, excitement, fear, gratitude, grief, joy, love, nervousness, optimism, pride, realization, relief, remorse, sadness, surprise"
local function labels(text)
    local ids,seen={},{}
    for id in tostring(text or ""):gmatch("[^,;%s]+") do
        if id:match("^[%w_%-%.]+$") and not id:find("%.%.") and id:sub(1,1)~="." and not seen[id] then
            seen[id]=true;ids[#ids+1]=id
            if #ids==64 then break end
        end
    end
    return ids
end

function Assets.valid_pack(name)
    if type(name)~="string" or name=="" or #name>240 or name:sub(1,1)=="/"
        or name:sub(-1)=="/" or name:find("//",1,true) then return false end
    for part in name:gmatch("[^/]+") do
        if #part>120 or part:find("[\\%z%c]") or part:find("%.%.") or part:sub(1,1)=="." then return false end
    end
    return true
end

local function folder(api,Packs,prefix,names)
    local report=Packs.folder(api,prefix)
    -- On old hosts, explicit packaged PNGs still work. On modern hosts
    -- don't bypass catalog rejection rules through guessed paths.
    if not api.has("resources") then
        for _,id in ipairs(labels(names)) do
            local path=api.asset(prefix.."/"..id..".png")
            local ok,w,h=Packs.image_ok(path,api)
            if ok then report.bucket[id]={path=path,w=w,h=h};report.ids[#report.ids+1]=id end
        end
        report.valid=#report.ids
    end
    return report
end

function Assets.actor(api,actor,pack,extra_names)
    local Packs=assert(api.load("packs"))
    actor=type(actor)=="table" and actor or {}
    if pack==nil then pack=actor.name end
    local names=defaults..","..tostring(extra_names or "")
    local report
    if Assets.valid_pack(pack) then
        local prefix="sprites/"..pack
        report=folder(api,Packs,prefix,names)
        if api.has("resources") and report.valid==0 then
            local catalog=Packs.catalog(api,"sprites",prefix)
            if catalog.selected and catalog.selected~=pack then
                pack=catalog.selected
                report=folder(api,Packs,"sprites/"..pack,names)
            end
            -- Keep discovery totals visible if no unambiguous folder exists.
            report.catalog=catalog
        end
    else
        report={bucket={},ids={},entries={},folders={},valid=0,rejected=0,reasons={}}
    end
    local result={expressions=report.bucket,expression_ids=report.ids,pack=pack,report=report}
    local ok,w,h=Packs.image_ok(actor.portrait,api)
    if ok then result.portrait={path=actor.portrait,w=w,h=h} end
    return result
end

function Assets.scan(api,card)
    local Packs=assert(api.load("packs"))
    local name=type(card)=="table" and card.name or ""
    local defaults=api.store.get("default_packs",{})
    local global_pack=type(defaults)=="table" and defaults[name] or nil
    local default=global_pack or api.store.get("sprite_folder",name)
    if default=="" and not global_pack then default=name end
    local pack=api.store.chat.get("sprite_folder",default)
    local persona_pack=api.store.chat.get("persona_folder",api.store.get("persona_folder",""))
    local extra=api.store.chat.get("expression_names",api.store.get("expression_names",""))
    local actor=Assets.actor(api,{name=name,portrait=api.chat.portrait()},pack,extra)
    local persona=Assets.actor(api,{},persona_pack,extra)
    local background=folder(api,Packs,"backgrounds",api.store.chat.get("background_names",api.store.get("background_names","")))
    return {expressions=actor.expressions,expression_ids=actor.expression_ids,expression_pack=actor.pack,
        persona=persona.expressions,persona_ids=persona.expression_ids,persona_pack=persona.pack,
        backgrounds=background.bucket,background_ids=background.ids,portrait=actor.portrait,
        reports={expressions=actor.report,persona=persona.report,backgrounds=background}}
end

-- Prome creates numbered variants as label-1, label-2, etc. The old
-- KOTavern convention also accepted label.1; retain it, and underscore for
-- manually assembled packs. A custom name with a hyphen is not truncated.
local function base(id)
    if type(id)~="string" then return nil end
    local label,number=id:match("^(.-)[%-%._](%d+)$")
    return label and label~="" and label or id,number and tonumber(number) or 0
end

local function lookup(bucket,ids,id)
    if type(id)~="string" then return nil end
    if bucket[id] then return id end
    local key=id:lower()
    for _,name in ipairs(ids) do if name:lower()==key then return name end end
end

function Assets.variant_ids(bucket,ids,id)
    if type(id)~="string" then return {} end
    local first=lookup(bucket,ids,id)
    local key=id:lower()
    local matches={}
    if first then matches[#matches+1]=first end
    for _,name in ipairs(ids) do
        if name~=first and base(name):lower()==key then matches[#matches+1]=name end
    end
    table.sort(matches,function(a,b)
        if first and (a==first or b==first) then return a==first end
        local _,x=base(a);local _,y=base(b)
        if x==y then return a<b end
        return x<y
    end)
    return matches
end

function Assets.resolve(bucket,ids,id,fallback,variant)
    local matches=Assets.variant_ids(bucket,ids,id)
    if #matches==0 then matches=Assets.variant_ids(bucket,ids,fallback) end
    if #matches==0 then matches=Assets.variant_ids(bucket,ids,"neutral") end
    if #matches>0 then return bucket[matches[(math.max(1,math.floor(tonumber(variant) or 1))-1)%#matches+1]] end
    return bucket[ids[1]]
end

function Assets.known(bucket,ids,id)
    return #Assets.variant_ids(bucket,ids,id)>0
end

function Assets.available(bucket,ids)
    local result,seen={},{}
    for _,id in ipairs(ids) do
        for _,name in ipairs({base(id),id}) do
            if not seen[name:lower()] then result[#result+1]=name;seen[name:lower()]=true end
        end
    end
    return result
end

-- Display labels may be localized without replacing the exact selector ID.
local standard={}
function Assets.standard_ids() return labels(defaults) end
for _,id in ipairs(Assets.standard_ids()) do standard[id]=true end
function Assets.display_name(id,t)
    if type(id)~="string" then return "" end
    local label,number=base(id)
    local normalized=label:lower()
    if not standard[normalized] then return id end
    local translated=normalized:sub(1,1):upper()..normalized:sub(2)
    translated=t and t(translated) or translated
    return number>0 and translated.." · "..number or translated
end

function Assets.sorted_ids(ids,t)
    local result={}
    for _,id in ipairs(ids) do result[#result+1]=id end
    table.sort(result,function(a,b)
        local x,y=Assets.display_name(a,t):lower(),Assets.display_name(b,t):lower()
        if x==y then return a<b end
        return x<y
    end)
    return result
end

return Assets
