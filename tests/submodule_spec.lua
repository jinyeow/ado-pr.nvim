-- Tests for ado-pr.submodule (docs/specs/pr-checkout-robustness.md): the pure
-- pointer-change detector over `git diff --raw` output and the one-line notice it produces.
-- Detection only -- no submodule content is fetched, initialized, or made diffable, so
-- nothing here shells out to git.
-- Run headless: `nvim --headless -l tests/submodule_spec.lua`.
package.path = './lua/?.lua;./lua/?/init.lua;' .. package.path

local submodule = require('ado-pr.submodule')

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

-- Mode 160000 is git's "gitlink" -- how a submodule pointer is reported in `--raw` output,
-- distinctly from any regular file mode.
do
  local raw = table.concat({
    ':100644 100644 aaaaaaa bbbbbbb M\tlua/ado-pr/review.lua',
    ':160000 160000 1234567 89abcde M\tvendor/T2.ServiceCatalogue',
    ':100644 000000 ccccccc 0000000 D\tdocs/old.md',
  }, '\n')
  eq(submodule.parse_changes(raw), {
    { path = 'vendor/T2.ServiceCatalogue', old = '1234567', new = '89abcde' },
  }, 'parse: only the gitlink entry is a submodule pointer change')
end

do
  eq(submodule.parse_changes(''), {}, 'parse: empty diff -> no entries')
  eq(submodule.parse_changes(':100644 100644 aaaaaaa bbbbbbb M\tREADME.md'), {}, 'parse: a diff with no submodules -> no entries')
end

-- An added or removed submodule has mode 000000 on one side; both are still pointer changes
-- the reviewer needs to know about.
do
  local raw = table.concat({
    ':000000 160000 0000000 fedcba9 A\tvendor/new-sub',
    ':160000 000000 1111111 0000000 D\tvendor/gone-sub',
  }, '\n')
  eq(submodule.parse_changes(raw), {
    { path = 'vendor/new-sub', old = '0000000', new = 'fedcba9' },
    { path = 'vendor/gone-sub', old = '1111111', new = '0000000' },
  }, 'parse: added and removed submodules are pointer changes too')
end

-- Full-length object names (`--raw --no-abbrev`, or a future git default) parse the same.
do
  local raw = ':160000 160000 1234567890123456789012345678901234567890 abcdefabcdefabcdefabcdefabcdefabcdefabcd M\tsub'
  eq(submodule.parse_changes(raw), {
    { path = 'sub', old = '1234567890123456789012345678901234567890', new = 'abcdefabcdefabcdefabcdefabcdefabcdefabcd' },
  }, 'parse: unabbreviated object names')
end

-- The notice: one line, naming each submodule path and its old->new short SHAs, and saying
-- the content is not part of this diff (that is the whole point of surfacing it).
do
  ok(submodule.notice({}) == nil, 'notice: no pointer changes -> no message')

  local one = submodule.notice({ { path = 'vendor/sub', old = '1234567890abcdef', new = 'fedcba0987654321' } })
  ok(one ~= nil, 'notice: one pointer change produces a message')
  ok(one and one:find('vendor/sub', 1, true) ~= nil, 'notice: names the submodule path', tostring(one))
  ok(one and one:find('1234567', 1, true) ~= nil and one:find('fedcba0', 1, true) ~= nil, 'notice: shows old and new short SHAs', tostring(one))
  ok(one and one:find('\n') == nil, 'notice: a single line', tostring(one))

  local two = submodule.notice({
    { path = 'a', old = '1111111', new = '2222222' },
    { path = 'b', old = '3333333', new = '4444444' },
  })
  ok(two and two:find('a ', 1, true) ~= nil and two:find('b ', 1, true) ~= nil, 'notice: lists every changed submodule', tostring(two))
  ok(two and two:find('\n') == nil, 'notice: still a single line for several submodules', tostring(two))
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
