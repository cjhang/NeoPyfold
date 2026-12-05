-- NeoPyfold fold-level engine.
--
-- This is a Lua port of SimpylFold's indentation scanner, with two important
-- changes:
--   1. fold levels are cached in plain Lua arrays, so 'foldexpr' is an O(1)
--      lookup instead of running a Vimscript regexp for every line;
--   2. the cache is updated incrementally.  A small checkpoint is stored every
--      few lines; after an edit only the affected region (normally one
--      checkpoint) has to be rescanned.
--
-- Only class/function definitions, docstrings and import blocks are folded.
-- Loops and conditionals are deliberately left alone, exactly like SimpylFold.

local M = {}

local api = vim.api

-- line kinds
local K_BLANK = 1
local K_COMMENT = 2
local K_DEF = 3
local K_STRING = 4

local CHECKPOINT_INTERVAL = 128

local STRING_PREFIX = {
  b = true, B = true, f = true, F = true,
  r = true, R = true, u = true, U = true, t = true, T = true,
}

local unpack = table.unpack or unpack

-- Lua 5.3's table.move is present in modern LuaJIT/Neovim, but keep a tiny
-- fallback for older builds.
local move = table.move or function(src, first, last, target, dst)
  dst = dst or src
  if target > first then
    for i = last, first, -1 do
      dst[target + i - first] = src[i]
    end
  else
    for i = first, last do
      dst[target + i - first] = src[i]
    end
  end
  return dst
end

local function first_nonspace(line)
  return line:find('%S')
end

local function is_comment_at(line, nonspace)
  return nonspace ~= nil and line:byte(nonspace) == 35 -- '#'
end

-- The "solo" ending of a multi-line definition:
--     ):
--     ) -> None:
--     ) -> "a:b":  # comment
local function is_solo_def_end(rest)
  if rest:byte(1) ~= 41 then -- ')'
    return false
  end
  return rest:match('^%)[^#]*:%s*$') ~= nil
    or rest:match('^%)[^#]*:%s*#') ~= nil
end

-- SimpylFold's indent() is integer division of leading spaces by
-- softtabstop/shiftwidth/tabstop, falling back to counting leading tabs when
-- that yields zero.  Keep the same quirk so existing buffers fold identically.
local function indent_level(line, nonspace, ind_spaces, rest)
  local spaces
  if nonspace == 1 then
    spaces = 0
  else
    local p = line:find('[^ ]')
    spaces = p and (p - 1) or #line
  end
  local ind = math.floor(spaces / ind_spaces)
  if ind == 0 then
    ind = #(line:match('^\t*'))
  end
  if is_solo_def_end(rest) then
    ind = ind + 1
  end
  return ind
end

local function is_def(rest, cython)
  if rest:match('^def%s+[%w_]') then
    return true
  end
  if rest:match('^class%s+[%w_]') then
    return true
  end
  if rest:match('^async%s+def%s+[%w_]') then
    return true
  end
  if cython then
    return rest:match('^cdef%s+[%w_]') ~= nil
      or rest:match('^cpdef%s+[%w_]') ~= nil
      or rest:match('^ctypedef%s+[%w_]') ~= nil
      or rest:match('^cdef%s*:') ~= nil
  end
  return rest:match('^if%s+__name__%s*==%s*["\']__main__["\']%s*:') ~= nil
end

-- Used by the docstring heuristic: a string indented under a multi-line def's
-- closing parenthesis is a docstring.
local function is_multi_def_end(line)
  if not line:find(')', 1, true) then
    return false
  end
  return line:match('%)[^#]*:%s*$') ~= nil
    or line:match('%)[^#]*:%s*#') ~= nil
end

-- Find an unescaped occurrence of `needle` in `s`.
local function find_unescaped(s, needle, init)
  local pos = init
  local len = #s
  while pos <= len do
    local i = s:find(needle, pos, true)
    if not i then
      return nil
    end
    local j = i - 1
    local backslashes = 0
    while j >= 1 and s:byte(j) == 92 do -- '\'
      backslashes = backslashes + 1
      j = j - 1
    end
    if backslashes % 2 == 0 then
      return i
    end
    pos = i + 1
  end
  return nil
end

-- Is the byte at `pos` escaped by an odd number of backslashes?
local function is_escaped(s, pos)
  if pos <= 1 or s:byte(pos - 1) ~= 92 then
    return false
  end
  local n = 0
  local j = pos - 1
  while j >= 1 and s:byte(j) == 92 do
    n = n + 1
    j = j - 1
  end
  return n % 2 == 1
end

-- Find the next Python string start at/after `init`.
-- Returns byte offset of the optional prefix, quote offset, and delimiter.
local function next_string_start(line, init)
  local pos = init
  while true do
    local q = line:find('["\']', pos)
    if not q then
      return nil
    end
    if not is_escaped(line, q) then
      local p = q - 1
      local n = 0
      while n < 2 and p >= 1 and STRING_PREFIX[line:sub(p, p)] do
        p = p - 1
        n = n + 1
      end
      local start = p + 1
      local quote = line:sub(q, q)
      local delim = quote
      if line:sub(q, q + 2) == quote .. quote .. quote then
        delim = quote .. quote .. quote
      end
      return start, q, delim
    end
    pos = q + 1
  end
end

-- Scan strings/comment on one physical line.
--
-- `delim` is the delimiter if the line starts inside a string.
-- Returns:
--   delimiter still open at EOL (or nil)
--   text before the first string on this line (or nil)
--   number of explicitly closed strings on this line
local function scan_strings(line, delim)
  local pos = 1
  local cur = delim
  local closed = 0
  local before_first
  local started = false

  if cur then
    local close = find_unescaped(line, cur, 1)
    if not close then
      return cur, nil, 0
    end
    pos = close + #cur
    cur = nil
    closed = 1
  end

  while true do
    local hash = line:find('#', pos, true)
    local start, q, d = next_string_start(line, pos)
    if not start or (hash and q > hash) then
      break
    end

    if not started then
      started = true
      before_first = line:sub(1, start - 1)
    end

    local close = find_unescaped(line, d, q + #d)
    if close then
      closed = closed + 1
      pos = close + #d
    else
      -- A single-quoted string continues to the next line only when this line
      -- ends with a backslash.  Otherwise SimpylFold treats it as closed at EOL
      -- (Python would report a syntax error).
      if #d == 3 or line:sub(-1) == '\\' then
        cur = d
      else
        cur = nil
      end
      break
    end
  end

  return cur, before_first, closed
end

local function is_import_start(rest)
  if rest:sub(1, 6) == 'import' then
    local nxt = rest:sub(7, 7)
    return nxt == '' or nxt:match('%s') ~= nil
  end
  if rest:sub(1, 4) == 'from' then
    local nxt = rest:sub(5, 5)
    return nxt == '' or nxt:match('%s') ~= nil
  end
  return false
end

-- Returns 'paren' or 'backslash' for an import continuation, or nil.
local function import_continuation(line, rest)
  if rest:sub(1, 4) == 'from' then
    local open = line:find('(', 1, true)
    if open and not line:find(')', open + 1, true) then
      return 'paren'
    end
  end
  if line:sub(-1) == '\\' then
    return 'backslash'
  end
  return nil
end

local function import_ended(line, kind)
  if kind == 'paren' then
    return line:match('%)%s*$') ~= nil
  end
  return line:sub(-1) ~= '\\'
end

local function new_state()
  return {
    def_inds = {},        -- indents of enclosing definitions, innermost first
    ind_def = -1,
    in_string = false,
    string_delim = nil,
    docstring_start = -1,
    in_import = false,
    import_end = nil,     -- 'paren' | 'backslash'
    was_import = false,
    all_blank = true,     -- all previous lines blank/comment?
  }
end

local function copy_state(st)
  return {
    def_inds = { unpack(st.def_inds) },
    ind_def = st.ind_def,
    in_string = st.in_string,
    string_delim = st.string_delim,
    docstring_start = st.docstring_start,
    in_import = st.in_import,
    import_end = st.import_end,
    was_import = st.was_import,
    all_blank = st.all_blank,
  }
end

local function state_eq(a, b)
  if a.ind_def ~= b.ind_def
    or a.in_string ~= b.in_string
    or a.string_delim ~= b.string_delim
    or a.docstring_start ~= b.docstring_start
    or a.in_import ~= b.in_import
    or a.import_end ~= b.import_end
    or a.was_import ~= b.was_import
    or a.all_blank ~= b.all_blank
  then
    return false
  end
  local n = #a.def_inds
  if n ~= #b.def_inds then
    return false
  end
  for i = 1, n do
    if a.def_inds[i] ~= b.def_inds[i] then
      return false
    end
  end
  return true
end

-- Adjust preceding blank lines and comments so that they are not swallowed by
-- the fold that begins on the current line (unless fold_blank is enabled).
local function blanks_adj(c, lnum, foldlevel)
  if c.fold_blank then
    return
  end
  local kinds, indents, levels = c.kinds, c.indents, c.levels
  local cur_indent = indents[lnum] or 0
  local prev = lnum - 1
  while prev > 0 do
    local kind = kinds[prev]
    if kind == K_BLANK then
      levels[prev] = foldlevel
    elseif kind == K_COMMENT and (indents[prev] or 0) <= cur_indent then
      levels[prev] = foldlevel
    else
      break
    end
    prev = prev - 1
  end
end

-- Remove the innermost definitions whose indent is >= `ind`; return the
-- remaining (outer) stack.  Stack entries are indents, top first.
local function prune_stack(def_inds, ind)
  for i = 1, #def_inds do
    local stack_ind = def_inds[i]
    if ind == stack_ind then
      local out = {}
      for j = i + 1, #def_inds do
        out[#out + 1] = def_inds[j]
      end
      return out
    elseif ind > stack_ind then
      local out = {}
      for j = i, #def_inds do
        out[#out + 1] = def_inds[j]
      end
      return out
    end
  end
  return {}
end

local function push_top(def_inds, ind)
  table.insert(def_inds, 1, ind)
end

local function pop_top(def_inds)
  table.remove(def_inds, 1)
  return def_inds[1]
end

local function docstring_start_allowed(c, lnum, state, lines)
  if lnum == 1 or state.all_blank then
    return true
  end
  local prev_kind = c.kinds[lnum - 1]
  if prev_kind == K_BLANK or prev_kind == K_COMMENT then
    return false
  end
  if prev_kind == K_DEF then
    return true
  end
  -- A multi-line def ends on the previous line, e.g. "    ) -> None:".
  -- This check only runs at string starts, so the regexp is not hot.
  local prev_line = lines[lnum - 1]
  return prev_line ~= nil and is_multi_def_end(prev_line)
end

local function safe_checkpoint(state, line, nonspace)
  return not state.in_string
    and state.docstring_start == -1
    and nonspace ~= nil
    and not is_comment_at(line, nonspace)
end

--- Scan lines [start, stop) updating the cache.
--- Returns true when it stopped early at a matching checkpoint, plus the last
--- line number that was processed (1-indexed).
local function scan(c, lines, start, stop_line)
  local st
  local cp = c.cps[start]
  if cp then
    local cp_line = lines[start]
    if cp_line and safe_checkpoint(cp, cp_line, first_nonspace(cp_line)) then
      st = copy_state(cp)
    else
      c.cps[start] = nil
      st = new_state()
      start = 1
    end
  else
    st = new_state()
    start = 1
  end

  local n = #lines
  local levels, kinds, indents = c.levels, c.kinds, c.indents
  local ind_spaces = c.ind_spaces
  local cython = c.cython
  local fold_docstring = c.fold_docstring
  local fold_import = c.fold_import
  local def_inds = st.def_inds

  local last_cp = start
  local lnum = start

  while lnum <= n do
    local line = lines[lnum]
    local nonspace = first_nonspace(line)
    local safe = safe_checkpoint(st, line, nonspace)

    -- A checkpoint whose state still matches means the rest of the buffer is
    -- unchanged and already cached.  Only safe checkpoints are usable.
    if stop_line and lnum >= stop_line and safe and c.cps[lnum] and state_eq(st, c.cps[lnum]) then
      return true, lnum - 1
    end

    -- Record checkpoints only before non-blank/non-comment lines that are not
    -- inside a string.  Such lines stop blanks_adj from reaching backwards, so
    -- the checkpoint is a safe resynchronisation point.
    if safe then
      if lnum - last_cp >= CHECKPOINT_INTERVAL
        or (stop_line and lnum >= stop_line and c.cps[lnum])
      then
        c.cps[lnum] = copy_state(st)
        last_cp = lnum
      end
    elseif c.cps[lnum] then
      -- The line changed and is no longer safe as a checkpoint.
      c.cps[lnum] = nil
    end

    -- ---------------------------------------------------------------- strings
    if st.in_string then
      kinds[lnum] = K_STRING
      indents[lnum] = 0
      local foldlevel = #def_inds
      levels[lnum] = foldlevel

      local delim, _, closed = scan_strings(line, st.string_delim)
      if not delim then
        -- Closing line of a string.  If it is the body of a docstring fold,
        -- open the nested docstring fold retroactively.
        if st.docstring_start ~= -1 then
          local doc_level = foldlevel + 1
          levels[st.docstring_start] = '>' .. doc_level
          for i = st.docstring_start + 1, lnum do
            levels[i] = doc_level
          end
          st.docstring_start = -1
        end
        st.in_string = false
        st.string_delim = nil
      elseif closed > 0 then
        -- The old string ended and a new one started on the same line; the
        -- new string is not a docstring candidate.
        st.string_delim = delim
        st.docstring_start = -1
        st.in_string = true
      end
      st.all_blank = false
      lnum = lnum + 1
    else
      -- -------------------------------------------------------------- blanks
      if nonspace == nil then
        kinds[lnum] = K_BLANK
        indents[lnum] = indent_level(line, #line + 1, ind_spaces, '')
        if lnum == n then
          levels[lnum] = 0
          blanks_adj(c, lnum, 0)
        else
          levels[lnum] = #def_inds
        end
        lnum = lnum + 1

      else
        local rest = line:sub(nonspace)
        local ind = indent_level(line, nonspace, ind_spaces, rest)
        indents[lnum] = ind

        -- ------------------------------------------------------------ comments
        if is_comment_at(line, nonspace) then
          kinds[lnum] = K_COMMENT
          local foldlevel = 0
          local stack_len = #def_inds
          for i = 1, stack_len do
            if ind > def_inds[i] then
              foldlevel = stack_len - i + 1
              break
            end
          end
          levels[lnum] = foldlevel
          blanks_adj(c, lnum, foldlevel)
          lnum = lnum + 1

        else
          local def = is_def(rest, cython)

          if def then
            -- ---------------------------------------------------------- defs
            kinds[lnum] = K_DEF
            st.all_blank = false
            if #def_inds == 0 then
              push_top(def_inds, ind)
            elseif ind == st.ind_def then
              def_inds[1] = ind
            elseif ind > st.ind_def then
              push_top(def_inds, ind)
            else
              local pruned = prune_stack(def_inds, ind)
              push_top(pruned, ind)
              def_inds = pruned
              st.def_inds = pruned
            end
            local foldlevel = #def_inds - 1
            st.ind_def = ind
            blanks_adj(c, lnum, foldlevel)
            levels[lnum] = '>' .. (foldlevel + 1)
            lnum = lnum + 1

          else
            -- ------------------------------------------------ ordinary lines
            if #def_inds > 0 then
              if ind == st.ind_def then
                st.ind_def = pop_top(def_inds)
                if st.ind_def == nil then
                  st.ind_def = -1
                end
              elseif ind < st.ind_def then
                def_inds = prune_stack(def_inds, ind)
                st.def_inds = def_inds
                st.ind_def = def_inds[1] or -1
              end
            end
            local foldlevel = #def_inds

            local delim, before_first, closed = scan_strings(line, nil)

            if delim then
              -- A multi-line string starts here.
              kinds[lnum] = K_STRING

              if fold_docstring
                and closed == 0
                and before_first
                and before_first:match('^%s*$')
                and docstring_start_allowed(c, lnum, st, lines)
              then
                st.docstring_start = lnum
              end

              st.all_blank = false
              st.in_string = true
              st.string_delim = delim
              levels[lnum] = foldlevel
              lnum = lnum + 1

            elseif st.in_import then
              -- Continuation line of a parenthesised/backslashed import.
              kinds[lnum] = 0
              st.all_blank = false
              if import_ended(line, st.import_end) then
                st.in_import = false
                st.import_end = nil
              end
              blanks_adj(c, lnum, foldlevel + 1)
              levels[lnum] = foldlevel + 1
              lnum = lnum + 1

            elseif fold_import and is_import_start(rest) then
              -- ------------------------------------------------------- imports
              kinds[lnum] = 0
              st.all_blank = false
              local cont = import_continuation(line, rest)
              if cont then
                st.in_import = true
                st.import_end = cont
              end

              if st.was_import then
                blanks_adj(c, lnum, foldlevel + 1)
                levels[lnum] = foldlevel + 1
              else
                levels[lnum] = '>' .. (foldlevel + 1)
              end
              st.was_import = true
              lnum = lnum + 1

            else
              -- --------------------------------------------------------- normal
              kinds[lnum] = 0
              st.all_blank = false
              st.in_import = false
              st.import_end = nil
              st.was_import = false
              blanks_adj(c, lnum, foldlevel)
              levels[lnum] = foldlevel
              lnum = lnum + 1
            end
          end
        end
      end
    end
  end

  return false, n
end

-- ---------------------------------------------------------------- cache API

local function reset_arrays(c, n)
  c.levels = {}
  c.kinds = {}
  c.indents = {}
  c.n = n
  c.cps = {}
  c.ds = 0
  c.de = n
end

local function mark_full_dirty(c)
  c.cps = {}
  c.ds = 0
  c.de = c.n
end

--- Recompute dirty range of the cache.  `lines` may be provided by the caller
--- to avoid fetching the buffer twice.
function M.update(c, bufnr, lines)
  lines = lines or api.nvim_buf_get_lines(bufnr, 0, -1, true)
  local n = #lines

  if n ~= c.n then
    reset_arrays(c, n)
  end
  if not c.ds then
    return nil
  end

  c.de = math.min(c.de or n, n)
  c.ds = math.min(c.ds or 0, math.max(n - 1, 0))
  if c.de <= c.ds then
    c.de = math.min(n, c.ds + 1)
  end

  -- Pick the latest checkpoint at or before the first dirty line.  The
  -- checkpoint state is the state *before* that line, so it remains valid
  -- when the line itself changed.
  local ds = c.ds
  local start = 1
  local best = 0
  for line in pairs(c.cps) do
    if line <= ds + 1 and line > best then
      best = line
    end
  end
  if best > 0 then
    start = best
  end

  -- stop_line is the first line after the dirty range; levels from there on
  -- are still valid if the scanner state agrees with the checkpoint.
  local stop_line = c.de + 1
  if stop_line > n then
    stop_line = nil
  end

  local _, last = scan(c, lines, start, stop_line)
  local srow = start - 1
  local erow = last or n
  c.ds = nil
  c.de = nil
  return srow, erow
end

--- Invalidate a range after an edit.  `first`, `old_last`, `new_last` are
--- 0-indexed half-open line ranges as passed to on_lines.
function M.on_lines(c, first, old_last, new_last)
  local old_count = old_last - first
  local new_count = new_last - first
  local delta = new_count - old_count
  local n = c.n

  if old_count ~= new_count then
    local src = first + 1 + old_count
    local dst = first + 1 + new_count
    if src <= n then
      move(c.levels, src, n, dst)
      move(c.kinds, src, n, dst)
      move(c.indents, src, n, dst)
    end
    local new_n = n + delta
    for i = new_n + 1, n do
      c.levels[i] = nil
      c.kinds[i] = nil
      c.indents[i] = nil
    end
    for i = first + 1, new_last do
      c.levels[i] = 0
      c.kinds[i] = 0
      c.indents[i] = 0
    end
    c.n = new_n
  end

  -- Shift/drop checkpoints.  A checkpoint at line first+1 has its entry state
  -- before the changed line and is still valid; checkpoints inside the replaced
  -- range are not.
  local cps = c.cps
  local new_cps = {}
  for line, st in pairs(cps) do
    if line <= first then
      new_cps[line] = st
    elseif line > old_last then
      new_cps[line + delta] = st
    end
  end
  c.cps = new_cps

  -- Merge the edit into the dirty range (0-indexed half-open).
  local ds, de = c.ds, c.de
  if not ds then
    ds, de = first, new_last
  else
    if de <= first then
      -- dirty range before edit; include the edit as well
      de = math.max(de, new_last)
    elseif ds >= old_last then
      -- dirty range after edit; shift it and include the edit
      ds = ds + delta
      de = de + delta
      ds = math.min(ds, first)
      de = math.max(de, new_last)
    else
      ds = math.min(ds, first)
      de = math.max(de, new_last)
    end
  end
  if de <= ds then
    de = ds + 1
  end
  c.ds, c.de = ds, de
end

function M.mark_full_dirty(c)
  mark_full_dirty(c)
end

function M.reset_arrays(c, n)
  reset_arrays(c, n)
end

return M
