-- Tests for ado-pr.worktree's pure half (docs/specs/pr-checkout-robustness.md): the
-- `git worktree list --porcelain` parser, the refs/heads/<name> -> <name> conversion, and
-- the routing decision (worktree topology + config -> route + target path). The git
-- adapter around them (`git worktree add --detach`, checkout) is smoke-tested in
-- tests/review_worktree_spec.lua, mirroring the anchor.resolve / anchor.current split.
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

-- The porcelain parser. Records are blank-line separated; only the `worktree <path>` line
-- and the `bare` marker matter to the routing decision.
do
  local single = table.concat({
    'worktree /home/me/repo',
    'HEAD 1111111111111111111111111111111111111111',
    'branch refs/heads/main',
    '',
  }, '\n')
  eq(worktree.parse_worktrees(single), { { path = '/home/me/repo', bare = false } }, 'parse: a single linked worktree')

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
    { path = '/home/me/repo', bare = false },
    { path = '/home/me/repo-feature', bare = false },
  }, 'parse: two worktrees')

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
    { path = '/home/me/proj/.bare', bare = true },
    { path = '/home/me/proj/main', bare = false },
  }, 'parse: a bare record is kept, flagged bare')

  eq(worktree.parse_worktrees(''), {}, 'parse: empty output -> no entries')
  -- Windows paths come back with forward slashes from git, but a drive letter prefix; the
  -- parser must not choke on the colon.
  eq(worktree.parse_worktrees('worktree C:/Users/me/repo\nbare\n'), { { path = 'C:/Users/me/repo', bare = true } }, 'parse: a Windows path with a drive letter')
end

-- refs/heads/<name> -> <name>, so the plain route checks out a branch and not a local
-- branch literally named `refs/heads/foo`.
do
  ok(worktree.branch_name('refs/heads/feature/x') == 'feature/x', 'branch_name: strips refs/heads/')
  ok(worktree.branch_name('feature/x') == 'feature/x', 'branch_name: a bare name passes through')
  ok(worktree.branch_name('refs/remotes/origin/x') == 'refs/remotes/origin/x', 'branch_name: only refs/heads/ is stripped')
  ok(worktree.branch_name(nil) == nil, 'branch_name: nil in, nil out')
end

local ENTRY = function(path)
  return { path = path, bare = false }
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
    worktrees = { ENTRY('/home/me/proj/main'), ENTRY('/home/me/proj/prreview') },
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
    worktrees = { ENTRY('C:/proj/main'), ENTRY('C:/proj/prreview') },
    current = 'C:\\proj\\main\\',
    review_worktree = 'prreview',
  })
  eq(noisy, { route = 'detached-review', path = 'C:/proj/prreview', exists = true }, 'route: backslashes and a trailing slash still match an existing worktree')

  -- A configured path pointing at the INVOKING worktree is a configuration error: checking
  -- the PR out detached there is exactly the non-detached-conflict case the routing exists
  -- to avoid, and it would silently move the user's own checkout.
  local self_target = worktree.route({ worktrees = topology, current = '/home/me/proj/main', review_worktree = '/home/me/proj/main' })
  ok(self_target == nil, 'route: a review worktree equal to the invoking worktree is rejected', vim.inspect(self_target))
  local _, err = worktree.route({ worktrees = topology, current = '/home/me/proj/main', review_worktree = '/home/me/proj/main' })
  ok(err ~= nil and err:find('review worktree', 1, true) ~= nil, 'route: the rejection says which setting is wrong', tostring(err))
end

-- An empty/unreadable topology is not silently treated as "plain": the adapter could not
-- read `git worktree list`, so the routing question was never actually answered.
do
  local decision, err = worktree.route({ worktrees = {}, current = '/home/me/repo', review_worktree = 'prreview' })
  ok(decision == nil and err ~= nil, 'route: an empty worktree list is an error, not an implicit plain route', tostring(err))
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
