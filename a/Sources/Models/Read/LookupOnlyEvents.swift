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
  /// NIP-84 highlight.
  static let highlight = 9802

  static let all: [Int] = [poll, voiceMessage, voiceReply, picture, highlight]

  static func contains(_ kind: Int) -> Bool {
    all.contains(kind)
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
    case highlight(NostrHighlight)

    var eventKind: Int {
      switch self {
      case .poll: return LookupOnlyEventKind.poll
      case .voiceMessage(let voice):
        return voice.isReply ? LookupOnlyEventKind.voiceReply : LookupOnlyEventKind.voiceMessage
      case .picture: return LookupOnlyEventKind.picture
      case .highlight: return LookupOnlyEventKind.highlight
      }
    }

    var poll: NostrPoll? {
      guard case .poll(let poll) = self else { return nil }
      return poll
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
  private static func fields(of tag: NostrTag) -> [String: String] {
    var fields: [String: String] = [:]
    for value in tag.values {
      let parts = value.split(separator: " ", maxSplits: 1).map(String.init)
      if parts.count == 2, fields[parts[0]] == nil { fields[parts[0]] = parts[1] }
    }
    return fields
  }
}

// MARK: - NIP-84 highlights

/// The selected material and its source are independent of the author's comment.
struct NostrHighlight: Hashable, Sendable {
  enum Source: Hashable, Sendable {
    case address(NostrAddressReference)
    case event(NostrEventReference)
    case web(URL)
    case identifier(String)
  }

  let eventID: String
  let text: String
  let comment: String
  let context: String
  let source: Source?

  init(eventID: String, text: String, comment: String = "", context: String = "", source: Source? = nil) {
    self.eventID = eventID
    self.text = text
    self.comment = comment
    self.context = context
    self.source = source
  }

  init?(event: Event) {
    guard event.kind.integerValue == LookupOnlyEventKind.highlight else { return nil }
    let tags = event.tags.map(NostrTag.init(eventTag:))
    let text = event.content.trimmingCharacters(in: .whitespacesAndNewlines)
    let comment = Self.tagValue("comment", in: tags) ?? ""
    let context = Self.tagValue("context", in: tags) ?? ""
    let source = Self.source(in: tags)
    guard !text.isEmpty || source != nil || !comment.isEmpty || !context.isEmpty else { return nil }
    self.init(eventID: event.id, text: text, comment: comment, context: context, source: source)
  }

  private static func tagValue(_ name: String, in tags: [NostrTag]) -> String? {
    tags.first { $0.id == name }?.values.first?
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func source(in tags: [NostrTag]) -> Source? {
    // When a and e describe the same article, the address supplies its kind
    // and enables the existing article card. The signed event retains both.
    for tag in tags where tag.id == "a" {
      if let coordinate = tag.values.first,
        let address = NostrAddressReference(coordinate: coordinate, relayHint: tag.values.dropFirst().first)
      {
        return .address(address)
      }
    }
    let authors = Set(tags.filter { $0.id == "p" && $0.values.dropFirst(2).first == "author" }
      .compactMap { $0.values.first?.lowercased() }
      .filter { hex_decode($0)?.count == 32 })
    for tag in tags where tag.id == "e" {
      if let id = tag.values.first, hex_decode(id)?.count == 32 {
        let hints = tag.values.dropFirst().prefix(1).filter { !$0.isEmpty }
        return .event(NostrEventReference(
          id: id.lowercased(), relayHints: Array(hints),
          publicKey: authors.count == 1 ? authors.first : nil
        ))
      }
    }
    for tag in tags where tag.id == "r" && tag.values.dropFirst().first != "mention" {
      if let value = tag.values.first, !value.isEmpty {
        if let url = URL(string: value),
          ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false
        {
          return .web(url)
        }
        return .identifier(value)
      }
    }
    if let identifier = tagValue("i", in: tags), !identifier.isEmpty {
      return .identifier(identifier)
    }
    return nil
  }
}
