-- The part of Windower's addon API that TrustSupport uses, on Ashita v4.
--
-- install() defines the globals `windower` and coroutine.schedule and the
-- modules 'resources', 'images' and 'texts', then registers Ashita's events.
-- core/, resources/ and ui/ stay the Windower addon, apart from the edits
-- listed in README.md.

local packets = require('platform/packets')
local game = require('platform/game')

local platform = {}

-- WM_* -> Windower's mouse event types. A double click arrives instead of the
-- second press, so it is reported as one; otherwise fast clicking loses every
-- other click.
local MOUSE = {[0x200]=0, [0x201]=1, [0x202]=2, [0x203]=1, [0x204]=4, [0x205]=5, [0x20A]=10}

local CHAT_ERROR = 167
local COMMAND_TYPED = 1

local function forward(path) return (path:gsub('\\', '/'):gsub('/+$', '')) end
local function native(path) return (path:gsub('/', '\\')) end

function platform.install(options)
    local addon_path = forward(options.addon_path) .. '/'
    local data_root = forward(AshitaCore:GetInstallPath()) .. '/config/addons/' .. options.name .. '/'
    local spells = require('resources/trust_spells')
    local reader = game.new(spells)
    local clock = options.clock or os.clock

    ---------------------------------------------------------------------------
    -- Chat and errors
    ---------------------------------------------------------------------------
    local in_text, held_lines = false, {}
    local function add_to_chat(mode, text)
        -- A line added inside text_in would come straight back through it.
        if in_text then held_lines[#held_lines + 1] = {mode, text}; return end
        AshitaCore:GetChatManager():AddChatMessage(mode, false, text)
    end

    local reported = {}             -- an error is told once, not every frame
    local function failed(where, why)
        why = tostring(why)
        local summary = why:match('^[^\r\n]*')
        if reported[summary] then return end
        reported[summary] = true
        add_to_chat(CHAT_ERROR, ('[%s] Error in %s: %s'):format(options.name, where, summary))
        print(why)
    end
    local function guarded(where, callback, ...)
        local arguments, count = {...}, select('#', ...)
        local ok, result = xpcall(function()
            return callback(unpack(arguments, 1, count))
        end, function(why) return debug.traceback(tostring(why), 2) end)
        if ok then return result end
        failed(where, result)
    end

    local handlers = {}
    local function fire(name, ...)
        if handlers[name] then return guarded(name, handlers[name], ...) end
    end

    ---------------------------------------------------------------------------
    -- coroutine.schedule
    ---------------------------------------------------------------------------
    local timers = {}
    coroutine.schedule = function(callback, delay)
        timers[#timers + 1] = {at=clock() + (tonumber(delay) or 0), callback=callback}
    end
    local function run_timers()
        local now, due, waiting = clock(), {}, {}
        for _, timer in ipairs(timers) do
            local list = timer.at <= now and due or waiting
            list[#list + 1] = timer
        end
        if #due == 0 then return end
        timers = waiting            -- callbacks schedule again into this list
        for _, timer in ipairs(due) do guarded('a scheduled step', timer.callback) end
    end

    ---------------------------------------------------------------------------
    -- Drawing
    ---------------------------------------------------------------------------
    local raster = options.raster or require('platform/text_raster')
    local canvas = require('platform/canvas').new(
        options.backend or require('platform/d3d_backend'), raster)
    if not raster.load_font('Michroma', native(addon_path .. 'assets/fonts/Michroma-Regular.ttf')) then
        failed('the font', 'Michroma could not be loaded; Arial is used instead.')
    end

    local function screen_size()
        local size = require('imgui').GetIO().DisplaySize
        return size.x, size.y
    end

    ---------------------------------------------------------------------------
    -- Modules and globals
    ---------------------------------------------------------------------------
    package.preload['resources'] = function() return {spells=spells} end
    package.preload['images'] = function() return canvas.images end
    package.preload['texts'] = function() return canvas.texts end

    local function exists(path) return ashita.fs.exists(native(path)) end
    -- The interface asks for every asset on every redraw; those do not change.
    local assets = {}
    local function file_exists(path)
        if path:sub(1, #addon_path) ~= addon_path then return exists(path) end
        if assets[path] == nil then assets[path] = exists(path) end
        return assets[path]
    end

    ashita.fs.create_dir(native(data_root .. 'data'))

    windower = {
        addon_path = addon_path,
        data_path = data_root,      -- survives replacing the addon's folder
        windower_path = '',
        prim = true,
        text = true,
        add_to_chat = add_to_chat,
        register_event = function(name, callback) handlers[name] = callback end,
        chat = {
            input = function(command)
                AshitaCore:GetChatManager():QueueCommand(COMMAND_TYPED, command)
            end,
        },
        to_shift_jis = reader.to_shift_jis,
        file_exists = file_exists,
        dir_exists = exists,
        create_dir = function(path) return ashita.fs.create_dir(native(path)) end,
        get_windower_settings = function()
            local width, height = screen_size()
            return {ui_x_res=width, ui_y_res=height}
        end,
        ffxi = reader,
    }

    ---------------------------------------------------------------------------
    -- Ashita's events
    ---------------------------------------------------------------------------
    local function on(event, callback)
        ashita.events.register(event, options.name:lower() .. '_' .. event .. '_cb', callback)
    end

    on('load', function() fire('load') end)

    on('d3d_present', function()
        if #held_lines > 0 then
            local lines = held_lines
            held_lines = {}
            for _, line in ipairs(lines) do add_to_chat(line[1], line[2]) end
        end
        run_timers()
        fire('prerender')
        -- Follow Ashita's own switch for hiding every font and primitive.
        if AshitaCore:GetFontManager():GetVisible() then
            guarded('drawing', canvas.draw)
        end
    end)

    on('mouse', function(e)
        local kind = MOUSE[e.message]
        if kind and fire('mouse', kind, e.x, e.y, kind == 10 and e.delta or 0, e.blocked) then
            e.blocked = true
        end
    end)

    local logged_in = reader.get_info().logged_in
    on('packet_in', function(e)
        if e.injected then return end
        if e.id == 0x00A then                       -- entering a zone
            if logged_in then fire('zone change') else
                logged_in = true
                fire('login')
            end
        elseif e.id == 0x00B then                   -- leaving one; 1 = logout
            if e.data:byte(5) == 1 and logged_in then
                logged_in = false
                fire('logout')
            end
        elseif e.id == 0x028 then
            guarded('the action packet', function()
                local player = reader.get_player()
                local action = player and packets.action(e.data, player.id)
                if action then fire('action', action) end
            end)
        elseif e.id == 0x029 then
            local actor, target, message = packets.action_message(e.data)
            if actor then fire('action message', actor, target, nil, nil, message) end
        end
    end)

    on('text_in', function(e)
        if e.injected then return end
        in_text = true
        fire('incoming text', e.message, e.message_modified)
        in_text = false
    end)

    local commands = {}
    for _, name in ipairs(options.commands) do
        commands['/' .. name], commands['//' .. name] = true, true
    end
    on('command', function(e)
        local arguments = {}
        for word in e.command:gmatch('%S+') do arguments[#arguments + 1] = word end
        local first = table.remove(arguments, 1)
        if not first or not commands[first:lower()] then return end
        e.blocked = true
        for index, word in ipairs(arguments) do arguments[index] = word:gsub('"', '') end
        fire('addon command', unpack(arguments))
    end)

    on('unload', function()
        fire('unload')
        timers = {}
        guarded('releasing textures', canvas.dispose)
    end)
end

return platform
