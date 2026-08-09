-- Pure-logic tests for ado-pr.anchor.resolve — the diffview-cursor → ADO thread
-- anchor mapping. Run headless: `nvim --headless -l tests/anchor_spec.lua`.
-- No test framework: a tiny assert harness (plenary is not a dependency).
package.path = './lua/?.lua;./lua/?/init.lua;' .. package.path

local anchor = require('ado-pr.anchor')

local failures, count = {}, 0
local function ok(cond, name, detail)
  count = count + 1
  if not cond then
    table.insert(failures, name .. (detail and ('  (' .. detail .. ')') or ''))
  end
end
local function eq(a, b, name)
  ok(vim.deep_equal(a, b), name, vim.inspect(a) .. ' ~= ' .. vim.inspect(b))
end

-- Cursor in the RIGHT (new) window anchors on the new path, right side. A plain cursor
-- comment is the degenerate range where line_start == line_end (ADR-0003).
do
  local a, err = anchor.resolve({
    path = 'src/foo.lua',
    oldpath = 'src/foo.lua',
    winid_a = 1000,
    winid_b = 1001,
    cur_win = 1001,
    line_start = 42,
    line_end = 42,
    last_line = 'x',
  })
  ok(a and not err, 'right: no error', err)
  eq(a, { filePath = '/src/foo.lua', side = 'right', line_start = 42, line_end = 42, col_start = 1, col_end = 1 }, 'right: anchor')
end

-- Cursor in the LEFT (old) window anchors on the old path, left side.
do
  local a = anchor.resolve({
    path = 'src/foo.lua',
    oldpath = 'src/foo.lua',
    winid_a = 1000,
    winid_b = 1001,
    cur_win = 1000,
    line_start = 7,
    line_end = 7,
    last_line = 'x',
  })
  eq(a, { filePath = '/src/foo.lua', side = 'left', line_start = 7, line_end = 7, col_start = 1, col_end = 1 }, 'left: anchor')
end

-- A visual-selection range spanning lines posts one thread with the correct start/end,
-- not one thread per line (issue #61 acceptance criterion).
do
  local a = anchor.resolve({
    path = 'src/foo.lua',
    oldpath = 'src/foo.lua',
    winid_a = 1000,
    winid_b = 1001,
    cur_win = 1001,
    line_start = 10,
    line_end = 15,
    last_line = 'x',
  })
  eq(a, { filePath = '/src/foo.lua', side = 'right', line_start = 10, line_end = 15, col_start = 1, col_end = 1 }, 'range: anchor spans the selection')
end

-- A rename keeps each side on its own path.
do
  local a = anchor.resolve({
    path = 'src/new.lua',
    oldpath = 'src/old.lua',
    winid_a = 1000,
    winid_b = 1001,
    cur_win = 1000,
    line_start = 3,
    line_end = 3,
    last_line = 'x',
  })
  eq(a, { filePath = '/src/old.lua', side = 'left', line_start = 3, line_end = 3, col_start = 1, col_end = 1 }, 'rename left uses oldpath')
end

-- Windows-style backslashes normalize to forward slashes; no double leading slash.
do
  local a = anchor.resolve({
    path = 'src\\a\\b.lua',
    oldpath = nil,
    winid_a = 1000,
    winid_b = 1001,
    cur_win = 1001,
    line_start = 1,
    line_end = 1,
    last_line = 'x',
  })
  eq(a, { filePath = '/src/a/b.lua', side = 'right', line_start = 1, line_end = 1, col_start = 1, col_end = 1 }, 'backslash normalized')
end

-- Cursor outside both diff windows (e.g. the file panel) is an error, not a guess.
do
  local a, err = anchor.resolve({
    path = 'src/foo.lua',
    oldpath = 'src/foo.lua',
    winid_a = 1000,
    winid_b = 1001,
    cur_win = 1234,
    line_start = 5,
    line_end = 5,
  })
  ok(a == nil and err ~= nil, 'panel cursor: rejected', tostring(err))
end

-- Left side of a plain MODIFIED file: diffview only sets oldpath on renames, so
-- nil oldpath falls back to path (found live: every left-pane comment on a
-- modified file errored 'no file on the left side').
do
  local a, err = anchor.resolve({
    path = 'src/foo.lua',
    oldpath = nil,
    status = 'M',
    winid_a = 1000,
    winid_b = 1001,
    cur_win = 1000,
    line_start = 9,
    line_end = 9,
    last_line = 'x',
  })
  ok(a and not err, 'modified left: no error', err)
  eq(a, { filePath = '/src/foo.lua', side = 'left', line_start = 9, line_end = 9, col_start = 1, col_end = 1 }, 'modified left falls back to path')
end

-- Left side of an ADDED file is an error — added-ness is status, not nil oldpath.
do
  local a, err = anchor.resolve({
    path = 'src/added.lua',
    oldpath = nil,
    status = 'A',
    winid_a = 1000,
    winid_b = 1001,
    cur_win = 1000,
    line_start = 5,
    line_end = 5,
  })
  ok(a == nil and err ~= nil, 'added file left side: rejected', tostring(err))
end

-- Right side of a DELETED file is an error — no new side exists.
do
  local a, err = anchor.resolve({
    path = 'src/deleted.lua',
    oldpath = nil,
    status = 'D',
    winid_a = 1000,
    winid_b = 1001,
    cur_win = 1001,
    line_start = 5,
    line_end = 5,
  })
  ok(a == nil and err ~= nil, 'deleted file right side: rejected', tostring(err))
end

-- Left side of a DELETED file resolves normally — a deleted file is left-side ONLY, which
-- is why an active diff-base override makes it entirely uncommentable (issue #54).
do
  local a, err = anchor.resolve({
    path = 'src/deleted.lua',
    oldpath = nil,
    status = 'D',
    winid_a = 1000,
    winid_b = 1001,
    cur_win = 1000,
    line_start = 4,
    line_end = 4,
    last_line = 'x',
  })
  ok(a and not err, 'deleted left: no error', err)
  eq(a, { filePath = '/src/deleted.lua', side = 'left', line_start = 4, line_end = 4, col_start = 1, col_end = 1 }, 'deleted file left side: side is left')
end

-- A "null" path sentinel (diffview's deleted-side marker) is an error.
do
  local a, err = anchor.resolve({
    path = 'null',
    oldpath = 'src/deleted.lua',
    winid_a = 1000,
    winid_b = 1001,
    cur_win = 1001,
    line_start = 5,
    line_end = 5,
  })
  ok(a == nil and err ~= nil, 'null right path: rejected', tostring(err))
end

-- A reversed range (line_start > line_end) is an error, not a silently-posted reversed span.
do
  local a, err = anchor.resolve({
    path = 'src/foo.lua',
    oldpath = 'src/foo.lua',
    winid_a = 1000,
    winid_b = 1001,
    cur_win = 1001,
    line_start = 15,
    line_end = 10,
  })
  ok(a == nil and err ~= nil, 'reversed range: rejected', tostring(err))
end

-- No marks at all (a plain cursor comment, no visual selection) falls back to the
-- full-line column span -- col_start = 1, col_end = the line's UTF-16 length (#61 behavior,
-- now expressed as real columns instead of az.lua's old offset=1/1 placeholder).
do
  local a = anchor.resolve({
    path = 'src/foo.lua',
    oldpath = 'src/foo.lua',
    winid_a = 1000,
    winid_b = 1001,
    cur_win = 1001,
    line_start = 5,
    line_end = 5,
    last_line = 'hello',
  })
  eq(a.col_start, 1, 'no marks: col_start is 1')
  eq(a.col_end, 5, 'no marks: col_end is full line length')
end

-- Issue #62: a charwise visual selection starting/ending mid-line anchors to exactly
-- those characters -- mark columns matching line_start/line_end are trusted.
do
  local a = anchor.resolve({
    path = 'src/foo.lua',
    oldpath = 'src/foo.lua',
    winid_a = 1000,
    winid_b = 1001,
    cur_win = 1001,
    line_start = 5,
    line_end = 5,
    mark_start = { line = 5, col = 2 },
    mark_end = { line = 5, col = 4 },
    first_line = 'hello',
    last_line = 'hello',
  })
  eq(a.col_start, 2, 'mid-line: col_start from mark')
  eq(a.col_end, 4, 'mid-line: col_end from mark')
end

-- A multi-line charwise selection uses the start mark's column on the first line and
-- the end mark's column on the last line, independently.
do
  local a = anchor.resolve({
    path = 'src/foo.lua',
    oldpath = 'src/foo.lua',
    winid_a = 1000,
    winid_b = 1001,
    cur_win = 1001,
    line_start = 5,
    line_end = 7,
    mark_start = { line = 5, col = 3 },
    mark_end = { line = 7, col = 2 },
    first_line = 'hello world',
    last_line = 'goodbye',
  })
  eq(a.col_start, 3, 'multi-line: col_start from start mark')
  eq(a.col_end, 2, 'multi-line: col_end from end mark')
end

-- Issue #62: mark-staleness fallback -- `:1,5AdoPrComment` typed directly (no live
-- visual selection) has marks left over from a previous, unrelated selection. When the
-- marks' lines don't match line_start/line_end, they are untrusted entirely and the
-- anchor falls back to the full-line span, not a garbage sub-line offset.
do
  local a = anchor.resolve({
    path = 'src/foo.lua',
    oldpath = 'src/foo.lua',
    winid_a = 1000,
    winid_b = 1001,
    cur_win = 1001,
    line_start = 1,
    line_end = 5,
    mark_start = { line = 20, col = 3 }, -- stale: leftover from an earlier selection
    mark_end = { line = 25, col = 8 },
    first_line = 'line one',
    last_line = 'line five here',
  })
  eq(a.col_start, 1, 'stale marks: col_start falls back to 1')
  eq(a.col_end, 14, 'stale marks: col_end falls back to full line length')
end

-- Issue #62: unset marks (getpos returns line 0) are equally untrusted -- line 0 never
-- matches a real line_start/line_end, so this is the same fallback path as staleness.
do
  local a = anchor.resolve({
    path = 'src/foo.lua',
    oldpath = 'src/foo.lua',
    winid_a = 1000,
    winid_b = 1001,
    cur_win = 1001,
    line_start = 5,
    line_end = 5,
    mark_start = { line = 0, col = 0 },
    mark_end = { line = 0, col = 0 },
    last_line = 'hello',
  })
  eq(a.col_start, 1, 'unset marks: col_start falls back to 1')
  eq(a.col_end, 5, 'unset marks: col_end falls back to full line length')
end

-- Issue #62: a linewise (`V`) visual selection sets the end mark's column to `v:maxcol`
-- (2147483647). Passed through unclamped this would send ADO a nonsense offset (the API
-- accepts it silently, per ADR-0003); clamped, it posts the full line instead.
do
  local a = anchor.resolve({
    path = 'src/foo.lua',
    oldpath = 'src/foo.lua',
    winid_a = 1000,
    winid_b = 1001,
    cur_win = 1001,
    line_start = 3,
    line_end = 3,
    mark_start = { line = 3, col = 1 },
    mark_end = { line = 3, col = 2147483647 },
    first_line = 'hello',
    last_line = 'hello',
  })
  eq(a.col_start, 1, 'v:maxcol clamp: col_start unaffected')
  eq(a.col_end, 5, 'v:maxcol clamp: col_end clamped to real line length')
end

-- Issue #62: byte->UTF-16 column conversion. 'café' has a 2-byte UTF-8 char (é) in the
-- Basic Multilingual Plane -- 1 UTF-16 code unit, not the 2 UTF-8 bytes it occupies.
-- Selecting through 'é' (byte col 4, its leading byte) must offset to UTF-16 index 4,
-- not the byte column.
do
  local a = anchor.resolve({
    path = 'src/foo.lua',
    oldpath = 'src/foo.lua',
    winid_a = 1000,
    winid_b = 1001,
    cur_win = 1001,
    line_start = 2,
    line_end = 2,
    mark_start = { line = 2, col = 1 },
    mark_end = { line = 2, col = 4 }, -- byte column of 'é' (c=1,a=2,f=3,é=4)
    first_line = 'café',
    last_line = 'café',
  })
  eq(a.col_start, 1, 'utf-16 conversion: col_start (ascii) unaffected')
  eq(a.col_end, 4, 'utf-16 conversion: col_end is the UTF-16 index, not the byte column')
end

-- Neovim <0.11 lacks the 3-arg `vim.str_utfindex(s, 'utf-16', idx)` overload (#63);
-- `utf16_offset` falls back to the 2-arg form there. Force that path by stubbing
-- `vim.fn.has('nvim-0.11')` to 0 and confirm the UTF-16 conversion still matches the
-- >=0.11 path's result for the same BMP multi-byte input ('café').
do
  local real_has = vim.fn.has
  vim.fn.has = function(feature)
    if feature == 'nvim-0.11' then
      return 0
    end
    return real_has(feature)
  end

  local a = anchor.resolve({
    path = 'src/foo.lua',
    oldpath = 'src/foo.lua',
    winid_a = 1000,
    winid_b = 1001,
    cur_win = 1001,
    line_start = 2,
    line_end = 2,
    mark_start = { line = 2, col = 1 },
    mark_end = { line = 2, col = 4 }, -- byte column of 'é' (c=1,a=2,f=3,é=4)
    first_line = 'café',
    last_line = 'café',
  })

  vim.fn.has = real_has

  eq(a.col_start, 1, 'pre-0.11 fallback: col_start (ascii) unaffected')
  eq(a.col_end, 4, 'pre-0.11 fallback: col_end is the UTF-16 index, not the byte column')
end

-- An empty line in the fallback path (no/stale marks) must not send ADO offset 0 --
-- rejected outright by the REST API (ADR-0003 Context). 1 is the closest valid value.
do
  local a = anchor.resolve({
    path = 'src/foo.lua',
    oldpath = 'src/foo.lua',
    winid_a = 1000,
    winid_b = 1001,
    cur_win = 1001,
    line_start = 6,
    line_end = 6,
    last_line = '',
  })
  eq(a.col_start, 1, 'empty line fallback: col_start floored at 1')
  eq(a.col_end, 1, 'empty line fallback: col_end floored at 1, not 0')
end

-- An empty line inside a trusted selection must not crash `str_utfindex` (it errors
-- "index out of range" on any index past an empty string's zero length) and must not
-- send ADO offset 0 either.
do
  local ok_resolve, a = pcall(anchor.resolve, {
    path = 'src/foo.lua',
    oldpath = 'src/foo.lua',
    winid_a = 1000,
    winid_b = 1001,
    cur_win = 1001,
    line_start = 6,
    line_end = 6,
    mark_start = { line = 6, col = 1 },
    mark_end = { line = 6, col = 1 },
    first_line = '',
    last_line = '',
  })
  ok(ok_resolve, 'empty line selection: does not error', tostring(a))
  if ok_resolve then
    eq(a.col_start, 1, 'empty line selection: col_start floored at 1')
    eq(a.col_end, 1, 'empty line selection: col_end floored at 1, not 0')
  end
end

-- Finding f1 (#63 fixup): a plain, non-visual `:AdoPrComment` gives no explicit range
-- (Neovim's `-range` callback opt reports `o.range == 0`), even when '<'/'>' marks happen
-- to still sit on the same line from an earlier, unrelated visual selection. Without a
-- signal that an explicit range was actually given, marks_valid trusted them on
-- line-equality alone. `explicit_range = false` must force the full-line fallback
-- regardless of matching mark lines.
do
  local a = anchor.resolve({
    path = 'src/foo.lua',
    oldpath = 'src/foo.lua',
    winid_a = 1000,
    winid_b = 1001,
    cur_win = 1001,
    line_start = 9,
    line_end = 9,
    explicit_range = false,
    mark_start = { line = 9, col = 3 },
    mark_end = { line = 9, col = 7 },
    first_line = 'hello world',
    last_line = 'hello world',
  })
  eq(a.col_start, 1, 'no explicit range: col_start falls back to 1 despite matching stale marks')
  eq(a.col_end, 11, 'no explicit range: col_end falls back to full line length despite matching stale marks')
end

-- Finding f5: the AND-condition branch of marks_valid where only ONE mark's line matches
-- line_start/line_end is untested elsewhere -- both prior staleness tests mismatch BOTH
-- marks. A partial match must still untrust the whole pair and fall back to the full-line
-- span on both ends.
do
  local a = anchor.resolve({
    path = 'src/foo.lua',
    oldpath = 'src/foo.lua',
    winid_a = 1000,
    winid_b = 1001,
    cur_win = 1001,
    line_start = 5,
    line_end = 5,
    mark_start = { line = 5, col = 3 }, -- matches line_start
    mark_end = { line = 9, col = 7 }, -- stale: does not match line_end
    first_line = 'hello',
    last_line = 'hello',
  })
  eq(a.col_start, 1, 'partial mark match (start matches, end stale): col_start falls back to 1')
  eq(a.col_end, 5, 'partial mark match (start matches, end stale): col_end falls back to full line length')
end

do
  local a = anchor.resolve({
    path = 'src/foo.lua',
    oldpath = 'src/foo.lua',
    winid_a = 1000,
    winid_b = 1001,
    cur_win = 1001,
    line_start = 5,
    line_end = 5,
    mark_start = { line = 1, col = 3 }, -- stale: does not match line_start
    mark_end = { line = 5, col = 7 }, -- matches line_end
    first_line = 'hello',
    last_line = 'hello',
  })
  eq(a.col_start, 1, 'partial mark match (start stale, end matches): col_start falls back to 1')
  eq(a.col_end, 5, 'partial mark match (start stale, end matches): col_end falls back to full line length')
end

-- Finding f2: col_start on a non-BMP (surrogate-pair) leading character must land at the
-- character's start, not one UTF-16 code unit past it. The round-up conversion that's
-- correct for an inclusive col_end over-shoots col_start. 😀 is a 4-byte UTF-8 / 2-UTF-16-
-- unit character; marking its leading byte (col 1) must give col_start == 1.
do
  local a = anchor.resolve({
    path = 'src/foo.lua',
    oldpath = 'src/foo.lua',
    winid_a = 1000,
    winid_b = 1001,
    cur_win = 1001,
    line_start = 2,
    line_end = 2,
    mark_start = { line = 2, col = 1 },
    mark_end = { line = 2, col = 1 },
    first_line = '\240\159\152\128abc',
    last_line = '\240\159\152\128abc',
  })
  eq(a.col_start, 1, 'non-BMP leading char: col_start lands at the character start')
end

-- Finding f6: col_start on a multi-byte BMP character's leading byte (é, 2-byte UTF-8,
-- 1 UTF-16 unit) -- byte-column and UTF-16-column coincide here, but pins that col_start
-- is actually exercised on a non-ASCII column, not just col_end.
do
  local a = anchor.resolve({
    path = 'src/foo.lua',
    oldpath = 'src/foo.lua',
    winid_a = 1000,
    winid_b = 1001,
    cur_win = 1001,
    line_start = 2,
    line_end = 2,
    mark_start = { line = 2, col = 4 }, -- leading byte of 'é' (c=1,a=2,f=3,é=4)
    mark_end = { line = 2, col = 6 },
    first_line = 'café x',
    last_line = 'café x',
  })
  eq(a.col_start, 4, 'BMP leading char: col_start on non-ASCII column')
end

if #failures > 0 then
  io.stderr:write(('FAIL %d/%d\n'):format(#failures, count))
  for _, f in ipairs(failures) do
    io.stderr:write('  - ' .. f .. '\n')
  end
  os.exit(1)
end
io.write(('ok  %d assertions\n'):format(count))
os.exit(0)
