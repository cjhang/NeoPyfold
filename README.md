# NeoPyfold

Fast, correct Python folding for Neovim, in Lua.

NeoPyfold is a drop-in replacement for
[SimpylFold](https://github.com/tmhedberg/SimpylFold). It folds class and
function definitions (including `async def`, Cython definitions, and the
`if __name__ == "__main__":` guard), optionally folds docstrings and import
blocks, and deliberately leaves loops and conditionals alone.

The important difference is speed: fold levels are computed once into Lua
arrays, so `foldexpr` is an O(1) lookup instead of a Vimscript regexp per line.
Edits are handled incrementally through checkpoints, so only a small region is
rescanned.

## Features

- Folds `class`, `def`, `async def`, Cython `cdef`/`cpdef`/`ctypedef`, and
  `if __name__ == "__main__":`.
- Does **not** fold loops, `if` blocks, `with`, `try`, etc.
- Optional multi-line docstring folds (same rules as SimpylFold).
- Optional import-block folding, including parenthesised and backslash
  continuations.
- Optional trailing blank-line folding.
- Optional docstring preview in the fold text.
- Parser-free: no Tree-sitter parser, LSP, or external dependency required.
- Incremental cache: normally about one checkpoint (128 lines) is rescanned
  after an edit.
- Per-window fold options are applied to new windows automatically and restored
  when a window shows a different buffer.
- Explicit `:NeoPyfoldDisable` is remembered across buffer/window switches.
- Legacy `g:SimpylFold_*` / `b:SimpylFold_*` options and commands are honored.

## Requirements

- Neovim 0.9 or newer (tested on 0.12.6).
- No dependencies.

## Installation

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
  'cjhang/NeoPyfold',
  ft = { 'python', 'cython', 'pyrex' },
  opts = {},
}
```

For local development:

```lua
{
  dir = '~/work/tmp/NeoPyfold',
  ft = { 'python', 'cython', 'pyrex' },
  opts = {},
}
```

With `packadd` / native packages, place the repository on `runtimepath`.
The plugin enables itself for the configured filetypes.

## Configuration

No configuration is required. Call `setup()` to change defaults:

```lua
require('neopyfold').setup({
  enabled = true,
  fold_docstring = true,     -- fold multi-line docstrings
  fold_import = true,        -- fold import blocks
  fold_blank = false,        -- keep trailing blank lines inside folds
  docstring_preview = false, -- append first docstring line to fold text
  filetypes = { 'python', 'cython', 'pyrex' },
  handle_ufo = true,         -- detach nvim-ufo from NeoPyfold buffers
})
```

Options can also be set as globals or buffer-locals. Native names take
precedence over SimpylFold-compatible names:

| Native                         | SimpylFold-compatible            | Default |
| ------------------------------ | -------------------------------- | ------- |
| `g:neopyfold_fold_docstring`   | `g:SimpylFold_fold_docstring`    | `1`     |
| `g:neopyfold_fold_import`      | `g:SimpylFold_fold_import`       | `1`     |
| `g:neopyfold_fold_blank`       | `g:SimpylFold_fold_blank`        | `0`     |
| `g:neopyfold_docstring_preview`| `g:SimpylFold_docstring_preview` | `0`     |

The same names work as `b:` variables for per-buffer overrides. For example:

```vim
let g:SimpylFold_docstring_preview = 1
```

or, for one buffer:

```lua
vim.b.neopyfold_fold_import = 0
require('neopyfold').refresh()
```

Indentation is interpreted like SimpylFold does: leading spaces divided by
`softtabstop` (or `shiftwidth` when `softtabstop < 0`, otherwise `tabstop`),
falling back to counting leading tabs. Changing one of those options triggers a
refresh automatically.

## Commands

All commands are buffer-local in effect.

| Command                   | Description                                  |
| ------------------------- | -------------------------------------------- |
| `:NeoPyfoldEnable`        | Enable NeoPyfold for the current buffer      |
| `:NeoPyfoldDisable`       | Disable and restore the window's fold options|
| `:NeoPyfoldToggle`        | Toggle NeoPyfold                             |
| `:NeoPyfoldRecache`       | Recompute and refresh folds                  |
| `:NeoPyfoldRefresh`       | Alias for `:NeoPyfoldRecache`                |
| `:NeoPyfoldDocstrings[!]` | Enable/disable docstring folds               |
| `:NeoPyfoldImports[!]`    | Enable/disable import folds                  |
| `:NeoPyfoldBlanks[!]`     | Enable/disable blank-line folding            |
| `:NeoPyfoldPreview[!]`    | Enable/disable docstring preview             |

SimpylFold-compatible aliases are also defined when the original plugin is not
loaded: `:SimpylFoldDocstrings[!]`, `:SimpylFoldImports[!]`, and
`:SimpylFoldRecache`.

Use normal Vim fold commands: `zc`, `zo`, `za`, `zR`, `zM`, etc.

## nvim-ufo and other folding frontends

NeoPyfold owns `foldmethod`, `foldexpr`, and `foldtext` for its buffers. If
`nvim-ufo` is already loaded, NeoPyfold detaches the buffer from ufo
(`handle_ufo = true`, the default), because the two otherwise fight over
`foldmethod` and `foldtext`.

If you prefer to keep ufo loaded and only use it for other filetypes, this is
already handled. If you want ufo to manage Python too, disable NeoPyfold for
Python or set `handle_ufo = false` and configure ufo's `provider_selector` to
return `{}` for Python, with `override_foldtext = false`.

## How it works

- `lua/neopyfold/engine.lua` is a line scanner ported from SimpylFold. It
  produces one cached fold-level entry per line (`levels`), plus metadata for
  blank/comment/def/string lines.
- Every 128 lines the scanner stores a small checkpoint of its state
  (definition stack, string state, import state). After an edit, `on_lines`
  splices the cache and marks a dirty range; the next update resumes from a
  checkpoint and stops as soon as a checkpoint's state matches again.
- `foldexpr` returns a cached number or `'>N'` string. It is a constant-time
  array lookup.
- After a cache update, NeoPyfold calls Neovim's internal `_foldupdate()` (the
  same entry point used by `vim.treesitter.foldexpr()`) for the recomputed
  range, so fold levels stay in sync even when a definition edit changes levels
  far below the cursor.
- No Vimscript functions, regexp engine calls, or per-line `getline()` calls are
  used in the hot path.

## Differences from SimpylFold

Behavior is intentionally compatible, including the indentation quirks and
blank/comment adjustment. A few bugs are fixed:

- A top-level expression after a function/class no longer aborts the cache
  (SimpylFold's `defs_stack` can be popped to empty and then indexed).
- Quotes inside comments no longer start fake multi-line strings.
- Import detection requires an `import`/`from` word boundary, so
  `important = 1` is not treated as an import.
- Neovim's fold updates are explicitly flushed for the recomputed range.

## Performance

Measured with `tests/benchmark.lua` on the development machine (Neovim 0.12.6,
LuaJIT), on a generated 65,005-line Python file:

| Operation                              | Time     |
| -------------------------------------- | -------- |
| Initial full scan                      | ~23 ms   |
| `foldexpr` dispatch for all 65k lines  | ~1.3 ms  |
| Full rebuild                           | ~20 ms   |
| Incremental edit update (100x)         | ~1.5 ms  |
| Original SimpylFold scan (per line)    | ~2.9 s   |

The speedup comes from caching, LuaJIT, and avoiding the Vimscript expression
engine. The incremental path is normally dominated by fetching the buffer lines,
not by scanning.

## Testing

```sh
tests/run.sh          # correctness tests
tests/run.sh --bench  # also print benchmark numbers
```

The tests run in headless Neovim and cover fold-level conformance, fold text,
window/buffer switching, incremental-vs-full cache equivalence under random
edits, and performance.

## License

NeoPyfold is based on the SimpylFold algorithm. See `LICENSE` for the original
SimpylFold copyright and the NeoPyfold license.
