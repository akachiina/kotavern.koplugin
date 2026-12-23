-- Group chats in the app: the open chat "becomes" whoever speaks, so the rest
-- of the pipeline (prompt, regex, lorebooks, streaming) is the single one.
local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local Storage = require("kt/files/storage")
local Repo = require("kt/files/chat_repo")
local Group = require("kt/domain/group")
local Models = require("kt/domain/models")
local _ = require("kt/core/i18n").t

local Groups = {}

-- The chat folder of a group.
function Groups.key(id)
    return "group-" .. id
end

local function toast(text, timeout)
    UIManager:show(InfoMessage:new{ text = text, timeout = timeout or 3 })
end

local function member_name(file)
    return Storage.character_name_from_path(file)
end

-- Cards of the members that are still installed, in group order. `id` is the
-- card's file name, which SillyTavern calls the avatar.
function Groups.cards(group)
    local Png = require("kt/files/png")
    local cards = {}
    for _i, file in ipairs(group.members or {}) do
        local path = Storage.characters_dir() .. "/" .. file
        local ok, card = pcall(Png.parse_character, path)
        if ok and card then
            card.id = file
            card.talkativeness = tonumber((card.extensions or {}).talkativeness)
            cards[#cards + 1] = card
        end
    end
    return cards
end

local function find(cards, id)
    for _i, card in ipairs(cards or {}) do
        if card.id == id then return card end
    end
end

-- From now on the app speaks as this member.
function Groups.speak(app, id)
    local card = find(app.state.group_cards, id)
    if not card then return false end
    app.state.group_speaker = id
    app.state.current_character = card.name
    app.state.current_character_file = card.png_path
    app.state.current_character_data = card
    return true
end

-- Called when a chat is loaded; a normal chat clears the group state.
function Groups.load(app, metadata, messages)
    local state = app.state
    local group = metadata.group_id and Storage.get_group(metadata.group_id) or nil
    state.current_group, state.group_queue, state.group_speaker = group, nil, nil
    state.group_cards = group and Groups.cards(group) or nil
    if not group then return end
    for i = #messages, 1, -1 do
        if messages[i].speaker_id and Groups.speak(app, messages[i].speaker_id) then return end
    end
    if state.group_cards[1] then Groups.speak(app, state.group_cards[1].id) end
end

-- Before another take on `msg`, speak as its author.
function Groups.speak_as(app, msg, keep_queue)
    if not app.state.current_group then return end
    if not keep_queue then app.state.group_queue = nil end
    if msg and msg.speaker_id then Groups.speak(app, msg.speaker_id) end
end

-- What the prompt of a group chat sees.
function Groups.prompt(app, character, history, instruction)
    local group = app.state.current_group
    if not group then return character, history, instruction, nil end
    return Group.card(group, character, app.state.group_cards or {}),
        Group.named_history(history),
        instruction or Group.NUDGE,
        app.state.group_cards
end

function Groups.next(app)
    local queue = app.state.group_queue
    local id = queue and table.remove(queue, 1)
    if not id then
        app.state.group_queue = nil
        return
    end
    if Groups.speak(app, id) then app:generate_reply() else Groups.next(app) end
end

-- The user spoke: line up whoever answers.
function Groups.after_user(app)
    local group = app.state.current_group
    app.state.group_queue = Group.next_speakers(group, app.state.group_cards or {}, app.state.messages)
    if #app.state.group_queue == 0 then
        app.state.group_queue = nil
        Groups.choose_speaker(app)
        return
    end
    Groups.next(app)
end

-- A reply settled: the next member, unless it was stopped or failed.
function Groups.finished(app, status)
    if not app.state.group_queue then return end
    if status ~= "done" then
        app.state.group_queue = nil
        return
    end
    local queue, path = app.state.group_queue, app.state.current_chat_path
    UIManager:nextTick(function()
        if app._opened and app.state.group_queue == queue and app.state.current_chat_path == path
            and not app.state.is_generating then Groups.next(app) end
    end)
end

-- === Screens ===
-- rows: { text, value, checked, run }. A sheet in the app, a dialog over the
-- reader.
local function choose(app, title, rows)
    local reading = require("kt/modes/book/session").is_active()
    local out = {}
    for i, row in ipairs(rows) do
        if reading then
            out[i] = { text = row.value and (row.text .. " · " .. row.value) or row.text,
                callback = row.run, checked_func = row.checked and function() return true end }
        else
            out[i] = { label = row.text, value = row.value, checked = row.checked,
                danger = row.danger, on_tap = row.run }
        end
    end
    if reading then
        require("ktui/modals").actions(title, out)
    else
        require("ktui/sheets").show(app, { title = title, actions = out })
    end
end

function Groups.choose_speaker(app)
    local group = app.state.current_group
    if not group then return end
    local rows = {}
    for _i, card in ipairs(app.state.group_cards or {}) do
        rows[#rows + 1] = { text = card.name,
            value = Group.muted(group, card.id) and _("Muted") or nil,
            run = function()
                if app.state.is_generating then return end
                app.state.group_queue = nil
                if Groups.speak(app, card.id) then app:generate_reply() end
            end }
    end
    choose(app, _("Who speaks now"), rows)
end

local function save(app, group)
    Storage.save_group(group)
    if app.state.current_group and app.state.current_group.id == group.id then
        app.state.current_group = group
        app.state.group_cards = Groups.cards(group)
    end
    app:refresh(true)
end

local function strategy_names()
    return { [Group.NATURAL] = _("Natural"), [Group.LIST] = _("In list order"),
        [Group.MANUAL] = _("I choose"), [Group.POOLED] = _("Take turns at random") }
end

local function mode_names()
    return { [Group.SWAP] = _("Only the speaker's card"), [Group.APPEND] = _("All cards together"),
        [Group.APPEND_ALL] = _("All cards, muted too") }
end

local function pick(app, group, title, key, names)
    local rows = {}
    for value = 0, #names do
        rows[#rows + 1] = { text = names[value],
            checked = (tonumber(group[key]) or 0) == value,
            run = function()
                group[key] = value
                save(app, group)
                Groups.settings(app, group)
            end }
    end
    choose(app, title, rows)
end

local function toggle(list, item)
    for i, other in ipairs(list) do
        if other == item then
            table.remove(list, i)
            return
        end
    end
    list[#list + 1] = item
end

function Groups.members(app, group)
    local files = {}
    for _i, path in ipairs(Storage.list_character_files()) do
        files[#files + 1] = path:match("([^/]+)$")
    end
    local rows = { { text = _("Done"), run = function() Groups.settings(app, group) end } }
    local chosen = {}
    for _i, file in ipairs(group.members) do chosen[file] = true end
    for _i, file in ipairs(files) do
        rows[#rows + 1] = { text = member_name(file), checked = chosen[file],
            run = function()
                toggle(group.members, file)
                save(app, group)
                Groups.members(app, group)
            end }
    end
    choose(app, _("Members"), rows)
end

function Groups.mute(app, group)
    local rows = { { text = _("Done"), run = function() Groups.settings(app, group) end } }
    for _i, file in ipairs(group.members) do
        rows[#rows + 1] = { text = member_name(file),
            value = Group.muted(group, file) and _("Muted") or nil,
            run = function()
                group.disabled_members = group.disabled_members or {}
                toggle(group.disabled_members, file)
                save(app, group)
                Groups.mute(app, group)
            end }
    end
    choose(app, _("Mute members"), rows)
end

function Groups.new_chat(app, group)
    local cards = Groups.cards(group)
    if #cards == 0 then
        toast(_("Add members to the group first."))
        return
    end
    local connection = app.state.current_connection or Storage.list_connections()[1]
    if not connection then
        toast(_("No API connection configured.\nOpen Settings → API Connections to add one."))
        return
    end
    app:_cancel_generation()
    local info = Storage.create_chat(Groups.key(group.id), nil,
        group.name .. " - " .. os.date("%Y-%m-%d %H-%M"), connection.id, app:_persona_for_character(nil), nil)
    Repo.update(info.path, function(chat)
        local meta = chat.header.chat_metadata
        meta.group_id, meta.character_name = group.id, group.name
    end)
    app.state.current_connection = connection
    if not app:_load_chat_state(group.name, info.path, connection) then return end
    -- Everyone who is not muted greets, as in SillyTavern.
    local persona = app:_active_persona()
    local session = app:session()
    for _i, card in ipairs(cards) do
        if not Group.muted(group, card.id) and (card.first_mes or "") ~= "" then
            local swipes, chosen = app:_greeting_swipes(card, card.first_mes, {
                char = Models.macro_name(card), user = persona and persona.name or "You",
                persona = "", vars = { ["local"] = {}, global = {} },
            })
            session:add({ role = "assistant", content = swipes[chosen], name = card.name,
                speaker_id = card.id, swipes = swipes, swipe_id = chosen })
        end
    end
    app:switch_chat(info.path)
end

function Groups.settings(app, group)
    local chats = Storage.list_chats(Groups.key(group.id))
    local rows = {}
    if chats[1] then
        rows[#rows + 1] = { text = _("Continue the last chat"),
            run = function() app:switch_chat(chats[1].path) end }
    end
    rows[#rows + 1] = { text = _("New chat"), run = function() Groups.new_chat(app, group) end }
    rows[#rows + 1] = { text = _("Members"), value = tostring(#group.members),
        run = function() Groups.members(app, group) end }
    rows[#rows + 1] = { text = _("Mute members"), value = tostring(#(group.disabled_members or {})),
        run = function() Groups.mute(app, group) end }
    local strategies, modes = strategy_names(), mode_names()
    rows[#rows + 1] = { text = _("Reply order"), value = strategies[tonumber(group.activation_strategy) or 0],
        run = function() pick(app, group, _("Reply order"), "activation_strategy", strategies) end }
    rows[#rows + 1] = { text = _("Character cards"), value = modes[tonumber(group.generation_mode) or 0],
        run = function() pick(app, group, _("Character cards"), "generation_mode", modes) end }
    rows[#rows + 1] = { text = _("Rename"), run = function()
        require("ktui/modals").input(_("Group name"), group.name, _("Name"), _("Save"), function(name)
            if name and name ~= "" then
                group.name = name
                save(app, group)
            end
        end)
    end }
    rows[#rows + 1] = { text = _("Delete group"), danger = true, run = function()
        require("ktui/modals").confirm(_("Delete this group and its chats?"), _("Delete"), function()
            Storage.delete_group(group.id)
            app:refresh_chats_index()
            app:refresh(true)
        end)
    end }
    choose(app, group.name, rows)
end

function Groups.create(app, name)
    local group = { name = name, members = {}, disabled_members = {},
        activation_strategy = Group.NATURAL, generation_mode = Group.SWAP }
    if not Storage.save_group(group) then return nil end
    return group
end

function Groups.manage(app)
    local rows = { { text = _("New group"), run = function()
        require("ktui/modals").input(_("Group name"), "", _("Name"), _("Create"), function(name)
            local group = name and name ~= "" and Groups.create(app, name)
            if group then Groups.members(app, group) end
        end)
    end } }
    for _i, group in ipairs(Storage.list_groups()) do
        rows[#rows + 1] = { text = group.name, value = tostring(#group.members),
            run = function() Groups.settings(app, group) end }
    end
    choose(app, _("Groups"), rows)
end

return Groups
