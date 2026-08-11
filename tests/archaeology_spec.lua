-- Pure-logic tests for ado-pr.archaeology's headless helpers (issue #69): the
-- no-tracking explanation text, which iteration window to re-fetch tracked data
-- under, resolving an iteration id to its commit (including the id == 0 edge
-- case -- see below), reading the origin iteration off a tracked thread, and
-- clamped iteration stepping.
--
-- Tab/buffer/window wiring (open/close/step adapter code) is largely untested, same
-- split view.lua/signs.lua use -- see docs/design/
-- original-vs-current-diff-for-a-thread.md's Implementation section. The exception is
-- the WinClosed/M.step interaction covered near the end of this file (issue #74).
package.path = './lua/?.lua;./lua/?/init.lua;' .. package.path

local archaeology = require('ado-pr.archaeology')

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

-- ---------------------------------------------------------------------------
-- M.explanation_lines -- the untracked-thread explanation buffer content
-- ---------------------------------------------------------------------------

do
  local lines = archaeology.explanation_lines({ id = 42, status = 'active' })
  ok(type(lines) == 'table' and #lines > 0, 'explanation_lines: returns non-empty lines')
  ok(lines[1]:find('42', 1, true) ~= nil, 'explanation_lines: names the thread id', lines[1])
end

-- ---------------------------------------------------------------------------
-- M.origin_iteration_id -- reads iterationContext.firstComparingIteration
-- ---------------------------------------------------------------------------

do
  local thread = {
    pullRequestThreadContext = {
      iterationContext = { firstComparingIteration = 1, secondComparingIteration = 2 },
    },
  }
  eq(archaeology.origin_iteration_id(thread), 1, 'origin_iteration_id: reads iterationContext.firstComparingIteration')
end

do
  eq(archaeology.origin_iteration_id({}), nil, 'origin_iteration_id: nil when untracked')
end

-- ---------------------------------------------------------------------------
-- M.tracked_window -- which { iteration, base_iteration } window to re-fetch under
-- ---------------------------------------------------------------------------

local iterations = {
  { id = 1, sourceRefCommit = { commitId = 'c1' }, targetRefCommit = { commitId = 'base0' } },
  { id = 2, sourceRefCommit = { commitId = 'c2' }, targetRefCommit = { commitId = 'base0' } },
  { id = 3, sourceRefCommit = { commitId = 'c3' }, targetRefCommit = { commitId = 'base0' } },
}

do
  local window = { iteration = 2, base_iteration = 1 }
  eq(archaeology.tracked_window(window, iterations), window, 'tracked_window: uses the active window unchanged when one is set')
end

do
  eq(
    archaeology.tracked_window(nil, iterations),
    { iteration = 3, base_iteration = 1 },
    'tracked_window: falls back to latest-iteration-vs-1 for the full-PR view'
  )
end

-- ---------------------------------------------------------------------------
-- M.commit_for_iteration -- iteration id -> commit, including id == 0
-- ---------------------------------------------------------------------------

do
  local commit, err = archaeology.commit_for_iteration(iterations, 2)
  eq(commit, 'c2', 'commit_for_iteration: a normal iteration resolves its own sourceRefCommit')
  ok(err == nil, 'commit_for_iteration: no error on a normal iteration')
end

do
  -- Iteration 0 is the merge-base commit, never returned by az.list_iterations itself
  -- (it starts numbering at 1) -- but a window can still name it as its base_iteration
  -- (review.window_for's id == 1 case). Its commit is iteration 1's own
  -- commonRefCommit, falling back to targetRefCommit.
  local commit, err = archaeology.commit_for_iteration(iterations, 0)
  eq(commit, 'base0', "commit_for_iteration: id 0 falls back to iteration 1's targetRefCommit")
  ok(err == nil, 'commit_for_iteration: no error resolving id 0 via fallback')
end

do
  local with_common = {
    { id = 1, sourceRefCommit = { commitId = 'c1' }, commonRefCommit = { commitId = 'merge-base' } },
  }
  local commit, err = archaeology.commit_for_iteration(with_common, 0)
  eq(commit, 'merge-base', "commit_for_iteration: id 0 prefers iteration 1's commonRefCommit over targetRefCommit")
  ok(err == nil, 'commit_for_iteration: no error resolving id 0 via commonRefCommit')
end

do
  local commit, err = archaeology.commit_for_iteration(iterations, 99)
  ok(commit == nil and err ~= nil, 'commit_for_iteration: unknown iteration id errors', tostring(err))
end

do
  local commit, err = archaeology.commit_for_iteration({}, 0)
  ok(commit == nil and err ~= nil, 'commit_for_iteration: id 0 with no iteration 1 present errors', tostring(err))
end

-- ---------------------------------------------------------------------------
-- M.session_steppable -- whether M.step may safely write into the left buffer/window
-- ---------------------------------------------------------------------------

do
  eq(archaeology.session_steppable(true, true), true, 'session_steppable: safe when both buffer and window are valid')
end

do
  eq(archaeology.session_steppable(false, true), false, 'session_steppable: unsafe when the left buffer was wiped')
end

do
  eq(archaeology.session_steppable(true, false), false, 'session_steppable: unsafe when the left window was closed')
end

do
  eq(archaeology.session_steppable(false, false), false, 'session_steppable: unsafe when both are gone')
end

-- ---------------------------------------------------------------------------
-- M.step_iteration -- clamped stepping through the full iteration list
-- ---------------------------------------------------------------------------

do
  eq(archaeology.step_iteration(iterations, 1, 1), 2, 'step_iteration: steps forward by one')
end

do
  eq(archaeology.step_iteration(iterations, 3, 1), 3, 'step_iteration: clamps at the last iteration')
end

do
  eq(archaeology.step_iteration(iterations, 1, -1), 1, 'step_iteration: clamps at the first iteration')
end

do
  eq(archaeology.step_iteration(iterations, 2, -1), 1, 'step_iteration: steps backward by one')
end

do
  eq(archaeology.step_iteration(iterations, 5, 1), 5, 'step_iteration: an unknown current id strictly between two known ones is left unchanged')
end

do
  -- id 0 (the merge-base commit, ctx.window = { iteration = 1, base_iteration = 0 } is a
  -- live state -- see commit_for_iteration) is never itself in az.list_iterations' list, but
  -- stepping forward from it must land on the first real iteration, not dead-end.
  eq(archaeology.step_iteration(iterations, 0, 1), 1, "step_iteration: steps in from below the list's lowest known id")
end

do
  eq(archaeology.step_iteration(iterations, 99, -1), 3, "step_iteration: steps in from above the list's highest known id")
end

-- ---------------------------------------------------------------------------
-- M.content_to_lines -- az.item_content's body normalised to buffer lines
-- ---------------------------------------------------------------------------

do
  eq(archaeology.content_to_lines('a\r\nb\r\nc'), { 'a', 'b', 'c' }, 'content_to_lines: collapses CRLF to LF')
end

do
  eq(archaeology.content_to_lines('a\rb\rc'), { 'a', 'b', 'c' }, 'content_to_lines: collapses lone CR to LF')
end

do
  eq(archaeology.content_to_lines('a\nb\n'), { 'a', 'b' }, 'content_to_lines: drops the trailing empty line from a trailing newline')
end

do
  eq(archaeology.content_to_lines('a\nb'), { 'a', 'b' }, 'content_to_lines: keeps the last line when there is no trailing newline')
end

do
  eq(archaeology.content_to_lines(''), {}, 'content_to_lines: empty content yields no lines')
end

-- ---------------------------------------------------------------------------
-- register_tab_close's WinClosed handler + M.step -- issue #74: closing just the
-- left split of an open archaeology tab must leave M.step able to detect its
-- session is no longer steppable and WARN, not silently no-op. Real
-- tabpage/window state, mocking only az.lua's network calls (same table
-- reference archaeology.lua required, so overwriting its functions here is
-- picked up there too) and passing diff_state directly to M.open to sidestep
-- diffview.lib -- same "no seam worth mocking" limit as view.lua's own
-- tabpage-lifecycle tests (tests/view_spec.lua).
-- ---------------------------------------------------------------------------

local az = require('ado-pr.az')
local real_list_iterations, real_list_threads_tracked, real_item_content = az.list_iterations, az.list_threads_tracked, az.item_content

local real_notify = vim.notify
local notifications
local function stub_notify()
  notifications = {}
  vim.notify = function(msg, level)
    table.insert(notifications, { msg = msg, level = level })
  end
end
local function restore_notify()
  vim.notify = real_notify
end

do
  local origin_tab = vim.api.nvim_get_current_tabpage()

  az.list_iterations = function()
    return { { id = 1, sourceRefCommit = { commitId = 'c1' } } }
  end
  az.list_threads_tracked = function()
    return {
      {
        id = 555,
        status = 'active',
        pullRequestThreadContext = {
          iterationContext = { firstComparingIteration = 1 },
          trackingCriteria = { origFilePath = '/f.lua', origRightFileStart = { line = 1 }, origRightFileEnd = { line = 1 } },
        },
      },
    }
  end
  az.item_content = function()
    return 'original line 1\noriginal line 2'
  end

  local current_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(current_buf, 0, -1, false, { 'current line 1', 'current line 2' })
  local diff_state = { windows = { b = { bufnr = current_buf } } }

  archaeology.open({ id = 555, status = 'active' }, { side = 'right', line_start = 1, line_end = 1 }, {}, diff_state)

  local tab = vim.api.nvim_get_current_tabpage()
  ok(tab ~= origin_tab, 'open: archaeology tab opened in a new tab')

  local wins = vim.api.nvim_tabpage_list_wins(tab)
  eq(#wins, 2, 'open: two windows in the archaeology tab')
  local left_win = wins[1]
  local left_buf = vim.api.nvim_win_get_buf(left_win)
  ok(
    vim.api.nvim_buf_get_name(left_buf):find('archaeology/original/thread%-555') ~= nil,
    'open: window 1 holds the original-side (left) buffer',
    vim.api.nvim_buf_get_name(left_buf)
  )

  -- Close just the left split -- WinClosed fires (schedule_wrap'd), restoring focus to
  -- the origin tab but (issue #74) leaving the session table itself in place.
  vim.api.nvim_win_close(left_win, true)
  vim.wait(50)

  eq(vim.api.nvim_get_current_tabpage(), origin_tab, 'split-close: focus restored to the origin tab')
  ok(vim.api.nvim_tabpage_is_valid(tab), 'split-close: the archaeology tab itself is still open')

  vim.api.nvim_set_current_tabpage(tab)
  stub_notify()
  archaeology.step(tab, 1)
  restore_notify()

  eq(#notifications, 1, 'step after split-close: exactly one notification')
  if notifications[1] then
    eq(notifications[1].level, vim.log.levels.WARN, 'step after split-close: WARNs, does not silently no-op')
    ok(
      notifications[1].msg:find('no longer has a valid buffer/window to step', 1, true) ~= nil,
      'step after split-close: warns about the invalid buffer/window',
      notifications[1].msg
    )
  end

  -- Closing the tab's last remaining window closes the tab itself -- TabClosed then
  -- tears the session down fully, so stepping afterwards goes back to silent (no
  -- session at all, not just a stale one).
  vim.cmd('tabclose')
  vim.wait(50)
  ok(not vim.api.nvim_tabpage_is_valid(tab), 'tabclose: the archaeology tab is gone')

  stub_notify()
  archaeology.step(tab, 1)
  restore_notify()
  eq(#notifications, 0, 'step after full tabclose: back to silent (session fully torn down)')

  az.list_iterations, az.list_threads_tracked, az.item_content = real_list_iterations, real_list_threads_tracked, real_item_content
end

do
  -- Mirrors the left-split-close test above (issue #74), but for the RIGHT split:
  -- closing only right_win must also make M.step WARN and stop, not silently proceed
  -- (the original #74 guard only checked left_buf/left_win).
  local origin_tab = vim.api.nvim_get_current_tabpage()

  az.list_iterations = function()
    return { { id = 1, sourceRefCommit = { commitId = 'c1' } } }
  end
  az.list_threads_tracked = function()
    return {
      {
        id = 556,
        status = 'active',
        pullRequestThreadContext = {
          iterationContext = { firstComparingIteration = 1 },
          trackingCriteria = { origFilePath = '/f.lua', origRightFileStart = { line = 1 }, origRightFileEnd = { line = 1 } },
        },
      },
    }
  end
  az.item_content = function()
    return 'original line 1\noriginal line 2'
  end

  local current_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(current_buf, 0, -1, false, { 'current line 1', 'current line 2' })
  local diff_state = { windows = { b = { bufnr = current_buf } } }

  archaeology.open({ id = 556, status = 'active' }, { side = 'right', line_start = 1, line_end = 1 }, {}, diff_state)

  local tab = vim.api.nvim_get_current_tabpage()
  local wins = vim.api.nvim_tabpage_list_wins(tab)
  eq(#wins, 2, 'open (right-split test): two windows in the archaeology tab')
  local right_win = wins[2]

  vim.api.nvim_win_close(right_win, true)
  vim.wait(50)

  eq(vim.api.nvim_get_current_tabpage(), origin_tab, 'right-split-close: focus restored to the origin tab')
  ok(vim.api.nvim_tabpage_is_valid(tab), 'right-split-close: the archaeology tab itself is still open')

  vim.api.nvim_set_current_tabpage(tab)
  stub_notify()
  archaeology.step(tab, 1)
  restore_notify()

  eq(#notifications, 1, 'step after right-split-close: exactly one notification')
  if notifications[1] then
    eq(notifications[1].level, vim.log.levels.WARN, 'step after right-split-close: WARNs, does not silently proceed')
    ok(
      notifications[1].msg:find('no longer has a valid buffer/window to step', 1, true) ~= nil,
      'step after right-split-close: warns about the invalid buffer/window',
      notifications[1].msg
    )
  end

  vim.cmd('tabclose')
  vim.wait(50)

  az.list_iterations, az.list_threads_tracked, az.item_content = real_list_iterations, real_list_threads_tracked, real_item_content
end

-- ---------------------------------------------------------------------------
-- M.open -- a thread with trackingCriteria (so it clears M.open's early-return gate)
-- but no iterationContext must still fall back to the explanation tab, not error --
-- origin_iteration_id returns nil independently of trackingCriteria, and
-- commit_for_iteration(iterations, nil) would otherwise produce the literal message
-- "no iteration nil in this PR" as an ERROR notification.
-- ---------------------------------------------------------------------------

do
  local origin_tab = vim.api.nvim_get_current_tabpage()

  az.list_iterations = function()
    return { { id = 1, sourceRefCommit = { commitId = 'c1' } } }
  end
  az.list_threads_tracked = function()
    return {
      {
        id = 777,
        status = 'active',
        pullRequestThreadContext = {
          -- trackingCriteria present (so M.open's early explanation-tab return does not
          -- fire), but no iterationContext at all -- origin_iteration_id(matched) is nil.
          trackingCriteria = { origFilePath = '/f.lua', origRightFileStart = { line = 1 }, origRightFileEnd = { line = 1 } },
        },
      },
    }
  end
  az.item_content = function()
    return 'original line 1\noriginal line 2'
  end

  local current_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(current_buf, 0, -1, false, { 'current line 1', 'current line 2' })
  local diff_state = { windows = { b = { bufnr = current_buf } } }

  stub_notify()
  archaeology.open({ id = 777, status = 'active' }, { side = 'right', line_start = 1, line_end = 1 }, {}, diff_state)
  restore_notify()

  local has_error = false
  for _, n in ipairs(notifications) do
    if n.level == vim.log.levels.ERROR then
      has_error = true
    end
  end
  ok(not has_error, 'open: no iterationContext but trackingCriteria present falls back gracefully, no ERROR notification', vim.inspect(notifications))

  local tab = vim.api.nvim_get_current_tabpage()
  ok(tab ~= origin_tab, 'open: a new tab opened (explanation fallback) rather than staying put')
  if tab ~= origin_tab then
    vim.api.nvim_set_current_tabpage(tab)
    vim.cmd('tabclose')
    vim.wait(20)
  end

  az.list_iterations, az.list_threads_tracked, az.item_content = real_list_iterations, real_list_threads_tracked, real_item_content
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
