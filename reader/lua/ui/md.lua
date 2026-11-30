-- Markdown 排版：把 md 文件排成「行」数组（每行若干带样式的片段），
-- 供 ui/render.lua 逐片渲染成贴图、ui/content.lua 逐行绘制。
-- 只做只读渲染，不支持编辑与内嵌 HTML。
local M = {}

local function floor(x) return math.floor(x + 0.5) end

local function trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end

-- 行内解析：粗体 / 斜体 / 行内代码 / 链接 / 删除线 → 片段表
-- 返回 { {text=, bold=, italic=, code=, strike=}, ... }
function M.inline(text)
    local segs = {}
    local function push(t, st)
        if t == "" then return end
        segs[#segs + 1] = { text = t, bold = st.bold, italic = st.italic,
            code = st.code, strike = st.strike }
    end
    local i, n = 1, #text
    local buf = ""
    local st = {}
    local function flush()
        push(buf, st)
        buf = ""
    end
    while i <= n do
        local c = text:sub(i, i)
        if c == "\\" and i < n then
            buf = buf .. text:sub(i + 1, i + 1)
            i = i + 2
        elseif c == "`" then
            local j = text:find("`", i + 1, true)
            if j then
                flush()
                local inner = text:sub(i + 1, j - 1)
                local s2 = { bold = st.bold, italic = st.italic, code = true, strike = st.strike }
                push(inner, s2)
                i = j + 1
            else
                buf = buf .. c
                i = i + 1
            end
        elseif text:sub(i, i + 1) == "**" or text:sub(i, i + 1) == "__" then
            flush()
            st = { bold = not st.bold, italic = st.italic, code = st.code, strike = st.strike }
            i = i + 2
        elseif c == "*" or c == "_" then
            flush()
            st = { bold = st.bold, italic = not st.italic, code = st.code, strike = st.strike }
            i = i + 1
        elseif text:sub(i, i + 1) == "~~" then
            flush()
            st = { bold = st.bold, italic = st.italic, code = st.code, strike = not st.strike }
            i = i + 2
        elseif c == "[" then
            local close = text:find("]", i + 1, true)
            if close and text:sub(close + 1, close + 1) == "(" then
                local rp = text:find(")", close + 2, true)
                if rp then
                    buf = buf .. text:sub(i + 1, close - 1)
                    i = rp + 1
                else
                    buf = buf .. c
                    i = i + 1
                end
            else
                buf = buf .. c
                i = i + 1
            end
        elseif c == "<" then
            -- 简单 HTML 标签直接丢掉，保留内容
            local gt = text:find(">", i + 1, true)
            local tag = gt and text:sub(i + 1, gt - 1) or ""
            if gt and tag:match("^/?[%w!][%w%-%s=:\"'#%./]*$") then
                i = gt + 1
            else
                buf = buf .. c
                i = i + 1
            end
        else
            buf = buf .. c
            i = i + 1
        end
    end
    flush()
    if #segs == 0 then segs[1] = { text = "" } end
    return segs
end

-- 语法块识别：返回 kind, payload
local function classify(line)
    if line:match("^%s*$") then return "blank" end
    local fence = line:match("^%s*(```+)")
    if fence then return "fence", #fence end
    local h, rest = line:match("^%s*(#+)%s+(.*)$")
    if h then return "h", #h, trim(rest) end
    if line:match("^%s*([%-%*_])%s*%1%s*%1[%s%-%*_]*$") then return "hr" end
    local q = line:match("^%s*>%s?(.*)$")
    if q then return "quote", q end
    local li, lrest = line:match("^%s*([%-%*%+]%s+)(.*)$")
    if li then return "li", li, lrest end
    local ol, orest = line:match("^%s*(%d+[%.%)]%s+)(.*)$")
    if ol then return "li", ol, orest end
    if line:match("^%s*|.*|%s*$") then return "table", line end
    return "p", line
end

function M.paginate(path, o)
    local f, err = io.open(path, "rb")
    if not f then return nil, nil, nil, tostring(err) end
    local ttf = o.ttf
    local base = o.font_size
    local line_factor = o.line_factor or 1.5
    local margin = o.margin or 32
    local maxw = o.width - 2 * margin
    local top, bottom = o.top or 96, o.bottom or 80
    local avail_h = o.height - top - bottom - 8

    local size_of = {
        h1 = floor(base * 1.72), h2 = floor(base * 1.42), h3 = floor(base * 1.2),
        h4 = floor(base * 1.08), body = base, code = floor(base * 0.92),
    }
    local font_cache = {}
    local function font_for(bold, szkey)
        local sz = size_of[szkey] or base
        local key = (bold and "b" or "r") .. sz
        local fo = font_cache[key]
        if not fo then
            fo = ttf.open(bold and (o.font_bold or o.font_regular) or o.font_regular, sz)
            font_cache[key] = fo
        end
        return fo, sz, key
    end
    -- 单字宽度按 (粗体/字号) 缓存，key 由 font_for 给，避免每字 tostring(fnt)。
    -- TTF_SizeUTF8 首次遇到某字形要 200us（之后 10us），全文 2400 个不同字
    -- 只需各量一次；段落宽度改由逐字累加得到，不再整段重量，41 页文档
    -- 排版从 3.44s 降到 0.7s 左右。累加值比整段实测略大（逐字取整），
    -- 只会让行尾更保守，不会顶出右边距。
    local wtab, htab = {}, {}
    local function char_w(key, fnt, ch)
        local c = wtab[key]
        if not c then c = {}; wtab[key] = c; htab[key] = 0 end
        local w = c[ch]
        if not w then
            local h
            w, h = ttf.size(fnt, ch)
            c[ch] = w
            if h > htab[key] then htab[key] = h end
        end
        return w
    end

    local pages = { { rows = {} } }
    local used = 0
    local heads = {}
    local page_i = 1
    local function cur() return pages[page_i] end
    local function newpage()
        page_i = page_i + 1
        pages[page_i] = { rows = {} }
        used = 0
    end
    local function push_row(row)
        local h = row.h
        if used + h > avail_h and used > 0 then newpage() end
        local p = cur()
        row.y = used
        p.rows[#p.rows + 1] = row
        used = used + h
    end

    -- 一行文字片段排版（自动换行）
    local function layout_text(segs, opt)
        opt = opt or {}
        local lh_mul = opt.line_mul or line_factor
        local indent = opt.indent or 0
        local szkey = opt.size or "body"
        local force_bold = opt.bold
        local avail = maxw - indent
        local cur_segs, cur_w = {}, 0
        local rows = {}
        local function close_row()
            local maxh = 0
            for _, s in ipairs(cur_segs) do maxh = math.max(maxh, s.h) end
            rows[#rows + 1] = { segs = cur_segs, h = floor(maxh * lh_mul), indent = indent,
                fence = opt.fence }
            cur_segs, cur_w = {}, 0
        end
        local function emit(txt, fnt, st, ww, hh)
            -- hh 取自 htab，而 htab 要等第一次量字才填；该字号第一段就拿到 0，
            -- 行高为 0 会让整页行 y 重叠（标题叠正文、段落两行叠一行）。
            if not ww or not hh or hh == 0 then
                local tw, th = ttf.size(fnt, txt)
                ww = ww or tw
                hh = th
            end
            cur_segs[#cur_segs + 1] = { text = txt, bold = force_bold or st.bold,
                italic = st.italic, code = st.code, strike = st.strike,
                font = fnt, w = ww, h = hh or 0 }
            cur_w = cur_w + ww
        end
        for _, s in ipairs(segs) do
            local fnt, sz, fkey = font_for(force_bold or s.bold, szkey)
            local fh = htab[fkey] or 0
            local text = s.text
            local buf, buf_w = "", 0
            for ch in (o.utf8_chars or function(x) return x:gmatch("[%z\1-\127\194-\244][\128-\191]*") end)(text) do
                local w = char_w(fkey, fnt, ch)
                if cur_w + buf_w + w > avail and (buf ~= "" or #cur_segs > 0) then
                    if buf ~= "" then emit(buf, fnt, s, buf_w, fh) end
                    close_row()
                    -- 换行后这一字单独重开一行；早先写成 buf = cand，
                    -- 把放不下的那个字也带进新行，会一路顶出右边距
                    buf, buf_w = ch, w
                else
                    buf = buf .. ch
                    buf_w = buf_w + w
                end
            end
            if buf ~= "" then
                -- 末段同样要判溢出：最后一个字没走过上面的候选比较，
                -- 不判就会整行顶出右边距（长行叠字处实测 3~30px）
                -- 用累加宽度判即可，实测宽度由 emit 内部量一次
                if cur_w + buf_w > avail and #cur_segs > 0 then close_row() end
                emit(buf, fnt, s, buf_w, fh)
            end
        end
        if #cur_segs > 0 then
            close_row()
        elseif #rows == 0 then
            -- 空片段（例如解析失败的块）也要占一行高，否则 h=0 的行会叠在一起
            rows[1] = { segs = {}, h = floor(base * lh_mul), indent = indent }
        end
        for _, r in ipairs(rows) do push_row(r) end
        return rows
    end
    local function blank(h)
        push_row({ segs = {}, h = h or floor(base * 0.6) })
    end

    local in_fence = false
    local fence_buf = {}
    local para_buf = {}
    local tbl_buf = {}
    local line_no = 0
    local function flush_para()
        if #para_buf == 0 then return end
        local text = table.concat(para_buf, " ")
        para_buf = {}
        layout_text(M.inline(text), { indent = 0 })
        blank(floor(base * 0.35))
    end

    local uchars = o.utf8_chars or function(x)
        return x:gmatch("[%z\1-\127\194-\244][\128-\191]*")
    end

    -- 单元格内按列宽折行，保留粗体/代码等片段属性
    local function wrap_cell(segs, lim, force_bold)
        local lines, cur, curw = {}, {}, 0
        local function push()
            lines[#lines + 1] = { segs = cur, w = curw }
            cur, curw = {}, 0
        end
        for _, s in ipairs(segs) do
            local fnt, _, fkey = font_for(force_bold or s.bold, "body")
            local fh = htab[fkey]
            if not fh or fh == 0 then
                local _, hh = ttf.size(fnt, "国")
                fh = hh
                htab[fkey] = hh
            end
            local buf, bw = "", 0
            local function add()
                cur[#cur + 1] = { text = buf, bold = force_bold or s.bold, code = s.code,
                    italic = s.italic, strike = s.strike, font = fnt, w = bw, h = fh }
                curw = curw + bw
                buf, bw = "", 0
            end
            for ch in uchars(s.text) do
                local w = char_w(fkey, fnt, ch)
                if curw + bw + w > lim and (buf ~= "" or #cur > 0) then
                    add()
                    push()
                end
                buf, bw = buf .. ch, bw + w
            end
            if buf ~= "" then add() end
        end
        if #cur > 0 or #lines == 0 then push() end
        return lines
    end

    -- 表格：按列实测宽度排版（超宽等比压缩后在单元格内折行），
    -- 表头加粗 + 表头下细线，首列左对齐、数值列按分隔行里的 :--- 对齐
    local function flush_table()
        local raw = tbl_buf
        tbl_buf = {}
        if #raw == 0 then return end
        flush_para()
        local rcells, aligns = {}, {}
        for _, line in ipairs(raw) do
            local body = trim(line):gsub("^|", ""):gsub("|$", "")
            local cells, issep = {}, true
            for cell in (body .. "|"):gmatch("([^|]*)|") do
                cell = trim(cell)
                if not cell:match("^:?%-+:?$") and cell ~= "" then issep = false end
                cells[#cells + 1] = cell
            end
            if issep then
                for i, c in ipairs(cells) do
                    if c:match("^:.*:$") then aligns[i] = "c"
                    elseif c:match(":$") then aligns[i] = "r" end
                end
            else
                rcells[#rcells + 1] = cells
            end
        end
        if #rcells == 0 then return end
        local ncol = 0
        for _, cs in ipairs(rcells) do ncol = math.max(ncol, #cs) end
        if ncol == 0 then return end
        local pad = floor(base * 0.42)
        local segs_of, colw = {}, {}
        for r, cs in ipairs(rcells) do
            local head = (r == 1)
            segs_of[r] = {}
            for c = 1, ncol do
                local sg = M.inline(cs[c] or "")
                segs_of[r][c] = sg
                local w = 0
                for _, s in ipairs(sg) do
                    local fnt, _, fkey = font_for(head or s.bold, "body")
                    for ch in uchars(s.text) do w = w + char_w(fkey, fnt, ch) end
                end
                if not colw[c] or w > colw[c] then colw[c] = w end
            end
        end
        local total = 0
        for c = 1, ncol do total = total + (colw[c] or 0) + 2 * pad end
        if total > maxw and total > 0 then
            local k = maxw / total
            for c = 1, ncol do
                colw[c] = math.max(floor(base * 1.5), floor((colw[c] or 0) * k))
            end
        end
        blank(floor(base * 0.25))
        for r, _ in ipairs(rcells) do
            local head = (r == 1)
            local cell_lines, nline = {}, 1
            for c = 1, ncol do
                cell_lines[c] = wrap_cell(segs_of[r][c], colw[c], head)
                nline = math.max(nline, #cell_lines[c])
            end
            for li = 1, nline do
                local segs, dx, rowh = {}, 0, 0
                for c = 1, ncol do
                    local ln = cell_lines[c][li]
                    if ln then
                        local off = dx
                        if aligns[c] == "c" then
                            off = dx + math.max(0, floor((colw[c] - ln.w) / 2))
                        elseif aligns[c] == "r" then
                            off = dx + math.max(0, colw[c] - ln.w)
                        end
                        for _, s in ipairs(ln.segs) do
                            segs[#segs + 1] = { text = s.text, bold = s.bold, code = s.code,
                                italic = s.italic, strike = s.strike, font = s.font,
                                w = s.w, h = s.h, dx = off }
                            off = off + (s.w or 0)
                            if (s.h or 0) > rowh then rowh = s.h end
                        end
                    end
                    dx = dx + colw[c] + 2 * pad
                end
                if #segs == 0 then rowh = base end
                push_row({ segs = segs, h = floor(rowh * 1.3), indent = 0 })
            end
            if head then
                push_row({ segs = {}, h = floor(base * 0.22), rule = true,
                    rule_w = math.min(total, maxw) })
            end
        end
        blank(floor(base * 0.45))
    end

    for line in f:lines() do
        line = line:gsub("\r$", "")
        line_no = line_no + 1
        if line_no == 1 then line = line:gsub("^\239\187\191", "") end
        if in_fence then
            if line:match("^%s*```+%s*$") then
                in_fence = false
                for _, l in ipairs(fence_buf) do
                    layout_text({ { text = l ~= "" and l or " ", code = true } },
                        { size = "code", indent = floor(base * 0.8), line_mul = 1.25,
                          fence = true })
                end
                fence_buf = {}
                blank(floor(base * 0.4))
            else
                fence_buf[#fence_buf + 1] = (line:gsub("\t", "    "))
            end
        else
            local kind, a, b = classify(line)
            if kind ~= "table" and #tbl_buf > 0 then flush_table() end
            if kind == "fence" then
                flush_para()
                in_fence = true
            elseif kind == "h" then
                flush_para()
                local lvl = math.min(4, a)
                local szkey = "h" .. lvl
                local fnt, sz = font_for(true, szkey)
                local txt = b
                blank(floor(base * (lvl == 1 and 0.5 or 0.3)))
                layout_text({ { text = txt, bold = true } }, { size = szkey, line_mul = 1.3 })
                heads[#heads + 1] = { title = txt, level = lvl, page = page_i - 1 }
                if lvl == 1 then
                    push_row({ segs = {}, h = floor(base * 0.25), rule = true })
                end
                blank(floor(base * (lvl == 1 and 0.4 or 0.25)))
            elseif kind == "hr" then
                flush_para()
                blank(floor(base * 0.3))
                push_row({ segs = {}, h = floor(base * 0.2), rule = true })
                blank(floor(base * 0.35))
            elseif kind == "quote" then
                flush_para()
                layout_text(M.inline(a), { indent = floor(base * 1.2), quote = true })
            elseif kind == "li" then
                flush_para()
                local mark = trim(a)
                local bullet = mark:match("^%d") and (mark:gsub("%s+$", "")) or "·"
                local segs = M.inline(b or "")
                local rws = layout_text(segs, { indent = floor(base * 1.6) })
                if rws[1] then
                    rws[1].bullet = bullet
                    rws[1].bullet_w = ttf.size(font_for(false, "body"), mark)
                end
            elseif kind == "table" then
                tbl_buf[#tbl_buf + 1] = line
            elseif kind == "blank" then
                flush_para()
            else
                para_buf[#para_buf + 1] = trim(line)
            end
        end
    end
    if in_fence then
        for _, l in ipairs(fence_buf) do
            layout_text({ { text = l ~= "" and l or " ", code = true } },
                { size = "code", indent = floor(base * 0.8), line_mul = 1.25,
                  fence = true })
        end
    end
    if #tbl_buf > 0 then flush_table() end
    flush_para()
    f:close()

    for k in pairs(font_cache) do font_cache[k] = nil end
    if #pages == 1 and #pages[1].rows == 0 then
        pages[1].rows[1] = { segs = {}, h = base }
    end
    return pages, #pages, heads
end

return M
