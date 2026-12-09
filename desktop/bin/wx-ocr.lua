-- wx-ocr.lua — 盒上 OCR（PP-OCRv4 det+rec，ONNX Runtime C API）
--
-- 复用 lite 本机那套：源码 ~/.local/share/lite/helper/ocrsrc/ocr_simple.c
-- （aarch64-linux-gnu-gcc 交叉编译成 libocr_simple.so），ABI 不变：
--   ocr_simple_create(det, rec, dict) -> h
--   ocr_simple_run(h, image_path)     -> char* JSON [{x,y,w,h,text}]
--   ocr_simple_free(p) / ocr_simple_destroy(h)
--
-- 用法：
--   local o = require("wx-ocr")
--   local boxes = o.boxes("/tmp/a.png")        -- 全部文字块（屏幕坐标）
--   local line  = o.line("/tmp/a.png", "File") -- 第一个包含该子串的文字块
--
-- 环境变量：WX_OCR_LIB（lib 目录，默认 <本文件>/../lib）、WX_OCR_MODELS（默认 ../models）

local ffi = require("ffi")

ffi.cdef [[
typedef struct ocr_simple_t ocr_simple_t;
ocr_simple_t *ocr_simple_create(const char *det, const char *rec, const char *dict);
char         *ocr_simple_run(ocr_simple_t *h, const char *image_path);
void          ocr_simple_free(char *s);
void          ocr_simple_destroy(ocr_simple_t *h);
]]

local M = {}

local function here()
  local src = debug.getinfo(1, "S").source
  if src:sub(1, 1) == "@" then src = src:sub(2) end
  return src:match("^(.*)/[^/]*$") or "."
end

local DIR = here()
local LIBDIR = os.getenv("WX_OCR_LIB") or (DIR .. "/../lib")
local MODELS = os.getenv("WX_OCR_MODELS") or (DIR .. "/../models")

local lib, load_err
local function load()
  if lib ~= nil or load_err then return lib end
  local ok, h = pcall(ffi.load, LIBDIR .. "/libocr_simple.so")
  if ok then lib = h else load_err = tostring(h) end
  return lib
end

local handle
local function get()
  if handle then return handle end
  local l = load()
  if not l then return nil end
  handle = l.ocr_simple_create(MODELS .. "/ch_PP-OCRv4_det_infer.onnx",
                               MODELS .. "/ch_PP-OCRv4_rec_infer.onnx",
                               MODELS .. "/ppocr_keys_v1.txt")
  if handle == nil then
    load_err = "ocr_simple_create 失败（模型路径/ORT 不对？）"
  end
  return handle
end

function M.available()
  return get() ~= nil
end

function M.error()
  return load_err
end

-- JSON 转义还原：\uXXXX 也要认（中文走这条）
local function unescape(s)
  s = s:gsub("\\u(%x%x%x%x)", function(h)
    local cp = tonumber(h, 16)
    if cp < 0x80 then return string.char(cp) end
    -- 只处理 BMP 内常用范围，微信正文够用
    return string.char(0xE0 + math.floor(cp / 4096),
                       0x80 + (math.floor(cp / 64) % 64),
                       0x80 + (cp % 64))
  end)
  return (s:gsub("\\(.)", function(c)
    if c == "n" then return "\n" elseif c == "t" then return "\t" end
    return c
  end))
end

-- [{ x, y, w, h, text }]，按 y 再 x 排序
function M.boxes(path)
  local h = get()
  if not h then return nil, load_err end
  local p = lib.ocr_simple_run(h, path)
  if p == nil then return nil, "ocr_simple_run 返回空" end
  local json = ffi.string(p)
  lib.ocr_simple_free(p)
  local out = {}
  for x, y, w, hh, t in json:gmatch(
      '{"x":(%-?%d+),"y":(%-?%d+),"w":(%-?%d+),"h":(%-?%d+),"text":"(.-)"}') do
    out[#out + 1] = { x = tonumber(x), y = tonumber(y), w = tonumber(w),
                      h = tonumber(hh), text = unescape(t) }
  end
  table.sort(out, function(a, b)
    if math.abs(a.y - b.y) > 12 then return a.y < b.y end
    return a.x < b.x
  end)
  return out
end

-- 全部文字，一行一条（按 y 距离聚合）
function M.text(path)
  local bs, err = M.boxes(path)
  if not bs then return nil, err end
  local lines, cy = {}, nil
  for _, b in ipairs(bs) do
    if cy and math.abs(b.y - cy) <= b.h / 2 then
      local i = #lines
      lines[i] = lines[i] .. " " .. b.text
    else
      lines[#lines + 1] = b.text
      cy = b.y
    end
  end
  return table.concat(lines, "\n")
end

-- 第一个包含 pat 的块（pat 按明文子串比较；给了 plain=false 就当 Lua pattern）
function M.find(path, pat, plain)
  local bs, err = M.boxes(path)
  if not bs then return nil, err end
  for _, b in ipairs(bs) do
    local hit = plain == false and b.text:find(pat) or b.text:find(pat, 1, true)
    if hit then return b end
  end
  return nil
end

-- 块中心点
function M.center(b)
  return b.x + math.floor(b.w / 2), b.y + math.floor(b.h / 2)
end

if arg and arg[0] and arg[0]:find("wx%-ocr") then
  local path = arg[1]
  if not path then
    io.stderr:write("用法: wx-ocr.lua <图片> [关键词]\n")
    os.exit(1)
  end
  if not M.available() then
    io.stderr:write("OCR 不可用: " .. tostring(M.error()) .. "\n")
    os.exit(2)
  end
  if arg[2] then
    local b, err = M.find(path, arg[2])
    if not b then print("没找到: " .. tostring(err or arg[2])) os.exit(3) end
    print(string.format("%d %d %d %d\t%s", b.x, b.y, b.w, b.h, b.text))
  else
    local t = M.text(path)
    print(t or "")
  end
end

return M
