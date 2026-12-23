-- Public conversation capabilities. Keep command availability and dispatch
-- together, and delegate behavior to the normal application entry points.
local Context = {}
local I18n = require("kt/core/i18n")

local function target(app, id)
    local messages = app.state.messages or {}
    if id == nil then return messages[#messages], #messages end
    for i, message in ipairs(messages) do
        if message.id == id then return message, i end
    end
end

local function readiness(app)
    local state=app.state
    if not state.current_chat_path then return false, "no_chat" end
    if state.is_generating then return false, "generating" end
    return true
end

local function generation_ready(app)
    local ok,reason=readiness(app)
    if not ok then return ok,reason end
    if not app.state.current_connection then return false,"no_connection" end
    return true
end

local function last_assistant(app, msg, index)
    local ok,reason=generation_ready(app)
    if not ok then return ok,reason end
    if not msg or msg.role~="assistant" or index~=#(app.state.messages or {}) then return false,"not_last_assistant" end
    return true
end

local function swipable(app,msg)
    local ok,reason=readiness(app)
    if not ok then return ok,reason end
    if not msg or msg.role~="assistant" or #(msg.swipes or {})<2 then return false,"no_alternatives" end
    return true
end

local function existing(app,msg)
    local ok,reason=readiness(app)
    if not ok then return ok,reason end
    if not msg then return false,"message_not_found" end
    return true
end

local commands = {
    {id="reply", label="Generate reply", enabled=generation_ready, run=function(app)app:generate_reply()end},
    {id="regenerate", label="Regenerate", enabled=last_assistant, run=function(app,_,index)app:regenerate_message(index)end},
    {id="continue", label="Continue", enabled=last_assistant, run=function(app,_,index)app:continue_message(index)end},
    {id="stop", label="Stop", enabled=function(app)
        return app.state.current_chat_path~=nil and app.state.is_generating==true,"not_generating"
    end,run=function(app)app:stop_generation()end},
    {id="previous_swipe", label="Previous swipe", enabled=swipable, run=function(app,_,index)app:cycle_swipe(index,-1)end},
    {id="next_swipe", label="Next swipe", enabled=swipable, run=function(app,_,index)app:cycle_swipe(index,1)end},
    {id="edit", label="Edit", enabled=existing, run=function(app,_,index)app:edit_message(index)end},
    {id="context_inspector", label="Context Inspector", enabled=function(app)
        return app.state.current_chat_path~=nil,"no_chat"
    end,run=function(app)app:show_context_inspector()end},
    {id="message_menu", label="Message Actions", enabled=existing, run=function(app,_,index)
        if app.state.book_active then require("kt/modes/book/ui").message_actions(app,index)
        else app:show_message_actions(index) end
    end},
}

function Context.commands(app,id)
    local msg,index=target(app,id)
    local out={}
    for _,command in ipairs(commands) do
        local yes,reason=command.enabled(app,msg,index)
        out[#out+1]={id=command.id,label=I18n.t(command.label),enabled=yes==true,reason=not yes and reason or nil}
    end
    return out
end

function Context.run(app,name,options)
    options=options or {}
    if type(options)~="table" then return false,"invalid_options" end
    if options.path and options.path~=app.state.current_chat_path then return false,"chat_changed" end
    local msg,index=target(app,options.message_id)
    for _,command in ipairs(commands) do
        if command.id==name then
            local ok,reason=command.enabled(app,msg,index)
            if not ok then return false,reason end
            local dispatched,err=pcall(command.run,app,msg,index)
            if not dispatched then return false,"command_failed: "..tostring(err) end
            return true
        end
    end
    return false,"unknown_command"
end

function Context.mode(app)
    if app.state.extension_session then return "list" end
    local modes=app:extension_modes()
    local record=modes.active(app)
    if record then return record.mode.id end
    if app.state.book_active then return "book" end
    if app.state.page=="chat" then return "list" end
    return nil
end

function Context.status(app)
    local state=app.state
    local job=app._generation and app._generation.job
    local session=state.extension_session
    return {path=state.current_chat_path,mode=Context.mode(app),
        owner=session and session.owner, session_id=session and session.id, profile=session and session.profile,
        count=#(state.messages or {}),generating=state.is_generating==true,
        generation_id=job and job.id, generation_kind=job and job.kind,
        group=state.current_group and state.current_group.id or nil}
end

-- Stable identifiers for actors, not a copy of the entire prompt/connection.
local function character_id(state)
    return state.group_speaker or (state.current_character_file and state.current_character_file:match("([^/]+)$")) or "character"
end

function Context.participants(app)
    local state=app.state
    if not state.current_chat_path then return {} end
    local persona=app:_active_persona()
    local out={{id="user",role="user",name=app:_active_persona_name(),
        persona_id=persona and persona.id,portrait=app:_active_persona_avatar()}}
    if state.current_group then
        local Group=require("kt/domain/group")
        for _,card in ipairs(state.group_cards or {}) do
            out[#out+1]={id=card.id,role="assistant",name=card.name,portrait=card.png_path,
                active=state.group_speaker==card.id,muted=Group.muted(state.current_group,card.id)}
        end
    else
        out[#out+1]={id=character_id(state),role="assistant",
            name=state.current_character or "",portrait=state.current_character_file,active=true}
    end
    return out
end

function Context.participant(app,id)
    for _,summary in ipairs(Context.participants(app)) do
        if summary.id==id then
            if id=="user" then summary.persona=app:_active_persona()
            elseif app.state.current_group then
                for _,card in ipairs(app.state.group_cards or {}) do
                    if card.id==id then summary.card=card;break end
                end
            else summary.card=app.state.current_character_data end
            return summary
        end
    end
end

function Context.speaker_id(app)
    return character_id(app.state)
end

function Context.connection_info(connection)
    if type(connection)~="table" then return nil end
    local supports=require("kt/providers/registry").supports_tools(connection)
    local post=connection.post_processing
    return {id=connection.id,name=connection.name,provider=connection.provider,model_id=connection.model_id,
        streaming=connection.streaming, supports_tools=supports==true,
        tools_enabled=supports==true and connection.function_calling=="on" and (not post or post=="" or post=="none")}
end

return Context
