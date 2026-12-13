# Feed, Relay and Replaceable-Event Contract

## Relay completion

- A verified NIP-17 sender copy with no other `p` recipient is a self-chat,
  whether the rumor tags its author or omits the author. A different author
  must still explicitly address the active account in the rumor.
- A gift-wrap receipt records the opener version that processed it. A failed
  wrap is retried at most once when that version changes, so newly supported
  messages can be recovered after an upgrade without repeatedly decrypting a
  permanently invalid wrap on every relay delivery.
- Each relay owns its completion state and cursor for a subscription.
- A page is complete only after the query's explicit completion condition,
  normally EOSE for every participating relay or a documented relay failure.
- A timeout is a watchdog or failure policy. It is never proof that a successful
  query is complete.
- A late callback from the active query cannot be silently discarded after its
  cursor range has been skipped.
- Empty completed pages are successful `upToDate` results, not failures.

## Relay connections

- Event references classify relay candidates before opening a socket. Relays
  configured for the selected account are trusted for automatic reads; explicit
  hints and an author's NIP-65 write relays outside that set are external. When
  External Relay Reads protection is enabled, cache and configured relays may
  still answer automatically, but an unresolved card or thread must show a
  user action and complete device-owner authentication before any external
  one-shot query. Disabling the preference preserves automatic lookup. Approval
  is scoped to that visible event lookup, not a global relay grant.
- A bare kind `6` repost is retained as a typed unresolved row instead of being
  discarded when its original note is absent. Resolution is visibility-driven:
  cache and configured relays are tried first; with External Relay Reads
  protection disabled the row continues automatically through its relay hint
  and the author's NIP-65 write relays, while enabled protection presents the
  same authenticated external-relay action used by quoted notes. Resolving the
  original replaces the row in place and never creates a second feed item.
- Every relay socket is opened with `URLRequest.nostrRelayWebSocket`, which
  turns off permessage-deflate: the long-lived feed connection, one-shot
  queries, publishing and messages. URLSession's compression fails on the
  second compressed frame from common relays (strfry), so a socket that kept it
  delivered one live event and then failed and reconnected in a loop: the
  new-posts counter showed one post and the feed stopped receiving any.
- A live event that was already ingested this session (from another relay or
  an earlier page) is never counted as a new post again; it is already cached
  or shown.
- A kind `3` timestamps a complete contact-list version, not an individual
  `p` tag. Activity therefore presents a matching account as the current-state
  relationship “Follows you”, coalesces repeated list versions to one row per
  follower and account, and never displays the list event's `created_at` as the
  moment the follow began. A completed full follower scan may remove stale
  relationships; a true “started following” notification requires an observed
  before/after transition.
- Persisted follow activity is keyed by the follower-target relationship. The
  confirming kind-3 event ID is version metadata, not storage identity, because
  one contact-list event can include multiple accounts stored on the same device.
- The new-posts counter promises posts that are already cached. Tapping it
  merges those cached posts with the latest relay page, so they show even when
  the relays answer slowly or not at all. A refresh that returns nothing while
  posts were promised keeps the counter and reports the failure.
- A relay's retry budget refills only after its connection has carried traffic
  (a received frame or an answered ping). A socket that opens and then fails on
  the first frame does not refill it, so a relay that cannot be used runs out
  of retries instead of cycling connect, open and fail forever.
- Asking the relays to connect (`bootstrapConfiguredRelays`) never cancels a
  retry that is already scheduled; the scheduled attempt is the next connection.
  While a relay waits out its backoff it is not a participant of new requests.
- Switching Home between Global, Crew and My Verse changes exactly one live
  scope after the selection commits. Previously rendered presentation state is
  retained in a small in-memory cache, while initial page requests are
  serialized and coalesced to the final selected scope. An adjacent swipe shows
  the first page that section opens with: its retained presentation, or a
  prepared section preview (`HomeFeedSectionPreviews`). Previews are prepared
  once per target section after the committed section's own first page: from
  rows saved on this device, and with one latest-page relay request (plus
  missing kind `0` for its authors) only when fewer than three rows are saved.
  Requests run one section at a time, never open a live subscription, and skip
  a section whose filter selects nothing. A preview with no rows yet shows its
  loading placeholder; committing a section opens it with the preview's rows.
  The active and adjacent pages share the same collection layout and draw
  under the bars like the Home feed. They are not three independently live
  feeds.
- Tapping the selected Crew or My Verse title opens one native Feed Settings
  sheet. Crew reach is stored per account: Following, or Circle of Trust.
  Circle of Trust reads the kind `3` of the accounts the selected account
  follows (in author batches, cached completely, refreshed after six hours)
  and adds the people at least two of them follow, ranked by how many follow
  them, ties by key, at most 150. The cap drops the least-shared accounts,
  never an arbitrary slice of the graph, and the selected account's own
  follows are never truncated; a graph further out is not walked. Circle of
  Trust authorizes NIP-65 reads for Crew only and does not globally trust
  those relays for event links or threads. Follow state and follow controls read
  only the selected account's own kind `3`; a broader circle never marks an
  account as followed. Home, Profile and Search read that one list (or the
  viewed profile's), never every cached list. Lists read only to walk the graph
  keep the complete protocol value (keys and tags) but do not materialize a
  profile row for every account they follow.

## Pagination

- Advancing a cursor must not create gaps across relays with different latency.
- Deduplication is by stable event identity and does not change cursor coverage.
- Cached rows may be shown immediately, but cache display and network completion
  are separate states.
- Refreshing or inserting events must preserve the visible reading position.
  Hard-coded offsets, delayed corrections and repeated layout settling are not
  accepted substitutes for an explicit anchor.
- Changing the Home section is not a refresh: the new section is another list
  and shows from its first row, like its swipe preview.

## Outbox coverage

- Connection limits limit concurrent work, not the total relay universe.
- Every requested author must remain covered by an advertised relay or an
  explicit fallback.
- A bounded worker queue may process relay groups in waves. `prefix(limit)` on
  the complete relay plan is forbidden unless a proven coverage algorithm has
  already selected a set that covers every author.
- Crew kind-3 discovery and author outbox pages both process every planned
  relay group through bounded worker queues. A connection limit is the number
  of simultaneous one-shot queries, never the number of relay groups retained.

## Replaceable events

- Contact lists, relay lists and other replaceable events are selected using
  the global NIP-01 ordering across the completed query, not first response.
- Equal timestamps require a deterministic event-id tie break.
- Kind `3` is the complete contact list. Follow and unfollow mutations must
  start from the complete newest list; they must never publish a cache or UI
  prefix as the replacement event.
- Persisting a display subset must not destroy the complete protocol value.

## Contact profile metadata

- Following and follower screens are keyed by the complete persisted public-key
  lists. A bounded `RUserProfile` relationship is a presentation cache, not the
  source of membership.
- Missing kind `0` metadata is hydrated for the visible page and the next one
  (prefetched so names are ready when rows scroll in), in serial bounded
  batches. Increasing the visible page may schedule more batches, but
  a batch or connection limit must never become a total identity limit.
- Rows keep public-key identity while metadata arrives so names and avatars can
  update without dropping contacts or changing navigation targets.
- The keys stored on this device (Keys list and sidebar) read the cache only, so
  their kind `0` is refreshed explicitly: at launch, on returning to the app,
  when the network comes back, when a key is added, on opening Keys and on
  pull to refresh. Each key is asked on its own NIP-65 write relays first, then
  on the active and indexer relays, one key at a time and stored as it arrives.
  A refresh respects the network toggle and a ten-minute interval per key; a
  cancelled refresh leaves the keys it did not reach due.
- Every metadata batch asks the indexer relays (`purplepag.es`,
  `user.kindpag.es`) and fills the rest of its bounded relay list with active
  relays. A device with many active relays must never push the indexers out.
- A row that shows a person without being a full event card (thread ancestors,
  reply-summary avatars) only reads the cache, so its screen asks for every
  displayed key without displayable metadata in one batch
  (`ProfileMetadataHydrator.requestMissingProfiles`). The request runs on the
  hydrator's own task, so a list that changes while it is out never cancels it.
  Keys the shared relays do not answer are asked again on their own NIP-65
  write relays, a bounded number per batch. The ten-minute interval per key
  still applies, so a key with no published profile is not asked in a loop.
- A profile name is free text. `String.isValidName()` only rejects empty, blank
  and invisible-only names, so "Leo Wandersleb" or "Jack 🌱" are shown as
  written. `String.isValidUsername()` is the stricter rule for the handle typed
  in the profile editor and is never used to judge a published name.
- A followers count is a lower bound until a scan completes
  (`followedByRefreshedAt` is set). The UI shows it as "N+" and a running scan
  never lowers or zeroes a stored count. Partial follower writes are throttled
  and the completed scan reconciles the final list.

## Required regression scenarios

- A relay that opens its socket and fails before delivering a frame exhausts
  its retries; opening alone never refills the budget.
- Repeated kind `3` versions from one follower produce one current-state
  Activity row, not multiple time-stamped follow notifications.
- A slow relay responds after a fast relay without losing intermediate events.
- More relay URLs than the concurrency limit still cover every author.
- Circle of Trust keeps every direct follow, counts each source once per
  account, admits only accounts at least two sources follow, and caps them by
  shared follows, not by discovery order.
- A slower relay with the newest replaceable event wins.
- A completed empty refresh becomes `upToDate` and leaves visible posts stable.
- Rapid Home section changes keep at most one initial page request active and
  coalesce pending work to the final selected scope.
- Returning to a visited Home section restores its bounded presentation state;
  an adjacent swipe preview never opens a live subscription and asks the relays
  for a section's first page only when fewer than three rows are saved.
- Kind, tags and thread identity survive network -> persistence -> reconstruction.
- More contacts than one metadata batch still remain reachable and hydrate in
  subsequent visible pages without truncation.
