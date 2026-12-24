-- HTTP client for OpenAI Chat Completions API.
-- Supports both synchronous (LuaSocket) and streaming (curl background) modes.

local socket = require("socket")
local http = require("socket.http")
local ltn12 = require("ltn12")
local json = require("json")
local OpenAI = require("kt/providers/openai")
local Providers = require("kt/providers/registry")

local ok_https, https = pcall(require, "ssl.https")
local ok_socketutil, socketutil = pcall(require, "socketutil")

local Client = {}
Client.TEST_SECONDS = 30 -- a connection test fails after this long

Client.extended_sampler_caps = OpenAI.extended_sampler_caps
Client.parse_reasoning_delta = OpenAI.parse_reasoning_delta
Client.content_text = OpenAI.content_text

function Client:build_payload(messages, connection, preset, stream)
    return Providers.for_connection(connection).payload(messages, connection, preset, stream)
end

-- Default timeout values
local DEFAULT_TIMEOUT = 30
local STREAM_TIMEOUT = 120
local POLL_INTERVAL = 0.3
-- Configurable at runtime (Settings → Network; see Client:set_timeouts).
local SYNC_TIMEOUT = DEFAULT_TIMEOUT
local STREAM_IDLE_TIMEOUT = STREAM_TIMEOUT
-- Transient-failure retry (SillyTavern backoff parity): 429/5xx only,
-- non-streaming backends. See Client:set_retries / Client.should_retry.
local RETRY_MAX = 1
local RETRY_BASE_DELAY = 2

-- Shared across all Client instances so abort_stream() works even if the
-- caller re-creates a Client (Stop button).
local active_streams = {}

local function shell_escape(value)
    value = tostring(value or "")
    return "'" .. value:gsub("'", "'\"'\"'") .. "'"
end

-- Headers carry the API key, so curl reads them from a private -K file instead
-- of the command line, which any process listing shows. os.tmpname creates the
-- file readable by the owner only. Returns the path, or nil.
local function header_config(headers)
    local path = os.tmpname()
    local f = io.open(path, "w")
    if not f then return nil end
    for k, v in pairs(headers) do
        local line = (k .. ": " .. v):gsub("[\r\n]", " "):gsub("\\", "\\\\"):gsub('"', '\\"')
        f:write('header = "', line, '"\n')
    end
    f:close()
    return path
end

local function process_alive(pid)
    -- LuaJIT's os.execute returns the raw exit code; Lua 5.x returns nil,"exit",code.
    local a, b, c = os.execute("kill -0 " .. tostring(pid) .. " 2>/dev/null")
    if a == true then return true end
    if type(a) == "number" then return a == 0 end
    if type(b) == "string" and type(c) == "number" then return c == 0 end
    return false
end

function Client:new()
    local o = {}
    setmetatable(o, self)
    self.__index = self
    return o
end

-- Configure the SSE poll interval (Settings → streaming chunk interval)
function Client:set_poll_interval(seconds)
    local s = tonumber(seconds)
    if s and s > 0 then
        POLL_INTERVAL = s
    end
end

-- Configure timeouts (seconds): sync request cap and stream idle cap.
function Client:set_timeouts(sync_s, stream_s)
    local n = tonumber(sync_s)
    if n and n > 0 then SYNC_TIMEOUT = n end
    n = tonumber(stream_s)
    if n and n > 0 then STREAM_IDLE_TIMEOUT = n end
end

-- Configure how many times a transient failure (429/5xx) is retried.
function Client:set_retries(n)
    local r = tonumber(n)
    if r and r >= 0 then RETRY_MAX = math.floor(r) end
end

-- Whether a failed attempt should be retried (SillyTavern parity: only
-- transient failures - 429 rate limit and 5xx - with base-2s backoff).
function Client.should_retry(status, attempt, limit)
    if status == nil or attempt > (limit or RETRY_MAX) then return false end
    return status == 429 or (status >= 500 and status < 600)
end

-- Human name of a well-known provider preset matching base_url (nil when
-- custom/empty). Used so the connection editor shows WHICH provider is
-- configured instead of a permanent "(empty)". Comparison ignores a trailing
-- slash and a trailing /chat/completions (both are stripped by chat_url).
function Client.provider_name(base_url)
    if not base_url or base_url == "" then return nil end
    local norm = tostring(base_url):gsub("/+$", ""):gsub("/chat/completions$", "")
    for _, p in ipairs(require("kt/providers/presets")) do
        local pu = tostring((p and p.url) or ""):gsub("/+$", "")
        if pu ~= "" and norm == pu then
            return p.name
        end
    end
    return nil
end

-- Last HTTP failure detail for diagnostics (set by every error decoder,
-- cleared when a new request starts; single-threaded UI, last-wins).
-- Keep size, not contents: a provider may echo credentials or a prompt.
Client.last_http = nil

local function note_http(status, body)
    Client.last_http = { status = status and status >= 100 and status <= 599 and status or nil,
        body_bytes = type(body) == "number" and body or #(body or "") }
end

local function url_host(base_url)
    local authority = tostring(base_url or ""):lower():match("^https?://([^/?#%s]+)") or ""
    return (authority:gsub("^.*@", ""))
end

-- One-line error context prefix: "Name (host) · model". All parts are
-- dynamic (provider names/URLs are never translated); missing pieces are
-- omitted. Status appended only when known (mid-stream errors have none -
-- HTTP 200 was already committed when the error event arrived).
function Client.describe_error(connection, model, status, message)
    local parts = {}
    if type(connection) == "table" then
        local name = connection.name
        local host = url_host(connection.base_url)
        if type(name) == "string" and name ~= "" and host ~= "" then
            parts[#parts + 1] = name .. " (" .. host .. ")"
        elseif type(name) == "string" and name ~= "" then
            parts[#parts + 1] = name
        elseif host ~= "" then
            parts[#parts + 1] = host
        end
    end
    if type(model) == "string" and model ~= "" then
        parts[#parts + 1] = model
    end
    local head = (#parts > 0) and (table.concat(parts, " · ") .. ": ") or ""
    message = tostring(message or "")
    local tail = ""
    if type(status) == "number" and status >= 300 and status <= 599
        and not message:find("HTTP " .. status .. "%f[%D]") then
        tail = " (HTTP " .. status .. ")"
    end
    return head .. message .. tail
end

-- Key diagnostics: length and anomaly flags, never any characters of the key.
-- NEVER the key value.
function Client.key_fingerprint(key)
    if type(key) ~= "string" or key == "" then
        return "none"
    end
    local flags = {}
    if key:lower():match("^bearer%s+") then
        flags[#flags + 1] = "bearer-prefix"
    end
    if key ~= key:match("^%s*(.-)%s*$") then
        flags[#flags + 1] = "whitespace"
    end
    local fp = "len=" .. tostring(#key)
    if #flags > 0 then
        fp = fp .. " [" .. table.concat(flags, ",") .. "]"
    end
    return fp
end

-- Names of the headers a request would carry (values never leave here).
function Client.header_names(connection)
    local names = {}
    for k in pairs(Providers.for_connection(connection or {}).headers(connection or {})) do
        names[#names + 1] = k
    end
    table.sort(names)
    return names
end

-- Multi-line debug bundle for debug.txt. No secrets: key fingerprint only.
function Client.debug_entry(o)
    o = o or {}
    local conn = (type(o.connection) == "table") and o.connection or {}
    local lines = { "=== kotavern api error @ " .. os.date("%Y-%m-%d %H:%M:%S") .. " ===" }
    lines[#lines + 1] = "connection: " .. tostring(conn.name or "?")
    lines[#lines + 1] = "host: " .. url_host(conn.base_url)
    lines[#lines + 1] = "model: " .. tostring(o.model or "?")
    lines[#lines + 1] = "backend: " .. tostring(o.backend or "?")
    lines[#lines + 1] = "key: " .. Client.key_fingerprint(conn.api_key)
    lines[#lines + 1] = "status: " .. tostring((o.status ~= nil) and o.status or "none")
    lines[#lines + 1] = "response bytes: " .. tostring(o.body_bytes or 0)
    return table.concat(lines, "\n")
end

-- Endpoint families for extended-sampler gating (v0.6.8, SillyTavern source
-- parity: only sources that declare the extended samplers send them). Strict
-- OpenAI-compatible endpoints reject unknown params with HTTP 400
-- ("Validation: Unsupported parameter(s): `top_a`"). Returns
-- allow_extended, allow_top_a:
--   openrouter.ai   → full set (ST OPENROUTER source parity)
--   localhost / LAN → top_k/min_p/repetition_penalty (llama.cpp, koboldcpp,
--                     LM Studio and friends accept them; top_a is rare)
--   everything else → base set only (ST CUSTOM parity)
-- A connection made for an extension's API cannot be sent while it is off.
local MISSING_PROVIDER = "This connection needs an API type that is not available. Turn its extension on."
local function missing_provider(connection)
    return connection.provider ~= nil and Providers.get(connection.provider) == nil
end

-- Only the built-in hosted services have a known requirement. A custom
-- endpoint (including IPv6, mDNS, or a reverse proxy) decides for itself.
local keyed_hosts = {}
for _, preset in ipairs(require("kt/providers/presets")) do
    if preset.url:match("^https://") and preset.name ~= "Pollinations (free)" then
        keyed_hosts[url_host(preset.url)] = true
    end
end
keyed_hosts["api.anthropic.com"] = true

-- Classify the endpoint, not the adapter. A loopback server may still
-- require authentication (e.g. a local proxy).
function Client.is_loopback(base_url)
    local a = tostring(base_url or ""):lower():match("^https?://([^/?#]+)")
    if not a then return false end
    local host = a:match("^([^:%[%]]+):%d+$") or a:match("^(%[[^%]]+%]):%d+$") or a
    if host == "localhost" or host == "localhost." or host == "[::1]" or host == "[0:0:0:0:0:0:0:1]" then return true end
    local b,c,d = host:match("^127%.(%d+)%.(%d+)%.(%d+)$")
    return b ~= nil and tonumber(b) <= 255 and tonumber(c) <= 255 and tonumber(d) <= 255
end

function Client.requires_api_key(base_url)
    return keyed_hosts[url_host(base_url)] == true
end

-- A 401 challenges authentication. A 403 can deny an authenticated user.
local function with_auth_hint(msg, code)
    if code == 401 then
        return tostring(msg or "") .. " (check the API key)"
    end
    return msg
end

-- Provider-controlled error text is not safe to print: even a structured
-- JSON or SSE error.message can contain the submitted prompt or an API key.
local diagnostic_codes = {
    context_length_exceeded = true, invalid_request_error = true, model_not_found = true,
    invalid_api_key = true, authentication_error = true, permission_error = true,
    insufficient_quota = true, rate_limit_exceeded = true, overloaded_error = true,
}
local function provider_error(status, data, finish)
    if finish == "refusal" then return "The provider declined this request." end
    if finish == "content_filter" then return "The provider blocked this request." end
    local msg = status and ("API error (HTTP " .. status .. ")") or "Provider error"
    if type(data) == "string" then
        local ok, parsed = pcall(require("kt/core/util").decode_json, data)
        data = ok and parsed or nil
    end
    if type(data) == "table" then
        local detail = type(data.error) == "table" and data.error or data
        local key = diagnostic_codes[detail.code] and detail.code or detail.type
        if diagnostic_codes[key] then msg = msg .. ": " .. key end
    end
    return with_auth_hint(msg, status)
end

-- The provider is extension code. Validate its boundary before using its
-- values or starting a transport; an adapter error must settle the request.
local function provider_call(provider, name, expected, ...)
    local ok, value = pcall(provider[name], ...)
    if not ok then
        return nil, "Provider callback failed: " .. name
    end
    if type(value) ~= expected then
        return nil, "Invalid provider result: " .. name
    end
    return value
end

local function request_headers(provider, connection)
    local headers, err = provider_call(provider, "headers", "table", connection)
    if not headers then return nil, err end
    for key, value in pairs(headers) do
        if type(key) ~= "string" or type(value) ~= "string" then
            return nil, "Invalid provider result: headers"
        end
    end
    return headers
end

local function prepare_request(provider, messages, connection, preset, stream, tools)
    local url, err = provider_call(provider, "chat_url", "string", connection, preset, stream)
    if not url then return nil, err end
    if url == "" then return nil, "Invalid provider result: chat_url" end
    if provider.supports_tools == false then tools = nil end
    local payload
    payload, err = provider_call(provider, "payload", "table", messages, connection, preset, stream, tools)
    if not payload then return nil, err end
    local ok, encoded = pcall(json.encode, payload)
    if not ok then return nil, "Failed to encode request" end
    local headers
    headers, err = request_headers(provider, connection)
    if not headers then return nil, err end
    return { url = url, encoded = encoded, headers = headers, payload = payload }
end

-- Both parsers return structured values. Keep malformed extension results
-- out of generation/pagination callbacks as well as the transport itself.
local function parse_provider(provider, name, data, ...)
    if type(data) ~= "table" then return nil, "Invalid API response format" end
    local out, err = provider_call(provider, name, "table", data, ...)
    if not out then return nil, err end
    for _, field in ipairs({ "content", "text", "reasoning", "finish", "error" }) do
        if out[field] ~= nil and type(out[field]) ~= "string" then
            return nil, "Invalid provider result: " .. name .. "." .. field
        end
    end
    for _, field in ipairs({ "choices", "usage", "tool_calls", "native_turn", "native_fragment" }) do
        if out[field] ~= nil and type(out[field]) ~= "table" then
            return nil, "Invalid provider result: " .. name .. "." .. field
        end
    end
    for _, choice in ipairs(out.choices or {}) do
        if type(choice) ~= "string" then return nil, "Invalid provider result: " .. name .. ".choices" end
    end
    for _, call in ipairs(out.tool_calls or {}) do
        if type(call) ~= "table"
            or (call.index ~= nil and type(call.index) ~= "number")
            or (call.id ~= nil and type(call.id) ~= "string")
            or (call.native_id ~= nil and type(call.native_id) ~= "string")
            or (call.name ~= nil and type(call.name) ~= "string")
            or (call.arguments ~= nil and type(call.arguments) ~= "string") then
            return nil, "Invalid provider result: " .. name .. ".tool_calls"
        end
    end
    return out
end

-- Prompt shaping applies to the user's prompt, not the ordered tool
-- exchange appended by Generation. Recombining tool messages drops IDs and
-- native signatures and can change a valid tool turn into arbitrary text.
local function post_process(messages, mode)
    local first_tool
    for i, message in ipairs(messages) do
        if message.tool_calls or message.role == "tool" then first_tool = i; break end
    end
    local Models = require("kt/domain/models")
    if not first_tool then return Models.post_process_messages(messages, mode) end
    local prefix = {}
    for i = 1, first_tool - 1 do prefix[#prefix + 1] = messages[i] end
    prefix = Models.post_process_messages(prefix, mode)
    for i = first_tool, #messages do prefix[#prefix + 1] = messages[i] end
    return prefix
end

-- Forward declarations (defined below chat_completion)
local handle_http_response
local curl_completion

function Client:chat_completion(messages, connection, preset, callback, backend, tools)
    Client.last_http = nil
    if type(preset) == "function" then
        callback = preset
        preset = {}
    end
    preset = preset or {}
    if not connection or not connection.base_url then
        local err = "No API URL configured"
        if callback then callback(nil, err) end
        return nil, err
    end
    if missing_provider(connection) then
        if callback then callback(nil, MISSING_PROVIDER) end
        return nil, MISSING_PROVIDER
    end
    -- Prompt post-processing (SillyTavern custom-endpoint parity): shape the
    -- message array for restrictive endpoints before building the payload.
    local post = connection.post_processing
    if post and post ~= "" and post ~= "none" then
        messages = post_process(messages, post)
    end

    local provider = Providers.for_connection(connection)
    local prepared, err = prepare_request(provider, messages, connection, preset, false, tools)
    if not prepared then
        if callback then callback(nil, err) end
        return nil, err
    end
    local url, encoded, headers = prepared.url, prepared.encoded, prepared.headers
    -- Only the foreground generation installs this observer. Auxiliary
    -- extension requests do not overwrite its snapshot. Inspection failures
    -- must never prevent a model request.
    if self.inspect_request then
        pcall(self.inspect_request, prepared.payload, #encoded, messages)
    end
    prepared.payload = nil
    backend = backend or "curl_bg"

    if backend ~= "http_sync" then
        return curl_completion(url, headers, encoded, callback, backend, provider, preset._max_time)
    end

    headers["Content-Length"] = tostring(#encoded)

    -- Sync socket retries transient failures (429/5xx) with backoff.
    local attempt = 0
    while true do
        local sink = {}
        local request = {
            url = url,
            method = "POST",
            headers = headers,
            source = ltn12.source.string(encoded),
            sink = ltn12.sink.table(sink),
        }

        local requester = http
        if url:match("^https://") then
            if not ok_https then
                local err = "HTTPS support unavailable in this build"
                if callback then callback(nil, err) end
                return nil, err
            end
            requester = https
        end

        if ok_socketutil then
            socketutil:set_timeout(SYNC_TIMEOUT, SYNC_TIMEOUT * 3)
        end

        local res_status, res_status_code, _, status = requester.request(request)

        if ok_socketutil then
            socketutil:reset_timeout()
        end

        if not res_status then
            local why = tostring(res_status_code or status or ""):lower()
            local err = why == "timeout" and "Request timed out"
                or why == "connection refused" and "Could not connect to server"
                or why == "host not found" and "Could not resolve host"
                or "No response from server"
            note_http(nil, nil)
            if callback then callback(nil, err) end
            return nil, err
        end

        local body = table.concat(sink)
        local code = tonumber(res_status_code)
        if Client.should_retry(code, attempt + 1) then
            attempt = attempt + 1
            socket.sleep(RETRY_BASE_DELAY * attempt)
        else
            return handle_http_response(body, code, callback, provider)
        end
    end
end

-- Parse a (status_code, body) pair into the callback contract.
-- (Exposed on Client for the headless harness: exact-shape error bodies.)
handle_http_response = function(body, code, callback, provider)
    provider = provider or OpenAI
    if not code or code == 0 then
        note_http(nil, nil)
        if callback then callback(nil, "No response from server") end
        return nil, "No response from server"
    end
    if code and (code < 200 or code >= 300) then
        note_http(code, body)
        local err_msg = provider_error(code, body)
        if callback then callback(nil, err_msg) end
        return nil, err_msg
    end

    local ok_data, data = pcall(require("kt/core/util").decode_json, body)
    if not ok_data or not data then
        note_http(code, body)
        local err = "Invalid API response"
        if callback then callback(nil, err) end
        return nil, err
    end
    -- LuaJSON decodes null into a truthy sentinel function; without this,
    -- `"content": null` would leak through the guard below as content.
    if type(data) == "table" then
        local Util = require("kt/core/util")
        data = Util.clean_json(data)
    end

    local out, parse_err = parse_provider(provider, "parse_response", data)
    if not out then
        note_http(code, body)
        if callback then callback(nil, parse_err) end
        return nil, parse_err
    end
    if out.error then
        note_http(code, body)
        local err = provider_error(nil, data, out.finish)
        if callback then callback(nil, err) end
        return nil, err
    end

    local content = out.content
    if out.tool_calls then content = content or "" end
    if type(content) ~= "string" then
        -- Known finish reasons help explain why a valid reply had no text.
        note_http(code, body)
        local err = "Unexpected API response format"
        if out.finish == "length" or out.finish == "stop" or out.finish == "content_filter"
            or out.finish == "tool_calls" then
            err = err .. " (finish_reason: " .. out.finish .. ")"
        elseif out.reasoning then
            err = err .. " (the model sent reasoning only, no text)"
        end
        if callback then callback(nil, err) end
        return nil, err
    end

    if callback then
        callback(content, nil, out.choices, out.reasoning, out.usage, out.finish, out.tool_calls, out.native_turn)
    end
    return content, nil, out.reasoning, out.usage, out.finish
end

-- Exposed for the headless harness: exact response shapes can be exercised
-- without a provider (see the content-parts checks in tools/ui_smoke.lua).
Client.handle_http_response = function(body, code, callback, provider)
    return handle_http_response(body, code, callback, provider)
end

-- Non-streaming completion via curl.
-- curl_sync: blocks until curl finishes (io.popen).
-- curl_bg:   spawns curl in background, polls for the HTTP code, fires the
--            callback asynchronously so the UI never freezes.
-- Parse only curl's final marker and numerical exit diagnostic; never show
-- stderr (it can contain a private endpoint, path or query).
local function curl_result(output)
    output = output or ""
    local code = tonumber(output:match("^%s*(%d%d%d)%s*$") or output:match("\n(%d%d%d)%s*$"))
    local err = output:match("^curl: %((%d+)%)")
    if err == "28" then return code, "Request timed out" end
    if err == "6" then return code, "Could not resolve host" end
    if err == "7" then return code, "Could not connect to server" end
    if err or not code or code == 0 then return code, "No response from server" end
    return code
end

curl_completion = function(url, headers, encoded, callback, backend, provider, max_time)
    local req_file = os.tmpname()
    local resp_file = os.tmpname()
    local status_file = os.tmpname()

    local f = io.open(req_file, "w")
    if not f then
        if callback then callback(nil, "Failed to create temp file") end
        return nil, "Failed to create temp file"
    end
    f:write(encoded)
    f:close()

    local retry_limit = max_time and 0 or RETRY_MAX -- bounded connection tests never retry
    max_time = max_time or math.floor(SYNC_TIMEOUT * 4)
    local cmd = 'curl -sS --max-time ' .. tostring(max_time) .. ' -X POST -w "\\n%{http_code}\\n"'
    local headers_file = header_config(headers)
    if not headers_file then
        os.remove(req_file)
        if callback then callback(nil, "Failed to create temp file") end
        return nil, "Failed to create temp file"
    end
    cmd = cmd .. " -K " .. shell_escape(headers_file)
    cmd = cmd
        .. " -d @" .. shell_escape(req_file)
        .. " " .. shell_escape(url)
        .. " -o " .. shell_escape(resp_file)

    local function cleanup()
        os.remove(req_file)
        os.remove(resp_file)
        os.remove(status_file)
        os.remove(headers_file)
    end

    local function handle(code_str)
        local http_code, transport_error = curl_result(code_str)
        if transport_error then
            -- No usable status (curl killed, disk full...): report as network
            -- failure instead of pretending HTTP 200 with an empty body.
            cleanup()
            note_http(nil, nil)
            if callback then callback(nil, transport_error) end
            return nil, transport_error
        end
        local fr = io.open(resp_file, "r")
        local resp = fr and fr:read("*a") or ""
        if fr then fr:close() end
        cleanup()
        return handle_http_response(resp, http_code, callback, provider)
    end

    if backend == "curl_sync" then
        -- Sync curl retries transient failures (429/5xx) with backoff.
        local attempt = 0
        while true do
            local p = io.popen(cmd .. " 2>&1", "r")
            if not p then
                cleanup()
                if callback then callback(nil, "Failed to spawn curl") end
                return nil, "Failed to spawn curl"
            end
            local code_str = p:read("*a")
            p:close()
            local http_code = curl_result(code_str)
            if Client.should_retry(http_code, attempt + 1, retry_limit) then
                attempt = attempt + 1
                socket.sleep(RETRY_BASE_DELAY * attempt)
            else
                return handle(code_str)
            end
        end
    end

    -- curl_bg: run in the background, poll for the HTTP code. The pid is kept
    -- so the request can be aborted (Stop, leaving the chat, closing the app)
    -- instead of running to its timeout with the key file still on disk.
    local UIManager = require("ui/uimanager")
    local timer, pid, start_time
    local settled, attempt = false, 0
    local start_attempt
    local function schedule(delay, action)
        timer = action
        UIManager:scheduleIn(delay, action)
    end

    local function poll()
        if settled then return end
        local fs = io.open(status_file, "r")
        local content = fs and fs:read("*a")
        if fs then fs:close() end
        local code = curl_result(content)
        if code then
            pid = nil -- curl has written its final status
            if Client.should_retry(code, attempt, retry_limit) then
                schedule(RETRY_BASE_DELAY * attempt, start_attempt)
            else
                settled = true
                handle(content)
            end
            return
        end
        if socket.gettime() - start_time > max_time + 5 then
            settled = true
            os.execute("kill " .. tostring(pid) .. " 2>/dev/null")
            cleanup()
            note_http(nil, nil)
            if callback then callback(nil, "Request timed out") end
            return
        end
        schedule(POLL_INTERVAL, poll)
    end

    start_attempt = function()
        if settled then return end
        attempt = attempt + 1
        if attempt > 1 then
            -- Preserve the private tempfile while clearing the prior HTTP code.
            local status = io.open(status_file, "w")
            if not status then
                settled = true
                cleanup()
                if callback then callback(nil, "Failed to create temp file") end
                return
            end
            status:close()
        end
        local bg_cmd = string.format("%s > %s 2>&1 & echo $!", cmd, shell_escape(status_file))
        local pipe = io.popen(bg_cmd, "r")
        pid = pipe and tonumber((pipe:read("*a") or ""):match("%d+"))
        if pipe then pipe:close() end
        if not pid then
            settled = true
            cleanup()
            if callback then callback(nil, "Failed to spawn curl") end
            return nil, "Failed to spawn curl"
        end
        start_time = socket.gettime()
        schedule(POLL_INTERVAL, poll)
        return true
    end
    local started, err = start_attempt()
    if not started then return nil, err end
    local function abort()
        if settled then return end
        settled = true
        if timer then UIManager:unschedule(timer) end
        if pid then os.execute("kill " .. tostring(pid) .. " 2>/dev/null") end
        cleanup()
    end
    return nil, "background", abort
end

-- Streaming chat completion via curl background process.
-- Calls on_chunk(chunk_text, accumulated_text) for each SSE chunk
-- Calls on_done(full_text) when stream completes
-- Calls on_error(error_message) on failure
-- Returns a stream_id that can be used to abort via abort_stream()
function Client:start_stream(messages, connection, preset, on_chunk, on_done, on_error, tools)
    preset = preset or {}
    -- Fresh diagnostics per request (see chat_completion).
    Client.last_http = nil
    if not connection or not connection.base_url then
        if on_error then on_error("No API URL configured") end
        return nil
    end
    if missing_provider(connection) then
        if on_error then on_error(MISSING_PROVIDER) end
        return nil
    end

    -- Prompt post-processing (SillyTavern custom-endpoint parity).
    local post = connection.post_processing
    if post and post ~= "" and post ~= "none" then
        messages = post_process(messages, post)
    end

    local provider = Providers.for_connection(connection)
    local prepared, err = prepare_request(provider, messages, connection, preset, true, tools)
    if not prepared then
        if on_error then on_error(err) end
        return nil
    end
    local url, encoded, headers = prepared.url, prepared.encoded, prepared.headers
    -- Only the foreground generation installs this observer. Auxiliary
    -- extension requests do not overwrite its snapshot. Inspection failures
    -- must never prevent a model request.
    if self.inspect_request then
        pcall(self.inspect_request, prepared.payload, #encoded, messages)
    end
    prepared.payload = nil

    -- Temp files for request and response
    local req_file = os.tmpname()
    local resp_file = os.tmpname()
    local status_file = os.tmpname()

    local f = io.open(req_file, "w")
    if not f then
        os.remove(req_file)
        os.remove(resp_file)
        os.remove(status_file)
        if on_error then on_error("Failed to create temp file") end
        return nil
    end
    f:write(encoded)
    f:close()

    -- Build curl command (auth header only if an API key is present).
    -- The HTTP status is captured to status_file when curl exits so that
    -- 4xx/5xx bodies can be reported instead of a generic stream error.
    local cmd = "curl -s -N -X POST"
    local headers_file = header_config(headers)
    if not headers_file then
        os.remove(req_file)
        os.remove(resp_file)
        os.remove(status_file)
        if on_error then on_error("Failed to create temp file") end
        return nil
    end
    cmd = cmd .. " -K " .. shell_escape(headers_file)
    cmd = cmd
        .. " -d @" .. shell_escape(req_file)
        .. " " .. shell_escape(url)
        .. " -o " .. shell_escape(resp_file)
        .. " -w %{http_code}"
        .. " > " .. shell_escape(status_file)
        .. " 2>/dev/null & echo $!"

    local pipe = io.popen(cmd, "r")
    if not pipe then
        if on_error then on_error("Failed to spawn curl") end
        os.remove(req_file)
        os.remove(resp_file)
        os.remove(status_file)
        os.remove(headers_file)
        return nil
    end

    local pid_str = pipe:read("*a")
    pipe:close()
    local pid = tonumber(pid_str:match("%d+"))
    if not pid then
        if on_error then on_error("Failed to start curl stream") end
        os.remove(req_file)
        os.remove(resp_file)
        os.remove(status_file)
        os.remove(headers_file)
        return nil
    end

    local stream_id = tostring(pid) .. "_" .. tostring(math.random(100000, 999999))
    local accumulated = ""
    local accumulated_reasoning = ""
    local accumulated_usage = nil
    local finish_reason
    local calls, call_at = {}, {}
    local alternatives = {}
    local native_fragments = {}
    local last_size = 0
    local last_data_time = socket.gettime()
    local running = true
    local timer
    local remnant = ""
    local UIManager = require("ui/uimanager")

    local function cleanup()
        running = false
        if timer then
            UIManager:unschedule(timer)
            timer = nil
        end
        -- Kill curl process
        if pid then
            os.execute("kill " .. tostring(pid) .. " 2>/dev/null")
        end
        os.remove(req_file)
        os.remove(resp_file)
        os.remove(status_file)
        os.remove(headers_file)
        active_streams[stream_id] = nil
    end

    -- Read the HTTP status captured by -w when curl has exited.
    local function read_status()
        local fs = io.open(status_file, "r")
        if not fs then return nil end
        local content = fs:read("*a")
        fs:close()
        return tonumber(content:match("(%d%d%d)"))
    end

    -- A call arrives in fragments: id and name first, then the arguments.
    local function add_call(part)
        local key = part.index or part.id
        local call = key and call_at[key] or (not key and calls[#calls])
        if not call then
            call = { arguments = "" }
            calls[#calls + 1] = call
            if key then call_at[key] = call end
        end
        call.id = part.id or call.id
        call.name = part.name or call.name
        call.arguments = call.arguments .. (part.arguments or "")
    end

    local function finished_reply(finish)
        local native_turn
        if tools and provider.finish_stream and #native_fragments > 0 then
            local tail, err = parse_provider(provider, "finish_stream", native_fragments, finish)
            if not tail or tail.error then
                cleanup()
                note_http(nil, nil)
                if on_error then on_error(err or provider_error(nil, nil, tail.finish)) end
                return
            end
            native_turn = tail.native_turn
            if tail.tool_calls then calls = tail.tool_calls end
        end
        cleanup()
        if on_done then
            local indexes, choices = {}, nil
            for index in pairs(alternatives) do indexes[#indexes + 1] = index end
            if #indexes > 0 then
                table.sort(indexes)
                choices = { accumulated }
                for _, index in ipairs(indexes) do
                    choices[#choices + 1] = table.concat(alternatives[index])
                end
            end
            on_done(accumulated,
                accumulated_reasoning ~= "" and accumulated_reasoning or nil,
                accumulated_usage, finish, calls[1] and calls or nil, native_turn, choices)
        end
    end

    -- Handle one complete SSE event. Returns true when the stream ends.
    local function handle_event(data_str)

        if data_str == "[DONE]" then
            finished_reply(finish_reason)
            return true
        end

        if data_str == "" then return false end
        local ok_data, data = pcall(require("kt/core/util").decode_json, data_str)
        local event, parse_err
        if ok_data then
            event, parse_err = parse_provider(provider, "parse_event", require("kt/core/util").clean_json(data))
        else
            parse_err = "Invalid API stream event"
        end
        if not event then
            note_http(nil, data_str)
            cleanup()
            if on_error then on_error(parse_err) end
            return true
        end
        if event.error then
            -- No HTTP status is available for an error inside a 200 stream.
            note_http(nil, data_str)
            cleanup()
            if on_error then on_error(with_auth_hint(provider_error(nil, data, event.finish), tonumber(event.code))) end
            return true
        end
        -- Usage is cumulative, but some providers report different fields in
        -- different events (e.g. Claude's input count at message_start).
        -- Retain omitted fields and replace reported counts, never add them.
        if event.usage then
            accumulated_usage = accumulated_usage or {}
            for key, value in pairs(event.usage) do
                accumulated_usage[key] = value
            end
        end
        if type(event.alternatives) == "table" then
            for index, text in pairs(event.alternatives) do
                if type(index) == "number" and index > 0 and type(text) == "string" then
                    local parts = alternatives[index] or {}
                    parts[#parts + 1] = text
                    alternatives[index] = parts
                end
            end
        end
        if event.text then
            accumulated = accumulated .. event.text
            if on_chunk then
                on_chunk(event.text, accumulated, nil,
                    accumulated_reasoning ~= "" and accumulated_reasoning or nil)
            end
            if not running then return true end
        end
        -- Reasoning travels as its own callback arguments, so the caller can
        -- show it while it streams.
        if event.reasoning then
            accumulated_reasoning = accumulated_reasoning .. event.reasoning
            if on_chunk then
                on_chunk("", accumulated, event.reasoning, accumulated_reasoning)
            end
            if not running then return true end
        end
        if tools and provider.finish_stream and event.native_fragment then
            native_fragments[#native_fragments + 1] = event.native_fragment
        end
        for _i, part in ipairs(event.tool_calls or {}) do add_call(part) end
        -- finish_reason is semantic completion, not the end of transport:
        -- compatible endpoints can send the token usage after this chunk.
        if event.finish then finish_reason = event.finish end
        return false
    end

    -- SSE data fields belong to an event, not a TCP chunk or a single line.
    local fields = {}
    local function handle_line(line)
        if line == "" then
            if #fields == 0 then return false end
            local data = table.concat(fields, "\n")
            fields = {}
            return handle_event(data)
        end
        local value = line:match("^data: ?(.*)$")
        if value ~= nil then fields[#fields + 1] = value end
        return false
    end
    local function parse_data(new_data)
        local data = remnant .. new_data
        local pos = 1
        while true do
            local nl = data:find("\n", pos, true)
            if not nl then break end
            if handle_line(data:sub(pos, nl - 1):gsub("\r$", "")) then return true end
            pos = nl + 1
        end
        remnant = data:sub(pos)
        return false
    end

    local function poll()
        if not running then return end

        local finished = false
        local had_new = false

        -- Read response file
        local f = io.open(resp_file, "r")
        if f then
            f:seek("set", last_size)
            local new_data = f:read("*a")
            f:close()
            if new_data and #new_data > 0 then
                had_new = true
                last_data_time = socket.gettime()
                last_size = last_size + #new_data
                finished = parse_data(new_data)
            end
        end

        -- If curl died without a clean termination, finish the stream now.
        -- Only checked when no new data arrived, to avoid shelling out every poll.
        -- curl writes its status after closing the output file. Trust the
        -- status even if the process is a zombie (kill -0 still succeeds).
        local http_code = not finished and not had_new and read_status() or nil
        if not finished and not had_new and (http_code or not process_alive(pid)) then
            -- Accept a final SSE data line without a newline at clean EOF.
            if remnant ~= "" and handle_line(remnant:gsub("\r$", "")) then return end
            if handle_line("") then return end
            if finish_reason and (not http_code or (http_code >= 200 and http_code < 300)) then
                finished_reply(finish_reason)
                return
            end
            local bytes, sample = 0
            if http_code and http_code >= 400 then
                local fr = io.open(resp_file, "r")
                if fr then
                    sample = fr:read(4000)
                    bytes = fr:seek("end") or 0
                    fr:close()
                end
            end
            cleanup()
            if http_code and http_code >= 400 then
                note_http(http_code, bytes)
                if on_error then on_error(provider_error(http_code, sample)) end
            elseif accumulated == "" then
                if on_error then on_error("Connection closed before response") end
            else
                -- Truncated stream (no finish_reason/[DONE]): surface as an
                -- error so the caller keeps partial content but knows it is
                -- incomplete, instead of committing it as a full reply.
                if on_error then on_error("Response ended unexpectedly") end
            end
            return
        end

        -- A delayed timer may see an already completed response after wake.
        -- Only declare an idle timeout after draining ready data and status.
        if running and not finished and socket.gettime() - last_data_time > STREAM_IDLE_TIMEOUT then
            if finish_reason then finished_reply(finish_reason)
            else
                cleanup()
                if on_error then on_error("Request timed out") end
            end
            return
        end
        if running and not finished then
            timer = poll
            UIManager:scheduleIn(POLL_INTERVAL, poll)
        end
    end

    -- Start polling
    timer = poll
    UIManager:scheduleIn(POLL_INTERVAL, poll)

    active_streams[stream_id] = cleanup
    return stream_id
end

-- Abort an active stream
function Client:abort_stream(stream_id)
    if stream_id and active_streams[stream_id] then
        active_streams[stream_id]()
        active_streams[stream_id] = nil
    end
end

-- Parse a GET /models response body into a sorted list of model IDs.
-- Tolerates the common shapes:
--   OpenAI/OpenRouter/DeepSeek/Groq/Gemini-compat: { data: [{ id }] }
--   Ollama:                                        { models: [{ name }] }
--   bare array:                                    [ "id" | { id|name|model } ]
-- Returns models, err. (Exposed for the headless harness.)
function Client:parse_models_response(body)
    local ok_data, data = pcall(require("kt/core/util").decode_json, tostring(body or ""))
    if not ok_data or type(data) ~= "table" then
        return nil, "Invalid response"
    end
    -- LuaJSON null sentinels become FUNCTIONS; clean before indexing.
    data = require("kt/core/util").clean_json(data)
    local entries
    if type(data.data) == "table" then
        entries = data.data
    elseif type(data.models) == "table" then
        entries = data.models
    else
        entries = data
    end
    if type(entries) ~= "table" or #entries == 0 then
        return nil, "Unexpected response format"
    end
    local ids, seen = {}, {}
    local function push(v)
        if type(v) == "string" and v ~= "" and not seen[v] then
            seen[v] = true
            table.insert(ids, v)
        end
    end
    for _, m in ipairs(entries) do
        if type(m) == "string" then
            push(m)
        elseif type(m) == "table" then
            -- Gemini names its models "models/<id>".
            local id = m.id or m.name or m.model
            push(type(id) == "string" and (id:gsub("^models/", "")) or id)
        end
    end
    if #ids == 0 then
        return nil, "Unexpected response format"
    end
    table.sort(ids)
    return ids, nil
end

-- Fetch the model list of an OpenAI-compatible endpoint (GET /models).
-- Synchronous (curl): quick enough for a picker on e-ink. Calls
-- callback(models, err); models is nil on failure. Returns models, err.
function Client:list_models(connection, callback)
    Client.last_http = nil
    if not connection or not connection.base_url or connection.base_url == "" then
        if callback then callback(nil, "No API URL configured") end
        return nil, "No API URL configured"
    end
    local base = tostring(connection.base_url):gsub("/+$", "")
    if base:match("/chat/completions$") then
        base = base:gsub("/chat/completions$", "")
    end
    local url = base .. "/models"
    if missing_provider(connection) then
        if callback then callback(nil, MISSING_PROVIDER) end
        return nil, MISSING_PROVIDER
    end
    local headers, err = request_headers(Providers.for_connection(connection), connection)
    if not headers then
        if callback then callback(nil, err) end
        return nil, err
    end

    local resp_file = os.tmpname()
    -- Hard caps so a hanging endpoint can never freeze the UI (sync call).
    local cmd = "curl -sS --max-time " .. tostring(math.floor(SYNC_TIMEOUT * 2))
        .. " --connect-timeout 10 -w \"\\n%{http_code}\\n\" -X GET"
    local headers_file = header_config(headers)
    if not headers_file then
        os.remove(resp_file)
        if callback then callback(nil, "Failed to create temp file") end
        return nil, "Failed to create temp file"
    end
    cmd = cmd .. " -K " .. shell_escape(headers_file)
    cmd = cmd .. " " .. shell_escape(url) .. " -o " .. shell_escape(resp_file)

    local p = io.popen(cmd .. " 2>&1", "r")
    if not p then
        os.remove(resp_file)
        os.remove(headers_file)
        if callback then callback(nil, "Failed to spawn curl") end
        return nil, "Failed to spawn curl"
    end
    local code_str = p:read("*a")
    p:close()
    os.remove(headers_file)
    local http_code, transport_error = curl_result(code_str)
    local fr = io.open(resp_file, "r")
    local body = fr and fr:read("*a") or ""
    if fr then fr:close() end
    os.remove(resp_file)

    if transport_error then
        note_http(nil, nil)
        if callback then callback(nil, transport_error) end
        return nil, transport_error
    end
    if http_code < 200 or http_code >= 300 then
        note_http(http_code, body)
        local msg = "HTTP " .. tostring(http_code or "?")
        if http_code == 401 then
            msg = "API key missing or invalid (" .. msg .. ")"
        elseif http_code == 403 then
            msg = "Access denied (" .. msg .. ")"
        elseif http_code == 404 then
            msg = msg .. " (endpoint does not expose /models - set the ID manually)"
        end
        if callback then callback(nil, msg) end
        return nil, msg
    end

    local models, err = self:parse_models_response(body)
    if not models then note_http(http_code, body) end
    if callback then callback(models, err) end
    return models, err
end

-- Test a connection by sending a simple prompt
-- Forced to the synchronous backend so the result is available immediately.
-- HARNESS/CLI ONLY: on device this BLOCKS the UI for the whole round trip -
-- the UI must call test_connection_bg instead.
function Client:test_connection(connection, on_result)
    local test_msgs = {
        { role = "user", content = "Reply with just 'ok'" },
    }
    -- curl_sync: same transport as production calls (curl handles HTTPS even
    -- where LuaSec is unavailable) and synchronous like http_sync.
    local content, err = self:chat_completion(test_msgs, connection, {}, nil, "curl_sync")
    if content then
        if on_result then on_result(true, content) end
        return true, content
    else
        if on_result then on_result(false, err) end
        return false, err
    end
end

-- Test a connection WITHOUT freezing the plugin: the request runs as a
-- detached curl polled from the UI timer (the same curl_bg machinery as
-- production non-streaming calls), and on_result(ok, content_or_err) fires
-- asynchronously. Returns immediately.
function Client:test_connection_bg(connection, on_result)
    local test_msgs = {
        { role = "user", content = "Reply with just 'ok'" },
    }
    -- A test gives its answer within TEST_SECONDS or fails: a silent wait of
    -- minutes is the worst feedback on a screen that does not move.
    return self:chat_completion(test_msgs, connection, { _max_time = Client.TEST_SECONDS }, function(content, err)
        if content then
            if on_result then on_result(true, content) end
        else
            if on_result then on_result(false, err) end
        end
    end, "curl_bg")
end

--- Handle an HTTP error body and return the user-facing message.
-- (Exposed for the headless harness: exact-shape provider error bodies.)
function Client:decode_error_body(body, code)
    local _, msg = handle_http_response(tostring(body or ""), code or 400, nil)
    return msg
end

return Client
