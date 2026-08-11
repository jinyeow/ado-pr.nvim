-- The archaeology tab (issue #69, docs/design/original-vs-current-diff-for-a-thread.md):
-- a dedicated tab showing a PR comment thread's original file content (left, fetched
-- fresh via az.item_content) against the current file content (right, reused from
-- resolved_threads.lua, never re-fetched), both signed and diffed with `diffthis`.
--
-- Deliberately a new module, not folded into view.lua or signs.lua -- see the HLD's Key
-- Decisions / Alternatives Considered: a tab is a different lifecycle (open/close/restore)
-- with no state to share with the follower pane, and these buffers hold full file content
-- rather than a diff-rendered view, so signs.lua's hunk-aware placement has nothing to map
-- through here -- a sign is just an extmark at the literal line number.
--
-- M.explanation_lines, M.origin_iteration_id, M.tracked_window, M.commit_for_iteration,
-- M.session_steppable, M.step_iteration and M.content_to_lines are pure -- tested directly
-- in tests/archaeology_spec.lua, same split
-- threads.lua/anchor.lua use. Everything else is untested adapter code over diffview
-- internals and Neovim's window/buffer API, matching view.lua/signs.lua's own split --
-- validated by smoke test against a live PR. The exception is register_tab_close's
-- WinClosed handling and M.step's session_steppable guard together (issue #74): real
-- tabpage/window state, exercised directly in tests/archaeology_spec.lua rather than
-- mocked, same as view.lua's own tabpage-lifecycle tests.
local M = {}

local az = require('ado-pr.az')
local threads_mod = require('ado-pr.threads')
local resolved_threads = require('ado-pr.resolved_threads')
local diffview_state = require('ado-pr.diffview_state')
local state_mod = require('ado-pr.state')
local config = require('ado-pr.config')

-- ---------------------------------------------------------------------------
-- Pure helpers
-- ---------------------------------------------------------------------------

-- The untracked-thread explanation buffer content -- never an error, never a blank pane
-- (HLD's explicit requirement) when a thread carries no trackingCriteria for the window
-- it was re-fetched under.
function M.explanation_lines(thread)
  return {
    ('Thread #%s has no tracking data for this view.'):format(thread.id),
    '',
    'Azure DevOps did not return trackingCriteria for this thread under the',
    'iteration window currently active in the diff, so the original position',
    'cannot be resolved. This can happen for very old threads, or ones ADO',
    'no longer tracks under the active iteration window.',
  }
end

-- The iteration a tracked thread was originally created at -- NOT trackingCriteria (that
-- object's firstComparingIteration is relative to the CURRENTLY QUERIED window, not thread
-- creation). iterationContext (type CommentIterationContext) is the object ADO stamps at
-- creation time, and its firstComparingIteration is the iteration whose commit the
-- original-side content must be fetched at. nil when the thread carries no iteration
-- context at all.
function M.origin_iteration_id(thread)
  local prtc = thread.pullRequestThreadContext
  local ic = prtc and prtc.iterationContext
  return ic and ic.firstComparingIteration
end

-- Which { iteration, base_iteration } window to re-fetch this thread's tracked data
-- under (HLD Key Decision): the window already active in the diff (state.get().window),
-- or the latest iteration against iteration 1 when the full-PR view is showing, since a
-- plain fetch never carries trackingCriteria at all.
function M.tracked_window(window, iterations)
  if window then
    return window
  end
  local latest = 0
  for _, it in ipairs(iterations or {}) do
    if it.id > latest then
      latest = it.id
    end
  end
  return { iteration = latest, base_iteration = 1 }
end

-- Iteration id -> commit, for fetching that iteration's file content via az.item_content.
-- Iteration 0 is the merge-base commit and is never itself returned by az.list_iterations
-- (it starts numbering at 1, same as review.window_for's own id == 1 case) -- a window can
-- still name it as its base_iteration (a thread tracked all the way back to PR creation),
-- so its commit is derived from iteration 1's own commonRefCommit (ADO's recorded
-- merge-base at that push), falling back to targetRefCommit for older API responses that
-- omit it. Returns (commit|nil, err|nil).
function M.commit_for_iteration(iterations, id)
  local by_id = {}
  for _, it in ipairs(iterations or {}) do
    by_id[it.id] = it
  end
  if id == 0 then
    local iter1 = by_id[1]
    if not iter1 then
      return nil, "no iteration 1 in this PR to derive iteration 0's commit from"
    end
    local commit = (iter1.commonRefCommit and iter1.commonRefCommit.commitId) or (iter1.targetRefCommit and iter1.targetRefCommit.commitId)
    if not commit then
      return nil, 'iteration 1 has no common/target commit to derive iteration 0 from'
    end
    return commit
  end
  local selected = by_id[id]
  if not selected then
    return nil, 'no iteration ' .. tostring(id) .. ' in this PR'
  end
  local commit = selected.sourceRefCommit and selected.sourceRefCommit.commitId
  if not commit then
    return nil, 'iteration ' .. tostring(id) .. ' has no sourceRefCommit'
  end
  return commit
end

-- Whether it is safe for M.step to write into a given buffer/window -- extracted so the
-- guard is unit-testable (tests/archaeology_spec.lua) without live Neovim handles. Called
-- once per split (left and right, M.step below): a split-only close (one of the tab's two
-- windows closes without the tab itself closing, see register_tab_close's WinClosed
-- handling below) wipes that split's buffer (bufhidden=wipe) or closes its window while
-- the session table itself is left in place (WinClosed no longer tears it down, issue
-- #74) -- this is the steady-state path that catches a lone surviving split (either side)
-- and WARNs, not a narrow race.
function M.session_steppable(buf_valid, win_valid)
  return buf_valid and win_valid
end

-- `[i`/`]i`: the iteration id `delta` steps away from `current_id` in the full iteration
-- list, ordered by id. Clamped, not wrapping -- this is a stepper over a bounded range, not
-- a cycle like view.lua's thread cycling.
--
-- `current_id` is not guaranteed to be IN the list: iteration 0 (the merge-base commit,
-- commit_for_iteration's own id == 0 case) is a live starting point -- a thread tracked
-- back to PR creation has origin_iteration_id 0 -- but az.list_iterations never returns it
-- (numbering starts at 1). Stepping in FROM outside the list (below its lowest id, or above
-- its highest) lands on the nearest end in the direction of travel rather than dead-ending;
-- an id strictly BETWEEN two known ones (should not happen in practice) is left unchanged,
-- since there is no well-defined "nearest" to step from there.
function M.step_iteration(iterations, current_id, delta)
  local ids = {}
  for _, it in ipairs(iterations or {}) do
    table.insert(ids, it.id)
  end
  table.sort(ids)
  if #ids == 0 then
    return current_id
  end
  local idx
  for i, id in ipairs(ids) do
    if id == current_id then
      idx = i
      break
    end
  end
  if not idx then
    if delta > 0 and current_id < ids[1] then
      return ids[1]
    end
    if delta < 0 and current_id > ids[#ids] then
      return ids[#ids]
    end
    return current_id
  end
  idx = math.max(1, math.min(idx + delta, #ids))
  return ids[idx]
end

-- ---------------------------------------------------------------------------
-- Adapter: tab lifecycle, buffer/sign wiring
-- ---------------------------------------------------------------------------

local ns = vim.api.nvim_create_namespace('ado_pr_archaeology')

-- Same glyph/highlight convention as signs.lua, kept local here rather than shared: these
-- buffers hold full file content, so placement is direct (no hunk mapping to indirect
-- through) -- there is nothing left in common worth extracting a shared module for.
local START_SIGN = { active = '●', resolved = '○' }
local HL = { active = 'DiagnosticSignInfo', resolved = 'Comment' }
local RANGE_SIGN = '│'

-- Keyed by the archaeology tab itself (not the review tab it was opened from) -- same
-- reasoning as view.lua's sessions table, applied to a tab instead of a pane. Two shapes
-- share this table: an explanation-tab session (open_explanation_tab, no tracked-thread
-- data to diff) and a diff-tab session (open_diff_tab, below) -- the diff-tab-only fields
-- are called out per-field rather than split into two `---@class`es, since EmmyLua has no
-- clean way to express "table is either shape A or shape B" here.
---@class AdoPrArchaeologySession
---@field origin_tab integer the review tab this session was opened from
---@field thread table the PR comment thread this session is for
---@field ctx AdoPrContext diff-tab only
---@field iterations table[] diff-tab only -- az.list_iterations' raw response
---@field origin table diff-tab only -- threads_mod.original(matched)'s original-side range
---@field kind 'active'|'resolved' diff-tab only
---@field left_buf integer diff-tab only -- the original-side buffer
---@field left_win integer diff-tab only
---@field right_buf integer diff-tab only -- the current-side buffer
---@field right_win integer diff-tab only
---@field origin_iteration integer|nil diff-tab only -- the iteration the thread was created at
---@field current_iteration integer|nil diff-tab only -- the iteration M.step currently shows
---@type table<integer, AdoPrArchaeologySession>
local sessions = {}

-- `az.item_content`'s body, normalised to buffer lines: CRLF/CR collapsed to LF before
-- splitting (a CRLF file would otherwise diff against every line of the live LF buffer),
-- and the single trailing empty element `vim.split` produces for a trailing newline
-- dropped, matching how Neovim's own :edit populates a buffer.
function M.content_to_lines(content)
  content = content:gsub('\r\n', '\n'):gsub('\r', '\n')
  local lines = vim.split(content, '\n')
  if #lines > 0 and lines[#lines] == '' then
    table.remove(lines)
  end
  return lines
end

local function clear_sign(buf)
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
end

-- Direct extmark placement at the literal line numbers -- not signs.lua's hunk-aware
-- placement, which exists to map a resolved line onto diffview's diff-rendered buffers.
-- Clamped via threads_mod.clamp, same stale-range safety view.lua/signs.lua hold
-- themselves to.
local function place_sign(buf, line_start, line_end, kind)
  local line_count = vim.api.nvim_buf_line_count(buf)
  local clamped = threads_mod.clamp({ line_start = line_start, line_end = line_end }, line_count)
  if clamped.line_start == 0 then
    return
  end
  for line = clamped.line_start, clamped.line_end do
    vim.api.nvim_buf_set_extmark(buf, ns, line - 1, 0, {
      sign_text = line == clamped.line_start and START_SIGN[kind] or RANGE_SIGN,
      sign_hl_group = HL[kind],
    })
  end
end

local function set_buf_lines(buf, lines)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
end

local function configure_buf(buf, lines, filetype, name)
  set_buf_lines(buf, lines)
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].swapfile = false
  if filetype and filetype ~= '' then
    vim.bo[buf].filetype = filetype
  end
  -- Best-effort: two archaeology tabs open for the same thread (unusual, but not
  -- prevented) would collide on this name -- not worth failing the whole open() over.
  pcall(vim.api.nvim_buf_set_name, buf, name)
end

local function winbar_text(thread, iteration_id)
  local suffix = iteration_id and (' — iteration %d'):format(iteration_id) or ''
  return ('ado-pr archaeology — thread #%d [%s]%s'):format(thread.id, thread.status, suffix)
end

-- Shared by both TabClosed and WinClosed below: clear this session's state and restore
-- focus to the review tab it was opened from.
local function teardown_session(tab, origin_tab, group)
  sessions[tab] = nil
  if vim.api.nvim_tabpage_is_valid(origin_tab) then
    vim.api.nvim_set_current_tabpage(origin_tab)
  end
  pcall(vim.api.nvim_del_augroup_by_id, group)
end

-- Torn down together with the tab: closing (the same key, or a bare `:tabclose`) is one
-- code path, not two -- both go through Neovim actually closing the tabpage, which this
-- autocmd observes. Restores the review tab exactly as it was: nothing in this module ever
-- touches its windows, so there is nothing to restore beyond switching focus back to it.
--
-- A diff tab has two windows (left_win/right_win) that can close independently of the tab
-- itself (e.g. `:close` on just one split) -- the WinClosed autocmd below catches that case
-- and restores focus to the review tab, same as a full close, but deliberately leaves the
-- session table in place (issue #74): nil-ing it here made M.step's "never had a session"
-- and "just lost its window" cases indistinguishable, so stepping after a split-close
-- silently no-op'd instead of warning. M.step's own session_steppable guard is what now
-- catches the lone surviving split and WARNs; TabClosed above still tears the session down
-- fully once the tab itself actually closes.
local function register_tab_close(tab, origin_tab)
  local group = vim.api.nvim_create_augroup('AdoPrArchaeologyClose' .. tostring(tab), { clear = true })
  vim.api.nvim_create_autocmd('TabClosed', {
    group = group,
    callback = vim.schedule_wrap(function()
      if vim.api.nvim_tabpage_is_valid(tab) then
        return -- a different tab closed, not this session's
      end
      teardown_session(tab, origin_tab, group)
    end),
  })
  vim.api.nvim_create_autocmd('WinClosed', {
    group = group,
    callback = vim.schedule_wrap(function(args)
      if not vim.api.nvim_tabpage_is_valid(tab) then
        return -- the whole tab is closing too; the TabClosed handler above tears this down
      end
      local s = sessions[tab]
      if not s then
        return
      end
      local closed_win = tonumber(args.match)
      if closed_win ~= s.left_win and closed_win ~= s.right_win then
        return -- some other window in this tab, not one of this session's own
      end
      -- Restore focus only -- see the comment above register_tab_close for why the
      -- session table itself is left alone here.
      if vim.api.nvim_tabpage_is_valid(origin_tab) then
        vim.api.nvim_set_current_tabpage(origin_tab)
      end
    end),
  })
end

function M.close(tab)
  tab = tab or vim.api.nvim_get_current_tabpage()
  if not sessions[tab] then
    return
  end
  if vim.api.nvim_get_current_tabpage() == tab then
    vim.cmd('tabclose')
  end
end

-- `[i`/`]i`: re-fetch item_content at the next/previous iteration's commit and redraw the
-- left buffer only, holding the same thread and the same right-side buffer throughout. Only
-- the origin iteration's step re-signs the left buffer (HLD: intermediate iterations have
-- no resolvable thread position from trackingCriteria, so only the original and current
-- bookends are ever signed).
function M.step(tab, delta)
  tab = tab or vim.api.nvim_get_current_tabpage()
  local s = sessions[tab]
  if not (s and s.iterations) then
    return
  end
  local left_ok = M.session_steppable(vim.api.nvim_buf_is_valid(s.left_buf), vim.api.nvim_win_is_valid(s.left_win))
  local right_ok = M.session_steppable(vim.api.nvim_buf_is_valid(s.right_buf), vim.api.nvim_win_is_valid(s.right_win))
  if not (left_ok and right_ok) then
    vim.notify('ado-pr: archaeology session no longer has a valid buffer/window to step', vim.log.levels.WARN)
    return
  end
  local next_id = M.step_iteration(s.iterations, s.current_iteration, delta)
  if next_id == s.current_iteration then
    return
  end
  local commit, cerr = M.commit_for_iteration(s.iterations, next_id)
  if not commit then
    vim.notify('ado-pr: could not resolve iteration ' .. tostring(next_id) .. "'s commit: " .. (cerr or 'unknown error'), vim.log.levels.ERROR)
    return
  end
  local content, ferr = az.item_content(s.ctx, threads_mod.to_api_path(s.origin.path), commit)
  if not content then
    vim.notify('ado-pr: could not fetch file content at iteration ' .. tostring(next_id) .. ': ' .. (ferr or 'unknown error'), vim.log.levels.ERROR)
    return
  end
  set_buf_lines(s.left_buf, M.content_to_lines(content))
  clear_sign(s.left_buf)
  if next_id == s.origin_iteration then
    place_sign(s.left_buf, s.origin.line_start, s.origin.line_end, s.kind)
  end
  if vim.api.nvim_win_is_valid(s.left_win) then
    vim.wo[s.left_win].winbar = winbar_text(s.thread, next_id)
    -- diffthis re-diffs on most buffer changes on its own, but not reliably enough to skip
    -- an explicit nudge here -- there is no smoke test in this environment to catch a stale
    -- diff, so this is not left to chance.
    vim.api.nvim_win_call(s.left_win, function()
      vim.cmd('diffupdate')
    end)
  end
  s.current_iteration = next_id
end

local function setup_close_keymaps(tab, bufs)
  local keymaps = config.get().keymaps
  for _, buf in ipairs(bufs) do
    vim.keymap.set('n', keymaps.open_archaeology, function()
      M.close(tab)
    end, { buffer = buf, desc = 'ado-pr: close archaeology view' })
  end
end

local function setup_iteration_keymaps(tab, bufs)
  local keymaps = config.get().keymaps
  for _, buf in ipairs(bufs) do
    vim.keymap.set('n', keymaps.next_iteration, function()
      M.step(tab, 1)
    end, { buffer = buf, desc = 'ado-pr: archaeology -- next iteration' })
    vim.keymap.set('n', keymaps.prev_iteration, function()
      M.step(tab, -1)
    end, { buffer = buf, desc = 'ado-pr: archaeology -- previous iteration' })
  end
end

local function open_explanation_tab(origin_tab, thread)
  vim.cmd('tabnew')
  local tab = vim.api.nvim_get_current_tabpage()
  local win = vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_win_set_buf(win, buf)
  configure_buf(buf, M.explanation_lines(thread), nil, ('ado-pr://archaeology/no-tracking/thread-%d'):format(thread.id))
  vim.wo[win].winbar = winbar_text(thread, nil)

  sessions[tab] = { origin_tab = origin_tab, thread = thread }
  setup_close_keymaps(tab, { buf })
  register_tab_close(tab, origin_tab)
end

-- Which diffview window (and whether it is safe to sign) the CURRENT-side content for
-- `range` actually lives in. ADR-0002: the side a thread resolves to is a function of the
-- queried window -- under an iteration window the same thread can resolve to the LEFT side,
-- whose content is windows.a, not windows.b. Single-window layouts (diff1_plain/
-- diff1_inline) have no `a` window at all: content still comes from windows.b (it is the
-- only current-side buffer available), but signable is false -- guessing a row on the wrong
-- buffer is worse than an unsigned right pane, and signs.lua's hunk mapping is explicitly
-- out of scope here (HLD Alternatives Considered).
local function current_source(diff_state, range)
  if range.side == 'left' and diff_state.windows.a and diff_state.windows.a.bufnr then
    return diff_state.windows.a, true
  end
  return diff_state.windows.b, range.side == 'right'
end

-- open_diff_tab's `spec` -- everything M.open has already resolved (tracked-thread data,
-- the original commit's content, the current-side buffer's already-loaded lines) before
-- handing off to build the two-buffer diff.
---@class AdoPrArchaeologyDiffTabSpec
---@field thread table the PR comment thread this session is for
---@field ctx AdoPrContext
---@field iterations table[] az.list_iterations' raw response
---@field origin table threads_mod.original(matched)'s original-side range
---@field origin_iteration integer|nil the iteration the thread was created at
---@field kind 'active'|'resolved'
---@field current_range table|nil the current-side range to sign, nil when unsignable (current_source)
---@field current_lines string[] the current-side buffer's content, already loaded
---@field current_filetype string the current-side buffer's filetype, reused for both panes
---@field left_lines string[] the original-side content, fetched via az.item_content

---@param spec AdoPrArchaeologyDiffTabSpec
local function open_diff_tab(origin_tab, spec)
  vim.cmd('tabnew')
  local tab = vim.api.nvim_get_current_tabpage()
  local left_win = vim.api.nvim_get_current_win()
  local left_buf = vim.api.nvim_create_buf(false, true)
  local right_buf = vim.api.nvim_create_buf(false, true)
  -- Explicit `split = 'right'` (nvim 0.10+, this repo's floor) rather than `:vsplit` --
  -- deterministic regardless of the user's own 'splitright' setting, so the left/right
  -- windows always end up holding the original/current buffers respectively.
  local right_win = vim.api.nvim_open_win(right_buf, true, { win = left_win, split = 'right' })
  vim.api.nvim_win_set_buf(left_win, left_buf)

  configure_buf(left_buf, spec.left_lines, spec.current_filetype, ('ado-pr://archaeology/original/thread-%d'):format(spec.thread.id))
  configure_buf(right_buf, spec.current_lines, spec.current_filetype, ('ado-pr://archaeology/current/thread-%d'):format(spec.thread.id))

  for _, win in ipairs({ left_win, right_win }) do
    -- Explicit, not inherited: a user with global signcolumn=no would otherwise never see
    -- these extmarks at all (view.lua's pane sets the opposite -- 'no' -- for contrast).
    vim.wo[win].signcolumn = 'yes'
    vim.wo[win].winbar = winbar_text(spec.thread, spec.origin_iteration)
  end

  place_sign(left_buf, spec.origin.line_start, spec.origin.line_end, spec.kind)
  if spec.current_range then
    place_sign(right_buf, spec.current_range.line_start, spec.current_range.line_end, spec.kind)
  end

  vim.api.nvim_win_call(left_win, function()
    vim.cmd('diffthis')
  end)
  vim.api.nvim_win_call(right_win, function()
    vim.cmd('diffthis')
  end)

  sessions[tab] = {
    origin_tab = origin_tab,
    ctx = spec.ctx,
    iterations = spec.iterations,
    thread = spec.thread,
    origin = spec.origin,
    kind = spec.kind,
    left_buf = left_buf,
    left_win = left_win,
    right_buf = right_buf,
    right_win = right_win,
    origin_iteration = spec.origin_iteration,
    current_iteration = spec.origin_iteration,
  }
  setup_close_keymaps(tab, { left_buf, right_buf })
  setup_iteration_keymaps(tab, { left_buf, right_buf })
  register_tab_close(tab, origin_tab)
end

-- Open the archaeology tab for `thread` (its already-resolved current-side `current_range`
-- from resolved_threads.lua, and the active-PR `ctx` from state.lua). Re-fetches this one
-- thread's tracked data (ADR-0002: a plain fetch never carries trackingCriteria), then
-- either builds the two-buffer diff or falls back to the plain-text explanation -- never an
-- error, never a blank pane.
function M.open(thread, current_range, ctx, diff_state)
  diff_state = diff_state or diffview_state.current()
  if not (diff_state and diff_state.windows.b and diff_state.windows.b.bufnr) then
    vim.notify('ado-pr: no active diff to open the archaeology view from', vim.log.levels.ERROR)
    return
  end

  local iterations, ierr = az.list_iterations(ctx)
  if not iterations then
    vim.notify('ado-pr: could not load PR iterations: ' .. (ierr or 'unknown error'), vim.log.levels.ERROR)
    return
  end

  local window = M.tracked_window(ctx.window, iterations)
  local tracked, terr = az.list_threads_tracked(ctx, window.iteration, window.base_iteration)
  if not tracked then
    vim.notify('ado-pr: could not load tracked thread data: ' .. (terr or 'unknown error'), vim.log.levels.ERROR)
    return
  end

  local matched
  for _, t in ipairs(tracked) do
    if t.id == thread.id then
      matched = t
      break
    end
  end
  local origin = matched and threads_mod.original(matched)

  local origin_tab = vim.api.nvim_get_current_tabpage()
  if not origin then
    open_explanation_tab(origin_tab, thread)
    return
  end

  local current_win, signable = current_source(diff_state, current_range)
  local current_lines = vim.api.nvim_buf_get_lines(current_win.bufnr, 0, -1, false)
  local current_filetype = vim.bo[current_win.bufnr].filetype

  local origin_iteration = M.origin_iteration_id(matched)
  if not origin_iteration then
    open_explanation_tab(origin_tab, thread)
    return
  end
  local commit, cerr = M.commit_for_iteration(iterations, origin_iteration)
  if not commit then
    vim.notify("ado-pr: could not resolve the original iteration's commit: " .. (cerr or 'unknown error'), vim.log.levels.ERROR)
    return
  end
  local content, ferr = az.item_content(ctx, threads_mod.to_api_path(origin.path), commit)
  if not content then
    vim.notify('ado-pr: could not fetch original file content: ' .. (ferr or 'unknown error'), vim.log.levels.ERROR)
    return
  end

  open_diff_tab(origin_tab, {
    thread = thread,
    ctx = ctx,
    iterations = iterations,
    origin = origin,
    origin_iteration = origin_iteration,
    kind = threads_mod.is_resolved(thread) and 'resolved' or 'active',
    current_range = signable and current_range or nil,
    current_lines = current_lines,
    current_filetype = current_filetype,
    left_lines = M.content_to_lines(content),
  })
end

-- Same "narrowest covering thread" selection view.lua's show()/pick() use, reading
-- diffview's right-side window cursor -- kept local here rather than shared: it is three
-- lines over diffview_state + resolved_threads + threads_mod.covering, and view.lua's own
-- copy is private (not exported), same as signs.lua independently deriving "what's here"
-- rather than reaching into view.lua's internals.
local function covering_here(diff_state)
  if not (diff_state and diff_state.windows.b and diff_state.windows.b.bufnr) then
    return nil
  end
  local path = threads_mod.norm_repo_path(diff_state.entry.path)
  local line = vim.api.nvim_win_get_cursor(diff_state.windows.b.winid)[1]
  return threads_mod.covering(resolved_threads.items_for(path), line)
end

-- The keymap's entry point: open the archaeology tab for the thread covering the cursor in
-- diffview's right-side window, or no-op on a line with no thread (same as view.lua's
-- show()/pick() no-thread-here behaviour).
function M.open_here()
  local ctx = state_mod.get()
  if not ctx then
    vim.notify('ado-pr: no active PR review', vim.log.levels.ERROR)
    return
  end
  local diff_state = diffview_state.current()
  local covering = covering_here(diff_state)
  if not (covering and #covering > 0) then
    return
  end
  M.open(covering[1].thread, covering[1].range, ctx, diff_state)
end

local function setup_keymaps()
  local diff_state = diffview_state.current()
  if not diff_state then
    return
  end
  local keymaps = config.get().keymaps
  for _, sym in ipairs({ 'a', 'b' }) do
    local win = diff_state.windows[sym]
    if win and win.bufnr then
      vim.keymap.set('n', keymaps.open_archaeology, M.open_here, { buffer = win.bufnr, desc = 'ado-pr: open original vs current for thread here' })
    end
  end
end

-- Wire the open keymap onto diffview's diff windows -- own augroup, no changes to
-- view.lua's. Re-registered on every file switch (DiffviewDiffBufWinEnter) since the
-- buffers backing the diff windows change with the file, same as view.lua's own
-- setup_keymaps re-registration.
function M.attach()
  local tab = vim.api.nvim_get_current_tabpage()
  local group = vim.api.nvim_create_augroup('AdoPrArchaeology' .. tostring(tab), { clear = true })
  vim.api.nvim_create_autocmd('User', {
    group = group,
    pattern = { 'DiffviewDiffBufWinEnter', 'DiffviewViewOpened' },
    callback = vim.schedule_wrap(function()
      if vim.api.nvim_get_current_tabpage() ~= tab then
        return
      end
      setup_keymaps()
    end),
  })
  vim.api.nvim_create_autocmd('User', {
    group = group,
    pattern = 'DiffviewViewClosed',
    callback = vim.schedule_wrap(function()
      if vim.api.nvim_tabpage_is_valid(tab) then
        return -- a different session's view closed, not this tab's
      end
      pcall(vim.api.nvim_del_augroup_by_id, group)
    end),
  })
  setup_keymaps()
end

return M
