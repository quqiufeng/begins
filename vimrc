set nocompatible

" leader 必须最先定义，否则后面写的 <leader>x 全按默认反斜杠展开
let mapleader=","

" ========== 插件：Vim 9 原生包机制（pack/*/start，无插件管理器） ==========
" 插件实体直接放在 ~/.vim/pack/vendor/start/<name>/
" 加插件: cd ~/.vim/pack/vendor/start && git clone https://github.com/user/repo
" 更新:   这些目录是解压进来的、不是 git 仓库，git pull 用不了；
"         到上游重新下载覆盖，或者删了重新解压。
" 删除:   rm -rf ~/.vim/pack/vendor/start/<name>
" 插件在 vimrc 之后由 Vim 自动加载，所以下面的 let g: 设置会先就位
"
" 前置要求：UltiSnips 需要 +python3，Debian 的 vim-basic 没有（会弹
" "Python 3 is not available; UltiSnips is disabled" 满屏红字）。
" 装 vim-nox，它是 alternatives 里 priority 40 的 vim：
"   apt-get install -y vim-nox && update-alternatives --set vim /usr/bin/vim.nox
"   vim --version | tr ' ' '\n' | grep python3   →  +python3
filetype plugin indent on

" ========== 主题 ==========
syntax enable
" oceandeep 自身是暗色，不去设 background
silent! colorscheme oceandeep

" ========== 界面 ==========
set nu
set relativenumber
set showmatch
set cmdheight=2
set laststatus=2
" 自己写一条：fzf.vim/taglist 都往这里面塞内容，powerline/fugitive 那种
" 靠 %{...} 拼的才需要额外插件，这里不引
set statusline=%<%f%h%m%r%=\ %{&fenc!=''?&fenc:&enc}\ \ %{&ff}\ \ %l:%c\ \ %p%%
" 只跑终端 vim，不装 gvim：guioptions/guifont 那套一概不要

" ========== 缩进 ==========
set expandtab
set shiftwidth=4
set tabstop=4
set softtabstop=4
set lbr
set tw=0
set ai
set si
" cindent 只在 C 系生效，避免破坏 python/yaml/markdown 缩进
autocmd FileType c,cpp,objc,ch setlocal cindent
set wrap

" ========== 编码 ==========
set fileencodings=ucs-bom,utf-8,gbk,chinese
set fileencoding=utf-8
" set helplang=cn   " 未装中文帮助（doc/*.cnx 为 0），装了再打开

" ========== 搜索 ==========
set incsearch
set hlsearch
set magic
set ignorecase
set smartcase
set scrolloff=7

" ========== 行为 ==========
set history=1000
set autoread
" set lz   " 全局 lazyredraw 会导致滚动不高亮/残影，需要时手动 :set lz
set hid
set noerrorbells
set novisualbell
set mat=4
set backspace=start,indent,eol
" 系统剪贴板（vim-gtk3 提供 +clipboard）
set clipboard=unnamedplus
set wildmenu
set wildmode=longest:full,full
set wildignore=*.o,*.pyc,*.so,__pycache__/*,.git/*
" timeoutlen 管 <Esc><Esc> 这类映射的等待时间，400 会让单独按 Esc 明显发粘
set timeoutlen=250
set ttimeout
set ttimeoutlen=10
set list
set listchars=tab:»·,trail:·,extends:>,precedes:<

" ========== 撤销 ==========
" 备份和交换文件本来就不要（nobackup/noswapfile），所以不再设 backupdir/directory
set noswapfile
set nobackup
set nowb
set undodir=~/.vim/undo//
set undofile
set undolevels=1000

" ========== 缓冲区切换 ==========
" <C-Tab> 在 xterm/vte 里没有转义序列，终端收不到，只用 <S-Tab> + leader
nnoremap <S-Tab> :bp<CR>
nnoremap <leader>bn :bn<CR>
nnoremap <leader>bp :bp<CR>
" <C-f>/<C-x> 是 Vim 自带的翻页/递减数字，别再抢；
" <C-t> 原本是 tag 栈回退，本机不用 ctags 跳转栈，改成开树（见下方 NERDTree 段）

" ========== 缩进参考线 ==========
" 插件默认不随 vim 启动启用，不写这行参考线根本不会出现
let g:indent_guides_enable_on_vim_startup = 1
let g:indent_guides_auto_colors = 0
" 颜色必须在插件加载前就设：插件加载时会 hi default clear 这两组，
" 而 default 语义是「已设过就不清」，所以放在 vimrc 里刚好挡住它；
" :matchadd 用组名，颜色在哪一步设都行。
hi IndentGuidesOdd  ctermbg=3
hi IndentGuidesEven ctermbg=4
" 换主题后重设一遍
autocmd ColorScheme * hi IndentGuidesOdd  ctermbg=3
autocmd ColorScheme * hi IndentGuidesEven ctermbg=4

" ========== UltiSnips ==========
let g:UltiSnipsExpandTrigger="<tab>"
let g:UltiSnipsJumpForwardTrigger="<tab>"
let g:UltiSnipsJumpBackwardTrigger="<c-z>"
let g:UltiSnipsEditSplit="vertical"

" ========== supertab：避开 <tab>，别跟 UltiSnips 抢 ==========
let g:SuperTabMappingForward="<c-j>"
let g:SuperTabMappingBackward="<c-k>"

" ========== fzf.vim ==========
" 两条腿缺一不可，少一个 :Files 就废：
"   1) start/fzf   —— junegunn/fzf 本体，提供 autoload 里的 fzf#run
"   2) start/fzf.vim —— 包装层，提供 :Files :Buffers :BLines 和 fzf#wrap
"   3) /usr/local/bin/fzf —— 二进制，包装层启动时校验版本（要 ≥0.63），
"      Debian trixie 的 apt fzf 只有 0.60.3 → 报 "You need to upgrade fzf"，
"      所以从 GitHub release 装 arm64 包到 /usr/local/bin（盖过 /usr/bin）
" 插件本身不配键位，命令是 :Files :Buffers :BLines 等；
" 机器上没有 rg/fd，所以不映射 :Rg（会报错），只用 vim 自己能算的
nnoremap <leader>f :Files<CR>
nnoremap <leader>B :Buffers<CR>
nnoremap <leader>l :BLines<CR>

" ========== NERDTree ==========
let NERDTreeShowLineNumbers=1
let NERDChristmasTree=1
let NERDTreeAutoCenter=1
let NERDTreeShowBookmarks=0
let NERDTreeWinPos='left'
let NERDTreeChDirMode=1
let NERDTreeStatusline=1

" ========== Taglist ==========
" 变量名是 Highlight，不是 Hightlight——拼错的那个设置等于没生效
let Tlist_Auto_Highlight_Tag = 0
let Tlist_Auto_Open = 0
let Tlist_Auto_Update = 1
let Tlist_Close_On_Select = 0
let Tlist_Compact_Format = 0
let Tlist_Display_Prototype = 0
let Tlist_File_Fold_Auto_Close = 0
let Tlist_GainFocus_On_ToggleOpen = 1
let Tlist_Highlight_Tag_On_BufEnter = 1
let Tlist_Inc_Winwidth = 0
let Tlist_Max_Submenu_Items = 1
let Tlist_Max_Tag_Length = 30
let Tlist_Process_File_Always = 0
let Tlist_Show_Menu = 0
let Tlist_Show_One_File = 1
let Tlist_Sort_Type = "order"
let Tlist_Use_Horiz_Window = 0
let Tlist_Use_Right_Window = 1
let Tlist_WinWidth = 40
let Tlist_Exit_OnlyWindow = 1

" ========== BufExplorer ==========
let g:bufExplorerDefaultHelp=1
let g:bufExplorerDetailedHelp=0
let g:bufExplorerSortBy='mru'

" ========== 快捷键（leader 前缀，全部非递归，leader=逗号 见文件头） ==========
nnoremap <leader>n :NERDTreeToggle<CR>
nnoremap <C-t> :NERDTreeToggle<CR>
nnoremap <leader>t :TlistToggle<CR>
nnoremap <leader>b :BufExplorer<CR>

" 双击 Esc 清搜索高亮
nnoremap <silent> <Esc><Esc> :nohlsearch<CR><Esc>
