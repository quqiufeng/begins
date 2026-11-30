set nocompatible
filetype off

" ========== Vundle 插件管理 ==========
set rtp+=~/.vim/bundle/Vundle.vim
call vundle#begin()

Plugin 'VundleVim/Vundle.vim'
Plugin 'SirVer/ultisnips'
Plugin 'honza/vim-snippets'
Plugin 'ervandew/supertab'
Plugin 'scrooloose/nerdtree'
Plugin 'scrooloose/nerdcommenter'
Plugin 'vim-scripts/taglist.vim'
Plugin 'gcmt/wildfire.vim'
Plugin 'nathanaelkane/vim-indent-guides'
Plugin 'jlanzarotta/bufexplorer'
Plugin 'Lokaltog/vim-powerline'
Plugin 'Mizuchi/STL-Syntax'
Plugin 'altercation/vim-colors-solarized'
Plugin 'junegunn/fzf'
Plugin 'sbdchd/neoformat'

call vundle#end()
filetype plugin indent on

" ========== 主题 ==========
syntax enable
set background=light
silent! colorscheme oceandeep

" ========== 界面 ==========
set nu
set showmatch
set cmdheight=2
set guioptions-=m
set guioptions-=T
set guioptions-=r
set guioptions-=b
set guioptions-=l
" gvim 字体（系统默认中文等宽字体）
set guifont=TsangerJinKai02\ 12

" ========== 缩进 ==========
set expandtab
set shiftwidth=4
set tabstop=4
set softtabstop=4
set lbr
set tw=0
set ai
set si
set cindent
set wrap

" ========== 编码 ==========
set fileencodings=ucs-bom,utf-8,gbk,chinese
set fileencoding=utf-8
set helplang=cn

" ========== 搜索 ==========
set incsearch
set hlsearch
set magic
set so=7

" ========== 行为 ==========
set history=50
set autoread
set lz
set hid
set noerrorbells
set novisualbell
set mat=4
set nobackup
set nowb
set noswapfile
set backspace=start,indent,eol
set wildmenu

" ========== 缓冲区切换 ==========
map <C-Tab> :bn<CR>
map <S-Tab> :bp<CR>

" ========== 缩进参考线 ==========
let g:indent_guides_auto_colors = 0
autocmd VimEnter,Colorscheme * :hi IndentGuidesOdd  guibg=red   ctermbg=3
autocmd VimEnter,Colorscheme * :hi IndentGuidesEven guibg=green ctermbg=4

" ========== UltiSnips ==========
let g:UltiSnipsExpandTrigger="<tab>"
let g:UltiSnipsJumpForwardTrigger="<tab>"
let g:UltiSnipsJumpBackwardTrigger="<c-z>"
let g:UltiSnipsEditSplit="vertical"

" ========== NERDTree ==========
let NERDTreeShowLineNumbers=1
let NERDChristmasTree=1
let NERDTreeAutoCenter=1
let NERDTreeShowBookmarks=0
let NERDTreeWinPos='left'
let NERDTreeChDirMode=1
let NERDTreeStatusline=1
map <C-t> :NERDTreeToggle<CR>

" ========== Taglist ==========
let Tlist_Auto_Highlight_Tag = 0
let Tlist_Auto_Open = 0
let Tlist_Auto_Update = 1
let Tlist_Close_On_Select = 0
let Tlist_Compact_Format = 0
let Tlist_Display_Prototype = 0
let Tlist_File_Fold_Auto_Close = 0
let Tlist_GainFocus_On_ToggleOpen = 1
let Tlist_Hightlight_Tag_On_BufEnter = 1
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
map <C-f> :TlistToggle<CR>

" ========== BufExplorer ==========
let g:bufExplorerDefaultHelp=1
let g:bufExplorerDetailedHelp=0
let g:bufExplorerSortBy='mru'
nmap <C-X> :BufExplorer<CR>

" ========== fzf 二进制 ==========
if isdirectory(expand('~/.vim/bundle/fzf/bin'))
  let $PATH = expand('~/.vim/bundle/fzf/bin') . ':' . $PATH
endif
