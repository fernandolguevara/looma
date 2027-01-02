# Feed, Relay and Replaceable-Event Contract

## Supported post kinds

Home requests notes, polls, voice posts, picture posts, highlights (kind 9802) and reposts (kinds 6
and 16) through the existing scope and relay plan. Profile and NIP-22 thread
queries also request standalone voice replies. A repost can refer to a voice
reply or a NIP-22 comment. Cached and live rows apply the same scope and reply rules.

A plain note with no visible text, quote or attached media (`FeedItem.isBlankNote`)
is not listed in any feed. It stays stored.

## Profile pins

All and Notes promote matching, visible posts from the profile owner's newest
public NIP-51 list (kind 10001). Read the cached list first, then wait for all
permitted profile sources to finish or fail before reading the store's winner.
The list is read together with the profile's details (kind 0): one request per
relay, with one filter that names both kinds for relays outside the configured
set and one filter per kind on a configured relay's open connection
(`ProfileHeadLoader`). Details are saved as each relay answers and never wait
for the list. Until every source ends, the store's newest list so far is shown
like a cached one and its posts are requested, so one slow relay does not hold
the pins back; a newer list replaces it. Only the finished read settles the
list. Query configured relays during NIP-65 discovery, then include any
additional permitted sources in the same list decision. An empty replacement
clears the pins. Once the list is settled, show verified posts as they reach the store.
Cancel redundant post lookups once every requested ID in a batch is stored.
Resolve unique public `e` references in tag order, including supported typed
posts such as kind 20. All also shows pinned kind 30023 article addresses
(`a` tags) in the same order, once per coordinate. Refresh even cached
editions and select the newest after the permitted sources finish or fail.
These exact lookups leave the Articles tab's history and cursors untouched.
A finished read, details included, is reused for ten minutes when the profile
appears again. Relays are asked again on pull to refresh, when the permitted
sources change, or when none answered. Pins stay on screen while sources or connectivity change; only
another author or wiped data clears them.

A pin's own relay hint is asked only when the account's External Relay Reads
setting allows it. Approving one profile does not cover relays named in its
pins. For posts, each hinted relay is asked only for the IDs its hints name
that the profile's sources did not return. For articles, the hints join the
sources that must finish or fail before the newest edition is chosen.

An `e` pin names an immutable event of unknown kind. Fetch by exact ID without
a kind restriction. All uses the existing post, repost and NIP-22 readers,
then the reference preview for signed editions and other event kinds. An
article edition its author has replaced shows the current article, once per
coordinate, unless that edition was deleted.
Non-article address pins keep their coordinates and use the standard Copy ID
card without opening connections to the hint. This does not add any new kind
to the chronological feed. Skip unavailable
posts. A pin can name another author's post. Keep each row once and leave
history, pagination cursors and other filters unchanged.

`PinnedPostsView` lists every visible pin of one account under each other, in the
list's order. It is opened from a link to the list and reads it as a profile
does (`ProfileHeadLoader`, `ProfilePinsController`, `ProfilePinPage`), so it shows
the newest list and not the edition the link named. It says there are no pins
only after a relay answered; otherwise it offers to try again.

A single visible pin uses a normal card. Multiple visible pins share one
horizontal, full-width pager above history. Each page sizes to its post. The
pager's height follows the swipe from one page's height to the next, so the
history below moves with the finger instead of jumping. While it moves, the list
resizes the row without an animation of its own, and row content stays aligned
to the cell's top. The page on screen stays when another pin arrives before it.
The profile retains selection by post ID or article coordinate across cell
reuse and reordering. If that page disappears, show the first visible pin.
The page indicator supports VoiceOver adjustment without wrapping. Each side
of it is a target of at least 44 points that moves one page. Pins do not count
as history: the loading placeholder stays until posts arrive.

## Full-text search of stored posts

- The event store indexes the text of notes, replies, NIP-22 comments and typed
  posts, with their titles, highlight comments and poll options. Voice posts,
  reactions, direct messages and gift wraps are never indexed. Nostr identifiers, media
  addresses and embedded data are left out of the text.
- An event is indexed in the transaction that stores it. A trigger removes it
  however it leaves the store: NIP-09 deletion, a newer version, pruning or
  Wipe Local Data. Expired events are never returned.
- Results have every typed word, in any order, ignoring case and accents; the
  last word may be unfinished. They are ordered newest first and paged by time
  and id. Typed text is never read as query syntax.
- Posts stored before the index existed are added in the background, newest
  first, in small batches that resume after an interruption. Until that ends,
  Search says older posts are still being prepared.
- Search covers only what this device kept. It never implies that relays have
  no other matches.

## Post deletion delivery

A full keypair can request deletion of its own supported regular posts,
reposts, and reactions (`kind 7`). The request signs the exact event ID and kind
with NIP-09. The event store records relay publication acknowledgements and
queues the same signed request for each of those destinations. For an event with
no recorded receipts, delivery uses the observed source and currently known
write relays. Only a relay acknowledgement clears its pending delivery. A late
publication acknowledgement adds that destination to the existing request.
Pending destinations are retried when the account resumes network activity. An
acknowledgement confirms receipt of the request. Independent relays and caches
control their own copies.

## Relay completion

- Relay Manager checks saved active relays while its screens are open.
  An empty EOSE counts as a successful check. An explicit write-only response
  also counts as a response. Cancelled checks do not count. The device keeps
  seven days of check counts and up to 200 recent failure summaries. A failed
  connection or a timeout never replaces the last explicit publish acknowledgement.

- A verified NIP-17 sender copy with no other `p` recipient is a self-chat,
  whether the rumor tags its author or omits the author. A different author
  must still explicitly address the active account in the rumor.
- A gift-wrap receipt records the opener version that processed it. A failed
  wrap is retried at most once when that version changes, so newly supported
  messages can be recovered after an upgrade without repeatedly decrypting a
  permanently invalid wrap on every relay delivery.
- Gift wraps (kind 1059) received from relays, live delivery or the official
  inbox are kept in the event store; an official page only once it passed its
  sender check. The decrypted messages are never stored there; they stay in
  `RDirectMessage`. Each inbox sync first opens, without any relay, the stored
  wraps addressed to the key that have no receipt or may be retried under a
  newer opener version (`MessagingInboxSync.openStoredGiftWraps`).
- A restored account can sync DMs from its published inbox relays (kind 10050)
  even before it has configured any feed relays on this device. The inbox
  also checks known older inbox relays for history. A relay refusal or a
  partial page can never advance the inbox checkpoint or mark history complete.
- Opening a chat also reads a recent page from the peer's published NIP-17
  inbox relays, subject to external relay read privacy. The filter addresses
  the active account. The sender is checked locally after opening the wrap.
  This recovery keeps only that chat's messages and never changes the
  account's inbox routes or history cursors.
- Each relay owns its completion state and cursor for a subscription.
- A page is complete only after the query's explicit completion condition,
  normally EOSE for every participating relay or a documented relay failure.
- A timeout is a watchdog or failure policy. It is never proof that a successful
  query is complete.
- A late callback from the active query cannot be silently discarded after its
  cursor range has been skipped.
- Empty completed pages are successful `upToDate` results, not failures.
- Home and the profile feed track coverage from relays that reached EOSE
  separately from unanswered sources. An empty covered range can show an
  empty result while the failed sources still have no cursor for that
  request. The next-post gesture can report up to date for the sources
  that answered. An initial reply search can show No Replies Found after an
  empty completed read and still offer Load Older Replies for unresolved
  coverage. Exact event lookups still require completed lookups for a
  not-found result.
- A feed relay page that times out or is refused may contribute verified items.
  It supplies neither an exhausted result nor a cursor for that source.
  The author outbox applies this per write relay: a relay that refused the
  request or whose connection failed leaves the cursor of the relays that
  answered in place, because a write-only relay refuses every read. A write
  relay that timed out keeps the outbox page without a cursor. A write relay
  that closes the request with NIP-01's `restricted:` or an explicit `"does not
  accept REQs"` refusal never serves reads, so once another write relay answered
  it no longer keeps the history open.
- A profile's Reposts filter is its own scope: the store and every relay are
  asked for kinds 6 and 16 only, with their own rows and cursor. Mentions,
  Polls, Media and Voice select from the profile's shared activity history.
  Their Search Earlier action uses its existing cursor.
- The profile's section tabs live in its header. Past them, floating pills
  appear when the reader drags back up; they go away when the reader drags down
  again or the header's tabs come back. The direction follows the finger, not
  the scroll offset, which also moves as rows above are measured. With VoiceOver
  the pills stay for as long as the tabs are out of view. Both read and set one
  selection. A section picked from the pills opens at its first row and keeps
  that place while it is short, still loading, or gaining newer rows. One picked
  in the header leaves the profile where it is.
- Articles starts only on the Articles tab. It reads stored kind 30023 events
  by author first, then queries the configured relays and any author relays
  allowed by External Relay Reads. It keeps a separate cursor for each relay
  and repeats the oldest second of a full page to cover ties. A completed
  read can show its results, including an empty history, when another relay
  fails. Earlier pages use responsive sources. A refresh retries all sources,
  while Retry is shown when no relay could advance the requested page. Failed
  sources keep their cursor until a new request. Editions are selected by address
  in the store after the relay round. The screen keeps its article rows when
  the activity tab changes.
- Likes and Zaps show what the profile's owner gave, each with its own list and
  position, so likes never push zaps out of reach. They start only on their
  tab and use the relays Articles would. Their reader is the one behind
  Activity's Given list. A page asks every relay again below the oldest event
  read, and includes that whole second. When no relay answered and nothing was
  found, the section offers a retry instead of saying it is empty. The post
  itself loads in its row, laid out as a repost with the legend of who acted
  above it, under the event reference rules below.
- Zaps lists what the owner received or sent, as its two total cards select.
  Each way has its own list and position. The totals add up the verified
  receipts on the device while a separate read walks back through the history,
  up to 25 pages of 80 received and 5 of 80 sent. Until that read reaches the
  end the amounts are marked as a lower bound. It runs only on the tab. Opening
  the profile again while the app runs reads what is new and then goes on from
  where the last read stopped; a refresh starts over. Receipts are checked away
  from the main thread, and those already stored are not checked again. When
  the recipient's Lightning provider is unknown, no received zap can be
  verified: the list and the count stop at that page and say so. Unverified
  zaps are never listed or added up.

## Relay connections

- New Post starts with the selected account's active write relays. Its
  switches change that draft's recipients. An explicitly empty selection
  stays empty. The relay addresses sent with a poll describe its vote relays.
- Event references classify relay candidates before opening a socket. Relays
  configured for the selected account are trusted for automatic reads. Public
  caches, explicit hints and an author's NIP-65 write relays outside that set
  are external. When relay-read protection is enabled, the on-device store and
  configured relays may still answer automatically. An unresolved card or thread must show a
  user action and complete device-owner authentication before any external
  one-shot query. Disabling the preference preserves automatic lookup. Approval
  is scoped to that visible event lookup, not a global relay grant.
- A profile page follows the same rule: `AuthorOutboxFeed` adds the profile's
  NIP-65 write relays only when External Relay Reads allows it (setting off,
  a stored account's own profile, or approval on that profile screen). Crew
  routing is exempt, as described under Circle of Trust and relay privacy.
- Notes and reposts are stored only in the event store. SwiftData no longer
  has models for them: the rows it cached before the store existed carried no
  signatures, so they could not be moved into the store and were dropped
  (local-relay stage 7); relays serve those notes again when a screen asks.
  Wipe Local Data also empties the event store: the relays stay disconnected
  until it is empty, and ids seen before can be stored again.
- A bare repost is retained by original ID, with an author and kind hint when
  known. A visible unresolved row uses exact-ID lookup. The local store and
  configured relays are tried first. With relay-read protection disabled the
  hint, the relay that served the repost and Primal are tried together before
  discovering the author's NIP-65 write relays. A verified exact match can
  finish immediately. A miss still needs EOSE. Enabled protection presents the
  same authenticated external-relay action used by quoted notes. Resolving the
  original replaces the row in place and never creates a second feed item
  (`NostrData.announceResolvedRepost`). The transition refreshes the row's
  supplementary profiles and engagement even when its row ID stays the same.
- Rows read those supplements at once when they appear. Changes stored later are
  read away from the main thread, one read at a time for all rows, and changes
  that arrive during a read share the next one.
- Every relay socket is opened by `RelayTransport`: the long-lived feed
  connection, one-shot queries, publishing and messages. It is the only code
  that creates WebSocket tasks, all on one `URLSession`. Each caller still
  gets its own socket, and the session allows
  `RelayTransport.maximumSocketsPerRelay` sockets per relay so callers are not
  queued behind each other. A socket reports its events on the caller's queue,
  one at a time, and asks for the next frame only after the caller handled the
  previous one. After `close()` it reports nothing more, so a retired socket
  cannot change the state of the connection that replaced it.
- A shared relay connection decodes each frame and verifies each event's id
  and signature on its own queue, off the main thread, before `parse` sees
  it. An event that does not verify is dropped, so no feed, lookup, thread
  page, profile or activity row shows it. Frames are then handled on the main
  queue in order (an event before its EOSE), and the next frame is read only
  after that, which keeps a busy main thread from buffering frames.
  `NostrEventVerifier` remembers verified pairs of id and signature, because
  the same event arrives from several relays; a remembered pair still has its
  id recomputed, so a changed copy is rejected.
- Every event a shared relay connection receives is also submitted to
  `RelayEventIngester`, which writes it to the event store in batches (200
  events or 0.3 s) off the main thread. Follow lists (kind 3) are the
  exception the store itself applies: it keeps none, on any path, because
  `RContactList` already holds what the app reads from them. Once deleted
  rows leave most of the file free, the daily maintenance compacts it. Batches are written in order, one
  after another; the store skips ids it already holds and keeps only events
  that verify. A repost's embedded note is stored with it when its
  signature verifies.
  Shared and one-shot connections also supply the first observed relay for
  each repostable event. An already-stored event may acquire this source on
  a later verified delivery. A relay that served a repost is recorded as a
  source for the wrapper itself. Its embedded original needs a separate
  direct delivery to acquire a source.
- A repost's embedded note is used only when its id and signature verify
  (`NIP18.embeddedRepostEvent`); the relay connection checks it off the
  main thread with the repost. Otherwise the repost stays a reference and the
  note is read from the store or looked up, wherever the row comes from.
- A cached feed page (`HomeFeedController.cachedItems`) reads verified notes
  and reposts from the event store (`FeedStoreReader`), narrowed in SQL by
  author, reposted author (`p` tag) and hashtag, judged by the same scope
  rules as rows from the relays. Scoped queries select matching ids through
  the author and tag indexes before loading event payloads. They keep every
  match at the page's boundary second until ties have been ordered by id.
- New feed rows come from the event store. The controller adds eligible rows
  from live delivery and local publications to a bounded queue after persistence.
  When a cache restore or another page already shows a queued post, remove it
  from that queue and acknowledge its live backlog entry. The counter and
  short pull read the same queue with the feed's visibility rules. Tapping
  the counter inserts the displayed batch, and later arrivals wait for the
  next tap. Pull to refresh requests a latest page. An empty feed can show
  eligible rows as the ingester commits them. A repost row
  shown as a reference is completed in place when its card finds the note
  (`NostrData.observeResolvedReposts`), whichever source the row came from.
- Only Home's controller counts, acknowledges and resets the live backlog
  (`ownsHomeLiveCollection`). Profiles and the hashtag feed queue every newly
  stored post their scope shows above their first row, and never take one from
  Home's counter.
- A hashtag feed on screen has its own live subscription on every relay
  (`NostrData.openLiveHashtagFeed`), so its counter works whichever section
  Home shows. It closes when the feed leaves the screen and is requested again
  after a reconnection. A new post it delivers that Home also shows is offered
  to Home's counter too, because the store announces each event only once. It
  never moves Home's live cursor.
- Home also stages already-cached events when they enter live admission. A
  relay replay or another feed's page may have stored a post before Home's
  live subscription sees it. Hashtag feeds use the shared feed row hydrator,
  with the active account's External Relay Reads policy.
- Home's short pull past the top inserts one eligible pending newer post,
  using the store and then the latest relay query when the queue is empty.
  It prepares the next eligible queued row's profile metadata while it waits
  and checks the store once for a new feed tip when the queue is empty. Live
  delivery and the existing latest query can replenish that queue; the reader
  can reveal a prepared row while slower sources from the same query finish.
  The collection animates that single insertion at the top when motion is
  allowed, preserving its reading anchor away from the top.
  A single status line ends when the first eligible batch is shown. Any
  other eligible posts stay queued for the counter or the next pull. The short
  action does not move feed cursors or commit a live rebase. A longer pull
  draws the logo progressively before arming the full latest refresh. Once
  the logo is half drawn, a hint fades in below it with the pull distance.
  During the refresh, a single shimmering line in that space displays the
  active `HomeFeedRefreshJob` step from `JobState`. The job reports the store
  read, real source progress, the ingester flush and the feed update as those
  steps run. Both loaders reuse the space left by the scroll view's elastic
  pull, filling only the part that closes as the scroll view settles. The
  status never inserts a collection row or resizes its viewport. While either
  status is visible, a new drag can scroll through posts but cannot stretch
  the top farther or arm another pull. When the status disappears, the scroll
  view releases that drag's limit, including after an empty refresh. Release uses
  the current distance, so moving back under both
  thresholds cancels the action. The distance also drives tactile feedback on
  supported devices. Each stage has an increasing intensity and one tick per
  gesture.
  Releasing, cancelling or leaving the active feed stops continuous feedback.
- Like, repost and reply counts, and whether the selected key liked, reposted
  or answered, come from the event store (`EventEngagementReader`) on Home
  cards and thread cards; video tiles and notifications read reactions there
  too. A repost counts for the note its first `e` tag names, a like (a NIP-25
  reaction of `+` or a heart) for the note its last `e` tag names, a reply
  for the note it answers directly: a note by NIP-10, a NIP-22 comment by its
  parent `e` tag. Older reactions are backfilled from each stored key's own
  active configured relays. Each account/relay pair pages independently and
  commits verified events and its checkpoint together. A relay failure keeps
  that source pending, even if another relay answered. An empty EOSE completes
  a source; a full page that cannot move past a timestamp stays pending after
  a bounded larger retry. Wipe Local Data clears these checkpoints with the
  event store. A card reads again asynchronously when a matching event is added.
- The main thread reads the event store through its own read-only
  connection; every other thread reads through the pool. A synchronous read
  on the main thread is limited to indexed cache lookups. Feed pages decode on
  a background executor, including local initial pages, older pages, and the
  stored part of a Crew gap fill. The controller checks the active generation
  before applying a page or moving its cursor.
- The app's own events reach the store only once a relay accepted them
  (`NostrData.storeAcceptedEvent`). A repost or reaction shows before any
  relay answers, but if every relay refuses it, nothing of it stays in the
  store.
- Every other read of stored notes and reposts asks the event store: note
  lookups (quotes, a repost's original, whether a repost's note is already on
  the device), a thread's focused note and reply summaries, the key's own notes
  for notifications, the replies and mentions notifications list (notes and
  comments tagged with the key), recent notes for profile search, hashtag
  suggestions (read from the store's tag index) and the keys protected from
  profile cache pruning. Reads that need only ids, keys or tags
  (`recentEventSummariesNow`, `recentTagValuesNow`, `hasEvent`) never
  decode the stored events.
- Hashtags (`t` tags) are stored lowercased and matched without case. A
  hashtag scope (My Verse, the hashtag feed) selects a note by its `t` tags or
  by a whole tag written in its text (`NIP24.hashtagNames`), never by a
  substring: `#ai` does not select "again".
- Written hashtags use letters and digits of any script (`#café`), the same for
  links and published `t` tags. A `&` with letters or digits on both sides
  joins one tag (`#B&W`, `$btc&eth`); a trailing or standalone `&` ends it. Text
  inside a web address is never a hashtag. A local derived index includes text hashtags in cached feed pages without
  adding tags to signed events. Relay hashtag requests still use signed `t`
  tags because those are what standard Nostr relay filters can select.
- The event store keeps other people's events for 30 days
  (`NostrEventStore.retention`). Pruning runs at most once a day when the app
  becomes active, never removes events by a stored key, gift wraps whose `p`
  tag is a stored key (they are signed by throwaway keys, so the author rule
  cannot keep them), replaceable or addressable events (only their newest
  version is kept anyway), or deletion records.
- Every relay socket is opened with `URLRequest.nostrRelayWebSocket`, which
  turns off permessage-deflate. URLSession's compression fails on the
  second compressed frame from common relays (strfry), so a socket that kept it
  delivered one live event and then failed and reconnected in a loop: the
  new-posts counter showed one post and the feed stopped receiving any.
- A live event that was already ingested this session (from another relay or
  an earlier page) is never counted as a new post again; it is already cached
  or shown.
- A kind `3` timestamps a complete contact-list version. Follow relationships
  appear under Followers in the profile. Activity requests likes, zaps, replies
  and mentions, and foreground banners accept those same kinds. A like or zap on
  the key's profile is named as such and opens the person who sent it, not a
  post. A reaction is on the profile when its `k` tag is `0` or, without a `k`,
  its `a` tag is a kind `0` address; a zap is when it names no event and no
  other address. Either is too when its `e` tag names the stored kind `0`.
  Activity's Given list is what the key itself liked and zapped. It never
  reaches the other filters, banners or the live subscription. Each page merges
  the device with every active relay of the key (`authors` for kind `7`, `#P`
  for kind `9735`), and a sent zap is listed only after its receipt passes the
  same validation as a received one.
  Existing follow observations remain in the local schema for profile ranking
  and retention.
- A latest refresh shows eligible new rows already on the device first. Storage
  batches add verified rows to the active scope while requests are still running.
  The pull indicator ends when the first new rows are shown or the configured
  relays have settled. The refresh still folds in late rows and the live handoff.
  If a source remains unanswered, the current reading window and older cursor
  stay in place. Leaving the scope cancels that pull's latest
  requests without affecting the live feed. Incomplete coverage keeps the
  pending posts when the refresh cannot commit a page.
- A relay's retry budget refills only after its connection has carried traffic
  (a received frame or an answered ping). A socket that opens and then fails on
  the first frame does not refill it, so a relay that cannot be used runs out
  of retries instead of cycling connect, open and fail forever. The device's
  network coming back (`NetworkPathMonitor`) is the exception: relays that are
  not connected get their retries back and connect at once
  (`NostrData.networkPathDidReturn`), so a relay that gave up during a long
  time offline is not left disconnected.
- While the device has no network, a strip at the top of the app says "No
  Internet Connection" (`ConnectivityNoticeBar`); when the network returns it
  says "Back Online" for two seconds and goes away. It takes its own space,
  so it never covers a control, and VoiceOver announces each change. It is
  about the device's connection, not the app's own network switch. Stored
  posts, profiles and threads keep showing from the device while offline.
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
  loading placeholder in its collection. The active and adjacent pages draw
  under the same bars. The incoming collection remains mounted on commit and
  takes over paging, pull-to-refresh and the active relay scope.
- The navigation bar shows the open section with a native menu: it picks
  Global, Crew or My Verse, and its Feed Settings item opens one native sheet
  (on My Verse when that is the open section, on Crew otherwise). A sideways
  swipe over the feed moves between sections too. Crew reach is stored per account: Following, or Circle of Trust.
  Circle of Trust reads the kind `3` of the accounts the selected account
  follows (in author batches, cached completely, refreshed after six hours)
  and adds the people at least two of them follow, ranked by how many follow
  them, ties by key, at most 150. The cap drops the least-shared accounts,
  never an arbitrary slice of the graph, and the selected account's own
  follows are never truncated; a graph further out is not walked.
  Follow state and follow controls read
  only the selected account's own kind `3`; a broader circle never marks an
  account as followed. Home, Profile and Search read that one list (or the
  viewed profile's), never every cached list. Lists read only to walk the graph
  keep the complete protocol value (keys and tags) but do not materialize a
  profile row for every account they follow.

- Feed Settings pushes **Trusted Accounts** from the active key’s saved
  ranking inside its own navigation stack, which it owns as its own
  presentation. The count and list omit blocked and moderated keys. Keep
  ranking order and shared-follow counts. Rows reuse the profile Following
  list: visible and next-page profiles are hydrated like Following, but no
  graph scan starts. Pop to the root of Feed Settings on account change.

### Circle of Trust calculation

- Every unique direct follow contributes at most one vote per candidate.
  Process up to 80 authors per batch, with up to six concurrent kind-3
  queries. Combine votes across every batch before taking the top 150.
  Exclude the owner and all direct follows from candidates.
- `CrewGraphCoordinator` owns one active job. Returning to Home or closing
  Feed Settings leaves it running. A change of account, direct membership
  or routing invalidates the job. Never show a different account’s result.
- `CrewGraphStore` saves each owner's ordered keys and vote counts, calculation
  time, membership digest, source versions, freshness and pending coverage.
  Read a matching result on launch. A confirmed empty follow list clears the
  result. An unknown follow list must not erase it.
- Save the next refresh, retry and backoff interval with each account’s result.
  On account switch, relaunch, foreground or reconnect, use the earlier saved
  deadline. Before then, restore the circle without scanning lists, contacting
  graph relays or showing checking progress. Validate older snapshots without
  deadlines once. A membership change invalidates the schedule with the ranking.
- Each completed list expires six hours after its check. Pending lists have a
  separate retry deadline, starting at one minute and doubling to at most one
  hour. A regular refresh skips pending lists until their retry is due. Save
  the retry even if the first pass yields no usable lists. Full success clears
  the backoff. Offline time counts toward both deadlines.
- A list is confirmed when every relay in its plan answered and the author's
  relays are known. The newest list received from the relays that did answer
  is stored and ranked at once, without being marked checked, so the source
  stays pending until it is confirmed; a newer version found then replaces it.
  A slow relay never discards a list that arrived. Settings shows these as
  "Lists read" and "N follow lists not confirmed yet".
- When membership, coverage and source versions are unchanged, reuse the ranking
  and its calculation time. Committed changes to active sources trigger one
  coalesced validation that reads stored lists only: it contacts no relay,
  counts as no retry and shows no progress.
- Progress counts lists, not batches: a fresh list counts as checked at once,
  and a requested list counts when every relay planned for it has answered or
  failed. Requests stay batched. A pass is a `CrewGraphRefreshJob`; Settings
  shows its `JobState` (step, lists read, relays not answering) and nothing
  that its events did not report. **Recalculate Now** bypasses both deadlines and requests every
  direct follow's list even if fresh, then ranks once after the pass.
  After a refused query, timeout or connection failure, Crew defers requests
  of the same kind to that URL for one minute. Deferred sources stay pending
  for the next pass. A recovered network clears these pauses. Latest Crew
  outbox reads use the same rule with a separate cooldown for posts.
  Advance **Last calculated** only when saving a new calculation.
- Preserve usable lists on incomplete reads. Retry outstanding work with
  backoff and show incomplete coverage. Keep the previous ranking on a failed
  manual pass. Never publish derived accounts as follows or reset the feed
  for progress, a timestamp change or a ranking with the same author set.
- Fewer stored lists than the saved ranking used keeps that ranking only
  while no surviving source changed; a manual pass that refreshed any list
  always ranks again, so the circle cannot freeze.

### Circle of Trust and relay privacy

Crew can automatically query discovery relays for authors’ published relay
lists (NIP-65) and contact their write relays to fetch follow lists (kind 3)
for Circle of Trust and posts for the feed. These requests can reach relays
outside the active account’s configured set. Each contacted relay can see the
device’s IP address and the public keys requested from it.

The account’s [External Relay Reads](signing-authorization.md#external-relay-read-privacy)
setting does not change these Crew requests or require authentication for
them. Using a relay for Crew does not add it to the account’s configured
relays. For example, if a Crew post quotes an event that requires a lookup
on that same external relay, the quote still requires authentication when
protection is enabled.

## Pagination

- Advancing a cursor must not create gaps across relays with different latency.
- Deduplication is by stable event identity and does not change cursor coverage.
- A relay that holds few of the requested posts answers with much older ones.
  When an older page finishes, rows streamed from below its oldest row are
  withdrawn and return with the page that covers them. They never become the
  tail or the cursor that the next page starts from.
- An older page that finishes adds to the rows already waiting to be shown. It
  never replaces them: the first page can finish during the same request.
- Older pages that add no visible rows may advance automatically only with a
  strictly earlier cursor and within the current load's boundary budget. At
  the budget limit, the footer lets the reader continue. A request that
  stalls or returns no usable cursor lets the reader retry at the same place.
  The near-end callback cannot restart a paused load, and the skeleton is
  shown only during an active request. Losing network or configured relay
  availability does not mark the feed as exhausted.
- Cached rows may be shown immediately, but cache display and network completion
  are separate states.
- Refreshing or inserting events must preserve the visible reading position.
  Hard-coded offsets, delayed corrections and repeated layout settling are not
  accepted substitutes for an explicit anchor.
  A visible post whose attachment resolves grows below its text. Height
  changes in rows entirely above the reading point compensate the offset,
  as does collapsing a post past the point the reader was viewing.
- Home remembers the first visible post and its offset in each section for
  five minutes after leaving it. The live list and the swipe preview reopen
  at that position. A new account, an expired position, or a missing post
  opens at the first row.
  A change to the same account’s Crew membership updates the relay filter
  while retaining eligible posts beyond the first page. Keep the first
  surviving visible post at the same viewport offset, even when a removed
  author wrote the former top post. Discard pending counts and pagination
  buffers from the old query.
- When Crew gains authors while that window is kept, fill the added authors’
  posts from now down to the oldest visible row (stored posts, then relay
  pages until a relay reports the floor or exhaustion). If the fill stops
  early, drop rows older than the covered range so the older cursor restarts
  there instead of skipping the gap. Only the floor or relays reporting
  exhaustion complete a fill: an empty page that did not reach the end (a
  timeout, no network) or a page without a cursor stops it. A fill that
  returned nothing covers no range, so it drops no row and keeps the gap
  recorded for the next Crew update.

## Outbox coverage

- NIP-65 discovery completes per author. An author is discovered when any
  discovery relay returned their relay list, or when at least one discovery
  relay completed its query (no list then means none is published). Without
  either the author stays unresolved, is not marked fresh and is retried after
  a short interval, never on every page.
- A cold outbox page (no stored routes) waits for one discovery chunk only;
  the remaining authors are discovered in the background while configured
  relays still serve every author.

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
- Follow and unfollow changes are queued per account and published together
  (`NIP02FollowListCoordinator.mutate`): a change made while another is
  publishing joins the next publish instead of failing. Each publish is a
  three-way merge. The queued changes are deltas on the list the device knew
  when they were made, applied to the newest list the relays return now
  (`NIP02.followList(preserving:applying:)`): a key the person changed takes
  the change, every other key keeps the newest version whichever app wrote
  it, and a key changed twice before publishing keeps the last change.
- Before each publish, every active relay is asked for the account's kind `3`
  (`FollowListReadDecision`). When all answer, the changes build on the newest
  list. When only some answer, a relay that did not may hold a newer list
  from another app, so each change the person has not confirmed is returned
  for confirmation (`Follow Anyway?`, with how many relays did not answer);
  only confirmed changes build on the newest list the others returned. When
  none answer, nothing is published.
- Persisting a display subset must not destroy the complete protocol value.

## Contact profile metadata

- Following and follower screens are keyed by the complete persisted public-key
  lists. A bounded `RUserProfile` relationship is a presentation cache, not the
  source of membership.
- A profile the event store holds (its newest kind `0`) is shown without the
  network: profile hydration and a lookup of one key read the store first
  (`NostrData.loadStoredProfiles`) and ask the relays only for keys it does
  not hold. Opening a profile, searching for a key, and the explicit refresh
  of the keys stored on this device still ask the relays for a newer version
  after showing the stored one (`ProfileLookupFreshness`). A stored kind `0`
  is written to the profile cache only when it is newer or different
  (`RUserProfile.apply`).
- Missing kind `0` metadata is hydrated for the visible page and the next one
  (prefetched so names are ready when rows scroll in), in serial bounded
  batches. Increasing the visible page may schedule more batches, but
  a batch or connection limit must never become a total identity limit.
- Rows keep public-key identity while metadata arrives so names and avatars can
  update without dropping contacts or changing navigation targets.
- A profile header adds its banner strip only after the image is decoded.
  While the address is pending or unavailable, the details use the ordinary
  header layout. A single pull refreshes profile metadata and contacts, retries
  the avatar and banner, and merges missing posts within the loaded range from
  the store and current relay page. Older pagination keeps its own cursor.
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
  write relays, a bounded number per batch, only when the screen's External
  Relay Reads permission allows it. The ten-minute interval per key still
  applies, so a key with no published profile is not asked in a loop; a key
  asked without its own relays is due again once a request may reach them.
- A profile name is free text. `String.isValidName()` only rejects empty, blank
  and invisible-only names, so "Leo Wandersleb" or "Jack 🌱" are shown as
  written. `String.isValidUsername()` is the stricter rule for the handle typed
  in the profile editor and is never used to judge a published name.
- Until the first complete scan, the UI shows known followers as "N+". Partial
  writes persist only newly discovered keys, in throttled batches. Only full
  exhaustion establishes the full-scan timestamp and reconciles removed
  followers. Incomplete scans retain prior counts and refresh timestamps.

## Required regression scenarios

- The active Home collection drives the native tab bar's scroll behavior.
  The collection registers with its screen and the selected tab's bottom
  edge. An inert swipe preview does not register. While Home's toolbar is
  visible, the pager draws a single stationary top fade over the live list and
  the incoming page. The collections leave their own top edge effect off.
- The incoming section clears its blur as it reaches the viewport. A commit
  keeps the same collection, viewport size and reading position. A canceled
  swipe returns the adjacent page offscreen on the side it entered from.

- Partial deletion acknowledgements leave only outstanding relays in the
  queue, including newly acknowledged publication destinations. A signed
  deletion by the original author prevents an embedded repost from showing it.
- Unliking an already confirmed like (`kind 7`) requests NIP-09 deletion of the
  confirmed reaction event(s) using the shared deletion queue and ignores
  taps while a like is still unconfirmed.
- A relay that opens its socket and fails before delivering a frame exhausts
  its retries; opening alone never refills the budget.
- A profile's follower scan reports the accounts that follow it without
  producing an Activity row or a foreground notification.
- A slow relay responds after a fast relay without losing intermediate events.
- A profile whose NIP-65 list names a write-only relay still pages down to its
  older reposts; when none of its relays answers, the reader can retry.
- Choosing Reposts on a profile shows a repost that lies below hundreds of
  notes on its first page, without paging through the notes.
- More relay URLs than the concurrency limit still cover every author.
- Crew reach uses an inline single-selection picker. The status rows and
  Recalculate Now button stay in order during a refresh. A pending snapshot
  read must not show “Never”. Closing settings leaves the scan running.
- Circle of Trust keeps every direct follow, counts each source once per
  account, admits only accounts at least two sources follow, and caps them by
  shared follows, not by discovery order.
- A slower relay with the newest replaceable event wins.
- A completed empty refresh becomes `upToDate` and leaves visible posts stable.
- Rapid Home section changes keep at most one initial page request active and
  coalesce pending work to the final selected scope.
- Returning to a visited Home section restores its bounded presentation state
  and recent reading position;
  an adjacent swipe preview never opens a live subscription and asks the relays
  for a section's first page only when fewer than three rows are saved.
- Kind, tags and thread identity survive network -> persistence -> reconstruction.
- More contacts than one metadata batch still remain reachable and hydrate in
  subsequent visible pages without truncation.
