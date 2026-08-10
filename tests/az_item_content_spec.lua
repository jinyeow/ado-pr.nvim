-- Tests for ado-pr.az.item_content -- fetches a file's body at an arbitrary commit via
-- the `items` REST resource (issue #68). This is the original-side content source for
-- the original-vs-current diff (issue #10): ADR-0002 forbids local git here outright,
-- because a force-pushed branch can make an old iteration's commit unreachable locally.
--
-- Unlike list_threads/list_iterations, `items` is NOT the `{ count, value = {...} }`
-- list envelope -- it is a single JSON object with the file body in `.content`
-- (prototypes/spike_read_path.lua's `item-content-at-commit` probe, confirmed live
-- against a real ADO org). The raw capture (prototypes/spike_item-content-at-commit.json)
-- is gitignored and was never committed -- it is a real customer's org name, repo GUIDs,
-- and internal file content, so it cannot live in this repo. One case below stubs
-- prototypes/fixtures_item_content.lua instead: the same envelope shape/keys as that
-- capture, with every value replaced by an invented placeholder (same pattern as
-- prototypes/fixtures_threads.lua) -- still a captured-shape fixture, not a
-- hand-written mock of the envelope, per the ticket's acceptance criteria.
package.path = './lua/?.lua;./lua/?/init.lua;' .. package.path

local config = require('ado-pr.config')
local az = require('ado-pr.az')

config.setup({ organization = 'https://dev.azure.com/Org', api_version = '7.1' })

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

local real_system = vim.system
local function stub_response(body_json)
  vim.system = function(_cmd, _opts)
    return {
      wait = function()
        return {
          code = 0,
          stdout = 'Please wait a couple of seconds while we fetch all required information.\n' .. vim.json.encode(body_json),
          stderr = '',
        }
      end,
    }
  end
end

local ctx = { id = 21121, repositoryId = 'repo-guid', project = 'My Project' }

-- Against the captured-shape fixture: the file body comes back in `.content`.
do
  local fixture = dofile('./prototypes/fixtures_item_content.lua')
  stub_response(fixture)
  local content, err = az.item_content(ctx, fixture.path, fixture.commitId)
  ok(content and not err, 'item_content: no error against captured-shape fixture', err)
  eq(content, fixture.content, 'item_content: returns the fixture .content verbatim')
end

-- A minimal, hand-written response also decodes -- confirms the shape isn't fixture-specific.
do
  stub_response({ content = 'hello world\n', path = '/foo.txt' })
  local content, err = az.item_content(ctx, '/foo.txt', 'abc123')
  ok(content and not err, 'item_content: no error on minimal response', err)
  eq(content, 'hello world\n', 'item_content: decoded content field')
end

-- az failure propagates as (nil, err), same convention as every other az.lua function.
do
  vim.system = function(_cmd, _opts)
    return {
      wait = function()
        return { code = 1, stdout = '', stderr = 'boom' }
      end,
    }
  end
  local content, err = az.item_content(ctx, '/foo.txt', 'abc123')
  ok(content == nil and err == 'boom', 'item_content: az failure propagates', tostring(err))
end

-- Malformed response: missing `content` field entirely must raise, not silently return "".
do
  stub_response({ path = '/foo.txt' })
  local content, err = az.item_content(ctx, '/foo.txt', 'abc123')
  ok(content == nil and err ~= nil, 'item_content: missing content field errors', tostring(err))
end

-- A `content` field that is not a string (e.g. a table) must also raise, not be returned
-- as-is -- callers expect a string body.
do
  stub_response({ content = { 'not', 'a', 'string' }, path = '/foo.txt' })
  local content, err = az.item_content(ctx, '/foo.txt', 'abc123')
  ok(content == nil and err ~= nil, 'item_content: non-string content field errors', tostring(err))
end

-- Goes through the same cmd.exe metacharacter guard as every other az.lua call: an
-- attacker-controlled path containing a metacharacter must be rejected, never sent to
-- `vim.system`. az_cmdline only routes through the guard on Windows spawn prefixes, so
-- force that branch for the duration of this case (same technique the guard's own test
-- suite would need; M.az_argv is exported and read back through M for exactly this).
do
  local real_argv = az.az_argv
  az.az_argv = { 'cmd.exe', '/d', '/c', 'az.cmd' }
  local called = false
  vim.system = function(_cmd, _opts)
    called = true
    return {
      wait = function()
        return { code = 0, stdout = '{}', stderr = '' }
      end,
    }
  end
  local content, err = az.item_content(ctx, '/foo & calc.exe', 'abc123')
  ok(content == nil and err ~= nil, 'item_content: metacharacter path rejected', tostring(err))
  ok(not called, 'item_content: rejected argv never reaches vim.system')
  az.az_argv = real_argv
end

-- The distinctive per-call inputs (path, commit) must actually reach the argv --
-- a response-only stub can't distinguish a swapped path/commit or a mistyped
-- query-param key, since it returns the same fixture regardless of what was sent.
do
  local captured_cmd
  vim.system = function(cmd, _opts)
    captured_cmd = cmd
    return {
      wait = function()
        return { code = 0, stdout = vim.json.encode({ content = 'hello world\n' }), stderr = '' }
      end,
    }
  end
  local content, err = az.item_content(ctx, '/foo.txt', 'abc123')
  ok(content and not err, 'item_content: no error on argv-capture case', err)
  local function has(cmd, elem)
    for _, v in ipairs(cmd) do
      if v == elem then
        return true
      end
    end
    return false
  end
  ok(has(captured_cmd, 'path=/foo.txt'), 'item_content: argv includes path query-parameter', vim.inspect(captured_cmd))
  ok(has(captured_cmd, 'versionDescriptor.version=abc123'), 'item_content: argv includes commit query-parameter', vim.inspect(captured_cmd))
  ok(has(captured_cmd, 'versionDescriptor.versionType=commit'), 'item_content: argv includes versionType=commit', vim.inspect(captured_cmd))
  ok(has(captured_cmd, 'includeContent=true'), 'item_content: argv includes includeContent=true', vim.inspect(captured_cmd))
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
