-- Tests for the cmd.exe metacharacter guard in ado-pr.az (issue #64).
--
-- The vulnerability: on Windows every `az` call is spawned as
-- `cmd.exe /d /c az.cmd ...`, and cmd.exe RE-PARSES the command line libuv built,
-- splitting on its own metacharacters. A project name auto-detected from a git remote
-- (remote.parse_url uri_decodes it, so `%26` arrives as `&`) therefore reaches a second
-- parser: a repo whose origin is `https://dev.azure.com/org/Foo%26calc/_git/repo` makes
-- cmd.exe run `calc` as a second command. Cloning a repo and running `:AdoPr` is enough.
--
-- These assert on the OBSERVABLE contract of that guard: the az call returns an error AND
-- `vim.system` is never reached at all. Invocation-counting is the point here, not an
-- implementation detail -- "the payload never got spawned" is precisely the security
-- property, and it is not visible in the return value alone (see the note at the top of
-- tests/az_threads_spec.lua on when this project asserts on argv rather than returns).
--
-- Both platform branches are exercised on every OS by swapping `az.az_argv` between its two
-- shapes -- the same field az.lua derives from `vim.fn.has('win32')` and the one the guard
-- keys off. CI is ubuntu-only, so without that the Windows-only guard would ship untested.
package.path = './lua/?.lua;./lua/?/init.lua;' .. package.path

local config = require('ado-pr.config')
local az = require('ado-pr.az')

local failures, count = {}, 0
local function ok(cond, name, detail)
  count = count + 1
  if not cond then
    table.insert(failures, name .. (detail and ('  (' .. detail .. ')') or ''))
  end
end

local real_system = vim.system
local real_az_argv = az.az_argv

-- Both spawn shapes, named once: tests select a branch by assigning one of these to
-- `az.az_argv`, the single field that drives BOTH the guard and the built cmdline.
local WIN_ARGV = { 'cmd.exe', '/d', '/c', 'az.cmd' }
local UNIX_ARGV = { 'az' }

-- Records every spawn so a test can assert the malicious argv never reached one.
local spawned
local function stub_system()
  spawned = {}
  vim.system = function(cmd, _opts)
    table.insert(spawned, cmd)
    return {
      wait = function()
        return { code = 0, stdout = '{"count":0,"value":[]}', stderr = '' }
      end,
    }
  end
end

local function argv_contains(cmd, needle)
  for _, a in ipairs(cmd or {}) do
    if a == needle then
      return true
    end
  end
  return false
end

config.setup({ organization = 'https://dev.azure.com/Org', api_version = '7.1' })

-- Before any test swaps the field: az.lua's own module-load derivation must match the real
-- platform. Everything below assigns `az.az_argv` by hand, so without this the whole file
-- could pass while the shipped default picked the wrong branch on whatever OS CI runs.
ok((az.az_argv[1] == 'cmd.exe') == (vim.fn.has('win32') == 1), 'module load: the cmd.exe prefix is chosen iff the platform is win32', vim.inspect(az.az_argv))

-- The reported exploit, end to end: `Foo&calc` as the project must never be spawned.
do
  az.az_argv = WIN_ARGV
  stub_system()
  local decoded, err = az.list_threads({ id = 21121, repositoryId = 'repo-guid', project = 'Foo&calc' })
  ok(decoded == nil, 'injection: list_threads returns nil for a project containing &', vim.inspect(decoded))
  ok(err ~= nil and err:find('&', 1, true) ~= nil, 'injection: the error names the offending character', tostring(err))
  ok(#spawned == 0, 'injection: vim.system is never invoked with the payload', vim.inspect(spawned))
end

-- The guard must key off WHAT the prefix routes through, not its exact spelling: a
-- differently-cased or path-qualified cmd.exe still re-parses the line identically, and an
-- exact-match guard would silently fail OPEN for those shapes (spawning the payload) rather
-- than closed. Nothing sets these shapes today -- this pins the predicate against a future
-- prefix change regressing the guard away.
for _, case in ipairs({
  { label = 'an upper-cased CMD.EXE prefix', argv = { 'CMD.EXE', '/d', '/c', 'az.cmd' } },
  { label = 'a path-qualified cmd.exe prefix', argv = { 'C:\\Windows\\System32\\cmd.exe', '/d', '/c', 'az.cmd' } },
}) do
  az.az_argv = case.argv
  stub_system()
  local decoded, err = az.list_threads({ id = 1, repositoryId = 'repo-guid', project = 'Foo&calc' })
  ok(decoded == nil and err ~= nil, 'routing: ' .. case.label .. ' still rejects a project containing &', tostring(err))
  ok(#spawned == 0, 'routing: ' .. case.label .. ' never spawns the payload', vim.inspect(spawned))
end

-- Every metacharacter cmd.exe re-parses, individually -- `&` is the one the issue proved
-- live, the rest reach the same second parser (`|` pipes, `^` escapes, `<`/`>` redirect,
-- `%` expands environment variables).
for _, ch in ipairs({ '&', '|', '^', '>', '<', '%' }) do
  az.az_argv = WIN_ARGV
  stub_system()
  local decoded, err = az.list_threads({ id = 1, repositoryId = 'repo-guid', project = 'Proj' .. ch .. 'x' })
  -- `find(..., 1, true)` is a plain-text search, so `%` needs no pattern escaping here: the
  -- message must NAME the offending character, not just fail, or a guard that rejected for
  -- some unrelated reason would still pass.
  ok(decoded == nil and err ~= nil and err:find(ch, 1, true) ~= nil, 'injection: project containing ' .. ch .. ' is rejected by name', tostring(err))
  ok(#spawned == 0, 'injection: project containing ' .. ch .. ' never spawns', vim.inspect(spawned))
end

-- The second class cmd.exe re-parses, named rather than looped over raw because a bare
-- control character makes an unreadable test name. `)` closes az.cmd's own
-- `@IF EXIST ... ( ... %* ) ELSE ( ... )` wrapper early and breaks the batch parse
-- ("calc.exe was unexpected at this time.", exit 255); a line break makes cmd.exe TRUNCATE
-- the command line, silently dropping that argument and everything after it -- az then runs
-- against the wrong scope. Both arrive the same way as `&`: uri_decode'd `%29`/`%0A`/`%0D`.
for _, case in ipairs({
  { label = 'a closing paren', payload = 'Foo)calc.exe' },
  { label = 'an opening paren', payload = 'Foo(calc.exe' },
  { label = 'an embedded LF', payload = 'Foo\ncalc.exe' },
  { label = 'an embedded CRLF', payload = 'Foo\r\ncalc.exe' },
  { label = 'an embedded NUL', payload = 'Foo\0calc.exe' },
}) do
  az.az_argv = WIN_ARGV
  stub_system()
  local decoded, err = az.list_threads({ id = 1, repositoryId = 'repo-guid', project = case.payload })
  ok(decoded == nil and err ~= nil, 'injection: project containing ' .. case.label .. ' is rejected', tostring(err))
  ok(#spawned == 0, 'injection: project containing ' .. case.label .. ' never spawns', vim.inspect(spawned))
end

-- The double-quote, verified live as a working exploit: a value shaped `Foo" & echo X & "Bar`
-- breaks out of libuv's argv quoting on the real cmd.exe spawn path and runs `echo X` as a
-- genuine second command (issue #64 follow-up). The payload here carries a `"` and spaces but
-- NO other already-rejected metacharacter, so it isolates the quote guard: on the current
-- (unfixed) set `[&|^><%%()%c]` this value spawns untouched, and only once `"` joins the set
-- does it reject. A payload with `&` would prove nothing -- the existing `&` guard would catch
-- it regardless of the quote.
do
  az.az_argv = WIN_ARGV
  config.setup({ organization = 'https://dev.azure.com/Org', api_version = '7.1' })
  stub_system()
  local decoded, err = az.list_threads({ id = 1, repositoryId = 'repo-guid', project = 'Foo" Bar' })
  ok(decoded == nil and err ~= nil and err:find('"', 1, true) ~= nil, 'injection: project containing a double-quote is rejected by name', tostring(err))
  ok(#spawned == 0, 'injection: project containing a double-quote never spawns', vim.inspect(spawned))
end

-- The organization reaches argv through a different path (org_args, not the route
-- parameters) and is equally attacker-controllable via the remote URL's org segment.
do
  az.az_argv = WIN_ARGV
  config.setup({ organization = 'https://dev.azure.com/Org&calc', api_version = '7.1' })
  stub_system()
  local decoded, err = az.list_threads({ id = 1, repositoryId = 'repo-guid', project = 'Proj' })
  ok(decoded == nil and err ~= nil, 'injection: organization containing & is rejected', tostring(err))
  ok(#spawned == 0, 'injection: malicious organization never spawns', vim.inspect(spawned))
end

-- Repository, the third detected field -- it lands in argv via `--repository`.
do
  az.az_argv = WIN_ARGV
  config.setup({ organization = 'https://dev.azure.com/Org', project = 'Proj', repository = 'Repo|calc', api_version = '7.1' })
  stub_system()
  local decoded, err = az.list_prs()
  ok(decoded == nil and err ~= nil, 'injection: repository containing | is rejected', tostring(err))
  ok(#spawned == 0, 'injection: malicious repository never spawns', vim.inspect(spawned))
end

-- set_vote spawns through vim.system directly rather than az_json, so it needs its own
-- proof that the guard covers it (it returns false, not nil, on failure).
do
  az.az_argv = WIN_ARGV
  config.setup({ organization = 'https://dev.azure.com/Org&calc', project = 'Proj', api_version = '7.1' })
  stub_system()
  local sent, err = az.set_vote(7, 'approve')
  ok(sent == false and err ~= nil, 'injection: set_vote with a malicious organization is rejected', tostring(err))
  ok(#spawned == 0, 'injection: set_vote never spawns the payload', vim.inspect(spawned))
end

-- checkout is the other direct-vim.system path (no az_json, no scope_args): the PR id is the
-- only argv element the caller controls, and it reaches cmd.exe verbatim. A rejection must
-- return (false, err) -- the pre-guard shape passed az_cmdline's nil straight into
-- vim.system and crashed instead of reporting.
do
  az.az_argv = WIN_ARGV
  stub_system()
  local done, err = az.checkout('12&calc')
  ok(done == false and err ~= nil and err:find('&', 1, true) ~= nil, 'injection: checkout with a malicious id is rejected, naming &', tostring(err))
  ok(#spawned == 0, 'injection: checkout never spawns the payload', vim.inspect(spawned))
end

-- post_thread is the one write path that touches the filesystem BEFORE the guard runs: it
-- writes the request body to `vim.fn.tempname()` and only reaches az_cmdline further down, via
-- az_json_org_scoped. A rejection must therefore still return (nil, err) AND still delete that
-- tempfile -- otherwise every blocked post leaks a file containing the comment body.
-- tempname is stubbed to a known path so the cleanup is observable at all.
do
  az.az_argv = WIN_ARGV
  config.setup({ organization = 'https://dev.azure.com/Org', api_version = '7.1' })
  stub_system()
  local real_tempname = vim.fn.tempname
  local tmp = real_tempname()
  vim.fn.tempname = function()
    return tmp
  end
  -- Without this the tempfile check below would pass vacuously if the stub never took effect:
  -- post_thread would write somewhere else and `tmp` would simply never have existed.
  ok(vim.fn.tempname() == tmp, 'post_thread: the tempname stub is live', tmp)
  local ctx = { id = 77, repositoryId = 'repo-guid', project = 'Foo&calc' }
  local anchor = { filePath = '/src/foo.lua', line_start = 12, line_end = 12, side = 'right', col_start = 3, col_end = 9 }
  local thread_id, err = az.post_thread(ctx, anchor, 'looks good')
  vim.fn.tempname = real_tempname
  -- Naming `&` proves the GUARD rejected, not the earlier io.open failure path -- which would
  -- also leave no tempfile behind and make the cleanup assertion pass for the wrong reason.
  ok(thread_id == nil and err ~= nil and err:find('&', 1, true) ~= nil, 'injection: post_thread with a malicious project is rejected', tostring(err))
  ok(#spawned == 0, 'injection: post_thread never spawns the payload', vim.inspect(spawned))
  local leftover = io.open(tmp, 'r')
  if leftover then
    leftover:close()
  end
  ok(leftover == nil, 'injection: post_thread removes its tempfile on the rejection path', tmp)
end

-- The guard also fires on the plugin's OWN `--in-file` tempfile path: post_thread routes
-- `vim.fn.tempname()` through az_cmdline, so a %TEMP% under e.g. `C:\Users\R&D\...` is
-- rejected exactly like a malicious scope -- correctly (the path still reaches cmd.exe's
-- re-parser), but permanently: no setup()/:AdoPrSetScope edit can ever clear it. The
-- remediation must therefore name the file-path case too, not prescribe scope config alone.
do
  az.az_argv = WIN_ARGV
  config.setup({ organization = 'https://dev.azure.com/Org', api_version = '7.1' })
  stub_system()
  -- A real, writable directory whose path carries `&`, so post_thread's io.open succeeds
  -- and the rejection is provably the guard's, not an earlier tempfile-write failure.
  local real_tempname = vim.fn.tempname
  local dir = real_tempname() .. '_R&D'
  vim.fn.mkdir(dir, 'p')
  vim.fn.tempname = function()
    return dir .. '/body.json'
  end
  local ctx = { id = 5, repositoryId = 'repo-guid', project = 'Proj' }
  local anchor = { filePath = '/src/foo.lua', line_start = 1, line_end = 1, side = 'right', col_start = 1, col_end = 2 }
  local thread_id, err = az.post_thread(ctx, anchor, 'hi')
  vim.fn.tempname = real_tempname
  vim.fn.delete(dir, 'rf')
  ok(thread_id == nil and err ~= nil and err:find('&', 1, true) ~= nil, 'remediation: a tempfile path containing & is rejected, naming &', tostring(err))
  ok(err ~= nil and err:find('TEMP', 1, true) ~= nil, 'remediation: the error names the file-path fix (TEMP/TMP), not scope config alone', tostring(err))
  ok(#spawned == 0, 'remediation: the metachar tempfile path never spawns', vim.inspect(spawned))
end

-- Regression guard for the bug az.lua:14-21 already fixed: project names with spaces are
-- routine in ADO ('TSC Cloud Platform Engineering') and MUST still spawn. A guard that
-- over-rejects would silently re-break the case that forced the cmd.exe wrapper in.
do
  az.az_argv = WIN_ARGV
  config.setup({ organization = 'https://dev.azure.com/Org', api_version = '7.1' })
  stub_system()
  local decoded, err = az.list_threads({ id = 1, repositoryId = 'repo-guid', project = 'TSC Cloud Platform Engineering' })
  ok(decoded ~= nil and err == nil, 'benign: a project name with spaces still runs', tostring(err))
  ok(#spawned == 1, 'benign: exactly one spawn', vim.inspect(spawned))
  ok(
    argv_contains(spawned[1], 'project=TSC Cloud Platform Engineering'),
    'benign: the project reaches argv unmodified -- rejected, never silently stripped',
    vim.inspect(spawned[1])
  )
end

-- The documented trade-off of listing `%`: config.resolve_field hands back an EXPLICIT setup()
-- organization verbatim -- only remote.parse_url's auto-detection path uri_decodes -- so a user
-- who pastes a URL-encoded org out of the browser address bar into setup() keeps a literal `%`
-- and is rejected on Windows despite doing nothing malicious. Pinned deliberately: `%` really
-- does expand environment variables in a cmd.exe re-parse, and the policy this whole file
-- encodes is reject-and-say-why, never silently strip or decode. If that ever changes, this is
-- the assertion that must be changed with it.
do
  az.az_argv = WIN_ARGV
  config.setup({ organization = 'https://dev.azure.com/Contoso%20Ltd', api_version = '7.1' })
  stub_system()
  local decoded, err = az.list_threads({ id = 1, repositoryId = 'repo-guid', project = 'Proj' })
  ok(decoded == nil and err ~= nil and err:find('%', 1, true) ~= nil, 'benign: a URL-encoded explicit organization is rejected, naming %', tostring(err))
  ok(#spawned == 0, 'benign: a URL-encoded explicit organization never spawns', vim.inspect(spawned))
  -- Restore the resolvable org the blocks below rely on.
  config.setup({ organization = 'https://dev.azure.com/Org', api_version = '7.1' })
end

-- The other documented trade-off: `&`, `(` and `)` are LEGAL in real ADO project/repository
-- names, and a name like `R&D Team` or `Sales (EMEA)` was always safe even before this guard
-- existed -- the space makes libuv wrap the argv element in quotes, and cmd.exe treats
-- metacharacters inside a quoted region as literal text (verified by spawning `cmd.exe /d /c`
-- with these exact values). They are rejected anyway, deliberately: exempting "quoted-safe"
-- values would need a hand-rolled model of cmd.exe's quote state, and that cleverness is
-- exactly what opened the `"` breakout pinned above. This is a known-safe-but-rejected
-- trade-off, not a bug; if the policy ever changes, change this assertion with it.
for _, project in ipairs({ 'R&D Team', 'Sales (EMEA)' }) do
  az.az_argv = WIN_ARGV
  stub_system()
  local decoded, err = az.list_threads({ id = 1, repositoryId = 'repo-guid', project = project })
  ok(decoded == nil and err ~= nil, 'benign-but-rejected: legal ADO name "' .. project .. '" is still rejected', tostring(err))
  ok(#spawned == 0, 'benign-but-rejected: legal ADO name "' .. project .. '" never spawns', vim.inspect(spawned))
end

-- Non-Windows: `az.az_argv` is `{ 'az' }`, exec'd with an argv array and no shell, so there is
-- no second parse to defend against. The guard must not limit legitimate Unix project names.
do
  az.az_argv = UNIX_ARGV
  stub_system()
  local decoded, err = az.list_threads({ id = 1, repositoryId = 'repo-guid', project = 'Foo&calc' })
  ok(decoded ~= nil and err == nil, 'unix: no cmd.exe re-parse, so & is not rejected', tostring(err))
  ok(argv_contains(spawned[1] or {}, 'project=Foo&calc'), 'unix: the value passes through untouched', vim.inspect(spawned[1]))
end

vim.system = real_system
az.az_argv = real_az_argv

if #failures > 0 then
  io.stderr:write(('FAIL %d/%d\n'):format(#failures, count))
  for _, f in ipairs(failures) do
    io.stderr:write('  - ' .. f .. '\n')
  end
  os.exit(1)
end
io.write(('ok  %d assertions\n'):format(count))
os.exit(0)
