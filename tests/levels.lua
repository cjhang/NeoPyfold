-- Fold-level conformance tests for NeoPyfold.
--
-- Run with:
--   nvim --headless -u NONE --cmd 'set rtp^=<repo>' \
--     --cmd 'filetype plugin on' --cmd 'lua require("neopyfold").setup()' \
--     -c 'luafile tests/levels.lua' -c 'qa!'

local api = vim.api
local M = require('neopyfold')

local function setup_buf(lines, opts)
  local buf = api.nvim_create_buf(true, false)
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  opts = opts or {}
  vim.bo[buf].filetype = opts.ft or 'python'
  vim.bo[buf].shiftwidth = 4
  vim.bo[buf].tabstop = 4
  if opts.fold_docstring ~= nil then
    vim.b[buf].neopyfold_fold_docstring = opts.fold_docstring and 1 or 0
  end
  if opts.fold_import ~= nil then
    vim.b[buf].neopyfold_fold_import = opts.fold_import and 1 or 0
  end
  if opts.fold_blank ~= nil then
    vim.b[buf].neopyfold_fold_blank = opts.fold_blank and 1 or 0
  end
  M.enable(buf)
  return buf
end

local failures = 0

local function check(name, lines, expected, opts, ft)
  if ft then
    opts = opts or {}
    opts.ft = ft
  end
  local buf = setup_buf(lines, opts)
  local got = M.levels(buf)
  local ok = got ~= nil and #got == #expected
  if ok then
    for i = 1, #expected do
      if tostring(got[i]) ~= tostring(expected[i]) then
        ok = false
        print(('FAIL %s line %d: got %s, expected %s'):format(
          name, i, tostring(got[i]), tostring(expected[i])))
        break
      end
    end
  else
    print(('FAIL %s: got %s entries, expected %d'):format(
      name, got and #got or 'nil', #expected))
  end
  if ok then
    print('ok   ' .. name)
  else
    failures = failures + 1
  end
  api.nvim_buf_delete(buf, { force = true })
end

-- Definitions fold; loops/conditionals do not.  A top-level statement after a
-- def used to abort SimpylFold's cache; NeoPyfold keeps folding correctly.
check('definitions and top-level code', {
  'def f():',
  '    pass',
  '',
  'x = 1',
  'class C:',
  '    def m(self):',
  '        return 1',
  '',
  'y = 2',
}, { '>1', 1, 0, 0, '>1', '>2', 2, 0, 0 })

-- Loops and conditionals inside a function stay at the function's level.
check('no loop/conditional folds', {
  'def f(x):',
  '    if x:',
  '        for i in range(x):',
  '            print(i)',
  '    return x',
}, { '>1', 1, 1, 1, 1 })

-- Imports, including parenthesised and backslash continuations, fold as one
-- block.
check('imports', {
  'import os',
  'import sys',
  '',
  'from a import (',
  '    b,',
  '    c,',
  ')',
  'from d import e \\',
  '    as f',
  '',
  'x = 1',
}, { '>1', 1, 1, 1, 1, 1, 1, 1, 1, 0, 0 })

check('imports disabled', {
  'import os',
  'import sys',
  '',
  'x = 1',
}, { 0, 0, 0, 0 }, { fold_import = false })

-- Multi-line docstrings get their own nested fold.
check('multi-line docstrings', {
  '"""Module.',
  '',
  'More.',
  '"""',
  '',
  'def f():',
  '    """Function doc.',
  '',
  '    More.',
  '    """',
  '    x = 1',
  '',
  'class C:',
  '    """Class doc.',
  '',
  '    More.',
  '    """',
  '    def m(self):',
  '        """Method doc.',
  '',
  '        More.',
  '        """',
  '        return 1',
}, {
  '>1', 1, 1, 1, 0,
  '>1', '>2', 2, 2, 2, 1, 0,
  '>1', '>2', 2, 2, 2, '>2', '>3', 3, 3, 3, 2,
})

check('docstrings disabled', {
  '"""Module.',
  '',
  'More.',
  '"""',
  '',
  'def f():',
  '    """Function doc.',
  '',
  '    More.',
  '    """',
  '    x = 1',
}, { 0, 0, 0, 0, 0, '>1', 1, 1, 1, 1, 1 }, { fold_docstring = false })

-- A module docstring after a shebang/comments is still recognized.
check('module docstring after shebang', {
  '#!/usr/bin/env python',
  '',
  '"""',
  'Docstring.',
  '"""',
  'import os',
}, { 0, 0, '>1', 1, 1, '>1' })

-- Trailing blank lines are excluded by default but included with fold_blank.
check('blank line adjustment', {
  'def f():',
  '    pass',
  '',
  '',
  'x = 1',
}, { '>1', 1, 0, 0, 0 })

check('fold_blank', {
  'def f():',
  '    pass',
  '',
  '',
  'x = 1',
}, { '>1', 1, 1, 1, 0 }, { fold_blank = true })

-- A docstring following a multi-line def signature.
check('docstring after multi-line def', {
  'def f(',
  '    a,',
  '    b,',
  ') -> None:',
  '    """',
  '    Doc.',
  '    """',
  '    return a',
}, { '>1', 1, 1, 1, '>2', 2, 2, 1 })

-- async def and the __main__ guard.
check('async and __main__', {
  'async def f():',
  '    pass',
  '',
  'if __name__ == "__main__":',
  '    f()',
}, { '>1', 1, 0, '>1', 1 })

-- A single-line triple-quoted string is not a docstring fold (SimpylFold
-- behaves the same way -- only multi-line strings get their own fold).
check('single-line docstring is not a fold', {
  'def f():',
  '    """Doc."""',
  '    return 1',
}, { '>1', 1, 1 })

-- Cython definitions.
check('cython', {
  'cdef int add(int a, int b):',
  '    return a + b',
  '',
  'cpdef double mul(double a, double b):',
  '    return a * b',
  '',
  'ctypedef struct Point:',
  '    double x',
  '',
  'cdef:',
  '    int global_a',
}, {
  '>1', 1, 0, '>1', 1, 0, '>1', 1, 0, '>1', 1,
}, nil, 'cython')

if failures > 0 then
  print(('FAILED: %d test(s)'):format(failures))
  vim.cmd('cquit 1')
else
  print('All fold-level tests passed')
end
