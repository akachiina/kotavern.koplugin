-- One named list of things (modes, providers, actions...). The core registers
-- through the same calls an extension uses; `owner` lets the host drop what an
-- extension added.
local Registry = {}
Registry.__index = Registry

function Registry.new(kind)
    return setmetatable({ kind = kind, items = {} }, Registry)
end

function Registry:register(id, spec, owner)
    assert(type(id) == "string" and id ~= "", "registry id required")
    assert(not self.items[id], self.kind .. " already registered: " .. id)
    spec.id, spec.owner = id, owner
    self.items[id] = spec
    return spec
end

function Registry:get(id)
    return self.items[id]
end

function Registry:list()
    local out = {}
    for _id, spec in pairs(self.items) do out[#out + 1] = spec end
    table.sort(out, function(a, b)
        local ao, bo = a.order or 100, b.order or 100
        if ao ~= bo then return ao < bo end
        return a.id < b.id
    end)
    return out
end

function Registry:remove_owner(owner)
    for id, spec in pairs(self.items) do
        if spec.owner == owner then self.items[id] = nil end
    end
end

return Registry
