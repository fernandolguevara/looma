# 0001. Event store engine: SQLite through GRDB

- Status: accepted
- Date: 2026-12-16
- Plan: [Intents, jobs, protocol modules and transports](../../implementation-plans/local-relay.md), stage 3

## Context

The app needs one place on the device that keeps signed Nostr events whole and
answers every screen from there first. Relay filters (NIP-01) are only part of
what it is asked:

- tag lookups: replies (`#e`), mentions (`#p`), hashtags (`#t`), reactions;
- the newest replaceable or addressable version per author (profiles, follow
  lists, relay lists, articles);
- counts and joins: a note with its author's profile, its reaction count and
  whether the viewer reacted;
- app state, rankings, stable pagination and full-text search later.

It must stay fast at 100,000 events and more, write in batches off the main
thread, and let the UI observe a query and receive changes ("a relay on the
device").

## Options considered

| | SwiftData | SQLite through GRDB | nostrdb (on LMDB) | redb |
|---|---|---|---|---|
| Dependency | None | Swift package over the system SQLite | C library with Swift bindings | Rust library, no Swift bindings |
| Typed queries (joins, counts, FTS) | Limited by `#Predicate` | Full SQL, FTS5 | Built around relay filters; the rest is ours | All ours |
| Tag queries | Tag model and joins | Indexed tag table | Built in | All ours |
| Control of indexes | `#Index` (iOS 18+) | Full | Fixed | All ours |
| Live queries | Model context notifications | `ValueObservation` | Library subscriptions | None |
| Signature checks, replaceable rules | Ours | Ours | Built in | Ours |
| Risks | Performance at 100,000+ events | More of our own code | C interop, fixed map size, one writer, licence not verified | Rust toolchain and FFI in every build |

LMDB, through nostrdb, is very fast at reads (memory-mapped, zero-copy) and is
used by Damus on iOS. It was not ruled out for speed: it stores keys and
values, so every query beyond a relay filter would be ours to build, through a
C layer. redb was left out for the same reason, plus a Rust toolchain.

## Benchmark

`aTests/EventStoreBenchmarkTests.swift` loads the same generated events into
SQLite (GRDB) and SwiftData and asks both the same questions. It also checks
that both engines return identical answers, so the timings compare the same
work. It is opt-in: it runs only when `build/run-event-store-benchmark` exists,
and writes its table to `build/event-store-benchmark.md`.

Run of 2026-12-16: 99,999 events from 2,000 authors (notes, replies,
reactions, reposts, profiles, follow lists with 150 entries, comments), 312,035
indexed tags. Debug build, iPhone 17 Pro simulator on a Mac. Queries are the
median of 15 runs after a warm-up.

| Operation | SQLite (GRDB) | SwiftData | SwiftData ÷ SQLite |
| --- | ---: | ---: | ---: |
| Load 100,000 events (batches of 1,000) | 31,782 ms | 37,098 ms | 1.2× |
| Insert 1,000 events into the loaded store | 135 ms | 251 ms | 1.9× |
| Latest 50 notes from 500 authors | 0.73 ms | 1.74 ms | 2.4× |
| Replies to a note (`#e`) | 0.16 ms | 2.56 ms | 16.2× |
| Latest 50 mentions of a key (`#p`) | 0.13 ms | 1.97 ms | 15.5× |
| Latest 50 notes with a hashtag (`#t`) | 0.23 ms | 3.90 ms | 16.7× |
| A note with its author, reaction count and the viewer's reaction | 0.11 ms | 0.33 ms | 3.1× |
| Newest kind 0 for 500 authors | 3.69 ms | 59.03 ms | 16.0× |
| Newest kind 3 for 500 authors | 3.21 ms | 20.42 ms | 6.4× |
| Cold open and first feed page (50 notes) | 6.27 ms | 8.32 ms | 1.3× |
| Size on disk | 135.3 MB | 161.1 MB | |

Reading the numbers:

- Tag queries and the newest replaceable version are where the engines differ
  most. SQLite reads them from an index and picks the newest with `GROUP BY`;
  SwiftData reads every version and filters them in Swift.
- Load times are dominated by Debug-build Swift code (encoding tags, an
  unoptimized GRDB) in both engines, not by the databases. Release builds and
  writes off the main thread will be much faster, and the app writes hundreds
  of events at a time, not 100,000.
- Absolute numbers on an iPhone will be slower than on the simulator. The
  ratios between the engines are what decided.

Not measured: nostrdb or any LMDB store, a physical iPhone, a Release build,
memory use.

## Decision

Keep signed events in SQLite through GRDB (`NostrEventStore`). SwiftData stays
for the derived models the screens use today, until they read from the event
store.

## Consequences

- GRDB is a dependency of the app.
- The protocol rules a relay applies are our code, in one place, with tests:
  one copy per id, signatures verified before writing, newest replaceable and
  addressable version (NIP-01), deletions by the same author (NIP-09),
  ephemeral events not stored, single-letter tags indexed.
- The UI can observe a store query (`NostrEventStore.observe`) instead of
  waiting on relays.
- Still open: how many events to keep and for how long before pruning, and
  whether to convert the current SwiftData cache or rebuild it from relays.
- Revisit if the store becomes the bottleneck on a device, measured with
  Instruments; nostrdb can be added to the same benchmark then.
