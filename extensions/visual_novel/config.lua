-- Conversation-independent VN configuration. Only the host's published
-- settings, screen, dialog and managed-resource contracts are used.
return function(api)
    local ui,t=api.ui,api.t
    local Packs=assert(api.load("packs"))
    local Assets=assert(api.load("assets"))
    local folders={}
    local function save(key,value)
        local ok=api.store.set(key,value)
        if not ok then ui.toast(t("Could not save settings."));return false end
        ui.reload()
        return true
    end
    local function get(key,default)
        return api.store.get(key,default)
    end
    local function ref(key,default)
        return function()return get(key,default)end,function(v)return save(key,v)end
    end
    local function toggle(key,label,default)
        local read,write=ref(key,default)
        return {kind="toggle",text=t(label),get=read,set=write}
    end
    local function number(key,label,default,min,max,step,unit)
        local read,write=ref(key,default)
        return {kind="number",text=t(label),get=read,set=write,min=min,max=max,step=step,unit=unit}
    end
    local function choice(key,label,default,options)
        local read,write=ref(key,default)
        local values={}
        for _,item in ipairs(options) do values[#values+1]={label=t(item[1]),value=item[2]} end
        return {kind="choice",text=t(label),get=read,set=write,options=values}
    end
    local function action(label,callback,value,subtext)
        return {kind="action",text=t(label),on_tap=callback,value=value,subtext=subtext,chevron=true}
    end
    local function text(label)
        return {kind="text",text=t(label)}
    end
    local function page(rows)
        return ui.page{sections=rows}
    end
    local function counts(report)
        return t("Valid images")..": "..tostring(report.valid or 0).." · "..t("Rejected files")..": "..tostring(report.rejected or 0)
    end
    local function rejection(reason)
        local labels={filename="Invalid image filename.",format="Unsupported image format",size="Image file too large",
            dimensions="Image dimensions exceed limit",duplicate="Duplicate expression ID",limit="Image limit reached",
            missing="Image unavailable"}
        return t(labels[reason] or "Image rejected.")
    end
    local function report_import(entry,err)
        if not entry then
            local message=err=="resource_exists" and "A resource already has this name."
                or err=="invalid_or_large_file" and "Image file too large or invalid"
                or "Import failed. Check the file or choose another pack name."
            ui.toast(t(message));return nil
        end
        folders={}
        local report=Packs.inspect(api,entry.id)
        local message=report.valid>0 and t("Resources imported.") or t("No usable images found.")
        if report.limited then message=message.." "..t("More folders exist. Narrow the selection.") end
        ui.toast(message.."\n"..counts(report))
        return report
    end
    local function refresh(prefix)
        folders[prefix]=Packs.folder(api,prefix)
        return folders[prefix]
    end
    local function open_folder(prefix)
        refresh(prefix)
        api.screens.open("vn_assets",{prefix=prefix})
    end
    local function choose_pack(title,callback,clear_label)
        local report=Packs.catalog(api,"sprites")
        local actions={}
        if clear_label then actions[#actions+1]={label=t(clear_label),on_tap=function()callback("")end} end
        for _,pack in ipairs(report.choices) do
            if Assets.valid_pack(pack.id) then
                local id=pack.id
                actions[#actions+1]={label=pack.label,sublabel=counts(pack),on_tap=function()callback(id)end}
            end
        end
        if #actions==0 then ui.toast(t("No packs found."));return end
        ui.sheet{title=t(title),text=report.limited and t("More folders exist. Narrow the selection.") or nil,actions=actions}
    end
    local function assign_character(pack)
        ui.input(t("Character name"),"","",t("Save"),function(name)
            name=tostring(name or ""):match("^%s*(.-)%s*$")
            if name=="" then return end
            local mapping=get("default_packs",{})
            if type(mapping)~="table" then mapping={} end
            mapping[name]=pack
            save("default_packs",mapping)
        end,false)
    end
    local function character_defaults()
        local map=get("default_packs",{})
        local actions={{label=t("Add character default"),on_tap=function()
            choose_pack("Choose default sprite pack",assign_character)
        end}}
        if type(map)=="table" then
            local names={}
            for name,pack in pairs(map)do
                if type(name)=="string" and type(pack)=="string" then names[#names+1]=name end
            end
            table.sort(names)
            for _,name in ipairs(names)do
                local character=name
                actions[#actions+1]={label=character,value=map[character],on_tap=function()
                    ui.sheet{title=character,actions={
                        {label=t("Choose default sprite pack"),on_tap=function()
                            choose_pack("Choose default sprite pack",function(pack)
                                local current=get("default_packs",{})
                                if type(current)~="table" then current={} end
                                current[character]=pack;save("default_packs",current)
                            end)
                        end},
                        {label=t("Clear default"),on_tap=function()
                            local current=get("default_packs",{})
                            if type(current)=="table" then current[character]=nil;save("default_packs",current) end
                        end},
                    }}
                end}
            end
        end
        ui.sheet{title=t("Character pack defaults"),actions=actions}
    end
    local function choose_background()
        local report=refresh("backgrounds")
        local actions={{label=t("None"),on_tap=function()save("default_background","")end}}
        for _,id in ipairs(Assets.sorted_ids(report.ids,t)) do
            local selected=id
            actions[#actions+1]={label=selected,on_tap=function()save("default_background",selected)end}
        end
        ui.sheet{title=t("Default background"),actions=actions}
    end
    local function import_file(prefix)
        api.resources.import{directory=prefix,on_done=function(entry,err)
            report_import(entry,err)
            refresh(prefix)
            ui.reload()
        end}
    end
    local function import_named(prefix)
        ui.input(t("Import named expression"),"",t("Image filename (e.g. joy-3.png)"),t("Import"),function(value)
            local filename=tostring(value or ""):match("^%s*(.-)%s*$")
            local expression=Packs.image_id(filename)
            if not expression then ui.toast(t("Invalid image filename."));return end
            local id=prefix.."/"..filename
            -- Different extensions or case spellings of the same expression
            -- must not introduce a second ambiguous resource.
            for _,entry in ipairs(refresh(prefix).entries)do
                if entry.image_id and entry.image_id:lower()==expression:lower() and entry.id~=id then
                    ui.toast(t("An image already uses this expression ID. Choose its exact filename or a new variant."))
                    return
                end
            end
            local managed=api.resources.path(id,"data")
            local packaged=api.resources.path(id,"package")
            local function pick()
                api.resources.import{id=id,overwrite=managed~=nil,on_done=function(entry,err)
                    report_import(entry,err);refresh(prefix);ui.reload()
                end}
            end
            if managed or packaged then
                ui.confirm{title=t("Replace image"),
                    text=t(managed and "Replace the selected imported image?" or "Override packaged image?").."\n"..
                        t("The new image is checked after import. Choose the same image format."),
                    on_ok=pick}
            else pick() end
        end,false)
    end
    local function import_pack()
        ui.input(t("New sprite folder"),"",t("Pack name"),t("Save"),function(name)
            name=tostring(name or ""):match("^%s*(.-)%s*$")
            if not Assets.valid_pack(name) then ui.toast(t("Invalid sprite folder."));return end
            local prefix="sprites/"..name
            api.resources.import{directory=prefix,archive=true,on_done=function(entry,err)
                local report=report_import(entry,err)
                if report then
                    local actual=report.selected and Assets.valid_pack(report.selected) and "sprites/"..report.selected or prefix
                    open_folder(actual)
                else ui.reload() end
            end}
        end,false)
    end
    local function manage_file(prefix,entry)
        local imported=entry.source=="data"
        local actions={}
        if imported then
            actions[#actions+1]={label=t("Replace image"),on_tap=function()
                ui.confirm{title=t("Replace image"),
                    text=t("Replace the selected imported image?").."\n"..t("The new image is checked after import. Choose the same image format."),
                    on_ok=function()
                        api.resources.import{id=entry.id,overwrite=true,on_done=function(item,err)
                            report_import(item,err);refresh(prefix);ui.reload()
                        end}
                    end}
            end}
            actions[#actions+1]={label=t("Delete imported image"),danger=true,on_tap=function()
                ui.confirm{title=t("Delete imported image"),text=t("Delete the selected imported image?"),danger=true,
                    on_ok=function()
                        local ok,err=api.resources.remove(entry.id)
                        if not ok then ui.toast(t("Could not delete image.")) end
                        folders={};refresh(prefix);ui.reload()
                    end}
            end}
        else
            actions[#actions+1]={label=t("Package assets cannot be deleted."),enabled=false}
        end
        local subtitle=t(imported and "Imported file" or "Packaged file")
        if entry.rejected then subtitle=subtitle.." · "..rejection(entry.rejected) end
        ui.sheet{title=entry.name,header={title=entry.name,subtitle=subtitle,image=entry.valid and entry.path or nil},actions=actions}
    end
    if api.has("resources") then
        api.screens.register{id="vn_assets",title="Assets",translate_title=true,where={},build=function(ctx)
            local prefix=ctx.params and ctx.params.prefix
            if type(prefix)~="string" or not Packs.valid_pack(prefix)
                or (prefix~="sprites" and prefix~="backgrounds" and prefix:sub(1,8)~="sprites/") then prefix="sprites" end
            local is_sprite=prefix:sub(1,8)=="sprites/"
            local report=folders[prefix] or refresh(prefix)
            local rows={{kind="text",text=counts(report)}}
            rows[#rows+1]=action("Refresh packs",function()refresh(prefix);ui.reload()end)
            if prefix=="sprites" then
                rows[#rows+1]=action("Import sprite pack (ZIP)",import_pack)
                rows[#rows+1]=action("Import sprite",function()
                    ui.input(t("New sprite folder"),"",t("Pack name"),t("Save"),function(name)
                        if not Assets.valid_pack(name) then ui.toast(t("Invalid sprite folder."));return end
                        local target="sprites/"..name
                        api.resources.import{directory=target,on_done=function(item,err)
                            if report_import(item,err) then open_folder(target) end
                        end}
                    end,false)
                end)
            elseif is_sprite then
                rows[#rows+1]=action("Import sprite",function()import_file(prefix)end)
                rows[#rows+1]=action("Import named expression",function()import_named(prefix)end)
                local relative=prefix:sub(9)
                if report.valid>0 then
                    rows[#rows+1]=action("Use as default sprite pack",function()save("sprite_folder",relative)end)
                    rows[#rows+1]=action("Use as default Persona pack",function()save("persona_folder",relative)end)
                    rows[#rows+1]=action("Assign to character",function()assign_character(relative)end)
                end
                rows[#rows+1]=action("Parent folder",function()open_folder(prefix:match("^(.*)/[^/]+$") or "sprites")end)
            else
                rows[#rows+1]=action("Import background",function()import_file(prefix)end)
            end
            local sections={{text=prefix:gsub("/"," / "),rows=rows}}
            local children={}
            if prefix~="backgrounds" then
                for _,id in ipairs(report.folders) do
                    local target=id
                    children[#children+1]={kind="action",text=id:match("([^/]+)$"),chevron=true,
                        on_tap=function()open_folder(target)end}
                end
            end
            if #children>0 then sections[#sections+1]={text=t("Browse packs"),rows=children} end
            local entries={}
            for _,entry in ipairs(report.entries) do
                local item=entry
                local subtitle=t(entry.source=="data" and "Imported file" or "Packaged file")
                if entry.rejected then subtitle=subtitle.." · "..rejection(entry.rejected) end
                entries[#entries+1]={kind="action",text=entry.name,subtext=subtitle,chevron=true,
                    on_tap=function()manage_file(prefix,item)end}
            end
            if #entries==0 and #children==0 then
                entries[1]=text("No usable images found.")
                if is_sprite then entries[#entries+1]=text("Empty pack directories cannot be removed through the resource API.") end
            end
            sections[#sections+1]={text=t("Assets"),rows=entries}
            return page(sections)
        end}
    end

    api.screens.register{id="vn_appearance",title="Global appearance",translate_title=true,where={},build=function()
        return page{
            {text=t("Stage settings"),rows={
                number("sprite_scale","Sprite scale",100,50,150,10,"%"),
                choice("dialogue_percent","Dialogue box height",0,{{"Default",0},{"30%",30},{"40%",40},{"50%",50},{"60%",60},{"70%",70}}),
                number("matte","Letterbox",0,0,15,5,"%"),
                choice("matte_color","Letterbox tone","ink",{{"Dark","ink"},{"Gray","soft"},{"Light","paper"}}),
                choice("matte_axis","Letterbox direction","horizontal",{{"Horizontal","horizontal"},{"Vertical","vertical"}}),
                choice("stage_tone","Stage tone","soft",{{"Light","paper"},{"Gray","soft"},{"Dark","ink"}}),
                choice("background_tint","Background brightness","none",{{"No tint","none"},{"Darken background","dark"},{"Lighten background","light"}}),
                number("background_strength","Strength",25,0,75,5,"%"),
                number("max_actors","Maximum visible characters",5,1,6,1),
            }},
            {text=t("Global defaults"),rows={
                toggle("focus","Speaker focus",true),toggle("persona_visible","Show persona",true),
                toggle("auto_hide","Hide inactive actors",false),toggle("hide_muted","Hide muted characters",false),toggle("nvl","NVL reading",false),
                toggle("card_fallback","Use card portrait",true),toggle("reroll","Vary expression sprites",false),
            }},
        }
    end}
    api.screens.register{id="vn_classifier",title="Classifier",translate_title=true,where={},build=function()
        local read,write=ref("classifier_prompt","")
        local rows={
            choice("classifier","Expression method","tools",{{"Model tools","tools"},{"Manual","manual"},{"Main API classifier (extra request)","llm"}}),
            toggle("classify_persona","Classify Persona too",false),
            toggle("classify_available_only","Available images only",true),
            {kind="edit",text=t("Classifier instructions"),get=read,set=write,multiline=true},
        }
        if api.has("connections") then
            local current=get("classifier_connection","")
            rows[#rows+1]=action("Classifier connection",function()
                local actions={{label=t("Current connection"),on_tap=function()save("classifier_connection","")end}}
                for _,conn in ipairs(api.connections.list()) do
                    local id=conn.id
                    if id then actions[#actions+1]={label=conn.name or conn.model_id or id,checked=id==current,
                        on_tap=function()save("classifier_connection",id)end} end
                end
                ui.sheet{title=t("Classifier connection"),actions=actions}
            end,current=="" and t("Current connection") or nil)
        end
        return page{{text=t("Classifier"),rows=rows}}
    end}

    api.screens.register{id="config",title="Visual Novel settings",translate_title=true,where={"settings","library"},build=function()
        local rows={
            action("Global appearance",function()api.screens.open("vn_appearance")end),
            action("Classifier",function()api.screens.open("vn_classifier")end),
        }
        local assets={}
        if api.has("resources") then
            assets={
                action("Manage sprites",function()open_folder("sprites")end),
                action("Manage backgrounds",function()open_folder("backgrounds")end),
                action("Default sprite pack",function()
                    choose_pack("Choose default sprite pack",function(v)save("sprite_folder",v)end,"Automatic (character name)")
                end,get("sprite_folder","")~="" and get("sprite_folder","") or t("Automatic (character name)")),
                action("Default Persona pack",function()
                    choose_pack("Choose default Persona pack",function(v)save("persona_folder",v)end,"None")
                end,get("persona_folder","")~="" and get("persona_folder","") or t("None")),
                action("Character pack defaults",character_defaults),
                action("Default background",choose_background,
                    get("default_background","")~="" and get("default_background","") or t("None")),
            }
        end
        local fields={{"fallback","Fallback expression","neutral"}}
        if not api.has("resources") then
            fields[#fields+1]={"expression_names","Extra expression ids",""}
            fields[#fields+1]={"background_names","Background ids",""}
        end
        for _,field in ipairs(fields) do
            local read,write=ref(field[1],field[3])
            assets[#assets+1]={kind="edit",text=t(field[2]),get=read,set=write}
        end
        return page{
            {text=t("Global defaults"),rows={text("Defaults apply to conversations that have no individual override.")}},
            {text=t("Assets"),rows=assets},
            {text=t("Global appearance"),rows=rows},
        }
    end}
end
