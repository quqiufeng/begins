local ffi = require("ffi")
local sdl = require("ffi.sdl2")

ffi.cdef [[
typedef struct _TTF_Font TTF_Font;
typedef struct SDL_Color { uint8_t r, g, b, a; } SDL_Color;

int TTF_Init(void);
void TTF_Quit(void);
TTF_Font *TTF_OpenFont(const char *file, int ptsize);
void TTF_CloseFont(TTF_Font *font);
SDL_Surface *TTF_RenderUTF8_Blended(TTF_Font *font, const char *text, SDL_Color fg);
int TTF_SizeUTF8(TTF_Font *font, const char *text, int *w, int *h);
]]

local function dlopen_any(names)
    local errs = {}
    for _, n in ipairs(names) do
        local ok, h = pcall(ffi.load, n)
        if ok then return h end
        errs[#errs + 1] = n .. ": " .. tostring(h)
    end
    error("加载 SDL2_ttf 失败\n  " .. table.concat(errs, "\n  "))
end
local lib = dlopen_any{ "libSDL2_ttf-2.0.so.0", "SDL2_ttf-2.0", "SDL2_ttf" }

local M = {}

function M.init()
    return lib.TTF_Init() == 0
end

function M.quit()
    lib.TTF_Quit()
end

function M.open(path, size)
    return lib.TTF_OpenFont(path, size)
end

function M.close(font)
    if font then lib.TTF_CloseFont(font) end
end

function M.size(font, text)
    local w = ffi.new("int[1]")
    local h = ffi.new("int[1]")
    if lib.TTF_SizeUTF8(font, text, w, h) ~= 0 then return 0, 0 end
    return tonumber(w[0]), tonumber(h[0])
end

function M.render_texture(ren, font, text, r, g, b, a)
    local color = ffi.new("SDL_Color")
    color.r, color.g, color.b, color.a = r, g, b, a or 255
    local surf = lib.TTF_RenderUTF8_Blended(font, text, color)
    if surf == nil then return nil end
    local tex = sdl.create_texture_from_surface(ren, surf)
    sdl.free_surface(surf)
    return tex
end

return M
