-- Smoke tests for the detached review-worktree checkout route
-- (docs/specs/pr-checkout-robustness.md, issue #16): what review.open actually invokes when
-- the repo already has other worktrees. The routing DECISION itself is pure and covered in
-- tests/worktree_route_spec.lua; this file pins the git adapter's wiring -- which command runs
-- where, that the review relocates only on success, and that every failed step surfaces as an
-- ERROR naming it. Same stubbing style as tests/review_base_spec.lua (vim.system / vim.cmd /
-- vim.notify at review.lua's module boundary), plus vim.fn.getcwd and vim.fn.chdir so the
-- test process itself never moves.
-- Run headless: `nvim --headless -l tests/review_worktree_spec.lua`.
package.path = './lua/?.lua;./lua/?/init.lua;' .. package.path

local config = require('ado-pr.config')

package.loaded['diffview'] = {}
package.loaded['ado-pr.signs'] = { attach = function() end, refresh = function() end }
package.loaded['ado-pr.resolved_threads'] = {
  set_threads = function() end,
  pr_level_count = function()
    return 0
  end,
}
package.loaded['ado-pr.view'] = { attach = function() end }

local review = require('ado-pr.review')
local state = require('ado-pr.state')

local failures, count = {}, 0
local function ok(cond, name, detail)
  count = count + 1
  if not cond then
    table.insert(failures, name .. (detail and ('  (' .. detail .. ')') or ''))
  end
end

-- A fake multi-worktree repo: the invoking worktree plus one other, so the routing decision
-- is "detached review worktree" and the default target is their sibling `prreview`.
local INVOKING = '/fake/proj/main'
local OTHER = '/fake/proj/feature'
local HEAD_SHA = 'deadbeef'

local calls, notifications
local worktree_list_result, worktree_add_result, detach_result, diff_raw_result, chdirs
local cmd_error_on
local review_worktree_exists
-- Where the command is run from, per case: the invoking worktree normally, but the review
-- worktree itself for the second-checkout-in-a-session case (the first routed checkout
-- leaves Neovim's cwd there).
local invoking_cwd

local function waits(result)
  return {
    wait = function()
      return result
    end,
  }
end

local real_system, real_cmd, real_notify = vim.system, vim.cmd, vim.notify
local real_getcwd, real_chdir = vim.fn.getcwd, vim.fn.chdir

local function argv_has(cmd, needle)
  return vim.tbl_contains(cmd, needle)
end

local function stub_all()
  calls, notifications, chdirs = {}, {}, {}
  vim.system = function(cmd, opts)
    table.insert(calls, { kind = 'system', cmd = cmd, opts = opts })
    if cmd[1] == 'git' then
      local args, first = {}, 2
      while cmd[first] == '-c' do
        first = first + 2
      end
      for j = first, #cmd do
        table.insert(args, cmd[j])
      end
      if args[1] == 'worktree' and args[2] == 'list' then
        return waits(worktree_list_result)
      elseif args[1] == 'worktree' and args[2] == 'add' then
        return waits(worktree_add_result)
      elseif args[1] == 'rev-parse' and args[2] == '--show-toplevel' then
        return waits({ code = 0, stdout = invoking_cwd .. '\n', stderr = '' })
      elseif args[1] == 'rev-parse' then -- FETCH_HEAD, both fetch resolutions
        return waits({ code = 0, stdout = HEAD_SHA .. '\n', stderr = '' })
      elseif args[1] == 'fetch' then
        return waits({ code = 0, stdout = '', stderr = '' })
      elseif args[1] == 'checkout' then
        return waits(detach_result)
      elseif args[1] == 'diff' then
        return waits(diff_raw_result)
      end
      error('unexpected git subcommand: ' .. vim.inspect(cmd))
    end
    if vim.tbl_contains(cmd, 'show') then
      return waits({
        code = 0,
        stdout = vim.json.encode({
          repository = { id = 'repo-guid', project = { name = 'My Project' } },
          targetRefName = 'refs/heads/main',
          sourceRefName = 'refs/heads/pr-branch',
        }),
        stderr = '',
      })
    elseif vim.tbl_contains(cmd, 'pullRequestThreads') then
      return waits({ code = 0, stdout = vim.json.encode({ count = 0, value = {} }), stderr = '' })
    end
    error('unexpected vim.system call: ' .. vim.inspect(cmd))
  end
  vim.cmd = function(c)
    table.insert(calls, { kind = 'cmd', cmd = c })
    -- Substring of the ex-command to throw on, or nil for "none throws" -- simulates an
    -- operational Diffview failure (a DiffviewOpen that errors even though diffview.nvim IS
    -- installed), which is a different failure mode from a missing diffview.nvim.
    if cmd_error_on and c:find(cmd_error_on, 1, true) then
      error('Diffview: ' .. c .. ' failed')
    end
  end
  vim.notify = function(msg, level)
    table.insert(notifications, { msg = msg, level = level })
  end
  vim.fn.getcwd = function()
    return invoking_cwd
  end
  vim.fn.chdir = function(path)
    table.insert(chdirs, path)
    return ''
  end
end

local function reset(opts)
  opts = opts or {}
  config.setup({
    organization = 'https://dev.azure.com/Org',
    project = 'My Project',
    review_worktree = opts.review_worktree or 'prreview',
  })
  review_worktree_exists = opts.review_worktree_exists or false
  invoking_cwd = opts.cwd or INVOKING
  stub_all()
  local entries = { 'worktree ' .. INVOKING, 'branch refs/heads/main', '', 'worktree ' .. OTHER, 'detached', '' }
  if review_worktree_exists then
    vim.list_extend(entries, { 'worktree ' .. (opts.existing_path or '/fake/proj/prreview'), 'detached', '' })
  end
  worktree_list_result = opts.worktree_list_result or { code = 0, stdout = table.concat(entries, '\n'), stderr = '' }
  worktree_add_result = opts.worktree_add_result or { code = 0, stdout = '', stderr = '' }
  detach_result = opts.detach_result or { code = 0, stdout = '', stderr = '' }
  diff_raw_result = opts.diff_raw_result or { code = 0, stdout = '', stderr = '' }
  cmd_error_on = nil
end

local function find(pred)
  for i, c in ipairs(calls) do
    if pred(c) then
      return i, c
    end
  end
end
local function git_call(subcommand, second)
  return find(function(c)
    return c.kind == 'system' and c.cmd[1] == 'git' and argv_has(c.cmd, subcommand) and (not second or argv_has(c.cmd, second))
  end)
end
local function level_msg(level)
  for _, n in ipairs(notifications) do
    if n.level == level then
      return n.msg
    end
  end
end

-- The headline case (issue #16): a repo with another worktree checks the PR out into a
-- freshly created DETACHED sibling worktree, relocates there, and opens the diff -- where
-- the old `az repos pr checkout` silently no-op'd when the branch was checked out elsewhere.
do
  reset()
  review.open(42)

  local add_idx, add = git_call('worktree', 'add')
  ok(add_idx ~= nil, 'absent: a review worktree is created')
  if add then
    ok(
      vim.deep_equal(add.cmd, { 'git', '-c', 'submodule.recurse=false', 'worktree', 'add', '--detach', '/fake/proj/prreview', HEAD_SHA }),
      'absent: worktree add argv is detached, at the sibling path, at the fetched PR head',
      vim.inspect(add.cmd)
    )
    ok(add.opts and add.opts.cwd == INVOKING, 'absent: worktree add runs from the invoking worktree', vim.inspect(add.opts))
  end

  ok(vim.deep_equal(chdirs, { '/fake/proj/prreview' }), 'absent: the review relocates to the new worktree exactly once', vim.inspect(chdirs))

  local diff_idx = find(function(c)
    return c.kind == 'cmd'
  end)
  ok(diff_idx ~= nil, 'absent: DiffviewOpen issued')
  ok(add_idx and diff_idx and add_idx < diff_idx, 'absent: the worktree is created before the diff opens')
  ok(state.get() and state.get().repo_root == '/fake/proj/prreview', 'absent: state.repo_root is the review worktree', vim.inspect(state.get()))

  -- Threads and the diff base are resolved IN the review worktree, not the invoking one.
  local _, base_fetch = find(function(c)
    return c.kind == 'system' and c.cmd[1] == 'git' and argv_has(c.cmd, 'refs/heads/main')
  end)
  ok(base_fetch and base_fetch.opts.cwd == '/fake/proj/prreview', 'absent: the diff-base fetch runs in the review worktree', vim.inspect(base_fetch))
end

-- Reuse: with the review worktree already registered, the PR is checked out INTO it
-- (detached) and no second worktree is created -- the "reused across PR checkouts in the
-- same session" criterion.
do
  reset({ review_worktree_exists = true })
  review.open(43)

  ok(git_call('worktree', 'add') == nil, 'present: no second review worktree is created')
  local _, detach = git_call('checkout', '--detach')
  ok(detach ~= nil, 'present: the PR head is checked out detached in the existing worktree')
  if detach then
    ok(argv_has(detach.cmd, HEAD_SHA), 'present: checkout --detach targets the fetched PR head', vim.inspect(detach.cmd))
    ok(detach.opts and detach.opts.cwd == '/fake/proj/prreview', 'present: it runs IN the review worktree', vim.inspect(detach.opts))
    ok(argv_has(detach.cmd, 'submodule.recurse=false'), 'present: submodule recursion stays off', vim.inspect(detach.cmd))
  end
  ok(vim.deep_equal(chdirs, { '/fake/proj/prreview' }), 'present: still relocates to the review worktree', vim.inspect(chdirs))
end

-- The SECOND :AdoPr of a session, which is where the reuse criterion actually bites: the
-- first routed checkout left Neovim's cwd in the review worktree, so this one is invoked
-- from inside it. It must reuse that worktree in place -- not create a second one, and not
-- read "target == current worktree" as a misconfiguration and abort.
do
  reset({ cwd = '/fake/proj/prreview', review_worktree_exists = true })
  review.open(50)

  ok(git_call('worktree', 'add') == nil, 'second checkout: no second review worktree is created')
  local _, detach = git_call('checkout', '--detach')
  ok(detach ~= nil, 'second checkout: the new PR head is checked out detached')
  if detach then
    ok(detach.opts and detach.opts.cwd == '/fake/proj/prreview', 'second checkout: in the review worktree it is already in', vim.inspect(detach.opts))
  end
  ok(#chdirs == 0, 'second checkout: already there, so no relocation', vim.inspect(chdirs))
  local error_msg = level_msg(vim.log.levels.ERROR)
  ok(error_msg == nil, 'second checkout: no error', tostring(error_msg))
  ok(state.get() and state.get().id == 50, 'second checkout: the review opens', vim.inspect(state.get()))
end

-- The name/location is configurable via setup(): a bare name lands next to the invoking
-- worktree, an absolute path is used as given.
do
  reset({ review_worktree = 'pr-review-here' })
  review.open(44)
  local _, add = git_call('worktree', 'add')
  ok(add and argv_has(add.cmd, '/fake/proj/pr-review-here'), 'configured: a bare name is a sibling of the invoking worktree', vim.inspect(add and add.cmd))

  reset({ review_worktree = '/elsewhere/reviews' })
  review.open(45)
  local _, abs_add = git_call('worktree', 'add')
  ok(abs_add and argv_has(abs_add.cmd, '/elsewhere/reviews'), 'configured: an absolute path is used as-is', vim.inspect(abs_add and abs_add.cmd))
  ok(vim.deep_equal(chdirs, { '/elsewhere/reviews' }), 'configured: the review relocates to the configured path', vim.inspect(chdirs))
end

-- Fail-loud, step by step: nothing silently no-ops, the user is never relocated on a failure,
-- and no diff opens.
for _, case in ipairs({
  {
    label = 'the worktree listing',
    opts = { worktree_list_result = { code = 128, stdout = '', stderr = 'not a git repository' } },
    step = 'git worktree list',
  },
  {
    label = 'worktree creation',
    opts = { worktree_add_result = { code = 128, stdout = '', stderr = 'is already checked out' } },
    step = 'git worktree add',
  },
  {
    label = 'the detached checkout',
    opts = { review_worktree_exists = true, detach_result = { code = 1, stdout = '', stderr = 'local changes would be overwritten' } },
    step = 'git checkout --detach',
  },
}) do
  state.set({ id = 'previous-pr', repositoryId = 'previous-repo', project = 'previous' })
  reset(case.opts)
  review.open(46)

  local msg = level_msg(vim.log.levels.ERROR)
  ok(msg ~= nil, 'failure (' .. case.label .. '): notifies at ERROR')
  ok(msg and msg:find(case.step, 1, true) ~= nil, 'failure (' .. case.label .. '): the ERROR names the failed step', tostring(msg))
  ok(#chdirs == 0, 'failure (' .. case.label .. '): the user is not relocated', vim.inspect(chdirs))
  ok(find(function(c)
    return c.kind == 'cmd'
  end) == nil, 'failure (' .. case.label .. '): no diff opens')
  ok(state.get() and state.get().id == 'previous-pr', 'failure (' .. case.label .. '): active-PR state left untouched', vim.inspect(state.get()))
end

-- The diff open is the one step that runs AFTER the relocation, so an operational Diffview
-- failure there is the only way the user can end up stranded in the review worktree. It must
-- put them back in the invoking worktree, report at ERROR, and leave the previous active-PR
-- state in place -- the same guard select_iteration and reopen_full_view already have.
do
  state.set({ id = 'previous-pr', repositoryId = 'previous-repo', project = 'previous' })
  reset()
  cmd_error_on = 'DiffviewOpen'

  local call_ok = pcall(review.open, 49)
  cmd_error_on = nil

  ok(call_ok, 'diff-open failure: error is handled, not propagated to the caller')
  ok(vim.deep_equal(chdirs, { '/fake/proj/prreview', INVOKING }), 'diff-open failure: the user is relocated back to the invoking worktree', vim.inspect(chdirs))
  ok(state.get() and state.get().id == 'previous-pr', 'diff-open failure: active-PR state left untouched', vim.inspect(state.get()))
  ok(level_msg(vim.log.levels.ERROR) ~= nil, 'diff-open failure: notifies at ERROR', vim.inspect(notifications))
end

-- A submodule pointer change is reported once, at INFO, after the diff is open -- the
-- checkout never initializes submodules, so this is the only place that change surfaces.
do
  reset({ diff_raw_result = { code = 0, stdout = ':160000 160000 1234567 89abcde M\tvendor/T2.ServiceCatalogue\n', stderr = '' } })
  review.open(47)
  local msg = level_msg(vim.log.levels.INFO)
  ok(msg ~= nil and msg:find('vendor/T2.ServiceCatalogue', 1, true) ~= nil, 'submodule: an INFO notice names the changed submodule', tostring(msg))
end

-- A failed `git diff --raw` must not lose an already-open review: WARN, and the diff stays.
do
  reset({ diff_raw_result = { code = 1, stdout = '', stderr = 'bad revision' } })
  review.open(48)
  ok(level_msg(vim.log.levels.WARN) ~= nil, 'submodule: a failed check warns rather than aborting')
  ok(state.get() and state.get().id == 48, 'submodule: the review is still open', vim.inspect(state.get()))
end

vim.system = real_system
vim.cmd = real_cmd
vim.notify = real_notify
vim.fn.getcwd = real_getcwd
vim.fn.chdir = real_chdir

if #failures > 0 then
  io.stderr:write(('FAIL %d/%d\n'):format(#failures, count))
  for _, f in ipairs(failures) do
    io.stderr:write('  - ' .. f .. '\n')
  end
  os.exit(1)
end
io.write(('ok  %d assertions\n'):format(count))
os.exit(0)
