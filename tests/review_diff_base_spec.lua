-- Tests for the session-only diff-base override (docs/specs/diff-base-override.md):
-- :AdoPrSetDiffBase / :AdoPrShowDiffBase / :AdoPrResetDiffBase, and the unconditional
-- Full-PR-view reopen path they and the existing iteration-window-reset call site share.
-- Same stubbing style as tests/review_base_spec.lua and tests/review_iterations_spec.lua
-- (stub vim.system/vim.cmd/vim.notify at review.lua's module boundary).
-- Run headless: `nvim --headless -l tests/review_diff_base_spec.lua`.
package.path = './lua/?.lua;./lua/?/init.lua;' .. package.path

local config = require('ado-pr.config')
config.setup({ organization = 'https://dev.azure.com/Org', project = 'My Project' })

package.loaded['diffview'] = {}

local signs_calls
package.loaded['ado-pr.signs'] = {
  attach = function()
    table.insert(signs_calls, { fn = 'attach' })
  end,
  refresh = function()
    table.insert(signs_calls, { fn = 'refresh' })
  end,
}

local set_threads_calls
package.loaded['ado-pr.resolved_threads'] = {
  set_threads = function(list, window)
    table.insert(set_threads_calls, { list = list, window = window })
  end,
  pr_level_count = function()
    return 0
  end,
}

local view_calls
package.loaded['ado-pr.view'] = {
  attach = function()
    table.insert(view_calls, { fn = 'attach' })
  end,
}

local fzf_exec_calls
package.loaded['fzf-lua'] = {
  fzf_exec = function(lines, opts)
    table.insert(fzf_exec_calls, { lines = lines, opts = opts })
  end,
}

-- M.comment's only diffview dependency: which pane the cursor sits in. Stubbed so the
-- comment blocks below can drive the resolved side directly -- `anchor.resolve`'s own
-- side/status logic is covered in tests/anchor_spec.lua, not re-tested here.
local anchor_side
local current_call_args
package.loaded['ado-pr.anchor'] = {
  current = function(...)
    current_call_args = { n = select('#', ...), ... }
    return { filePath = '/src/foo.lua', line_start = 9, line_end = 9, side = anchor_side }
  end,
}

local review = require('ado-pr.review')
local state = require('ado-pr.state')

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

local iterations = {
  { id = 1, sourceRefCommit = { commitId = 'c1' }, targetRefCommit = { commitId = 'base0' } },
  { id = 2, sourceRefCommit = { commitId = 'c2' }, targetRefCommit = { commitId = 'base0' } },
  { id = 3, sourceRefCommit = { commitId = 'c3' }, targetRefCommit = { commitId = 'base0' } },
}

local calls, post_calls
local checkout_result, show_result, fetch_result, revparse_result, threads_result
local override_fetch_result, post_result

-- The git argv with any leading `-c <option>` pairs dropped, so the dispatch and the
-- assertions below see the subcommand token whether the caller is worktree.lua (which
-- prefixes `-c submodule.recurse=false` on every checkout) or review.lua (which prefixes the
-- same on every fetch).
local function git_args(cmd)
  local args, first = {}, 2
  while cmd[first] == '-c' do
    first = first + 2
  end
  for j = first, #cmd do
    table.insert(args, cmd[j])
  end
  return args
end

local real_system = vim.system
local function stub_system()
  vim.system = function(cmd, opts)
    table.insert(calls, { kind = 'system', cmd = cmd, opts = opts })
    if cmd[1] == 'git' then
      local args = git_args(cmd)
      -- Single-worktree topology: every case in this file stays on the plain (in-place)
      -- checkout route, so the review never relocates. The detached review-worktree route
      -- has its own spec, tests/review_worktree_spec.lua.
      if args[1] == 'worktree' then
        return {
          wait = function()
            return { code = 0, stdout = 'worktree ' .. vim.fn.getcwd():gsub('\\', '/') .. '\nbranch refs/heads/main\n', stderr = '' }
          end,
        }
      elseif args[1] == 'rev-parse' and args[2] == '--show-toplevel' then
        return {
          wait = function()
            return { code = 0, stdout = vim.fn.getcwd() .. '\n', stderr = '' }
          end,
        }
      elseif args[1] == 'rev-parse' and (args[2] == '--verify' or args[2] == 'HEAD') then
        -- `--verify`: the PR branch already exists locally. `HEAD`: where the checkout
        -- landed, which review.open compares against the fetched PR head -- the same
        -- `revparse_result` slot, so the two always agree on the happy path.
        return {
          wait = function()
            return revparse_result
          end,
        }
      elseif args[1] == 'checkout' or args[1] == 'diff' then
        return {
          wait = function()
            return checkout_result
          end,
        }
      end
      if args[1] == 'fetch' and (args[3] == 'refs/heads/main' or args[3] == 'refs/heads/pr-branch') then
        return {
          wait = function()
            return fetch_result
          end,
        }
      elseif args[1] == 'fetch' then -- the override ref fetch
        return {
          wait = function()
            return override_fetch_result
          end,
        }
      elseif args[1] == 'rev-parse' then
        -- One mutable slot, reused sequentially: this suite is synchronous and each
        -- do-block sets `revparse_result` to whatever the very next rev-parse call
        -- (PR-open resolve or an override resolve) should return, same pattern
        -- review_base_spec.lua uses for its single-flow tests.
        return {
          wait = function()
            return revparse_result
          end,
        }
      elseif args[1] == 'cat-file' then -- ensure_commit's local-object check, select_iteration path
        return {
          wait = function()
            return { code = 0, stdout = '', stderr = '' }
          end,
        }
      end
      error('unexpected git subcommand: ' .. vim.inspect(cmd))
    end
    if vim.tbl_contains(cmd, 'show') then
      return {
        wait = function()
          return show_result
        end,
      }
    elseif vim.tbl_contains(cmd, 'pullRequestThreads') and vim.tbl_contains(cmd, 'POST') then
      -- Ordered BEFORE the list branch below: az.post_thread and az.list_threads invoke the
      -- same `pullRequestThreads` resource and differ only by --http-method.
      table.insert(post_calls, { cmd = cmd })
      return {
        wait = function()
          return post_result
        end,
      }
    elseif vim.tbl_contains(cmd, 'pullRequestThreads') then
      return {
        wait = function()
          return threads_result
        end,
      }
    elseif vim.tbl_contains(cmd, 'pullRequestIterations') then
      return {
        wait = function()
          return { code = 0, stdout = vim.json.encode({ count = #iterations, value = iterations }), stderr = '' }
        end,
      }
    end
    error('unexpected vim.system call: ' .. vim.inspect(cmd))
  end
end

-- Substring of the ex-command the stub below should throw on, or nil for "none throws".
-- Same mutable-slot idiom as `revparse_result`: set it in a do-block to simulate an
-- operational Diffview failure (a DiffviewOpen that errors even though diffview.nvim IS
-- installed), which is a different failure mode from the ensure_diffview() guard's.
local cmd_error_on

local real_cmd = vim.cmd
local function stub_cmd()
  vim.cmd = function(c)
    table.insert(calls, { kind = 'cmd', cmd = c })
    if cmd_error_on and c:find(cmd_error_on, 1, true) then
      error('Diffview: ' .. c .. ' failed')
    end
  end
end

local notifications
local real_notify = vim.notify
local function stub_notify()
  notifications = {}
  vim.notify = function(msg, level)
    table.insert(notifications, { msg = msg, level = level })
  end
end

local function reset()
  calls = {}
  post_calls = {}
  anchor_side = 'right'
  current_call_args = nil
  signs_calls = {}
  view_calls = {}
  set_threads_calls = {}
  fzf_exec_calls = {}
  stub_system()
  stub_cmd()
  stub_notify()
  checkout_result = { code = 0, stdout = '', stderr = '' }
  show_result = {
    code = 0,
    stdout = vim.json.encode({
      repository = { id = 'repo-guid', project = { name = 'My Project' } },
      targetRefName = 'refs/heads/main',
      sourceRefName = 'refs/heads/pr-branch',
    }),
    stderr = '',
  }
  fetch_result = { code = 0, stdout = '', stderr = '' }
  revparse_result = { code = 0, stdout = 'deadbeef\n', stderr = '' }
  threads_result = { code = 0, stdout = vim.json.encode({ count = 0, value = {} }), stderr = '' }
  override_fetch_result = { code = 0, stdout = '', stderr = '' }
  post_result = { code = 0, stdout = vim.json.encode({ id = 999 }), stderr = '' }
  cmd_error_on = nil
end

-- Arms `revparse_result` for the next rev-parse call (the override resolve that follows
-- an already-open PR) -- see the mutable-slot comment on the stub above.
local function arm_override_revparse()
  revparse_result = { code = 0, stdout = 'cafef00d\n', stderr = '' }
end

local function cmd_calls()
  local out = {}
  for _, c in ipairs(calls) do
    if c.kind == 'cmd' then
      table.insert(out, c)
    end
  end
  return out
end

local function has_level(level)
  for _, n in ipairs(notifications) do
    if n.level == level then
      return true
    end
  end
  return false
end

local function open_pr(id)
  review.open(id or 21121)
end

-- ---------------------------------------------------------------------------
-- Every git fetch review.lua issues opts out of submodule recursion, the same way
-- worktree.lua's checkout/worktree-add calls do. git's fetch.recurseSubmodules defaults to
-- on-demand (governed by submodule.recurse when set), so a fetch that moves an
-- initialized-but-unreachable submodule's pointer fails the whole fetch and blocks the
-- review before the checkout's own guard ever runs (docs/specs/pr-checkout-robustness.md).
-- ---------------------------------------------------------------------------
do
  reset()
  open_pr()

  local source_fetch, target_fetch
  for _, c in ipairs(calls) do
    if c.kind == 'system' and c.cmd[1] == 'git' and vim.tbl_contains(c.cmd, 'fetch') then
      if vim.tbl_contains(c.cmd, 'refs/heads/pr-branch') then
        source_fetch = c
      elseif vim.tbl_contains(c.cmd, 'refs/heads/main') then
        target_fetch = c
      end
    end
  end

  ok(source_fetch ~= nil, 'fetch guard: the PR source branch is fetched')
  if source_fetch then
    eq(
      source_fetch.cmd,
      { 'git', '-c', 'submodule.recurse=false', 'fetch', 'origin', 'refs/heads/pr-branch' },
      'fetch guard: source-ref fetch argv opts out of submodule recursion'
    )
  end

  ok(target_fetch ~= nil, 'fetch guard: the PR target ref is fetched')
  if target_fetch then
    eq(
      target_fetch.cmd,
      { 'git', '-c', 'submodule.recurse=false', 'fetch', 'origin', 'refs/heads/main' },
      'fetch guard: target-ref fetch argv opts out of submodule recursion'
    )
  end
end

-- ---------------------------------------------------------------------------
-- :AdoPrSetDiffBase -- success
-- ---------------------------------------------------------------------------
do
  reset()
  open_pr()
  local expected_cwd = state.get().repo_root
  calls, signs_calls, view_calls, set_threads_calls, notifications = {}, {}, {}, {}, {}

  arm_override_revparse()
  review.set_diff_base('release/1.2')

  local fetch_idx
  for i, c in ipairs(calls) do
    if c.kind == 'system' and c.cmd[1] == 'git' and git_args(c.cmd)[1] == 'fetch' then
      fetch_idx = i
    end
  end
  ok(fetch_idx ~= nil, 'set_diff_base success: git fetch issued')
  if fetch_idx then
    ok(
      vim.deep_equal(calls[fetch_idx].cmd, { 'git', '-c', 'submodule.recurse=false', 'fetch', 'origin', 'release/1.2' }),
      'set_diff_base success: fetch argv resolves the given ref',
      vim.inspect(calls[fetch_idx].cmd)
    )
    ok(calls[fetch_idx].opts and calls[fetch_idx].opts.cwd == expected_cwd, 'set_diff_base success: fetch cwd is the review worktree')
  end

  eq(state.get().override_base, 'cafef00d', 'set_diff_base success: override_base set to the resolved commit')
  ok(state.get().window == nil, 'set_diff_base success: window cleared')
  ok(state.get().head == nil, 'set_diff_base success: head cleared')

  local diff_open
  for _, c in ipairs(cmd_calls()) do
    if c.cmd == 'DiffviewOpen cafef00d...HEAD' then
      diff_open = true
    end
  end
  ok(diff_open, 'set_diff_base success: diff reopened against the resolved override', vim.inspect(cmd_calls()))

  ok(set_threads_calls[1] and set_threads_calls[1].window == nil, 'set_diff_base success: plain-view threads reloaded')
end

-- ---------------------------------------------------------------------------
-- :AdoPrSetDiffBase -- failure after retries leaves state/diff untouched
-- ---------------------------------------------------------------------------
do
  reset()
  open_pr()
  override_fetch_result = { code = 1, stdout = '', stderr = 'no route to host' }
  calls, signs_calls, view_calls, set_threads_calls, notifications = {}, {}, {}, {}, {}

  review.set_diff_base('bad-ref')

  local fetch_attempts = 0
  for _, c in ipairs(calls) do
    if c.kind == 'system' and c.cmd[1] == 'git' and git_args(c.cmd)[1] == 'fetch' and git_args(c.cmd)[3] == 'bad-ref' then
      fetch_attempts = fetch_attempts + 1
    end
  end
  ok(fetch_attempts > 1, 'set_diff_base failure: retried more than once', fetch_attempts)

  local warn_count, error_count = 0, 0
  for _, n in ipairs(notifications) do
    if n.level == vim.log.levels.WARN then
      warn_count = warn_count + 1
    end
    if n.level == vim.log.levels.ERROR then
      error_count = error_count + 1
    end
  end
  ok(warn_count == fetch_attempts - 1, 'set_diff_base failure: WARN per failed attempt except the last', warn_count .. ' vs ' .. (fetch_attempts - 1))
  ok(error_count > 0, 'set_diff_base failure: raises ERROR after the final attempt')

  ok(state.get().override_base == nil, 'set_diff_base failure: override_base left untouched')
  ok(#cmd_calls() == 0, 'set_diff_base failure: no DiffviewOpen/DiffviewClose issued')
  ok(#set_threads_calls == 0, 'set_diff_base failure: threads not reloaded')
end

-- ---------------------------------------------------------------------------
-- :AdoPrShowDiffBase
-- ---------------------------------------------------------------------------
do
  reset()
  open_pr()
  notifications = {}

  review.show_diff_base()
  ok(has_level(vim.log.levels.INFO), 'show_diff_base default: notifies INFO')
  local msg = notifications[1] and notifications[1].msg or ''
  ok(msg:find('deadbeef', 1, true) ~= nil, 'show_diff_base default: reports the ADO-resolved base', msg)
  ok(not msg:lower():find('override'), 'show_diff_base default: does not claim an override is active', msg)
end

do
  reset()
  open_pr()
  calls, signs_calls, view_calls, set_threads_calls, notifications = {}, {}, {}, {}, {}
  arm_override_revparse()
  review.set_diff_base('release/1.2')
  notifications = {}

  review.show_diff_base()
  ok(has_level(vim.log.levels.INFO), 'show_diff_base override: notifies INFO')
  local msg = notifications[1] and notifications[1].msg or ''
  ok(msg:find('cafef00d', 1, true) ~= nil, 'show_diff_base override: reports the override base', msg)
  ok(msg:lower():find('override') ~= nil, 'show_diff_base override: reports it as an override', msg)
end

-- ---------------------------------------------------------------------------
-- :AdoPrResetDiffBase
-- ---------------------------------------------------------------------------
do
  reset()
  open_pr()
  arm_override_revparse()
  review.set_diff_base('release/1.2')
  calls, signs_calls, view_calls, set_threads_calls, notifications = {}, {}, {}, {}, {}

  review.reset_diff_base()

  ok(state.get().override_base == nil, 'reset_diff_base: override_base cleared')
  local diff_open
  for _, c in ipairs(cmd_calls()) do
    if c.cmd == 'DiffviewOpen deadbeef...HEAD' then
      diff_open = true
    end
  end
  ok(diff_open, 'reset_diff_base: reopens against pr_base', vim.inspect(cmd_calls()))
  ok(set_threads_calls[1] and set_threads_calls[1].window == nil, 'reset_diff_base: plain-view threads reloaded')
end

-- ---------------------------------------------------------------------------
-- Unconditional reopen: fires even when already in the Full-PR view
-- ---------------------------------------------------------------------------
do
  reset()
  open_pr()
  calls, signs_calls, view_calls, set_threads_calls, notifications = {}, {}, {}, {}, {}

  -- Already in the Full-PR view (ctx.window == nil), yet reset_diff_base must still reopen.
  ok(state.get().window == nil, 'precondition: already in the full-PR view')
  review.reset_diff_base()

  local diff_open
  for _, c in ipairs(cmd_calls()) do
    if c.cmd == 'DiffviewOpen deadbeef...HEAD' then
      diff_open = true
    end
  end
  ok(diff_open, 'unconditional reopen: DiffviewOpen fires even when ctx.window was already nil', vim.inspect(cmd_calls()))
end

do
  reset()
  open_pr()
  calls, signs_calls, view_calls, set_threads_calls, notifications = {}, {}, {}, {}, {}

  review.reset_window()

  local diff_open
  for _, c in ipairs(cmd_calls()) do
    if c.cmd == 'DiffviewOpen deadbeef...HEAD' then
      diff_open = true
    end
  end
  ok(diff_open, 'unconditional reopen: reset_window fires even when ctx.window was already nil', vim.inspect(cmd_calls()))
end

-- ---------------------------------------------------------------------------
-- Diffview unavailable: set_diff_base / reset_diff_base must not desync state from the
-- visible diff -- ensure_diffview() must be checked BEFORE any state mutation, not after
-- (see reopen_full_view's own internal ensure_diffview guard, which is too late for these
-- two entry points). Same package.loaded['diffview'] = nil stubbing as tests/
-- review_base_spec.lua's "Diffview unavailable" block.
-- ---------------------------------------------------------------------------
do
  local saved_diffview = package.loaded['diffview']
  reset()
  open_pr()
  package.loaded['diffview'] = nil
  calls, signs_calls, view_calls, set_threads_calls, notifications = {}, {}, {}, {}, {}

  review.set_diff_base('release/1.2')
  package.loaded['diffview'] = saved_diffview

  ok(state.get().override_base == nil, 'set_diff_base, diffview unavailable: override_base left unset')
  ok(state.get().window == nil, 'set_diff_base, diffview unavailable: window untouched')
  eq(state.get().base, 'deadbeef', 'set_diff_base, diffview unavailable: base untouched')
  ok(#cmd_calls() == 0, 'set_diff_base, diffview unavailable: no DiffviewOpen/DiffviewClose issued', vim.inspect(cmd_calls()))
  ok(#set_threads_calls == 0, 'set_diff_base, diffview unavailable: threads not reloaded')
  local fetch_issued = false
  for _, c in ipairs(calls) do
    if c.kind == 'system' and c.cmd[1] == 'git' and git_args(c.cmd)[1] == 'fetch' then
      fetch_issued = true
    end
  end
  ok(not fetch_issued, 'set_diff_base, diffview unavailable: no git fetch issued')
  ok(
    notifications[1] and notifications[1].msg == 'ado-pr: iteration browsing needs diffview.nvim' and notifications[1].level == vim.log.levels.ERROR,
    'set_diff_base, diffview unavailable: notifies the same ERROR ensure_diffview() always produces',
    vim.inspect(notifications)
  )
end

do
  local saved_diffview = package.loaded['diffview']
  reset()
  open_pr()
  arm_override_revparse()
  review.set_diff_base('release/1.2')
  package.loaded['diffview'] = nil
  calls, signs_calls, view_calls, set_threads_calls, notifications = {}, {}, {}, {}, {}

  review.reset_diff_base()
  package.loaded['diffview'] = saved_diffview

  eq(state.get().override_base, 'cafef00d', 'reset_diff_base, diffview unavailable: override_base left untouched')
  ok(#cmd_calls() == 0, 'reset_diff_base, diffview unavailable: no DiffviewOpen/DiffviewClose issued', vim.inspect(cmd_calls()))
  ok(#set_threads_calls == 0, 'reset_diff_base, diffview unavailable: threads not reloaded')
  ok(
    notifications[1] and notifications[1].msg == 'ado-pr: iteration browsing needs diffview.nvim' and notifications[1].level == vim.log.levels.ERROR,
    'reset_diff_base, diffview unavailable: notifies the same ERROR ensure_diffview() always produces',
    vim.inspect(notifications)
  )
end

-- ---------------------------------------------------------------------------
-- DiffviewOpen itself throws: the override must not be committed to state while the
-- visible diff never changed. Distinct from the ensure_diffview() blocks above --
-- diffview.nvim IS installed here, the open just fails operationally (malformed revspec,
-- an internal diffview error). The call under test is pcall'd because pre-fix the error
-- propagates all the way out; post-fix it must be swallowed and reported (call_ok true).
-- ---------------------------------------------------------------------------
do
  reset()
  open_pr()
  calls, signs_calls, view_calls, set_threads_calls, notifications = {}, {}, {}, {}, {}
  arm_override_revparse()
  cmd_error_on = 'DiffviewOpen'

  local call_ok = pcall(review.set_diff_base, 'release/1.2')
  cmd_error_on = nil

  ok(call_ok, 'set_diff_base, DiffviewOpen throws: error is handled, not propagated to the caller')
  ok(state.get().override_base == nil, 'set_diff_base, DiffviewOpen throws: override_base left unset')
  eq(state.get().base, 'deadbeef', 'set_diff_base, DiffviewOpen throws: base left at the PR base')
  ok(state.get().window == nil, 'set_diff_base, DiffviewOpen throws: window untouched')
  ok(state.get().head == nil, 'set_diff_base, DiffviewOpen throws: head untouched')
  ok(#set_threads_calls == 0, 'set_diff_base, DiffviewOpen throws: threads not reloaded')
  ok(#view_calls == 0, 'set_diff_base, DiffviewOpen throws: follower pane not re-attached')
  ok(has_level(vim.log.levels.ERROR), 'set_diff_base, DiffviewOpen throws: notifies ERROR', vim.inspect(notifications))
end

do
  reset()
  open_pr()
  arm_override_revparse()
  review.set_diff_base('release/1.2')
  calls, signs_calls, view_calls, set_threads_calls, notifications = {}, {}, {}, {}, {}
  cmd_error_on = 'DiffviewOpen'

  local call_ok = pcall(review.reset_diff_base)
  cmd_error_on = nil

  ok(call_ok, 'reset_diff_base, DiffviewOpen throws: error is handled, not propagated to the caller')
  eq(state.get().override_base, 'cafef00d', 'reset_diff_base, DiffviewOpen throws: override_base left in place')
  eq(state.get().base, 'cafef00d', 'reset_diff_base, DiffviewOpen throws: base left at the override')
  ok(#set_threads_calls == 0, 'reset_diff_base, DiffviewOpen throws: threads not reloaded')
  ok(has_level(vim.log.levels.ERROR), 'reset_diff_base, DiffviewOpen throws: notifies ERROR', vim.inspect(notifications))
end

-- select_iteration opens a diff range too, so it needs the same guard reopen_full_view
-- has: an operational DiffviewOpen failure must not commit an iteration window whose diff
-- never actually opened.
do
  reset()
  open_pr()
  calls, signs_calls, view_calls, set_threads_calls, notifications = {}, {}, {}, {}, {}
  cmd_error_on = 'DiffviewOpen'

  local call_ok = pcall(review.select_iteration, iterations, 3)
  cmd_error_on = nil

  ok(call_ok, 'select_iteration, DiffviewOpen throws: error is handled, not propagated to the caller')
  ok(state.get().window == nil, 'select_iteration, DiffviewOpen throws: window left unset')
  eq(state.get().base, 'deadbeef', 'select_iteration, DiffviewOpen throws: base left at the PR base')
  ok(state.get().head == nil, 'select_iteration, DiffviewOpen throws: head left unset')
  ok(#set_threads_calls == 0, 'select_iteration, DiffviewOpen throws: threads not reloaded')
  ok(#view_calls == 0, 'select_iteration, DiffviewOpen throws: follower pane not re-attached')
  ok(has_level(vim.log.levels.ERROR), 'select_iteration, DiffviewOpen throws: notifies ERROR', vim.inspect(notifications))
end

-- M.open opens a diff too, and does it AFTER relocating Neovim into the review worktree, so
-- it needs the same guard: an operational DiffviewOpen failure must restore the cwd, report,
-- and leave the previous active-PR state alone rather than half-committing this one. (The
-- relocation leg itself is covered in tests/review_worktree_spec.lua -- every case in THIS
-- file stays on the plain in-place route, where target == cwd and no chdir happens.)
do
  reset()
  state.set({ id = 'previous-pr', repositoryId = 'previous-repo', project = 'previous' })
  local cwd_before = vim.fn.getcwd()
  cmd_error_on = 'DiffviewOpen'

  local call_ok = pcall(open_pr)
  cmd_error_on = nil

  ok(call_ok, 'open, DiffviewOpen throws: error is handled, not propagated to the caller')
  eq(vim.fn.getcwd(), cwd_before, 'open, DiffviewOpen throws: cwd left at the pre-open value')
  eq(state.get().id, 'previous-pr', 'open, DiffviewOpen throws: active-PR state not captured')
  ok(#set_threads_calls == 0, 'open, DiffviewOpen throws: threads not loaded')
  ok(#view_calls == 0, 'open, DiffviewOpen throws: follower pane not attached')
  ok(has_level(vim.log.levels.ERROR), 'open, DiffviewOpen throws: notifies ERROR', vim.inspect(notifications))
end

-- ---------------------------------------------------------------------------
-- Setting an override while browsing an iteration window exits back to Full-PR view
-- ---------------------------------------------------------------------------
do
  reset()
  open_pr()
  review.select_iteration(iterations, 3)
  ok(state.get().window ~= nil, 'precondition: browsing an iteration window')
  calls, signs_calls, view_calls, set_threads_calls, notifications = {}, {}, {}, {}, {}

  arm_override_revparse()
  review.set_diff_base('release/1.2')

  ok(state.get().window == nil, 'set_diff_base while browsing: window cleared, back to Full-PR view')
  local diff_open
  for _, c in ipairs(cmd_calls()) do
    if c.cmd == 'DiffviewOpen cafef00d...HEAD' then
      diff_open = true
    end
  end
  ok(diff_open, 'set_diff_base while browsing: reopens Full-PR view against the override', vim.inspect(cmd_calls()))
end

-- An iteration diff's base is unaffected by an active override -- iterations always diff
-- their own per-push commit pair.
do
  reset()
  open_pr()
  arm_override_revparse()
  review.set_diff_base('release/1.2')
  calls, signs_calls, view_calls, set_threads_calls, notifications = {}, {}, {}, {}, {}

  review.select_iteration(iterations, 3)

  local diff_open
  for _, c in ipairs(cmd_calls()) do
    if c.cmd == 'DiffviewOpen c2...c3' then
      diff_open = true
    end
  end
  ok(diff_open, 'select_iteration: unaffected by an active override', vim.inspect(cmd_calls()))
  -- Not a restatement of the DiffviewOpen assertion above: signs.lua diffs state.range()
  -- (base...head) itself, so the committed commit pair is its own claim -- the override must
  -- not leak into it either.
  eq(state.get().base, 'c2', 'select_iteration: state.base is the windows own base, not the override')
  eq(state.get().head, 'c3', 'select_iteration: state.head is the windows own head under an active override')
  -- The override survives the iteration window rather than being cleared by it -- returning to
  -- the Full-PR view picking the override back up (the block below) depends on this.
  eq(state.get().override_base, 'cafef00d', 'select_iteration: override_base survives an iteration window')
end

-- Returning to "Full PR (all iterations)" from the :AdoPrIterations picker reopens against the
-- effective base -- the override when one is active, not pr_base. Driven through
-- browse_iterations' own picker callback (the AC's wording), not review.reset_window directly,
-- the same way tests/review_iterations_spec.lua drives its stale-selection case.
do
  reset()
  open_pr()
  arm_override_revparse()
  review.set_diff_base('release/1.2')
  review.select_iteration(iterations, 3)
  ok(state.get().window ~= nil, 'precondition: browsing an iteration window with an override active')

  review.browse_iterations()
  ok(#fzf_exec_calls == 1, 'browse_iterations: opens the fzf picker')
  local full_view_line = fzf_exec_calls[1].lines[1]
  local default_action = fzf_exec_calls[1].opts.actions['default']
  calls, signs_calls, view_calls, set_threads_calls, notifications = {}, {}, {}, {}, {}

  default_action({ full_view_line })
  vim.wait(10) -- the picker callback is vim.schedule'd

  local diff_open
  for _, c in ipairs(cmd_calls()) do
    if c.cmd == 'DiffviewOpen cafef00d...HEAD' then
      diff_open = true
    end
  end
  ok(diff_open, 'full-view row: reopens against the override, not pr_base', vim.inspect(cmd_calls()))
  ok(state.get().window == nil, 'full-view row: window cleared')
  eq(state.get().base, 'cafef00d', 'full-view row: state.base is the effective base')
  ok(state.get().head == nil, 'full-view row: head cleared (defaults back to HEAD)')
  eq(state.get().override_base, 'cafef00d', 'full-view row: override_base still active')
  ok(set_threads_calls[1] and set_threads_calls[1].window == nil, 'full-view row: plain-view threads reloaded')
end

-- ---------------------------------------------------------------------------
-- :AdoPrReview always starts with override_base unset
-- ---------------------------------------------------------------------------
do
  reset()
  open_pr(1)
  arm_override_revparse()
  review.set_diff_base('release/1.2')
  eq(state.get().override_base, 'cafef00d', 'precondition: override_base set on the first PR')
  calls, signs_calls, view_calls, set_threads_calls, notifications = {}, {}, {}, {}, {}

  open_pr(2)

  ok(state.get().override_base == nil, 'AdoPrReview: fresh context has override_base unset, not carried over')
end

-- ---------------------------------------------------------------------------
-- Commenting while an override is active: the left (old) side's line numbers come from the
-- overridden base commit's content, not the target-based diff ADO renders, so a left-side
-- thread could anchor to the wrong line in ADO's UI (issue #54). The right side is always
-- the checked-out worktree (HEAD), independent of the diff base, so it stays postable.
-- ---------------------------------------------------------------------------
do
  reset()
  open_pr()
  arm_override_revparse()
  review.set_diff_base('release/1.2')
  notifications, post_calls = {}, {}
  anchor_side = 'left'

  ok(state.get().window == nil, 'precondition: not browsing an iteration window')
  review.comment('should not post')

  local msg = notifications[1] and notifications[1].msg or ''
  ok(notifications[1] and notifications[1].level == vim.log.levels.ERROR, 'comment left + override: refused with an ERROR', vim.inspect(notifications))
  ok(msg:find(':AdoPrResetDiffBase', 1, true) ~= nil, 'comment left + override: names the remedy command', msg)
  ok(#post_calls == 0, 'comment left + override: no thread posted')
  -- A deleted file is left-side only (anchor.resolve rejects its right side, and yields
  -- side = 'left' from the left pane -- tests/anchor_spec.lua), so it takes this same
  -- rejection path with no special case of its own.
end

do
  reset()
  open_pr()
  arm_override_revparse()
  review.set_diff_base('release/1.2')
  notifications, post_calls = {}, {}
  anchor_side = 'right'

  review.comment('ship it')

  ok(#post_calls == 1, 'comment right + override: thread still posted', #post_calls)
  ok(not has_level(vim.log.levels.ERROR), 'comment right + override: no ERROR', vim.inspect(notifications))
end

-- An iteration window and an override can both be active at once. M.comment checks the
-- window first, so that rejection wins -- the override guard never runs, and the user is
-- told the reason that actually applies (leave the window, not reset the override).
do
  reset()
  open_pr()
  arm_override_revparse()
  review.set_diff_base('release/1.2')
  review.select_iteration(iterations, 3)
  notifications, post_calls = {}, {}
  anchor_side = 'left'

  ok(state.get().window ~= nil, 'precondition: browsing an iteration window')
  eq(state.get().override_base, 'cafef00d', 'precondition: override still active')
  review.comment('should not post')

  local msg = notifications[1] and notifications[1].msg or ''
  ok(notifications[1] and notifications[1].level == vim.log.levels.ERROR, 'comment left + window + override: refused with an ERROR', vim.inspect(notifications))
  ok(msg:find(':AdoPrIterations', 1, true) ~= nil, 'comment left + window + override: the window rejection wins', msg)
  ok(msg:find(':AdoPrResetDiffBase', 1, true) == nil, 'comment left + window + override: not the override rejection', msg)
  ok(#post_calls == 0, 'comment left + window + override: no thread posted')
end

-- The discriminating case: the left side is only blocked BECAUSE an override is active.
do
  reset()
  open_pr()
  notifications, post_calls = {}, {}
  anchor_side = 'left'

  ok(state.get().override_base == nil, 'precondition: no override active')
  review.comment('nit')

  ok(#post_calls == 1, 'comment left + no override: thread posted normally', #post_calls)
  ok(not has_level(vim.log.levels.ERROR), 'comment left + no override: no ERROR', vim.inspect(notifications))
end

-- M.comment's line1/line2 (the command's cursor line or visual-selection span) must reach
-- anchor.current unchanged and in order -- this is the only place a selection range enters
-- the anchor, so a dropped or swapped pass-through would otherwise go unobserved (ADR-0003).
do
  reset()
  open_pr()
  notifications, post_calls = {}, {}
  current_call_args = nil

  review.comment('some text', { line_start = 10, line_end = 15 })

  eq(current_call_args, { n = 1, { line_start = 10, line_end = 15 } }, 'comment pass-through: range forwarded to anchor.current unchanged')
  ok(#post_calls == 1, 'comment pass-through: thread posted', #post_calls)
end

-- A posted comment must refresh signs/resolved_threads immediately (issue #78) -- every
-- other diff-scope-mutating flow in this file goes through wire_threads after changing
-- state; M.comment was the one write path that skipped it.
do
  reset()
  open_pr()
  notifications, post_calls = {}, {}
  signs_calls, set_threads_calls = {}, {}
  -- Arm the follow-up GET with the posted thread itself (id 999, matching post_result's
  -- stub response) so the assertions below prove the posted thread's data actually reached
  -- set_threads_calls, not just that some refresh call happened.
  threads_result = {
    code = 0,
    stdout = vim.json.encode({
      count = 1,
      value = {
        {
          id = 999,
          status = 'active',
          threadContext = { filePath = '/src/foo.lua', rightFileStart = { line = 9, offset = 1 } },
          comments = { { author = 'A', publishedDate = '2026-01-01', commentType = 'text', content = 'ship it' } },
        },
      },
    }),
    stderr = '',
  }

  review.comment('ship it')

  ok(#post_calls == 1, 'comment success: thread posted', #post_calls)
  ok(#signs_calls > 0, 'comment success: signs refreshed', vim.inspect(signs_calls))
  ok(#set_threads_calls > 0, 'comment success: resolved_threads refreshed', vim.inspect(set_threads_calls))
  local posted = set_threads_calls[1] and set_threads_calls[1].list and set_threads_calls[1].list[1]
  ok(posted and posted.id == 999, 'comment success: the posted thread (id 999) reached resolved_threads', vim.inspect(set_threads_calls))
end

do
  reset()
  open_pr()
  notifications, post_calls = {}, {}
  signs_calls, set_threads_calls = {}, {}
  post_result = { code = 1, stdout = '', stderr = 'post failed' }

  review.comment('ship it')

  ok(#post_calls == 1, 'comment failure: post attempted', #post_calls)
  ok(has_level(vim.log.levels.ERROR), 'comment failure: notifies ERROR', vim.inspect(notifications))
  ok(#signs_calls == 0, 'comment failure: signs not refreshed', vim.inspect(signs_calls))
  ok(#set_threads_calls == 0, 'comment failure: resolved_threads not refreshed', vim.inspect(set_threads_calls))
end

-- A comment can post successfully, but the thread-list re-fetch that follows it can still
-- fail on its own (flaky GET right after a POST that just proved the network was up) -- that
-- must NOT wipe the existing signs/resolved_threads by wiring an empty list over them (f03).
-- The other three wire_threads call sites (M.open/select_iteration/reset_window) legitimately
-- rebuild the view from scratch on such a failure; this call site must leave it alone instead.
do
  reset()
  open_pr()
  notifications, post_calls = {}, {}
  signs_calls, set_threads_calls = {}, {}
  threads_result = { code = 1, stdout = '', stderr = 'no route to host' }

  review.comment('ship it')

  ok(#post_calls == 1, 'comment success, threads refetch fails: post attempted', #post_calls)
  ok(#signs_calls == 0, 'comment success, threads refetch fails: signs not touched', vim.inspect(signs_calls))
  ok(#set_threads_calls == 0, 'comment success, threads refetch fails: resolved_threads not touched', vim.inspect(set_threads_calls))
  ok(has_level(vim.log.levels.WARN), 'comment success, threads refetch fails: notifies WARN', vim.inspect(notifications))
end

-- A comment prompted via vim.ui.input can have its callback fire after the user switches to a
-- different PR (state.set() replaces the whole context table wholesale). The ctx captured at
-- M.comment's entry is stale by then and must not be used to post or refresh -- same
-- opened_for_id guard pattern as M.browse_iterations (issue #f01).
do
  reset()
  open_pr()
  notifications, post_calls = {}, {}
  signs_calls, set_threads_calls = {}, {}
  anchor_side = 'right'

  local real_ui_input = vim.ui.input
  local captured_post
  vim.ui.input = function(_, on_confirm)
    captured_post = on_confirm
  end

  review.comment()
  ok(captured_post ~= nil, 'precondition: vim.ui.input prompted')

  -- Simulate a PR switch happening while the prompt is still open.
  state.set({ id = 'other-pr', repositoryId = 'other-repo', project = 'other' })
  captured_post('late comment')
  vim.ui.input = real_ui_input

  ok(#post_calls == 0, 'comment race: stale PR switch -- thread not posted')
  ok(#signs_calls == 0, 'comment race: stale PR switch -- signs not refreshed')
  ok(#set_threads_calls == 0, 'comment race: stale PR switch -- resolved_threads not refreshed')
  ok(has_level(vim.log.levels.WARN), 'comment race: stale PR switch -- notifies WARN', vim.inspect(notifications))
end

vim.system = real_system
vim.cmd = real_cmd
vim.notify = real_notify

if #failures > 0 then
  io.stderr:write(('FAIL %d/%d\n'):format(#failures, count))
  for _, f in ipairs(failures) do
    io.stderr:write('  - ' .. f .. '\n')
  end
  os.exit(1)
end
io.write(('ok  %d assertions\n'):format(count))
os.exit(0)
