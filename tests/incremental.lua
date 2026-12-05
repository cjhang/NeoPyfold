-- Incremental-cache stress test for NeoPyfold.
--
-- Run with:
--   nvim --headless -u NONE --cmd 'set rtp^=<repo>' \
--     --cmd 'filetype plugin on' --cmd 'lua require("neopyfold").setup()' \
--     -c 'luafile tests/incremental.lua' -c 'qa!'

local api = vim.api
local M = require('neopyfold')
local engine = require('neopyfold.engine')

local snippets = {
  '',
  'x = 1',
  '    pass',
  'def new_func(a, b):',
  'async def new_async():',
  'class NewClass:',
  '    def method(self):',
  '    async def amethod(self):',
  '        return 1',
  '        raise ValueError("bad")',
  '    """Docstring."""',
  '    """',
  '    body',
  '    """',
  "    s = 'text'",
  '    s = "continued \\',
  'string"',
  '        s = """multi',
  'line"""',
  'import os',
  'import sys as system',
  'from collections import (',
  '    OrderedDict,',
  ')',
  'from x import a \\',
  '    as b',
  'if __name__ == "__main__":',
  '    main()',
  '    # indented comment',
  '# top comment',
  ')',
  '    ) -> None:',
  '    ).foo(',
}

local function deep_equal(a, b)
  if #a ~= #b then
    return false
  end
  for i = 1, #a do
    if a[i] ~= b[i] then
      return false
    end
  end
  return true
end

local function copy(t)
  local o = {}
  for i = 1, #t do
    o[i] = t[i]
  end
  return o
end

local function first_diff(a, b)
  for i = 1, math.max(#a, #b) do
    if a[i] ~= b[i] then
      return i, a[i], b[i]
    end
  end
end

local base = {
  'import os',
  'import sys',
  '',
  'class A:',
  '    """Class doc."""',
  '',
  '    def m(self, x):',
  '        """Method doc."""',
  '        if x:',
  '            return 1',
  '        return 2',
  '',
  '    def n(self):',
  '        return 3',
  '',
  'def f(a,',
  '      b):',
  '    """Function doc.',
  '',
  '    More.',
  '    """',
  '    return a + b',
  '',
  'if __name__ == "__main__":',
  '    f(1, 2)',
}

local buf = api.nvim_create_buf(true, false)
api.nvim_buf_set_lines(buf, 0, -1, false, base)
vim.bo[buf].filetype = 'python'
vim.bo[buf].shiftwidth = 4
vim.bo[buf].tabstop = 4
M.enable(buf)

local levels = M.levels(buf)
assert(levels and #levels == #base, 'initial cache failed')

math.randomseed(20240607)
local edits = 0

for round = 1, 250 do
  local start = math.random(0, api.nvim_buf_line_count(buf))
  local delete = math.random(0, 3)
  local insert = math.random(0, 3)
  local new_lines = {}
  for _ = 1, insert do
    new_lines[#new_lines + 1] = snippets[math.random(#snippets)]
  end

  api.nvim_buf_set_lines(buf, start, start + delete, false, new_lines)
  edits = edits + 1

  local incremental = copy(M.levels(buf) or {})

  -- Force a complete rebuild from line 1 and compare.
  local c = M.cache(buf)
  engine.mark_full_dirty(c)
  local full = copy(M.levels(buf) or {})

  if not deep_equal(incremental, full) then
    local i, a, b = first_diff(incremental, full)
    print(('INCREMENTAL MISMATCH round=%d edit=%d line=%d inc=%s full=%s'):format(
      round, edits, i or -1, tostring(a), tostring(b)))
    print('buffer:')
    for lnum, line in ipairs(api.nvim_buf_get_lines(buf, 0, -1, true)) do
      print(('%3d %q inc=%s full=%s'):format(lnum, line,
        tostring(incremental[lnum]), tostring(full[lnum])))
    end
    vim.cmd('cquit 1')
  end
end

print(('OK: %d random edits, incremental cache matched full rebuild'):format(edits))
api.nvim_buf_delete(buf, { force = true })

-- Deterministic checkpoint-invalidation case: line 129 is the first checkpoint
-- after line 1.  Turning it into a comment makes it unsafe as a resync point.
local lines = { 'def f():' }
for _ = 2, 128 do
  lines[#lines + 1] = '    x = 1'
end
lines[#lines + 1] = '    x = 1' -- line 129, checkpoint
for _ = 130, 140 do
  lines[#lines + 1] = ''
end
lines[#lines + 1] = 'y = 2' -- line 141, blanks_adj walks back to line 129

local b2 = api.nvim_create_buf(true, false)
api.nvim_buf_set_lines(b2, 0, -1, false, lines)
vim.bo[b2].filetype = 'python'
vim.bo[b2].shiftwidth = 4
vim.bo[b2].tabstop = 4
M.enable(b2)
M.levels(b2)

api.nvim_buf_set_lines(b2, 128, 129, false, { '    # comment' })
local inc = copy(M.levels(b2) or {})
local c2 = M.cache(b2)
engine.mark_full_dirty(c2)
local full = copy(M.levels(b2) or {})
if not deep_equal(inc, full) then
  local i, a, b = first_diff(inc, full)
  print(('CHECKPOINT MISMATCH line=%d inc=%s full=%s'):format(
    i or -1, tostring(a), tostring(b)))
  vim.cmd('cquit 1')
end
print('OK: unsafe checkpoint invalidation')
api.nvim_buf_delete(b2, { force = true })
