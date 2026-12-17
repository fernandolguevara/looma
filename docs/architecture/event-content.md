# Event Content and Kind Contract

## Boundary

Raw event content is parsed once into typed values. SwiftUI renders those values
and does not run independent regular expressions, decode TLV, or guess event
kinds.

```text
Event content + tags
  -> EventContentParser
  -> EventContentEmbed values
  -> EventPresentationModel
  -> SwiftUI renderer
```

`EventContentEmbed` is the extension point for content embedded in an event:
event references, article references, addressable-event references, YouTube,
images, video and ordinary link previews. Parsing is pure and testable. A renderer may use a narrowly
isolated platform bridge only when SwiftUI has no equivalent, such as WKWebView
for a user-initiated YouTube player.

## Current guarantees

- Distinct `note` and `nevent` references are preserved in source order.
- A quoted or answered note is looked up by id: the cache, this device's
  relays, then the reference's relay hints and its author's write relays, as
  the thread screen does. A lookup by id returns the note whether or not it is
  a reply; hiding replies is a feed rule and never applies to a lookup. A note
  found outside this device's relays is remembered for the session.
- Distinct `naddr` references to NIP-23 articles (kind 30023) become article
  cards, after the event cards and in source order.
- Any other `naddr` of a replaceable or addressable kind (10000-19999,
  30000-39999: apps, listings, live events, calendar events, drafts, ...)
  becomes a generic summary card (`EventContentEmbed.address`), after the
  article cards. Like articles, the event is looked up to draw the card
  (`EmbeddedEventLookup.addressable`) and is never stored or shown as a feed row,
  note or reply. `NostrAddressableSummary` reads the tags most kinds share
  (`title`/`name`, `summary`/`description`, `image`/`thumb`/`picture`/`icon`
  with its Blossom `server`, NIP-31 `alt`) and the kind 0 style JSON that
  NIP-89 handlers keep in their content. Plain content is a description only
  when it reads as prose, never ciphertext or an encoded blob. An unknown kind
  keeps the generic "Event" label and its own `alt` or `d` for a title. An
  `naddr` whose kind cannot be addressed stays visible text. The card opens the
  event's public page; the picture is fetched only when attachment loading is
  automatic, otherwise the kind's symbol stands in.
- Nostr tokens inside an ordinary web URL are not extracted from that URL.
- Only tokens represented by a card are removed from visible text.
- YouTube watch, short, live, embed, `youtu.be` and YouTube Music links use one
  validated model. A web player is not created before the user taps Play.
- Unknown links remain ordinary links or use the generic link-preview path.
- Sensitive-content and attachment-loading policies still apply at rendering.

## Media rendering and caching

Image and video bytes are fetched by the renderer, below the layer that queries
relays or SwiftData. Nothing here changes which events are requested, stored or
parsed. Attachment-loading and sensitive-content policies decide whether media
is created at all; the caches below only make a created view cheaper.

- **Still images** go through `EventStillImage`. A picture already decoded in
  Kingfisher's memory cache (same URL, `EventStillImageLoader.processor`) is
  drawn on the first frame. `KFImage` alone draws one empty frame before it
  starts loading, which showed as the skeleton flashing whenever a row was
  rebuilt. The memory/non-memory choice is made once per view identity.
- **Media framing** follows the picture. The frame takes the picture's own
  aspect ratio (from `imeta` dimensions, the ratio cache or the loaded image),
  bounded by `EventMediaLayout` so an extreme file cannot take a screen or shrink
  to a line. Inside those bounds nothing is cropped. Beyond them the picture
  covers the frame and the overflow is cropped (`coveringMediaFrame`), never
  letterboxed: bars would read as an empty skeleton. Full screen shows the whole
  picture. The skeleton behind a picture stays for the loading and blurred
  states, where the blurred edge fades into its shimmer.
- **Carousels** (several images in one post) have one frame, shaped by the first
  picture. Every page covers that frame, so pages never get a frame of their own
  and no page leaves bars or a gap beside it.
- **Profile banner** is the NIP-24 `banner` field of the kind 0 content. It is
  stored on `RUserProfile.banner` (empty by default, so older stores migrate
  without a reset), filled in by every kind 0 that reaches the app, and shown
  above the profile header only when it is an http(s) address. It runs the full
  width of the screen, with no inset or rounded corners, and its frame is
  always 3:1 so the header does not change height when it loads. The profile
  editor adds, replaces and removes it like the photo: a picked picture is
  uploaded when the profile is saved (resized to 2,048 px on its long edge,
  within the avatar's 5 MB budget, and remembered so a retry does not upload
  it twice); removing it publishes no `banner` key. The editor previews it in
  the same 3:1 frame the profile uses. Any save republishes the banner, so
  leaving it out would erase it everywhere else. The kind 0 uploaded to the
  recovery store (`/api/identity-events`) is the whole signed event, so the
  banner travels in its content and needs no separate upload.
- **Video playback state** lives in `EventVideoSessionStore`, keyed by video
  URL, so returning to a post (from a thread, a profile or full screen)
  continues from the same position: remembered positions, at most
  `parkedPlayerLimit` paused players kept for an instant resume, and one
  sound preference shared by every video that starts muted each launch. A
  screen may also prepare the one video it expects next (the Search reel's next
  page): a paused, muted player that buffers its first seconds. Parked and
  prepared players are released on a memory warning. Autoplay policy is
  unchanged.
- **Video bytes** are cached by `RemoteVideoCache` while the viewer watches: an
  `AVAssetResourceLoader` serves the ranges AVFoundation requests from disk and
  stores the ones it downloads. Only HTTP(S) files are cached. Anything the
  loader cannot serve faithfully (host without byte ranges, unknown length,
  playlists, a changed file, a disk error) is redirected to the original URL
  and streamed as before. Entries are evicted least-recently-used above a total
  limit and are removed when local data is wiped.

Direct messages play decrypted local files and never go through this cache.

## Articles, polls, voice messages and picture posts

These embeds are not notes and have no thread. They are **lookup-only**: the
app resolves them by id (or by `naddr` coordinate) to draw a card inside the
post that mentions them. They are never requested by feeds, profiles or
threads, never persisted and never the focus of a thread, so none of the
feed, persistence or thread requirements below applies to them. What does apply
is a typed model with a parser, a renderer fallback, fixtures and tests.

| Embed | Kind | Model | Card |
| --- | --- | --- | --- |
| Article (NIP-23) | 30023 via `naddr` | `NostrAddressReference`, `NostrArticle` | `ArticleReferencePreview` |
| Poll (NIP-88) | 1068 | `NostrPoll`, `NostrPollTally` | `NostrPollView` |
| Voice message (NIP-A0) | 1222, 1244 | `NostrVoiceMessage` | `VoiceMessageEmbed` |
| Picture post (NIP-68) | 20 | `NostrPicturePost` | the lookup-only card's picture content |

- **Parsing** lives in `NostrAddressReference.swift` and `LookupOnlyEvents.swift`.
  `LookupOnlyEvent` is the typed result: it keeps the id, kind, author, creation
  time and tags, and is `nil` for an event that does not parse. It never becomes
  a `FeedItem`: `FeedItem(networkEvent:)` still takes notes and reposts only.
- **Lookup** is `EmbeddedEventLookup`: one one-shot query per relay, from the
  reference's hints, the author's published write relays and this device's
  relays. A relay limit bounds how many run at once, never which are asked.
  Replaceable articles are selected (newest wins) after every relay has
  answered or timed out; an id names one event, so the first valid answer wins.
  Every event a lookup finds is verified and written to the device's event
  store (`NostrEventStore`, SQLite through GRDB), never to SwiftData. A lookup
  by id reads the store before any relay, so a quoted poll, voice message,
  picture post or external note shows without a request once it has been seen;
  addressable events can change, so they are always asked for and the store
  keeps the newest. Parsed results are also kept in bounded session caches for
  synchronous reads during layout: one `NSCache` each for articles, other
  addressable events and lookup-only events, at most 200 entries each
  (`EmbeddedEventLookup.bounded`).
- **Quotes**: a `nevent` that names a lookup-only kind goes straight to
  `EmbeddedEventLookup`. A `note` or a `nevent` without a kind is a note until
  no note answers, then it is tried as lookup-only. `EventReferenceLookupJob`
  runs these steps for quotes, reply parents and repost originals; cards that
  show the same reference at once share one run (`JobRunner`), and the last
  card to go away cancels it, which also stops its relay queries.
- **Not found and could not load** are different answers. A reference is
  "not found" only when every relay that was asked finished its answer (EOSE)
  without it. A relay that timed out, failed, refused (CLOSED) or could not be
  asked makes it "could not load", shown with Try Again; a timeout never reads
  as "not found". Relays that are not connected are not asked, and when none
  can be asked the reference could not be loaded. An event with the right id
  that is not a supported kind is "not found". When a quoted note or
  lookup-only event is in a bounded session cache, a recreated feed cell
  measures the actual quote on its first layout pass. `NostrData.cachedQuote`
  reads those caches with the same routing as the lookup and returns a typed
  `CachedQuote`; views never repeat that routing. Every note a quote resolves
  is remembered in `NostrData.lookedUpTextNotes`, at most 200 entries. The
  system may evict any of these caches earlier under memory pressure. A
  recreated cell whose quote was evicted measures the placeholder first and
  grows once the lookup answers; layout never reads SwiftData to avoid that.
  A retained card keeps its resolved content when it reappears, even after
  eviction. Both paths apply current content safety and attachment settings.
  A quoted poll or voice message follows the same safety rules as a quoted
  note (content warnings, blocked authors, hidden events) and has no thread
  to open, so its author line opens the author's profile.
- **Actions on a quote**: a note quoted in a post shows its own actions under
  it (like, comment, repost or quote, zaps received, share), and they act on
  the quoted note, as a feed reply's parent does. One `EventActionBar` draws
  them for both and for thread posts. Cards that only preview a note (the
  composer, a direct message, search, a repost still loading) and quoted
  polls, voice messages and picture posts show none.
- **Picture posts** are kind 20 events whose pictures are `imeta` tags. A
  picture counts when its address is http(s) and its stated `m` type, if any,
  is an image; the same address counts once, at most 20. The `title` tag and
  the content (the description) are shown above the pictures, which use the
  note media renderer (`EventPresentationModel(picturePost:tags:)`, sized by
  their `imeta` dimensions) and its loading, blur and full-screen rules. A
  kind 20 event without a picture is unsupported.
- **Articles** have no reader in the app: the card opens the article's public
  page. Only published articles get a card, never drafts.
- **Polls** count votes the NIP-88 way (`NostrPollTally`): one response per
  person, their latest one sent before the poll ended, only the first choice of
  a single-choice poll. Voting publishes a kind 1018 response (`NIP88`) to the
  poll's relays and this device's, and counts the vote locally until relays
  echo it back. Results are cached per poll and viewer for the session.
- **Voice messages** play through the chat's `VoiceMessagePlayer`. A remote
  file cannot be analyzed without downloading it, so the waveform and duration
  come from the event's `imeta` tag; without them the player shows a flat
  waveform and learns the duration when audio loads. The waveform is always
  resampled to the 44 bars a direct message draws (averaged when the event
  sends more points, interpolated when it sends fewer), so the bars look the
  same in a post and in a chat. Failures are classified
  (`VoiceMessagePlaybackFailure`): offline and unavailable files can be retried,
  a format the device cannot decode (WebM or Opus from web clients) cannot, and
  offers the file in the browser.
- **Style**: every embed card (quoted note, poll, voice message, article) uses
  `EmbedCardChrome` through `.embedCard()`. A note being quoted or shared is
  previewed by `OutgoingNotePreview`, the compact quoted-note card drawn from
  the note on screen.
- **Quoting by pasting**: a `note`, `nevent` or `naddr` pasted into a new post
  is a quote. The composer previews each one with the same cards a published
  post shows (looked up the same way, not tappable there), and publishing adds
  one NIP-18 `q` tag per referenced event or address (`id, relay hint, author`
  for events, `kind:pubkey:d, relay hint` for addresses), never twice and never
  again for the note the composer was opened to quote.
  While writing, each quoted reference is drawn as a compact tinted pill
  (`ComposerReferencePills`); the post's text keeps the whole reference.
  Deleting backward over a pill turns it back into plain text without its
  last character, and copying a pill copies the whole reference.
- **Pasting into Search**: `NostrPastedIdentifier` reads a lone npub,
  nprofile, hex key, note, nevent or naddr. A person opens their profile; a
  note, event or addressable event shows its card under "Open", and tapping it
  opens it. Names are not searched for a pasted identifier.

Promoting any of these to a feed kind is a separate change that needs every
item of the next section.

## Adding a direct event kind

Recognizing an embed is not the same as subscribing to a new top-level event
kind. Do not add a kind to relay filters until all of these exist together:

1. A typed domain model and parser that validates its required tags.
2. Explicit feed role: root post, reply, repost, reaction or lookup-only.
3. Persistence that round-trips the original kind and every required tag.
4. Thread root/parent semantics and the correct reply draft, when applicable.
5. A renderer with deterministic fixtures and SwiftUI previews.
6. Parser, persistence round-trip and renderer-state tests.
7. A safe fallback for malformed or unsupported events.

Never convert an unknown or missing kind to `1` or `1111`. If the app cannot
preserve the protocol meaning, reject the event from that feature while keeping
the signed event available to the appropriate lower layer.

## Review checklist

- Does parsing live outside the view?
- Does the typed model preserve kind, tags and references?
- Does cache/persistence reconstruction produce the same model?
- Are URL tokens protected from nested Nostr matching?
- Do previews cover loading, rendered, unavailable and accessibility states?
- Is a lookup-only kind kept out of feeds, persistence and thread targets?
- Are new network queries justified by complete persistence and thread support?
