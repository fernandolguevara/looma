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
| Home section (Global, Crew, My Verse) and the swipe between them | `HomeView` (`textNotesFilter`); the native principal toolbar item is the sole title, while `FeedSectionPager` moves and blurs the selected live feed directly—never a raster screenshot—and creates only one inert adjacent page during a gesture; both collections draw under the bars like the Home feed always has, so the adjacent page's rows sit exactly where the live feed shows them after the commit, and each page keeps one steady opaque mask for the whole swipe while the depth is a background-colored shade drawn over the pages (an effect that starts or ends mid-swipe moves the hosted list into or out of its own layer, where it loses the bars' safe area and its layout moves the scroll position); the pan counts from where it begins, not from the touch, so the feed does not jump by the recognition distance; a commit applies the new scope in the same update that removes the preview, and the live collection starts at the first row on a section or account change. `HomeFeedListIdentity` keeps the current account’s Crew list stable when the authors change. Each adjacent section is prepared once with the first page it opens with (saved rows, plus one relay latest page only below three saved rows), its rows reuse locally persisted supplements, and only a section with no rows yet gets a loading preview; `HomeFeedController` retains bounded presentation state per scope and coalesces network bootstrap work; only the committed scope owns Home’s live subscription and metadata relay refresh; a hashtag feed on screen adds its own live subscription for its tag | Section selector, feed |
| Per-account Crew reach (Following or Circle of Trust) | `CrewReachPreferences` stores the choice per account. `CrewGraphCoordinator` owns the active refresh and coalesces committed source changes into one silent, local validation. `CrewGraphStore` checks every direct follow in batches and saves each account’s ranking, next refresh and retry deadlines in `RCrewSnapshot`. Switching accounts restores the saved schedule. `CircleOfTrustPolicy` adds at most 150 accounts with at least two shared follows. Direct follows are never capped | Feed Settings and Crew scope |
| Navigation and presentation | The nearest parent coordinator/presenter | SwiftUI descendants |
| What happens when an action needs to sign without a private key | `KeyManager.requestSigningKey` (read-only identity: passing message; no identity: key sheet) | Every action that signs |
| Whether an account action requires Face ID, Touch ID or device passcode | `KeyManager` + `SigningActionPolicyStore`, keyed by the selected public key; `SigningAction` is the complete user-facing registry | Settings > Advanced, signing call sites, Messages and Relay Manager |
| Whether an event reference or a profile may contact a relay outside the selected account's configured relays | `KeyManager` + `RelayReadPrivacyPolicyStore` own the per-account preference (read-only accounts included); `RelayReadPlan` classifies configured and external URLs before lookup, and every lookup passes `allowsExternalRelayReads` explicitly | Settings > Advanced, event previews, polls, thread navigation, report evidence, profile pages and missing-profile hydration |
| Parsed event embeds | `EventContentParser` | Event renderers |
| Search video notes, cursors and session like counts | `VideoFeedController` per source, kept by `VideoFeedStore` | Search grid and reel |
| Typed people search: ranking, relay (NIP-50) and NIP-05 lookups | `ProfileSearchController` (`.search` and `.completion` options) | Search, the share sheet, composer @mentions, watcher people |
| Hashtag completion while typing `#` | `HashtagCompletion` (hashtags of the newest stored notes, from the event store's tag index; then Welcome's starter topics) | Composer, watcher filters |

Views must not own a competing copy of these values or infer missing protocol
state from timing, visible rows or cached UI state.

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
