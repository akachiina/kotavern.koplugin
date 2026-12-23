-- Extension-owned resource catalog. Directory traversal occurs only on an
-- explicit catalog/import inspection, and is bounded for e-ink devices.
local Packs = {}
local MAX_IMAGES, MAX_DIRECTORIES, MAX_DEPTH = 64, 256, 8

local function safe_component(name)
    return type(name)=="string" and #name>0 and #name<=120
        and not name:find("[/\\%z%c]") and not name:find("%.%.")
        and name:sub(1,1)~="."
end

function Packs.valid_pack(name)
    if type(name)~="string" or name=="" or #name>240 or name:sub(1,1)=="/"
        or name:sub(-1)=="/" or name:find("//",1,true) then return false end
    for part in name:gmatch("[^/]+") do if not safe_component(part) then return false end end
    return true
end

function Packs.image_id(name)
    if type(name)~="string" then return nil,"filename" end
    local id,ext=name:match("^([%w_%-%.]+)%.([%w]+)$")
    if not safe_component(id) then return nil,"filename" end
    ext=ext:lower()
    if ext~="png" and ext~="jpg" and ext~="jpeg" and ext~="webp" then return nil,"format" end
    return id
end

-- Read only metadata from the public canvas capability. Older hosts can
-- inspect PNG headers of their own packaged assets.
function Packs.image_ok(path,api)
    if type(path)~="string" then return false,nil,nil,"missing" end
    local w,h,bytes
    if api.has("ui.canvas.image") and api.ui.image_info then
        local info=api.ui.image_info(path)
        if not info then return false,nil,nil,"format" end
        w,h,bytes=info.width,info.height,info.bytes
    else
        local file=io.open(path,"rb")
        if not file then return false,nil,nil,"missing" end
        local head=file:read(24)
        bytes=file:seek("end");file:close()
        if not head or #head<24 or head:sub(1,8)~="\137PNG\r\n\26\n"
            or head:sub(13,16)~="IHDR" then return false,nil,nil,"format" end
        local function u32(i)
            local a,b,c,d=head:byte(i,i+3)
            return ((a*256+b)*256+c)*256+d
        end
        w,h=u32(17),u32(21)
    end
    if not bytes or bytes>8*1024*1024 then return false,nil,nil,"size" end
    if not w or not h or w<=0 or h<=0 or w>2048 or h>2048 or w*h>3*1024*1024 then
        return false,nil,nil,"dimensions"
    end
    return true,w,h
end

-- A ZIP may contain notes alongside a single usable image folder. Inspect
-- the bytes supplied by the host before a new pack or replacement goes live.
function Packs.import(api, spec)
    if not api.has("resources.validate") then
        spec.on_done(nil,"validation_unavailable")
        return false,"validation_unavailable"
    end
    spec.validate=function(files)
        local parent, seen, count=nil,{},0
        for _,item in ipairs(files) do
            local folder,name=item.id:match("^(.*)/([^/]+)$")
            local id=Packs.image_id(name)
            if id then
                if not Packs.valid_pack(folder) then return false,"invalid_image_path" end
                if parent and parent~=folder then return false,"ambiguous_pack" end
                if spec.archive then
                    local suffix=folder:sub(#spec.directory+1)
                    local _,depth=suffix:gsub("/","")
                    if depth>MAX_DEPTH then return false,"invalid_image_path" end
                end
                if seen[id:lower()] then return false,"duplicate_expression" end
                count=count+1
                if count>MAX_IMAGES then return false,"image_limit" end
                if not Packs.image_ok(item.path,api) or not api.ui.image_info(item.path,true) then
                    return false,"invalid_image"
                end
                seen[id:lower()],parent=true,folder
            elseif not spec.archive then return false,"invalid_image" end
        end
        if count==0 then return false,"no_images" end
        return true
    end
    return api.resources.import(spec)
end

function Packs.import_error(reason)
    local labels={
        resource_exists="A resource already has this name.",
        invalid_or_large_file="Image file too large or invalid",
        invalid_image="Image rejected.", no_images="No usable images found.",
        duplicate_expression="Duplicate expression ID", image_limit="Image limit reached",
        invalid_image_path="Invalid sprite folder.",
        ambiguous_pack="A sprite pack must contain one image folder.",
    }
    return labels[reason] or "Import failed. Check the file or choose another pack name."
end

local function empty()
    return {bucket={},ids={},entries={},folders={},valid=0,rejected=0,reasons={}}
end

local function rejected(report,entry,why)
    entry.rejected=why
    report.rejected=report.rejected+1
    report.reasons[why]=(report.reasons[why] or 0)+1
end

-- A directory's real files, not previews or guessed filenames. Keep the
-- exact resource id and source so a gallery can manage its own imports.
function Packs.folder(api,prefix)
    local result=empty()
    if not api.has("resources") or not Packs.valid_pack(prefix) then return result end
    local seen,directories={},{}
    for _,source in ipairs{"data","package"} do
        for _,item in ipairs(api.resources.list(prefix,source) or {}) do
            if item.kind=="directory" and not directories[item.id] and Packs.valid_pack(item.id) then
                directories[item.id]=true
                result.folders[#result.folders+1]=item.id
            elseif item.kind=="file" then
                local id,why=Packs.image_id(item.name)
                local entry={id=item.id,name=item.name,source=item.source,path=item.path,image_id=id}
                result.entries[#result.entries+1]=entry
                if not id then rejected(result,entry,why)
                elseif seen[id:lower()] then rejected(result,entry,"duplicate")
                elseif #result.ids>=MAX_IMAGES then rejected(result,entry,"limit")
                else
                    local ok,w,h,reason=Packs.image_ok(item.path,api)
                    if not ok then rejected(result,entry,reason)
                    else
                        seen[id:lower()]=true
                        entry.valid=true
                        result.bucket[id]={path=item.path,w=w,h=h,resource_id=item.id,source=item.source,name=item.name}
                        result.ids[#result.ids+1]=id
                    end
                end
            end
        end
    end
    table.sort(result.folders)
    table.sort(result.ids)
    result.valid=#result.ids
    return result
end

local function relative(root,path)
    if path==root then return "" end
    if path:sub(1,#root+1)==root.."/" then return path:sub(#root+2) end
end

local function summarize(root,prefix,folder)
    local id=relative(root,prefix)
    return {id=id,prefix=prefix,label=id and id:gsub("/"," / ") or prefix,
        valid=folder.valid,rejected=folder.rejected,reasons=folder.reasons}
end

-- Return each actual image-bearing folder. Never merge sibling costumes,
-- infer a character name, or automatically select an ambiguous import.
function Packs.catalog(api,root,prefix)
    local report={choices={},valid=0,rejected=0,reasons={},limited=false}
    prefix=prefix or root
    if (root~="sprites" and root~="backgrounds") or not Packs.valid_pack(prefix) or relative(root,prefix)==nil then
        return report
    end
    local visited=0
    local function walk(path,depth)
        if visited>=MAX_DIRECTORIES or depth>MAX_DEPTH then report.limited=true;return end
        visited=visited+1
        local folder=Packs.folder(api,path)
        report.valid=report.valid+folder.valid
        report.rejected=report.rejected+folder.rejected
        for reason,count in pairs(folder.reasons) do report.reasons[reason]=(report.reasons[reason] or 0)+count end
        if folder.valid>0 then report.choices[#report.choices+1]=summarize(root,path,folder) end
        for _,dir in ipairs(folder.folders) do walk(dir,depth+1) end
    end
    walk(prefix,0)
    table.sort(report.choices,function(a,b)
        local x,y=a.label:lower(),b.label:lower()
        if x==y then return a.id<b.id end
        return x<y
    end)
    if #report.choices==1 and not report.limited then report.selected=report.choices[1].id end
    return report
end

function Packs.inspect(api,id)
    if not Packs.valid_pack(id) then return {choices={},valid=0,rejected=0,reasons={},limited=false} end
    local root=id:match("^([^/]+)")
    local parent=id:match("^(.*)/[^/]+$")
    local filename=id:match("([^/]+)$")
    -- A flat-file import reports only this actual managed file; the selected
    -- folder may already contain other images, which must not mask failures.
    if parent and api.resources.path(id,"data") then
        local folder=Packs.folder(api,parent)
        local report={choices={},valid=0,rejected=0,reasons={},limited=false}
        for _,entry in ipairs(folder.entries) do
            if entry.id==id and entry.source=="data" then
                if entry.valid then
                    report.valid=1
                    report.choices[1]=summarize(root,parent,folder)
                    report.selected=relative(root,parent)
                else
                    report.rejected=1;report.reasons[entry.rejected or "filename"]=1
                end
                return report
            end
        end
        report.rejected=1;report.reasons[filename and "filename" or "missing"]=1
        return report
    end
    return Packs.catalog(api,root,id)
end

return Packs
