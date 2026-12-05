-- Micro-benchmark for NeoPyfold's cache/engine.
--
-- Run with:
--   nvim --headless -u NONE --cmd 'set rtp^=<repo>' \
--     --cmd 'filetype plugin on' --cmd 'lua require("neopyfold").setup()' \
--     -c 'luafile tests/benchmark.lua' -c 'qa!'

local api = vim.api
local M = require('neopyfold')
local engine = require('neopyfold.engine')

local HR = (vim.uv or vim.loop).hrtime
local function ms(t)
  return (HR() - t) / 1e6
end

-- 5,000 classes + 5,000 functions ~= 65,000 lines.
local lines = {
  '"""Module docstring."""',
  '',
  'import os',
  'import sys',
  '',
}
for i = 1, 5000 do
  lines[#lines + 1] = 'class C' .. i .. ':'
  lines[#lines + 1] = '    """Class doc ' .. i .. '."""'
  lines[#lines + 1] = ''
  lines[#lines + 1] = '    def method(self, x: int) -> int:'
  lines[#lines + 1] = '        """Method doc ' .. i .. '."""'
  lines[#lines + 1] = '        if x > 0:'
  lines[#lines + 1] = '            return x + ' .. i
  lines[#lines + 1] = '        return ' .. i
  lines[#lines + 1] = ''
  lines[#lines + 1] = 'def f' .. i .. '(a, b):'
  lines[#lines + 1] = '    """Function doc ' .. i .. '."""'
  lines[#lines + 1] = '    return a + b + ' .. i
  lines[#lines + 1] = ''
end

local buf = api.nvim_create_buf(true, false)
api.nvim_win_set_buf(0, buf)
api.nvim_buf_set_lines(buf, 0, -1, false, lines)
vim.bo[buf].filetype = 'python'
vim.bo[buf].shiftwidth = 4
vim.bo[buf].tabstop = 4
M.enable(buf)

print(('buffer: %d lines'):format(api.nvim_buf_line_count(buf)))

local t = HR()
local levels = M.levels(buf)
print(('initial full scan:      %8.2f ms'):format(ms(t)))

t = HR()
local n = api.nvim_buf_line_count(buf)
local sum = 0
for i = 1, n do
  sum = sum + (tonumber(M.foldexpr(i)) or 0)
end
print(('foldexpr dispatch:      %8.2f ms (%d lines, check %d)'):format(ms(t), n, sum))

t = HR()
engine.mark_full_dirty(M.cache(buf))
M.levels(buf)
print(('full rebuild:           %8.2f ms'):format(ms(t)))

local edits = 100
local total, worst = 0, 0
for i = 1, edits do
  local mid = math.floor(#levels / 2) + (i % 20)
  api.nvim_buf_set_lines(buf, mid, mid + 1, false, { '    x = ' .. i })
  t = HR()
  M.levels(buf)
  local d = ms(t)
  total = total + d
  if d > worst then
    worst = d
  end
end
print(('incremental edits:      %8.3f ms avg, %.3f ms max (%d edits)'):format(
  total / edits, worst, edits))

t = HR()
engine.mark_full_dirty(M.cache(buf))
M.levels(buf)
print(('rebuild after edits:    %8.2f ms'):format(ms(t)))

api.nvim_buf_delete(buf, { force = true })
