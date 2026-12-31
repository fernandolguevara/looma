# Architecture

`a` is an iOS Nostr client. Protocol correctness belongs below SwiftUI: views
render typed application state and never decide which relay event wins, whether
a subscription is complete, or what a raw Nostr tag means.

## Data flow

```text
Relays
  -> signature / protocol validation
  -> relay completion and replaceable-event selection
  -> typed domain models
  -> SwiftData persistence
  -> screen controllers
  -> SwiftUI views
```

Each layer may make its own presentation decisions, but it must preserve the
identity, kind, tags and ordering guarantees established by lower layers.

## State ownership

| State | Owner | Consumers |
| --- | --- | --- |
| Relay subscriptions, EOSE and cursors | `NostrData` and relay query helpers | Feed/profile/thread loaders |
| Signed events kept on the device: one copy per id, verified, newest replaceable and addressable version, NIP-09 deletions applied, single-letter tags indexed, other people's events kept 30 days, gift wraps to the device's keys kept | `NostrEventStore` (SQLite through GRDB), filled by `RelayEventIngester` from every shared relay connection, the direct-message inbox and lookups | Quote, reply-parent and repost lookups; thread replies and focused events; feeds and profiles; opening stored gift wraps |
| Relay WebSockets: creation, callbacks and lifetime | `RelayTransport` (one `URLSession`; one `RelaySocket` per caller) | `NostrRelay`, one-shot queries, publishing, messaging |
| Shared runs of app work: one run per key, cancellation when the last caller leaves, progress state built from reported events | `JobRunner`, `JobState`; `EventReferenceLookupJob`, `CrewGraphRefreshJob`, `HomeFeedBootstrapJob`, `HomeFeedRefreshJob` | Quote, reply-parent and repost cards; Circle of Trust status in Feed Settings; initial feed/profile bootstrap and Home refresh status |
| Published relay lists and contact lists | Published-list policies | Feed scope, follow UI, outbox planning |
| Event kind, tags and thread references | Read/write domain models | Persistence and rendering |
| Feed loading and refresh state | `HomeFeedController` | `HomeView` and feed collection view |
| Home section (Global, Crew, My Verse) and the swipe between them | `HomeView` owns the selection and `FeedSectionPager` moves section-keyed pages. Each page keeps the same collection, safe-area mask and row geometry as it moves. A swipe mounts at most one adjacent section from its cached presentation. Its collection stays mounted when the selection commits and takes over the scroll view registration, loading and relay scope. The stationary toolbar draws over both pages. `HomeFeedController` caches each section's posts and five-minute reading position. `HomeFeedListIdentity` keeps the current account's Crew list stable when its authors change. | Section selector, feed |
| Hashtag feeds | The visible hashtag route owns its relay subscription and uses the same event hydration and account permissions as Home. Only Home owns its live backlog. | Hashtag feed, My Verse |
| Per-account Crew reach (Following or Circle of Trust) | `CrewReachPreferences` stores the choice per account. `CrewGraphCoordinator` owns the active refresh and coalesces committed source changes into one silent, local validation. `CrewGraphStore` checks every direct follow in batches and saves each account’s ranking, next refresh and retry deadlines in `RCrewSnapshot`. Switching accounts restores the saved schedule. `CircleOfTrustPolicy` adds at most 150 accounts with at least two shared follows. Direct follows are never capped | Feed Settings and Crew scope |
| Navigation and presentation | The nearest parent coordinator/presenter | SwiftUI descendants |
| What happens when an action needs to sign without a private key | `KeyManager.requestSigningKey` (read-only identity: passing message; no identity: key sheet) | Every action that signs |
| Whether an account action requires Face ID, Touch ID or device passcode | `KeyManager` + `SigningActionPolicyStore`, keyed by the selected public key; `SigningAction` is the complete user-facing registry | Settings > Advanced, signing call sites, Messages and Relay Manager |
| Whether an event reference or a profile may contact a relay outside the selected account's configured relays | `KeyManager` + `RelayReadPrivacyPolicyStore` own the per-account preference (read-only accounts included); `RelayReadPlan` classifies configured and external URLs before lookup, and every lookup passes `allowsExternalRelayReads` explicitly | Settings > Advanced, event previews, polls, thread navigation, report evidence, profile pages and missing-profile hydration |
| Parsed event embeds | `EventContentParser` | Event renderers |
| Article drafts and private relay sync | `ArticleComposerModel` owns the account workspace. `ArticleDraftDisk` persists local drafts and `ArticleDraftSync` handles NIP-37 and private relay discovery. | New Post → Article, Relay Manager → Private Storage |
| Search video notes, cursors and session like counts | `VideoFeedController` per source, kept by `VideoFeedStore` | Search grid and reel |
| Full-text search over the posts stored on the device | `PostSearchIndex` (an FTS5 index in `NostrEventStore`, written with each event and cleared by a delete trigger) and `PostSearchText`, which prepares both stored and typed text. `PostSearchController` owns one screen's query and pages | Search → Posts |
| Typed people search: ranking, relay (NIP-50) and NIP-05 lookups | `ProfileSearchController` (`.search` and `.completion` options) | Search, the share sheet, composer @mentions, watcher people |
| Hashtag completion while typing `#` | `HashtagCompletion` (hashtags of the newest stored notes, from the event store's tag index; then Welcome's starter topics) | Composer, watcher filters |

Views must not own a competing copy of these values or infer missing protocol
state from timing, visible rows or cached UI state.

## Messages list

`MessagesView` filters the stored conversations with `ConversationFilter`: All,
Following, Others (peers the account does not follow) and Archived. Archived
chats appear only under Archived, also after a new message.
`ArchivedConversationStore` keeps the archive per account in `UserDefaults`; it
is local to the device and is not published. Nothing deletes messages.

## Relay health

`RelayHealthStore` keeps, on this device only, what Relay Manager shows about
each saved relay: the last check, the last publication answer, finished checks
per day and recent failures (7 days, 200 entries, repeats grouped). Checks run
only while Relay Manager or a relay's detail is on screen, for connected relays:
one small REQ, three at a time. An empty answer is a success; a cancelled check,
or one without a network path, records nothing. A relay that refuses reads is
`Write only`; only a real publication tells whether it takes posts. Settings →
Diagnostics lists the same failures.

`RelayRiskNotice` appears above the app only when a write relay is failing and
fewer than two are left to post to. A publication that is not accepted checks the
write relays then. It offers to swap a failing relay for an official
recommendation that answers, subject to external relay read privacy. The swap
is local, requires confirmation and uses the account's Relay Changes policy.
The previous relay keeps its read and DM inbox roles. The health log stores
no events, messages or keys.

## Contracts

- [Event content and kinds](docs/architecture/event-content.md)
- [Feeds, relays and replaceable events](docs/architecture/feed-relays.md)
- [Thread navigation and protocols](docs/implementation-plans/threaded-comments.md)
- [Search video grid and reels](docs/implementation-plans/search-video-grid.md)
- [Release process](docs/releasing.md)
- [Moderation operations](docs/moderation-operations.md)
- [Signing authorization](docs/architecture/signing-authorization.md)

Proposed, stages 1 (transports) and 2 (jobs) in progress: [Intents, jobs, protocol modules and transports](docs/implementation-plans/local-relay.md).

Architectural decisions that need historical rationale belong in
`docs/architecture/decisions/`:

- [0001. Event store engine: SQLite through GRDB](docs/architecture/decisions/0001-event-store-engine.md)

Tests remain the executable form of every important invariant.
