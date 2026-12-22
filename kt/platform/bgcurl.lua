-- One detached GET through curl, polled from the UI loop: the UI thread never
-- waits on the network. The caller gets the body as a FILE (it can be moved
-- into a cache without holding megabytes in a Lua string), and every temp
-- file is removed once the callback returns, on abort and on timeout.
--
--   local handle = BgCurl.get(url, { max_time = 20, max_bytes = 12e6, user_agent = "...",
--                                    on_done = function(body_file, http_code, err) end })
--   handle.abort()   -- kills curl, removes temp files, never calls on_done
--
-- on_done(body_file, code) on a 2xx answer with a body; on_done(nil, code, err) otherwise.

local BgCurl = {}

BgCurl.POLL = 0.3

local function quote(value)
    return "'" .. tostring(value or ""):gsub("'", "'\"'\"'") .. "'"
end

function BgCurl.get(url, opts)
    opts = opts or {}
    if type(url) ~= "string" or url == "" then return nil, "empty url" end
    local UIManager = require("ui/uimanager")
    local socket = require("socket")
    local max_time = opts.max_time or 20
    local body_file, status_file = os.tmpname(), os.tmpname()
    local function cleanup()
        os.remove(body_file)
        os.remove(status_file)
    end
    local cmd = (opts.https_only and "curl -q" or "curl") .. " -s -L --max-time " .. tostring(max_time) .. " --connect-timeout 10"
    if opts.https_only then cmd = cmd .. " --proto =https --proto-redir =https --globoff --max-redirs 5" end
    if opts.max_bytes then cmd = cmd .. " --max-filesize " .. tostring(opts.max_bytes) end
    if opts.user_agent then cmd = cmd .. " -A " .. quote(opts.user_agent) end
    cmd = cmd .. " -o " .. quote(body_file) .. ' -w "%{http_code} %{url_effective}\\n" ' .. quote(url)
        .. " > " .. quote(status_file) .. " 2>/dev/null & echo $!"
    local pipe = io.popen(cmd, "r")
    local pid = pipe and tonumber((pipe:read("*a") or ""):match("%d+"))
    if pipe then pipe:close() end
    if not pid then
        cleanup()
        return nil, "failed to spawn curl"
    end

    local started = socket.gettime()
    local timer
    local finished = false
    local function kill()
        os.execute("kill " .. tostring(pid) .. " 2>/dev/null")
    end
    local function finish(code, err, effective)
        if finished then return end
        finished = true
        local size = 0
        local file = io.open(body_file, "rb")
        if file then size = file:seek("end") or 0 file:close() end
        if opts.allowed_hosts then
            local host = effective and effective:match("^https://([^/%?#]+)")
            if not host or not opts.allowed_hosts[host:lower()] then err = "untrusted redirect" end
        end
        if opts.max_bytes and size > opts.max_bytes then err = "download exceeds size limit" end
        local good = not err and code and code >= 200 and code < 300 and size > 0
        if opts.on_done then
            pcall(opts.on_done, good and body_file or nil, code, (not good) and (err or ("HTTP " .. tostring(code))) or nil)
        end
        cleanup()
    end
    local function poll()
        timer = nil
        if finished then return end
        local file = io.open(status_file, "r")
        local text = file and file:read("*a") or ""
        if file then file:close() end
        local status, effective = text:match("^(%d%d%d) ([^\n]*)\n")
        if status then
            local code = tonumber(status)
            finish(code ~= 0 and code or nil, code == 0 and "no answer" or nil, effective)
            return
        end
        if socket.gettime() - started > max_time + 5 then
            kill()
            finish(nil, "timeout")
            return
        end
        timer = UIManager:scheduleIn(opts.poll or BgCurl.POLL, poll)
    end
    timer = UIManager:scheduleIn(opts.poll or BgCurl.POLL, poll)

    return { abort = function()
        if finished then return end
        finished = true
        if timer then UIManager:unschedule(timer) timer = nil end
        kill()
        cleanup()
    end }
end

return BgCurl
