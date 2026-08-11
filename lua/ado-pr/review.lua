-- Checkout a PR (into the current worktree, or a dedicated detached review worktree --
-- worktree.lua routes), open its diff, and post inline comments against the diff.
local M = {}

local az = require('ado-pr.az')
local anchor = require('ado-pr.anchor')
local archaeology = require('ado-pr.archaeology')
local config = require('ado-pr.config')
local signs = require('ado-pr.signs')
local resolved_threads = require('ado-pr.resolved_threads')
local submodule = require('ado-pr.submodule')
local view = require('ado-pr.view')
local worktree = require('ado-pr.worktree')
local state = require('ado-pr.state')

-- Record the active-PR context so :AdoPrComment knows which PR/repo to post to.
-- The threads route wants the repository GUID, taken from the PR payload. `base` is the
-- commit diffview was opened against -- signs.lua needs it to self-compute a hunk table
-- for diff1_plain/diff1_raw (docs/specs/left-side-thread-anchoring.md). `repo_root` is the
-- review worktree's cwd captured once here, so signs.lua never re-reads `vim.fn.getcwd()`
-- at refresh time. `pr_base` mirrors `base` at open time -- the PR's original resolved base,
-- kept immutable for the session so M.reset_window can restore the full-PR view after
-- M.select_iteration has overwritten `base`/`head` with an iteration window's commits.
-- `project` is the value M.open already resolved (setup() or auto-detected) before checkout --
-- passed in rather than re-read from config.get() here, which would silently go back to nil in
-- auto-detect mode (config.get() never carries a detected value, only an explicit setup() one).
local function capture_context(id, pr, base, repo_root, project)
  local repo = pr.repository or {}
  state.set({
    id = id,
    repositoryId = repo.id,
    project = (repo.project and repo.project.name) or project,
    base = base,
    pr_base = base,
    repo_root = repo_root,
  })
end

-- Overwrite the diff scope (base/head/window) on the existing active-PR context, leaving
-- id/repositoryId/project/pr_base/repo_root untouched -- used when browsing iterations,
-- where the PR identity doesn't change, only which commit range the diff and thread fetch
-- are scoped to. A plain `vim.tbl_extend('force', ctx, diff)` would not do here: a Lua
-- table literal with an explicit `head = nil` field stores no key at all, so `head`/
-- `window` must be assigned directly to actually clear them back to the full-PR view
-- (M.reset_window), not merged.
local function set_diff(diff)
  local ctx = state.get()
  ctx.base = diff.base
  ctx.head = diff.head
  ctx.window = diff.window
  state.set(ctx)
end

-- Fetch the renderable thread list for `window` (nil for the plain list, `{ iteration,
-- base_iteration }` for a tracked fetch). WARNs and returns an empty list on a fetch error
-- rather than raising -- callers decide whether an empty list is safe to apply. Returns
-- (list, fetched) where `fetched` is whether the GET itself succeeded, so M.comment's
-- post() -- the one call site where a flaky GET must not wipe an already-populated view --
-- can skip applying the result on failure (f03) without wire_threads/apply_threads taking a
-- "preserve on failure" flag.
local function fetch_threads(ctx, window)
  local list, terr
  if window then
    list, terr = az.list_threads_tracked(ctx, window.iteration, window.base_iteration)
  else
    list, terr = az.list_threads(ctx)
  end
  if not list then
    vim.notify('ado-pr: could not load PR comment threads: ' .. (terr or 'unknown error'), vim.log.levels.WARN)
    return {}, false
  end
  return list, true
end

-- Resolve `list` and re-wire signs against it. resolved_threads.set_threads always replaces
-- the whole collection with a fresh table (resolved_threads.lua), so applying an empty list
-- here means "clear the view" -- callers that must not clear an already-populated view on a
-- failed fetch (M.comment) call fetch_threads directly instead and skip this on failure.
local function apply_threads(list, window)
  resolved_threads.set_threads(list, window)
  signs.attach()
  signs.refresh()
end

-- Fetch and apply in one step. Shared by M.open, M.select_iteration and M.reset_window so
-- "signs re-placed", "stale signs cleared" and "follower pane follows" all come from the one
-- code path rather than three ad-hoc ones. Fails open on a fetch error (empty list wired in)
-- rather than aborting: for these three call sites the view is being (re)built from scratch
-- regardless, so an empty list is the correct "we don't know what's here yet" state.
local function wire_threads(ctx, window)
  local list = fetch_threads(ctx, window)
  apply_threads(list, window)
end

-- Verify `sha` exists in the local object store before diffing against it, attempting an
-- explicit `git fetch origin <sha>` first when it doesn't -- an older iteration's source
-- commit is not guaranteed reachable from the checked-out branch tip (a force-push is one
-- of the most common reasons a new iteration exists at all), and both diffview and
-- signs.lua's self-computed `git diff` need the object locally. No silent fallback to the
-- full view on failure -- the caller surfaces this as an actionable ERROR naming the
-- iteration and sha (AGENTS.md: no silent fallback). The fetch carries the same
-- `-c submodule.recurse=false` guard as every other fetch here (see fetch_target_ref).
-- Returns (true|nil, err|nil).
local function ensure_commit(cwd, sha, label)
  local check = vim.system({ 'git', 'cat-file', '-e', sha .. '^{commit}' }, { text = true, cwd = cwd }):wait()
  if check.code == 0 then
    return true
  end
  local fetch = vim.system({ 'git', '-c', 'submodule.recurse=false', 'fetch', 'origin', sha }, { text = true, cwd = cwd }):wait()
  if fetch.code ~= 0 then
    local detail = fetch.stderr ~= '' and fetch.stderr or ('exit ' .. fetch.code)
    return nil, ('commit %s for %s not found locally and could not be fetched: %s'):format(sha:sub(1, 8), label, detail)
  end
  return true
end

-- Open a new commit range and only then close the view this session already had open --
-- diffview opens every view in its own new tabpage (view.lua's own comment), so without
-- closing the old one a window switch would pile up a second tab/session on top of the
-- first instead of replacing it. The close comes AFTER the open, not before: DiffviewOpen
-- can fail operationally even with diffview.nvim installed, and closing first would leave
-- the user with no diff at all on such a failure. Raises on a failed open, leaving the old
-- view untouched -- callers pcall this and report the failure (see reopen_full_view).
--
-- The old view is closed by running DiffviewClose in its own tabpage, captured before the
-- open, rather than by closing that tabpage outright: if the user had wandered off the
-- diff to an unrelated tab, DiffviewClose there simply finds no view and closes nothing,
-- where a blind tabpage close would destroy their window. Only ever called after a
-- successful diffview-backed M.open, so a previous tabpage always exists; the validity and
-- distinctness checks cover only diffview declining to open its own new tabpage.
local function open_diff_range(base_commit, head_commit)
  local previous_tab = vim.api.nvim_get_current_tabpage()
  vim.cmd(('DiffviewOpen %s...%s'):format(base_commit, head_commit))
  local new_tab = vim.api.nvim_get_current_tabpage()
  if new_tab == previous_tab or not vim.api.nvim_tabpage_is_valid(previous_tab) then
    return
  end
  vim.api.nvim_set_current_tabpage(previous_tab)
  pcall(vim.cmd, 'DiffviewClose')
  if vim.api.nvim_tabpage_is_valid(new_tab) then
    vim.api.nvim_set_current_tabpage(new_tab)
  end
end

-- Pure: iteration id -> the { iteration, base_iteration } window plus the commit pair to
-- diff, given `az.list_iterations`' own shape. "One push at a time" (the issue's framing)
-- means base_iteration = id - 1 -- an iteration diffs against the PREVIOUS iteration's own
-- source commit, not the whole PR base, so browsing iteration N shows just what that push
-- changed. ADO's iteration ids are zero-based: "iteration 0" is the merge-base commit
-- between source and target branches, and "iteration 1" is the head of the source branch at
-- PR creation (confirmed via Microsoft's PR iteration model docs) -- so iteration 1's base
-- is iteration 0, not itself. Iteration 0 is never returned by `az.list_iterations` (it
-- starts numbering at 1), so that base comes from iteration 1's own commonRefCommit (ADO's
-- recorded merge-base at that push) instead of an `by_id` lookup, falling back to its
-- targetRefCommit only when the API omits it. The fallback is back-compat, not a peer:
-- targetRefCommit is the target branch tip AT PUSH TIME, so once the target branch moves
-- (merge/rebase/force-push) it drags unrelated upstream changes into the diff. Returns
-- ({ window = { iteration, base_iteration }, base_commit, head_commit }|nil, err|nil).
function M.window_for(iterations, id)
  local by_id = {}
  for _, it in ipairs(iterations or {}) do
    by_id[it.id] = it
  end
  local selected = by_id[id]
  if not selected then
    return nil, 'no iteration ' .. tostring(id) .. ' in this PR'
  end
  local head_commit = selected.sourceRefCommit and selected.sourceRefCommit.commitId
  if not head_commit then
    return nil, 'iteration ' .. tostring(id) .. ' has no sourceRefCommit'
  end
  local base_id = id > 1 and (id - 1) or 0
  local base_commit
  if id == 1 then
    local common = selected.commonRefCommit and selected.commonRefCommit.commitId
    base_commit = common or (selected.targetRefCommit and selected.targetRefCommit.commitId)
  else
    local base_iter = by_id[base_id]
    base_commit = base_iter and base_iter.sourceRefCommit and base_iter.sourceRefCommit.commitId
  end
  if not base_commit then
    return nil, 'iteration ' .. tostring(base_id) .. ' has no source/target commit'
  end
  return { window = { iteration = id, base_iteration = base_id }, base_commit = base_commit, head_commit = head_commit }
end

-- Number of git-fetch attempts before giving up (retry-with-warning, then
-- raise the last error — see AGENTS.md "External API or service calls").
local FETCH_RETRIES = 3

-- Run `git fetch origin <target_ref>` in cwd, retrying on failure (and
-- guarding against vim.system itself erroring on a spawn failure). Warns on
-- every failed attempt but the last; returns the final result either way.
-- `-c submodule.recurse=false` mirrors the guard worktree.lua puts on every checkout: git's
-- fetch.recurseSubmodules defaults to on-demand (governed by submodule.recurse when set), so
-- a fetch that moves an initialized-but-unreachable submodule's pointer fails the WHOLE fetch
-- and blocks the review here, before the checkout's own guard ever runs
-- (docs/specs/pr-checkout-robustness.md).
local function fetch_target_ref(target_ref, cwd)
  local fetch
  for attempt = 1, FETCH_RETRIES do
    local call_ok, result = pcall(function()
      return vim.system({ 'git', '-c', 'submodule.recurse=false', 'fetch', 'origin', target_ref }, { text = true, cwd = cwd }):wait()
    end)
    fetch = call_ok and result or { code = -1, stdout = '', stderr = tostring(result) }
    if fetch.code == 0 then
      return fetch
    end
    local detail = fetch.stderr ~= '' and fetch.stderr or ('exit ' .. fetch.code)
    if attempt < FETCH_RETRIES then
      vim.notify(('ado-pr: git fetch %s failed (attempt %d/%d): %s, retrying'):format(target_ref, attempt, FETCH_RETRIES, detail), vim.log.levels.WARN)
    end
  end
  return fetch
end

-- Fetch `ref` (retrying via fetch_target_ref) and resolve it to a commit. Shared by
-- resolve_base (the PR's real ADO target) and M.set_diff_base (an arbitrary user-given
-- ref), so the retry-then-abort pattern lives in one place. Runs with the review worktree
-- as cwd. Returns (commit|nil, err|nil).
local function resolve_ref(ref, cwd)
  local fetch = fetch_target_ref(ref, cwd)
  if fetch.code ~= 0 then
    local detail = fetch.stderr ~= '' and fetch.stderr or ('exit ' .. fetch.code)
    return nil, 'git fetch ' .. ref .. ' failed after ' .. FETCH_RETRIES .. ' attempts: ' .. detail
  end
  local revparse = vim.system({ 'git', 'rev-parse', 'FETCH_HEAD' }, { text = true, cwd = cwd }):wait()
  if revparse.code ~= 0 then
    return nil, 'git rev-parse FETCH_HEAD failed: ' .. (revparse.stderr ~= '' and revparse.stderr or ('exit ' .. revparse.code))
  end
  return vim.trim(revparse.stdout or ''), nil
end

-- Fetch the PR's real target ref and resolve it to a commit, so the review
-- diffs against what ADO actually targeted (not a possibly-stale, possibly-
-- wrong local ref). Returns (commit|nil, err|nil).
local function resolve_base(pr, cwd)
  local target_ref = pr.targetRefName
  if not target_ref or target_ref == '' then
    return nil, 'PR payload missing targetRefName'
  end
  return resolve_ref(target_ref, cwd)
end

-- Report the PR's submodule pointer changes, if any, as one INFO line. The checkout never
-- initializes submodules (worktree.lua), so a moved pointer is a real change this diff view
-- cannot show -- saying so beats silently missing it. Never aborts: the diff is already open
-- by the time this runs, so a failed `git diff` warns and the review continues, the same way
-- a failed thread fetch does.
local function notify_submodule_changes(base, cwd)
  local res = vim.system({ 'git', 'diff', '--raw', base .. '...HEAD' }, { text = true, cwd = cwd }):wait()
  if res.code ~= 0 then
    local detail = (res.stderr and res.stderr ~= '') and vim.trim(res.stderr) or ('exit ' .. res.code)
    vim.notify('ado-pr: could not check for submodule pointer changes: ' .. detail, vim.log.levels.WARN)
    return
  end
  local notice = submodule.notice(submodule.parse_changes(res.stdout))
  if notice then
    vim.notify('ado-pr: ' .. notice, vim.log.levels.INFO)
  end
end

function M.open(id)
  local cwd = vim.fn.getcwd()
  -- Resolved (setup() or auto-detected -- config.resolve_organization/resolve_project) BEFORE
  -- the checkout, which mutates a worktree: a repo with no/ambiguous ADO remote match must
  -- fail loud here, not once a branch has already been switched or a worktree created.
  local org, oerr = config.resolve_organization()
  if not org then
    vim.notify('ado-pr: ' .. oerr, vim.log.levels.ERROR)
    return
  end
  local project, pjerr = config.resolve_project()
  if not project then
    vim.notify('ado-pr: ' .. pjerr, vim.log.levels.ERROR)
    return
  end
  -- The PR payload comes FIRST now, ahead of the checkout: the checkout is an explicit fetch
  -- of `sourceRefName` plus a git checkout the plugin controls (docs/specs/
  -- pr-checkout-robustness.md), not an opaque `az repos pr checkout`, so it needs the source
  -- branch from the payload. Nothing has been mutated yet on this path, so a failure here
  -- leaves both the worktree and the active-PR state untouched.
  local pr, perr = az.show_pr(id)
  if not pr then
    vim.notify('ado-pr: could not load PR !' .. id .. ' details: ' .. perr, vim.log.levels.ERROR)
    return
  end
  local source_ref = pr.sourceRefName
  if not source_ref or source_ref == '' then
    vim.notify('ado-pr: PR payload missing sourceRefName', vim.log.levels.ERROR)
    return
  end
  -- Fetched and resolved to a SHA in the INVOKING worktree, then handed to worktree.checkout
  -- as a commit: FETCH_HEAD is per-worktree state (a fetch here is invisible to a
  -- `rev-parse FETCH_HEAD` in the review worktree), while objects are shared across all of
  -- them, so a SHA is the one form that survives the crossing.
  local head, herr = resolve_ref(source_ref, cwd)
  if not head then
    vim.notify('ado-pr: could not fetch the PR source branch: ' .. herr, vim.log.levels.ERROR)
    return
  end
  local target, cerr = worktree.checkout(source_ref, head, cwd)
  if not target then
    vim.notify('ado-pr: checkout failed: ' .. cerr, vim.log.levels.ERROR)
    return
  end
  local base, berr = resolve_base(pr, target)
  if not base then
    vim.notify('ado-pr: ' .. berr, vim.log.levels.ERROR)
    return
  end
  -- diffview resolves its revspec against Neovim's cwd, so a review routed into another
  -- worktree has to move there. Done only once every step that can still fail has succeeded,
  -- so no aborted review leaves the user relocated.
  local relocated = target ~= cwd
  if relocated then
    vim.fn.chdir(target)
  end
  local has_diffview = pcall(require, 'diffview')
  -- pcall'd for the same reason select_iteration and reopen_full_view pcall their own opens:
  -- the diff open can fail operationally even with diffview.nvim installed. Here it is also
  -- the only step that runs AFTER the relocation, so the failure path has to undo that too --
  -- otherwise the user is left sitting in the review worktree with no diff, while
  -- capture_context (below) never ran and the active-PR state still names the previous PR.
  local diff_cmd = has_diffview and ('DiffviewOpen ' .. base .. '...HEAD') or ('Git difftool ' .. base .. '...HEAD') -- vim-fugitive fallback
  local opened, derr = pcall(vim.cmd, diff_cmd)
  if not opened then
    if relocated then
      vim.fn.chdir(cwd)
    end
    vim.notify(('ado-pr: could not open the diff against %s: %s'):format(base, tostring(derr)), vim.log.levels.ERROR)
    return
  end
  -- Only now that the diff has actually opened does the active-PR state
  -- (which :AdoPrComment relies on) switch to this PR.
  capture_context(id, pr, base, target, project)

  wire_threads(state.get(), nil)
  -- The follower pane depends on Diffview window/scene APIs (and its teardown
  -- relies on DiffviewViewClosed, which never fires without Diffview), so it
  -- only attaches on the Diffview-success branch above.
  if has_diffview then
    view.attach()
    archaeology.attach()
  else
    vim.notify('ado-pr: thread follower pane needs diffview.nvim', vim.log.levels.INFO)
  end
  local pr_level = resolved_threads.pr_level_count()
  if pr_level > 0 then
    vim.notify(('ado-pr: %d PR-level thread%s'):format(pr_level, pr_level == 1 and '' or 's'), vim.log.levels.INFO)
  end
  notify_submodule_changes(base, target)
end

-- Enumerate the active PR's iterations and offer them for selection (fzf-lua, mirroring
-- picker.lua's PR-list picker) -- the "Updates dropdown" stepper (docs/design/
-- pr-comment-threads.md slice 3). "Full PR (all iterations)" is the first row, so
-- restoring the plain view is the same picker rather than a second command. Selecting a
-- row switches both the diff scope and the thread signs to it (M.select_iteration /
-- M.reset_window) -- diffview-only, since retargeting the vim-fugitive fallback's
-- `Git difftool` split cleanly isn't supported.
local FULL_VIEW_LABEL = 'Full PR (all iterations)'

-- Diffview-only feature -- retargeting the vim-fugitive fallback's `Git difftool` split
-- cleanly isn't supported (see M.browse_iterations' own comment above). Shared by
-- browse_iterations, select_iteration and reset_window, since all three call
-- DiffviewOpen/DiffviewClose. Returns true, or false after notifying the same ERROR
-- browse_iterations always has.
local function ensure_diffview()
  if pcall(require, 'diffview') then
    return true
  end
  vim.notify('ado-pr: iteration browsing needs diffview.nvim', vim.log.levels.ERROR)
  return false
end

function M.browse_iterations()
  local ctx = state.get()
  if not (ctx and ctx.repositoryId) then
    vim.notify('ado-pr: no active PR — run :AdoPr / :AdoPrReview first', vim.log.levels.ERROR)
    return
  end
  if not ensure_diffview() then
    return
  end
  local iterations, ierr = az.list_iterations(ctx)
  if not iterations then
    vim.notify('ado-pr: could not load PR iterations: ' .. (ierr or 'unknown error'), vim.log.levels.ERROR)
    return
  end
  local ok, fzf = pcall(require, 'fzf-lua')
  if not ok then
    vim.notify('ado-pr: fzf-lua not found', vim.log.levels.ERROR)
    return
  end
  local id_of, lines = {}, { FULL_VIEW_LABEL }
  for _, it in ipairs(iterations) do
    local author = (it.author and it.author.displayName) or '?'
    local when = (it.createdDate or ''):sub(1, 10)
    local line = ('#%d  %s  %s  %s'):format(it.id, author, when, it.description or '')
    id_of[line] = it.id
    table.insert(lines, line)
  end
  -- Captured now, not read again from state.get() inside the callback below -- if the user
  -- opens a different PR while this picker is still open, the callback must detect that its
  -- captured iterations/ctx are for a PR that's no longer active, rather than applying a
  -- stale selection against the new PR's state.
  local opened_for_id = ctx.id
  fzf.fzf_exec(lines, {
    prompt = 'PR Iterations> ',
    actions = {
      ['default'] = function(selected)
        local choice = selected and selected[1]
        if not choice then
          return
        end
        -- Deferred a tick: fzf-lua's picker float is still tearing down when this fires,
        -- and DiffviewClose/DiffviewOpen shouldn't run against that half-closed window.
        vim.schedule(function()
          local now = state.get()
          if not (now and now.id == opened_for_id) then
            return
          end
          if choice == FULL_VIEW_LABEL then
            M.reset_window()
          else
            M.select_iteration(iterations, id_of[choice])
          end
        end)
      end,
    },
  })
end

-- Switch the diff scope and thread signs to one push of the PR (M.window_for's commit
-- pair), re-fetching threads with az.list_threads_tracked so side (left/right) reflects
-- this window, not the plain list's.
function M.select_iteration(iterations, id)
  local ctx = state.get()
  if not (ctx and ctx.repo_root) then
    vim.notify('ado-pr: no active PR — run :AdoPr / :AdoPrReview first', vim.log.levels.ERROR)
    return
  end
  if not ensure_diffview() then
    return
  end
  local resolved, werr = M.window_for(iterations, id)
  if not resolved then
    vim.notify('ado-pr: ' .. werr, vim.log.levels.ERROR)
    return
  end
  local base_ok, base_err = ensure_commit(ctx.repo_root, resolved.base_commit, 'iteration ' .. resolved.window.base_iteration)
  if not base_ok then
    vim.notify('ado-pr: ' .. base_err, vim.log.levels.ERROR)
    return
  end
  local head_ok, head_err = ensure_commit(ctx.repo_root, resolved.head_commit, 'iteration ' .. id)
  if not head_ok then
    vim.notify('ado-pr: ' .. head_err, vim.log.levels.ERROR)
    return
  end
  -- Opened before any state is committed, for the same reason reopen_full_view does it:
  -- DiffviewOpen can fail operationally even with diffview.nvim installed, and committing
  -- the window first would leave state claiming an iteration the visible diff never
  -- switched to.
  local opened, oerr = pcall(open_diff_range, resolved.base_commit, resolved.head_commit)
  if not opened then
    vim.notify(('ado-pr: could not open the diff against %s: %s'):format(resolved.base_commit, tostring(oerr)), vim.log.levels.ERROR)
    return
  end
  set_diff({ base = resolved.base_commit, head = resolved.head_commit, window = resolved.window })
  wire_threads(state.get(), resolved.window)
  view.attach()
  archaeology.attach()
end

-- (Re)open the full-PR view: the plain thread list and the diff against `new_override_base`
-- (nil for "no override", i.e. the PR's own pr_base) and HEAD. Unconditional -- fires even
-- when already in the full-PR view, since setting or clearing an override is the common case
-- of needing a fresh render while already there, not a genuine no-op the way "already
-- browsing this exact iteration" would be. Shared by M.reset_window (the
-- iteration-window-reset call site, which passes the override already in effect so its own
-- behaviour is unchanged), M.set_diff_base and M.reset_diff_base.
--
-- The candidate override is a PARAMETER rather than something the callers commit to state
-- first: DiffviewOpen can fail operationally even with diffview.nvim installed (a revspec
-- edge case, an internal diffview error), and a caller that had already written
-- `override_base` would leave state claiming a base the visible diff never moved to. Opening
-- first and committing `override_base` together with base/head/window only on success keeps
-- the whole switch atomic -- the same reason set_diff() exists as one assignment site.
local function reopen_full_view(new_override_base)
  local ctx = state.get()
  if not (ctx and ctx.pr_base) then
    vim.notify('ado-pr: no active PR — run :AdoPr / :AdoPrReview first', vim.log.levels.ERROR)
    return
  end
  if not ensure_diffview() then
    return
  end
  local base = new_override_base or ctx.pr_base
  local opened, err = pcall(open_diff_range, base, 'HEAD')
  if not opened then
    vim.notify(('ado-pr: could not open the diff against %s: %s'):format(base, tostring(err)), vim.log.levels.ERROR)
    return
  end
  ctx.override_base = new_override_base
  state.set(ctx)
  set_diff({ base = base, head = nil, window = nil })
  wire_threads(state.get(), nil)
  view.attach()
  archaeology.attach()
end

-- Return to the full-PR view from browsing an iteration.
function M.reset_window()
  local ctx = state.get()
  reopen_full_view(ctx and ctx.override_base)
end

-- Validate/resolve `ref` to a commit (same retry-then-abort pattern as resolve_base) and
-- set it as the session-only diff-base override for the Full-PR view (docs/specs/
-- diff-base-override.md). On success, exits any active iteration window and reopens the
-- full-PR view against the new override. On failure, state and the active diff are left
-- untouched.
function M.set_diff_base(ref)
  local ctx = state.get()
  if not (ctx and ctx.repo_root) then
    vim.notify('ado-pr: no active PR — run :AdoPr / :AdoPrReview first', vim.log.levels.ERROR)
    return
  end
  if not ensure_diffview() then
    return
  end
  local commit, err = resolve_ref(ref, ctx.repo_root)
  if not commit then
    vim.notify('ado-pr: ' .. err, vim.log.levels.ERROR)
    return
  end
  reopen_full_view(commit)
end

-- Report the currently effective Full-PR-view diff base, and whether it's an active
-- :AdoPrSetDiffBase override or the ADO-resolved default.
function M.show_diff_base()
  local ctx = state.get()
  if not (ctx and ctx.pr_base) then
    vim.notify('ado-pr: no active PR — run :AdoPr / :AdoPrReview first', vim.log.levels.ERROR)
    return
  end
  local base = state.effective_base()
  local origin = ctx.override_base and 'override' or 'ADO-resolved default'
  vim.notify(('ado-pr: diff base %s (%s)'):format(base, origin), vim.log.levels.INFO)
end

-- Clear the active diff-base override and reopen the full-PR view against pr_base.
function M.reset_diff_base()
  local ctx = state.get()
  if not (ctx and ctx.pr_base) then
    vim.notify('ado-pr: no active PR — run :AdoPr / :AdoPrReview first', vim.log.levels.ERROR)
    return
  end
  if not ensure_diffview() then
    return
  end
  reopen_full_view(nil)
end

-- Post an inline comment thread on the diff line(s) under the cursor, or spanning a visual
-- selection (`:'<,'>AdoPrComment`). text: optional comment content (`:AdoPrComment some
-- text`); prompted when nil. range: { line_start, line_end } -- the command's o.line1/o.line2,
-- equal to each other (the cursor line) for a plain `:AdoPrComment`, and the selection's line
-- span for a ranged invocation (ADR-0003).
function M.comment(text, range)
  local ctx = state.get()
  if not ctx or not ctx.repositoryId then
    vim.notify('ado-pr: no active PR — run :AdoPr / :AdoPrReview first', vim.log.levels.ERROR)
    return
  end
  if ctx.window then
    vim.notify('ado-pr: cannot comment while browsing an iteration window -- return to the full PR view first (:AdoPrIterations)', vim.log.levels.ERROR)
    return
  end
  local a, err = anchor.current(range)
  if not a then
    vim.notify('ado-pr: ' .. err, vim.log.levels.ERROR)
    return
  end
  -- Left-side line numbers come from the overridden base commit's content, not the
  -- target-based diff ADO computes, so a left-side thread could anchor to the wrong line in
  -- ADO's UI. The right side is always the checked-out worktree (HEAD), independent of the
  -- diff base, so it stays postable. Deleted files are left-side only (anchor.lua) and so
  -- become uncommentable while an override is active -- fail-closed on purpose, no exception.
  if ctx.override_base and a.side == 'left' then
    vim.notify(
      'ado-pr: cannot comment on the left (old) side while a diff-base override is active -- reset it first (:AdoPrResetDiffBase)',
      vim.log.levels.ERROR
    )
    return
  end
  -- Captured now, not read again from state.get() inside post() below -- if the user opens
  -- a different PR while vim.ui.input's prompt is still open, post() must detect that its
  -- captured ctx is for a PR that's no longer active, rather than posting to the stale PR and
  -- overwriting the currently-displayed PR's thread signs (see M.browse_iterations' own
  -- opened_for_id guard for the same pattern).
  local opened_for_id = ctx.id
  local function post(content)
    if not content or content == '' then
      return
    end
    local now = state.get()
    if not (now and now.id == opened_for_id) then
      vim.notify('ado-pr: active PR changed before the comment was submitted -- not posted', vim.log.levels.WARN)
      return
    end
    local thread_id, perr = az.post_thread(now, a, content)
    vim.notify(
      thread_id and ('ado-pr: thread posted on !' .. now.id) or ('ado-pr: ' .. (perr or 'post failed')),
      thread_id and vim.log.levels.INFO or vim.log.levels.ERROR
    )
    if thread_id then
      -- A flaky GET right after a POST that just proved the network was up must not wipe the
      -- existing signs/resolved_threads -- unlike M.open/select_iteration/reset_window, this
      -- view isn't being rebuilt from scratch, so on failure it's left alone (WARN already
      -- fired by fetch_threads) instead of wired to an empty list (f03).
      local list, fetched = fetch_threads(now, now.window)
      if fetched then
        apply_threads(list, now.window)
      end
    end
  end
  if text then
    return post(text)
  end
  local where = a.line_start == a.line_end and tostring(a.line_start) or (a.line_start .. '-' .. a.line_end)
  vim.ui.input({
    prompt = ('PR comment @ %s:%s (%s): '):format(a.filePath, where, a.side),
  }, post)
end

return M
