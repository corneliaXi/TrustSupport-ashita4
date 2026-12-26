-- Windower's windower.ffxi.* readers, on Ashita's memory manager.

local game = {}

-- The key items core/trust_state.lua checks: the three Trust permits and the
-- two Rhapsodies that raise the number of Trusts.
local KEY_ITEMS = {2497, 2499, 2501, 2884, 2886}

local LOGGED_IN = 2
local TRUST_SPAWN_TYPE = 14
local NPC_ID_BASE = 0x1000000       -- server ids of players are below this

function game.new(spells)
    local reader = {}
    local function memory() return AshitaCore:GetMemoryManager() end

    local function language()
        local ok, id = pcall(function()
            return AshitaCore:GetConfigurationManager():GetUInt32('boot', 'ashita.language', 'playonline', 2)
        end)
        return ok and id == 1 and 'Japanese' or 'English'
    end

    -- Slot 0 is the player. nil between zones and outside the game.
    local function self_member()
        if memory():GetPlayer():GetLoginStatus() ~= LOGGED_IN then return nil end
        local party = memory():GetParty()
        if party:GetMemberIsActive(0) == 0 then return nil end
        local id, name = party:GetMemberServerId(0), party:GetMemberName(0)
        if not id or id == 0 or not name or name == '' then return nil end
        return id, name, party
    end

    function reader.get_info()
        local id = self_member()
        return {
            logged_in = memory():GetPlayer():GetLoginStatus() == LOGGED_IN,
            -- Windower gives the world's number, which only serves to tell
            -- characters of the same name apart. The character's id does too.
            server = id,
            language = language(),
        }
    end

    function reader.get_player()
        local id, name = self_member()
        if not id then return nil end
        return {id=id, name=name, main_job_level=memory():GetPlayer():GetMainJobLevel()}
    end

    function reader.get_spells()
        local player = memory():GetPlayer()
        if not player:HasSpellData() then return nil end
        local learned = {}
        for id in pairs(spells) do
            if player:HasSpell(id) then learned[id] = true end
        end
        return learned
    end

    -- Both APIs count in 1/60 s.
    function reader.get_spell_recasts()
        local recast, timers = memory():GetRecast(), {}
        for _, spell in pairs(spells) do
            timers[spell.recast_id] = recast:GetSpellTimer(spell.recast_id)
        end
        return timers
    end

    function reader.get_key_items()
        local player, held = memory():GetPlayer(), {}
        for _, id in ipairs(KEY_ITEMS) do
            if player:HasKeyItem(id) then held[#held + 1] = id end
        end
        return held
    end

    local function member_mob(party, slot)
        local id, index = party:GetMemberServerId(slot), party:GetMemberTargetIndex(slot)
        local entity = memory():GetEntity()
        local present = index and index > 0 and entity:GetServerId(index) == id
        -- A party member that is not a player is a Trust. This also holds while
        -- its model is not loaded, when there is no entity to ask.
        if id and id >= NPC_ID_BASE then
            return {
                id = id,
                spawn_type = TRUST_SPAWN_TYPE,
                models = {present and entity:GetLookHair(index) or nil},
            }
        end
        return present and {id=id, spawn_type=entity:GetSpawnFlags(index) % 0x100, models={}} or nil
    end

    function reader.get_party()
        local result = {}
        if not self_member() then return result end
        local party, count = memory():GetParty(), 0
        for slot = 0, 5 do
            if party:GetMemberIsActive(slot) ~= 0 then
                count = count + 1
                result['p' .. slot] = {
                    name = party:GetMemberName(slot),
                    zone = party:GetMemberZone(slot),
                    mob = member_mob(party, slot),
                }
            end
        end
        result.party1_count = count
        return result
    end

    function reader.get_mob_by_target(target)
        if target ~= 'me' then return nil end
        local id, _, party = self_member()
        local index = id and party:GetMemberTargetIndex(0)
        if not index or index == 0 then return nil end
        local entity = memory():GetEntity()
        return {
            id = id,
            x = entity:GetLocalPositionX(index),
            y = entity:GetLocalPositionY(index),
            z = entity:GetLocalPositionZ(index),
        }
    end

    -- Only Trust names are ever converted, and the client has those already.
    function reader.to_shift_jis(value)
        for id, spell in pairs(spells) do
            if spell.ja == value then
                local resource = AshitaCore:GetResourceManager():GetSpellById(id)
                local name = resource and resource.Name[1]
                return name and name ~= '' and name or value
            end
        end
        return value
    end

    return reader
end

return game
