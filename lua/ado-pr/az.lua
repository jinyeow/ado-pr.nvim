-- Azure DevOps glue for ado-pr.nvim.
--
-- Reads go through the `az` CLI (azure-devops extension); inline comments go through
-- `az devops invoke` (no first-class `az repos pr comment` verb exists). Auth reuses the
-- user's `az login` — this module stores no PAT. The PR checkout deliberately does NOT live
-- here: it is an explicit git fetch + checkout the plugin controls, in worktree.lua
-- (docs/specs/pr-checkout-robustness.md).
--
-- REST reference for the write path (api-version 7.1):
--   threads:  POST git/repositories/{repo}/pullRequests/{id}/threads
--   vote:     handled by `az repos pr set-vote` (maps to PUT .../reviewers/{id})
local M = {}

local config = require('ado-pr.config')

-- On Windows the CLI entry point is `az.cmd`; libuv's spawn does no PATHEXT
-- search, so a bare `az` ENOENTs. Naming `az.cmd` is not enough either: libuv's
-- batch-file handling wraps the spawn in cmd.exe itself and mangles the command
-- line when an ARGUMENT contains a space while az.cmd's PATH also does
-- ("'C:\Program' is not recognized...") — hit live the moment a project name
-- with spaces went into --route-parameters. Spawning cmd.exe (a real .exe)
-- explicitly takes libuv's normal argv quoting, and cmd resolves az.cmd from
-- PATH (a space-free token).
--
-- Exported, and read back through `M` everywhere below rather than closed over: this one
-- field is both the spawn prefix AND the fact the guard keys off, so the test suite can
-- swap it to exercise BOTH platform branches on either OS. CI runs ubuntu-only, and a
-- Windows-only guard tested only on Windows would ship unproven.
M.az_argv = vim.fn.has('win32') == 1 and { 'cmd.exe', '/d', '/c', 'az.cmd' } or { 'az' }

-- cmd.exe RE-PARSES the command line libuv hands it, splitting on its own metacharacters --
-- a second parsing stage libuv's argv quoting (which only wraps spaces and quotes for the
-- real .exe target) does not protect against. `Foo&calc` carries no space, so it arrives
-- unwrapped and cmd runs `calc` as a second command. That payload is attacker-supplied, not
-- user-supplied: organization/project/repository are auto-detected from the repo's git
-- remote and vim.uri_decode'd (remote.parse_url), so `%26` in a cloned repo's origin URL
-- becomes a live `&` (issue #64).
--
-- Guarding here rather than at config.resolve_organization/resolve_project/resolve_repository
-- is deliberate: az_cmdline is the single point where argv crosses into cmd.exe, so it also
-- covers values that never passed through config (the `project=`/`repositoryId=` route
-- parameters read off a captured ctx, and anything added later) and cannot be bypassed by a
-- new call site. Windows-only because on Unix `{ 'az' }` is exec'd with an argv array and no
-- shell -- there is no second parse, and legitimate Unix project names must not be limited.
-- Rejected, never stripped: silently mangling a scope value would send `az` at the wrong
-- project. `"` is listed because a value shaped `Foo" & echo X & "Bar` breaks OUT of libuv's
-- argv quoting on the real spawn path and runs `echo X` as a genuine second command -- verified
-- live, not reasoned: `echo`'s output appeared in the spawned process's actual stdout (issue #64
-- follow-up). The old exclusion ("illegal in ADO names") was never sound -- the payload arrives
-- uri_decode'd off a git remote and is never validated against ADO's naming rules -- so the
-- quote is blanket-rejected like the rest, no attempt to reason about quote state or balance
-- (that cleverness is exactly what left the hole). `(`/`)` are listed because the real az.cmd
-- wraps its body in `@IF EXIST ... ( ... %* ) ELSE ( ... )`, so a `)` (uri_decode'd `%29`)
-- closes that block early and breaks the batch parse outright ("calc.exe was unexpected at this
-- time.", exit 255). `%c` -- the C0 controls plus DEL -- because cmd.exe TRUNCATES its command
-- line at a line break: the argument and everything after it silently vanish and az runs against
-- a different scope than asked for. A range costs no more than the two reported bytes and no
-- control character is legal in an ADO organization/project/repository name anyway.
--
-- A known over-rejection, accepted on purpose: `&`, `(` and `)` ARE legal in real ADO
-- project/repository names, and a name carrying a space next to one of them (`R&D Team`,
-- `Sales (EMEA)`) was always safe -- libuv quotes any space-carrying argv element and cmd.exe
-- treats metacharacters inside a quoted region as literal text. They are rejected anyway:
-- exempting "quoted-safe" values needs a hand-rolled model of cmd.exe's quote state, and that
-- cleverness is exactly what opened the `"` breakout above. Blanket-reject is the safer trade.
local CMD_METACHARS = '[&|^><%%()%c"]'

-- Does this spawn prefix route the command line through cmd.exe's re-parse? Matched on the
-- normalized basename (case-insensitive, path-qualified or bare, with or without .exe) rather
-- than an exact literal so a future prefix shape like `CMD.EXE` or
-- `C:\Windows\System32\cmd.exe` cannot silently disable the guard below (fail open).
local function routes_through_cmd(prefix)
  local base = prefix:lower():match('[^\\/]+$')
  return base == 'cmd.exe' or base == 'cmd'
end

-- Returns (cmdline|nil, err|nil).
local function az_cmdline(args)
  -- Derived from the prefix actually being spawned, not a parallel platform boolean: the
  -- guard is needed exactly when cmd.exe is the thing that will re-parse the line.
  if routes_through_cmd(M.az_argv[1]) then
    for _, arg in ipairs(args) do
      local bad = arg:match(CMD_METACHARS)
      if bad then
        -- No provenance claim: this sees only a flat argv, so it cannot know whether the value
        -- came from an explicit setup(), a session override, or auto-detection -- and setup()
        -- outranks :AdoPrSetScope, so prescribing the latter alone could never clear the error.
        -- Nor is the value necessarily a scope at all: post_thread's `--in-file` tempfile path
        -- (vim.fn.tempname(), derived from %TEMP%) flows through here too, and no scope edit
        -- can ever clear a rejection caused by that path.
        return nil,
          ('refusing to run az: argument "%s" contains the cmd.exe metacharacter "%s". '):format(arg, bad)
            .. 'On Windows az is spawned via cmd.exe, which would re-parse it as a command. '
            .. 'If it is an organization/project/repository, correct it where it is set: '
            .. 'your setup() config or :AdoPrSetScope. If it is a file path, point your '
            .. 'TEMP/TMP environment variables at a directory without these characters.'
      end
    end
  end
  return vim.list_extend(vim.deepcopy(M.az_argv), args), nil
end

-- Run an az command; return (decoded_json|nil, err|nil).
local function az_json(args)
  local cmd, cerr = az_cmdline(args)
  if not cmd then
    return nil, cerr
  end
  local res = vim.system(cmd, { text = true }):wait()
  if res.code ~= 0 then
    return nil, (res.stderr ~= '' and res.stderr or ('az exited ' .. res.code))
  end
  -- `az devops invoke` prints a "Please wait ..." preamble to stdout before the
  -- JSON body; skip anything before the first `{`/`[` (a no-op for clean
  -- `az repos ...` output, which already starts at the brace).
  local out = res.stdout or ''
  local start = out:find('[%[{]')
  if start then
    out = out:sub(start)
  end
  -- luanil: decode JSON `null` to Lua nil, not the truthy vim.NIL userdata --
  -- ADO sends `threadContext: null` on PR-level threads, and downstream falsy
  -- checks (threads.path/resolve) rely on nil.
  local ok, decoded = pcall(vim.json.decode, out, { luanil = { object = true, array = true } })
  if not ok then
    return nil, 'failed to decode az output: ' .. tostring(decoded)
  end
  return decoded, nil
end
M.az_json = az_json

-- Shared --organization/--project args, resolved from explicit setup() or auto-detected from
-- the repo's git remotes (config.resolve_organization/resolve_project -- docs/specs/
-- per-directory-ado-config.md). Returns (nil, err) on an unresolvable field so callers can
-- fail loud instead of letting `az` run scopeless and error downstream.
local function scope_args()
  local a = {}
  local org, oerr = config.resolve_organization()
  if not org then
    return nil, oerr
  end
  vim.list_extend(a, { '--organization', org })
  local project, perr = config.resolve_project()
  if not project then
    return nil, perr
  end
  vim.list_extend(a, { '--project', project })
  return a, nil
end

-- Just --organization. `az devops invoke` takes project via --route-parameters,
-- not --project, so it must not get the full scope_args.
local function org_args()
  local org, err = config.resolve_organization()
  if not org then
    return nil, err
  end
  return { '--organization', org }, nil
end

-- Resolve --organization and run az_json(args ++ org_args) -- the "resolve org, bail on
-- failure, append, invoke" shape every `az devops invoke` call below needs (post_thread,
-- list_threads, list_threads_tracked, list_iterations), collapsed to one call site each.
local function az_json_org_scoped(args)
  local org, err = org_args()
  if not org then
    return nil, err
  end
  vim.list_extend(args, org)
  return az_json(args)
end

-- List active PRs for the configured repo.
function M.list_prs()
  local args = { 'repos', 'pr', 'list', '--status', 'active', '--output', 'json' }
  local repository, rerr = config.resolve_repository()
  if not repository then
    return nil, rerr
  end
  vim.list_extend(args, { '--repository', repository })
  local scope, serr = scope_args()
  if not scope then
    return nil, serr
  end
  vim.list_extend(args, scope)
  return az_json(args)
end

-- Show one PR by id. `az repos pr show` does not accept `--project` (a PR id is unique per
-- organization, not per project -- confirmed against `az repos pr show --help`), so this
-- takes org_args, not the full scope_args -- same reasoning `az_json_org_scoped` already
-- documents for `az devops invoke`.
function M.show_pr(id)
  local args = { 'repos', 'pr', 'show', '--id', tostring(id), '--output', 'json' }
  local org, oerr = org_args()
  if not org then
    return nil, oerr
  end
  vim.list_extend(args, org)
  return az_json(args)
end

-- Set the caller's vote. `az repos pr set-vote` does not accept `--project` either (same
-- id-is-org-scoped reasoning as M.show_pr above).
-- vote: 'approve'|'approve-with-suggestions'|'wait-for-author'|'reject'|'reset'
function M.set_vote(id, vote)
  local args = { 'repos', 'pr', 'set-vote', '--id', tostring(id), '--vote', vote }
  local org, oerr = org_args()
  if not org then
    return false, oerr
  end
  vim.list_extend(args, org)
  local cmd, cerr = az_cmdline(args)
  if not cmd then
    return false, cerr
  end
  local res = vim.system(cmd, { text = true }):wait()
  return res.code == 0, (res.code ~= 0 and (res.stderr ~= '' and res.stderr or 'set-vote failed') or nil)
end

-- Post an inline comment thread on a PR via `az devops invoke` (no first-class
-- `az repos pr comment` verb exists). Resource `git/pullRequestThreads` maps to
--   POST git/repositories/{repo}/pullRequests/{id}/threads
-- The threadContext body shape is mirrored from cobalt's tested client:
--   status 1 = active; commentType 1 = text; a one-based line/offset on the
--   right (new) side or the left (old) side, never both.
--   ctx:    { id, repositoryId, project } (see ado-pr.state)
--   anchor: { filePath = '/rel', side = 'right'|'left', line_start, line_end, col_start,
--             col_end } (see ado-pr.anchor)
-- Returns (thread_id|nil, err|nil).
function M.post_thread(ctx, anchor, content)
  -- Distinct start/end positions -- a single-line anchor has line_start == line_end, so
  -- this covers both without a separate code path. col_start/col_end are already
  -- ADO's 1-based, inclusive, UTF-16 offsets (converted in anchor.lua, issue #62).
  local pos_start = { line = anchor.line_start, offset = anchor.col_start }
  local pos_end = { line = anchor.line_end, offset = anchor.col_end }
  local thread_context = { filePath = anchor.filePath }
  if anchor.side == 'left' then
    thread_context.leftFileStart, thread_context.leftFileEnd = pos_start, pos_end
  else
    thread_context.rightFileStart, thread_context.rightFileEnd = pos_start, pos_end
  end
  local thread = {
    comments = { { content = content, commentType = 1 } },
    status = 1,
    threadContext = thread_context,
  }

  local tmp = vim.fn.tempname()
  local f, ferr = io.open(tmp, 'w')
  if not f then
    return nil, 'could not write thread body to ' .. tmp .. ': ' .. tostring(ferr)
  end
  f:write(vim.json.encode(thread))
  f:close()

  local args = {
    'devops',
    'invoke',
    '--area',
    'git',
    '--resource',
    'pullRequestThreads',
    '--http-method',
    'POST',
    '--route-parameters',
    'project=' .. ctx.project,
    'repositoryId=' .. ctx.repositoryId,
    'pullRequestId=' .. tostring(ctx.id),
    '--in-file',
    tmp,
    '--api-version',
    config.get().api_version,
    '--output',
    'json',
  }
  local decoded, err = az_json_org_scoped(args)
  os.remove(tmp)
  if not decoded then
    return nil, err
  end
  return decoded.id, nil
end

-- Shared decoder: `az devops invoke` on a list resource returns
-- { count, value = { ...items... } }; unwrap to the array. A response missing
-- `value` (or with `value` not an array/table) does not match that envelope --
-- raise rather than silently treating a real transport/schema failure as "no
-- comments". `{ count = 0, value = {} }` (a PR with zero threads) is a valid
-- envelope and still decodes to an empty list. Returns (threads|nil, err|nil).
local function decode_threads(decoded, err)
  if not decoded then
    return nil, err
  end
  if type(decoded) ~= 'table' or type(decoded.value) ~= 'table' then
    return nil, 'malformed thread response: expected { count, value = {...} } envelope, got ' .. vim.inspect(decoded)
  end
  return decoded.value, nil
end

-- Plain thread list: no trackingCriteria on any thread (ADR-0002). Same
-- `az devops invoke` transport and `az login` session as post_thread -- no new
-- token, no stored secret.
function M.list_threads(ctx)
  local args = {
    'devops',
    'invoke',
    '--area',
    'git',
    '--resource',
    'pullRequestThreads',
    '--http-method',
    'GET',
    '--route-parameters',
    'project=' .. ctx.project,
    'repositoryId=' .. ctx.repositoryId,
    'pullRequestId=' .. tostring(ctx.id),
    '--api-version',
    config.get().api_version,
    '--output',
    'json',
  }
  return decode_threads(az_json_org_scoped(args))
end

-- Thread list fetched under an iteration window: `$iteration`/`$baseIteration`
-- query parameters make ADO include `trackingCriteria` on threads it can track
-- (ADR-0002) and re-anchor `threadContext` to that window's side. Deliberately a
-- separate function from list_threads, not a mode switch: the two calls return
-- materially different data and serve different features.
function M.list_threads_tracked(ctx, iteration, base_iteration)
  local args = {
    'devops',
    'invoke',
    '--area',
    'git',
    '--resource',
    'pullRequestThreads',
    '--http-method',
    'GET',
    '--route-parameters',
    'project=' .. ctx.project,
    'repositoryId=' .. ctx.repositoryId,
    'pullRequestId=' .. tostring(ctx.id),
    '--query-parameters',
    '$iteration=' .. tostring(iteration),
    '$baseIteration=' .. tostring(base_iteration),
    '--api-version',
    config.get().api_version,
    '--output',
    'json',
  }
  return decode_threads(az_json_org_scoped(args))
end

-- Same `{ count, value = {...} }` list envelope as decode_threads, over
-- `pullRequestIterations` instead -- a malformed envelope (missing/wrong-typed `value`)
-- raises rather than silently defaulting to "no iterations". Returns (iterations|nil, err|nil).
local function decode_iterations(decoded, err)
  if not decoded then
    return nil, err
  end
  if type(decoded) ~= 'table' or type(decoded.value) ~= 'table' then
    return nil, 'malformed iteration response: expected { count, value = {...} } envelope, got ' .. vim.inspect(decoded)
  end
  return decoded.value, nil
end

-- Enumerate the PR's iterations (one per push) -- the data behind the Updates-dropdown-style
-- stepper (docs/design/pr-comment-threads.md, slice 3). Same `az devops invoke` transport
-- and `az login` session as the rest of this module.
function M.list_iterations(ctx)
  local args = {
    'devops',
    'invoke',
    '--area',
    'git',
    '--resource',
    'pullRequestIterations',
    '--http-method',
    'GET',
    '--route-parameters',
    'project=' .. ctx.project,
    'repositoryId=' .. ctx.repositoryId,
    'pullRequestId=' .. tostring(ctx.id),
    '--api-version',
    config.get().api_version,
    '--output',
    'json',
  }
  return decode_iterations(az_json_org_scoped(args))
end

-- Fetch a file's body at an arbitrary commit via the `items` resource -- the original-side
-- content source for the original-vs-current diff (#10). Deliberately never local git: a
-- force-pushed branch can make an old iteration's commit unreachable in the local clone
-- (ADR-0002, docs/adr/0002-read-path-and-original-side-content.md). `items` is NOT the
-- `{ count, value = {...} }` list envelope decode_threads/decode_iterations unwrap -- it is
-- a single JSON object with the file body in `.content` (prototypes/spike_read_path.lua's
-- `item-content-at-commit` probe, captured live at
-- prototypes/spike_item-content-at-commit.json). No `$format=text`: that returns raw text,
-- which `az devops invoke` refuses without `--out-file`; `includeContent=true` alone
-- returns JSON. Returns (content|nil, err|nil).
function M.item_content(ctx, path, commit)
  local args = {
    'devops',
    'invoke',
    '--area',
    'git',
    '--resource',
    'items',
    '--http-method',
    'GET',
    '--route-parameters',
    'project=' .. ctx.project,
    'repositoryId=' .. ctx.repositoryId,
    '--query-parameters',
    'path=' .. path,
    'versionDescriptor.version=' .. commit,
    'versionDescriptor.versionType=commit',
    'includeContent=true',
    '--api-version',
    config.get().api_version,
    '--output',
    'json',
  }
  local decoded, err = az_json_org_scoped(args)
  if not decoded then
    return nil, err
  end
  if type(decoded) ~= 'table' or type(decoded.content) ~= 'string' then
    return nil, 'malformed item response: expected an object with a string `content` field, got ' .. vim.inspect(decoded)
  end
  return decoded.content, nil
end

return M
