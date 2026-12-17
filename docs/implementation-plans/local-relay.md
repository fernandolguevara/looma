# Intents, jobs, protocol modules and transports

Status: proposal; stages 1 to 3 in progress. The current contracts
(`ARCHITECTURE.md` and `docs/architecture/`) still describe how the app works.

## Goals

- **Instant.** Every screen renders from the device first; the network only
  adds what is new.
- **Honest progress.** The UI shows what is actually happening ("reading 318
  of 412 follow lists, 2 relays slow"), never a bare spinner or a timeout
  dressed up as "not found".
- **Protocol-independent.** The UI never names a NIP. Nostr is the protocol
  today; another one later is another module, not a rewrite.
- **Ready for other devices.** Data that must cross devices is a signed event,
  and the core runs on actors with `Codable`, `Sendable` messages, so peer
  transports and live calls between a person's own devices can be added later
  without redesigning.

## Layers

```mermaid
flowchart TB
  UI["UI (SwiftUI)"]
  I["Intents<br/>Feed(.crew) · Thread(id) · Profile(key) · Follow(key) · Search(text)"]
  J["Job runner<br/>steps · local + remote · progress events"]
  S[("Event store<br/>signed events, every tag,<br/>indexes, counters, app state")]
  P["Protocol modules<br/>NIP-01 · 02 · 10 · 11 · 17 · 22 · 45 · 46 · 50 · 65 · 68 · 78 …"]
  R["Source router<br/>capabilities (NIP-11), outbox, External Relay Reads, limits"]
  T1["WebSocket · relays<br/>v1"]
  T2["HTTP · identity store<br/>v1"]
  T3["LAN WebSocket<br/>later"]
  T4["Bluetooth / Wi-Fi Direct<br/>later"]

  UI -- "asks for intents, observes job state" --> I --> J
  J -- "typed queries" --> S
  J -- "what to fetch" --> P --> R
  R --> T1 & T2
  R -.-> T3 & T4
  T1 & T2 -- "verified events" --> S
  S -- "observed changes" --> UI
```

### 1. Intents: the UI asks for a type, never a NIP

The UI says what it needs: `Feed(.crew)`, `Thread(id)`, `Profile(key)`,
`FollowList(owner)`, `Follow(key)`, `Search("…")`, `Conversation(peer)`.
An intent is a typed value with a stable identity. It knows nothing about
filters, kinds, tags or relays.

The same intent can be satisfied in different ways depending on what each
source supports, which is why the UI must not choose:

| Intent | Ways to satisfy it |
|---|---|
| Reply count | NIP-45 `COUNT` where supported; otherwise fetch `#e` replies (NIP-01) and count in the store |
| Search | NIP-50 on relays that support it, plus full-text search in the store |
| Direct messages | NIP-17; NIP-04 only for older conversations |
| Thread | NIP-10 for notes, NIP-22 for comments on other kinds |
| Follow list | NIP-02, routed with NIP-65 |
| Picture post | NIP-68 |

### 2. Jobs: every intent and action is a job

An intent becomes a job: a tree of steps, each with a local part and a remote
part. The Web of Trust that Crew needs is a good example:

```
WebOfTrust(owner)
├─ LoadOrFetch FollowList(owner)        local ✓ · remote 3 of 4 relays
└─ ForEach key in follows (412)
   └─ LoadOrFetch FollowList(key)       318 of 412 · 23 waiting for slow relays
```

`LoadOrFetch` is the basic step: read the store, decide from a freshness policy
whether the network is needed, ask the router, write what arrives to the store
and emit what changed.

A job:

- **Reports structured state** instead of `isResolving`: the running step,
  units done and total, and each source's outcome (answered, failed, timed
  out). The same event stream feeds the UI, logs and signposts, and tests.
- **Streams partial results.** The UI renders what the store already has and
  updates as steps write more.
- **Is shared.** Two screens that ask for the same job (same key) share one run.
- **Is cancelled and prioritised by structured concurrency.** Leaving a screen
  cancels its steps; visible work runs before background work.
- **Treats timers as watchdogs.** A step that times out ends incomplete, never
  complete. "Not found" means every source answered without it; anything else
  is "could not load", with a retry.
- **Can resume.** A long job (Web of Trust) keeps its progress and continues
  where it stopped. `CrewGraphStore` already does a version of this (pending
  authors, retry schedule, sources); it becomes the first job, not a special
  case.
- **Shows only real states.** Progress text comes from the event stream; it is
  never estimated or invented.

This is the same pattern agent frameworks use: a plan, steps that call tools,
status events while they run, and a final result. The interface only draws the
events; it does not know how each step works.

```swift
protocol Job: Sendable {
  associatedtype Output: Sendable & Codable
  var key: JobKey { get }                      // shared runs
  func run(_ context: JobContext) async throws -> Output
}

enum JobEvent: Sendable, Codable {
  case stepStarted(JobStep)
  case progress(JobStep, done: Int, total: Int)
  case source(JobStep, SourceID, SourceOutcome) // answered · failed · timedOut
  case partial(JobStep)                         // new data is in the store
  case finished(JobOutcome)                     // complete · incomplete · failed
}
```

A `JobRunner` actor runs jobs, shares them by key, and publishes each job's
state as an `@Observable` value for SwiftUI.

### 3. Event store: the device's copy of everything

The store keeps signed events whole, with every tag, verified before they are
written. It answers typed queries, not only relay filters, because the app
needs more than NIP-01 can express:

- counts and sums (likes, replies, reposts, zaps), kept as counters;
- joins (a note with its author's profile, the viewer's like, a reply's parent);
- app state (read, hidden, blocked, drafts, the publish queue);
- rankings and groupings (Circle of Trust, conversations, reading order);
- full-text search and stable pagination cursors.

It resolves the mix of sources: one copy per id, the newest replaceable or
addressable event per coordinate, kind 5 deletions applied. Remote data always
goes into the store first; the UI observes the store, so there is one source of
truth and one path. The SwiftData models the UI uses today become derived from
it, stage by stage.

### 4. Protocol modules: each NIP is a capability

A module knows how to encode, decode and validate its part of the protocol and
declares which intents it can serve. The router learns what each relay supports
(NIP-11) and picks modules and sources accordingly. Another protocol later is
another set of modules serving the same intents.

### 5. Source router and transports

The router applies the rules that exist today: author outbox routing (NIP-65),
External Relay Reads, connection limits, timeouts as watchdogs. Transports are
adapters behind one interface in the app's own types:

- `subscribe(request) -> stream of (event | sourceOutcome)`, with backpressure;
- `publish(event) -> per-source result`;
- `close(subscription)`.

v1: NIP-01 over WebSocket (internet relays) and the HTTP identity store. Later:
LAN WebSocket and Bluetooth / Wi-Fi Direct.

Stage 1 puts the adapters underneath, in `Transports.swift`:

- `RelayTransport` opens every relay WebSocket on one `URLSession`. A
  `RelaySocket` reports typed events (`opened`, `frame`, `receiveFailed`,
  `closed`, `failed`) on the caller's queue and pulls one frame at a time.
  Callers depend on the `RelayConnection` protocol, so tests drive them with a
  fake socket.
- `IdentityEventHTTPTransport` moves events to and from the identity store;
  `OwnedIdentityEventStore` keeps the queue, retries and validation.

Each caller still has its own socket. Sharing one socket per relay between
callers, and the `subscribe` / `publish` interface above, come with the source
router: they need per-relay subscription limits and AUTH per connection.

## Across devices

Two different needs, solved differently.

### Data that persists across devices: events, not actors

- Public data (posts, profile, follows, reactions) already follows the key: it
  is signed events on relays.
- Private app data (read markers, drafts, settings, a long job's progress) is a
  NIP-78 app-data event (kind 30078), encrypted to the owner with NIP-44. It
  travels through the same relays, nobody else can read it, and the store keeps
  it like any event.
- State that two devices can change at once carries a CRDT payload inside that
  event (for example an add/remove set with timestamps for read markers), so
  each device merges instead of overwriting.
- The follow list (kind 3) is a whole-list replaceable event that other apps
  also write, so a CRDT inside it is not possible. It is merged three ways
  instead: the last version seen, the newest remote version, and our pending
  changes. A version that only lives on a relay that never answered still
  cannot be merged, so the confirmation stays.
- The same events can later move directly between devices over a LAN or
  Bluetooth adapter: same events, another transport, and other Nostr apps can
  take part.

### Live interaction between a person's own devices

- Use the protocol where a standard exists: remote signing is NIP-46.
- For what is only ours (one device handing a running job to another), Swift's
  `distributed actor` language feature fits, with our own
  `DistributedActorSystem` over our transports. Apple's
  `swift-distributed-actors` package is a server-side cluster runtime in beta
  and is not needed for this.
- Only public or encrypted events, and calls we define, cross devices. Session
  APIs and keys never do.

### What is ready from the start

- Anything that must cross devices is a signed event, never state kept only in
  SwiftData.
- `JobRunner` and the store are actors whose inputs and outputs are `Codable`
  and `Sendable`, with stable identities (`JobKey`, event ids): what a
  `distributed actor` requires.
- The transport interface can address a peer, not only a relay.

## Event store engine (decided: SQLite through GRDB)

The benchmark below ran on 2026-12-16 (`aTests/EventStoreBenchmarkTests.swift`,
opt-in): 100,000 generated events from 2,000 authors with 312,000 indexed
tags, Debug build on the simulator, both engines returning identical answers.
SQLite through GRDB answered tag queries (`#e`, `#p`, `#t`) about 15 times
faster than SwiftData, newest replaceable events 6 to 16 times faster, the
feed page 2.4 times faster, and used less disk (135 MB against 161 MB). Load
times were dominated by Debug-build Swift code in both engines. Numbers on an
iPhone will be slower; the ratios are what decided.

The original comparison, before measuring:

| | SwiftData | SQLite (GRDB) | nostrdb |
|---|---|---|---|
| New dependency | None | Swift package over the system SQLite | C library with Swift bindings |
| Typed queries (joins, counts, FTS) | Limited by `#Predicate` | Full SQL, FTS5 | Built around relay filters; the rest is ours |
| Tag queries (`#e`, `#p`, `#t`) | Tag model and joins; "any of these values" is awkward | Indexed tag table | Built in |
| Control of indexes | `#Index` (iOS 18+) | Full | Fixed |
| Batched writes | Moderate | High (WAL, prepared statements) | Very high |
| Reads off the main thread | Yes, with care for contexts | Yes, concurrent readers | Yes, zero-copy |
| Signature checks, replaceable selection | Ours | Ours | Built in |
| Observation for live queries | Model context notifications | `ValueObservation` | Library subscriptions |
| Risk | Performance at 100k+ events | More of our own code | External project, C interop, licence to verify |

Opinion: SwiftData stays right for derived models, and is the weakest of the
three for the event store. SQLite through GRDB is the likely fit, because the
store must answer typed queries, not only filters. Considered and left out:

- **redb** (embedded key-value store in Rust): no bindings for other languages,
  so it would add a Rust toolchain and an FFI layer to every build, and every
  index for filters and typed queries would be ours; its own benchmarks trail
  LMDB on reads, which is most of what a feed does.

### Benchmark spike

Behind one `EventStore` protocol, implement SwiftData and GRDB (and nostrdb if
its licence fits) and measure on a device with 100,000 real events:

- batched insert of 1,000 events with tag indexing;
- latest 50 notes from 500 authors;
- replies to a note (`#e`), mentions of a key (`#p`), a hashtag (`#t`);
- a note with its author, counters and the viewer's reaction;
- newest kind 0 and kind 3 for 500 authors;
- cold launch to the first feed page from disk;
- memory and size on disk.

The fastest option that meets the budgets with the least risk wins.

## Performance budgets

- First feed page from disk: under 100 ms after launch.
- Scrolling at 120 fps without drops; no store writes on the main thread.
- Anything already on the device shows without a network request.
- Writes are batched; derived models are built on demand, not per event.
- Measured with Instruments and the signposts in `PerformanceDiagnostics.swift`
  at every stage, with performance tests guarding the budgets.

## Stages

Each stage ships on its own and keeps the app working.

1. **Transport interface and one pool.** Wrap the five WebSocket call sites and
   the HTTP identity store. No behaviour change. *(On `feat/transport-layer`.)*
2. **Job runner.** Move Circle of Trust (`CrewGraphStore`) onto it as the first
   job, with real progress in Settings. Quote and reply-parent lookups become
   jobs that tell "not found" from "could not load". *(On
   `feat/transport-layer`: `Jobs.swift`, `EventReferenceLookupJob`,
   `CrewGraphRefreshJob` with its progress in Feed Settings.)*
3. **Event store engine.** Benchmark, choose, and store notes, reposts and
   lookup-only events; feeds, threads and quotes read through intents.
   *(Chosen: SQLite through GRDB. `NostrEventStore` exists and serves quote,
   reply-parent and repost lookups; feeds and threads are next.)*
4. **Profiles and lists.** Kind 0, kind 3, relay lists; follow changes merge
   three ways.
5. **Direct messages.**
6. **Private app data across devices.** NIP-78 with NIP-44, CRDT payloads.
7. **Retire the old cache paths** once nothing reads them.
8. **Later:** LAN and Bluetooth / Wi-Fi Direct adapters; distributed actors for
   live calls between a person's devices.

## Open questions

- Event store engine (benchmark above).
- Retention: how many events, and for how long, before pruning.
- Migration from the current SwiftData cache: rebuild from relays, or convert
  what can be converted.
- Which app state crosses devices, and which CRDT each one needs.
- What a device may expose to peers on a LAN: only public or encrypted events,
  never session APIs.
