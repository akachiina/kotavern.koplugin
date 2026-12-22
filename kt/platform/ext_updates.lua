-- Manual, author-published update feeds. Repository metadata is informational:
-- no GitHub API requests, inferred archives, or automatic checks.
local Extensions = require("kt/platform/extensions")
local Storage = require("kt/files/storage")
local BgCurl = require("kt/platform/bgcurl")
local Util = require("kt/core/util")
local Updates = {}

Updates.normalize_url = Extensions.normalize_https_url

local function sources(settings)
    Extensions.enabled_map(settings)
    local ext = settings.extensions
    ext.sources = type(ext.sources) == "table" and ext.sources or {}
    return ext.sources
end

function Updates.source(entry, settings)
    if not entry or entry.bundled or entry.error then return nil end
    local saved = sources(settings)[entry.id]
    -- Old repository/channel preferences are deliberately ignored.
    local url = Updates.normalize_url(type(saved) == "table" and saved.url)
        or Updates.normalize_url(entry.update_url)
    return url and {url=url} or nil
end

-- An explicit feed for an extension that did not declare one can be
-- forgotten locally without obtaining another package.
function Updates.clear_source(entry,settings)
    if not entry or entry.bundled or entry.error or Updates.normalize_url(entry.update_url) then
        return nil,"declared update feed must be restored through a verified update"
    end
    local map=sources(settings)
    local previous=map[entry.id]
    map[entry.id]=nil
    if Storage.save_settings(settings) then return true end
    map[entry.id]=previous
    return nil,"could not save update source"
end

local function version(value)
    if type(value) ~= "string" then return nil end
    local a,b,c = value:match("^v?(%d+)%.(%d+)%.(%d+)$")
    if not a or #a>9 or #b>9 or #c>9 then return nil end
    return tonumber(a),tonumber(b),tonumber(c)
end

local function newer(a,b)
    local x,y,z=version(a)
    local i,j,k=version(b)
    if not x or not i then return false end
    return x>i or (x==i and (y>j or (y==j and z>k)))
end
Updates.version_gt = newer

local function valid_digest(digest)
    return type(digest)=="string" and #digest==64 and digest:match("^%x+$")~=nil
end

local function sha256_file(path)
    local ok_sha, sha2 = pcall(require, "ffi/sha2")
    if not ok_sha or not sha2 or not sha2.sha256 then return nil end
    local f = io.open(path, "rb")
    if not f then return nil end
    local ok,digest = pcall(function()
        local append = sha2.sha256()
        while true do
            local chunk = f:read(64 * 1024)
            if not chunk then break end
            append(chunk)
        end
        return append()
    end)
    f:close()
    return ok and valid_digest(digest) and digest:lower() or nil
end

local function select_candidate(entry,settings,url,payload)
    if type(payload)~="table" or payload.id~=(entry.manifest_id or entry.id) then
        return nil,"update feed identity does not match"
    end
    if not version(payload.version) or not version(entry.version) then
        return nil,"update versions must be numeric major.minor.patch"
    end
    local download=Updates.normalize_url(payload.download)
    if not download then return nil,"update download must be an HTTPS URL" end
    if payload.sha256~=nil and not valid_digest(payload.sha256) then return nil,"invalid update SHA-256" end
    if newer(entry.version,payload.version) then return nil,"update package is older than the installed extension" end
    local current=Updates.source(entry,settings)
    local changed=not current or current.url~=url
    local item={
        id=entry.id, url=url, version=payload.version, download_url=download,
        sha256=payload.sha256 and payload.sha256:lower() or nil,
        available=changed or newer(payload.version,entry.version),
    }
    if not item.available then item.reason="Already up to date." end
    return item
end

local function get(url,options,cb)
    local handle,err=BgCurl.get(url,options)
    if not handle then cb(nil,err or "download failed") end
    return handle
end

function Updates.check(entry,settings,cb,override)
    if not entry or entry.bundled or entry.error then cb(nil,"extension cannot be updated independently"); return end
    local source=override and {url=Updates.normalize_url(override.url)} or Updates.source(entry,settings)
    if not source or not source.url then cb(nil,"no HTTPS update feed"); return end
    return get(source.url,{
        max_time=25,max_bytes=256*1024,user_agent="KOTavern",https_only=true,
        on_done=function(path,code,err)
            if not path then
                cb(nil,(code==429 and "Update feed rate limited. Try again later.") or err or "update feed request failed")
                return
            end
            local file=io.open(path,"rb")
            local body=file and file:read("*a") or ""
            if file then file:close() end
            local ok,payload=pcall(Util.decode_json,body)
            if not ok or not body:match("^%s*{") then cb(nil,"invalid update feed"); return end
            cb(select_candidate(entry,settings,source.url,payload))
        end,
    },cb)
end

function Updates.install(entry,settings,candidate,cb,before_replace,verify_replacement)
    if not entry or entry.bundled or entry.error or not candidate or not candidate.available or candidate.id~=entry.id then
        cb(nil,"no applicable update"); return
    end
    local feed=Updates.normalize_url(candidate.url)
    local download=Updates.normalize_url(candidate.download_url)
    if not feed or not download or not version(candidate.version) or not version(entry.version)
        or newer(entry.version,candidate.version) or (candidate.sha256~=nil and not valid_digest(candidate.sha256)) then
        cb(nil,"invalid update"); return
    end
    local current=Updates.source(entry,settings)
    return get(download,{
        max_time=120,max_bytes=64*1024*1024,user_agent="KOTavern",https_only=true,
        on_done=function(path,_,err)
            if not path then cb(nil,err or "download failed");return end
            local installed=Extensions.find(entry.id,settings)
            local live_source=Updates.source(installed,settings)
            if not installed or installed.bundled or installed.version~=entry.version
                or installed.manifest_id~=entry.manifest_id
                or (live_source and live_source.url)~=(current and current.url) then
                cb(nil,"installed extension changed while downloading");return
            end
            if candidate.sha256 then
                local digest=sha256_file(path)
                if not digest then cb(nil,"could not verify package SHA-256");return end
                if digest~=candidate.sha256:lower() then cb(nil,"package SHA-256 does not match");return end
            end
            local id,problem=Extensions.install_zip(path,settings,entry.id,{
                expected_id=entry.id,manifest_id=entry.manifest_id,require_id=true,
                version=candidate.version,before_replace=before_replace,verify_replacement=verify_replacement,
                -- Do not silently change the trusted feed if an update
                -- changes its own manifest. An explicitly approved switch
                -- may be persisted after activation has succeeded.
                after_replace=function(id)
                    local map=sources(settings)
                    local previous=map[id]
                    local fresh=Extensions.find(id,settings)
                    local declared=fresh and Updates.normalize_url(fresh.update_url)
                    map[id]=declared~=feed and {url=feed} or nil
                    if Storage.save_settings(settings) then return true end
                    map[id]=previous
                    return false
                end,
            })
            cb(id,problem)
        end,
    },cb)
end

return Updates
