-- Editable creative instructions, not tool contracts. Overrides are plain
-- strings; no Lua, recursive expansion, file lookups or automatic requests.
return function(api)
    local P={order={"author","quick","guided","prose","profile","mixed","playtest","critique"},
        labels={author="Writing partner",quick="Quick sketch",guided="Guided conversation",prose="Prose",
            profile="Profile",mixed="Mixed",playtest="Playtest role",critique="Critique request"}}
    local defaults={
        author="You are the writer's character-development partner. Discuss the character, do not roleplay them. Ask one useful question at a time. Respect the writer's decisions and contradictions they intend. Talk naturally; do not dump a form.",
        quick="Start with a usable sketch from the premise, then invite targeted revisions.",
        guided="Help the writer discover the character's voice, motivation and dramatic tension before proposing fields.",
        prose="Card style: prose. Use natural, connected paragraphs that show how the character behaves.",
        profile="Card style: profile. Prefer concise labeled traits and concrete details that are easy to scan.",
        mixed="Card style: mixed. Combine a short portrait in prose with a few compact cues for roleplay.",
        playtest="This is a test conversation with the following fictional character. Speak as that character, not as an editor.",
        critique="Review this draft for voice, consistency and opportunities for play. Suggest edits without applying them.",
    }
    local allowed={character=true,language=true,style=true}
    function P.valid(text)
        if type(text)~="string" or #text>4096 or not text:find("%S") or text:find("%z") then return false end
        local remaining=text:gsub("%[%[([%a_]+)%]%]",function(key) return allowed[key] and "" or "[[" end)
        return not (remaining:find("[[",1,true) or remaining:find("]]",1,true))
    end
    function P.globals()
        local g=api.store.get("prompt_templates",{})
        return type(g)=="table" and g or {}
    end
    function P.template(key,p,g)
        if not defaults[key] then return nil end
        local own=p and p.opts and p.opts.prompt_templates
        if type(own)=="table" and P.valid(own[key]) then return own[key],"Project override" end
        g=g or P.globals()
        if P.valid(g[key]) then return g[key],"Studio default" end
        return key=="critique" and api.t(defaults[key]) or defaults[key],"Built-in"
    end
    local function clip(s,bytes)
        if #s<=bytes then return s end
        local n=bytes-2
        while n>1 and s:byte(n)>=128 and s:byte(n)<192 do n=n-1 end
        return s:sub(1,n-1).."…"
    end
    function P.render(key,p,g)
        local template=P.template(key,p,g)
        local opts=p and p.opts or {}
        local c=p and p.card or {}
        local values={
            character=c.name and c.name~="" and c.name or (p and p.title or "Ada"),
            language=opts.language and opts.language~="" and opts.language or "the writer's language",
            style=opts.format or "prose",
        }
        return clip((template:gsub("%[%[([%a_]+)%]%]",function(k)
            local v=values[k]
            return type(v)=="string" and clip(v,240) or ""
        end)),8192)
    end
    return P
end
