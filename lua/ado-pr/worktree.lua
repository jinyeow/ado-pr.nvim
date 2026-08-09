-- Route a PR checkout through the repo's worktree topology
-- (docs/specs/pr-checkout-robustness.md).
--
-- A plain clone (one `git worktree list` entry) checks the PR's branch out in place, exactly
-- as before. A repo that already has other worktrees routes through a dedicated DETACHED
-- review worktree instead: `git worktree add --detach` succeeds even when the branch is
-- already checked out non-detached elsewhere, because git's exclusivity lock only blocks a
-- second NON-detached checkout. Routing through a detached worktree removes that conflict
-- structurally rather than working around it.
--
-- Split like anchor.lua: `parse_worktrees`/`branch_name`/`route` are pure and unit-tested
-- (tests/worktree_route_spec.lua); `M.checkout` is a thin git adapter, smoke-tested only.
--
-- No cmd.exe metacharacter guard here, unlike az.lua: that guard exists because `az.cmd` is a
-- BATCH file, spawned as `cmd.exe /d /c az.cmd ...`, so cmd re-parses the command line libuv
-- built. `git` is a real .exe spawned directly by libuv with its own argv quoting -- there is
-- no second parser to defend against.
local M = {}

-- Every git invocation below carries `-c submodule.recurse=false`: a checkout that
-- auto-initializes submodules fails outright when one is unreachable in this environment
-- ("Could not access submodule ..."), and a submodule's working-tree content is not what a
-- PR review needs. Reviewing a submodule's own commit range is a separate feature.
local GIT = { 'git', '-c', 'submodule.recurse=false' }

-- Build a git argv: GIT plus `args`, so the submodule opt-out can never be forgotten at a
-- call site.
local function git_argv(args)
  return vim.list_extend(vim.deepcopy(GIT), args)
end

-- Pure. Compare/join paths on one spelling: forward slashes, no trailing separator. Git
-- reports forward slashes even on Windows, but a setup() value may use backslashes.
-- Deliberately case-SENSITIVE: on Linux `prreview` and `PRReview` are genuinely different
-- directories, and treating them as one would send `git worktree add` at an occupied path.
local function normalize(path)
  return (path:gsub('\\', '/'):gsub('(.)/+$', '%1'))
end

local function is_absolute(path)
  return path:match('^/') ~= nil or path:match('^%a:[/\\]') ~= nil
end

-- Pure. `git worktree list --porcelain` -> { { path, bare, prunable, detached }, ... } in
-- listing order. Records are blank-line separated; the HEAD line carries nothing the routing
-- decision needs and is skipped.
--
-- `detached` separates a usable review target from someone's real checkout: a review
-- worktree is always detached, because that is how `worktree add --detach` creates it, while
-- a worktree a user actually works in sits on a `branch <ref>`. Without that distinction a
-- `review_worktree` pointed at an attached worktree reads as a reusable target and gets
-- silently detached out from under its owner.
--
-- `prunable <reason>` is git's marker for a worktree that is still REGISTERED but whose
-- directory is gone -- what a review worktree deleted by hand rather than by
-- `git worktree remove` looks like. It is kept because such an entry must not be treated as
-- a live target: routing into it would spawn git with a nonexistent cwd, which vim.system
-- raises on (an unhandled stack trace) instead of returning a failed result this module
-- could report.
function M.parse_worktrees(stdout)
  local entries = {}
  for _, line in ipairs(vim.split(stdout or '', '\n', { plain = true })) do
    line = vim.trim(line)
    local path = line:match('^worktree (.+)$')
    if path then
      table.insert(entries, { path = path, bare = false, prunable = false, detached = false })
    elseif #entries > 0 then
      if line == 'bare' then
        entries[#entries].bare = true
      elseif line == 'detached' then
        entries[#entries].detached = true
      elseif line:match('^prunable') then
        entries[#entries].prunable = true
      end
    end
  end
  return entries
end

-- Pure. `refs/heads/feature/x` -> `feature/x`. Only refs/heads/ is stripped: a ref under
-- refs/remotes/ or a bare name is already usable as given, and rewriting it would be a guess.
function M.branch_name(ref)
  if not ref then
    return nil
  end
  return (ref:gsub('^refs/heads/', ''))
end

-- Pure. The routing decision. opts:
--   worktrees        `M.parse_worktrees` output for this repo
--   current          the invoking worktree's toplevel path
--   review_worktree  the configured review worktree: a bare name (resolved as a SIBLING of
--                    the invoking worktree, matching the one-dir-per-worktree layout) or an
--                    absolute path (used as-is)
-- Returns ({ route = 'plain'|'detached-review', path, exists }|nil, err|nil). `path` is where
-- the PR must end up; `exists` says whether that worktree is already registered, i.e. whether
-- the adapter creates it or reuses it. On the plain route `path` is the invoking worktree
-- itself and `exists` is trivially true.
function M.route(opts)
  local worktrees = opts.worktrees or {}
  if #worktrees == 0 then
    return nil, 'git reported no worktrees for this repo'
  end
  local current = normalize(opts.current)
  if #worktrees == 1 then
    return { route = 'plain', path = current, exists = true }, nil
  end

  local configured = normalize(opts.review_worktree)
  local target
  if is_absolute(configured) then
    target = configured
  else
    local parent = current:match('^(.*)/[^/]+$')
    if not parent then
      return nil, ('cannot place the review worktree "%s" next to "%s": no parent directory'):format(opts.review_worktree, opts.current)
    end
    target = parent .. '/' .. configured
  end
  -- `target == current` is NOT in itself an error: after the first routed checkout the
  -- session's cwd IS the review worktree, so every subsequent :AdoPr computes a target equal
  -- to where it already is, and that is reuse. What separates that from a user who pointed
  -- `review_worktree` at their own worktree is not the path -- it is the HEAD state. The
  -- review worktree is detached (`worktree add --detach` made it); a worktree someone works
  -- in is on a branch, and the adapter's `git checkout --detach` would silently detach it and
  -- repoint it at the PR. So reuse requires a DETACHED match, and an attached one is refused.
  --
  -- A prunable entry is neither: its directory is gone, so it can neither be clobbered nor
  -- reused, and the only way to get a usable worktree there is to recreate it -- exactly as
  -- for a path git never knew.
  local exists = false
  for _, entry in ipairs(worktrees) do
    if normalize(entry.path) == target and not entry.prunable then
      if not entry.detached then
        return nil,
          (
            'review_worktree resolves to "%s", which is checked out on a branch -- reviewing there '
            .. 'would detach it. Point review_worktree at a separate directory.'
          ):format(target)
      end
      exists = true
    end
  end
  return { route = 'detached-review', path = target, exists = exists }, nil
end

-- Run a git command, returning (true|nil, err|nil) with `step` naming what failed -- the
-- fail-loud convention: every routing/checkout failure reaches the user as an ERROR saying
-- which step broke, never a silent no-op.
local function run(step, args, cwd)
  local res = vim.system(git_argv(args), { text = true, cwd = cwd }):wait()
  if res.code ~= 0 then
    local detail = (res.stderr and res.stderr ~= '') and vim.trim(res.stderr) or ('exit ' .. res.code)
    return nil, ('%s failed: %s'):format(step, detail)
  end
  return true, res
end

-- Adapter. Put `head` (the already-fetched PR source commit) into a worktree and return the
-- path it landed in, per M.route's decision. `source_ref` is the PR's `sourceRefName`.
--
-- `head` is a resolved SHA rather than a ref on purpose: FETCH_HEAD is per-worktree state, so
-- a `git fetch` in the invoking worktree is invisible to `rev-parse FETCH_HEAD` in the review
-- worktree. Objects are shared across worktrees, so a SHA resolved in the invoking worktree
-- always resolves in the target one. Returns (path|nil, err|nil).
function M.checkout(source_ref, head, cwd)
  local listed, lres = run('git worktree list', { 'worktree', 'list', '--porcelain' }, cwd)
  if not listed then
    return nil, lres
  end
  local toplevel, tres = run('git rev-parse --show-toplevel', { 'rev-parse', '--show-toplevel' }, cwd)
  if not toplevel then
    return nil, tres
  end

  local config = require('ado-pr.config')
  local entries = M.parse_worktrees(lres.stdout)
  local decision, derr = M.route({
    worktrees = entries,
    current = vim.trim(tres.stdout or ''),
    review_worktree = config.get().review_worktree,
  })
  if not decision then
    return nil, derr
  end

  if decision.route == 'plain' then
    local ok, err = M.checkout_branch(source_ref, head, cwd)
    if not ok then
      return nil, err
    end
    -- The INVOKING cwd verbatim, not `decision.path` (the normalized toplevel): the plain
    -- route must behave exactly as before, and the caller compares this against its own
    -- `vim.fn.getcwd()` to decide whether the review has to relocate. Returning a
    -- differently-spelled path for the very same directory would relocate it for nothing.
    return cwd, nil
  end

  if decision.exists then
    local ok, err = run('git checkout --detach in ' .. decision.path, { 'checkout', '--detach', head }, decision.path)
    if not ok then
      return nil, err
    end
  else
    -- `worktree add` refuses a path git still has registered ("is a missing but already
    -- registered worktree"), which is exactly the state a prunable entry describes -- so the
    -- stale registration is cleared first, and ONLY when the listing actually reported one.
    -- Prune is repo-wide, but only in the sense that it drops admin data for worktrees whose
    -- directories are already gone; it never touches a live one.
    local stale = false
    for _, entry in ipairs(entries) do
      if entry.prunable then
        stale = true
      end
    end
    if stale then
      local pruned, perr = run('git worktree prune', { 'worktree', 'prune' }, cwd)
      if not pruned then
        return nil, perr
      end
    end
    local ok, err = run('git worktree add --detach ' .. decision.path, { 'worktree', 'add', '--detach', decision.path, head }, cwd)
    if not ok then
      return nil, err
    end
  end
  return decision.path, nil
end

-- The plain route's in-place branch checkout, matching what `az repos pr checkout` did:
-- switch to the PR's branch, creating it at the fetched head when it isn't local yet, and
-- bringing an out-of-date local branch up to the PR head (that command ran fetch -> checkout
-- -> `git pull`, so re-reviewing a branch you already had locally just worked).
--
-- The branch is never force-moved (`checkout -B`) and never merged non-linearly: the update
-- is `merge --ff-only`, which refuses to invent a merge commit or discard local commits. Its
-- verdict is taken UP FRONT via `merge-base --is-ancestor`, before anything is checked out,
-- so a genuinely diverged branch aborts with the worktree still exactly where it was rather
-- than stranding the user on the stale branch. Returns (true|nil, err|nil).
function M.checkout_branch(source_ref, head, cwd)
  local branch = M.branch_name(source_ref)
  if not branch or branch == '' then
    return nil, 'PR payload missing sourceRefName'
  end
  -- Not via `run`: a missing branch is exit 1 here, an answer rather than a failure. Its
  -- stdout is the branch's current tip, which is the comparison below for free.
  local exists = vim.system(git_argv({ 'rev-parse', '--verify', '--quiet', 'refs/heads/' .. branch }), { text = true, cwd = cwd }):wait()
  if exists.code ~= 0 then
    local ok, err = run('git checkout -b ' .. branch, { 'checkout', '-b', branch, head }, cwd)
    if not ok then
      return nil, err
    end
    return true, nil
  end

  local tip = vim.trim(exists.stdout or '')
  if tip ~= head then
    -- Also not via `run`: exit 1 means "not an ancestor", i.e. diverged -- a verdict, not a
    -- broken command. Anything else really is a git failure.
    local ancestor = vim.system(git_argv({ 'merge-base', '--is-ancestor', tip, head }), { text = true, cwd = cwd }):wait()
    if ancestor.code == 1 then
      return nil,
        (
          'local branch %s is at %s and the PR head is %s, which is not a fast-forward -- resolve it '
          .. 'manually (rebase, or delete the local branch) before reviewing'
        ):format(branch, tip:sub(1, 8), head:sub(1, 8))
    elseif ancestor.code ~= 0 then
      local detail = (ancestor.stderr and ancestor.stderr ~= '') and vim.trim(ancestor.stderr) or ('exit ' .. ancestor.code)
      return nil, ('git merge-base --is-ancestor failed: %s'):format(detail)
    end
  end

  local ok, err = run('git checkout ' .. branch, { 'checkout', branch }, cwd)
  if not ok then
    return nil, err
  end
  if tip ~= head then
    local merged, merr = run('git merge --ff-only ' .. head:sub(1, 8), { 'merge', '--ff-only', head }, cwd)
    if not merged then
      return nil, merr
    end
  end
  return true, nil
end

return M
