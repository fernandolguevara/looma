# Local relay and transports

Status: proposal. Nothing here is implemented yet; the current contracts
(`ARCHITECTURE.md` and `docs/architecture/`) still describe how the app works.

## Goal

The app should feel instant and keep working offline, and its architecture
should be able to grow beyond Nostr over WebSockets. The UI talks to one
**local relay** inside the app. The local relay answers at once from the
device and mixes in what remote sources return, and everything remote is saved
on the device before the UI sees it.

## How it works today

```mermaid
flowchart TB
  UI["SwiftUI views and controllers"]
  SD[("SwiftData cache:<br/>RTextNote, RContactList,<br/>RUserProfile, …<br/>(derived models, not signed events)")]
  Pool["NostrRelay<br/>live pool"]
  OneShot["NostrOneShotQuery<br/>one-shot reads"]
  Publish["Event.swift<br/>publishing"]
  DM["Messaging.swift<br/>direct messages"]
  HTTP["OwnedIdentityEventStore<br/>HTTP JSON (identity events)"]
  WSS(("Internet relays"))
  API(("a.logicomnipresence.com"))

  UI --> SD
  UI --> Pool & OneShot & Publish & DM
  Pool --> SD
  Pool & OneShot & Publish & DM --> WSS
  UI --> HTTP --> API
```

- The device keeps derived models, not the signed events. Anything not modelled
  is lost: until recently a cached note dropped its `e` tags, so a reply could
  not find its parent's author.
- Five places open their own WebSockets and speak NIP-01 directly. Connections
  are not shared, and each has its own timeouts and completion rules.
- Some screens wait for the network for data the device has already seen
  (a quoted note is looked up again after it was shown once).

## Target

```mermaid
flowchart TB
  UI["UI"]
  LR["Local relay<br/>NIP-01: REQ · EVENT · CLOSE · EOSE · OK"]
  Store[("Event store<br/>signed events, every tag")]
  Models["Derived models<br/>(feeds, profiles, counts)"]
  Router["Source router<br/>External Relay Reads, outbox, limits"]
  WS["WebSocket adapter<br/>internet relays · v1"]
  H["HTTP adapter<br/>identity store · v1"]
  LAN["LAN WebSocket<br/>later"]
  BLE["Bluetooth / Wi-Fi Direct<br/>later"]

  UI -- "subscribe / publish" --> LR
  LR -- "1 · local answer" --> Store
  Store -- "observed changes" --> LR
  LR -- "2 · ask remote" --> Router
  Router --> WS & H
  Router -.-> LAN & BLE
  WS & H -- "3 · verified events" --> Store
  Store --> Models
```

### The subscription flow

1. The UI opens a subscription (`REQ` with filters) on the local relay. It
   never talks to the network.
2. The local relay answers from the event store at once and marks the end of
   the local answer.
3. In parallel it asks the remote sources through the router, which applies
   the existing rules: External Relay Reads, author outbox routing, connection
   limits and timeouts.
4. Remote events are verified and written to the store first. The local relay
   never forwards a remote event to the UI directly: the subscription observes
   the store and emits what changed. There is one source of truth and one path.
5. The store resolves the mix: one copy per id, the newest replaceable or
   addressable event per coordinate, kind 5 deletions applied.
6. Completion is reported per source: answered (`EOSE`), failed, or timed out.
   The UI can tell "does not exist" (every source answered without it) from
   "could not load" (a source failed or timed out). A timer is a watchdog,
   never a successful completion.

Publishing goes the same way: the event is stored locally first (so it shows at
once), then sent through the router, and each source's `OK` is recorded.

### Transport interface

One protocol-agnostic boundary, in the app's own types (event, filter, result),
not in NIP-01 JSON:

- `subscribe(filters) -> stream of (event | sourceCompletion)`, with
  backpressure so a relay sending thousands of events cannot flood the UI.
- `publish(event) -> per-source result`.
- `close(subscription)`.

Each protocol is an adapter behind it: NIP-01 over WebSocket and the HTTP
identity store first; LAN and Bluetooth later. A new protocol adds an adapter
without touching the UI or the models.

### What it enables

- Instant screens from disk; the network only adds what is new.
- No tag is lost again: the signed event is kept whole.
- Offline reading for free.
- Follow-list merging: with the versions of kind 3 kept, a follow change can be
  a three-way merge (last version seen, newest remote, our pending changes)
  instead of overwriting a list another app changed. A version that only lives
  on a relay that never answered still cannot be merged, so the confirmation
  stays.

## Event store options (open decision)

| | SwiftData | SQLite (GRDB) | nostrdb |
|---|---|---|---|
| New dependency | None | Swift package | C library with Swift bindings |
| NIP-01 filters by tag (`#e`, `#p`, `#t`) | Needs a tag model and joins; `#Predicate` struggles with "any of these values" | Indexed tag table and plain SQL | Built in |
| Control of indexes and queries | `#Index` (iOS 18+), limited query planning | Full | Built in, fixed |
| Write throughput in batches | Moderate | High (WAL, prepared statements) | Very high |
| Reads off the main thread | Yes, with care for model contexts | Yes, concurrent readers | Yes, zero-copy |
| Signature verification and replaceable selection | Ours to write | Ours to write | Built in |
| Observation for live subscriptions | `@Query` / model context notifications | `ValueObservation` | Subscriptions in the library |
| Risk | Performance at 100k+ events | More code of our own | External project, C interop, licence to verify |

Opinion: SwiftData is right for the derived models the UI already uses, and the
weakest of the three for a high-volume, tag-indexed event store. Decide with
numbers, not taste:

### Benchmark spike

Behind one `EventStore` protocol, implement SwiftData and GRDB (and nostrdb if
its licence fits) and measure on a device, with 100,000 real events:

- Batched insert of 1,000 events, including tag indexing.
- Latest 50 notes by 500 authors (`kinds: [1, 6]`, `authors`, `until`).
- Replies to one note (`#e`), mentions of one key (`#p`), a hashtag (`#t`).
- Newest kind 3 and kind 0 for 500 authors.
- Cold launch to first feed page from disk.
- Memory and on-disk size.

The fastest option that meets the budgets below with the least risk wins.

## Performance budgets

- First feed page from disk: under 100 ms after launch.
- Scrolling at 120 fps without drops; no store writes on the main thread.
- A quoted or answered note already on the device shows without any network
  request.
- Writes are batched; derived models are built on demand, not per event.
- Measured with Instruments and the signposts in `PerformanceDiagnostics.swift`
  at every stage, with performance tests guarding the budgets.

## Stages

Each stage ships on its own and keeps the app working.

1. **Transport interface.** Wrap the five WebSocket call sites and the HTTP
   identity store behind it. One shared pool. No behaviour change.
2. **Event store and local relay for notes.** Store signed notes, reposts and
   lookup-only events; feeds, threads and quotes read through the local relay.
   SwiftData note models become derived from the store.
3. **Profiles and lists.** Kind 0, kind 3, relay lists; follow changes merge
   against stored versions.
4. **Direct messages.**
5. **Retire the old cache paths** once nothing reads them.
6. **Later:** LAN WebSocket and Bluetooth / Wi-Fi Direct adapters.

## Open questions

- Event store engine (benchmark above).
- Retention: how many events, and for how long, before pruning old ones.
- Migration from the current SwiftData cache: rebuild from relays, or convert
  what can be converted.
- Whether the local relay is also reachable by other devices (LAN) and what it
  may expose: only public events, never session APIs.
