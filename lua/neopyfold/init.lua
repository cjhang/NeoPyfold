-- NeoPyfold: fast, correct Python folding for Neovim.
--
-- SimpylFold-compatible behaviour:
--   * folds class/function definitions and `if __name__ == "__main__"`
--   * optional docstring folds
--   * optional import-block folds
--   * optional trailing blank-line folding
--   * optional docstring preview in 'foldtext'
--
-- Performance comes from a pure-Lua scanner whose result is cached per line.
-- 'foldexpr' is therefore an O(1) array lookup, and edits only rescan a small
-- checkpointed region instead of the whole buffer.

local api = vim.api
local engine = require('neopyfold.engine')

local M = {}

M.config = {
  enabled = true,
  fold_docstring = true,
  fold_import = true,
  fold_blank = false,
  docstring_preview = false,
  filetypes = { 'python', 'cython', 'pyrex' },
  -- If nvim-ufo is loaded, detach it from NeoPyfold buffers so that the two
  -- fold providers do not fight over 'foldmethod'/'foldtext'.
  handle_ufo = true,
}

---@type table<integer, table>
local caches = {}

-- Buffers from which we detached nvim-ufo; reattach it if NeoPyfold is disabled.
local ufo_detached = {}

-- Docstring previews, keyed by buffer/changedtick/fold start line.
local foldtext_cache = {}

local AUGROUP = 'NeoPyfold'
local FOLDEXPR = "v:lua.require'neopyfold'.foldexpr()"
local FOLDTEXT = "v:lua.require'neopyfold'.foldtext()"

-- ------------------------------------------------------------------ options

local function read_bool(buf, bname, gname, default)
  local v = vim.b[buf][bname]
  if v ~= nil then
    return v == true or v == 1
  end
  v = vim.b[buf][gname]
  if v ~= nil then
    return v == true or v == 1
  end
  v = vim.g[bname]
  if v ~= nil then
    return v == true or v == 1
  end
  v = vim.g[gname]
  if v ~= nil then
    return v == true or v == 1
  end
  return default == true or default == 1
end

local function fold_docstring(buf)
  return read_bool(buf, 'neopyfold_fold_docstring', 'SimpylFold_fold_docstring',
    M.config.fold_docstring)
end

local function fold_import(buf)
  return read_bool(buf, 'neopyfold_fold_import', 'SimpylFold_fold_import',
    M.config.fold_import)
end

local function fold_blank(buf)
  return read_bool(buf, 'neopyfold_fold_blank', 'SimpylFold_fold_blank',
    M.config.fold_blank)
end

local function docstring_preview(buf)
  return read_bool(buf, 'neopyfold_docstring_preview', 'SimpylFold_docstring_preview',
    M.config.docstring_preview)
end

local function indent_spaces(buf)
  local bo = vim.bo[buf]
  if bo.softtabstop > 0 then
    return bo.softtabstop
  elseif bo.softtabstop < 0 and bo.shiftwidth > 0 then
    return bo.shiftwidth
  end
  return math.max(bo.tabstop, 1)
end

local function is_cython(buf)
  local ft = vim.bo[buf].filetype
  return ft == 'cython' or ft == 'pyrex'
end

local function refresh_options(c, buf)
  c.fold_docstring = fold_docstring(buf)
  c.fold_import = fold_import(buf)
  c.fold_blank = fold_blank(buf)
  c.ind_spaces = indent_spaces(buf)
  c.cython = is_cython(buf)
end

-- ------------------------------------------------------------- window setup

-- Window-local options are stored per window *and* per buffer by Neovim, so
-- keep one saved set per (window, buffer) pair.  A plain Lua table avoids the
-- cost and conversion quirks of window variables.
local window_saved = {} -- [win] = { [buf] = { foldmethod, foldexpr, foldtext } }
local window_current = {} -- [win] = buffer currently managed there
local buffer_original = {} -- [buf] = original fold options

local function original_from_globals()
  local foldmethod = vim.o.foldmethod
  local foldexpr = vim.o.foldexpr
  local foldtext = vim.o.foldtext
  if foldmethod == '' then
    foldmethod = 'manual'
  end
  if foldexpr == '' or foldexpr == FOLDEXPR then
    foldexpr = '0'
  end
  if foldtext == '' then
    foldtext = 'foldtext()'
  end
  return {
    foldmethod = foldmethod,
    foldexpr = foldexpr,
    foldtext = foldtext,
  }
end

local function capture_original(win)
  if vim.wo[win].foldexpr == FOLDEXPR then
    return original_from_globals()
  end
  return {
    foldmethod = vim.wo[win].foldmethod,
    foldexpr = vim.wo[win].foldexpr,
    foldtext = vim.wo[win].foldtext,
  }
end

local function get_buffer_original(buf)
  local original = buffer_original[buf]
  if not original then
    local win = api.nvim_get_current_win()
    if win and api.nvim_win_get_buf(win) == buf then
      original = capture_original(win)
    else
      original = original_from_globals()
    end
    buffer_original[buf] = original
  end
  return original
end

local function save_window_options(buf, win)
  local saved = window_saved[win]
  if not saved then
    saved = {}
    window_saved[win] = saved
  end
  local entry = saved[buf]
  if not entry then
    entry = get_buffer_original(buf)
    saved[buf] = entry
  end
  return entry
end

local function apply_window(buf, win)
  save_window_options(buf, win)
  window_current[win] = buf
  vim.wo[win].foldmethod = 'expr'
  vim.wo[win].foldexpr = FOLDEXPR
  -- Keep foldtext under our control too.  Other folding plugins (for example
  -- nvim-ufo) install their own foldtext which does not work with our provider.
  vim.wo[win].foldtext = FOLDTEXT
end

local function restore_window(buf, win)
  local saved = window_saved[win]
  local entry = saved and saved[buf]
  if not entry then
    -- The window may have been created while NeoPyfold was already active.
    entry = buffer_original[buf]
  end
  if not entry then
    return
  end
  vim.wo[win].foldmethod = entry.foldmethod
  vim.wo[win].foldexpr = entry.foldexpr
  vim.wo[win].foldtext = entry.foldtext
  if saved then
    saved[buf] = nil
  end
end

local function apply_all_windows(buf)
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    apply_window(buf, win)
  end
end

-- nvim-ufo is a very popular folding frontend, but it owns 'foldmethod' and
-- 'foldtext'.  When it is already loaded, detach the buffer from ufo; ufo
-- remembers detached buffers and will not attach them again.
local function detach_ufo(buf)
  if not M.config.handle_ufo or not package.loaded['ufo'] then
    return
  end
  local ok, ufo = pcall(require, 'ufo')
  if ok and type(ufo.detach) == 'function' then
    if pcall(ufo.detach, buf) then
      ufo_detached[buf] = true
    end
  end
end

local function reattach_ufo(buf)
  if not M.config.handle_ufo or not ufo_detached[buf] then
    return
  end
  ufo_detached[buf] = nil
  if not package.loaded['ufo'] then
    return
  end
  local ok, ufo = pcall(require, 'ufo')
  if ok and type(ufo.attach) == 'function' then
    pcall(ufo.attach, buf)
  end
end

local function take_over_folds(buf)
  detach_ufo(buf)
  apply_all_windows(buf)
end

-- ------------------------------------------------------- fold update plumbing

-- Update folds in every window displaying `buf`.  `_foldupdate` is the same
-- private-but-stable entry point used by Neovim's own Tree-sitter folder; it
-- lets us update just the range that our cache recomputed.
local function foldupdate(buf, srow, erow)
  local n = api.nvim_buf_line_count(buf)
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    if vim.wo[win].foldexpr == FOLDEXPR then
      local minlines = vim.wo[win].foldminlines or 1
      local s = math.max(srow - minlines, 0)
      local e = math.min(erow + minlines, n)
      local ok = pcall(vim._foldupdate, win, s, e)
      if not ok then
        api.nvim_win_call(win, function()
          pcall(vim.cmd, 'silent! normal! zX')
        end)
      end
    end
  end
end

local function note_range(c, srow, erow)
  if not srow or not erow or erow <= srow then
    return
  end
  if c.range_srow then
    c.range_srow = math.min(c.range_srow, srow)
    c.range_erow = math.max(c.range_erow, erow)
  else
    c.range_srow, c.range_erow = srow, erow
  end
end

local function flush(buf)
  local c = caches[buf]
  if not c or not api.nvim_buf_is_loaded(buf) then
    return
  end

  if c.ds ~= nil then
    note_range(c, engine.update(c, buf))
  end
  local srow, erow = c.range_srow, c.range_erow
  if not srow or not erow or erow <= srow then
    return
  end

  c.range_srow, c.range_erow = nil, nil
  foldupdate(buf, srow, erow)
end

local schedule_update

local function arm_insert_leave(c, buf)
  if c.insert_leave_armed then
    return
  end
  c.insert_leave_armed = true
  api.nvim_create_autocmd('InsertLeave', {
    once = true,
    buffer = buf,
    callback = function()
      c.insert_leave_armed = false
      if caches[buf] then
        schedule_update(buf)
      end
    end,
  })
end

schedule_update = function(buf)
  local c = caches[buf]
  if not c then
    return
  end
  if buf == api.nvim_get_current_buf() and api.nvim_get_mode().mode:match('^i') then
    -- Vim guards fold updates in insert mode; wait for InsertLeave.
    arm_insert_leave(c, buf)
    return
  end
  if c.flush_scheduled then
    return
  end
  c.flush_scheduled = true
  vim.schedule(function()
    local cc = caches[buf]
    if not cc then
      return
    end
    cc.flush_scheduled = false
    if not api.nvim_buf_is_loaded(buf) then
      return
    end
    if buf == api.nvim_get_current_buf() and api.nvim_get_mode().mode:match('^i') then
      arm_insert_leave(cc, buf)
      return
    end
    flush(buf)
  end)
end

-- --------------------------------------------------------------- buffer cache

local function new_cache(buf)
  local n = api.nvim_buf_line_count(buf)
  local c = {
    buf = buf,
    n = n,
    levels = {},
    kinds = {},
    indents = {},
    cps = {},
    ds = 0,
    de = n,
    attached = false,
  }
  refresh_options(c, buf)
  return c
end

local function reset_cache(c, buf)
  engine.reset_arrays(c, api.nvim_buf_line_count(buf))
  c.range_srow, c.range_erow = nil, nil
  refresh_options(c, buf)
end

local function attach(c, buf)
  if c.attached then
    return
  end
  local opts = {
    on_lines = function(_, b, _, first, last, new_last)
      local cc = caches[b]
      if not cc or cc ~= c then
        return true
      end
      engine.on_lines(cc, first, last, new_last)
      schedule_update(b)
      return false
    end,
    on_detach = function(_, b)
      if caches[b] == c then
        caches[b] = nil
      end
      foldtext_cache[b] = nil
      buffer_original[b] = nil
      for _, saved in pairs(window_saved) do
        saved[b] = nil
      end
      c.attached = false
    end,
  }
  if vim.fn.has('nvim-0.11') == 1 then
    opts.on_reload = function()
      reset_cache(c, buf)
      return false
    end
  end
  local ok, attached = pcall(api.nvim_buf_attach, buf, false, opts)
  if not ok and opts.on_reload then
    opts.on_reload = nil
    ok, attached = pcall(api.nvim_buf_attach, buf, false, opts)
  end
  c.attached = ok and attached == true
end

--- Enable NeoPyfold for a buffer.
function M.enable(buf)
  if not buf or buf == 0 then
    buf = api.nvim_get_current_buf()
  end
  if not api.nvim_buf_is_valid(buf) or not api.nvim_buf_is_loaded(buf) then
    return
  end
  local c = caches[buf]
  if not c then
    c = new_cache(buf)
    caches[buf] = c
  else
    refresh_options(c, buf)
    reset_cache(c, buf)
  end
  attach(c, buf)
  get_buffer_original(buf)
  vim.b[buf].neopyfold_enabled = true
  vim.b[buf].neopyfold_disabled = false
  take_over_folds(buf)

  -- Lazy-loaded plugins (notably nvim-ufo on BufReadPost) may finish setting
  -- their options after this FileType event.  Re-apply once the event loop has
  -- drained.
  vim.schedule(function()
    if caches[buf] then
      take_over_folds(buf)
    end
  end)
end

--- Disable NeoPyfold for a buffer.
---@param buf integer?
---@param opts? { explicit?: boolean } Explicit disables are remembered and are
---        not overridden when the window/filetype changes again.
function M.disable(buf, opts)
  if not buf or buf == 0 then
    buf = api.nvim_get_current_buf()
  end
  -- Do not call nvim_buf_detach(): that would detach *all* nvim_buf_attach
  -- callbacks for the buffer, including other plugins'.  Our on_lines callback
  -- returns true once the cache is gone, which detaches only our callback.
  caches[buf] = nil
  foldtext_cache[buf] = nil
  vim.b[buf].neopyfold_enabled = false
  if not opts or opts.explicit ~= false then
    vim.b[buf].neopyfold_disabled = true
  end
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    restore_window(buf, win)
  end
  buffer_original[buf] = nil
  reattach_ufo(buf)
end

function M.toggle(buf)
  if not buf or buf == 0 then
    buf = api.nvim_get_current_buf()
  end
  if caches[buf] then
    M.disable(buf)
  else
    M.enable(buf)
  end
end

--- Drop the cache and force all windows to recompute folds.
function M.refresh(buf)
  if not buf or buf == 0 then
    buf = api.nvim_get_current_buf()
  end
  local c = caches[buf]
  if not c then
    return
  end
  refresh_options(c, buf)
  engine.mark_full_dirty(c)
  apply_all_windows(buf)
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    api.nvim_win_call(win, function()
      if vim.wo.foldexpr == FOLDEXPR then
        vim.cmd('silent! normal! zX')
      end
    end)
  end
end

-- --------------------------------------------------------------- fold level

--- 'foldexpr' entry point.  Neovim calls this without arguments and sets
--- v:lnum, which is faster than passing v:lnum explicitly.
function M.foldexpr(lnum)
  local buf = api.nvim_get_current_buf()
  local c = caches[buf]
  if not c then
    return 0
  end
  if c.ds ~= nil then
    note_range(c, engine.update(c, buf))
  end
  return c.levels[lnum or vim.v.lnum] or 0
end

--- For tests and debugging: return the internal cache table.
function M.cache(buf)
  if not buf or buf == 0 then
    buf = api.nvim_get_current_buf()
  end
  return caches[buf]
end

--- For tests and debugging: return the raw cached fold levels.
function M.levels(buf)
  if not buf or buf == 0 then
    buf = api.nvim_get_current_buf()
  end
  local c = caches[buf]
  if not c then
    return nil
  end
  if c.ds ~= nil then
    note_range(c, engine.update(c, buf))
  end
  return c.levels
end

-- ---------------------------------------------------------------- fold text

local function trim(s)
  return (s:gsub('^%s+', ''):gsub('%s+$', ''))
end

-- Match SimpylFold's docstring regexp: optional string prefix followed by a
-- quote/triple quote.  Returns the quote, its byte offset and the indentation.
local function docstring_quote(line)
  local ws = line:match('^%s*') or ''
  local rest = line:sub(#ws + 1)
  local p = 0
  while p < 2 do
    local ch = rest:sub(p + 1, p + 1)
    if ch:match('[bBfFrRuUtT]') then
      p = p + 1
    else
      break
    end
  end
  local q = rest:sub(p + 1, p + 1)
  if q ~= '"' and q ~= "'" then
    return nil
  end
  local qpos = #ws + p + 1
  if line:byte(qpos - 1) == 92 then -- escaped quote
    return nil
  end
  local quote = q
  if rest:sub(p + 1, p + 3) == q .. q .. q then
    quote = q .. q .. q
  end
  return quote, qpos
end

local function getline(buf, lnum)
  if lnum < 1 then
    return ''
  end
  return api.nvim_buf_get_lines(buf, lnum - 1, lnum, true)[1] or ''
end

local function next_nonblank(buf, lnum)
  local n = api.nvim_buf_line_count(buf)
  while lnum <= n do
    local line = getline(buf, lnum)
    if line:find('%S') then
      return lnum
    end
    lnum = lnum + 1
  end
  return 0
end

-- Return a one-line docstring preview for the fold starting at `start`.
local function docstring_preview_line(buf, start)
  local line = getline(buf, start)
  local quote, qpos = docstring_quote(line)

  if quote then
    -- The fold itself is a docstring fold.
    local content = trim(line:sub(qpos + #quote))
    if content ~= '' then
      return ''
    end
    local lnum = next_nonblank(buf, start + 1)
    return lnum > 0 and trim(getline(buf, lnum)) or ''
  end

  -- A definition fold: look at the first non-blank line after the header.
  local lnum = next_nonblank(buf, start + 1)
  if lnum == 0 then
    return ''
  end
  line = getline(buf, lnum)
  quote, qpos = docstring_quote(line)
  if not quote then
    return ''
  end
  local content = trim(line:sub(qpos + #quote))
  if content == '' then
    lnum = next_nonblank(buf, lnum + 1)
    content = lnum > 0 and trim(getline(buf, lnum)) or ''
  end
  -- Strip a trailing closing quote left on the same line.
  if content:sub(-#quote) == quote then
    content = trim(content:sub(1, -#quote - 1))
  end
  return content
end

--- 'foldtext' entry point; only used when docstring_preview is enabled.
function M.foldtext()
  local buf = api.nvim_get_current_buf()
  local start = vim.v.foldstart
  local base = vim.fn.foldtext()
  if not start or start < 1 or not docstring_preview(buf) then
    return base
  end

  local tick = vim.b[buf].changedtick
  local entry = foldtext_cache[buf]
  if not entry or entry.tick ~= tick then
    entry = { tick = tick, docs = {} }
    foldtext_cache[buf] = entry
  end
  local doc = entry.docs[start]
  if doc == nil then
    doc = docstring_preview_line(buf, start)
    entry.docs[start] = doc
  end

  if doc ~= '' then
    return base .. ' ' .. doc
  end
  return base
end

-- ---------------------------------------------------------------- commands

local function set_buf_option(buf, native, legacy, value)
  vim.b[buf][native] = value and 1 or 0
  if legacy then
    vim.b[buf][legacy] = value and 1 or 0
  end
  M.refresh(buf)
end

local function current_buf()
  return api.nvim_get_current_buf()
end

local function define_commands()
  local cmds = {
    NeoPyfoldEnable = function() M.enable(current_buf()) end,
    NeoPyfoldDisable = function() M.disable(current_buf()) end,
    NeoPyfoldToggle = function() M.toggle(current_buf()) end,
    NeoPyfoldRecache = function() M.refresh(current_buf()) end,
    NeoPyfoldRefresh = function() M.refresh(current_buf()) end,
    NeoPyfoldDocstrings = function(bang)
      set_buf_option(current_buf(), 'neopyfold_fold_docstring', 'SimpylFold_fold_docstring', not bang)
    end,
    NeoPyfoldImports = function(bang)
      set_buf_option(current_buf(), 'neopyfold_fold_import', 'SimpylFold_fold_import', not bang)
    end,
    NeoPyfoldBlanks = function(bang)
      set_buf_option(current_buf(), 'neopyfold_fold_blank', 'SimpylFold_fold_blank', not bang)
    end,
    NeoPyfoldPreview = function(bang)
      set_buf_option(current_buf(), 'neopyfold_docstring_preview', 'SimpylFold_docstring_preview', not bang)
    end,
  }

  for name, fn in pairs(cmds) do
    vim.api.nvim_create_user_command(name, function(opts)
      fn(opts.bang)
    end, { bang = true, force = true, desc = 'NeoPyfold: ' .. name })
  end

  -- SimpylFold command aliases for a drop-in replacement.
  if vim.fn.exists(':SimpylFoldDocstrings') == 0 then
    vim.api.nvim_create_user_command('SimpylFoldDocstrings', function(opts)
      set_buf_option(current_buf(), 'neopyfold_fold_docstring', 'SimpylFold_fold_docstring', not opts.bang)
    end, { bang = true, force = true, desc = 'NeoPyfold: toggle docstring folding' })
  end
  if vim.fn.exists(':SimpylFoldImports') == 0 then
    vim.api.nvim_create_user_command('SimpylFoldImports', function(opts)
      set_buf_option(current_buf(), 'neopyfold_fold_import', 'SimpylFold_fold_import', not opts.bang)
    end, { bang = true, force = true, desc = 'NeoPyfold: toggle import folding' })
  end
  if vim.fn.exists(':SimpylFoldRecache') == 0 then
    vim.api.nvim_create_user_command('SimpylFoldRecache', function()
      M.refresh(current_buf())
    end, { force = true, desc = 'NeoPyfold: recache folds' })
  end
end

-- --------------------------------------------------------------- autocmds

local function filetype_enabled(ft)
  for _, pattern in ipairs(M.config.filetypes) do
    if ft == pattern or vim.fn.match(ft, pattern) >= 0 then
      return true
    end
  end
  return false
end

local function setup_autocmds()
  local group = api.nvim_create_augroup(AUGROUP, { clear = true })

  api.nvim_create_autocmd('FileType', {
    group = group,
    pattern = M.config.filetypes,
    callback = function(args)
      if not M.config.enabled then
        return
      end
      if vim.b[args.buf].neopyfold_disabled then
        return
      end
      if not filetype_enabled(vim.bo[args.buf].filetype) then
        return
      end
      M.enable(args.buf)
    end,
    desc = 'NeoPyfold: enable Python folding',
  })

  api.nvim_create_autocmd('FileType', {
    group = group,
    callback = function(args)
      if caches[args.buf] and not filetype_enabled(vim.bo[args.buf].filetype) then
        M.disable(args.buf, { explicit = false })
      end
    end,
    desc = 'NeoPyfold: disable when the filetype changes away',
  })

  api.nvim_create_autocmd('BufLeave', {
    group = group,
    callback = function(args)
      local win = api.nvim_get_current_win()
      if window_current[win] == args.buf then
        -- Restore before Neovim snapshots this buffer's window options.
        restore_window(args.buf, win)
        window_current[win] = nil
      end
    end,
    desc = 'NeoPyfold: restore window options when leaving a buffer',
  })

  api.nvim_create_autocmd('WinEnter', {
    group = group,
    callback = function()
      if not M.config.enabled then
        return
      end
      local win = api.nvim_get_current_win()
      local buf = api.nvim_win_get_buf(win)
      if caches[buf] then
        local prev = window_current[win]
        if prev and prev ~= buf then
          restore_window(prev, win)
        end
        if window_current[win] ~= buf then
          window_current[win] = buf
          apply_window(buf, win)
        end
      else
        local prev = window_current[win]
        if prev and prev ~= buf then
          restore_window(prev, win)
          window_current[win] = nil
        end
        restore_window(buf, win)
      end
    end,
    desc = 'NeoPyfold: manage folds in newly entered windows',
  })

  api.nvim_create_autocmd('BufWinEnter', {
    group = group,
    callback = function(args)
      if not M.config.enabled then
        return
      end
      local win = api.nvim_get_current_win()
      local prev = window_current[win]
      if prev and prev ~= args.buf then
        restore_window(prev, win)
      end
      window_current[win] = args.buf
      if caches[args.buf] then
        take_over_folds(args.buf)
        vim.schedule(function()
          if caches[args.buf] then
            take_over_folds(args.buf)
          end
        end)
      elseif not vim.b[args.buf].neopyfold_disabled
        and filetype_enabled(vim.bo[args.buf].filetype)
      then
        M.enable(args.buf)
      else
        -- Restore this buffer's saved options if it was previously managed.
        restore_window(args.buf, win)
      end
    end,
    desc = 'NeoPyfold: apply fold options to new windows',
  })

  api.nvim_create_autocmd('BufReadPost', {
    group = group,
    callback = function(args)
      -- Let other BufReadPost lazy-load handlers run first.  Re-scan here too:
      -- older Neovim versions do not have nvim_buf_attach's on_reload, so a
      -- :edit/:checktime must invalidate the cache explicitly.
      vim.schedule(function()
        if M.config.enabled and caches[args.buf] then
          M.refresh(args.buf)
          take_over_folds(args.buf)
        end
      end)
    end,
    desc = 'NeoPyfold: take over and rescan after (re)load',
  })

  api.nvim_create_autocmd('WinClosed', {
    group = group,
    callback = function(args)
      local win = tonumber(args.match)
      if win then
        window_saved[win] = nil
        window_current[win] = nil
      end
    end,
    desc = 'NeoPyfold: forget closed windows',
  })

  api.nvim_create_autocmd('User', {
    group = group,
    pattern = 'VeryLazy',
    callback = function()
      for buf in pairs(caches) do
        take_over_folds(buf)
      end
    end,
    desc = 'NeoPyfold: take over after very-lazy folding plugins load',
  })

  api.nvim_create_autocmd('OptionSet', {
    group = group,
    pattern = { 'tabstop', 'shiftwidth', 'softtabstop' },
    callback = function(args)
      if caches[args.buf] then
        M.refresh(args.buf)
      end
    end,
    desc = 'NeoPyfold: re-scan when indentation options change',
  })
end

--- Configure NeoPyfold.  Options are merged into the defaults and applied to
--- existing matching buffers.
function M.setup(opts)
  if opts then
    M.config = vim.tbl_extend('force', M.config, opts)
  end
  if type(M.config.filetypes) == 'string' then
    M.config.filetypes = { M.config.filetypes }
  end
  for _, key in ipairs({
    'enabled', 'fold_docstring', 'fold_import', 'fold_blank',
    'docstring_preview', 'handle_ufo',
  }) do
    M.config[key] = M.config[key] == true or M.config[key] == 1
  end

  define_commands()
  setup_autocmds()

  local wanted = {}
  for buf in pairs(caches) do
    wanted[#wanted + 1] = buf
  end

  if not M.config.enabled then
    for _, buf in ipairs(wanted) do
      M.disable(buf, { explicit = false })
    end
    return M
  end

  for _, buf in ipairs(wanted) do
    if api.nvim_buf_is_loaded(buf) and not filetype_enabled(vim.bo[buf].filetype) then
      M.disable(buf, { explicit = false })
    end
  end
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(buf)
      and not vim.b[buf].neopyfold_disabled
      and filetype_enabled(vim.bo[buf].filetype)
    then
      M.enable(buf)
    end
  end
  return M
end

return M
