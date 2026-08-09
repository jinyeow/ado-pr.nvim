-- Diff-base resolution tests for ado-pr.review.open. The live PR/checkout
-- cannot run without a real PR, so this stubs `vim.system` (az checkout/show,
-- git fetch, git rev-parse) and `vim.cmd` (DiffviewOpen), pinning: the target
-- ref is resolved from the PR payload (not config), fetched before the diff
-- opens, and a resolve/fetch failure aborts without ever opening a diff.
-- Run headless: `nvim --headless -l tests/review_base_spec.lua`.
package.path = './lua/?.lua;./lua/?/init.lua;' .. package.path

local config = require('ado-pr.config')
config.setup({ organization = 'https://dev.azure.com/Org', project = 'My Project' })

-- diffview is not an installed runtime dependency in the test environment;
-- stub it present so `pcall(require, 'diffview')` in review.lua succeeds and
-- the DiffviewOpen path (not the vim-fugitive fallback) is exercised.
package.loaded['diffview'] = {}

-- ado-pr.signs is an untested adapter (thin glue over diffview/Neovim internals, no seam
-- worth mocking there -- see signs.lua's own header); stub it here instead, at review.lua's
-- boundary, so review.open's WIRING into it and resolved_threads (fetch -> set_threads ->
-- attach -> refresh) is assertable without touching diffview. Both stubs push into the
-- same `signs_calls` array so the cross-module ordering assertion below still holds.
local signs_calls
package.loaded['ado-pr.signs'] = {
  attach = function()
    table.insert(signs_calls, { fn = 'attach' })
  end,
  refresh = function()
    table.insert(signs_calls, { fn = 'refresh' })
  end,
}
package.loaded['ado-pr.resolved_threads'] = {
  set_threads = function(list)
    table.insert(signs_calls, { fn = 'set_threads', list = list })
  end,
  pr_level_count = function()
    return 0
  end,
}

-- ado-pr.view is the same kind of untested adapter (thin glue over diffview/Neovim
-- internals -- see view.lua's own header); stub it here too so review.open's WIRING
-- into it is assertable without actually opening a split window per test case.
local view_calls
package.loaded['ado-pr.view'] = {
  attach = function()
    table.insert(view_calls, { fn = 'attach' })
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

-- Sequenced log of every vim.system call and every vim.cmd call, so ordering
-- (fetch before diff) is assertable, not just presence.
local calls
local checkout_result, show_result, fetch_result, revparse_result, threads_result
-- The local branch's current tip (`rev-parse --verify --quiet refs/heads/<branch>`) and the
-- ff-ability verdict (`merge-base --is-ancestor <tip> <head>`, exit 0 = ancestor,
-- 1 = diverged), so the at-head / stale / diverged arms of checkout_branch are all reachable.
local verify_result, is_ancestor_result, merge_result

-- The git argv with any leading `-c <option>` pairs dropped, so the dispatch below sees the
-- subcommand whether the caller is worktree.lua (which always prefixes
-- `-c submodule.recurse=false`) or review.lua's own `git fetch`/`rev-parse`/`diff`.
local function git_args(cmd)
  local args, i = {}, 2
  while cmd[i] == '-c' do
    i = i + 2
  end
  for j = i, #cmd do
    table.insert(args, cmd[j])
  end
  return args
end

local function waits(result)
  return {
    wait = function()
      return result
    end,
  }
end

local real_system = vim.system
local function stub_system()
  vim.system = function(cmd, opts)
    table.insert(calls, { kind = 'system', cmd = cmd, opts = opts })
    if cmd[1] == 'git' then
      local args = git_args(cmd)
      if args[1] == 'fetch' then
        return waits(fetch_result)
      elseif args[1] == 'rev-parse' and args[2] == 'FETCH_HEAD' then
        return waits(revparse_result)
      elseif args[1] == 'rev-parse' and args[2] == '--show-toplevel' then
        -- Single-worktree topology throughout this file: every case here stays on the plain
        -- (in-place) route, so the review never relocates and the cwd assertions below hold.
        -- The detached review-worktree route has its own spec, tests/review_worktree_spec.lua.
        return waits({ code = 0, stdout = vim.fn.getcwd() .. '\n', stderr = '' })
      elseif args[1] == 'rev-parse' and args[2] == '--verify' then
        return waits(verify_result)
      elseif args[1] == 'merge-base' then
        return waits(is_ancestor_result)
      elseif args[1] == 'merge' then
        return waits(merge_result)
      elseif args[1] == 'worktree' then
        return waits({ code = 0, stdout = 'worktree ' .. vim.fn.getcwd():gsub('\\', '/') .. '\nbranch refs/heads/main\n', stderr = '' })
      elseif args[1] == 'checkout' then
        return waits(checkout_result)
      elseif args[1] == 'diff' then
        return waits({ code = 0, stdout = '', stderr = '' })
      end
      error('unexpected git subcommand: ' .. vim.inspect(cmd))
    end
    -- az goes through cmd.exe /d /c az.cmd on win32, bare az elsewhere (az.lua);
    -- dispatch on subcommand token, not argv[1], so this test is platform-agnostic.
    if vim.tbl_contains(cmd, 'show') then
      return {
        wait = function()
          return show_result
        end,
      }
    elseif vim.tbl_contains(cmd, 'pullRequestThreads') then
      return {
        wait = function()
          return threads_result
        end,
      }
    end
    error('unexpected vim.system call: ' .. vim.inspect(cmd))
  end
end

local real_cmd = vim.cmd
local function stub_cmd()
  vim.cmd = function(c)
    table.insert(calls, { kind = 'cmd', cmd = c })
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

local function reset(opts)
  calls = {}
  signs_calls = {}
  view_calls = {}
  stub_system()
  stub_cmd()
  stub_notify()
  checkout_result = { code = 0, stdout = '', stderr = '' }
  -- Default: the local branch already sits at the fetched PR head (revparse_result below),
  -- i.e. the common re-review case that must stay a plain `git checkout <branch>`.
  verify_result = (opts and opts.verify_result) or { code = 0, stdout = 'deadbeef\n', stderr = '' }
  is_ancestor_result = (opts and opts.is_ancestor_result) or { code = 0, stdout = '', stderr = '' }
  merge_result = (opts and opts.merge_result) or { code = 0, stdout = '', stderr = '' }
  show_result = {
    code = 0,
    stdout = vim.json.encode({
      repository = { id = 'repo-guid', project = { name = 'My Project' } },
      targetRefName = (opts and opts.target_ref) or 'refs/heads/main',
      -- The checkout is now an explicit fetch of this ref plus a git checkout the plugin
      -- controls, so the payload must carry the source branch.
      sourceRefName = (opts and opts.source_ref) or 'refs/heads/pr-branch',
    }),
    stderr = '',
  }
  fetch_result = (opts and opts.fetch_result) or { code = 0, stdout = '', stderr = '' }
  revparse_result = (opts and opts.revparse_result) or { code = 0, stdout = 'deadbeef\n', stderr = '' }
  threads_result = (opts and opts.threads_result) or { code = 0, stdout = vim.json.encode({ count = 0, value = {} }), stderr = '' }
end

local function system_calls()
  local out = {}
  for _, c in ipairs(calls) do
    if c.kind == 'system' then
      table.insert(out, c)
    end
  end
  return out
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
local function index_of(kind_filter)
  for i, c in ipairs(calls) do
    if kind_filter(c) then
      return i
    end
  end
end

-- Happy path: fetch runs (argv + cwd), before DiffviewOpen, with a revspec
-- built from the resolved target (rev-parsed FETCH_HEAD), not config.
do
  local expected_cwd = vim.fn.getcwd()
  reset({ target_ref = 'refs/heads/develop' })
  review.open(99)

  -- Two fetches now: the PR's SOURCE branch (what gets checked out) and its target ref (the
  -- diff base). The source one comes first -- the checkout needs it.
  local source_fetch_idx = index_of(function(c)
    return c.kind == 'system' and c.cmd[1] == 'git' and vim.tbl_contains(c.cmd, 'refs/heads/pr-branch')
  end)
  ok(source_fetch_idx ~= nil, 'happy: the PR source branch is fetched')
  if source_fetch_idx then
    ok(
      -- Compared through git_args so a leading `-c <option>` guard on the fetch is not part
      -- of the contract this assertion pins; the subcommand and its operands are.
      vim.deep_equal(git_args(calls[source_fetch_idx].cmd), { 'fetch', 'origin', 'refs/heads/pr-branch' }),
      'happy: source fetch argv',
      vim.inspect(calls[source_fetch_idx].cmd)
    )
  end
  -- The plain route checks the branch out in place -- no worktree is created.
  local worktree_add_idx = index_of(function(c)
    return c.kind == 'system' and c.cmd[1] == 'git' and vim.tbl_contains(c.cmd, 'worktree') and vim.tbl_contains(c.cmd, 'add')
  end)
  ok(worktree_add_idx == nil, 'happy: a single-worktree repo never creates a review worktree')
  local checkout_idx = index_of(function(c)
    return c.kind == 'system' and c.cmd[1] == 'git' and vim.tbl_contains(c.cmd, 'checkout')
  end)
  ok(checkout_idx ~= nil, 'happy: the branch is checked out in place')
  if checkout_idx then
    ok(vim.tbl_contains(calls[checkout_idx].cmd, 'pr-branch'), 'happy: checkout targets the PR branch', vim.inspect(calls[checkout_idx].cmd))
    ok(
      vim.tbl_contains(calls[checkout_idx].cmd, 'submodule.recurse=false'),
      'happy: checkout opts out of submodule recursion',
      vim.inspect(calls[checkout_idx].cmd)
    )
  end

  local fetch_idx = index_of(function(c)
    return c.kind == 'system' and c.cmd[1] == 'git' and vim.tbl_contains(c.cmd, 'refs/heads/develop')
  end)
  local revparse_idx = index_of(function(c)
    return c.kind == 'system' and c.cmd[1] == 'git' and c.cmd[2] == 'rev-parse' and c.cmd[3] == 'FETCH_HEAD'
  end)
  local diff_idx = index_of(function(c)
    return c.kind == 'cmd'
  end)

  ok(fetch_idx ~= nil, 'happy: git fetch issued')
  if fetch_idx then
    local fetch_call = calls[fetch_idx]
    ok(
      vim.deep_equal(git_args(fetch_call.cmd), { 'fetch', 'origin', 'refs/heads/develop' }),
      'happy: fetch argv (remote + resolved target ref)',
      vim.inspect(fetch_call.cmd)
    )
    -- cwd passed explicitly as the review worktree's cwd (not left ambient,
    -- and not some other directory).
    ok(fetch_call.opts and fetch_call.opts.cwd == expected_cwd, 'happy: fetch cwd is the review worktree', vim.inspect(fetch_call.opts))
  end

  ok(revparse_idx ~= nil, 'happy: git rev-parse issued')
  if revparse_idx then
    local revparse_call = calls[revparse_idx]
    ok(vim.deep_equal(revparse_call.cmd, { 'git', 'rev-parse', 'FETCH_HEAD' }), 'happy: rev-parse argv', vim.inspect(revparse_call.cmd))
    ok(revparse_call.opts and revparse_call.opts.cwd == expected_cwd, 'happy: rev-parse cwd is the review worktree', vim.inspect(revparse_call.opts))
  end

  ok(diff_idx ~= nil, 'happy: DiffviewOpen issued')
  ok(fetch_idx and diff_idx and fetch_idx < diff_idx, 'happy: fetch precedes diff')
  if diff_idx then
    ok(calls[diff_idx].cmd == 'DiffviewOpen deadbeef...HEAD', 'happy: revspec from resolved target', calls[diff_idx].cmd)
  end

  ok(state.get() and state.get().id == 99, 'happy: active-PR state set after a successful diff open')
  ok(
    state.get() and state.get().base == 'deadbeef',
    'happy: active-PR state captures the resolved diff base (signs.lua needs it for diff1_plain/diff1_raw hunks)'
  )

  -- Threads are fetched and wired into signs AFTER the diff opens and the active-PR
  -- state is captured (the threads route needs ctx.repositoryId/project from state).
  local threads_idx = index_of(function(c)
    return c.kind == 'system' and vim.tbl_contains(c.cmd, 'pullRequestThreads')
  end)
  ok(threads_idx ~= nil, 'happy: PR comment threads fetched')
  ok(diff_idx and threads_idx and diff_idx < threads_idx, 'happy: threads fetched after DiffviewOpen')

  local fns = {}
  for _, c in ipairs(signs_calls) do
    table.insert(fns, c.fn)
  end
  ok(vim.deep_equal(fns, { 'set_threads', 'attach', 'refresh' }), 'happy: signs wired in order (set_threads, attach, refresh)', vim.inspect(fns))
  ok(
    signs_calls[1] and vim.deep_equal(signs_calls[1].list, {}),
    'happy: set_threads receives the decoded (empty) thread list',
    vim.inspect(signs_calls[1] and signs_calls[1].list)
  )

  -- The follower pane attaches after signs, once threads are wired -- both read the
  -- same diffview state, so neither has anything to show before the diff is open.
  local view_fns = {}
  for _, c in ipairs(view_calls) do
    table.insert(view_fns, c.fn)
  end
  ok(vim.deep_equal(view_fns, { 'attach' }), 'happy: view attached', vim.inspect(view_fns))
end

-- The plain route's existing-local-branch arm. `az repos pr checkout` (the command this
-- replaced) did fetch -> checkout -> pull, so a stale-but-fast-forwardable local branch was
-- silently brought up to the PR head and opened. These three cases pin that back, and pin
-- that the ff-ability verdict is taken BEFORE anything mutates the worktree.
local function git_call(subcommand, second)
  return index_of(function(c)
    return c.kind == 'system' and c.cmd[1] == 'git' and vim.tbl_contains(c.cmd, subcommand) and (not second or vim.tbl_contains(c.cmd, second))
  end)
end
local function error_msg()
  for _, n in ipairs(notifications) do
    if n.level == vim.log.levels.ERROR then
      return n.msg
    end
  end
  return nil
end

-- (a) Already at the PR head: unchanged behavior -- a plain checkout, nothing merged.
do
  reset()
  review.open(70)

  local checkout_idx = git_call('checkout')
  ok(checkout_idx ~= nil, 'at head: the existing branch is checked out')
  if checkout_idx then
    ok(
      vim.deep_equal(calls[checkout_idx].cmd, { 'git', '-c', 'submodule.recurse=false', 'checkout', 'pr-branch' }),
      'at head: a plain checkout, no -b',
      vim.inspect(calls[checkout_idx].cmd)
    )
  end
  ok(git_call('merge') == nil, 'at head: nothing is merged')
  ok(git_call('merge-base') == nil, 'at head: no ff-ability check is needed')
  ok(#cmd_calls() == 1, 'at head: the review opens', #cmd_calls())
end

-- (a') No local branch yet (`rev-parse --verify --quiet` exits 1): created at the PR head.
-- Nothing to compare, so no ff-ability question arises.
do
  reset({ verify_result = { code = 1, stdout = '', stderr = '' } })
  review.open(73)

  local checkout_idx = git_call('checkout')
  ok(checkout_idx ~= nil, 'no local branch: a branch is created')
  if checkout_idx then
    ok(
      vim.deep_equal(calls[checkout_idx].cmd, { 'git', '-c', 'submodule.recurse=false', 'checkout', '-b', 'pr-branch', 'deadbeef' }),
      'no local branch: created at the fetched PR head',
      vim.inspect(calls[checkout_idx].cmd)
    )
  end
  ok(git_call('merge-base') == nil, 'no local branch: no ff-ability check')
  ok(git_call('merge') == nil, 'no local branch: nothing is merged')
  ok(#cmd_calls() == 1, 'no local branch: the review opens', #cmd_calls())
end

-- (b) Stale but fast-forwardable: the branch is brought up to the PR head and the review
-- opens, rather than aborting and telling the user to fix it by hand.
do
  reset({ verify_result = { code = 0, stdout = 'cafebabe\n', stderr = '' } })
  review.open(71)

  local ancestor_idx = git_call('merge-base')
  ok(ancestor_idx ~= nil, 'stale: ff-ability is checked')
  if ancestor_idx then
    ok(
      vim.deep_equal(calls[ancestor_idx].cmd, { 'git', '-c', 'submodule.recurse=false', 'merge-base', '--is-ancestor', 'cafebabe', 'deadbeef' }),
      'stale: is-ancestor compares the branch tip against the PR head',
      vim.inspect(calls[ancestor_idx].cmd)
    )
  end
  local checkout_idx = git_call('checkout')
  ok(checkout_idx ~= nil, 'stale: the branch is checked out')
  ok(ancestor_idx and checkout_idx and ancestor_idx < checkout_idx, 'stale: ff-ability is decided before the worktree is mutated')

  local merge_idx = git_call('merge')
  ok(merge_idx ~= nil, 'stale: the branch is fast-forwarded to the PR head')
  if merge_idx then
    ok(
      vim.deep_equal(calls[merge_idx].cmd, { 'git', '-c', 'submodule.recurse=false', 'merge', '--ff-only', 'deadbeef' }),
      'stale: ff-only merge argv (never a merge commit, never a force-move)',
      vim.inspect(calls[merge_idx].cmd)
    )
    ok(checkout_idx and checkout_idx < merge_idx, 'stale: checked out before merging')
  end
  ok(error_msg() == nil, 'stale: no error', tostring(error_msg()))
  ok(#cmd_calls() == 1, 'stale: the review opens on the updated branch', #cmd_calls())
  ok(state.get() and state.get().id == 71, 'stale: active-PR state set')
end

-- (c) Genuinely diverged (the branch tip is not an ancestor of the PR head, so --ff-only
-- would refuse): abort fail-loud AND leave the worktree alone -- the verdict is taken before
-- any checkout, so the user is never stranded on the stale branch.
do
  state.set({ id = 'previous-pr', repositoryId = 'previous-repo', project = 'previous' })
  reset({ verify_result = { code = 0, stdout = 'cafebabe\n', stderr = '' }, is_ancestor_result = { code = 1, stdout = '', stderr = '' } })
  review.open(72)

  ok(git_call('checkout') == nil, 'diverged: the worktree is never switched onto the stale branch')
  ok(git_call('merge') == nil, 'diverged: nothing is merged')
  ok(#cmd_calls() == 0, 'diverged: DiffviewOpen never called')
  local msg = error_msg()
  ok(msg ~= nil, 'diverged: notifies at ERROR')
  if msg then
    ok(msg:find('pr-branch', 1, true) ~= nil, 'diverged: the ERROR names the branch', msg)
    ok(msg:find('cafebabe', 1, true) ~= nil, 'diverged: the ERROR names the local tip', msg)
    ok(msg:find('deadbeef', 1, true) ~= nil, 'diverged: the ERROR names the PR head', msg)
  end
  ok(state.get() and state.get().id == 'previous-pr', 'diverged: active-PR state left untouched', vim.inspect(state.get()))
end

-- A show_pr failure aborts: no fetch, no checkout, no diff, an ERROR notify. show_pr is now
-- the FIRST call of the flow (the checkout needs its sourceRefName), so nothing at all
-- follows it and the worktree is never touched.
do
  reset()
  show_result = { code = 1, stdout = '', stderr = 'boom' }
  review.open(1)

  ok(#system_calls() == 1, 'show_pr failure: only the failing show_pr ran, no fetch or checkout', #system_calls())
  ok(#cmd_calls() == 0, 'show_pr failure: DiffviewOpen never called')
  local has_error = false
  for _, n in ipairs(notifications) do
    if n.level == vim.log.levels.ERROR then
      has_error = true
    end
  end
  ok(has_error, 'show_pr failure: notifies at ERROR')
end

-- A git fetch failure aborts: no diff, an ERROR notify, and the active-PR
-- state must NOT have switched to this PR — no correct diff opened, so a
-- subsequent :AdoPrComment must not be able to post against it.
do
  state.set({ id = 'previous-pr', repositoryId = 'previous-repo', project = 'previous' })
  reset({ fetch_result = { code = 1, stdout = '', stderr = 'no route to host' } })
  review.open(2)

  ok(#cmd_calls() == 0, 'fetch failure: DiffviewOpen never called')
  local has_error = false
  for _, n in ipairs(notifications) do
    if n.level == vim.log.levels.ERROR then
      has_error = true
    end
  end
  ok(has_error, 'fetch failure: notifies at ERROR')
  ok(state.get() and state.get().id == 'previous-pr', 'fetch failure: active-PR state left untouched', vim.inspect(state.get()))
end

-- A persistent git fetch failure retries with a WARN per failed attempt
-- before the final ERROR — the repo's "retry-with-warning, then raise"
-- convention for external calls.
do
  reset({ fetch_result = { code = 1, stdout = '', stderr = 'no route to host' } })
  review.open(5)

  local fetch_attempts = 0
  for _, c in ipairs(system_calls()) do
    if c.cmd[1] == 'git' and git_args(c.cmd)[1] == 'fetch' then
      fetch_attempts = fetch_attempts + 1
    end
  end
  ok(fetch_attempts > 1, 'persistent fetch failure: retried more than once', fetch_attempts)

  local warn_count, error_count = 0, 0
  for _, n in ipairs(notifications) do
    if n.level == vim.log.levels.WARN then
      warn_count = warn_count + 1
    end
    if n.level == vim.log.levels.ERROR then
      error_count = error_count + 1
    end
  end
  ok(warn_count == fetch_attempts - 1, 'persistent fetch failure: WARN per failed attempt except the last', warn_count .. ' vs ' .. (fetch_attempts - 1))
  ok(error_count > 0, 'persistent fetch failure: raises ERROR after the final attempt')
  ok(#cmd_calls() == 0, 'persistent fetch failure: DiffviewOpen never called')
end

-- A missing targetRefName in the PR payload aborts at base resolution: the source branch was
-- already fetched and checked out by then (that step only needs sourceRefName), but no diff
-- opens and the active-PR state does not switch.
do
  state.set({ id = 'previous-pr', repositoryId = 'previous-repo', project = 'previous' })
  reset({ target_ref = '' })
  review.open(3)

  local target_fetch_idx = index_of(function(c)
    return c.kind == 'system' and c.cmd[1] == 'git' and vim.tbl_contains(c.cmd, 'refs/heads/main')
  end)
  ok(target_fetch_idx == nil, 'missing targetRefName: no target-ref fetch issued')
  ok(#cmd_calls() == 0, 'missing targetRefName: DiffviewOpen never called')
  local has_error = false
  for _, n in ipairs(notifications) do
    if n.level == vim.log.levels.ERROR then
      has_error = true
    end
  end
  ok(has_error, 'missing targetRefName: notifies at ERROR')
  ok(state.get() and state.get().id == 'previous-pr', 'missing targetRefName: active-PR state left untouched', vim.inspect(state.get()))
end

-- A PR-comment-threads fetch failure does NOT abort the review: the diff already opened
-- successfully, so it warns and signs an empty thread list rather than losing the diff.
do
  reset({ threads_result = { code = 1, stdout = '', stderr = 'no route to host' } })
  review.open(6)

  ok(#cmd_calls() == 1, 'threads failure: DiffviewOpen still ran', #cmd_calls())
  ok(state.get() and state.get().id == 6, 'threads failure: active-PR state still set')

  local has_warn = false
  for _, n in ipairs(notifications) do
    if n.level == vim.log.levels.WARN then
      has_warn = true
    end
  end
  ok(has_warn, 'threads failure: notifies at WARN, not ERROR')

  local fns = {}
  for _, c in ipairs(signs_calls) do
    table.insert(fns, c.fn)
  end
  ok(vim.deep_equal(fns, { 'set_threads', 'attach', 'refresh' }), 'threads failure: signs still wired', vim.inspect(fns))
  ok(
    signs_calls[1] and vim.deep_equal(signs_calls[1].list, {}),
    'threads failure: set_threads receives an empty list, not nil',
    vim.inspect(signs_calls[1] and signs_calls[1].list)
  )
end

-- Diffview unavailable: the vim-fugitive fallback must not attach the follower
-- pane (it depends on Diffview window/scene APIs it doesn't have, and its
-- teardown relies on DiffviewViewClosed, which never fires without Diffview) --
-- only an INFO notify that the pane needs diffview.nvim.
do
  local saved_diffview = package.loaded['diffview']
  package.loaded['diffview'] = nil
  reset()
  review.open(7)
  package.loaded['diffview'] = saved_diffview

  ok(#cmd_calls() == 1, 'diffview unavailable: fugitive fallback still opens', #cmd_calls())
  local cmd_idx = index_of(function(c)
    return c.kind == 'cmd'
  end)
  if cmd_idx then
    ok(calls[cmd_idx].cmd:match('^Git difftool ') ~= nil, 'diffview unavailable: Git difftool fallback used', calls[cmd_idx].cmd)
  end
  ok(#view_calls == 0, 'diffview unavailable: view.attach not called', vim.inspect(view_calls))

  local has_info = false
  for _, n in ipairs(notifications) do
    if n.level == vim.log.levels.INFO then
      has_info = true
    end
  end
  ok(has_info, 'diffview unavailable: notifies INFO that the thread pane needs diffview.nvim')
end

-- A rev-parse failure (fetch succeeded but FETCH_HEAD won't resolve) aborts.
do
  reset({ revparse_result = { code = 1, stdout = '', stderr = 'unknown revision' } })
  review.open(4)

  ok(#cmd_calls() == 0, 'rev-parse failure: DiffviewOpen never called')
  local has_error = false
  for _, n in ipairs(notifications) do
    if n.level == vim.log.levels.ERROR then
      has_error = true
    end
  end
  ok(has_error, 'rev-parse failure: notifies at ERROR')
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
