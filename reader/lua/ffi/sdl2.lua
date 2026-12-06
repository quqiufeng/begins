local ffi = require("ffi")

ffi.cdef [[
typedef struct SDL_Window SDL_Window;
typedef struct SDL_Renderer SDL_Renderer;
typedef struct SDL_Texture SDL_Texture;
typedef struct SDL_Surface SDL_Surface;
typedef struct SDL_Cursor SDL_Cursor;
typedef struct SDL_Rect { int x, y, w, h; } SDL_Rect;

typedef union SDL_Event {
    uint32_t type;
    struct {
        uint32_t type, timestamp, windowID;
        uint8_t state, repeat, padding2, padding3;
        int32_t scancode, sym;
        uint16_t mod;
        uint32_t unused;
    } key;
    struct {
        uint32_t type, timestamp, windowID, which;
        uint8_t button, state, clicks, padding;
        int32_t x, y;
    } button;
    struct {
        uint32_t type, timestamp, windowID;
        char text[32];
    } text;
    struct {
        uint32_t type, timestamp, windowID, which;
        int32_t x, y;
        uint32_t direction;
    } wheel;
    struct {
        uint32_t type, timestamp, windowID, which, state;
        int32_t x, y, xrel, yrel;
    } motion;
    struct {
        uint32_t type, timestamp, windowID;
        uint8_t event, padding1, padding2, padding3;
        int32_t data1, data2;
    } window;
    uint8_t padding[56];
} SDL_Event;

int SDL_Init(uint32_t flags);
int SDL_SetHint(const char *name, const char *value);
void SDL_Quit(void);
SDL_Window *SDL_CreateWindow(const char *title, int x, int y, int w, int h, uint32_t flags);
typedef struct SDL_RWops SDL_RWops;
SDL_RWops *SDL_RWFromFile(const char *file, const char *mode);
SDL_Surface *SDL_LoadBMP_RW(SDL_RWops *src, int freesrc);
void SDL_SetWindowIcon(SDL_Window *win, SDL_Surface *icon);
SDL_Renderer *SDL_CreateRenderer(SDL_Window *win, int index, uint32_t flags);
SDL_Texture *SDL_CreateTexture(SDL_Renderer *r, uint32_t format, int access, int w, int h);
SDL_Texture *SDL_CreateTextureFromSurface(SDL_Renderer *r, SDL_Surface *s);
void SDL_FreeSurface(SDL_Surface *s);
int SDL_UpdateTexture(SDL_Texture *t, const SDL_Rect *rect, const void *pixels, int pitch);
int SDL_RenderClear(SDL_Renderer *r);
int SDL_RenderFillRect(SDL_Renderer *r, const SDL_Rect *rect);
int SDL_RenderDrawRect(SDL_Renderer *r, const SDL_Rect *rect);
int SDL_RenderCopy(SDL_Renderer *r, SDL_Texture *t, const SDL_Rect *src, const SDL_Rect *dst);
void SDL_RenderPresent(SDL_Renderer *r);
int SDL_SetRenderDrawColor(SDL_Renderer *r, uint8_t red, uint8_t green, uint8_t blue, uint8_t alpha);
int SDL_RenderReadPixels(SDL_Renderer *r, const SDL_Rect *rect, uint32_t format, void *pixels, int pitch);
int SDL_RenderSetClipRect(SDL_Renderer *r, const SDL_Rect *rect);
int SDL_SetWindowFullscreen(SDL_Window *w, uint32_t flags);
void SDL_MaximizeWindow(SDL_Window *w);
void SDL_RestoreWindow(SDL_Window *w);
void SDL_SetWindowSize(SDL_Window *w, int width, int height);
void SDL_SetWindowPosition(SDL_Window *w, int x, int y);
void SDL_GetWindowPosition(SDL_Window *w, int *x, int *y);
SDL_Cursor *SDL_CreateSystemCursor(int id);
void SDL_SetCursor(SDL_Cursor *cursor);
void SDL_FreeCursor(SDL_Cursor *cursor);
int SDL_GetRendererOutputSize(SDL_Renderer *r, int *w, int *h);
uint32_t SDL_GetWindowFlags(SDL_Window *w);
void SDL_GetWindowSize(SDL_Window *w, int *width, int *height);
int SDL_PollEvent(SDL_Event *e);
void SDL_StartTextInput(void);
void SDL_StopTextInput(void);
void SDL_Delay(uint32_t ms);
void SDL_DestroyTexture(SDL_Texture *t);
void SDL_DestroyRenderer(SDL_Renderer *r);
void SDL_DestroyWindow(SDL_Window *w);
const char *SDL_GetCurrentVideoDriver(void);
typedef struct SDL_DisplayMode {
    uint32_t format;
    int w, h, refresh_rate;
    void *driverdata;
} SDL_DisplayMode;
int SDL_GetCurrentDisplayMode(int displayIndex, SDL_DisplayMode *mode);
int SDL_GetDesktopDisplayMode(int displayIndex, SDL_DisplayMode *mode);
int SDL_GetNumDisplayModes(int displayIndex);
int SDL_GetDisplayMode(int displayIndex, int modeIndex, SDL_DisplayMode *mode);
]]

-- 运行期挑 soname：发行版常只装 libSDL2-2.0.so.0，没有 -dev 的 libSDL2.so
local function dlopen_any(names)
    local errs = {}
    for _, n in ipairs(names) do
        local ok, h = pcall(ffi.load, n)
        if ok then return h end
        errs[#errs + 1] = n .. ": " .. tostring(h)
    end
    error("加载 SDL2 失败\n  " .. table.concat(errs, "\n  "))
end
local lib = dlopen_any{ "libSDL2-2.0.so.0", "SDL2-2.0", "SDL2" }

local M = {}
M.INIT_VIDEO = 0x20
M.WINDOWPOS_CENTERED = 0x2FFF0000
M.WINDOW_SHOWN = 0x4
M.WINDOW_RESIZABLE = 0x20
M.WINDOWEVENT = 0x200
M.WINDOWEVENT_SIZE_CHANGED = 6
M.WINDOWEVENT_MAXIMIZED = 8
M.WINDOWEVENT_RESTORED = 9
M.WINDOW_MAXIMIZED = 0x80
M.RENDERER_ACCELERATED = 0x2
M.RENDERER_SOFTWARE = 0x1
M.TEXTUREACCESS_STREAMING = 1
M.PIXELFORMAT_ABGR8888 = 376840196
M.WINDOW_FULLSCREEN_DESKTOP = 0x1001

M.SYSTEM_CURSOR_ARROW = 0
M.SYSTEM_CURSOR_HAND = 11

M.QUIT = 0x100
M.KEYDOWN = 0x300
M.TEXTINPUT = 0x303
M.MOUSEBUTTONDOWN = 0x401
M.MOUSEBUTTONUP = 0x402
M.MOUSEMOTION = 0x400
M.MOUSEWHEEL = 0x403

M.SDLK_ESCAPE = 27
M.SDLK_LEFT = 0x40000050
M.SDLK_RIGHT = 0x4000004F
M.SDLK_PAGEUP = 0x4000004B
M.SDLK_PAGEDOWN = 0x4000004E
M.SDLK_HOME = 0x4000004A
M.SDLK_END = 0x4000004D
M.SDLK_F10 = 0x40000043
M.SDLK_F11 = 0x40000044
M.SDLK_F12 = 0x40000045
M.SDLK_RETURN = 13
M.SDLK_UP = 0x40000052
M.SDLK_DOWN = 0x40000051
M.SDLK_T = 116
M.SDLK_A = 97
M.SDLK_B = 98
M.SDLK_S = 115
M.SDLK_C = 99
M.SDLK_E = 101
M.SDLK_PLUS = 43
M.SDLK_MINUS = 45
M.SDLK_0 = 48
M.SDLK_EQUALS = 61
M.SDLK_KP_PLUS = 0x40000057
M.SDLK_KP_MINUS = 0x40000056
M.SDLK_DELETE = 127
M.SDLK_BACKSPACE = 8
M.SDLK_SLASH = 47
M.SDLK_F = 102
M.SDLK_Q = 113
M.SDLK_O = 111

function M.init()
    return lib.SDL_Init(M.INIT_VIDEO) == 0
end

function M.set_hint(name, value)
    return lib.SDL_SetHint(name, value) ~= 0
end

function M.quit()
    lib.SDL_Quit()
end

function M.create_window(title, w, h)
    return lib.SDL_CreateWindow(title, M.WINDOWPOS_CENTERED, M.WINDOWPOS_CENTERED,
        w, h, M.WINDOW_SHOWN + M.WINDOW_RESIZABLE)
end

function M.load_bmp(path)
    local rw = lib.SDL_RWFromFile(path, "rb")
    if rw == nil then return nil end
    return lib.SDL_LoadBMP_RW(rw, 1)
end

function M.set_window_icon(win, icon)
    lib.SDL_SetWindowIcon(win, icon)
end

function M.create_renderer(win)
    local r = lib.SDL_CreateRenderer(win, -1, M.RENDERER_ACCELERATED)
    if r == nil then
        r = lib.SDL_CreateRenderer(win, -1, M.RENDERER_SOFTWARE)
    end
    return r
end

function M.create_texture(ren, w, h)
    return lib.SDL_CreateTexture(ren, M.PIXELFORMAT_ABGR8888,
        M.TEXTUREACCESS_STREAMING, w, h)
end

function M.create_texture_from_surface(ren, surf)
    return lib.SDL_CreateTextureFromSurface(ren, surf)
end

function M.free_surface(surf)
    lib.SDL_FreeSurface(surf)
end

function M.update_texture(tex, pixels, pitch)
    return lib.SDL_UpdateTexture(tex, nil, pixels, pitch)
end

function M.set_draw_color(ren, red, green, blue, alpha)
    return lib.SDL_SetRenderDrawColor(ren, red, green, blue, alpha)
end

function M.render_clear(ren)
    return lib.SDL_RenderClear(ren)
end

function M.render_fill_rect(ren, rect)
    return lib.SDL_RenderFillRect(ren, rect)
end

function M.render_draw_rect(ren, rect)
    return lib.SDL_RenderDrawRect(ren, rect)
end

function M.render_copy(ren, tex, src, dst)
    return lib.SDL_RenderCopy(ren, tex, src, dst)
end

function M.render_present(ren)
    lib.SDL_RenderPresent(ren)
end

function M.set_clip_rect(ren, rect)
    lib.SDL_RenderSetClipRect(ren, rect)
end

function M.set_window_fullscreen(win, on)
    return lib.SDL_SetWindowFullscreen(win, on and M.WINDOW_FULLSCREEN_DESKTOP or 0) == 0
end

function M.set_window_size(win, w, h)
    lib.SDL_SetWindowSize(win, w, h)
end

function M.set_window_position(win, x, y)
    lib.SDL_SetWindowPosition(win, x, y)
end

function M.get_window_position(win)
    local x = ffi.new("int[1]")
    local y = ffi.new("int[1]")
    lib.SDL_GetWindowPosition(win, x, y)
    return tonumber(x[0]), tonumber(y[0])
end

function M.maximize_window(win)
    lib.SDL_MaximizeWindow(win)
end

function M.create_system_cursor(id)
    return lib.SDL_CreateSystemCursor(id)
end

function M.set_cursor(cursor)
    lib.SDL_SetCursor(cursor)
end

function M.free_cursor(cursor)
    if cursor ~= nil then lib.SDL_FreeCursor(cursor) end
end

function M.restore_window(win)
    lib.SDL_RestoreWindow(win)
end

function M.get_window_size(win)
    local w = ffi.new("int[1]")
    local h = ffi.new("int[1]")
    lib.SDL_GetWindowSize(win, w, h)
    return tonumber(w[0]), tonumber(h[0])
end

function M.get_current_video_driver()
    local p = lib.SDL_GetCurrentVideoDriver()
    if p == nil then return nil end
    return ffi.string(p)
end

local function mode_of(fn)
    local m = ffi.new("SDL_DisplayMode")
    if fn(0, m) ~= 0 then return nil, nil end
    return tonumber(m.w), tonumber(m.h)
end

function M.get_current_display_mode()
    return mode_of(lib.SDL_GetCurrentDisplayMode)
end

function M.get_desktop_display_mode()
    return mode_of(lib.SDL_GetDesktopDisplayMode)
end

-- kmsdrm 下建窗前 get_current_display_mode 还是初始化默认值（常见 1080p），
-- 用它建窗会让 SDL 拿 1080p 的 fb 去配首选模式，内核回 -ENOSPC。
--
-- 但**不能取索引 0**：内核 cmdline 的 `video=HDMI-A-1:1920x1080@60e` 会把用户
-- 模式插到表头，索引 0 就是 1080p —— 1440p 屏上阅读器只能跑 1080p，而桌面按面积
-- 挑是 1440p，两边不一致（125 实测就是这个）。跟 desktop/config.lua 同一套规则：
-- 全表按面积挑最大，上限 READER_MAX_W/H（默认 2560x1440，4K 屏也不让阅读器跑 4K，
-- 纯 CPU 排版 4K 只会更卡）。
function M.get_preferred_display_mode()
    local n = tonumber(lib.SDL_GetNumDisplayModes(0)) or 0
    if n <= 0 then return nil, nil end
    local cap_w = tonumber(os.getenv("READER_MAX_W") or "") or 2560
    local cap_h = tonumber(os.getenv("READER_MAX_H") or "") or 1440
    local bw, bh, m = nil, nil, ffi.new("SDL_DisplayMode")
    for i = 0, n - 1 do
        if lib.SDL_GetDisplayMode(0, i, m) == 0 then
            local w, h = tonumber(m.w), tonumber(m.h)
            -- 隔行（refresh_rate 带 i 的标志位）与超出上限的不要
            if w > 0 and h > 0 and w <= cap_w and h <= cap_h
                and (not bw or w * h > bw * bh) then
                bw, bh = w, h
            end
        end
    end
    if not bw then return nil, nil end
    return bw, bh
end

function M.get_window_flags(win)
    return tonumber(lib.SDL_GetWindowFlags(win)) or 0
end

function M.get_renderer_output_size(ren)
    local w = ffi.new("int[1]")
    local h = ffi.new("int[1]")
    if lib.SDL_GetRendererOutputSize(ren, w, h) ~= 0 then return nil, nil end
    return tonumber(w[0]), tonumber(h[0])
end

function M.poll_event(ev)
    return lib.SDL_PollEvent(ev)
end

function M.start_text_input()
    lib.SDL_StartTextInput()
end

function M.stop_text_input()
    lib.SDL_StopTextInput()
end

function M.delay(ms)
    lib.SDL_Delay(ms)
end

function M.destroy_texture(tex)
    lib.SDL_DestroyTexture(tex)
end

function M.destroy_renderer(ren)
    lib.SDL_DestroyRenderer(ren)
end

function M.destroy_window(win)
    lib.SDL_DestroyWindow(win)
end

function M.capture_rect(ren, x, y, w, h, path, rd)
    local buf = ffi.new("uint8_t[?]", w * h * 4)
    local rect = ffi.new("SDL_Rect", { x = x, y = y, w = w, h = h })
    local rc = lib.SDL_RenderReadPixels(ren, rect, M.PIXELFORMAT_ABGR8888,
        buf, w * 4)
    if rc ~= 0 then return false end
    return rd.save_png(path, w, h, buf) == 0
end

function M.capture(ren, w, h, path, rd)
    local buf = ffi.new("uint8_t[?]", w * h * 4)
    local rc = lib.SDL_RenderReadPixels(ren, nil, M.PIXELFORMAT_ABGR8888, buf, w * 4)
    if rc ~= 0 then return false end
    return rd.save_png(path, w, h, buf) == 0
end

return M
