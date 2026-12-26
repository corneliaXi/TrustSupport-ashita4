-- Windower's `images` and `texts` objects, drawn through ImGui.
--
-- The interface relies on Windower's layering: images in the order they were
-- created, then every text above every image (ui/ leaves out the rows a menu
-- covers for that reason). This keeps a display list and draws it that way
-- into ImGui's background draw list. Only the methods used by ui/ are
-- implemented.
--
-- The backend is injected (platform/d3d_backend.lua in game):
--   image(path)        -> {width, height} or nil
--   image_texture(path, width, height) -> texture id or nil
--   text_texture(bitmap) -> texture handle; texture_id(handle); release(handle)
--   begin_frame() -> false to skip; rect(x, y, w, h, r, g, b, a)
--   quad(texture id, x, y, w, h, r, g, b, a)

local canvas = {}

local TEXT_POINTS_TO_PIXELS = 4 / 3     -- Windower sizes text in points
local TEXT_IDLE_FRAMES = 600            -- unused label bitmaps are kept this long
local SWEEP_INTERVAL = 120

local function channel(value, fallback)
    return math.max(0, math.min(255, tonumber(value) or fallback))
end

function canvas.new(backend, raster)
    local self = {images={}, texts={}}
    local objects = {}                  -- creation order; destroyed ones are dropped
    local dirty = false
    local labels = {}
    local frame = 0

    local Base = {}
    function Base:show() self.shown = true end
    function Base:hide() self.shown = false end
    function Base:pos(x, y)
        if x == nil then return self.x, self.y end
        self.x, self.y = tonumber(x) or 0, tonumber(y) or 0
    end
    function Base:color(r, g, b)
        self.r, self.g, self.b = channel(r, 255), channel(g, 255), channel(b, 255)
    end
    function Base:alpha(a) self.a = channel(a, 255) end
    function Base:destroy()
        self.dead, self.shown = true, false
        dirty = true
    end

    local Image = setmetatable({}, {__index=Base})
    Image.__index = Image
    function Image:size(w, h) self.w, self.h = tonumber(w) or 0, tonumber(h) or 0 end
    function Image:path(path) self.file = path or '' end
    function Image:fit() end            -- always stretched to size(), as ui/ asks

    local Text = setmetatable({}, {__index=Base})
    Text.__index = Text
    function Text:text(value) self.value = tostring(value or '') end
    function Text:size(points) self.points = tonumber(points) or self.points end
    function Text:font(face, fallback) self.face, self.fallback = face, fallback end
    function Text:bold(enabled) self.is_bold = enabled == true end
    function Text:stroke_width(width) self.stroke_w = tonumber(width) or 0 end
    function Text:stroke_color() end    -- ui/ only uses black
    function Text:stroke_alpha(alpha) self.stroke_a = channel(alpha, 0) end

    local function add(object)
        objects[#objects + 1] = object
        return object
    end

    function self.images.new(_, settings)
        local pos, size, color = settings.pos, settings.size, settings.color
        local object = add(setmetatable({kind='image', shown=settings.visible ~= false}, Image))
        object:pos(pos.x, pos.y)
        object:size(size.width, size.height)
        object:color(color.red, color.green, color.blue)
        object:alpha(color.alpha)
        object:path(settings.texture and settings.texture.path)
        return object
    end

    function self.texts.new(value, settings)
        local style = settings.text
        local object = add(setmetatable({kind='text', shown=false, points=12}, Text))
        object:text(value)
        object:pos(settings.pos.x, settings.pos.y)
        object:font(style.font, style.fonts and style.fonts[1])
        object:size(style.size)
        object:bold(settings.flags and settings.flags.bold)
        object:color(style.red, style.green, style.blue)
        object:alpha(style.alpha)
        object:stroke_width(style.stroke and style.stroke.width)
        object:stroke_alpha(style.stroke and style.stroke.alpha)
        return object
    end

    local function draw_image(object)
        if object.w <= 0 or object.h <= 0 then return end
        if object.file == '' then
            if object.a > 0 then
                backend.rect(object.x, object.y, object.w, object.h,
                    object.r, object.g, object.b, object.a)
            end
            return
        end
        -- Fully transparent images are the interface preloading a texture.
        local texture = backend.image_texture(object.file, object.w, object.h)
        if texture and object.a > 0 then
            backend.quad(texture, object.x, object.y, object.w, object.h,
                object.r, object.g, object.b, object.a)
        end
    end

    local function label(object)
        local face = tostring(object.face or 'Arial')
        if face:lower() == 'michroma' and not raster.has_font(face) then
            face = object.fallback or 'Arial'
        end
        local height = math.max(1, math.floor(object.points * TEXT_POINTS_TO_PIXELS + 0.5))
        local stroke = object.stroke_w and object.stroke_w > 0 and object.stroke_a or 0
        local key = table.concat({face, height, object.is_bold and 1 or 0, stroke, object.value}, '\1')
        local entry = labels[key]
        if not entry then
            entry = {}
            local bitmap = raster.render(object.value, face, height, object.is_bold, stroke)
            if bitmap then
                entry.handle = backend.text_texture(bitmap)
                entry.width, entry.height, entry.pad = bitmap.width, bitmap.height, bitmap.pad
            end
            labels[key] = entry
        end
        entry.used = frame
        return entry
    end

    local function draw_text(object)
        if object.a <= 0 or object.value == '' then return end
        local entry = label(object)
        if entry.handle then
            backend.quad(backend.texture_id(entry.handle),
                math.floor(object.x + 0.5) - entry.pad, math.floor(object.y + 0.5) - entry.pad,
                entry.width, entry.height, object.r, object.g, object.b, object.a)
        end
    end

    function self.draw()
        if dirty then
            local kept = {}
            for _, object in ipairs(objects) do
                if not object.dead then kept[#kept + 1] = object end
            end
            objects, dirty = kept, false
        end
        frame = frame + 1
        -- A texture may still be referenced by the frame being presented, so
        -- only labels that have been idle for a while are released.
        if frame % SWEEP_INTERVAL == 0 then
            for key, entry in pairs(labels) do
                if frame - entry.used > TEXT_IDLE_FRAMES then
                    if entry.handle then backend.release(entry.handle) end
                    labels[key] = nil
                end
            end
        end
        local any = false
        for _, object in ipairs(objects) do
            if object.shown then any = true; break end
        end
        if not any or backend.begin_frame() == false then return end
        for _, object in ipairs(objects) do
            if object.shown and object.kind == 'image' then draw_image(object) end
        end
        for _, object in ipairs(objects) do
            if object.shown and object.kind == 'text' then draw_text(object) end
        end
    end

    function self.dispose()
        for _, entry in pairs(labels) do
            if entry.handle then backend.release(entry.handle) end
        end
        objects, labels = {}, {}
        backend.dispose()
        raster.dispose()
    end

    return self
end

return canvas
