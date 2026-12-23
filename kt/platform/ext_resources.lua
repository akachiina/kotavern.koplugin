-- Managed resources are separate from extension code, so installing an update
-- never overwrites a user's imports. This is a convenience/validation layer,
-- not a sandbox for trusted Lua extensions.
local Resources = {}
local MAX_FILE = 8 * 1024 * 1024
local MAX_PACK = 32 * 1024 * 1024
local MAX_ENTRIES = 256

local function parts(id, allow_empty)
    if id=="" and allow_empty then return {} end
    if type(id)~="string" or id=="" or #id>512 or id:sub(1,1)=="/"
        or id:sub(-1)=="/" or id:find("//",1,true) or id:find("[\\%z%c]") then return nil end
    local out={}
    for part in id:gmatch("[^/]+") do
        if part=="." or part==".." or part:sub(1,1)=="." or #part>160 then return nil end
        out[#out+1]=part
    end
    return #out>0 and out or nil
end
Resources.valid = function(id) return parts(id)~=nil end

function Resources.build(package_dir,data_root,fs,uuid)
    local api={}
    local function attrs(path)
        return fs.symlinkattributes(path)
    end
    local function mkdir(path)
        local a=attrs(path)
        if a then return a.mode=="directory" end
        return fs.mkdir(path) and true or false
    end
    local function root(source,create)
        if source=="package" then return package_dir end
        if source~="data" then return nil end
        if create then
            local parent=data_root:match("^(.*)/[^/]+$")
            if not parent or not mkdir(parent) or not mkdir(data_root) then return nil end
        end
        return data_root
    end
    local function checked(root_path,id,create_parent)
        local components=parts(id,true)
        if not root_path or not components then return nil end
        local a=attrs(root_path)
        if not a or a.mode~="directory" then return nil end
        local path=root_path
        for i,part in ipairs(components) do
            path=path.."/"..part
            local found=attrs(path)
            if i<#components or id=="" then
                if not found and create_parent then
                    if not mkdir(path) then return nil end
                    found=attrs(path)
                end
                if not found or found.mode~="directory" then return nil end
            elseif found and found.mode~="file" and found.mode~="directory" then return nil end
        end
        return path
    end
    local function info(id,source,path,a)
        return {id=id,name=id:match("([^/]+)$"),source=source,kind=a.mode,
            size=a.mode=="file" and a.size or nil,path=a.mode=="file" and path or nil}
    end
    function api.path(id,source)
        if not parts(id) then return nil,"invalid_resource_id" end
        for _,kind in ipairs(source and {source} or {"data","package"}) do
            local path=checked(root(kind),id)
            local a=path and attrs(path)
            if a and a.mode=="file" then return path end
        end
        return nil,"resource_not_found"
    end
    -- One directory at a time, deterministic ordering; callers can navigate
    -- arbitrarily deep without a full recursive scan on opening a screen.
    function api.list(prefix,source)
        prefix=prefix or ""
        if not parts(prefix,true) then return nil,"invalid_resource_id" end
        if source and source~="data" and source~="package" then return nil,"invalid_source" end
        local out={}
        for _,kind in ipairs(source and {source} or {"data","package"}) do
            local path=checked(root(kind),prefix)
            local a=path and attrs(path)
            if a and a.mode=="directory" then
                local ok,iter,state=pcall(fs.dir,path)
                if ok then
                    for name in iter,state do
                        if parts(name) then
                            local child=path.."/"..name
                            local meta=attrs(child)
                            if meta and (meta.mode=="file" or meta.mode=="directory") then
                                out[#out+1]=info(prefix=="" and name or prefix.."/"..name,kind,child,meta)
                            end
                        end
                    end
                end
            end
        end
        table.sort(out,function(a,b) if a.id==b.id then return a.source<b.source end return a.id<b.id end)
        return out
    end
    -- Inspect the staged bytes, never the previous destination. A validator
    -- must explicitly accept; exceptions and rejection leave installation alone.
    local function validated(validate, files)
        if validate == nil then return true end
        local ok, accepted, reason = pcall(validate, files)
        if ok and accepted == true then return true end
        return false, ok and type(reason) == "string" and reason or "resource_rejected"
    end
    local function copy_file(source,id,options)
        if not parts(id) then return nil,"invalid_resource_id" end
        local store=root("data",true)
        if not store then return nil,"invalid_destination" end
        local dest=checked(store,id)
        local existing=dest and attrs(dest)
        if existing and (existing.mode~="file" or options.overwrite~=true) then return nil,"resource_exists" end
        local a=attrs(source)
        if not a or a.mode~="file" or not a.size or a.size>MAX_FILE then return nil,"invalid_or_large_file" end
        local input=io.open(source,"rb")
        if not input then return nil,"could_not_read_file" end
        local tmp=store.."/.import-"..uuid()..(id:match("(%.[%w]+)$") or "")
        local output=io.open(tmp,"wb")
        if not output then input:close();return nil,"could_not_write_file" end
        local total,ok=0,true
        while true do
            local data=input:read(65536)
            if not data then break end
            total=total+#data
            if total>MAX_FILE or not output:write(data) then ok=false;break end
        end
        input:close()
        if not output:close() then ok=false end
        if not ok then os.remove(tmp);return nil,"could_not_import_file" end
        local accepted,reason=validated(options.validate,{{id=id,path=tmp}})
        if not accepted then os.remove(tmp);return nil,reason end
        dest=checked(store,id,true)
        existing=dest and attrs(dest)
        if not dest or (existing and (existing.mode~="file" or options.overwrite~=true)) then
            os.remove(tmp);return nil,"invalid_destination"
        end
        if not os.rename(tmp,dest) then os.remove(tmp);return nil,"could_not_import_file" end
        return info(id,"data",dest,attrs(dest))
    end
    local function remove_tree(path)
        local a=attrs(path)
        if a and a.mode=="directory" then
            for name in fs.dir(path) do
                if name~="." and name~=".." then remove_tree(path.."/"..name) end
            end
            fs.rmdir(path)
        elseif a then os.remove(path) end
    end
    local function copy_archive(source,directory,validate)
        if not parts(directory) then return nil,"invalid_resource_id" end
        local store=root("data",true)
        if not store then return nil,"invalid_destination" end
        local dest=checked(store,directory)
        if dest and attrs(dest) then return nil,"resource_exists" end
        local meta=attrs(source)
        if not meta or meta.mode~="file" or meta.size>MAX_PACK or not source:lower():match("%.zip$") then return nil,"invalid_archive" end
        local stage=store.."/.import-"..uuid()
        if not mkdir(stage) then return nil,"could_not_create_directory" end
        local reader
        local candidates={}
        local ok,reason=pcall(function()
            reader=require("ffi/archiver").Reader:new()
            assert(reader:open(source),"could_not_open_archive")
            local count,total,files,seen=0,0,0,{}
            for entry in reader:iterate() do
                count=count+1
                assert(count<=MAX_ENTRIES,"too_many_entries")
                local id=entry.mode=="directory" and entry.path:gsub("/+$","") or entry.path
                assert(parts(id) and not seen[id],"invalid_archive_entry")
                seen[id]=true
                local target=checked(stage,id,true)
                assert(target,"invalid_archive_entry")
                if entry.mode=="directory" then
                    assert(mkdir(target),"invalid_archive_entry")
                elseif entry.mode=="file" then
                    local size=tonumber(entry.size)
                    assert(size and size>=0 and size<=MAX_FILE,"archive_file_too_large")
                    total=total+size
                    assert(total<=MAX_PACK,"archive_too_large")
                    assert(not attrs(target),"duplicate_archive_entry")
                    local bytes=reader:extractToMemory(entry.path)
                    assert(bytes and #bytes==size,"could_not_read_archive_entry")
                    local f=assert(io.open(target,"wb"))
                    local written=f:write(bytes);local closed=f:close()
                    assert(written and closed,"could_not_write_file")
                    candidates[#candidates+1]={id=directory.."/"..id,path=target}
                    files=files+1
                else error("invalid_archive_entry") end
            end
            assert(not reader.err and files>0,"invalid_archive")
        end)
        if reader then pcall(function()reader:close()end) end
        if ok then
            ok,reason=validated(validate,candidates)
        end
        if not ok then remove_tree(stage);return nil,tostring(reason) end
        dest=checked(store,directory,true)
        if not dest or attrs(dest) or not os.rename(stage,dest) then
            remove_tree(stage);return nil,"could_not_import_archive"
        end
        return info(directory,"data",dest,attrs(dest))
    end
    -- Source paths are supplied by the host's native picker in ext_api.
    function api.import_selected(source,opts)
        opts=opts or {}
        if opts.archive then return copy_archive(source,opts.directory,opts.validate) end
        local id=opts.id
        if not id then
            id=source:match("([^/]+)$")
            if opts.directory then id=opts.directory.."/"..id end
        end
        return copy_file(source,id,opts)
    end
    function api.remove(id)
        if not parts(id) then return false,"invalid_resource_id" end
        local path=checked(root("data"),id)
        local a=path and attrs(path)
        if not a or a.mode~="file" then return false,"resource_not_found" end
        if os.remove(path) then return true end
        return false,"could_not_remove_resource"
    end
    return api
end
return Resources
