-- Drafts contain only authorable fields. Everything else stays in its source
-- document, including card metadata belonging to other applications.
local M = {}
M.fields = {
    {"name", "Name"}, {"description", "Description"}, {"personality", "Personality"},
    {"scenario", "Scenario"}, {"nickname","Nickname"}, {"first_mes", "First message"}, {"mes_example", "Dialogue examples"},
    {"alternate_greetings", "Alternate greetings"}, {"tags", "Tags"}, {"creator_notes", "Creator notes"},
    {"system_prompt", "System instructions"}, {"post_history_instructions", "Post-history instructions"},
}
local persona_fields={M.fields[1],M.fields[2]}
function M.kind(p) return p.kind=="persona" and "persona" or "card" end
function M.fields_for(p) return M.kind(p)=="persona" and persona_fields or M.fields end
local function accepts(p,k) return M.kind(p)~="persona" or k=="name" or k=="description" end
local allowed, arrays = {}, {alternate_greetings=true, tags=true}
for _, f in ipairs(M.fields) do allowed[f[1]]=f[2] end
M.labels=allowed
local function clone(v)
    if type(v)~="table" then return v end
    local out={}
    for k,x in pairs(v) do out[k]=clone(x) end
    return out
end
M.clone=clone
local function same(a,b)
    if type(a)~=type(b) then return false end
    if type(a)~="table" then return a==b end
    for k,v in pairs(a) do if not same(v,b[k]) then return false end end
    for k in pairs(b) do if a[k]==nil then return false end end
    return true
end
M.same=same
local function trim(x) return (x:gsub("^%s+",""):gsub("%s+$","")) end
local function clean(s,n)
    return type(s)=="string" and #s<=n and not s:find("%z") and trim(s) or nil
end
local function strings(lines,n,max)
    if type(lines)~="table" or #lines>n then return nil end
    local out={}
    for i=1,#lines do
        local s=clean(lines[i],max)
        if not s or s=="" then return nil end
        out[i]=s
    end
    for k in pairs(lines) do if type(k)~="number" or not out[k] then return nil end end
    return out
end
local function card_value(k,v)
    if not allowed[k] then return nil end
    if arrays[k] then return strings(v,32,k=="tags" and 120 or 8192) end
    return clean(v,k=="name" and 200 or 16384)
end
function M.display(v)
    if type(v)=="table" then
        local lines={}
        for _,s in ipairs(v) do if type(s)=="string" then lines[#lines+1]=s end end
        return table.concat(lines,"\n\n")
    end
    return type(v)=="string" and v or ""
end
function M.from_editor(k,text)
    if not arrays[k] then return card_value(k,text) end
    local a={}
    if k~="tags" then return nil end -- Greetings use separate multiline editors.
    for s in text:gmatch("[^\r\n]+") do if trim(s)~="" then a[#a+1]=trim(s) end end
    return card_value(k,a)
end
function M.new(title,opts,src,kind)
    local data,card={},src and src.data or {}
    for _,f in ipairs(M.fields_for({kind=kind})) do
        local k=f[1]
        if card[k]~=nil then data[k]=clone(card[k]) end
    end
    if not src then data.name=title end
    return {version=1, kind=kind, title=title, brief="", notes="", opts=clone(opts or {}),card=data,
        target=src and {id=src.id,revision=src.revision} or nil,
        changed={}, lore={}, lore_dirty=false, pending={}, history={}, seq=0 }
end
local function remember(p,h)
    p.history[#p.history+1]=h
    if #p.history>12 then table.remove(p.history,1) end
end
function M.edit(p,k,v)
    if not accepts(p,k) then return false end
    local checked=card_value(k,v)
    if checked==nil then return false end
    if same(checked,p.card[k]) then return true end
    remember(p,{k=k,v=clone(p.card[k]),dirty=p.changed[k] or false})
    p.card[k]=checked;p.changed[k]=true
    return true
end
local function next_lore_id(p)
    local i=0
    while p.lore[tostring(i)] do i=i+1 end
    return i
end
local function lore_value(p,x)
    local uid=x.uid
    if uid~=nil and (type(uid)~="number" or uid<0 or uid>1000000 or math.floor(uid)~=uid) then return nil end
    if uid~=nil and not p.lore[tostring(uid)] then return nil end
    local name=clean(x.title,160)
    local keys=strings(x.keys,24,160)
    local body=clean(x.content,8192)
    if not name or name=="" or not keys or #keys==0 or not body or body=="" then return nil end
    return {uid=uid,title=name,keys=keys,content=body}
end
function M.proposal(p,args)
    if type(args)~="table" then return nil end
    if args.kind==M.kind(p) then
        local key=args.field
        if not accepts(p,key) then return nil end
        local value=card_value(key,args.value)
        if value==nil or same(value,p.card[key]) then return nil end
        return {kind=args.kind,field=key,value=value,base=clone(p.card[key])}
    elseif args.kind=="lore" and M.kind(p)=="card" then
        local v=lore_value(p,args)
        if not v then return nil end
        return {kind="lore",value=v,base=v.uid and clone(p.lore[tostring(v.uid)]) or nil}
    end
end
function M.queue(p,d,source)
    for _,x in ipairs(p.pending) do
        if x.kind==d.kind and x.field==d.field and same(x.value,d.value) and same(x.source,source) then return false end
    end
    if #p.pending>=12 then return false end
    p.seq=p.seq+1; d.id=p.seq;d.source=source;p.pending[#p.pending+1]=d;return true
end
function M.find(p,id)
    for i,d in ipairs(p.pending) do if d.id==id then return d,i end end
end
function M.apply(p,d)
    if d.kind==M.kind(p) then
        return same(d.base,p.card[d.field]) and M.edit(p,d.field,d.value)
    end
    if d.kind~="lore" or M.kind(p)=="persona" then return false end
    local v=d.value
    local uid=v.uid or next_lore_id(p)
    local key=tostring(uid)
    if not same(d.base,p.lore[key]) then return false end
    remember(p,{lore=key,v=clone(p.lore[key]),dirty=p.lore_dirty})
    local e=clone(p.lore[key] or {uid=uid,disable=false})
    e.comment=v.title;e.key=clone(v.keys);e.content=v.content;p.lore[key]=e;p.lore_dirty=true
    return true
end
function M.undo(p)
    local h=table.remove(p.history)
    if not h then return false end
    if h.lore then p.lore[h.lore]=h.v;p.lore_dirty=h.dirty
    else p.card[h.k]=h.v;p.changed[h.k]=h.dirty or nil end
    return true
end
function M.fingerprint(s)
    local h=0
    for i=1,#s do h=(h*31+s:byte(i))%2147483647 end
    return tostring(#s)..":"..tostring(h)
end
-- A tagged proposal is explicit even if the model adds prose after the
-- closing fence. Also accept a single final JSON fence of the same schema
-- (many tool-capable models produce it instead of calling a tool).
-- Never infer an edit from ordinary prose or accept ambiguous multiple blocks.
function M.parse(text,decode)
    if type(text)~="string" or #text>32768 or not decode then return nil end
    local function block(tag,at)
        local first,last,body=text:find("```"..tag.."[ \t]*\r?\n(.-)\r?\n```",at)
        if not first then return nil end
        local before=text:sub(first-1,first-1)
        local after=text:sub(last+1):match("^([^\r\n]*)")
        if first>1 and before~="\n" or after and after:find("%S") then return nil end
        return first,last,body
    end
    local first,last,j=block("proposal",1)
    if first then
        if text:find("```proposal",last+1,true) then return nil end
    else
        if text:find("```proposal",1,true) then return nil end
        first,last,j=block("json",1)
        if not first or text:sub(last+1):find("%S") then return nil end
    end
    if #j>20000 then return nil end
    local ok,v=pcall(decode,j)
    if ok and type(v)=="table" then return v,first,last end
end
return M
