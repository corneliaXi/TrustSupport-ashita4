-- GDI text rasterizer (pure LuaJIT FFI, no extra DLL).
--
-- render() returns the pixels of one line of text as white glyphs over a black
-- outline. The caller tints them when drawing: white takes the tint, black
-- stays black, so one bitmap serves every color and opacity of the same label.

local ffi = require('ffi')
local bit = require('bit')

local raster = {}

-- Another library of this Lua state may already have declared some of these.
local function cdef(source) pcall(ffi.cdef, source) end
cdef [[typedef struct { long cx, cy; } tsup_size;]]
cdef [[typedef struct {
    uint32_t size; int32_t width, height; uint16_t planes, bits; uint32_t compression, image_size;
    int32_t xppm, yppm; uint32_t used, important; uint32_t colors[1];
} tsup_bitmapinfo;]]
cdef 'void* __stdcall CreateCompatibleDC(void*);'
cdef 'int __stdcall DeleteDC(void*);'
cdef 'void* __stdcall CreateDIBSection(void*, const void*, unsigned int, void**, void*, unsigned long);'
cdef 'void* __stdcall SelectObject(void*, void*);'
cdef 'int __stdcall DeleteObject(void*);'
cdef [[void* __stdcall CreateFontW(int, int, int, int, int, unsigned long, unsigned long, unsigned long,
    unsigned long, unsigned long, unsigned long, unsigned long, unsigned long, const wchar_t*);]]
cdef 'int __stdcall TextOutW(void*, int, int, const wchar_t*, int);'
cdef 'int __stdcall GetTextExtentPoint32W(void*, const wchar_t*, int, void*);'
cdef 'unsigned int __stdcall GetOutlineTextMetricsW(void*, unsigned int, void*);'
cdef 'unsigned long __stdcall SetTextColor(void*, unsigned long);'
cdef 'int __stdcall SetBkMode(void*, int);'
cdef 'int __stdcall GdiFlush(void);'
cdef 'int __stdcall AddFontResourceExW(const wchar_t*, unsigned long, void*);'
cdef 'int __stdcall RemoveFontResourceExW(const wchar_t*, unsigned long, void*);'
cdef 'int __stdcall MultiByteToWideChar(unsigned int, unsigned long, const char*, int, wchar_t*, int);'

local gdi = ffi.load('gdi32')
local kernel = ffi.load('kernel32')

local FR_PRIVATE = 0x10
local CP_UTF8, CP_ACP = 65001, 0
local PAD = 2                       -- room for the outline and glyph overhang
-- Text is drawn this many times larger and averaged down. GDI's own small sizes
-- are hinted to whole pixels, unlike the even, soft text Windower shows.
local SCALE = 4

local function wide(text, codepage)
    codepage = codepage or CP_UTF8
    local count = kernel.MultiByteToWideChar(codepage, 0, text, #text, nil, 0)
    local buffer = ffi.new('wchar_t[?]', count + 1)
    if count > 0 then
        kernel.MultiByteToWideChar(codepage, 0, text, #text, buffer, count)
    end
    return buffer, count
end

local dc, bitmap, previous_bitmap, pixels
local surface_width, surface_height = 0, 0
local fonts = {}
local private_fonts = {}            -- face name (lower case) -> path in use

local function ensure_dc()
    if dc == nil then
        dc = gdi.CreateCompatibleDC(nil)
        assert(dc ~= nil, 'CreateCompatibleDC failed')
        gdi.SetTextColor(dc, 0xFFFFFF)
        gdi.SetBkMode(dc, 1)        -- transparent
    end
end

local function ensure_surface(width, height)
    if bitmap ~= nil and width <= surface_width and height <= surface_height then
        return
    end
    width = math.max(512, surface_width, width)
    height = math.max(64, surface_height, height)
    local info = ffi.new('tsup_bitmapinfo')
    info.size, info.width, info.height = 40, width, -height
    info.planes, info.bits = 1, 32
    local bits = ffi.new('void*[1]')
    local created = gdi.CreateDIBSection(dc, info, 0, bits, nil, 0)
    assert(created ~= nil, 'CreateDIBSection failed')
    local replaced = gdi.SelectObject(dc, created)
    if bitmap ~= nil then
        gdi.DeleteObject(bitmap)
    else
        previous_bitmap = replaced
    end
    bitmap, pixels = created, ffi.cast('uint32_t*', bits[0])
    surface_width, surface_height = width, height
end

-- GDI starts a line at the font's Windows ascent and Windower at its
-- typographic one (offsets into OUTLINETEXTMETRICW: tmAscent, otmMacAscent).
-- They agree for Arial; Michroma would sit a third of its size too low.
local function excess_ascent()
    local size = gdi.GetOutlineTextMetricsW(dc, 0, nil)
    if size < 140 then return 0 end
    local buffer = ffi.new('uint8_t[?]', size)
    if gdi.GetOutlineTextMetricsW(dc, size, buffer) == 0 then return 0 end
    local function field(offset) return ffi.cast('int32_t*', buffer + offset)[0] end
    return math.max(0, field(8) - field(136))
end

local function select_font(face, height, bold)
    local key = face .. '|' .. height .. (bold and '|b' or '')
    local font = fonts[key]
    if not font then
        -- charset 1 = default, quality 4 = grayscale antialiasing. ClearType
        -- would put color fringes in what is used as a coverage mask.
        local handle = gdi.CreateFontW(-height, 0, 0, 0, bold and 700 or 400,
            0, 0, 0, 1, 0, 0, 4, 0, (wide(face)))
        assert(handle ~= nil, 'CreateFont failed')
        gdi.SelectObject(dc, handle)
        font = {handle=handle, lift=excess_ascent()}
        fonts[key] = font
    end
    gdi.SelectObject(dc, font.handle)
    return font.lift
end

-- Make a bundled font file available to this process only.
function raster.load_font(face, path)
    if private_fonts[face:lower()] then return true end
    if gdi.AddFontResourceExW((wide(path, CP_ACP)), FR_PRIVATE, nil) == 0 then
        return false
    end
    private_fonts[face:lower()] = path
    return true
end

function raster.has_font(face)
    return private_fonts[tostring(face):lower()] ~= nil
end

-- Returns {width, height, pad, pixels = uint32_t[width * height] as ARGB}, or
-- nil for a text without extent. (x - pad, y - pad) is where to draw it so that
-- the text's cell starts at (x, y).
function raster.render(text, face, height, bold, stroke_alpha)
    ensure_dc()
    local value, length = wide(text)
    if length == 0 then return nil end
    local lift = select_font(face, height * SCALE, bold)
    local extent = ffi.new('tsup_size')
    gdi.GetTextExtentPoint32W(dc, value, length, extent)
    if extent.cx <= 0 or extent.cy <= lift then return nil end

    local w = math.ceil(extent.cx / SCALE) + PAD * 2
    local h = math.ceil((extent.cy - lift) / SCALE) + PAD * 2
    ensure_surface(w * SCALE, h * SCALE)
    local stride = surface_width
    for y = 0, h * SCALE - 1 do
        ffi.fill(pixels + y * stride, w * SCALE * 4)
    end
    gdi.TextOutW(dc, PAD * SCALE, PAD * SCALE - lift, value, length)
    gdi.GdiFlush()

    local coverage = ffi.new('uint8_t[?]', (w + 2) * (h + 2))     -- one pixel border
    local row = w + 2
    for y = 0, h - 1 do
        for x = 0, w - 1 do
            local sum = 0
            for sy = y * SCALE, y * SCALE + SCALE - 1 do
                for sx = x * SCALE, x * SCALE + SCALE - 1 do
                    sum = sum + bit.band(pixels[sy * stride + sx], 0xFF)
                end
            end
            coverage[(y + 1) * row + x + 1] = sum / (SCALE * SCALE)
        end
    end

    local out = ffi.new('uint32_t[?]', w * h)
    local stroke = math.max(0, math.min(255, stroke_alpha or 0)) / 255
    for y = 0, h - 1 do
        for x = 0, w - 1 do
            local at = (y + 1) * row + x + 1
            local fill = coverage[at]
            local alpha, gray = fill, 255
            if stroke > 0 then
                local edge = math.max(fill,
                    coverage[at - 1], coverage[at + 1],
                    coverage[at - row], coverage[at + row],
                    coverage[at - row - 1], coverage[at - row + 1],
                    coverage[at + row - 1], coverage[at + row + 1])
                alpha = fill + edge * stroke * (255 - fill) / 255
                gray = alpha > 0 and fill * 255 / alpha or 0
            end
            alpha = math.floor(alpha + 0.5)
            gray = math.floor(gray + 0.5)
            out[y * w + x] = alpha * 0x1000000 + gray * 0x10101
        end
    end
    return {width=w, height=h, pad=PAD, pixels=out}
end

function raster.dispose()
    if dc ~= nil then
        if bitmap ~= nil then
            gdi.SelectObject(dc, previous_bitmap)
            gdi.DeleteObject(bitmap)
        end
        gdi.DeleteDC(dc)            -- also deselects the font
    end
    for _, font in pairs(fonts) do gdi.DeleteObject(font.handle) end
    for _, path in pairs(private_fonts) do
        gdi.RemoveFontResourceExW((wide(path, CP_ACP)), FR_PRIVATE, nil)
    end
    dc, bitmap, previous_bitmap, pixels = nil, nil, nil, nil
    surface_width, surface_height = 0, 0
    fonts, private_fonts = {}, {}
end

return raster
