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
images and video. An ordinary web link stays in the text, shortened to the site
and the start of its path. A post that shows nothing else of its own (no
picture, video, player or quote) also gets a preview card for its first link:
the page's picture when it has one, then its icon, domain and title. A page that
can't be read gets no card. Pictures and videos in posts and chat are at most
`EventMediaLayout.maximumHeight` tall (a little more on iPad); a taller one is drawn narrower, against
the leading edge. Wide ones and link preview cards are at most
`EventMediaLayout.maximumLandscapeWidth` wide. A post with several of them shows a horizontal carousel: every
item is `EventMediaLayout.carouselHeight` tall, in the order written, starting in
line with the text and scrolling out to the screen's edges (a card clips it at
its border). Full screen swipes sideways through the same pictures and videos;
only the video on screen plays. On a wide screen the tabs' content is one
centered column (`ReadingColumn`); on iPad a carousel is clipped, with rounded corners, at its row's
leading and trailing margins.
Parsing is pure and testable. A renderer may use a narrowly
isolated platform bridge only when SwiftUI has no equivalent, such as WKWebView
for a user-initiated YouTube player.

A link preview that resolves in the feed collection expands from the
placeholder height to its measured height. The SwiftUI layout reports that
same height to the hosting feed row at each step, so the rest of the post
moves with the preview. The collection uses that layout directly during the
transition and keeps its reading anchor. While a preview grows, its hosted
row draws only within its current native bounds. Images retain their aspect
ratio and are revealed within the growing preview. Memory-cached previews
start at their full size.

## Current guarantees

- Feed and thread cards prefetch long ordinary notes and comments (over
  6,000 UTF-8 bytes) off the main actor. Their initial state synchronously
  reads that cached page, or prepares only the bounded first page on a cold
  miss, before configuring the row. No initial spinner or task inserts the
  text after its first layout. They display up to eight lines of a
  1,500-character preview. Read More reveals the preview and loads up to
  6,000 additional characters per tap. Attachments appear with their page.
  Show Less returns to the preview. Expansion is explicit state, independent
  of whether there is another page: a UTF-8-heavy note that fits one character
  page still starts collapsed and can expand and collapse. Page boundaries affect display only.
  The signed content, tags, hashtag index and thread references stay complete.

- Which posts are open, and the pages a long one has loaded, belongs to the
  screen (`ExpandedPosts`, owned by its `FeedEventPresenter`), not to the row:
  rows are recycled while scrolling. A post stays open until Show Less or until
  the screen closes, in threads, feeds and highlights.

- Ordinary shorter notes detect Read More with a SwiftUI text probe capped
  at nine lines; neither it nor the blank-line check lays out an unlimited
  hidden copy of the note.

- Distinct `note` and `nevent` references are preserved in source order.
- A quoted or answered note (or referenced NIP-22 `kind: 1111` comment) is looked up by id: the device cache and this device's connected relays, then the public cache (`wss://cache2.primal.net/v1`), then the reference's relay hints and its author's write relays, as the thread screen does. A lookup by id returns the note whether or not it is a reply; hiding replies is a feed rule and never applies to a lookup, while `kind: 1111` comments remain excluded from timeline feeds and preserve their NIP-22 kind and thread target. A note found outside this device's relays is remembered for the session.
- Distinct `naddr` references to NIP-23 articles (kind 30023) become article
  cards, after the event cards and in source order.
- Any other `naddr` of a replaceable or addressable kind (10000-19999,
  30000-39999: apps, listings, live events, calendar events, videos, ...) is not
  supported yet. It shows the "isn't supported yet" card
  (`AddressableReferencePreview`), after the article cards, decided by its kind
  alone: nothing is asked of relays. Tapping it copies the event's identifier.
  An `naddr` whose kind cannot be addressed stays visible text. To support a
  kind, give it a card of its own, as articles have.
- Post and chat text is plain text (NIP-10) and is shown as written. Markdown
  is not interpreted, so no label can hide where a link goes; addresses written
  in full are made tappable. Articles (kind 30023) are markdown and keep it.
- Nostr tokens inside an ordinary web URL are not extracted from that URL.
- Only tokens represented by a card are removed from visible text.
- Messages render the same ordered reference cards as posts, including
  articles and unsupported addresses, inside the message bubble. A shared
  repost shows its attribution and the original on the same card surface.
  Shared posts retain their media, typed content and one level of quoted
  references. Their engagement bar and overflow menu are omitted.
- Shared cards apply the selected account's relay-read and attachment
  preferences, content warnings and hidden or blocked events. An article
  preview retains the edition ID, warning tags and expiration used to check
  its visibility before showing the title or summary.
- YouTube watch, short, live, embed, `youtu.be` and YouTube Music links use one
  validated model. A web player is not created before the user taps Play.
- If a post contains both YouTube and a direct video file, a permanent local
  playback failure replaces the file's preview with a link to the file.
  Playable files and temporary failures keep their normal controls.
- A failed video is covered by one notice on its own surface, not a card inside
  it, in the fullest of its layouts that fits the tile and type size. Temporary
  failures offer Try Again; permanent ones do not. Sound and full screen
  controls are hidden while it shows.
- Unknown links remain ordinary links or use the generic link-preview path.
- Sensitive-content and attachment-loading policies still apply at rendering.

## Article reader

Opening an article card (feed, quote, search, thread or repost) pushes the typed
route `.article(ArticleReaderTarget)`; no card opens the web by tapping.

- **Target**: an address (`naddr`) reads the newest edition; a `nevent` of a
  `kind: 30023` reads exactly that edition and never a newer one. The device's
  copy answers first and a relay then supplies a newer edition for an address.
- **Model**: `NostrArticleDocument` (`NostrArticleDocument.swift`) is parsed below
  SwiftUI from the signed event. It holds the tags, the title, summary, cover and
  the body as `Block`s (heading, paragraph, quote, list, code, image, rule). The
  feed card keeps the light `NostrArticle`; only the reader holds the blocks, so
  the bounded article cache never carries article bodies. Bodies are cut at
  `maximumContentLength` and `maximumBlocks`. Pictures need an http(s) address;
  anything else stays text. Inline emphasis and links are rendered from the
  block text.
- **Style**: serif type (`ArticlePaper.font`) on a quiet gray page that follows the
  appearance, with a reading column no wider than 680 pt. Pictures follow
  attachment-loading rules (manual mode shows `Load Image`); content warnings and
  hidden or blocked authors apply as in any post.
- **Comments** are the article's own thread: `ThreadItem` of a `kind: 30023`
  names its address (`a:30023:pubkey:d`), so the reader pushes `.thread` and
  comments publish as NIP-22 with the `A` root. Thread screens show the article
  as its card (`ThreadArticleCard`), never its body.

## Article composer

New Post opens the separate `ArticleComposerView` full screen, in its own
navigation stack. `ArticleComposerModel` owns the active account's workspace
and keeps drafts in protected local files. The reader and the editor's preview
use `NostrArticleDocument` and one article renderer. At wide widths the editor
and its preview sit side by side; at narrow widths a toolbar button pushes the
preview. Markdown formatting and photos are in a bar above the keyboard, the
content warning and relay settings in the toolbar menu, and the draft's saved
or synced state under the title.

- Publication uses NIP-23 (kind 30023) with a stable `d` tag. A positive relay
  acknowledgment admits the article to the local store and closes the draft.
  Its `naddr` can then be shared. Direct articles use the existing address-based
  lookup and rendering contract.
- NIP-37 wraps an unsigned kind 30023 draft in a self-encrypted kind 31234
  event. Relay Manager manages kind 10013, advertised on the account's write
  relays with encrypted private relay URLs. Draft requests and writes go only
  to those private relays, using NIP-42 when requested. Private traffic stays
  outside the shared feed connections and event-ingestion pipeline.
- The current account's stored draft opens before relay results. A newer
  remote revision and unpublished local changes can coexist as two drafts.
  Closing a tab keeps the draft. Deletion and acknowledged publication send an
  empty NIP-37 wrap for the original draft coordinate. Failed sync stays
  pending on the device.
- A local photo is referenced by an opaque identifier in the encrypted draft.
  The reference may sync; the file stays on the device where it was added.
  Publish requires replacing or removing any unavailable file and uploads the
  selected photos via the existing media provider. Without a private relay
  configured, drafting stays local.

## Replies of every kind

The kind of a reply follows the note it answers:

| Answers | Published | Protocol |
| --- | --- | --- |
| `kind 1` | `kind 1` | NIP-10 (root by `e`, or by an `a` tag marked `root` under an article) |
| `kind 1111`, voice reply | `kind 1111` | NIP-22 |
| any other kind (article, poll, picture, video, highlight, ...) | `kind 1111` | NIP-22 |

Threads read both: an addressable or typed root accepts NIP-22 comments and
legacy `kind 1` replies. A `kind 1` is an article reply only when its `a` tag is
marked `root` or `reply`; unmarked and `mention` address tags are references.
A `kind 1` is a direct child of the comment its `reply` tag names, whatever root
its own tags carry, and a comment on a `kind 1` legacy note is listed under it.

## Media rendering and caching

Image and video bytes are fetched by the renderer, below the layer that queries
relays or SwiftData. Nothing here changes which events are requested, stored or
parsed. Attachment-loading and sensitive-content policies decide whether media
is created at all; the caches below only make a created view cheaper.

- **Still images** go through `EventImageAttachment`. A picture already decoded in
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
  states, where the blurred edge fades into its shimmer. Once loaded and
  unblurred, transparent areas show the surrounding post background.
- **Carousels** (several images in one post) have one frame, shaped by the first
  picture. Every page covers that frame, so pages never get a frame of their own
  and no page leaves bars or a gap beside it.
- **Profile banner** is the NIP-24 `banner` field of the kind 0 content. It is
  stored on `RUserProfile.banner` (empty by default, so older stores migrate
  without a reset), filled in by every kind 0 that reaches the app, and shown
  above the profile header only when it is an http(s) address. It is as wide
  as the reading column (the whole screen on iPhone), with no inset or rounded
  corners, and its height follows the golden ratio whatever the picture's own
  shape. GIF and WebP banners move, except when the system setting to play
  animated images is off. The profile
  editor adds, replaces and removes it like the photo: a picked picture is
  uploaded when the profile is saved (resized to 2,048 px on its long edge,
  within the avatar's 5 MB budget, and remembered so a retry does not upload
  it twice); removing it publishes no `banner` key. The editor previews it in
  the same golden ratio frame the profile uses. Any save republishes the banner, so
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
- **Full-screen video** (opened from a post) plays on opening. A tap shows or
  hides its controls (play/pause, sound and the scrubber); only the button
  pauses or resumes. They leave after three seconds of playback and stay while
  paused or with VoiceOver on. A tap on the scrubber jumps to that place (on a
  reel it only pauses). It follows the shared sound preference and does not
  loop: at the end it stays paused at the start.
- **Video engagement**: the video grid and reel ask the relays for each video's
  likes, replies and reposts once per session. Replies and reposts, like thread
  reply pages, are written through `RelayEventIngester`, never straight to the
  store, so every screen counting them updates.
- **Reel sound**: the reel's sound button sits above the play button and shows
  only with it, while the video is paused. It sets the shared sound preference,
  applied when the video plays again.
- **Reel progress**: each reel page draws its video's progress along the bottom,
  under the footer. Touching it pauses, dragging shows the frame and time (one
  seek at a time), and lifting resumes if the page was playing. The footer is
  hidden meanwhile. Only the bar follows the player's clock.
- **Video bytes** are cached by `RemoteVideoCache` while the viewer watches: an
  `AVAssetResourceLoader` serves the ranges AVFoundation requests from disk and
  stores the ones it downloads. Only HTTP(S) files are cached. Anything the
  loader cannot serve faithfully (host without byte ranges, unknown length,
  playlists, a changed file, a disk error) is redirected to the original URL
  and streamed as before. Entries are evicted least-recently-used above a total
  limit and are removed when local data is wiped.

Direct messages play decrypted local files and never go through this cache.

## Articles, polls, voice messages, media posts, files and highlights

The app resolves these references by id or `naddr` coordinate. Polls,
voice posts, picture posts, video posts, file metadata and highlights also
have a direct feed role. Profile Articles reads an author's kind 30023 events
on demand. The main profile activity and other feeds still display them through
references and kind 16 reposts.

| Embed | Kind | Model | Card |
| --- | --- | --- | --- |
| Article (NIP-23) | 30023 via `naddr` / `kind: 16` | `NostrAddressReference`, `NostrArticle` | `ArticleReferencePreview`, `RepostedArticlePreview` |
| Zap receipt (NIP-57), by reference only | 9735 | `ReferencedZap` | `ZapReferenceCard` |
| Addressable event | `10000..<20000`, `30000..<40000` (non-30023) | `NostrAddressReference` | `AddressableReferencePreview` (unsupported) |
| Poll (NIP-88) | 1068 | `NostrPoll`, `NostrPollTally` | `NostrPollView` |
| Voice message (NIP-A0) | 1222, 1244 | `NostrVoiceMessage` | `VoiceMessageEmbed` |
| Picture post (NIP-68) | 20 | `NostrPicturePost` | `PicturePostCaption` and the note media renderer |
| Video post (NIP-71) | 21, 22 | `NostrVideoPost` | `MediaPostCaption` and the note media renderer |
| File metadata (NIP-94) | 1063 | `NostrFileMetadata` | Note media renderer, `VoiceMessageEmbed`, or `FileMetadataCard` |
| Highlight (NIP-84) | 9802 | `NostrHighlight` | `NostrHighlightView` |

New Post's **Reel** format publishes a kind 22 with a required title,
optional caption and one uploaded video's NIP-92 metadata, plus a cover (the
`image` field): the video's first frame unless another frame or a photo is
chosen. The **Note** format publishes kind 1 with any attached video as
ordinary note media.

A video post whose address is a YouTube page plays in the YouTube player, whatever
type its metadata states. The Search grid and reel list only video files.

The caption of a video, picture or file post is shown as post text, like a
highlight's comment: names, hashtags and addresses are tappable, and missing
profiles are requested. In the Search reel the caption shows the same text, and
tapping it opens the post.

A highlight shows one block of text (`HighlightPassage`): the fragment in bold
inside its `context`, or the fragment alone when the context is missing or does
not contain it. Collapsed it takes six lines (fewer in compact previews) and
keeps the fragment in view. Its `comment` is shown above as post text: names,
hashtags and addresses are tappable, and missing profiles are requested.

The NIP-84 marker is the last value of a tag, with or without a relay before it,
and is never read as a relay. Tags marked `mention` belong to the comment and
never name the source or its author; a tag marked `source` goes ahead of an
unmarked one of the same name.

- **Parsing** lives in `NostrAddressReference.swift` and `LookupOnlyEvents.swift`.
  `LookupOnlyEvent` is the typed result: it keeps the id, kind, author, creation
  time and tags, and is `nil` for an event that does not parse.
  `FeedItem(networkEvent:)` accepts text notes, polls, voice posts, picture
  posts, video posts, file metadata and highlights. Voice replies enter profiles
  and threads. Publication uses kind 6 for
  kind 1 and kind 16 for other supported originals. Reading uses the real kind
  of a supported original, including NIP-22 comments, even when a client's
  wrapper or `k` tag says otherwise. An embedded original must verify, match
  the `e` tag and agree with a tagged author when present. Reposts of replies
  may carry multiple `p` tags for conversation participants. Prefer the
  target `e` tag's author when it agrees with those tags, otherwise use a
  sole distinct `p` author. Ambiguous references are looked up by ID, and
  the verified original establishes its actual author. A comment can appear
  inside a repost while retaining its NIP-22 target and stays out of the feed
  as a standalone event. Unresolved reposts bypass the original event's
  presentation cache, so a placeholder cannot hide resolved text or media.
  Repost publication puts an observed source relay for the original in the
  `e` tag and includes the signed original when it allows embedding. A
  protected original keeps the repost payload empty. Old cache entries can
  acquire a source through a read by exact id before publication.
  A kind 16 addressable repost can refer to a NIP-23 article (kind 30023,
  `RepostedArticle`) or any other replaceable/addressable event (`10000..<20000`
  and `30000..<40000`, `RepostedAddress`) by coordinate or by fixed signed
  edition. The first valid `a` tag selects the current edition by coordinate and
  supplies its relay hint unless a `k` tag explicitly names a different kind.
  With only an `e` reference, the matching signed addressable event in the
  payload supplies the exact edition even after a newer edition replaces it in
  the store. The embedded edition retains its content warning and expiration and
  observes author deletions. Both show the repost attribution and an article or
  unsupported-event card without creating a standalone feed note or thread
  context. The overflow menu copies the `naddr` for the coordinate and
  the `nevent` for the fixed edition.
- **Lookup** is `EmbeddedEventLookup`: one one-shot query per relay, from the
  reference's hints, the author's published write relays and this device's
  relays. A relay limit bounds how many run at once, never which are asked.
  Replaceable articles are selected (newest wins) after every relay has
  answered or timed out; an id names one event, so the first valid answer wins.
  Every event a lookup finds is verified and written to the device's event
  store (`NostrEventStore`, SQLite through GRDB), never to SwiftData. A lookup
  by id reads the store before any relay, so a quoted poll, voice message,
  picture post or external note shows without a request once it has been seen;
  articles can change, so they are always asked for and the store keeps the
  newest.
  **Every card shows what the device holds before relays answer**, and keeps it
  when none does: articles and poll votes included.
  A new lookup follows the same rule. Parsed results are also kept in bounded session caches for
  synchronous reads during layout: one `NSCache` each for articles and
  lookup-only events, at most 200 entries each
  (`EmbeddedEventLookup.bounded`).
- **Quotes**: a `nevent` that names a supported typed post goes straight to
  `EmbeddedEventLookup`. A `note` or `nevent` without a kind resolves by ID
  and uses the returned kind to pick a renderer, including for reposts.
  `EventReferenceLookupJob`
  runs these steps for quotes, reply parents and repost originals; cards that
  show the same reference at once share one run (`JobRunner`), and the last
  card to go away cancels it, which also stops its relay queries.
- If a supported original is missing, references and focused threads can
  recover it from a signed copy embedded in another repost. Lookups match
  the original id, kind and author, use the relay read plan and store the
  recovered event through the deletion-aware event store.
- An exact-ID lookup may query Primal's public cache after local and configured
  sources and before author-outbox discovery. It verifies the signature and
  matches the ID, kind and author when known. A cache outside the configured
  relay list requires the same approval as the rest of the external lookup.
- NIP-40 expiration applies even when a signed copy is still recoverable. The
  original is excluded from normal reads and a known expiration is shown as a
  terminal state in a reference card. A new repost inherits the exact deadline
  and is only sent to relays that advertise NIP-40 support.
- **Not found and could not load** are different answers. A reference is
  "not found" only when every relay that was asked finished its answer (EOSE)
  without it. A relay that timed out, failed, refused (CLOSED) or could not be
  asked makes it "could not load", shown with Try Again; a timeout never reads
  as "not found". Relays that are not connected are not asked, and when none
  can be asked the reference could not be loaded. A reference whose declared
  kind is unsupported, or an exact-ID lookup that verifies an event of an
  unsupported kind (including inside a `kind: 16` repost payload), resolves to
  `.unsupportedKind(kind)` with an external web link instead of `"not found"`; a
  supported kind whose payload fails structural validation remains `"not found"`.
  When a quoted note or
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
  A quoted poll, voice message or picture follows the same safety rules as
  a quoted note (content warnings, blocked authors, hidden events). Its author
  line opens the typed thread when the event has valid thread semantics.
- **Framing and actions**: direct posts show their content inline, including
  photos, voice messages and polls. Quote previews, article references,
  other addressable references and web link previews keep their cards. Reposts
  show their attribution above the original in the standard post layout. A
  repost of a reply places the attribution above the parent and reply, with
  the same avatar connector as a standalone reply. An explicit quote of the
  parent keeps its card inside the reply.
  Repost loading and error states use the same avatar and body columns.
  A retry sits below the error message in the body column. The attribution
  owns the overflow menu even while the original is unavailable. Its
  repost actions target the wrapper id. The Original Post submenu opens or
  copies the reference and offers the original's remaining actions when it
  is loaded. Likes, comments, reposts, sharing and their counters belong to
  the original. A feed quote keeps its card, action row and counters
  alongside the quoting post's. The quote's overflow menu belongs to the
  quoting post. Composer, message and search previews keep their compact
  controls.
- Global and My Verse offer a native avatar menu for authors the selected
  account does not follow. Its actions are Follow and Visit profile. The
  author name and npub open the author's profile, and the repost attribution
  opens the reposter's profile. The focused post in the thread has the
  direct Follow or Following button.
- The focused post in the thread shows its whole date above its counts, and no
  relative time in its header. A post hidden by a content warning has no such
  line and keeps the header time, as do feeds and replies.
- The focused post in the thread says how many people reacted and reposted,
  below its zappers, and then the app it came from ("via Amethyst") when its
  `client` tag (NIP-89, read by `NIP89.clientName`) names one. Each count opens
  a list, newest first, one row per person. The list and post observe the same
  store reads, including deletion of the last reaction or repost. Reactions
  include all kind 7 reactions. Empty content, `+` and hearts count as likes.
- The focused post requests reactions and reposts separately from the account's
  configured relays. Both show cached people while loading. Only after every
  relay answers with EOSE, ingestion finishes and the store read succeeds can
  an empty list say there are no participants. A full relay page (500 events)
  or a truncated store read (2,000 reactions or 2,000 reposts and replies)
  marks that count as partial. Offline, refused, failed and timed-out reads
  show an unavailable status. Incomplete nonzero counts show a lower bound.
- **Picture posts** are kind 20 events whose pictures are `imeta` tags. A
  picture counts when its address is http(s) and its stated `m` type, if any,
  is an image; the same address counts once, at most 20. The `title` tag and
  the content (the description) are shown above the pictures, which use the
  note media renderer (`EventPresentationModel(picturePost:tags:)`, sized by
  their `imeta` dimensions) and its loading, blur and full-screen rules. A
  kind 20 event without a picture is unsupported. A Picture post created in
  New Post (`NIP68.picturePost`) uploads 1 to 20 images with `imeta` metadata,
  an optional `title`, caption hashtags/mentions/quotes and optional content
  warnings, and uses NIP-22 for comments.
- **Articles** open in the app's reader (see Article reader). Only published
  articles get a card, never drafts.
- **Zap receipts** named by a mention, quote or repost show `ZapReferenceCard`.
  Reading a receipt and validating it are separate: a readable 9735 is never an
  unsupported event. The card is pending while checked, then verified (signed by
  the recipient's Lightning provider), unverified (no provider can be
  determined; the amount is labelled as such) or invalid (malformed or signed by
  another key; no amount or parties are shown). Only stored, verified receipts
  count in zap totals and Activity. The card has no action row and does not send
  zaps.
- **Events the app cannot open** (unsupported kinds, blank notes and other
  addressable events) offer Copy ID on their card. A repost row opens the
  repost instead.
- **Reposted articles** have the post action row under their card, acting on the
  original article by its address. Quoted and mentioned articles have none.
- **Article previews**: the card shows the title and up to three lines of the
  summary, or of the text when there is no summary, in the reader's serif.
  An article with an `image` tag shows it across the top of the card at 1.91,
  like a link preview, in a space reserved from the start; with attachments set
  to Ask First the card has no picture, and the reader offers to load it.
- **Articles by id**: a `nevent` (or `note`) that names a kind 30023 edition
  shows the same article card, and opens that edition in the reader.
- **Article cards** tell the two misses apart like any other reference:
  "aren't on your relays" only when every asked relay answered without the
  event, and otherwise "Couldn't load" with Try Again.
- **Lookups take turns on each relay**: at most four run at once, because
  relays reject a burst of new sockets. A request's timeout starts when its
  turn does.
- **Polls** count votes the NIP-88 way (`NostrPollTally`): one response per
  person, their latest one sent before the poll ended, only the first choice of
  a single-choice poll. Voting publishes a kind 1018 response (`NIP88`) to the
  poll's relays and this device's, and counts the vote locally until relays
  echo it back. Results are cached per poll and viewer for the session.
- A poll created in New Post is a kind 1068 root event with stable option ids,
  a question, a choice mode, an optional closing date and the draft's selected
  posting relays. Global, Crew, My Verse and profile pages use the existing
  scope rules to read verified poll rows. The store round-trips the kind and
  original tags. Direct polls share the vote renderer with quoted polls and
  use NIP-22 for their comments. Malformed polls supply no row or thread.
- **Voice messages** play through the chat's `VoiceMessagePlayer`. A remote
  file cannot be analyzed without downloading it, so the waveform and duration
  come from the event's `imeta` tag; without them the player shows a flat
  waveform and learns the duration when audio loads. The waveform is always
  resampled to the 44 bars a direct message draws (averaged when the event
  sends more points, interpolated when it sends fewer), so the bars look the
  same in a post and in a chat. Failures are classified
  (`VoiceMessagePlaybackFailure`): offline and unavailable files can be retried,
  a format the device cannot decode (WebM or Opus from web clients) cannot, and
  offers the file in the browser. A Voice post created in New Post
  (`NIPA0.voiceMessage`) shares `VoiceMessageRecorder`, analyzes waveform bars
  and duration into `imeta` before upload, and publishes a kind 1222 root event
  whose content is the uploaded audio URL, using NIP-22 for comments.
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
  While writing, each quoted reference (`note`, `nevent`, `naddr`) is drawn as a
  compact tinted pill and each profile mention (`@npub`, `nostr:npub`,
  `nprofile`) is drawn as inline tinted text (`ComposerReferencePills`);
  profile mentions show `@username` when a profile match exists in local
  metadata and a short `npub` otherwise, while the post's underlying text keeps
  the whole reference for `NIP27` normalization and `p` tagging on publish.
  Deleting backward over a pill or mention turns it back into plain text
  without its last character, and copying it copies the whole reference.
- **Profile bios** (`ProfileBioText`) use the same mention, hashtag and event
  link parsing as posts, with the bio's markdown links kept. Up to eight
  mentioned people show as `@name`, or a short `npub` until their profile is
  known, and open their profile.
- **Pasting into Search**: `NostrPastedIdentifier` reads a lone npub,
  nprofile, hex key, note, nevent or naddr. A person opens their profile; a
  note, event or addressable event shows its card under "Open", and tapping it
  opens it. A repost reference (kind 6 or 16) looks up the wrapper by ID and
  keeps its attribution and the reference to the original. Search uses the
  resolved wrapper reference to open the repost even if the pasted link did
  not include its kind. An article repost uses the article card for its
  title and summary, and tapping the preview opens the repost. The Repost
  screen uses the feed's supplement store
  scoped to that screen to hydrate both profiles and show engagement for the
  original while preserving the feed's visible receipt targets. A completed preview
  keeps its result while the same lookup is on screen. Names are not searched
  for a pasted identifier.

Promoting another reference type to a feed kind requires the full contract
below.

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
- Does each event appear only in the feeds and thread roles it supports?
- Are new network queries justified by complete persistence and thread support?
