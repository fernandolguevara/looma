# Search video grid and reels

The Search screen opens on a grid of videos, like a reels grid. Searching for
people keeps working as before.

## Screen states

- **Resting** (search not active, empty text): a row of source pills and a
  three-column grid of video tiles. The pills stay in place; the grid scrolls
  under them, and its pull to refresh shows the logo just below the pills.
- **Searching** (the system search field is active, or it has text): the grid
  is replaced by the existing list: Suggested Accounts while the text is empty,
  profile results while typing. Leaving the search with empty text brings the
  grid back, at the same scroll position and source.
- **Browsing suggestions** (regular width, field inactive, empty text): iPadOS
  cancels an empty search as soon as the list scrolls, before the list reports
  the scroll. Suggested Accounts stay, with a Close button in the toolbar that
  brings the grid back. In a compact width the system Cancel does that.
- Typing text searches **People** (local + active relays), **Posts** (the
  device's offline FTS5 index, `"Saved on this device"`), and real matching
  **Hashtags** (plus a direct `#tag` shortcut when the query starts with `#`) in
  parallel. Filter pills (**All**, **People**, **Posts**, **Hashtags**) appear
  only when two or more categories have results, and switch over already
  fetched results without re-querying. **All** shows up to three profiles (with
  **See all** to switch to **People**) above the matching saved posts. A pasted
  `npub`, `note`, `nevent`, or `naddr` opens directly without pills.
- The search field is the system `.searchable` field, so focus, cancel, keyboard
  and VoiceOver behave like every Apple app.
- The field is always shown under the navigation bar. It does not hide while
  the grid scrolls, and it is there again on every return to the Search tab.
- Suggested Accounts are read and ranked only while the active scene shows
  the empty people search. The read uses a worker-owned SwiftData context and
  is cancelled when that view is dismissed, the query changes, or the app
  leaves the foreground.

## Sources (pills)

- **For you**: recent notes with a video from this device's relays, newest
  first. It is the Global scope reduced to video notes. There is no ranking or
  personalization, and the copy never implies one.
- **One pill per enabled My Verse watcher** of the active identity, titled with
  the watcher's title, using that watcher's authors and hashtags (the same
  `FeedScope.verse` the Home feed builds, one watcher at a time).
- A leading circular button opens Edit My Verse (the same editor as Home), so
  interests are added where they live; a new or changed watcher appears as a
  pill. It shows only when there is an identity to own the watchers.
- The selected pill is remembered for the session.

## What counts as a video note

A NIP-71 short video (kind 22) uses the URL from its typed video metadata.
The grid also shows the videos it already finds in ordinary posts. A cheap
first pass (`VideoNoteDetection.mayContainVideo`: an
`imeta` that declares `video/*`, or a link with a video extension) avoids
rendering ordinary posts that cannot have one. The event store preserves
`imeta`, including for videos without a file extension. Reposts are shown
as their original post.

## Loading and "no videos"

Search's existing relay pages already include kind 22. These pages also
carry ordinary posts, which Search checks for video attachments.

1. The cache answers first: cached notes of the source that have a video show
   before any relay page. They are read, decoded and scanned off the main
   thread, so opening Search never waits for them; skeletons fill the grid
   until then.
2. Then Search reads ordinary pages on the enabled read relays in bounded
   groups and picks videos from every relay's page. Each relay advances only
   after a completed page. One load reads up to its round budget and stops
   when the current batch fills. An unanswered relay holds its position and is
   skipped for the rest of that load, so the relays that answered can keep
   moving.
3. The initial batch shows up to 15 videos. Older batches append up to 12
   videos in the same grid. Candidates beyond a batch stay available for
   the next batch, even after their relay advances its cursor. Skeletons fill
   the trailing grid rows as results arrive. A forward scroll to the footer
   after a filled batch starts one older load per gesture; sparse batches
   offer **Search Older Posts**.
4. An incomplete read with no usable results offers **Try Again**. When the
   relays have finished and the buffered candidates are consumed, the grid
   shows its end message. For you offers **Edit My Verse** when the selected
   account has no enabled watchers with interests. Offline and missing read
   relays have their own states.
5. Pulling from the top shows the branded refresh logo under the source pills.
   The recent scan prepends new tiles and keeps the loaded grid and older
   relay positions. It stops scanning a relay after reaching the previous
   grid head or the refresh budget.

## Videos that do not play

A video is listed only once it is known to load, and a dead one is not offered
again for a while.

- **Checked before listing.** With attachments loading automatically, each new
  batch makes the videos' posters (the first frame) before it is shown, at most
  `maximumConcurrentChecks` at once, and the grid updates once per batch.
  Getting a poster means the host exists, the server answered and the device
  reads the format. Before the poster, `VideoTrackCheck` asks for a video
  track this device can decode: a file with only sound, or a picture in a codec
  without a decoder here (AV1 or VP9 on many devices and the Simulator), would
  play as audio under a still poster, so it counts as a permanent failure. Cached videos whose poster is already on disk show at once.
- **Permanent failures hide a video**: unknown host, bad or unsupported
  address, the file is missing (HTTP 404) or forbidden (403), the format cannot
  be read. **Passing failures do not**: offline, timeouts, refused connections,
  server errors and unknown causes keep the video, which is tried again later.
  `VideoFailureClassifier` reads the error and every error under it.
- `VideoPlayabilityStore` remembers permanent failures on disk for three days
  (at most 500), so a dead link is not tried on every launch and comes back if
  it revives. A video that later plays or gives a poster is listed again.
  Wipe Local Data clears it.
- **The next reel video is checked too**: its prepared player failing
  permanently takes it out of the list ahead of the viewer, never the page in
  view.
- **A page that fails while in view** stops its sound, keeps its place and
  shows "This video can't be played." with Try Again for a passing failure, or
  why it cannot play for a permanent one; the author and text stay. The player
  runs the same picture check once its item is ready, so a video listed before
  the check (from the cache, or with Ask First) never plays as sound alone. The
  post's own video shows the same notice. It is gone from
  the grid once the person leaves the page.
- With **Ask First** nothing is downloaded, so nothing is checked ahead; only
  the page error applies.

- **YouTube links are not reel videos.** Only a direct video file or stream
  (`EventContentEmbed.video`) makes a note a reel; a YouTube link plays in
  YouTube's own player in the post. A note with both is listed for its file.

## Tiles

- 3:4, three columns, two-point gutters, edge to edge.
- The poster comes from `ChatMediaDerivativeStore` (first frame of the video),
  downsampled to the tile.
- Bottom-left: a heart and the like count.
- Safety, the same rules as the feed:
  - hidden notes, blocked authors and notes whose content warning is not
    displayable are not listed;
  - attachment loading **Ask First**: no poster is downloaded; the tile is a
    skeleton with the like count;
  - **Always blur loaded media**: the poster is blurred.
- VoiceOver: "Video by <name>, <n> likes", opens the reel.

## Likes

- A lower bound, like every counter in the app: the distinct people whose
  kind 7 reaction to the note is a like (`+`, ❤), from the cache plus a
  targeted query.
- The targeted query is batched per screen, never per tile: one one-shot query
  per active relay (`kinds: [7]`, `#e` with the visible notes, chunks of 40
  ids), with a relay concurrency limit that never reduces which relays are
  asked. Results are kept for the session in memory, never persisted (stored
  reactions drive Activity and are pruned).
- The reel shows the same number: its like count is the larger of the cached
  supplement and the session count.

## Reel

- Tapping a tile pushes a typed Reel route. The tapped video begins a group
  of up to ten videos, prioritized by shared hashtags, then author, then the
  grid source. Each stage checks the cache first and can request one bounded
  recent page from the read relays. Stalled relays are skipped for the
  remaining stages of that group. The poster checks are shared with the grid.
- The next unseen tile from the grid snapshot starts the next group
  automatically. Videos in the grid are reserved for their place in the
  queue; already listed events cannot appear twice. Only future, unprepared
  pages within an active group can change order.
- The last four reels are kept for the session (`VideoFeedStore`). Native
  vertical paging retains one full-size tail page. It uses the same avatar
  anchor and caption area as the video pages, and slides the first arriving
  video into place when the placeholder is visible.
- At the end of the grid snapshot, **Load More Videos** appends the next
  grid batch to the queue on request. An incomplete scan offers **Try
  Again**. A completed history shows a short end message, with **Edit My
  Verse** for For you when the selected account has no enabled watchers
  with interests.
- The next page's video is prepared while the current one plays
  (`EventVideoSessionStore.prepare`): one paused, muted player that buffers the
  first `preparedBufferDuration` seconds (4 s) and prerolls, so the swipe starts
  on a ready frame. One video at a time; it moves with the current page, is
  released when the reel closes and on a memory warning, and is skipped with
  Ask First, in Low Data Mode and offline. Its bytes go through
  `RemoteVideoCache` like any playback.
- The poster stays on the page until the player has drawn its first frame
  (`AVPlayerLayer.isReadyForDisplay`): while the video starts, the poster stays
  sharp under a shimmer, so a page never goes black. With no poster yet, the
  page is a skeleton.
- The page in view plays (muted until the person turns sound on, as in the
  feed); the others are paused. It plays even when feed autoplay is off: opening
  a video is the request to watch it. Leaving the screen stops it.
- Each page is the feed card in a reel layout (`FeedEventView`, `.reel`): the
  video fills the page width and is vertically centered on the full viewport,
  including the area behind the navigation bar. Landscape videos retain their
  composition; a video taller than the viewport is cropped evenly at the top
  and bottom. The poster and skeleton use the same geometry. The author and
  two lines of text are at the bottom, with the feed actions on the right:
  like, comments (opens the thread), repost and quote, zaps, share and the
  event menu. Same code paths, so publishing, safety and reports behave
  identically.
- Opening the post (its text or the comments) continues the same video on the
  post's screen, without a jump: right before the push the page hands its
  player over (`EventVideoSessionStore.handOff`), parked on the current frame
  and position, and the post's video takes that same player. It keeps playing
  if it was playing and stays paused if it was paused. Going back, the reel
  page takes it again from where the post left it.
- Content warnings and the Ask First setting apply on the page as in the feed.

## Ownership

| State | Owner |
| --- | --- |
| Grid tiles, cursors, load phase per source | `VideoFeedController` (one per source, kept by `VideoFeedStore` for the session) |
| A tile's reel: its grid snapshot, related groups and pages | `VideoReelFeedController` (one per opened tile; the last four kept by `VideoFeedStore`) |
| Session like counts | `VideoLikeCounter` |
| Selected pill, search activity | `SearchView` |
| Playing page | `EventVideoPlaybackCenter`, as for every inline video |

## Tests

- Video detection matches the presentation (`videoUrl`) and skips image-only
  and text notes.
- A load stops at its page budget and at its target, keeps the cursor, and
  never advances past an incomplete relay page.
- Sparse load: "search further" while history remains, final empty when exhausted.
- Grid placeholders complete partially loaded rows. Unconsumed candidates are
  available for the next older batch.
- Reel groups continue down the snapshot; explicit extension adds only tiles
  after the previous boundary and skips ineligible or already played IDs.
- Like counting: distinct likers only, non-like reactions ignored, cache and
  fetched likers merged.
- Verse pills: one per enabled watcher of the active identity, in order.
- The search field stays visible, in the same place, after leaving the Search
  tab and returning.
- In a regular width, Suggested Accounts outlive the search field until they
  are closed; in a compact width they end with it.
