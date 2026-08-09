-- Tests for ado-pr.worktree's pure half (docs/specs/pr-checkout-robustness.md): the
-- `git worktree list --porcelain` parser, the refs/heads/<name> -> <name> conversion, and
-- the routing decision (worktree topology + config -> route + target path). The git
-- adapter around them (`git worktree add --detach`, checkout) is smoke-tested in
-- tests/review_worktree_spec.lua, mirroring the anchor.resolve / anchor.current split --
-- with one deliberate exception at the end of this file, the prunable-entry recreation,
-- which is meaningless apart from the parser change it completes (see the note there).
-- Run headless: `nvim --headless -l tests/worktree_route_spec.lua`.
package.path = './lua/?.lua;./lua/?/init.lua;' .. package.path

local worktree = require('ado-pr.worktree')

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

-- The porcelain parser. Records are blank-line separated; the `worktree <path>` line plus
-- the `bare`, `prunable` and `detached`/`branch` state are what the routing decision needs.
do
  local single = table.concat({
    'worktree /home/me/repo',
    'HEAD 1111111111111111111111111111111111111111',
    'branch refs/heads/main',
    '',
  }, '\n')
  eq(worktree.parse_worktrees(single), { { path = '/home/me/repo', bare = false, prunable = false, detached = false } }, 'parse: a single linked worktree')

  local many = table.concat({
    'worktree /home/me/repo',
    'HEAD 1111111111111111111111111111111111111111',
    'branch refs/heads/main',
    '',
    'worktree /home/me/repo-feature',
    'HEAD 2222222222222222222222222222222222222222',
    'detached',
    '',
  }, '\n')
  eq(worktree.parse_worktrees(many), {
    { path = '/home/me/repo', bare = false, prunable = false, detached = false },
    { path = '/home/me/repo-feature', bare = false, prunable = false, detached = true },
  }, 'parse: two worktrees')

  -- A worktree whose directory was deleted without `git worktree remove` stays REGISTERED,
  -- and git flags the record `prunable <reason>`. Treating it as live sends the adapter at a
  -- nonexistent cwd, which vim.system raises on rather than returning a failed result.
  local gone = table.concat({
    'worktree /home/me/proj/main',
    'HEAD 4444444444444444444444444444444444444444',
    'branch refs/heads/main',
    '',
    'worktree /home/me/proj/prreview',
    'HEAD 5555555555555555555555555555555555555555',
    'detached',
    'prunable gitdir file points to non-existent location',
    '',
  }, '\n')
  eq(worktree.parse_worktrees(gone), {
    { path = '/home/me/proj/main', bare = false, prunable = false, detached = false },
    { path = '/home/me/proj/prreview', bare = false, prunable = true, detached = true },
  }, 'parse: a deleted-on-disk worktree is flagged prunable')

  -- The bare-worktree layout (a `.bare/` dir plus one dir per branch) is a real setup for
  -- this plugin's users; `git worktree list` reports the bare repo as its own record. It is
  -- COUNTED like any other entry -- the spec's rule is "more than 1 entry means route
  -- through the review worktree", and a bare repo always implies linked worktrees anyway.
  local bare = table.concat({
    'worktree /home/me/proj/.bare',
    'bare',
    '',
    'worktree /home/me/proj/main',
    'HEAD 3333333333333333333333333333333333333333',
    'branch refs/heads/main',
    '',
  }, '\n')
  eq(worktree.parse_worktrees(bare), {
    { path = '/home/me/proj/.bare', bare = true, prunable = false, detached = false },
    { path = '/home/me/proj/main', bare = false, prunable = false, detached = false },
  }, 'parse: a bare record is kept, flagged bare')

  eq(worktree.parse_worktrees(''), {}, 'parse: empty output -> no entries')
  -- Windows paths come back with forward slashes from git, but a drive letter prefix; the
  -- parser must not choke on the colon.
  eq(
    worktree.parse_worktrees('worktree C:/Users/me/repo\nbare\n'),
    { { path = 'C:/Users/me/repo', bare = true, prunable = false, detached = false } },
    'parse: a Windows path with a drive letter'
  )
end

-- refs/heads/<name> -> <name>, so the plain route checks out a branch and not a local
-- branch literally named `refs/heads/foo`.
do
  ok(worktree.branch_name('refs/heads/feature/x') == 'feature/x', 'branch_name: strips refs/heads/')
  ok(worktree.branch_name('feature/x') == 'feature/x', 'branch_name: a bare name passes through')
  ok(worktree.branch_name('refs/remotes/origin/x') == 'refs/remotes/origin/x', 'branch_name: only refs/heads/ is stripped')
  ok(worktree.branch_name(nil) == nil, 'branch_name: nil in, nil out')
end

-- An ordinary worktree: checked out ON a branch, like the user's own. A review worktree is
-- always DETACHED instead (`worktree add --detach`), and route uses that difference to tell
-- a reusable review target from someone's real checkout -- so the two need separate helpers.
local ENTRY = function(path)
  return { path = path, bare = false, prunable = false, detached = false }
end
local DETACHED = function(path)
  return { path = path, bare = false, prunable = false, detached = true }
end

-- Exactly one worktree: today's behavior, checkout in place. No target path is invented.
do
  local decision = worktree.route({
    worktrees = { ENTRY('/home/me/repo') },
    current = '/home/me/repo',
    review_worktree = 'prreview',
  })
  eq(decision, { route = 'plain', path = '/home/me/repo', exists = true }, 'route: a single-worktree repo stays plain')
end

-- More than one worktree: route through the detached review worktree, sibling to the
-- invoking one, and report that it does not exist yet so the adapter creates it.
do
  local decision = worktree.route({
    worktrees = { ENTRY('/home/me/proj/main'), ENTRY('/home/me/proj/feature') },
    current = '/home/me/proj/main',
    review_worktree = 'prreview',
  })
  eq(decision, { route = 'detached-review', path = '/home/me/proj/prreview', exists = false }, 'route: multi-worktree, review worktree absent')
end

-- The same topology once the review worktree exists: same target, reused rather than
-- recreated (the adapter checks out into it instead of `worktree add`).
do
  local decision = worktree.route({
    worktrees = { ENTRY('/home/me/proj/main'), DETACHED('/home/me/proj/prreview') },
    current = '/home/me/proj/main',
    review_worktree = 'prreview',
  })
  eq(decision, { route = 'detached-review', path = '/home/me/proj/prreview', exists = true }, 'route: multi-worktree, review worktree present')
end

-- A bare repo plus one checkout is already "more than 1 entry": the review worktree is a
-- sibling of the invoking worktree, NOT of the bare repo.
do
  local decision = worktree.route({
    worktrees = { { path = '/home/me/proj/.bare', bare = true }, ENTRY('/home/me/proj/main') },
    current = '/home/me/proj/main',
    review_worktree = 'prreview',
  })
  eq(decision, { route = 'detached-review', path = '/home/me/proj/prreview', exists = false }, 'route: bare + one worktree routes through the review worktree')
end

-- Configured name variants.
do
  local topology = { ENTRY('/home/me/proj/main'), ENTRY('/home/me/proj/feature') }

  local named = worktree.route({ worktrees = topology, current = '/home/me/proj/main', review_worktree = 'review-here' })
  eq(
    named,
    { route = 'detached-review', path = '/home/me/proj/review-here', exists = false },
    'route: a configured bare name is a sibling of the invoking worktree'
  )

  -- An absolute configured path is used verbatim -- the escape hatch for a review worktree
  -- that lives outside the repo's own directory layout.
  local absolute = worktree.route({ worktrees = topology, current = '/home/me/proj/main', review_worktree = '/tmp/ado-review' })
  eq(absolute, { route = 'detached-review', path = '/tmp/ado-review', exists = false }, 'route: an absolute configured path is used as-is')

  local win_absolute = worktree.route({
    worktrees = { ENTRY('C:/proj/main'), ENTRY('C:/proj/feature') },
    current = 'C:/proj/main',
    review_worktree = 'D:\\reviews\\ado',
  })
  eq(win_absolute, { route = 'detached-review', path = 'D:/reviews/ado', exists = false }, 'route: a Windows absolute path is normalized to forward slashes')

  -- Separator and trailing-slash noise on either side must not make an existing review
  -- worktree look absent (which would send `git worktree add` at an occupied path).
  local noisy = worktree.route({
    worktrees = { ENTRY('C:/proj/main'), DETACHED('C:/proj/prreview') },
    current = 'C:\\proj\\main\\',
    review_worktree = 'prreview',
  })
  eq(noisy, { route = 'detached-review', path = 'C:/proj/prreview', exists = true }, 'route: backslashes and a trailing slash still match an existing worktree')

  -- Already IN the review worktree -- what every :AdoPr after the first one sees, since the
  -- first routed checkout leaves the session's cwd there. It must resolve to "reuse this
  -- worktree", not to an error: the alternative would abort every checkout but the first.
  local from_review = worktree.route({
    worktrees = { ENTRY('/home/me/proj/main'), ENTRY('/home/me/proj/feature'), DETACHED('/home/me/proj/prreview') },
    current = '/home/me/proj/prreview',
    review_worktree = 'prreview',
  })
  eq(
    from_review,
    { route = 'detached-review', path = '/home/me/proj/prreview', exists = true },
    'route: invoked FROM the review worktree, it reuses itself rather than erroring'
  )
end

-- review_worktree pointed at a worktree that is checked out ON A BRANCH -- the shape of the
-- user's own working worktree. Reusing it would mean `git checkout --detach` against their
-- real checkout, silently detaching it and repointing it at the PR. Reject instead.
do
  local decision, err = worktree.route({
    worktrees = { ENTRY('/home/me/proj/main'), ENTRY('/home/me/proj/feature') },
    current = '/home/me/proj/main',
    review_worktree = '/home/me/proj/main',
  })
  ok(decision == nil and err ~= nil, 'route: review_worktree on the attached current worktree is rejected', tostring(err))
  ok(err and err:find('/home/me/proj/main', 1, true) ~= nil, 'route: the rejection names the offending path', tostring(err))

  -- Not just the CURRENT one: any attached worktree would be detached the same way.
  local other, oerr = worktree.route({
    worktrees = { ENTRY('/home/me/proj/main'), ENTRY('/home/me/proj/feature') },
    current = '/home/me/proj/main',
    review_worktree = 'feature',
  })
  ok(other == nil and oerr ~= nil, "route: review_worktree on someone else's attached worktree is rejected too", tostring(oerr))
end

-- The legitimate mirror image, and the case the rejection must not swallow: invoked from
-- INSIDE the review worktree, which is detached because `worktree add --detach` made it. It
-- has the same target == current shape as the misconfiguration above and must still reuse.
do
  local decision, err = worktree.route({
    worktrees = { ENTRY('/home/me/proj/main'), DETACHED('/home/me/proj/prreview') },
    current = '/home/me/proj/prreview',
    review_worktree = 'prreview',
  })
  eq(
    decision,
    { route = 'detached-review', path = '/home/me/proj/prreview', exists = true },
    'route: an already-detached target is reused, even when it is the current worktree'
  )
  ok(err == nil, 'route: reusing a detached review worktree is not an error', tostring(err))
end

-- A registered-but-deleted review worktree must read as ABSENT, so the adapter recreates it
-- via `worktree add` rather than trying to run git inside a directory that isn't there.
do
  local prunable = DETACHED('/home/me/proj/prreview')
  prunable.prunable = true
  local decision = worktree.route({
    worktrees = { ENTRY('/home/me/proj/main'), prunable },
    current = '/home/me/proj/main',
    review_worktree = 'prreview',
  })
  eq(decision, { route = 'detached-review', path = '/home/me/proj/prreview', exists = false }, 'route: a prunable review worktree is absent, not reusable')
end

-- An empty/unreadable topology is not silently treated as "plain": the adapter could not
-- read `git worktree list`, so the routing question was never actually answered.
do
  local decision, err = worktree.route({ worktrees = {}, current = '/home/me/repo', review_worktree = 'prreview' })
  ok(decision == nil and err ~= nil, 'route: an empty worktree list is an error, not an implicit plain route', tostring(err))
end

-- One adapter case lives here rather than in tests/review_worktree_spec.lua because it is
-- the other half of the prunable-entry fix and only makes sense next to it: routing a
-- prunable entry to "absent" is not enough on its own, since git REFUSES `worktree add` at a
-- path it still has registered ("is a missing but already registered worktree"). The stale
-- registration has to be cleared first.
do
  require('ado-pr.config').setup({ organization = 'https://dev.azure.com/Org', project = 'My Project', review_worktree = 'prreview' })

  local calls = {}
  local real_system = vim.system
  vim.system = function(cmd, opts)
    table.insert(calls, cmd)
    local args, first = {}, 2
    while cmd[first] == '-c' do
      first = first + 2
    end
    for j = first, #cmd do
      table.insert(args, cmd[j])
    end
    local stdout = ''
    if args[1] == 'worktree' and args[2] == 'list' then
      stdout = table.concat({
        'worktree /fake/proj/main',
        'branch refs/heads/main',
        '',
        'worktree /fake/proj/prreview',
        'detached',
        'prunable gitdir file points to non-existent location',
        '',
      }, '\n')
    elseif args[1] == 'rev-parse' then
      stdout = '/fake/proj/main\n'
    end
    return {
      wait = function()
        return { code = 0, stdout = stdout, stderr = '' }
      end,
    }
  end

  local path, err = worktree.checkout('refs/heads/pr-branch', 'deadbeef', '/fake/proj/main')
  vim.system = real_system

  local function index_of(subcommand, second)
    for i, cmd in ipairs(calls) do
      if vim.tbl_contains(cmd, subcommand) and (not second or vim.tbl_contains(cmd, second)) then
        return i
      end
    end
  end
  local prune_idx, add_idx = index_of('prune'), index_of('worktree', 'add')
  ok(path == '/fake/proj/prreview' and err == nil, 'checkout: a prunable review worktree still resolves to its path', tostring(err))
  ok(prune_idx ~= nil, 'checkout: the stale registration is pruned')
  if prune_idx then
    ok(
      vim.deep_equal(calls[prune_idx], { 'git', '-c', 'submodule.recurse=false', 'worktree', 'prune' }),
      'checkout: prune argv keeps the submodule opt-out',
      vim.inspect(calls[prune_idx])
    )
  end
  ok(add_idx ~= nil, 'checkout: the review worktree is recreated')
  ok(prune_idx and add_idx and prune_idx < add_idx, 'checkout: pruned before adding, or the add would be refused')
  ok(index_of('--detach', 'checkout') == nil, 'checkout: git is never run inside the missing directory')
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
