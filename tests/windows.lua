-- Window/buffer switching tests: NeoPyfold must not leak its fold options into
-- other buffers or other windows, and explicit disable must stick.
--
-- Run with:
--   nvim --headless -u NONE --cmd 'set rtp^=<repo>' \
--     --cmd 'filetype plugin on' --cmd 'lua require("neopyfold").setup()' \
--     -c 'luafile tests/windows.lua' -c 'qa!'

local api = vim.api
local M = require('neopyfold')

vim.o.hidden = true
local win = api.nvim_get_current_win()

local py = api.nvim_create_buf(true, false)
api.nvim_buf_set_lines(py, 0, -1, false, { 'def f():', '    pass' })
vim.bo[py].filetype = 'python'

local other = api.nvim_create_buf(true, false)
api.nvim_buf_set_lines(other, 0, -1, false, { 'plain text' })
vim.bo[other].filetype = 'text'

-- Start from a known pristine state in this window.
api.nvim_win_set_buf(win, py)
vim.wo.foldmethod = 'manual'
vim.wo.foldexpr = '0'
vim.wo.foldtext = 'foldtext()'
M.enable(py)
vim.wait(30)

local failures = 0
local function check(name, cond)
  if cond then
    print('ok   ' .. name)
  else
    print('FAIL ' .. name)
    failures = failures + 1
  end
end

local function ours(w)
  return vim.wo[w].foldexpr == "v:lua.require'neopyfold'.foldexpr()"
    and vim.wo[w].foldmethod == 'expr'
end

local function pristine(w)
  return vim.wo[w].foldexpr ~= "v:lua.require'neopyfold'.foldexpr()"
end

check('python buffer uses NeoPyfold', ours(win))

api.nvim_win_set_buf(win, other)
vim.wait(30)
check('switching to a text buffer restores options', pristine(win))

api.nvim_win_set_buf(win, py)
vim.wait(30)
check('switching back re-enables NeoPyfold', ours(win))

vim.cmd('split')
api.nvim_win_set_buf(0, py)
vim.wait(30)
local wins = api.nvim_list_wins()
check('split window is managed', #wins == 2 and ours(wins[1]) and ours(wins[2]))

M.disable(py)
vim.wait(30)
check('disable restores every window',
  pristine(wins[1]) and pristine(wins[2]))

api.nvim_win_set_buf(win, other)
vim.wait(30)
api.nvim_win_set_buf(win, py)
vim.wait(30)
check('explicit disable sticks across buffer switches', pristine(win))

if failures > 0 then
  print(('FAILED: %d test(s)'):format(failures))
  vim.cmd('cquit 1')
else
  print('All window tests passed')
end
