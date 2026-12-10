-- Providers translate between the chat and one API family. Interface:
--   chat_url(connection, preset, stream), headers(connection),
--   payload(messages, connection, preset, stream),
--   parse_response(data) -> { content, choices, reasoning, usage, finish }
--   parse_event(data)    -> { text, reasoning, usage, finish, error, code }
-- Transport (curl, retries, SSE framing) stays in kt/providers/client.
local Registry = require("kt/platform/registry")

local registry = Registry.new("providers")
registry:register("openai", require("kt/providers/openai"))

local Providers = {}

function Providers.register(id, spec, owner)
    return registry:register(id, spec, owner)
end

function Providers.get(id)
    return registry:get(id)
end

function Providers.list()
    return registry:list()
end

function Providers.remove_owner(owner)
    registry:remove_owner(owner)
end

function Providers.for_connection(connection)
    return registry:get(connection and connection.provider or "openai") or registry:get("openai")
end

return Providers
