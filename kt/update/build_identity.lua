-- Identify the installed package without relying on Git metadata or mtimes.
-- Only plugin-owned source and resource directories participate.
local lfs = require("libs/libkoreader-lfs")

local Identity = {}
local resource_dirs = { "assets", "fonts", "kt", "ktui", "locales" }

local function ignored(name)
    return name:sub(1, 1) == "." or name:match("%.tmp$") ~= nil
end

local function collect(root, relative, files, excluded)
    local dir = relative == "" and root or (root .. "/" .. relative)
    local ok, err = pcall(function()
        for name in lfs.dir(dir) do
            if name ~= "." and name ~= ".." and not ignored(name) then
                local rel = relative == "" and name or (relative .. "/" .. name)
                local path = root .. "/" .. rel
                if path ~= excluded then
                    local mode = lfs.symlinkattributes(path, "mode")
                    if mode == "directory" then
                        collect(root, rel, files, excluded)
                    elseif mode == "file" then
                        files[#files + 1] = rel
                    else
                        error("Unsupported package entry: " .. rel)
                    end
                end
            end
        end
    end)
    if not ok then error(err) end
end

-- Optional yield_fn permits a caller to spread hashing over UI ticks.
function Identity.fingerprint(root, yield_fn, data_dir)
    local ok, result = pcall(function()
        assert(type(root) == "string" and lfs.attributes(root, "mode") == "directory")
        local realpath = require("ffi/util").realpath
        root = (realpath(root) or root):gsub("/+$", "")
        local excluded = type(data_dir) == "string" and (realpath(data_dir) or data_dir):gsub("/+$", "")
            or nil
        assert(excluded ~= root)
        local sha = require("ffi/sha2")
        local files = {}
        for name in lfs.dir(root) do
            if name == "main.lua" or name == "_meta.lua" or name == "VERSION"
                or name:match("^kt_.+%.lua$") or name:match("^kotaven_.+%.lua$") then
                assert(lfs.symlinkattributes(root .. "/" .. name, "mode") == "file")
                files[#files + 1] = name
            end
        end
        assert(lfs.attributes(root .. "/main.lua", "mode") == "file")
        for index = 1, #resource_dirs do
            local dir = resource_dirs[index]
            local mode = lfs.symlinkattributes(root .. "/" .. dir, "mode")
            if mode and root .. "/" .. dir ~= excluded then
                assert(mode == "directory")
                collect(root, dir, files, excluded)
            end
        end
        table.sort(files)
        local hash = sha.sha256()
        for index = 1, #files do
            local rel = files[index]
            local file = assert(io.open(root .. "/" .. rel, "rb"))
            local size = assert(file:seek("end"))
            assert(file:seek("set", 0))
            hash(#rel .. ":" .. rel .. ":" .. size .. ":")
            local remaining = size
            while remaining > 0 do
                local chunk, read_error = file:read(math.min(65536, remaining))
                if not chunk or #chunk == 0 then
                    file:close()
                    error(read_error or ("Short package read: " .. rel))
                end
                hash(chunk)
                remaining = remaining - #chunk
                if yield_fn then yield_fn() end
            end
            local extra, read_error = file:read(1)
            file:close()
            if extra or read_error then error(read_error or ("Package changed while reading: " .. rel)) end
        end
        return hash()
    end)
    if not ok then return nil, tostring(result) end
    return result
end

return Identity
