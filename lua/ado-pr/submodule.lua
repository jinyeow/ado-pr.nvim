-- Detect submodule pointer changes in a PR's diff and say so once, in one line
-- (docs/specs/pr-checkout-robustness.md).
--
-- The checkout deliberately never initializes submodules, so a PR that moves a submodule
-- pointer carries a change this diff view cannot show. Surfacing it beats silently missing
-- it. Detection ONLY: no submodule content is fetched, initialized, or made diffable --
-- reviewing a submodule's own commit range is a separate, larger feature.
--
-- Both functions are pure (tests/submodule_spec.lua); the `git diff --raw` call that feeds
-- them lives in review.lua, next to the diff it describes.
local M = {}

-- git's mode for a gitlink -- how a submodule pointer is reported in `--raw` output,
-- distinctly from any regular file mode.
local GITLINK = '160000'

-- Pure. `git diff --raw <base>...HEAD` output -> the submodule pointer changes in it:
-- { { path, old, new }, ... }, in diff order. A `--raw` record is
-- `:<src-mode> <dst-mode> <src-sha> <dst-sha> <status>\t<path>`; either mode is 000000 when
-- the submodule was added or removed, which is still a pointer change worth reporting.
function M.parse_changes(raw)
  local changes = {}
  for _, line in ipairs(vim.split(raw or '', '\n', { plain = true })) do
    local src_mode, dst_mode, old, new, path = line:match('^:(%d+) (%d+) (%x+) (%x+) %a%d*\t(.+)$')
    if path and (src_mode == GITLINK or dst_mode == GITLINK) then
      table.insert(changes, { path = path, old = old, new = new })
    end
  end
  return changes
end

-- Pure. The counterpart notice text for `M.parse_changes`' output, or nil when the PR
-- touches no submodule pointer. One line whatever the count -- this is a heads-up alongside
-- the diff, not a report.
function M.notice(changes)
  if not changes or #changes == 0 then
    return nil
  end
  local parts = {}
  for _, change in ipairs(changes) do
    table.insert(parts, ('%s %s→%s'):format(change.path, change.old:sub(1, 7), change.new:sub(1, 7)))
  end
  return 'submodule pointer changed (content is not part of this diff): ' .. table.concat(parts, ', ')
end

return M
