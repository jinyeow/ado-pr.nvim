-- Pure-logic tests for ado-pr.archaeology's headless helpers (issue #69): the
-- no-tracking explanation text, which iteration window to re-fetch tracked data
-- under, resolving an iteration id to its commit (including the id == 0 edge
-- case -- see below), reading the origin iteration off a tracked thread, and
-- clamped iteration stepping.
--
-- Tab/buffer/window wiring (open/close/step adapter code) is untested, same
-- split view.lua/signs.lua use -- see docs/design/
-- original-vs-current-diff-for-a-thread.md's Implementation section.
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

if #failures > 0 then
  io.stderr:write(('FAIL %d/%d\n'):format(#failures, count))
  for _, f in ipairs(failures) do
    io.stderr:write('  - ' .. f .. '\n')
  end
  os.exit(1)
end
io.write(('ok  %d assertions\n'):format(count))
os.exit(0)
