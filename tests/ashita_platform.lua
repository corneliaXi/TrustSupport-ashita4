-- Runs the whole addon on a simulated Ashita: memory manager, events, binary
-- packets and mouse. Only GDI and Direct3D are replaced, so any Lua 5.1 can run
-- it from the repository root.

local ADDON = './addons/TrustSupport/'
package.path = ADDON .. '?.lua;' .. package.path

local spells = dofile(ADDON .. 'resources/trust_spells.lua')
local function trust(name)
    for _, spell in pairs(spells) do
        if spell.en == name then return spell end
    end
    error('unknown Trust ' .. name)
end

-------------------------------------------------------------------------------
-- Simulated game
-------------------------------------------------------------------------------
local ME, ME_INDEX, NPC_BASE = 0x4A3F21, 0x401, 0x10E6000
local world = {login=2, trusts={}, x=1}
local chat, sent, events, drawn = {}, {}, {}, {}
local now = 100
os.clock = function() return now end

local party = {
    GetMemberIsActive = function(_, i) return (i == 0 or world.trusts[i]) and 1 or 0 end,
    GetMemberServerId = function(_, i) return i == 0 and ME or world.trusts[i] and NPC_BASE + 0x700 + i or 0 end,
    GetMemberName = function(_, i) return i == 0 and 'Alice' or world.trusts[i] and world.trusts[i].party_name or '' end,
    GetMemberTargetIndex = function(_, i) return i == 0 and ME_INDEX or world.trusts[i] and 0x700 + i or 0 end,
    GetMemberZone = function() return 230 end,
}
local entity = {
    GetServerId = function(_, i) return i == ME_INDEX and ME or NPC_BASE + i end,
    GetSpawnFlags = function(_, i) return i == ME_INDEX and 0x20D or 0x100E end,
    GetLookHair = function(_, i) return world.trusts[i - 0x700].model end,
    GetLocalPositionX = function() return world.x end,
    GetLocalPositionY = function() return 2 end,
    GetLocalPositionZ = function() return 3 end,
}
local held = {[2497]=true, [2884]=true, [2886]=true}
local player = {
    GetLoginStatus = function() return world.login end,
    GetMainJobLevel = function() return 99 end,
    HasSpellData = function() return true end,
    HasSpell = function() return true end,
    HasKeyItem = function(_, id) return held[id] == true end,
}
local memory = {
    GetParty = function() return party end,
    GetEntity = function() return entity end,
    GetPlayer = function() return player end,
    GetRecast = function() return {GetSpellTimer=function() return 0 end} end,
}
AshitaCore = {
    GetMemoryManager = function() return memory end,
    GetInstallPath = function() return 'X:\\Ashita\\' end,
    GetConfigurationManager = function() return {GetUInt32=function() return 2 end} end,
    GetFontManager = function() return {GetVisible=function() return true end} end,
    GetChatManager = function()
        return {
            AddChatMessage = function(_, _, _, text) chat[#chat + 1] = text end,
            QueueCommand = function(_, mode, command)
                assert(mode == 1, 'commands are sent as typed')
                sent[#sent + 1] = command
            end,
        }
    end,
}
local created_folders = {}
ashita = {
    events = {register=function(name, _, callback) events[name] = callback end},
    fs = {
        create_dir = function(path) created_folders[path] = true; return true end,
        exists = function(path)
            local file = io.open((path:gsub('\\', '/')), 'rb')
            if file then file:close() end
            return file ~= nil
        end,
    },
}
addon = {path=ADDON:gsub('/', '\\')}

package.preload['imgui'] = function()
    return {GetIO=function() return {DisplaySize={x=1920, y=1080}} end}
end
package.preload['platform/text_raster'] = function()
    return {
        load_font = function() return true end,
        has_font = function() return true end,
        render = function(text) return {width=#text * 8 + 4, height=20, pad=2, text=text} end,
        dispose = function() end,
    }
end
package.preload['platform/d3d_backend'] = function()
    return {
        begin_frame = function() return true end,
        image_texture = function(path) return path end,
        text_texture = function(bitmap) return bitmap end,
        texture_id = function(bitmap) return 'text:' .. bitmap.text end,
        release = function() end,
        dispose = function() end,
        rect = function() drawn[#drawn + 1] = 'rect' end,
        quad = function(texture) drawn[#drawn + 1] = texture end,
    }
end

-- Settings stay in memory; the real store and codec run on top.
local files = {}
local store = require('core/settings_store')
local settings_root
store.filesystem = function(root)
    settings_root = root
    return {
        exists = function(path) return files[path] ~= nil end,
        read = function(path) return files[path], 'missing' end,
        mkdir = function() return true end,
        write = function(path, bytes) files[path] = bytes; return true end,
        remove = function(path) files[path] = nil; return true end,
        rename = function(from, to) files[to], files[from] = files[from], nil; return true end,
    }
end

-------------------------------------------------------------------------------
-- Driving it
-------------------------------------------------------------------------------
local function frame() now = now + 1 / 30; drawn = {}; events.d3d_present() end
local function run(seconds) for _ = 1, math.floor(seconds * 30) do frame() end end
local function command(text)
    local e = {command=text, blocked=false}
    events.command(e)
    return e.blocked
end
local function mouse(message, x, y, delta)
    local e = {message=message, x=x, y=y, delta=delta or 0, blocked=false}
    events.mouse(e)
    return e.blocked
end
local function said(text)
    for _, line in ipairs(chat) do
        if line:find(text, 1, true) then return true end
    end
    return false
end
local function shown(texture)
    for _, item in ipairs(drawn) do
        if item == texture then return true end
    end
    return false
end
local function word(value, bytes)
    local out = {}
    for _ = 1, bytes do
        out[#out + 1] = string.char(value % 256)
        value = math.floor(value / 256)
    end
    return table.concat(out)
end
local function packet(id, data) events.packet_in({id=id, data=data, injected=false}) end

local function action(actor, category, param, high, value, with_proc)
    local bits = {}
    local function put(number, count)
        for _ = 1, count do
            bits[#bits + 1] = number % 2
            number = math.floor(number / 2)
        end
    end
    put(0, 40); put(actor, 32); put(1, 6); put(0, 4); put(category, 4)
    put(param, 16); put(high, 16); put(5, 32)
    put(actor, 32); put(1, 4)
    put(0, 27); put(value, 17); put(0, 10); put(0, 31)
    if with_proc then put(1, 1); put(1, 37) else put(0, 1) end
    put(0, 1)
    local bytes = {}
    for i = 1, #bits, 8 do
        local byte = 0
        for j = 0, 7 do byte = byte + (bits[i + j] or 0) * 2 ^ j end
        bytes[#bytes + 1] = string.char(byte)
    end
    packet(0x028, table.concat(bytes))
end
local function action_message(actor, target, message)
    -- The top bit of the message id is a flag, not part of the id.
    packet(0x029, word(0, 4) .. word(actor, 4) .. word(target, 4) .. word(0, 12)
        .. word(message + 0x8000, 2) .. word(0, 2))
end
local function case(name, condition)
    if not condition then
        for _, line in ipairs(chat) do io.write('  chat: ', line, '\n') end
        for _, line in ipairs(sent) do io.write('  sent: ', line, '\n') end
        error('FAIL ' .. name, 2)
    end
    io.write('PASS ', name, '\n')
end

-------------------------------------------------------------------------------
-- A session
-------------------------------------------------------------------------------
dofile(ADDON .. 'TrustSupport.lua')
events.load()
case('user files live in Ashita\'s config folder',
    settings_root == 'X:/Ashita/config/addons/TrustSupport/'
    and created_folders['X:\\Ashita\\config\\addons\\TrustSupport\\data'])

world.trusts = {trust('Joachim')}
run(1)
case('other commands are left alone', not command('/ma "Cure" <me>'))
case('the addon\'s command is consumed', command('/tsup open'))
run(0.5)
case('the interface is drawn', shown('text:TRUST SUPPORT') and shown('text:Joachim'))
local seen_text, layered = false, true
for _, item in ipairs(drawn) do
    local is_text = item:sub(1, 5) == 'text:'
    if seen_text and not is_text then layered = false end
    seen_text = seen_text or is_text
end
case('texts are drawn above every image', seen_text and layered)

command('/tsup select Ulmia')
command('/tsup select "Mihli Aliapoh"')
command('/tsup dismiss Joachim')
command('/tsup summon')
run(0.3)
case('dismissals go first', sent[#sent] == '/refa "Joachim"')
world.trusts = {}
run(6)
local ulmia, mihli = trust('Ulmia'), trust('Mihli Aliapoh')
case('a summon follows the dismissal', sent[#sent] == '/ma "Ulmia" <me>')

action(0x111111, 4, ulmia.id, 0, 1)             -- somebody else's cast
action(ME, 8, 24931, 0x6877, ulmia.id)          -- casting started
local count = #sent
action(ME, 8, 28787, 0x6877, ulmia.id, true)    -- interrupted
run(4)
case('an interrupted cast is repeated', #sent == count + 1 and sent[#sent] == '/ma "Ulmia" <me>')

action(ME, 4, ulmia.id, 0, 1)
world.trusts = {ulmia}
run(6)
case('the queue moves on when the Trust joins', sent[#sent] == '/ma "Mihli Aliapoh" <me>')

count = #sent
local rejection = 'Unable to cast spells at this time.'
events.text_in({message=rejection, message_modified=rejection, injected=false, mode=1})
run(4)
case('the client\'s own rejection is retried', #sent == count + 1)

action_message(ME, ME, 700)
run(0.1)
case('a refusal from the server stops the queue', said('Trust magic cannot be used'))

world.trusts = {trust('Apururu (UC)'), trust('Lion II')}
run(1)
case('the model tells Trusts of the same name apart',
    shown('text:Apururu (UC)') and shown('text:Lion II'))

case('a double click counts as a press', mouse(0x203, 230, 100))
mouse(0x202, 230, 100)
case('the wheel is consumed over the list', mouse(0x20A, 300, 400, -120))
case('clicks elsewhere reach the game', not mouse(0x201, 1500, 900))
mouse(0x202, 1500, 900)

packet(0x00B, word(0, 4) .. word(2, 4))
world.trusts = {}
packet(0x00A, word(0, 200))
run(2)
packet(0x00B, word(0, 4) .. word(1, 4))
world.login = 1
run(1)
case('nothing is drawn at character select', #drawn == 0)
world.login = 2
packet(0x00A, word(0, 200))
run(1)
case('the interface comes back after login', #drawn > 0)
case('no runtime errors', not said('Error in'))

packet(0x028, word(0x21, 5) .. word(ME, 4))
case('a truncated packet is reported, not fatal', said('Error in the action packet'))
events.unload()
io.write('Ashita platform tests passed.\n')
