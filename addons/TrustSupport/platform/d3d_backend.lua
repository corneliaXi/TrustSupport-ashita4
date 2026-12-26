-- Direct3D 8 textures and ImGui drawing for platform/canvas.lua.

local ffi = require('ffi')
local d3d8 = require('d3d8')
local imgui = require('imgui')

local C = ffi.C
local backend = {}

local D3DX_FILTER_TRIANGLE = 4
local images = {}           -- path -> {width, height, levels = {[divisor] = texture}} or false
local draw_list = nil
local pack = nil            -- color packing, found out from ImGui itself

local function own(texture)
    -- Managed-pool textures survive a device reset; the finalizer covers an
    -- addon that dies without its unload event.
    return ffi.gc(texture, function(value) value:Release() end)
end

function backend.release(texture)
    ffi.gc(texture, nil)
    texture:Release()
end

function backend.texture_id(texture)
    return tonumber(ffi.cast('uint32_t', texture))
end

local function png_size(path)
    local file = io.open(path, 'rb')
    if not file then return nil end
    local header = file:read(24)
    file:close()
    if not header or #header < 24 or header:sub(2, 4) ~= 'PNG' then return nil end
    local a, b, c, d, e, f, g, h = header:byte(17, 24)
    return ((a * 256 + b) * 256 + c) * 256 + d, ((e * 256 + f) * 256 + g) * 256 + h
end

local function load_level(path, width, height)
    local device = d3d8.get_device()
    if device == nil then return nil end
    local texture = ffi.new('IDirect3DTexture8*[1]')
    -- Explicit dimensions: the default rounds up to a power of two and blurs.
    local result = C.D3DXCreateTextureFromFileExA(device, path, width, height, 1, 0,
        C.D3DFMT_A8R8G8B8, C.D3DPOOL_MANAGED, D3DX_FILTER_TRIANGLE, D3DX_FILTER_TRIANGLE,
        0, nil, nil, texture)
    if result ~= C.S_OK then return nil end
    return own(ffi.cast('IDirect3DTexture8*', texture[0]))
end

-- ImGui samples bilinearly without mipmaps, which shimmers when an image is
-- drawn at less than half its size (every portrait is). Half-size versions are
-- made on demand so the texture used is never more than twice what is drawn.
function backend.image_texture(path, width, height)
    local image = images[path]
    if image == false then return nil end
    if not image then
        local w, h = png_size(path)
        if not w then images[path] = false; return nil end
        image = {width=w, height=h, levels={}}
        images[path] = image
    end
    local divisor = 1
    while divisor < 16
            and image.width / (divisor * 2) >= width
            and image.height / (divisor * 2) >= height do
        divisor = divisor * 2
    end
    local texture = image.levels[divisor]
    if texture == nil then
        texture = load_level(path, math.max(1, math.floor(image.width / divisor)),
            math.max(1, math.floor(image.height / divisor))) or false
        image.levels[divisor] = texture
    end
    return texture and backend.texture_id(texture) or nil
end

function backend.text_texture(bitmap)
    local device = d3d8.get_device()
    if device == nil then return nil end
    local result, texture = device:CreateTexture(bitmap.width, bitmap.height, 1, 0,
        C.D3DFMT_A8R8G8B8, C.D3DPOOL_MANAGED)
    if result ~= C.S_OK or texture == nil then return nil end
    texture = own(texture)
    local locked, rect = texture:LockRect(0, nil, 0)
    if locked ~= C.S_OK or rect == nil then
        backend.release(texture)
        return nil
    end
    local target = ffi.cast('uint8_t*', rect.pBits)
    for y = 0, bitmap.height - 1 do
        ffi.copy(target + y * rect.Pitch, bitmap.pixels + y * bitmap.width, bitmap.width * 4)
    end
    texture:UnlockRect(0)
    return texture
end

function backend.begin_frame()
    draw_list = imgui.GetBackgroundDrawList()
    if draw_list == nil then return false end
    if not pack then
        -- ImGui can be built with either channel order.
        local red = imgui.GetColorU32({1, 0, 0, 1}) % 0x1000000
        local red_is_low = red % 0x100 > 0
        pack = red_is_low
            and function(r, g, b, a) return a * 0x1000000 + b * 0x10000 + g * 0x100 + r end
            or function(r, g, b, a) return a * 0x1000000 + r * 0x10000 + g * 0x100 + b end
    end
    return true
end

local function color(r, g, b, a)
    return pack(math.floor(r + 0.5), math.floor(g + 0.5), math.floor(b + 0.5), math.floor(a + 0.5))
end

function backend.rect(x, y, w, h, r, g, b, a)
    draw_list:AddRectFilled({x, y}, {x + w, y + h}, color(r, g, b, a))
end

local UV_MIN, UV_MAX = {0, 0}, {1, 1}
function backend.quad(texture, x, y, w, h, r, g, b, a)
    draw_list:AddImage(texture, {x, y}, {x + w, y + h}, UV_MIN, UV_MAX, color(r, g, b, a))
end

function backend.dispose()
    for _, image in pairs(images) do
        for _, texture in pairs(image and image.levels or {}) do
            if texture then backend.release(texture) end
        end
    end
    images, draw_list = {}, nil
end

return backend
