-- Neovim integration test: foldlevel stays in sync with edits, and foldtext
-- preview works.
--
-- Run with:
--   nvim --headless -u NONE --cmd 'set rtp^=<repo>' \
--     --cmd 'filetype plugin on' --cmd 'lua require("neopyfold").setup()' \
--     -c 'luafile tests/integration.lua' -c 'qa!'

local api = vim.api
local M = require('neopyfold')

local buf = api.nvim_create_buf(true, false)
api.nvim_win_set_buf(0, buf)
local lines = {
  'import os',
  '',
  'class A:',
  '    """Class doc.',
  '',
  '    More.',
  '    """',
  '    def m(self):',
  '        return 1',
  '',
  'def f():',
  '    """Function doc."""',
  '    return 2',
  '',
}
api.nvim_buf_set_lines(buf, 0, -1, false, lines)
vim.bo[buf].filetype = 'python'
vim.bo[buf].shiftwidth = 4
vim.bo[buf].tabstop = 4
M.enable(buf)
vim.wo.foldlevel = 0
vim.wo.foldnestmax = 20

local failures = 0

local function expected(raw)
  if type(raw) == 'string' then
    return tonumber(raw:sub(2))
  end
  return raw
end

local function check_levels(tag)
  vim.wait(30)
  local levels = M.levels(buf)
  local ok = true
  for i = 1, api.nvim_buf_line_count(buf) do
    local got = vim.fn.foldlevel(i)
    local want = expected(levels[i])
    if got ~= want then
      print(('FAIL %s line %d: foldlevel %s, cache %s'):format(
        tag, i, tostring(got), tostring(want)))
      ok = false
      break
    end
  end
  if ok then
    print('ok   ' .. tag)
  else
    failures = failures + 1
  end
end

local function check_text(tag, lnum, needle)
  vim.wait(30)
  local text = vim.fn.foldtextresult(lnum)
  if text:find(needle, 1, true) then
    print('ok   ' .. tag)
  else
    print(('FAIL %s: %q does not contain %q'):format(tag, text, needle))
    failures = failures + 1
  end
end

check_levels('initial fold levels')

api.nvim_buf_set_lines(buf, 0, 0, false, { 'def top():', '    pass', '' })
check_levels('fold levels after top insert')

api.nvim_buf_set_lines(buf, 9, 10, false, { '        pass', '        return 3' })
check_levels('fold levels after middle insert')

api.nvim_buf_set_lines(buf, 2, 5, false, {})
check_levels('fold levels after deletion')

api.nvim_buf_set_lines(buf, 0, -1, false, {
  'class Z:',
  '    """Z doc.',
  '',
  '    text',
  '    """',
  '    def m(self):',
  '        pass',
  '',
  'x = 1',
})
check_levels('fold levels after replace')

-- Docstring preview: the class fold starts on line 1 and should display the
-- first line of its multi-line docstring.
vim.b[buf].neopyfold_docstring_preview = 1
M.refresh(buf)
vim.wo.foldlevel = 0
check_text('docstring preview', 1, 'Z doc.')

-- The legacy toggle command should disable preview.
vim.cmd('NeoPyfoldPreview!')
check_text('preview disabled by command', 1, 'class Z:')

if failures > 0 then
  print(('FAILED: %d test(s)'):format(failures))
  vim.cmd('cquit 1')
else
  print('All integration tests passed')
end
