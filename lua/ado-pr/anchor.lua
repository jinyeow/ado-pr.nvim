-- Map a diffview diff cursor to an Azure DevOps thread anchor.
--
-- ADO line comments carry a `threadContext` of `filePath` + a one-based
-- `line`/`offset` on either the right (new) or left (old) side. Which side is
-- decided by *which diff window the cursor is in* — the user physically picks
-- the pane, so this is a cleaner signal than inferring side from the line type.
--
-- The cobalt gotcha applies: the file-tree cursor's file is NOT the displayed
-- file. `resolve` is fed the FileEntry's own paths (the displayed diff), never a
-- panel selection; `current()` reads those from diffview's `cur_entry`.
local M = {}

-- Convert a Neovim byte-column mark (1-based, as returned by getpos()) to ADO's 1-based
-- UTF-16 code-unit count (ADR-0003). `vim.str_utfindex(line, 'utf-16', byte_col)` counts
-- UTF-16 code units across the character-start bytes within the line's first `byte_col`
-- bytes. For an inclusive col_end, byte_col sits on the target character's leading byte, so
-- the count is exactly that character's 1-based inclusive offset; for col_start (M.resolve),
-- byte_col is passed one byte short of the leading byte so the count is the number of units
-- strictly before it, then the caller adds 1. Not `vim.str_utf_pos`, which counts codepoints
-- and would silently diverge on non-BMP characters.
-- Known gap (per ADR-0003): the local Lua math above is internally consistent for both
-- col_start and col_end (see M.resolve), but ADO's actual non-BMP offset semantics are
-- unverified against a live PR -- that requires a live spike per ADR-0003.
local function utf16_offset(line, byte_col)
  if vim.fn.has('nvim-0.11') == 1 then
    return vim.str_utfindex(line, 'utf-16', byte_col)
  else
    -- Pre-0.11 lacks the 3-arg encoding-name overload; the 2-arg form returns
    -- (utf32_index, utf16_index), so the second value is the one we want.
    local _, utf16 = vim.str_utfindex(line, byte_col)
    return utf16
  end
end

-- Pure resolver. opts:
--   path       new-side repo-relative path (diffview FileEntry.path)
--   oldpath    old-side repo-relative path (FileEntry.oldpath; set ONLY on renames)
--   status     git status letter (FileEntry.status: 'A' added, 'D' deleted, …)
--   winid_a    left/old diff window id
--   winid_b    right/new diff window id
--   cur_win    the currently focused window id
--   line_start one-based first line of the anchor (the cursor line for a plain comment)
--   line_end   one-based last line of the anchor (equal to line_start for a plain comment)
--   explicit_range whether an explicit range/selection was actually given (Neovim's
--              `-range` callback opt: `o.range > 0`) -- NOT whether marks happen to be
--              present. Defaults to true (legacy callers that predate this option keep
--              trusting well-formed marks); pass `false` to force the full-line fallback
--              even when the marks line up, e.g. a plain no-range cursor invocation with
--              marks left over from an earlier selection (issue #63 fixup, finding f1).
--   mark_start { line, col } -- getpos("'<"), col is a 1-based byte column
--   mark_end   { line, col } -- getpos("'>"); col is `v:maxcol` (2147483647) for a
--              linewise (`V`) selection
--   first_line text of the line_start row (needed only when the marks are trusted)
--   last_line  text of the line_end row (needed for col_end, trusted marks or fallback)
-- Returns { filePath = '/rel/path', side = 'right'|'left', line_start, line_end, col_start,
-- col_end }, or nil, err. The anchor is always range-shaped (ADR-0003); a single-line
-- comment is the degenerate case where line_start == line_end, not a separate code path.
--
-- Columns (issue #62): `'<`/`'>` marks are trusted only when both their lines match
-- line_start/line_end -- `-range` fires even with no live visual selection (e.g.
-- `:1,5AdoPrComment`), in which case the marks are stale (leftover from an earlier
-- selection) or unset (line 0). On a mismatch, or with no marks at all, the anchor falls
-- back to the full-line span: col_start = 1, col_end = the line's UTF-16 length.
function M.resolve(opts)
  local side
  if opts.cur_win == opts.winid_b then
    side = 'right'
  elseif opts.cur_win == opts.winid_a then
    side = 'left'
  else
    return nil, 'cursor is not in a diff window (comment from the diff, not the file panel)'
  end

  -- Which sides exist is a STATUS question, not an oldpath one: diffview only
  -- sets oldpath on renames, so a plain modified file's left side is `path`.
  local raw
  if side == 'left' then
    if opts.status == 'A' then
      return nil, 'no left (old) side on an added file'
    end
    raw = opts.oldpath or opts.path
  else
    if opts.status == 'D' then
      return nil, 'no right (new) side on a deleted file'
    end
    raw = opts.path
  end
  if not raw or raw == '' or raw == 'null' then
    return nil, 'no file on the ' .. side .. ' side to anchor to'
  end
  if opts.line_start and opts.line_end and opts.line_start > opts.line_end then
    return nil, 'line_start (' .. opts.line_start .. ') is after line_end (' .. opts.line_end .. ')'
  end

  local filePath = '/' .. raw:gsub('\\', '/'):gsub('^/', '')

  local col_start, col_end
  local marks_valid = opts.explicit_range ~= false
    and opts.mark_start
    and opts.mark_end
    and opts.mark_start.line == opts.line_start
    and opts.mark_end.line == opts.line_end
  if marks_valid then
    local first_line = opts.first_line or ''
    local last_line = opts.last_line or ''
    -- Clamp both ends to the real line length before conversion: a linewise (`V`)
    -- selection sets the end mark's column to `v:maxcol` (2147483647), and an empty
    -- line's mark column can likewise exceed its (zero) length. ADO does not validate
    -- offset against line content, so an unclamped value would fail silently instead
    -- of erroring -- `str_utfindex` itself errors "index out of range" on one.
    -- col_start: count UTF-16 code units strictly BEFORE the start character's leading
    -- byte, then add 1 -- the round-up form below is correct for an inclusive col_end but
    -- would land col_start one UTF-16 code unit past a non-BMP leading character (f2).
    local start_byte_col = math.min(opts.mark_start.col, #first_line)
    col_start = utf16_offset(first_line, math.max(start_byte_col - 1, 0)) + 1
    col_end = utf16_offset(last_line, math.min(opts.mark_end.col, #last_line))
  else
    local last_line = opts.last_line or ''
    col_start = 1
    col_end = utf16_offset(last_line, #last_line)
  end
  -- offset: 0 is rejected outright by the REST API (ADR-0003); an empty line has no
  -- character to anchor to, but 1 is the closest valid value, not a hard error.
  col_start = math.max(col_start, 1)
  col_end = math.max(col_end, 1)

  return {
    filePath = filePath,
    side = side,
    line_start = opts.line_start,
    line_end = opts.line_end,
    col_start = col_start,
    col_end = col_end,
  }
end

-- Adapter: read the active diffview view (via ado-pr.diffview_state) and
-- resolve the cursor/range. Untested (thin glue over diffview internals); validated
-- by smoke test. Keep logic in `resolve`, above.
-- range: { line_start, line_end, explicit } -- line_start/line_end are the command's
-- o.line1/o.line2 -- Neovim's `-range` on a user command defaults these to the cursor line
-- when no range was given, so a plain `:AdoPrComment` and a `:'<,'>AdoPrComment` both flow
-- through the same call shape (ADR-0003). `explicit` is the command's `o.range > 0` --
-- whether an explicit range/selection was actually given, as opposed to line_start/line_end
-- merely defaulting to the cursor line (issue #63 fixup, finding f1).
function M.current(range)
  local diffview_state = require('ado-pr.diffview_state')
  local state, err = diffview_state.current()
  if not state then
    return nil, err
  end
  local windows = state.windows

  -- '<'/'>' persist independently of -range and could otherwise be mistaken for a live
  -- selection; only read them when an explicit range was actually given, so a plain
  -- no-range invocation never even sees stale marks left over from an earlier selection.
  local mark_start, mark_end, first_line, last_line
  if range then
    first_line = vim.fn.getline(range.line_start)
    last_line = vim.fn.getline(range.line_end)
    if range.explicit then
      local ms = vim.fn.getpos("'<")
      local me = vim.fn.getpos("'>")
      mark_start = { line = ms[2], col = ms[3] }
      mark_end = { line = me[2], col = me[3] }
    end
  end

  return M.resolve({
    path = state.entry.path,
    oldpath = state.entry.oldpath,
    status = state.entry.status,
    winid_a = windows.a and windows.a.winid,
    winid_b = windows.b and windows.b.winid,
    cur_win = vim.api.nvim_get_current_win(),
    line_start = range and range.line_start,
    line_end = range and range.line_end,
    explicit_range = range and range.explicit,
    mark_start = mark_start,
    mark_end = mark_end,
    first_line = first_line,
    last_line = last_line,
  })
end

return M
