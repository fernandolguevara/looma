// a

import Foundation
import NostrKit

/// Typed post kinds resolved by the reference lookup, also used by the feed
/// and thread parsers.
enum LookupOnlyEventKind {
  /// NIP-88 poll.
  static let poll = 1068
  /// NIP-A0 voice message.
  static let voiceMessage = 1222
  /// NIP-A0 voice reply.
  static let voiceReply = 1244
  /// NIP-68 picture post.
  static let picture = 20
  /// NIP-71 normal/horizontal video post.
  static let video = 21
  /// NIP-71 short/vertical video post.
  static let shortVideo = 22
  /// NIP-71 addressable normal/horizontal video post.
  static let addressableVideo = 34235
  /// NIP-71 addressable short/vertical video post.
  static let addressableShortVideo = 34236
  /// NIP-94 file metadata event.
  static let fileMetadata = 1063
  /// NIP-84 highlight event.
  static let highlight = 9802

  static let all: [Int] = [
    poll, voiceMessage, voiceReply, picture, video, shortVideo, addressableVideo,
    addressableShortVideo, fileMetadata, highlight,
  ]

  static func contains(_ kind: Int) -> Bool {
    all.contains(kind)
  }

  static func isVideoKind(_ kind: Int) -> Bool {
    kind == video || kind == shortVideo || kind == addressableVideo || kind == addressableShortVideo
  }

  /// NIP-71 videos named by an address, whose author can replace them.
  static func isAddressableVideoKind(_ kind: Int) -> Bool {
    kind == addressableVideo || kind == addressableShortVideo
  }

  static func isShortVideoKind(_ kind: Int) -> Bool {
    kind == shortVideo || kind == addressableShortVideo
  }

  /// One relay filter object that selects the event with this id.
  static func filterJSON(id: String) -> String? {
    let filter: [String: Any] = ["ids": [id], "kinds": all, "limit": 1]
    guard let data = try? JSONSerialization.data(withJSONObject: filter, options: [.sortedKeys])
    else { return nil }
    return String(data: data, encoding: .utf8)
  }
}

/// A typed event resolved by id, with its full post model when supported.
struct LookupOnlyEvent: Hashable, Sendable, Identifiable {
  enum Content: Hashable, Sendable {
    case poll(NostrPoll)
    case voiceMessage(NostrVoiceMessage)
    case picture(NostrPicturePost)
    case video(NostrVideoPost)
    case fileMetadata(NostrFileMetadata)
    case highlight(NostrHighlight)

    var eventKind: Int {
      switch self {
      case .poll: return LookupOnlyEventKind.poll
      case .voiceMessage(let voice):
        return voice.isReply ? LookupOnlyEventKind.voiceReply : LookupOnlyEventKind.voiceMessage
      case .picture: return LookupOnlyEventKind.picture
      case .video(let video):
        return video.eventKind
      case .fileMetadata: return LookupOnlyEventKind.fileMetadata
      case .highlight: return LookupOnlyEventKind.highlight
      }
    }

    var poll: NostrPoll? {
      guard case .poll(let poll) = self else { return nil }
      return poll
    }

    var isHighlight: Bool {
      if case .highlight = self { return true }
      return false
    }

    var summaryText: String {
      switch self {
      case .poll(let poll):
        let question = poll.question.trimmingCharacters(in: .whitespacesAndNewlines)
        return question.isEmpty ? "Poll" : question
      case .voiceMessage:
        return "Voice message"
      case .picture(let post):
        let title = post.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { return title }
        let description = post.description.trimmingCharacters(in: .whitespacesAndNewlines)
        return description.isEmpty ? "Picture" : description
      case .video(let post):
        let title = post.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { return title }
        let description = post.description.trimmingCharacters(in: .whitespacesAndNewlines)
        return description.isEmpty ? (post.isShort ? "Short video" : "Video") : description
      case .fileMetadata(let file):
        let description = file.description.trimmingCharacters(in: .whitespacesAndNewlines)
        if !description.isEmpty { return description }
        return file.displayName
      case .highlight(let highlight):
        if !highlight.comment.isEmpty { return highlight.comment }
        if !highlight.quote.isEmpty { return highlight.quote }
        return "Highlight"
      }
    }
  }

  let id: String
  let kind: Int
  let publicKey: String
  let createdAt: Date
  let tags: [NostrTag]
  let content: Content
  let post: FeedItem?

  var expiresAt: Date? { NIP40.expiration(in: tags) }

  /// Same content-warning rules as notes, so a quote cannot bypass them.
  var contentWarning: (isSensitive: Bool, reason: String) {
    ContentSafetyPolicy.contentWarning(from: tags)
  }

  init(
    id: String,
    kind: Int,
    publicKey: String,
    createdAt: Date,
    tags: [NostrTag] = [],
    content: Content,
    post: FeedItem? = nil
  ) {
    self.id = id
    self.kind = kind
    self.publicKey = publicKey
    self.createdAt = createdAt
    self.tags = tags
    self.content = content
    self.post = post
  }

  init?(event: Event) {
    guard !NIP40.hasExpired(NIP40.expiration(of: event)) else { return nil }
    let kind = event.kind.integerValue
    guard let content = Self.parseContent(event) else { return nil }
    self.init(
      id: event.id,
      kind: kind,
      publicKey: event.publicKey.lowercased(),
      createdAt: Date(timeIntervalSince1970: TimeInterval(event.createdAt.timestamp)),
      tags: event.tags.map(NostrTag.init(eventTag:)),
      content: content,
      post: FeedItem(networkEvent: event, includeReplies: true)
    )
  }

  static func parseContent(_ event: Event) -> Content? {
    switch event.kind.integerValue {
    case LookupOnlyEventKind.poll:
      return NostrPoll(event: event).map(Content.poll)
    case LookupOnlyEventKind.voiceMessage, LookupOnlyEventKind.voiceReply:
      return NostrVoiceMessage(event: event).map(Content.voiceMessage)
    case LookupOnlyEventKind.picture:
      return NostrPicturePost(event: event).map(Content.picture)
    case LookupOnlyEventKind.video,
      LookupOnlyEventKind.shortVideo,
      LookupOnlyEventKind.addressableVideo,
      LookupOnlyEventKind.addressableShortVideo:
      return NostrVideoPost(event: event).map(Content.video)
    case LookupOnlyEventKind.fileMetadata:
      return NostrFileMetadata(event: event).map(Content.fileMetadata)
    case LookupOnlyEventKind.highlight:
      return NostrHighlight(event: event).map(Content.highlight)
    default:
      return nil
    }
  }
}

// MARK: - NIP-88 polls

/// A NIP-88 poll (kind 1068): the content is the question, `option` tags are
/// the choices, `polltype` is single or multiple choice, `endsAt` closes it
/// and `relay` tags say where responses (kind 1018) belong.
struct NostrPoll: Hashable, Sendable {
  static let kind = LookupOnlyEventKind.poll
  static let responseKind = 1018
  static let maximumOptions = 20
  static let maximumResponses = 500

  struct Option: Hashable, Sendable, Identifiable {
    let id: String
    let label: String
  }

  let id: String
  let publicKey: String
  let question: String
  let options: [Option]
  let isMultipleChoice: Bool
  let endsAt: Date?
  let relayHints: [String]

  init(
    id: String,
    publicKey: String,
    question: String,
    options: [Option],
    isMultipleChoice: Bool = false,
    endsAt: Date? = nil,
    relayHints: [String] = []
  ) {
    self.id = id
    self.publicKey = publicKey
    self.question = question
    self.options = options
    self.isMultipleChoice = isMultipleChoice
    self.endsAt = endsAt
    self.relayHints = relayHints
  }

  /// `nil` unless this is a kind 1068 event with at least two usable options.
  init?(event: Event) {
    guard event.kind.integerValue == Self.kind else { return nil }
    self.init(id: event.id, publicKey: event.publicKey, question: event.content, tags: event.tags.map(NostrTag.init(eventTag:)))
  }

  init?(id: String, publicKey: String, question: String, tags: [NostrTag]) {
    let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !question.isEmpty else { return nil }
    var seen = Set<String>()
    var options: [Option] = []
    for tag in tags where tag.id == "option" && tag.values.count >= 2 {
      let optionID = tag.values[0]
      let label = tag.values[1].trimmingCharacters(in: .whitespacesAndNewlines)
      guard !optionID.isEmpty, !label.isEmpty, seen.insert(optionID).inserted else { continue }
      options.append(Option(id: optionID, label: label))
      if options.count == Self.maximumOptions { break }
    }
    guard options.count >= 2 else { return nil }

    func value(_ name: String) -> String? {
      tags.first { $0.id == name }?.values.first
    }

    self.init(
      id: id,
      publicKey: publicKey.lowercased(),
      question: question,
      options: options,
      isMultipleChoice: value("polltype") == "multiplechoice",
      endsAt: value("endsAt").flatMap(Int64.init).map { Date(timeIntervalSince1970: TimeInterval($0)) },
      relayHints: tags.filter { $0.id == "relay" }.compactMap { $0.values.first }
    )
  }

  func isEnded(at now: Date = Date()) -> Bool {
    endsAt.map { $0 <= now } ?? false
  }

  /// One relay filter object that selects this poll's responses.
  var responsesFilterJSON: String? {
    let filter: [String: Any] = [
      "kinds": [Self.responseKind],
      "#e": [id],
      "limit": Self.maximumResponses,
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: filter, options: [.sortedKeys])
    else { return nil }
    return String(data: data, encoding: .utf8)
  }
}

/// Votes counted the NIP-88 way: one response per person (their latest one
/// that was sent before the poll ended), and only the first choice of a
/// single-choice poll.
struct NostrPollTally: Hashable, Sendable {
  struct Response: Hashable, Sendable {
    let publicKey: String
    let createdAt: Date
    let optionIDs: [String]

    init(publicKey: String, createdAt: Date, optionIDs: [String]) {
      self.publicKey = publicKey.lowercased()
      self.createdAt = createdAt
      self.optionIDs = optionIDs
    }

    /// `nil` unless `event` is a kind 1018 response that references `pollID`.
    init?(event: Event, pollID: String) {
      guard event.kind.integerValue == NostrPoll.responseKind,
        event.tags.contains(where: { $0.id == "e" && $0.otherInformation.first == pollID })
      else {
        return nil
      }
      self.init(
        publicKey: event.publicKey,
        createdAt: Date(timeIntervalSince1970: TimeInterval(event.createdAt.timestamp)),
        optionIDs: event.tags.filter { $0.id == "response" }.compactMap { $0.otherInformation.first }
      )
    }
  }

  let votesByOption: [String: Int]
  let voterCount: Int
  /// The choices of the viewing key, empty when it has not answered.
  let viewerChoices: Set<String>

  init(votesByOption: [String: Int], voterCount: Int, viewerChoices: Set<String>) {
    self.votesByOption = votesByOption
    self.voterCount = voterCount
    self.viewerChoices = viewerChoices
  }

  init(poll: NostrPoll, responses: [Response], viewerPublicKey: String?) {
    let validOptions = Set(poll.options.map(\.id))
    var latest: [String: Response] = [:]
    for response in responses {
      if let endsAt = poll.endsAt, response.createdAt > endsAt { continue }
      if let current = latest[response.publicKey], current.createdAt >= response.createdAt {
        continue
      }
      latest[response.publicKey] = response
    }

    let viewer = viewerPublicKey?.lowercased()
    var votes: [String: Int] = [:]
    var viewerChoices = Set<String>()
    var voters = 0
    for (publicKey, response) in latest {
      let valid = response.optionIDs.filter(validOptions.contains)
      let choices = poll.isMultipleChoice ? Array(Set(valid)) : Array(valid.prefix(1))
      guard !choices.isEmpty else { continue }
      voters += 1
      for choice in choices { votes[choice, default: 0] += 1 }
      if publicKey == viewer { viewerChoices = Set(choices) }
    }

    self.init(votesByOption: votes, voterCount: voters, viewerChoices: viewerChoices)
  }

  init(poll: NostrPoll, events: [Event], viewerPublicKey: String?) {
    self.init(
      poll: poll,
      responses: events.compactMap { Response(event: $0, pollID: poll.id) },
      viewerPublicKey: viewerPublicKey
    )
  }

  /// `tally` with the viewer's own vote added before relays echo it back.
  init(merging tally: NostrPollTally?, viewerResponse: Response, poll: NostrPoll) {
    let validOptions = Set(poll.options.map(\.id))
    let valid = viewerResponse.optionIDs.filter(validOptions.contains)
    let choices = poll.isMultipleChoice ? Array(Set(valid)) : Array(valid.prefix(1))

    var votes = tally?.votesByOption ?? [:]
    for choice in choices { votes[choice, default: 0] += 1 }
    self.init(
      votesByOption: votes,
      voterCount: (tally?.voterCount ?? 0) + (choices.isEmpty ? 0 : 1),
      viewerChoices: Set(choices)
    )
  }

  /// The share of voters who picked `optionID`, 0…1.
  func share(of optionID: String) -> Double {
    guard voterCount > 0 else { return 0 }
    return Double(votesByOption[optionID] ?? 0) / Double(voterCount)
  }
}

// MARK: - NIP-A0 voice messages

/// A NIP-A0 voice message: the content is the audio file's address, and an
/// `imeta` tag may carry its waveform and duration.
struct NostrVoiceMessage: Hashable, Sendable {
  /// Matches the chat player's bar count.
  static let maximumBars = 44

  let url: URL
  /// Amplitudes scaled to 0.15…1, exactly `maximumBars` values, so the bars are
  /// as thin as a direct message's whatever resolution the event sent. Empty
  /// when the event carries no waveform: the file cannot be analyzed without
  /// downloading it.
  let samples: [Double]
  /// Zero when the event does not say. The player learns it once audio loads.
  let duration: TimeInterval
  let isReply: Bool

  init(url: URL, samples: [Double] = [], duration: TimeInterval = 0, isReply: Bool = false) {
    self.url = url
    self.samples = samples
    self.duration = duration.isFinite ? max(0, duration) : 0
    self.isReply = isReply
  }

  /// `nil` unless this is a kind 1222 or 1244 event whose content is one
  /// http(s) address.
  init?(event: Event) {
    let kind = event.kind.integerValue
    guard kind == LookupOnlyEventKind.voiceMessage || kind == LookupOnlyEventKind.voiceReply else {
      return nil
    }

    let address = event.content.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !address.contains(where: \.isWhitespace),
      let url = URL(string: address),
      let scheme = url.scheme?.lowercased(),
      ["http", "https"].contains(scheme),
      url.host?.isEmpty == false
    else {
      return nil
    }

    let fields = Self.metadataFields(for: url, in: event.tags.map(NostrTag.init(eventTag:)))
    let amplitudes = (fields["waveform"] ?? "")
      .split(separator: " ")
      .compactMap { Double($0) }
      .filter(\.isFinite)

    self.init(
      url: url,
      samples: Self.bars(from: amplitudes),
      duration: fields["duration"].flatMap(TimeInterval.init) ?? 0,
      isReply: kind == LookupOnlyEventKind.voiceReply
    )
  }

  /// The `imeta` fields describing `url`, or the only `imeta` tag when none
  /// names it (some clients normalize the address differently).
  private static func metadataFields(for url: URL, in tags: [NostrTag]) -> [String: String] {
    let candidates = tags.filter { $0.id == "imeta" }.map { tag -> [String: String] in
      var fields: [String: String] = [:]
      for value in tag.values {
        let parts = value.split(separator: " ", maxSplits: 1).map(String.init)
        if parts.count == 2 { fields[parts[0]] = parts[1] }
      }
      return fields
    }
    return candidates.first { $0["url"] == url.absoluteString }
      ?? (candidates.count == 1 ? candidates[0] : [:])
  }

  /// Resamples to `maximumBars` values (averaging a longer waveform, or
  /// interpolating between the points of a shorter one) and stretches the
  /// range so quiet and loud passages stay distinguishable.
  static func bars(from amplitudes: [Double]) -> [Double] {
    guard !amplitudes.isEmpty else { return [] }

    let count = maximumBars
    let buckets: [Double]
    if amplitudes.count >= count {
      buckets = (0..<count).map { index in
        let start = index * amplitudes.count / count
        let end = max(start + 1, (index + 1) * amplitudes.count / count)
        let slice = amplitudes[start..<end]
        return slice.reduce(0, +) / Double(slice.count)
      }
    } else if amplitudes.count == 1 {
      buckets = Array(repeating: amplitudes[0], count: count)
    } else {
      let lastIndex = amplitudes.count - 1
      buckets = (0..<count).map { index in
        let position = Double(index) * Double(lastIndex) / Double(count - 1)
        let lower = Int(position.rounded(.down))
        let upper = min(lower + 1, lastIndex)
        let fraction = position - Double(lower)
        return amplitudes[lower] + (amplitudes[upper] - amplitudes[lower]) * fraction
      }
    }
    guard let low = buckets.min(), let high = buckets.max(), high > low else {
      return buckets.map { _ in 0.6 }
    }
    return buckets.map { 0.15 + 0.85 * ($0 - low) / (high - low) }
  }
}

// MARK: - NIP-68 picture posts

/// A NIP-68 picture post (kind 20): the pictures are `imeta` tags, the `title`
/// tag names the post and the content describes it. A picture counts when its
/// address is http(s) and its stated type, if any, is an image; a post without
/// one is unsupported.
struct NostrPicturePost: Hashable, Sendable {
  static let maximumPictures = 20

  struct Picture: Hashable, Sendable {
    let url: URL
    /// The picture's own description (`alt`), for VoiceOver.
    let altText: String?
  }

  let title: String
  let description: String
  let pictures: [Picture]

  init(title: String = "", description: String = "", pictures: [Picture]) {
    self.title = title
    self.description = description
    self.pictures = pictures
  }

  init?(event: Event) {
    guard event.kind.integerValue == LookupOnlyEventKind.picture else { return nil }
    let tags = event.tags.map(NostrTag.init(eventTag:))

    var seen = Set<String>()
    let pictures = tags.filter { $0.id == "imeta" }.compactMap { tag -> Picture? in
      let fields = Self.fields(of: tag)
      guard let address = fields["url"],
        let url = URL(string: address),
        let scheme = url.scheme?.lowercased(),
        ["http", "https"].contains(scheme),
        url.host?.isEmpty == false,
        fields["m"].map({ $0.lowercased().hasPrefix("image/") }) ?? true,
        seen.insert(url.absoluteString).inserted
      else {
        return nil
      }
      let alt = fields["alt"]?.trimmingCharacters(in: .whitespacesAndNewlines)
      return Picture(url: url, altText: alt?.isEmpty == false ? alt : nil)
    }
    guard !pictures.isEmpty else { return nil }

    self.init(
      title: tags.first { $0.id == "title" }?.values.first?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
      description: event.content.trimmingCharacters(in: .whitespacesAndNewlines),
      pictures: Array(pictures.prefix(Self.maximumPictures))
    )
  }

  /// An `imeta` tag's `key value` fields.
  fileprivate static func fields(of tag: NostrTag) -> [String: String] {
    var fields: [String: String] = [:]
    for value in tag.values {
      let parts = value.split(separator: " ", maxSplits: 1).map(String.init)
      if parts.count == 2, fields[parts[0]] == nil { fields[parts[0]] = parts[1] }
    }
    return fields
  }
}

// MARK: - NIP-71 video posts

/// A NIP-71 video: `kind: 21` or `34235` normal, `kind: 22` or `34236` short/vertical.
/// Reads `imeta` video entries first and falls back to top-level `url`/`m`/`dim` tags.
/// The address may be a YouTube page instead of a file; clients that mirror
/// YouTube give the type of its thumbnail, so the type is not asked of those.
struct NostrVideoPost: Hashable, Sendable {
  let url: URL
  let title: String
  let description: String
  let altText: String?
  let previewImageURL: URL?
  let width: Int?
  let height: Int?
  let duration: TimeInterval?
  let isShort: Bool
  let isAddressable: Bool

  var eventKind: Int {
    switch (isShort, isAddressable) {
    case (true, true): return LookupOnlyEventKind.addressableShortVideo
    case (true, false): return LookupOnlyEventKind.shortVideo
    case (false, true): return LookupOnlyEventKind.addressableVideo
    case (false, false): return LookupOnlyEventKind.video
    }
  }

  /// The YouTube video this post is, nil when `url` is a file.
  var youTube: YouTubeEmbed? { YouTubeEmbed(url: url) }

  init(
    url: URL,
    title: String = "",
    description: String = "",
    altText: String? = nil,
    previewImageURL: URL? = nil,
    width: Int? = nil,
    height: Int? = nil,
    duration: TimeInterval? = nil,
    isShort: Bool = false,
    isAddressable: Bool = false
  ) {
    self.url = url
    self.title = title
    self.description = description
    self.altText = altText
    self.previewImageURL = previewImageURL
    self.width = width
    self.height = height
    self.duration = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    self.isShort = isShort
    self.isAddressable = isAddressable
  }

  init?(event: Event) {
    let kind = event.kind.integerValue
    guard LookupOnlyEventKind.isVideoKind(kind) else {
      return nil
    }
    let tags = event.tags.map(NostrTag.init(eventTag:))
    func tagValue(_ name: String) -> String? {
      tags.first { $0.id == name }?.values.first?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var resolvedURL: URL?
    var altText: String?
    var previewImageURL: URL?
    var dimensions: (width: Int, height: Int)?
    var duration: TimeInterval?

    for tag in tags where tag.id == "imeta" {
      let fields = NostrPicturePost.fields(of: tag)
      guard let candidate = fields["url"].flatMap(Self.webURL),
        Self.isVideo(candidate, mimeType: fields["m"])
      else { continue }
      resolvedURL = candidate
      let alt = fields["alt"]?.trimmingCharacters(in: .whitespacesAndNewlines)
      altText = alt?.isEmpty == false ? alt : nil
      previewImageURL = fields["image"].flatMap(Self.webURL) ?? fields["thumb"].flatMap(Self.webURL)
      dimensions = fields["dim"].flatMap(Self.parseDimensions)
      duration = fields["duration"].flatMap(TimeInterval.init)
      break
    }

    if resolvedURL == nil {
      guard let candidate = tagValue("url").flatMap(Self.webURL),
        Self.isVideo(candidate, mimeType: tagValue("m"))
      else { return nil }
      resolvedURL = candidate
      let alt = tagValue("alt")
      altText = alt?.isEmpty == false ? alt : nil
      previewImageURL = tagValue("thumb").flatMap(Self.webURL) ?? tagValue("image").flatMap(Self.webURL)
      dimensions = tagValue("dim").flatMap(Self.parseDimensions)
      duration = tagValue("duration").flatMap(TimeInterval.init)
    }

    guard let url = resolvedURL else { return nil }
    self.init(
      url: url,
      title: tagValue("title") ?? "",
      description: event.content.trimmingCharacters(in: .whitespacesAndNewlines),
      altText: altText,
      previewImageURL: previewImageURL,
      width: dimensions?.width,
      height: dimensions?.height,
      duration: duration,
      isShort: LookupOnlyEventKind.isShortVideoKind(kind),
      isAddressable: kind == LookupOnlyEventKind.addressableVideo
        || kind == LookupOnlyEventKind.addressableShortVideo
    )
  }

  private static func isVideo(_ url: URL, mimeType: String?) -> Bool {
    YouTubeEmbed(url: url) != nil || (mimeType.map(isVideoMIMEType) ?? true)
  }

  fileprivate static func isVideoMIMEType(_ raw: String) -> Bool {
    let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return lowered.hasPrefix("video/")
      || lowered == "application/x-mpegurl"
      || lowered == "application/vnd.apple.mpegurl"
  }

  fileprivate static func webURL(_ raw: String) -> URL? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.contains(where: \.isWhitespace),
      let url = URL(string: trimmed),
      let scheme = url.scheme?.lowercased(),
      ["http", "https"].contains(scheme),
      url.host?.isEmpty == false
    else { return nil }
    return url
  }

  fileprivate static func parseDimensions(_ raw: String) -> (width: Int, height: Int)? {
    let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      .split(separator: "x", maxSplits: 1)
    guard parts.count == 2,
      let width = Int(parts[0]),
      let height = Int(parts[1]),
      width > 0,
      height > 0
    else { return nil }
    return (width, height)
  }
}

// MARK: - NIP-94 file metadata

/// A NIP-94 file metadata event (`kind: 1063`): `url` names the shared asset,
/// `m` gives its MIME type, `dim` and `size` describe its geometry and byte size,
/// and `content` provides the caption.
struct NostrFileMetadata: Hashable, Sendable {
  enum MediaKind: Hashable, Sendable {
    case image
    case video
    case audio
    case file
  }

  let url: URL
  let mimeType: String?
  let mediaKind: MediaKind
  let description: String
  let altText: String?
  let width: Int?
  let height: Int?
  let byteCount: Int64?

  var displayName: String {
    let last = url.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
    if !last.isEmpty, last != "/" { return last }
    return url.host ?? url.absoluteString
  }

  init(
    url: URL,
    mimeType: String? = nil,
    description: String = "",
    altText: String? = nil,
    width: Int? = nil,
    height: Int? = nil,
    byteCount: Int64? = nil
  ) {
    let normalizedMIME = mimeType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let cleanMIME = normalizedMIME?.isEmpty == false ? normalizedMIME : nil
    self.url = url
    self.mimeType = cleanMIME
    self.mediaKind = Self.classify(mimeType: cleanMIME, url: url)
    self.description = description
    self.altText = altText
    self.width = width
    self.height = height
    self.byteCount = byteCount.flatMap { $0 > 0 ? $0 : nil }
  }

  init?(event: Event) {
    guard event.kind.integerValue == LookupOnlyEventKind.fileMetadata else { return nil }
    let tags = event.tags.map(NostrTag.init(eventTag:))
    func tagValue(_ name: String) -> String? {
      tags.first { $0.id == name }?.values.first?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    guard let url = tagValue("url").flatMap(NostrVideoPost.webURL) else { return nil }
    let dimensions = tagValue("dim").flatMap(NostrVideoPost.parseDimensions)
    let alt = tagValue("alt")
    self.init(
      url: url,
      mimeType: tagValue("m"),
      description: event.content.trimmingCharacters(in: .whitespacesAndNewlines),
      altText: alt?.isEmpty == false ? alt : nil,
      width: dimensions?.width,
      height: dimensions?.height,
      byteCount: tagValue("size").flatMap(Int64.init)
    )
  }

  private static func classify(mimeType: String?, url: URL) -> MediaKind {
    if let mimeType {
      if mimeType.hasPrefix("image/") { return .image }
      if NostrVideoPost.isVideoMIMEType(mimeType) { return .video }
      if mimeType.hasPrefix("audio/") { return .audio }
      return .file
    }
    switch url.pathExtension.lowercased() {
    case "jpg", "jpeg", "png", "gif", "webp", "avif", "heic", "svg":
      return .image
    case "mp4", "mov", "m4v", "webm", "m3u8":
      return .video
    case "mp3", "m4a", "aac", "ogg", "oga", "opus", "wav", "flac":
      return .audio
    default:
      return .file
    }
  }
}

// MARK: - NIP-84 highlights

/// A NIP-84 highlight (`kind: 9802`): `content` carries the highlighted passage,
/// `comment` adds quote-highlight commentary, `context` supplies surrounding prose,
/// and `a`, `e` or `r` names the highlighted article, Nostr event or web page.
struct NostrHighlight: Hashable, Sendable {
  enum Source: Hashable, Sendable {
    case address(NostrAddressReference)
    case event(NostrEventReference)
    case web(URL)
  }

  let quote: String
  let comment: String
  let context: String?
  let source: Source?
  let sourceAuthorPublicKey: String?

  init(
    quote: String,
    comment: String = "",
    context: String? = nil,
    source: Source? = nil,
    sourceAuthorPublicKey: String? = nil
  ) {
    self.quote = quote
    self.comment = comment
    self.context = context
    self.source = source
    self.sourceAuthorPublicKey = sourceAuthorPublicKey?.lowercased()
  }

  init?(event: Event) {
    guard event.kind.integerValue == LookupOnlyEventKind.highlight else { return nil }
    let tags = event.tags.map(NostrTag.init(eventTag:))
    let quote = event.content.trimmingCharacters(in: .whitespacesAndNewlines)
    let comment = tags.first { $0.id == "comment" }?.values.first?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !quote.isEmpty || !comment.isEmpty else { return nil }

    let rawContext = tags.first { $0.id == "context" }?.values.first?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let context = (rawContext?.isEmpty == false && rawContext != quote) ? rawContext : nil

    // Tags the comment brought in point at what it mentions, not at the source.
    let attributionTags = tags.filter { Self.marker(of: $0) != "mention" }
    let pTags = attributionTags.filter { $0.id == "p" }
    let explicitAuthor = pTags.first { Self.marker(of: $0) == "author" }?
      .values.first.flatMap(Self.normalizedPublicKey)

    let singleAuthorFallback: String? = {
      guard pTags.count == 1, let only = pTags.first, Self.marker(of: only) == nil else { return nil }
      return only.values.first.flatMap(Self.normalizedPublicKey)
    }()

    let addressSource = Self.sourceFirst(attributionTags, id: "a").lazy
      .compactMap { tag -> NostrAddressReference? in
        guard let coordinate = tag.values.first else { return nil }
        return NostrAddressReference(
          coordinate: coordinate.trimmingCharacters(in: .whitespacesAndNewlines),
          relayHint: Self.relayHint(of: tag)
        )
      }.first

    let sourceAuthor = explicitAuthor ?? addressSource?.publicKey ?? singleAuthorFallback

    let source: Source?
    if let addressSource {
      source = .address(addressSource)
    } else if let eventTag = Self.sourceFirst(attributionTags, id: "e").first(where: {
      $0.values.first.flatMap(Self.normalizedEventID) != nil
    }), let targetID = eventTag.values.first.flatMap(Self.normalizedEventID) {
      let tagAuthor = eventTag.values.dropFirst(2).prefix(2).compactMap(Self.normalizedPublicKey).first
      source = .event(
        NostrEventReference(
          id: targetID,
          relayHints: Self.relayHint(of: eventTag).map { [$0] } ?? [],
          kind: nil,
          publicKey: tagAuthor ?? sourceAuthor
        )
      )
    } else if let webURL = Self.sourceFirst(attributionTags, id: "r").lazy
      .compactMap({ $0.values.first.flatMap(NostrVideoPost.webURL) }).first
    {
      source = .web(webURL)
    } else {
      source = nil
    }

    self.init(
      quote: quote,
      comment: comment,
      context: context,
      source: source,
      sourceAuthorPublicKey: sourceAuthor
    )
  }

  private static let markers: Set<String> = ["source", "mention", "author", "editor"]

  /// The NIP-84 role written after a tag's target. Clients write it as the last
  /// value, with or without a relay before it (`["e", id, "source"]`).
  private static func marker(of tag: NostrTag) -> String? {
    tag.values.dropFirst().reversed().lazy
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
      .first { markers.contains($0) }
  }

  /// The relay after a tag's target, unless that place holds the marker.
  private static func relayHint(of tag: NostrTag) -> String? {
    guard let hint = tag.values.dropFirst().first?.trimmingCharacters(in: .whitespacesAndNewlines),
      !hint.isEmpty, !markers.contains(hint.lowercased())
    else { return nil }
    return hint
  }

  /// The tags with this name, those marked `source` ahead of unmarked ones.
  private static func sourceFirst(_ tags: [NostrTag], id: String) -> [NostrTag] {
    let named = tags.filter { $0.id == id }
    return named.filter { marker(of: $0) == "source" } + named.filter { marker(of: $0) != "source" }
  }

  private static func normalizedPublicKey(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return hex_decode(trimmed)?.count == 32 ? trimmed : nil
  }

  private static func normalizedEventID(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return hex_decode(trimmed)?.count == 32 ? trimmed : nil
  }
}

// MARK: - NIP-84 highlight passage

/// The one block of text a highlight shows: the highlighted fragment and, when
/// `context` contains it, the text around it. Without a match only the
/// fragment is left.
struct HighlightPassage: Hashable, Sendable {
  let before: String
  let fragment: String
  let after: String

  init(quote: String, context: String?) {
    // Clients may wrap the two tags differently, so any run of whitespace in
    // the quote matches any run of whitespace in the context.
    let pattern = quote.split(whereSeparator: \.isWhitespace)
      .map { NSRegularExpression.escapedPattern(for: String($0)) }
      .joined(separator: "\\s+")
    if let context, !pattern.isEmpty,
      let match = context.range(of: pattern, options: .regularExpression)
    {
      before = String(context[..<match.lowerBound])
      fragment = String(context[match])
      after = String(context[match.upperBound...])
    } else {
      before = ""
      fragment = quote
      after = ""
    }
  }
}
