-- Manual host-owned distribution and lifecycle. The downloader is cancellable
-- and updates are serialized; no periodic network checks.
local Extensions = require("kt/platform/extensions")
local Updates = require("kt/platform/ext_updates")
local Tasks = require("kt/platform/ext_tasks")
local Modes = require("kt/modes/registry")
local U = require("ui/uimanager")
local Sheets = require("ktui/sheets")
local Modals = require("ktui/modals")
local Notify = require("ktui/notify")
local _ = require("kt/core/i18n").t
local Manager = {}

local function refresh(app)
    app.state.extensions = Extensions.list(app.state.settings)
    app:refresh(true)
end

local function guard(app)
    if app._extension_operation then
        Notify.toast(_("An extension operation is already in progress."), "notice")
        return false
    end
    if app.state.is_generating then
        Notify.toast(_("Already generating. Stop the current response first."), "notice")
        return false
    end
    return true
end

local function begin(app, kind, id, text)
    local op = { kind=kind, id=id, text=text }
    app._extension_operation = op
    app.state.extension_transfer = op
    app:refresh(true)
    return op
end

local function end_op(app, op)
    if app._extension_operation ~= op then return false end
    app._extension_operation, app.state.extension_transfer = nil, nil
    return app._opened ~= false
end

local function before_replace(app, op)
    if app._extension_operation ~= op or app._opened == false or app.state.is_generating then return false end
    op.mode = Modes.leave(app, "reload")
    if op.id and op.kind=="update" then
        local function copy(value)
            if type(value)~="table" then return value end
            local detached={}
            for k,v in pairs(value)do detached[k]=copy(v) end
            return detached
        end
        op.saved_settings=copy((app.state.settings.extension_settings or {})[op.id])
        op.saved_enabled=(Extensions.enabled_map(app.state.settings))[op.id]
    end
    Extensions.unload_all(app)
    op.unloaded = true
    return true
end

local function reload(app, op)
    app:load_extensions()
    if op.mode and op.mode.path == app.state.current_chat_path then
        Modes.open(app, op.mode.path)
    end
end

function Manager.cancel(app, quiet)
    local op = app._extension_operation
    if not op then return false end
    app._extension_operation, app.state.extension_transfer = nil, nil
    if op.handle and op.handle.abort then pcall(op.handle.abort) end
    if not quiet then
        if op.unloaded then reload(app, op) end
        refresh(app)
        Notify.toast(_("Cancelled"), "notice")
    end
    return true
end

local function warn_pending(app)
    for _i, entry in ipairs(Extensions.loaded()) do
        if Tasks.busy(entry.id) then
            return "\n\n" .. _("Reloading extensions cancels their pending tasks.")
        end
    end
    return ""
end

local function finish_install(app, op, id, err, updating)
    if not end_op(app, op) then return end
    if not id and op.unloaded and op.kind=="update" then
        app.state.settings.extension_settings=app.state.settings.extension_settings or {}
        app.state.settings.extension_settings[op.id]=op.saved_settings
        Extensions.enabled_map(app.state.settings)[op.id]=op.saved_enabled
        require("kt/files/storage").save_settings(app.state.settings)
    end
    if op.unloaded and (not id or not op.verified) then reload(app, op) end
    if id and not op.unloaded then app:load_extensions() end
    if id and app.state.extension_update_results then app.state.extension_update_results[id] = nil end
    refresh(app)
    if id then
        local message = updating and _("Extension updated: ") .. id
            or (_("Extension installed: ") .. id .. "\n" .. _("Turn it on to use it."))
        Notify.toast(message, "done")
    else
        Notify.toast(_("Install failed: ") .. tostring(err), "problem")
    end
end

function Manager.install(app, kind)
    if not guard(app) then return end
    Sheets.confirm(app, {
        title = _("Install extension"),
        text = _("Extensions run code on your device and can read your data. Install only from people you trust.") .. warn_pending(app),
        ok_label = _("Install"),
        on_ok = function()
            local function perform(value)
                if not guard(app) then return end
                if kind=="url" and tostring(value or ""):match("^%s*$") then return end
                local op = begin(app, "install", nil, _("Installing extension…"))
                local done = function(id,err) finish_install(app,op,id,err,false) end
                local before = function() return before_replace(app,op) end
                if kind == "url" then
                    local handle = Extensions.install_url(value,app.state.settings,done,before)
                    if app._extension_operation==op then op.handle=handle end
                else
                    local options = {before_replace=before}
                    local id,err
                    if kind == "file" then id,err=Extensions.install_zip(value,app.state.settings,nil,options)
                    else id,err=Extensions.install_dir(value:match("^(.*)/manifest%.json$") or value,app.state.settings,nil,options) end
                    done(id,err)
                end
            end
            if kind=="url" then
                Modals.input(_("Install extension"),"",_("owner/name or https://…/extension.zip"),_("Install"),perform)
            else
                app:choose_file_path(perform)
            end
        end,
    })
end

-- Results are session-local. Users can check one package or inspect all
-- installed sources, sequentially to avoid network bursts and rate limits.
function Manager.check(app, id, override, after)
    if not guard(app) then return end
    local targets = {}
    if id then
        local entry = Extensions.find(id,app.state.settings)
        if entry and not entry.bundled then targets[1]=entry end
    else
        for _, entry in ipairs(Extensions.list(app.state.settings)) do
            if Updates.source(entry,app.state.settings) then targets[#targets+1]=entry end
        end
    end
    if #targets==0 then Notify.toast(_("No extension update sources."),"notice");return end
    local op=begin(app,"check",id,_("Checking extension updates…"))
    local results=app.state.extension_update_results or {}
    app.state.extension_update_results=results
    local available, failures, i=0,0,0
    local next_check
    next_check=function()
        if app._extension_operation~=op then return end
        i=i+1
        if i>#targets then
            if not end_op(app,op) then return end
            refresh(app)
            if after then after(results[id]);return end
            if id and results[id] and results[id].error then
                Notify.toast(_("Update check failed: ")..results[id].error,"problem")
            else
                Notify.toast(_("Updates available: ")..available..
                    (failures>0 and (" · ".._("Failed: ")..failures) or ""),failures>0 and "notice" or "done")
            end
            return
        end
        local entry=targets[i]
        op.text=_("Checking extension updates…").." "..i.."/"..#targets.." · "..entry.name
        app:refresh(true)
        local handle=Updates.check(entry,app.state.settings,function(candidate,err)
            if app._extension_operation~=op then return end
            results[entry.id]=candidate or {error=tostring(err),id=entry.id}
            if candidate and candidate.available then available=available+1
            elseif not candidate then failures=failures+1 end
            -- Schedule the next request rather than recursively reentering
            -- when the backend rejects a manifest synchronously.
            U:nextTick(next_check)
        end,override)
        if app._extension_operation==op then op.handle=handle end
    end
    next_check()
end

local function candidate_label(candidate)
    return candidate.version or (candidate.commit and candidate.commit:sub(1,10)) or "?"
end

local function verify_replacement(app, op, entry, updated)
    -- Disabled packages remain disabled. Verify an enabled copy before the
    -- installer drops its backup.
    if entry.enabled and not (app.state.settings.extensions or {}).safe_mode then
        reload(app, op)
        op.verified=Extensions.loaded_entry(updated)~=nil
        return op.verified
    end
    return true
end

function Manager.local_update(app,id,kind)
    if not guard(app) then return end
    local entry=Extensions.find(id,app.state.settings)
    if not entry or entry.bundled then return end
    Sheets.confirm(app,{
        title=_("Update extension"),
        text=entry.name.."\n".._("Extensions run code on your device and can read your data. Install only from people you trust.")..warn_pending(app),
        ok_label=_("Update"),
        on_ok=function()
            app:choose_file_path(function(value)
                if not guard(app) then return end
                local op=begin(app,"update",id,_("Installing extension…"))
                local options={
                    expected_id=id,manifest_id=entry.manifest_id,require_id=entry.manifest_id~=nil,
                    before_replace=function()return before_replace(app,op)end,
                    verify_replacement=function(updated)return verify_replacement(app,op,entry,updated)end,
                    validate=function(manifest)
                        if Updates.version_gt(entry.version,manifest.version) then
                            return false,"package is older than installed extension"
                        end
                        return true
                    end,
                    after_replace=function()
                        local ext=app.state.settings.extensions
                        ext.installed_builds=ext.installed_builds or {}
                        local old=ext.installed_builds[id]
                        ext.installed_builds[id]=nil
                        if require("kt/files/storage").save_settings(app.state.settings) then return true end
                        ext.installed_builds[id]=old
                        return false
                    end,
                }
                local new_id,err
                if kind=="file" then new_id,err=Extensions.install_zip(value,app.state.settings,id,options)
                else new_id,err=Extensions.install_dir(value:match("^(.*)/manifest%.json$") or value,app.state.settings,id,options) end
                finish_install(app,op,new_id,err,true)
            end)
        end,
    })
end

function Manager.apply(app, id, candidate, from_source)
    if not guard(app) then return end
    local entry=Extensions.find(id,app.state.settings)
    if not entry or entry.bundled then return end
    candidate=candidate or app.state.extension_update_results and app.state.extension_update_results[id]
    if not candidate then Manager.check(app,id);return end
    if candidate.error then
        if from_source then Notify.toast(_("Update check failed: ")..candidate.error,"problem")
        else Manager.check(app,id) end
        return
    end
    if not candidate.available then Notify.toast(_("Already up to date."),"notice");return end
    local source=Updates.source(entry,app.state.settings)
    local switched=not source or source.repo:lower()~=candidate.repo:lower()
    if not from_source and (switched or not source or source.channel~=candidate.channel) then
        Manager.check(app,id);return
    end
    Sheets.confirm(app,{
        title=switched and _("Change extension source") or _("Update extension"),
        text=entry.name.." · "..(entry.version or "?").." → "..candidate_label(candidate)..
            "\n"..candidate.repo.." · "..(candidate.channel=="commits" and _("Commits") or _("Stable"))..
            (switched and ("\n\n".._("This changes the source of code running on your device.")) or "")..warn_pending(app),
        ok_label=_("Update"),
        on_ok=function()
            if not guard(app) then return end
            local op=begin(app,"update",id,_("Downloading…").." "..entry.name)
            local handle=Updates.install(entry,app.state.settings,candidate,
                function(new_id,err) finish_install(app,op,new_id,err,true) end,
                function() return before_replace(app,op) end,
                function(updated) return verify_replacement(app,op,entry,updated) end)
            if app._extension_operation==op then op.handle=handle end
        end,
    })
end

function Manager.channel(app,id,value)
    if not guard(app) then return end
    local entry=Extensions.find(id,app.state.settings)
    local ok,err=Updates.set_channel(entry,app.state.settings,value)
    if not ok then Notify.toast(tostring(err),"problem");return end
    if app.state.extension_update_results then app.state.extension_update_results[id]=nil end
    refresh(app)
end

function Manager.source(app,id,reset)
    if not guard(app) then return end
    local entry=Extensions.find(id,app.state.settings)
    if not entry or entry.bundled then return end
    local old=Updates.source(entry,app.state.settings)
    local function selected(repo)
        repo=Updates.normalize_repo(repo)
        if not repo then Notify.toast(_("Use a GitHub repository in owner/name format."),"problem");return end
        Sheets.show(app,{title=_("Update channel"),actions={
            {label=_("Stable"),on_tap=function()
                Manager.check(app,id,{repo=repo,channel="stable"},function(result) Manager.apply(app,id,result,true) end)
            end},
            {label=_("Commits"),on_tap=function()
                Manager.check(app,id,{repo=repo,channel="commits"},function(result) Manager.apply(app,id,result,true) end)
            end},
        }})
    end
    if reset then selected(entry.repository or entry.repo);return end
    Modals.input(_("Change extension source"),old and old.repo or "",_("owner/name"),_("Next"),selected)
end

function Manager.remove(app,id)
    if not guard(app) then return end
    local op=begin(app,"remove",id,_("Remove extension"))
    if not before_replace(app,op) then end_op(app,op);return end
    local ok,err=Extensions.remove(id,app.state.settings)
    end_op(app,op)
    reload(app,op)
    if app.state.extension_update_results then app.state.extension_update_results[id]=nil end
    refresh(app)
    Notify.toast(ok and (_("Extension removed: ")..id)
        or (_("Could not remove the extension: ")..tostring(err)),ok and "done" or "problem")
end

return Manager
