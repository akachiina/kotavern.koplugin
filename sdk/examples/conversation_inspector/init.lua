-- A separate optional SDK example, not a bundled extension.
---@param api KOTavernAPI
return function(api)
    local ui=api.ui
    if not (api.has("chat.commands") and api.has("chat.participants") and
        api.has("chat.display_text") and api.has("ui.canvas.metrics") and api.has("screens.immersive")) then
        api.screens.register{id="overview",title="Conversation Inspector",where={"chat_menu"},build=function()
            return ui.page{ui.text("Messages: "..api.chat.count()),
                ui.text("Update KOTavern to use native commands and the paginated inspector.")}
        end}
        return
    end
    local page=1
    local function status()
        local s=api.chat.status()
        return (s.mode or "No active mode").." · "..s.count.." messages"
    end
    local function commands(message_id)
        local actions={}
        local path=api.chat.path()
        for _,command in ipairs(api.chat.commands(message_id)) do
            if command.enabled then
                local name=command.id
                actions[#actions+1]={label=command.label,on_tap=function()
                    local ok,reason=api.chat.run(name,{path=path,message_id=message_id})
                    if not ok then ui.toast(reason or "Command unavailable") end
                end}
            end
        end
        ui.sheet{title="Conversation commands",actions=actions}
    end
    api.screens.register{
        id="overview",title="Conversation Inspector",where={"chat_menu"},
        build=function()
            local items={ui.text(status())}
            for _,actor in ipairs(api.chat.participants()) do
                items[#items+1]=ui.row{title=actor.name,subtitle=actor.role}
            end
            items[#items+1]=ui.button("Read the latest message",function()
                page=1;api.screens.open("reader")
            end)
            items[#items+1]=ui.button("Conversation commands",function()commands()end)
            return ui.page(items)
        end,
    }
    api.screens.register{
        id="reader",title="Message reader",chrome="immersive",
        build=function()
            return ui.page{ui.canvas{
                paint=function(p)
                    local message=api.chat.messages(math.max(1,api.chat.count()),1,{display=true})[1]
                    local text=message and (message.display_text or message.content) or "No messages yet."
                    local width,height=p.w-32,p.h-100
                    local pages=p.paginate(text,width,height,"serif") or {text}
                    page=math.max(1,math.min(page,#pages))
                    p.paragraph(pages[page],16,12,width,height,"serif")
                    p.text(page.."/"..#pages,16,p.h-80,width,"support","center")
                    local bw=math.floor((p.w-48)/3)
                    p.button("Previous",12,p.h-54,bw,44,function()page=page-1;ui.repaint()end)
                    p.button("Actions",24+bw,p.h-54,bw,44,function()commands(message and message.id)end)
                    p.button("Next",36+2*bw,p.h-54,bw,44,function()page=page+1;ui.repaint()end)
                end,
            }}
        end,
    }
end
