# HLD: Original vs current diff for a thread

Ticket: [#10](https://github.com/jinyeow/ado-pr.nvim/issues/10) · Slice 4 of
[`pr-comment-threads.md`](pr-comment-threads.md) · extends
[ADR-0001](../adr/0001-thread-anchoring-by-focused-pane.md) (write-path anchoring) and
[ADR-0002](../adr/0002-read-path-and-original-side-content.md) (read-path resolution, the
original-side-from-REST decision this slice implements).

## Context & Drivers

A thread written on iteration 1 can sit on a different line of iteration 4 by the time a
reviewer revisits it — the code it was aimed at may have moved or been rewritten entirely.
Today's signs (slice 1) place the thread only at its *current* resolved position; nothing
shows what the commenter actually saw. This is "the last thing the browser still does
better" (the ticket's framing) — ADO's web UI has always been able to show a thread against
its original diff, and closing that gap is what makes this plugin a full substitute for it.

Driver: reviewers re-reading an old thread need to judge whether it's still relevant without
alt-tabbing to the browser.

## Scope

**In scope**: a tab that shows the file as it was at the thread's original iteration
(left) against the current file (right), the thread anchored on both sides, `[i`/`]i` to
step iterations, and a clear message when a thread has no tracking data to show this for.

**Out of scope**: replying to or resolving a thread (already out of scope for the whole
design, per `pr-comment-threads.md`), live refresh, and reconstructing per-iteration
positions for threads whose file was renamed more than once (see Risks & Assumptions).

## Solution Overview

A new `archaeology.lua` module opens a dedicated tab that takes over the two diff splits —
never fragmenting the current review layout into extra panes the user didn't ask for. The
right side stays whatever the current diff already shows (the resolved `threadContext`
anchor from slice 1's fetch — no new call). The left side is fetched fresh: `az.lua` grows
one function, `item_content(ctx, path, commit)`, wrapping `az devops invoke` on the `items`
resource with `includeContent=true` at the original iteration's `sourceRefCommit` — never
local git, per ADR-0002, because force-pushed branches make old iteration commits
unreachable there. The content is written into a scratch buffer, `diffthis` is applied
against a second scratch buffer holding the current content, and both get a lightweight
extmark sign at the thread's line — direct placement, not `signs.lua`'s hunk-aware
placement, because these buffers hold full file content rather than a diff-mapped view.

Getting to an original anchor at all requires `trackingCriteria`, which is opt-in per API
call (ADR-0002) and not something slice 1's plain fetch carries. Opening the view re-fetches
this one thread's data via `az.list_threads_tracked`, paying the second API call ADR-0002
already accepted as the cost of keeping the common case (rendering signs on the current
diff) to one call. A thread with no `trackingCriteria` in that response gets a plain-text
explanation buffer instead of a diff — never an error, never a blank pane.

`[i`/`]i` re-fetch `item_content` at the previous/next iteration's commit and redraw the left
buffer, holding the same thread and the same right-side buffer throughout — "losing the
thread" here means losing track of *which thread the view is for*, not that every
intermediate iteration must show a resolvable anchor on the left (see Key Decisions).
Closing the tab (`:tabclose` or the same key that opened it) returns to the review tab the
user came from.

## Alternatives Considered

- **Render the original side through diffview, like the current diff.** Rejected in
  ADR-0002: diffview's diff renderer works off real git objects; the original side here is
  content that exists only as a REST response, so it cannot enter diffview's model without
  first being materialized to disk (which reintroduces the force-push problem this whole
  slice exists to avoid — see ADR-0002's rejected "`git fetch` the iteration commits"
  alternative).
- **Fragment the current review layout with extra split panes instead of a dedicated tab.**
  Rejected per the ticket's own acceptance criterion — the archaeology view is a distinct
  mode, not a widget bolted onto the live review, and a tab is diffview's own idiom for that
  (`View:open()` already opens each session in its own tab).
- **Reuse `signs.lua`'s hunk-aware placement for the archaeology buffers.** Rejected: that
  logic exists to map a resolved line onto diffview's *diff-rendered* buffers (which can
  omit unchanged context depending on layout). The archaeology buffers hold full file
  content, so a sign is just an extmark at the literal line number — reusing the hunk-aware
  path would add indirection with nothing to indirect through.
- **Fold this into `view.lua`.** `pr-comment-threads.md`'s original slicing bundled "the
  follower pane (thread body) + the archaeology tab" into one `view.lua`. Split into a
  separate `archaeology.lua` instead, matching this codebase's actual pattern of one focused
  module per concern (`signs.lua`, `threads.lua`, `resolved_threads.lua`) — `view.lua` as
  shipped (ticket #7) is already a complete, independently-tested follower pane, and bolting
  an unrelated tab-management concern onto it would mix two adapters with no shared state.

## Architecture

- **System context**

```mermaid
flowchart LR
    user((Reviewer)) -->|key on a tracked thread| archaeology[archaeology.lua]
    archaeology -->|list_threads_tracked, item_content| az[az.lua]
    az -->|az devops invoke| ado[(Azure DevOps REST API)]
    archaeology -->|resolved current anchor| resolved_threads[resolved_threads.lua]
    archaeology -->|original anchor| threads[threads.lua: M.original]
    archaeology -->|opens/closes| tab[dedicated tab: two scratch buffers + diffthis]
```

- **Components & responsibilities**

| Component | Owns |
| --- | --- |
| `az.lua` | New `item_content(ctx, path, commit)` — fetches one file's body at a commit via the `items` REST resource. Existing `list_threads_tracked`, `list_iterations` reused unchanged. |
| `threads.lua` | Existing `M.original(thread)` — the original anchor from `trackingCriteria`. No changes. |
| `resolved_threads.lua` | Existing `M.items_for(path)` / `M.all()` — supplies the thread's already-resolved *current* anchor. No changes. |
| `archaeology.lua` (new) | Tab lifecycle (open/close/restore), the tracked re-fetch for one thread, driving `item_content` per iteration, placing signs in both scratch buffers, `[i`/`]i` stepping. |
| ADO REST API | Source of truth for both the tracked thread data and historical file content. |

- **Integration points**: `az devops invoke` on `pullRequestThreads` (with
  `$iteration`/`$baseIteration` query parameters) and on `items` (with
  `versionDescriptor.version=<sha>&versionDescriptor.versionType=commit&includeContent=true`),
  both api-version `7.1` per ADR-0002. No other upstream/downstream systems.

## Flows

```mermaid
sequenceDiagram
    actor U as Reviewer
    participant V as view.lua (follower pane)
    participant A as archaeology.lua
    participant AZ as az.lua
    participant ADO as ADO REST API

    U->>V: press "open original vs current" on a covered thread
    V->>A: open(thread, ctx)
    A->>AZ: list_threads_tracked(ctx, iteration, base_iteration)
    AZ->>ADO: GET pullRequestThreads?$iteration=...&$baseIteration=...
    ADO-->>AZ: threads[] (some carry trackingCriteria)
    AZ-->>A: threads
    alt thread has trackingCriteria
        A->>AZ: item_content(ctx, origFilePath, origin_iteration_commit)
        AZ->>ADO: GET items?path=...&versionDescriptor.version=<sha>&includeContent=true
        ADO-->>AZ: { content }
        AZ-->>A: file body
        A->>A: open tab, write scratch buffers, diffthis, sign both sides
    else no trackingCriteria
        A->>A: open tab with explanation buffer, no diff
    end
    U->>A: press "]i" / "[i"
    A->>AZ: item_content(ctx, path, next/prev iteration commit)
    AZ-->>A: file body
    A->>A: redraw left buffer, keep thread + right buffer unchanged
    U->>A: close tab
    A->>A: restore the review tab the user came from
```

## Key Decisions

- **Decision: `archaeology.lua` is a new module, not an extension of `view.lua`.**
  Options: fold into `view.lua` (the original design doc's plan) vs. a new module.
  Rationale: `view.lua` (ticket #7) is a complete, independently-tested follower pane; a tab
  is a different lifecycle (open/close/restore vs. a persistent split) with no state to
  share. Consequence: one more file, consistent with this codebase's one-module-per-concern
  pattern.
- **Decision: the current-side anchor is read from the already-resolved thread
  (`resolved_threads`), not re-fetched.** Options: re-fetch both sides together vs. reuse
  what slice 1 already resolved for the right side. Rationale: the right side is exactly
  what the live diff already shows; re-fetching it would risk it disagreeing with the visible
  signs. Consequence: only the *original* side costs a new call, matching ADR-0002's
  accepted cost.
- **Decision: the tracked re-fetch for `trackingCriteria` uses whichever window is already
  active in the diff** (the iteration window from `state.get().window`, or the latest
  iteration against iteration 1 when the full-PR view is showing, since a plain fetch never
  carries tracking data). Options: a fixed/arbitrary window vs. the window already in view.
  Rationale: consistency with what's on screen — ADR-0002 confirmed *whether* tracking data
  appears depends on the queried window, but not whether the `orig*` fields themselves shift
  across different windows (untested by the spike). Using the active window is the
  conservative choice until that's verified live. **This is flagged as an assumption to
  confirm with a smoke test (see Risks & Assumptions), not a settled fact.**
- **Decision: `[i`/`]i` step through `az.list_iterations()`'s full iteration list, not just
  jump between the origin and current iterations.** Rationale: matches the ticket's "step
  iterations" framing and the general iteration-browsing UX already established (ticket #9).
  Consequence: intermediate iterations have no resolvable thread position from
  `trackingCriteria` (which records only where the thread was first written) — the view
  redraws the left content and keeps the header naming the thread, but only signs the
  original and current bookends. "Without losing the thread" is satisfied as session state
  (the view stays about the same thread throughout), not as a sign present on every step.
- **Decision: no local-git fallback anywhere in this slice.** Already settled in ADR-0002 and
  restated in the ticket; not reopened here.

## Non-Functional Requirements

- **Availability**: entirely dependent on the ADO REST API's own availability; no local
  caching beyond the lifetime of one archaeology tab.
- **Performance**: opening the view costs two sequential API calls (tracked thread list,
  then item content); each `[i`/`]i` press costs one more. Acceptable for an on-demand,
  user-triggered view — no background pre-fetch.
- **Scalability**: N/A — single-user, single-PR, single-thread-at-a-time interaction.

## Cost & Sizing

No infrastructure. Cost is entirely the reviewer's own `az login` session's API quota;
negligible relative to ADO's per-organization limits.

## Security & Network

No new trust boundary — same `az login` session and `az devops invoke` transport every
other read in this plugin uses (no stored PAT, per `az.lua`'s existing header comment). The
Windows `cmd.exe` metacharacter guard (`az.lua`, issue #64/#66) already covers every argv
this slice adds (`item_content`'s path and commit sha both flow through the same
`az_cmdline` choke point) — no separate guard needed.

## WAF & Compliance

Reliability pillar only, and narrowly: a REST call failure (network blip, API error) must
degrade to a clear error message, never a half-drawn or crashed tab — same standard the rest
of this plugin already holds itself to (e.g. `threads.clamp` never erroring on a stale
range).

## Risks & Assumptions

- **Assumption, not yet verified live**: whether `trackingCriteria.orig*` fields are stable
  across different queried iteration windows, or (like `threadContext`) also a function of
  the query. The Key Decisions section above adopts the conservative reading pending a smoke
  test against a real tracked thread queried under two different windows.
- **Risk**: a file renamed more than once between the thread's origin iteration and the
  current one has no reconstructable path history from `origFilePath` alone (which names
  only the ORIGIN path). Stepping `[i`/`]i` past a rename boundary that `origFilePath`
  doesn't cover is out of scope — `item_content` will 404 or return the wrong file. Treated
  as an accepted gap, not silently patched over: the acceptance criteria don't require
  multi-rename support, and ADR-0002 already established `origFilePath` as authoritative
  only for the *original* side.
- **Risk**: `item_content`'s `items` resource has not been exercised through the real
  `az_cmdline` Windows guard path in `az.lua` yet (only through the standalone spike
  script). Smoke-testing against a live PR (the ticket's own acceptance criterion) is what
  retires this risk before merge.

## Implementation

LLD lives in code, broken into tickets via `/to-tickets` against this document. Expected
shape, following the existing module boundaries above:

1. `az.lua`: add `item_content(ctx, path, commit)`, tested the same way `list_threads`/
   `list_iterations` are (a decoder over a captured real response, per ADR-0002's spike
   fixtures).
2. `archaeology.lua`: pure helpers (which iteration is "next"/"prev", the no-tracking-data
   explanation text) unit-tested headless, same split `threads.lua`/`anchor.lua` use; tab
   lifecycle and buffer/sign wiring as an untested adapter, validated by smoke test — same
   convention `view.lua` and `signs.lua` already follow.
3. Wire a keymap (config-driven, buffer-local to the diff windows and/or the follower pane,
   matching `config.keymaps`' existing naming) that opens `archaeology.lua` for the thread
   currently covering the cursor, reusing `view.lua`'s `covering_here` pattern.
4. Smoke test against a live PR on both a tracked and an untracked thread (ticket's explicit
   acceptance criterion).
