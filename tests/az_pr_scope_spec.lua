-- `az repos pr show` and `az repos pr set-vote` do NOT accept a `--project` argument (a PR
-- id is unique per organization, not per project -- confirmed against `az repos pr show
-- --help` / `az repos pr set-vote --help`, which list only `--id`/`--organization` and
-- `--id`/`--vote`/`--organization` respectively). `M.show_pr`/`M.set_vote` were built with
-- the shared `scope_args()` (organization + project) instead of `org_args()` (organization
-- only), so a project configured with a space in its name -- "TSC Cloud Platform
-- Engineering" -- reproduced live as `ERROR: unrecognized arguments: --project TSC Cloud
-- Platform Engineering`. Reproduced directly against the real `az` CLI (bypassing the
-- cmd.exe wrapper entirely, spawning az's own python.exe interpreter) before fixing, to rule
-- out the cmd.exe quoting layer this module also guards -- `az` itself rejects `--project`
-- for these two commands regardless of spawn mechanism or whether the project name has a
-- space at all.
--
-- `M.list_prs` is the control case: `az repos pr list --help` DOES list `--project`, so it
-- must keep receiving it -- this file also pins that the fix does not strip it from there.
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

local spawned
local function stub_system()
  spawned = {}
  vim.system = function(cmd, _opts)
    table.insert(spawned, cmd)
    return {
      wait = function()
        return { code = 0, stdout = '{"id":1}', stderr = '' }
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

config.setup({ organization = 'https://dev.azure.com/Org', project = 'TSC Cloud Platform Engineering', api_version = '7.1' })

do
  stub_system()
  az.show_pr(1)
  ok(#spawned == 1, 'show_pr: spawns exactly once', vim.inspect(spawned))
  ok(not argv_contains(spawned[1], '--project'), 'show_pr: does not send --project (unsupported by az repos pr show)', vim.inspect(spawned[1]))
  ok(argv_contains(spawned[1], '--organization'), 'show_pr: still sends --organization', vim.inspect(spawned[1]))
end

do
  stub_system()
  az.set_vote(1, 'approve')
  ok(#spawned == 1, 'set_vote: spawns exactly once', vim.inspect(spawned))
  ok(not argv_contains(spawned[1], '--project'), 'set_vote: does not send --project (unsupported by az repos pr set-vote)', vim.inspect(spawned[1]))
  ok(argv_contains(spawned[1], '--organization'), 'set_vote: still sends --organization', vim.inspect(spawned[1]))
end

do
  config.setup({ organization = 'https://dev.azure.com/Org', project = 'TSC Cloud Platform Engineering', repository = 'Repo', api_version = '7.1' })
  stub_system()
  az.list_prs()
  ok(#spawned == 1, 'list_prs: spawns exactly once', vim.inspect(spawned))
  ok(argv_contains(spawned[1], '--project'), 'list_prs: still sends --project (az repos pr list DOES accept it -- control case)', vim.inspect(spawned[1]))
end

vim.system = real_system

if #failures > 0 then
  io.stderr:write(('FAIL %d/%d\n'):format(#failures, count))
  for _, f in ipairs(failures) do
    io.stderr:write('  - ' .. f .. '\n')
  end
  os.exit(1)
end
io.write(('ok  %d assertions\n'):format(count))
os.exit(0)
