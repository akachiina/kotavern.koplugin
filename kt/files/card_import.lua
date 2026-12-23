-- Copy character cards (.png / .json) into the library and say what happened
-- to each: imported, already there (same bytes) or failed with a reason.
-- Pure file work, no UI.

local CardImport = {}

-- Result: { status = "imported" | "duplicate" | "failed", path, reason }
function CardImport.copy(src, dest_dir)
    local card, parse_err = require("kt/files/png").parse_character(src)
    if not card then return { status = "failed", reason = tostring(parse_err or "Invalid character card") } end
    local f, open_err = io.open(src, "rb")
    if not f then return { status = "failed", reason = tostring(open_err or "cannot read") } end
    local content = f:read("*a")
    f:close()
    if not content or content == "" then return { status = "failed", reason = "empty file" } end
    local filename = src:match("([^/]+)$")
    local stem, suffix = filename:match("^(.*)%.([^%.]+)$")
    if not stem then return { status = "failed", reason = "no extension" } end
    local dest = dest_dir .. "/" .. filename
    -- Same name, different card: keep both. Same bytes: nothing to do.
    local n = 1
    while true do
        local current = io.open(dest, "rb")
        if not current then break end
        local same = current:read("*a") == content
        current:close()
        if same then return { status = "duplicate", path = dest } end
        n = n + 1
        dest = dest_dir .. "/" .. stem .. "_" .. n .. "." .. suffix
    end
    local out, write_err = io.open(dest, "wb")
    if not out then return { status = "failed", reason = tostring(write_err or "cannot write") } end
    local ok, err = out:write(content)
    local closed = out:close()
    if not ok or not closed then
        os.remove(dest)
        return { status = "failed", reason = tostring(err or "write failed") }
    end
    return { status = "imported", path = dest }
end

-- Counts of a list of results.
function CardImport.tally(results)
    local t = { imported = 0, duplicate = 0, failed = 0 }
    for _i, r in ipairs(results) do t[r.status] = (t[r.status] or 0) + 1 end
    return t
end

return CardImport
