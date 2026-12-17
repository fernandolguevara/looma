# Circle of Trust for every direct follow

Implemented December 15, 2026. This plan covers the Crew feed. It makes no changes to the follow list a user publishes.

## User experience

An account following 2,000 people keeps all 2,000 in Crew. All 2,000 can contribute to the ranking. At most 150 additional people qualify, for a maximum of 2,150 authors. Only direct follows vote. Each contributes one vote per candidate. Exclude the owner and every direct follow, require at least two votes, and sort by descending votes then ascending public key. Apply the limit once, after combining all batches.

Crew shows the active account’s matching saved circle while checking freshness. On first use, it shows direct follows while the circle loads. When membership changes, the feed keeps the first surviving visible post at the same screen position. Switching accounts or sections starts at the first row.

When people join Crew while the reading window is kept, their posts are filled in from now down to the oldest visible post: stored posts first, then relay pages until a relay reaches that post’s time or runs out. If the fill stops early, rows older than the covered range are dropped, so loading older posts restarts there instead of skipping the gap. An empty page counts as the end only when the relays report exhaustion; a fill that returns nothing drops no row and is retried on the next Crew update. People leaving Crew need no fill.

### Crew settings

An inline SwiftUI picker selects Following or Circle of Trust. In Circle of Trust mode, the Status section keeps Following, Trusted, Lists read, Last calculated and Recalculate Now in that order. Progress and retry messages appear below the button so they don’t move it. Labels with counts use inflected plurals.

Progress counts lists, not batches. “Reading X of Y follow lists” counts a fresh list as soon as its batch starts and a requested list once every relay planned for it has answered or failed, so the number climbs while requests stay batched. Only due or requested work shows progress.

Each pass runs as a `CrewGraphRefreshJob` through the coordinator's `JobRunner`, and the progress text is built only from the events it reports (`JobState`): “Reading X of Y follow lists” while lists are read, then “Ranking shared follows”. The current step shimmers while the pass runs (`skeletonShimmer`, static with Reduce Motion). Below it, “N relays not answering” counts the relays that timed out, failed or refused during the reading step; a relay that answered or was cancelled is not counted.

- **Last calculated** shows the active account’s saved calculation date and time. Without a saved result, it shows “Loading…” during lookup, “Unavailable” after a failure, or “Never” once the app confirms there is no calculation. A refresh keeps the previous timestamp until a new ranking is saved, even if the winning accounts stay the same. A freshness check alone leaves the timestamp unchanged.
- **Recalculate Now** requests every direct follow’s list, including fresh lists. The button is disabled during lookup or a scan, while offline, or when the owner’s follow list is unknown or empty. Dismissing settings leaves the job running. Reopening shows its current progress. A failed refresh preserves the previous result.

### Trusted accounts

**Trusted** in Feed Settings is a navigation row that pushes the active key’s saved ranking inside Feed Settings, like a Settings drill-down. Feed Settings is its own presentation, so it owns a typed navigation path (`AppNavigation.Route.trustedAccounts(owner:)` and the shared profile routes) instead of stacking a second sheet. The count and list exclude blocked and moderated accounts. The row is not a link when there are no visible entries.

The list reuses the profile Following list (`ContactProfileListContent`): the same rows with avatar, name and short npub, 40 rows per page, and metadata prefetch for the next page. Each row adds a line with the number of people you follow who also follow that account, in ranking order. Touch and hold a row to copy the npub or hex key. On Mac, use the context menu. Following and Followers are unchanged.

Tap an account to push its profile. Back and the edge swipe return to the ranking, and Done closes Feed Settings from any depth. The path returns to the root on account change. The list reads the saved ranking and hydrates only the visible and next page of profiles. It never starts a graph scan.

## Background and ownership

- The previous resolver read only the first 500 sources and kept the result in Home state. The current implementation lives in `CrewGraph.swift`, with scoring in `CircleOfTrustPolicy`.
- Move ownership to a coordinator scoped to the app's model container. Home observes the active account's typed resolution and progress. A view appearing again joins existing work or reads the current result. It does not start an independent scan.
- Use a background actor with batch-local SwiftData contexts for bounded reads, writes and scoring. Pass immutable values across isolation boundaries. Keep SwiftUI updates on the main actor. Background here means asynchronous work while the app can run. Resume after suspension using saved progress.

## 1. Save the result per account

Add a SwiftData model with a unique normalized owner key, algorithm version, stable SHA-256 digest of sorted unique direct keys, ordered entries of public key and shared-follow count (0–150 entries), source count, available count, and last calculation date (`calculatedAt`). Persist an optional schedule in the same payload. Set `nextRefreshAt` to six hours after the oldest completed check outside the pending set. Store `nextRetryAt` and the retry interval for incomplete coverage. A failed first attempt can save the schedule with no calculation date. Store compact source metadata keyed by source public key, including the selected kind-3 event ID, refresh time and coverage state. Distinguish a completed empty response from a missing list. For legacy rows without an event ID, use a digest of normalized membership until refreshed.

Keep the complete contact lists in the existing `RContactList` store. Never duplicate their full edges in the snapshot. Keep the active result in memory. Combine it with current direct follows when constructing Crew. Persist no additional follows to kind 3.

Keep the [existing Crew relay behavior](../architecture/feed-relays.md#circle-of-trust-and-relay-privacy) for both automatic refresh and **Recalculate Now**. Both can contact discovery relays and authors’ published write relays without an authentication prompt, regardless of **External Relay Reads**. That setting still applies to event references inside Crew posts. No new setting is needed.

Register the model with the production container and test upgrading a populated store. Avoid incrementing the destructive local-store reset version. Include snapshots in explicit cache clearing and remove an account's snapshot when its local data is deleted. Cancel or invalidate work before clearing so late writes cannot restore it.

## 2. Resolve only when necessary

1. Wait for a known owner follow list. An uninitialized observer must never overwrite a valid snapshot with an empty graph. A confirmed empty list clears the circle.
2. On account selection or enabling Circle of Trust, check memory then disk. Match owner, algorithm version and membership digest. Reordering follows alone changes nothing. A changed membership invalidates the old ranking immediately and starts a new generation. Follow-only mode always uses direct follows.
3. Restore a matching result and its absolute deadlines on launch or account selection. Skip metadata scans, relay requests and progress until the earlier deadline. Validate legacy payloads without a schedule once. Observe committed changes to active source lists and coalesce them into one validation after any running job. Validation reads stored lists only: it contacts no relay, counts as no retry attempt, adds nothing to the pending set, shows no progress, and ranks again only when a source version changed.
4. On foreground or reconnect, run overdue work only. While active, wake at the earlier deadline. Check expired lists and retry pending lists independently. Start retries at 60 seconds, double after each incomplete retry up to one hour and reset after full coverage. A switch never restarts the delay. Offline attempts do not increase it. Unchanged source versions and coverage allow a freshness update without rescoring.
5. Coalesce concurrent requests. On an account switch detach the previous result immediately, cancel obsolete work and check the owner and generation before saving or presenting results. Coalesce source changes during a scan and recheck versions before committing. Ignore stale callbacks.
6. Treat a manual request as an explicit exception to the freshness shortcut. Bypass both the retry delay and the six-hour kind-3 check for every direct follow and score once even when versions are unchanged. Reuse valid relay routing information. Use the same concurrency, privacy, cancellation and coverage rules as automatic work. Deduplicate rapid taps at the coordinator. If no requested lists could be refreshed, report failure and keep the last result and timestamp. If only some succeed, report incomplete coverage and apply the same snapshot retention rules as automatic refresh.

## 3. Cover every source with bounded work

- Remove `maximumSources` and its prefix. Iterate normalized, deduplicated direct follows in stable batches of up to 80. Start with one batch at a time and at most six active relay queries across its discovery and contact-list phases. Measure before tuning. For 2,000 follows this means 25 batches, with automatic network work only for missing or stale lists.
- In `PublishedRelayLists.swift`, bound NIP-65 discovery as well as kind-3 work. Join in-flight discovery for shared authors before planning their write relays. Keep concurrency separate from coverage. Ensure every requested author has a query plan or an explicit unresolved status.
- Discovery completes per author, not per batch. An author is discovered when any discovery relay returned their relay list, even one that later timed out, or when at least one discovery relay completed its query: a completed query without a list means the author publishes none. Without either, the author stays unresolved, is not marked fresh, and is not retried for 60 seconds, so the feed does not repeat discovery on every page. A slow relay can therefore no longer discard the kind-3 lists already fetched for a whole batch. If the only relay holding an author’s newest relay list is the slow one, that author may be routed from an older list until discovery runs again; their kind-3 is always requested from the shared indexer relays too.
- A cold Crew page with no stored routes waits for one discovery chunk (80 authors) only. The remaining authors are discovered in the background while the configured relays serve every author.
- Preserve the existing per-author completion condition across planned relays. Select the newest replaceable event globally after completion, breaking timestamp ties by lowest event ID. Timeouts, cancellation and incomplete discovery leave work pending, but the newest list received from the relays that answered is stored and ranked at once without being marked checked; confirmation later replaces it if a newer version appears. Preserve older valid lists, never mark failed work fresh, and retry only outstanding sources with capped backoff.
- Save successful lists after each batch without materializing profiles. Resume using stored freshness and pending coverage. Avoid retaining all relay responses or all source arrays. Read one scoring batch at a time, deduplicate each source's votes, and maintain one global candidate-count dictionary. Never discard candidates at batch boundaries.
- Score once after a changed graph or successful manual pass, including valid cached lists for temporarily unreachable sources. If coverage regresses for unchanged membership, preserve the better prior result only while no surviving source changed. A manual pass that refreshed at least one list always ranks again, so the circle cannot freeze. On first use persist a clearly partial result when some sources are unavailable. Continue retrying missing sources. Commit the ranking and its actual input versions atomically.

## 4. Integrate and verify

Update `HomeView.swift`, `ARCHITECTURE.md` and the [feed and relay contract](../architecture/feed-relays.md) with the implementation. Keep progress updates separate from the feed scope. Apply the scope only when the author set changes. Do not restart subscriptions or reset reading position for each batch or freshness update. Confirm normal feed pagination still reaches every direct and additional author.

Deterministic tests live in `CrewGraphTests.swift`, with a fake clock, controlled relay responses and a reopened on-disk test container. Feed window and UI tests stay with the feed tests in `HomeFeedBackpressureTests.swift`.

| Scenario | Required result |
| --- | --- |
| 0, 1, 150, 500, 501 and 2,000 follows | Every direct follow retained. A vote from source 501 or 2,000 can decide the result. |
| Duplicate keys, cross-batch votes, equal scores, over 150 eligible | One vote per source, stable global top 150, identical for shuffled input and batch boundaries. |
| Reopen app, revisit Home, change tabs, simultaneous requests | Same fresh snapshot, zero new rankings or graph queries, at most one active scan. |
| Partial A → B → A, foreground and restart | Restore A’s deadlines without a scan. At retry, request only pending or independently expired sources. Preserve the increased delay across restart. |
| Failed first check | Save a retry without inventing a calculation time. Manual refresh still runs immediately. |
| Expiry with identical events, then one changed source | First pass updates source freshness only and preserves `calculatedAt`. Second pass recalculates once. |
| Offline, partial responses, timeout, late newest event, interruption | No false freshness or lost prior coverage. Resume outstanding work and converge on the complete ranking. |
| Switch A → B → A mid-scan, unfollow, clear cache | No cross-account results, stale commits or resurrected snapshots. |
| First use, partial result, restart, account switch | “Never” before a saved result. Each account restores its own date, coverage, ordered keys and scores. |
| Manual refresh with fresh inputs, repeated taps, dismiss and reopen | One full pass, one ranking and one timestamp update. Stable feed if authors are unchanged. |
| Offline, canceled manual pass, all requests fail or save fails | No false success or timestamp advance. Previous circle remains available for the same account and membership. |
| Open Trusted, block a key, switch accounts | The visible list updates, the saved ranking stays unchanged, and switching accounts empties the list and returns Feed Settings to its root. |
| One discovery relay completes, another times out; a list arrives from a relay that then times out; no relay completes | The whole batch is discovered; that author is discovered; nothing is marked fresh. |
| Several direct follows’ lists change in a burst | One silent validation, no relay requests, no progress, one ranking if a version changed. |
| Stored lists drop below the saved ranking’s coverage | Automatic passes keep the ranking; a manual pass that refreshed a list ranks again. |
| Two batches with fresh and stale lists | Progress starts at the fresh count and rises once per settled list to the total. |
| Crew gains authors while scrolled deep, fill completes or stops early | New members’ posts appear inside the kept window; an early stop drops rows below the covered range instead of leaving a gap. |
| Upgrade existing store | Existing contact lists and unrelated data survive. |

Measure cold and warm runs with 2,000 follows on iOS and Mac Catalyst. Record source coverage, peak concurrent queries, ranking count, memory, main-thread stalls and feed scope changes without logging keys or social edges. Exercise settings, navigation back, scrolling during refresh, account switching and offline relaunch. Verify progress is accessible and the visible feed stays stable.
