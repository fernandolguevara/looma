# Search video grid and reels

The Search screen opens on a grid of videos, like a reels grid. Searching for
people keeps working as before.

## Screen states

- **Resting** (search not active, empty text): a row of source pills and a
  three-column grid of video tiles. The pills stay in place; the grid scrolls
  under them, and its pull to refresh shows the logo just below the pills.
- **Searching** (the system search field is active, or it has text): the grid
  is replaced by the existing list: Suggested Accounts while the text is empty,
  profile results while typing. Leaving the field with empty text brings the
  grid back, at the same scroll position and source.
- The search field is the system `.searchable` field, so focus, cancel, keyboard
  and VoiceOver behave like every Apple app.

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

A kind 1 note whose rendered presentation has a video (`EventPresentationModel.videoUrl`,
the same value the feed card plays), so the grid never lists a note the reel
cannot play. A cheap first pass (`VideoNoteDetection.mayContainVideo`: an
`imeta` that declares `video/*`, or a link with a video extension) avoids
rendering notes that cannot have one. Notes read back from the cache keep no
`imeta`, so a video without a file extension is found from relay pages, not
from the cache. Reposts are shown as their original note. Nothing new is
subscribed: no new kinds (NIP-71 video events need the full "adding a direct
event kind" checklist first).

## Loading and "no videos"

Relays cannot filter by "has a video", so video notes are found by reading
ordinary feed pages.

1. The cache answers first: cached notes of the source that have a video show
   immediately.
2. Then relay pages of the source are read with `fetchOlderFeedPage` (its cursor
   rules, never past a relay that has not completed), and only video notes are
   kept. One load reads at most `pagesPerLoad` pages and stops early once it
   has added `targetPerLoad` videos.
3. The grid shows at most 15 tiles (`VideoFeedController.maximumItems`), like
   other video grids: a front page, not the whole list. Opening it rebuilds it
   from the newest posts, and a pull to refresh does again, swapping it in at
   once (what is shown stays until then, and stays if nothing comes back).
   It has no loader at its end.
4. When a load ends without videos:
   - relays still have older posts: the grid (or the empty state) says that no
     videos were found in the recent posts and offers **Search Older Posts**,
     which runs one more bounded load. It never loops on its own.
   - relays are exhausted: "No videos on your relays yet" for For you, or "No
     videos in this Verse yet" with Edit My Verse.
   - no relays or the network is off: the same states the Home feed uses.
5. Pull to refresh reloads the source from the newest posts, with the feed's own
   branded pull (`FeedPullRefresh`, the logo), not the system spinner.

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

- Tapping a tile pushes a reel screen (typed route) on the current navigation
  stack. **Each tile opens its own reel** (`VideoReelFeedController`): the
  tapped video first, then, in stages:
  1. videos that share its hashtags, asked for by `#t` on the relays; within
     each batch those sharing more of its hashtags come first, then newest;
  2. the author's other videos;
  3. more videos of the grid's source.
  Videos the grid shows are left out, so every tile brings new ones. Only exact
  hashtags relate videos: nothing guesses that two different tags mean the
  same. A stage moves on when its relays have no older posts; when all are
  done the reel ends. Each video is checked like the grid's before it is
  listed.
- **Never waiting on an empty second page**: when the reel opens, every stage
  first reads the cache. Cached videos already checked (poster on disk) join
  at once; the rest, and relay results, are checked four at a time and each
  group joins as soon as it passes.
- **Order**: pages not seen yet are kept ordered by `VideoReelRank` (earlier
  stage, then more shared hashtags, then newest), so a better match that
  arrives late goes ahead of weaker ones still to come. The pages already
  seen and the next one (the prepared video) never move.
- The last four reels are kept for the session (`VideoFeedStore`), so going
  back to one from a post finds it where it was.
- Vertical paging (`ScrollView` with `.scrollTargetBehavior(.paging)`), one
  video per page. The next bounded load starts as the end comes near. After the
  last available video there is one full-size page shared by the loading and
  end states. It shows a skeleton during a load and a short message when the
  load ends without another video. If a new video arrives while that page is
  visible, the reel selects the first arriving video. The skeleton and video
  share the same avatar size, caption area and safe-area insets.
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
  video fills the page (fit, never cropped), the author and two lines of text
  at the bottom, and the same actions as the feed in a column on the right:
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
| A tile's reel: its stages, cursor and pages | `VideoReelFeedController` (one per opened tile; the last four kept by `VideoFeedStore`) |
| Session like counts | `VideoLikeCounter` |
| Selected pill, search activity | `SearchView` |
| Playing page | `EventVideoPlaybackCenter`, as for every inline video |

## Tests

- Video detection matches the presentation (`videoUrl`) and skips image-only
  and text notes.
- A load stops at its page budget and at its target, keeps the cursor, and
  never advances past an incomplete relay page.
- Empty load: "search further" while not exhausted, final empty when exhausted.
- Like counting: distinct likers only, non-like reactions ignored, cache and
  fetched likers merged.
- Verse pills: one per enabled watcher of the active identity, in order.
