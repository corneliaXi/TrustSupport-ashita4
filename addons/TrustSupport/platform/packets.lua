-- The two server packets TrustSupport follows, in the shape of Windower's
-- 'action' and 'action message' events. `data` is the raw packet string.

local packets = {}

local function u16(data, offset)
    local a, b = data:byte(offset + 1, offset + 2)
    return a + b * 0x100
end

local function u32(data, offset)
    return u16(data, offset) + u16(data, offset + 2) * 0x10000
end

-- Little-endian bit reader. Arithmetic only: LuaJIT's bit library is signed at
-- 32 bits and player ids are not.
local function reader(data, bit_position)
    return function(count)
        local value, scale = 0, 1
        while count > 0 do
            local byte = data:byte(math.floor(bit_position / 8) + 1)
            if not byte then error('action packet ended early') end
            local shift = bit_position % 8
            local take = math.min(count, 8 - shift)
            value = value + math.floor(byte / 2 ^ shift) % 2 ^ take * scale
            scale = scale * 2 ^ take
            bit_position, count = bit_position + take, count - take
        end
        return value
    end
end

-- Packet 0x028. Returns nil, without reading the rest, for any other actor.
function packets.action(data, actor_id)
    local read = reader(data, 5 * 8)
    local action = {actor_id=read(32), targets={}}
    if action.actor_id ~= actor_id then return nil end
    local target_count = read(6)
    read(4)
    action.category = read(4)
    -- Windower splits this field: param is its low half. For a spell being
    -- started or interrupted the high half carries the kind of magic.
    action.param = read(16)
    read(16)
    action.recast = read(32)
    for _ = 1, target_count do
        local target = {id=read(32), actions={}}
        for _ = 1, read(4) do
            read(3 + 2 + 12 + 5 + 5)
            local result = {param=read(17), message=read(10)}
            read(31)
            if read(1) == 1 then read(6 + 4 + 17 + 10) end
            if read(1) == 1 then read(6 + 4 + 14 + 10) end
            target.actions[#target.actions + 1] = result
        end
        action.targets[#action.targets + 1] = target
    end
    return action
end

-- Packet 0x029: actor id, target id, message id.
function packets.action_message(data)
    if #data < 0x1A then return nil end
    return u32(data, 0x04), u32(data, 0x08), u16(data, 0x18) % 0x8000
end

return packets
