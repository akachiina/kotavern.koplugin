-- Manual extension distribution. Network requests use the same detached
-- transfer as the host's remote resources. No periodic checks.
local Extensions = require("kt/platform/extensions")
local Storage = require("kt/files/storage")
local BgCurl = require("kt/platform/bgcurl")
local Util = require("kt/core/util")
local Updates = {}

function Updates.normalize_repo(value)
    if type(value) ~= "string" then return nil end
    value = value:match("^%s*(.-)%s*$")
    value = value:match("^https://github%.com/([^/]+/[^/]+)/?$") or value
    if not value:match("^[%w%-]+/[%w_.%-]+$") then return nil end
    local repo = value:match("/(.+)$")
    if repo == "." or repo == ".." then return nil end
    return value
end

local function channel(value)
    return value == "commits" and "commits" or "stable"
end

local function same_repo(a,b)
    return a and b and a:lower() == b:lower()
end

local function states(settings)
    Extensions.enabled_map(settings)
    local ext = settings.extensions
    ext.sources = type(ext.sources) == "table" and ext.sources or {}
    ext.installed_builds = type(ext.installed_builds) == "table" and ext.installed_builds or {}
    return ext.sources, ext.installed_builds
end

function Updates.source(entry, settings)
    if not entry or entry.bundled or entry.error then return nil end
    local sources = states(settings)
    local saved = sources[entry.id]
    saved = type(saved) == "table" and saved or {}
    local repo = Updates.normalize_repo(saved.repo or entry.repository or entry.repo)
    if not repo then return nil end
    return {repo=repo, channel=channel(saved.channel or entry.channel)}
end

function Updates.set_channel(entry, settings, preference)
    if preference ~= "stable" and preference ~= "commits" then return nil, "invalid channel" end
    if not Updates.source(entry, settings) then return nil, "no update source" end
    local sources = states(settings)
    local old = sources[entry.id]
    sources[entry.id] = {repo=type(old)=="table" and old.repo or nil, channel=preference}
    if Storage.save_settings(settings) then return true end
    sources[entry.id] = old
    return nil, "could not save update channel"
end

-- A GitHub URL installation knows its actual source even if an older package
-- didn't declare one. A separately stored override never edits the manifest.
function Updates.record_url(settings, id, repo, preference)
    local sources = states(settings)
    local old = sources[id]
    sources[id] = {repo=repo, channel=channel(preference or "commits")}
    if Storage.save_settings(settings) then return true end
    sources[id] = old
    return false
end

local function version(value)
    if type(value) ~= "string" then return nil end
    local a,b,c = value:match("^v?(%d+)%.(%d+)%.(%d+)$")
    if not a then return nil end
    return tonumber(a),tonumber(b),tonumber(c)
end

local function newer(a,b)
    local x,y,z=version(a)
    if not x then return false end
    local i,j,k=version(b)
    if not i then return true end
    return x>i or (x==i and (y>j or (y==j and z>k)))
end
Updates.version_gt = newer

local function selected(entry, settings, source, payload)
    local _, builds = states(settings)
    local old = builds[entry.id]
    old = type(old) == "table" and old or {}
    local current = Updates.source(entry, settings)
    local changed = not current or not same_repo(current.repo,source.repo) or current.channel~=source.channel
    local item = {repo=source.repo,channel=source.channel, id=entry.id}
    if source.channel == "stable" then
        local best
        for _, release in ipairs(payload) do
            if type(release)=="table" and release.draft~=true and release.prerelease~=true and version(release.tag_name)
                and (not best or newer(release.tag_name,best.tag_name)) then best=release end
        end
        if not best then return nil, "no stable versioned release found" end
        item.version=best.tag_name:gsub("^v","")
        item.tag=best.tag_name
        item.notes=type(best.body)=="string" and best.body or ""
        -- Source archive is the standard GitHub distribution. A release
        -- must contain a manifest at its root, with the same version as tag.
        item.download_url="https://github.com/"..source.repo.."/archive/refs/tags/"..item.tag..".zip"
        item.available=changed or old.channel=="commits" or newer(item.version,entry.version)
    else
        local first=payload[1]
        local sha=type(first)=="table" and first.sha
        if type(sha)~="string" or #sha~=40 or not sha:match("^%x+$") then return nil,"could not read latest commit" end
        item.commit=sha:lower()
        item.download_url="https://github.com/"..source.repo.."/archive/"..item.commit..".zip"
        item.available=changed or old.channel~="commits" or not same_repo(old.repo,source.repo) or old.commit~=item.commit
    end
    if not item.available then item.reason="Already up to date." end
    return item
end
Updates.select = selected

local function get(url, options, cb)
    local handle, err = BgCurl.get(url, options)
    if not handle then cb(nil,err or "download failed") end
    return handle
end

function Updates.check(entry, settings, cb, override)
    if not entry or entry.bundled or entry.error then cb(nil,"extension cannot be updated independently"); return end
    local source = override and {repo=Updates.normalize_repo(override.repo),channel=channel(override.channel)} or Updates.source(entry,settings)
    if not source or not source.repo then cb(nil,"repository must look like owner/name"); return end
    local endpoint=source.channel=="stable" and "/releases?per_page=100" or "/commits?per_page=1"
    return get("https://api.github.com/repos/"..source.repo..endpoint,{
        max_time=25,max_bytes=4*1024*1024,user_agent="KOTavern",https_only=true,allowed_hosts={["api.github.com"]=true},
        on_done=function(path,code,err)
            if not path then
                local msg=(code==403 or code==429) and "GitHub access forbidden or rate limited. Try again later." or err
                cb(nil,msg or "GitHub request failed"); return
            end
            local f=io.open(path,"rb")
            local body=f and f:read("*a") or ""
            if f then f:close() end
            local ok,payload=pcall(Util.decode_json,body)
            if not ok or type(payload)~="table" or not body:match("^%s*%[") then cb(nil,"invalid GitHub response"); return end
            cb(selected(entry,settings,source,payload))
        end,
    },cb)
end

function Updates.install(entry,settings,candidate,cb,before_replace,verify_replacement)
    if not entry or entry.bundled or entry.error or not candidate or not candidate.available or candidate.id~=entry.id then
        cb(nil,"no applicable update"); return
    end
    local repo=Updates.normalize_repo(candidate.repo)
    if not repo then cb(nil,"invalid update source"); return end
    local url
    if candidate.channel=="stable" and version(candidate.version) and version(candidate.tag) and candidate.tag:gsub("^v","")==candidate.version then
        url="https://github.com/"..repo.."/archive/refs/tags/"..candidate.tag..".zip"
    elseif candidate.channel=="commits" and type(candidate.commit)=="string" and #candidate.commit==40 and candidate.commit:match("^%x+$") then
        url="https://github.com/"..repo.."/archive/"..candidate.commit..".zip"
    end
    if not url then cb(nil,"invalid update"); return end
    local current=Updates.source(entry,settings)
    local switching=not current or not same_repo(current.repo,repo)
    return get(url,{max_time=120,max_bytes=64*1024*1024,user_agent="KOTavern",https_only=true,allowed_hosts={["github.com"]=true,["codeload.github.com"]=true},
        on_done=function(path,_,err)
            if not path then cb(nil,err or "download failed"); return end
            -- Re-read the installed identity after the asynchronous request.
            local installed=Extensions.find(entry.id,settings)
            if not installed or installed.bundled or installed.version~=entry.version or installed.manifest_id~=entry.manifest_id then
                cb(nil,"installed extension changed while downloading");return
            end
            local id,problem=Extensions.install_zip(path,settings,entry.id,{
                expected_id=entry.id,manifest_id=entry.manifest_id,
                require_id=switching or entry.manifest_id~=nil,
                version=candidate.version,before_replace=before_replace,verify_replacement=verify_replacement,
                validate=function(manifest)
                    if not version(manifest.version) then return false,"package version must be numeric major.minor.patch" end
                    if newer(entry.version,manifest.version) then return false,"package is older than installed extension" end
                    return true
                end,
                after_replace=function(id)
                    local sources, builds=states(settings)
                    local previous_source, previous_build=sources[id],builds[id]
                    local fresh=Extensions.find(id,settings)
                    local declared=fresh and Updates.normalize_repo(fresh.repo)
                    sources[id]={repo=not same_repo(declared,repo) and repo or nil,channel=candidate.channel}
                    builds[id]={repo=repo,channel=candidate.channel,commit=candidate.commit,version=candidate.version}
                    if Storage.save_settings(settings) then return true end
                    sources[id],builds[id]=previous_source,previous_build
                    return false
                end,
            })
            cb(id,problem)
        end,
    },cb)
end

return Updates
