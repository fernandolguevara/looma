import Foundation
import NostrKit
import SwiftData

enum CommentProtocolKind: String, Codable, Hashable, Sendable {
  case nip10
  case nip22
}

enum ThreadReference: Hashable, Sendable {
  /// `kind` is nil when the tags that name the event do not say it. It is
  /// never guessed: a reply cannot publish it until the event is found.
  case event(
    id: String,
    kind: Int?,
    publicKey: String?,
    relayHints: [String]
  )
  case address(
    coordinate: String,
    eventID: String?,
    kind: Int,
    publicKey: String?,
    relayHints: [String]
  )
  case external(
    identifier: String,
    kind: String,
    hints: [String]
  )

  var canonicalKey: String {
    switch self {
    case .event(let id, _, _, _):
      return "e:\(id)"
    case .address(let coordinate, _, _, _, _):
      return "a:\(coordinate)"
    case .external(let identifier, let kind, _):
      return "i:\(kind):\(identifier)"
    }
  }

  var eventID: String? {
    switch self {
    case .event(let id, _, _, _): return id
    case .address(_, let eventID, _, _, _): return eventID
    case .external: return nil
    }
  }

  var nostrKind: Int? {
    switch self {
    case .event(_, let kind, _, _): return kind
    case .address(_, _, let kind, _, _): return kind
    case .external: return nil
    }
  }

  var externalKind: String? {
    guard case .external(_, let kind, _) = self else { return nil }
    return kind
  }

  var publicKey: String? {
    switch self {
    case .event(_, _, let publicKey, _), .address(_, _, _, let publicKey, _):
      return publicKey
    case .external:
      return nil
    }
  }

  var relayHints: [String] {
    switch self {
    case .event(_, _, _, let relayHints), .address(_, _, _, _, let relayHints):
      return relayHints
    case .external(_, _, let hints):
      return hints
    }
  }

  var primaryRelayHint: String? {
    relayHints.first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
  }

  var commentProtocol: CommentProtocolKind {
    nostrKind == 1 ? .nip10 : .nip22
  }

  var parentQueryTag: String {
    switch self {
    case .event: return "e"
    case .address: return "a"
    case .external: return "i"
    }
  }

  var parentQueryValue: String {
    switch self {
    case .event(let id, _, _, _): return id
    case .address(let coordinate, _, _, _, _): return coordinate
    case .external(let identifier, _, _): return identifier
    }
  }

  /// This reference with what the loaded event itself says: its kind, and the
  /// author and edition when the tags left them out.
  func enriched(with item: ThreadItem) -> ThreadReference {
    switch self {
    case .event(let id, _, let publicKey, let relayHints):
      return .event(
        id: id,
        kind: item.kind,
        publicKey: publicKey ?? item.publicKey,
        relayHints: relayHints
      )
    case .address(let coordinate, let eventID, let kind, let publicKey, let relayHints):
      return .address(
        coordinate: coordinate,
        eventID: eventID ?? item.id,
        kind: kind,
        publicKey: publicKey ?? item.publicKey,
        relayHints: relayHints
      )
    case .external:
      return self
    }
  }
}

extension NostrEventReference {
  var threadTarget: ThreadTarget {
    let reference = ThreadReference.event(
      id: id,
      kind: kind ?? 1,
      publicKey: publicKey,
      relayHints: relayHints
    )
    return ThreadTarget(focused: reference)
  }
}

struct ThreadTarget: Hashable, Sendable, Identifiable {
  let focused: ThreadReference
  let root: ThreadReference
  let parent: ThreadReference?
  let commentProtocol: CommentProtocolKind
  let participantPublicKeys: Set<String>

  var id: String {
    "\(commentProtocol.rawValue):\(focused.canonicalKey):\(root.canonicalKey)"
  }

  init(
    focused: ThreadReference,
    root: ThreadReference? = nil,
    parent: ThreadReference? = nil,
    commentProtocol: CommentProtocolKind? = nil,
    participantPublicKeys: Set<String> = []
  ) {
    let resolvedRoot = root ?? focused
    self.focused = focused
    self.root = resolvedRoot
    self.parent = parent
    self.commentProtocol = commentProtocol ?? focused.commentProtocol
    self.participantPublicKeys = participantPublicKeys
  }

  /// This target with its root read from the root event itself.
  func withRoot(_ item: ThreadItem) -> ThreadTarget {
    ThreadTarget(
      focused: focused,
      root: root.enriched(with: item),
      parent: parent,
      commentProtocol: commentProtocol,
      participantPublicKeys: participantPublicKeys
    )
  }

  init(item: ThreadItem) {
    self.init(
      focused: item.reference,
      root: item.root,
      parent: item.parent,
      commentProtocol: item.commentProtocol,
      participantPublicKeys: item.participantPublicKeys
    )
  }
}

enum ThreadPublishRelayResolver {
  static func resolve(localRelayAddresses: [String], target: ThreadTarget) -> [URL] {
    let candidates = localRelayAddresses
      + target.focused.relayHints
      + target.root.relayHints
    var seen = Set<String>()

    return candidates.compactMap { candidate in
      guard let url = normalizedRelayURL(candidate) else { return nil }
      let key = url.absoluteString.lowercased()
      guard seen.insert(key).inserted else { return nil }
      return url
    }
  }

  private static func normalizedRelayURL(_ rawValue: String) -> URL? {
    let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard var components = URLComponents(string: trimmed),
      let scheme = components.scheme?.lowercased(),
      ["ws", "wss"].contains(scheme),
      components.host?.isEmpty == false
    else {
      return nil
    }

    components.scheme = scheme
    components.host = components.host?.lowercased()
    if components.path == "/" {
      components.path = ""
    }
    return components.url
  }
}

struct ThreadCursor: Hashable, Sendable {
  let until: Int64
  var relayLimit: Int? = nil

  var date: Date {
    Date(timeIntervalSince1970: TimeInterval(until))
  }
}

struct ThreadPage<Item: Sendable>: Sendable {
  let items: [Item]
  let cursor: ThreadCursor?
  let exhausted: Bool
  var isIncomplete = false
  var hasCompletedEmptyRead = false
}

struct ThreadItem: Identifiable, Hashable, Sendable {
  let id: String
  let reference: ThreadReference
  let root: ThreadReference
  let parent: ThreadReference?
  let commentProtocol: CommentProtocolKind
  let publicKey: String
  let kind: Int
  let createdAt: Date
  let content: String
  let tags: [NostrTag]
  let participantPublicKeys: Set<String>
  let isSensitiveContent: Bool
  let sensitiveContentReason: String
  let rawEventJSON: String?

  let typedContent: LookupOnlyEvent.Content?

  var poll: NostrPoll? { typedContent?.poll }

  var target: ThreadTarget {
    ThreadTarget(item: self)
  }

  var isRoot: Bool {
    parent == nil
  }

  /// The thread of the note this one answers, or nil for a root. A parent that
  /// is the root itself opens as a plain root thread; any other parent keeps
  /// this item's root and uses the parent's own protocol so mixed-kind
  /// conversations retain the correct reply behavior.
  var parentTarget: ThreadTarget? {
    guard let parent else { return nil }
    if parent.canonicalKey == root.canonicalKey {
      return ThreadTarget(focused: parent)
    }
    return ThreadTarget(
      focused: parent,
      root: root,
      commentProtocol: parent.commentProtocol,
      participantPublicKeys: participantPublicKeys
    )
  }

  init(
    id: String,
    reference: ThreadReference,
    root: ThreadReference,
    parent: ThreadReference?,
    commentProtocol: CommentProtocolKind,
    publicKey: String,
    kind: Int,
    createdAt: Date,
    content: String,
    tags: [NostrTag],
    participantPublicKeys: Set<String>,
    isSensitiveContent: Bool,
    sensitiveContentReason: String,
    rawEventJSON: String?,
    poll: NostrPoll? = nil,
    typedContent: LookupOnlyEvent.Content? = nil
  ) {
    self.id = id
    self.reference = reference
    self.root = root
    self.parent = parent
    self.commentProtocol = commentProtocol
    self.publicKey = publicKey
    self.kind = kind
    self.createdAt = createdAt
    self.content = content
    self.tags = tags
    self.participantPublicKeys = participantPublicKeys
    self.isSensitiveContent = isSensitiveContent
      || ContentSafetyPolicy.hasSensitiveHashtag(
        tags.filter { $0.id.lowercased() == "t" }.compactMap { $0.values.first }
      )
    self.sensitiveContentReason = sensitiveContentReason
    self.rawEventJSON = rawEventJSON
    self.typedContent = typedContent ?? poll.map(LookupOnlyEvent.Content.poll)
  }

  init?(event: Event) {
    self.init(event: event, context: nil)
  }

  init?(event: Event, context: ThreadTarget?) {
    guard !NIP40.hasExpired(NIP40.expiration(of: event)) else { return nil }
    guard let parsed = ThreadProtocolStrategies.parse(event, context: context) else { return nil }
    self = parsed
  }
}

/// What a feed row says about the conversation its note belongs to: the note it
/// answers, as a thread to open, and that note's author. It is read from the
/// note's own tags by the rules the thread screen uses; the parent itself is
/// looked up only by the card that shows it.
struct ThreadReplyContext: Hashable, Sendable {
  /// The note being answered.
  let target: ThreadTarget
  /// Its author, when the tags name a valid one.
  let parentAuthorPublicKey: String?

  /// Nil for a note that answers nothing.
  init?(tags: [NostrTag]) {
    let references = NIP10ThreadStrategy().references(in: tags)
    guard let parent = references.parent else { return nil }

    let author = Self.normalizedPublicKey(parent.publicKey)
    if let root = references.root, root.canonicalKey != parent.canonicalKey {
      // A lone participant can be the root author, even when the parent is a self-reply.
      parentAuthorPublicKey = author
      target = ThreadTarget(focused: parent, root: root, commentProtocol: .nip10)
    } else {
      target = ThreadTarget(focused: parent)
      parentAuthorPublicKey = author ?? Self.singleParticipantPublicKey(in: tags)
    }
  }

  /// For a feed row. Rows read from the cache keep only the ids of the note
  /// they answer and of its root, not the `e` tags, so those ids stand in:
  /// the answered note is still found by id, only its author and relay hints
  /// are unknown until it loads. For a resolved repost, the context belongs
  /// to the original. It does not change the wrapper's role in the feed.
  init?(feedItem: FeedItem) {
    guard feedItem.unresolvedRepostReference == nil,
      feedItem.repostedArticle == nil,
      feedItem.repostedAddress == nil
    else { return nil }
    if let context = feedItem.nativeReplyContext {
      self = context
      return
    }
    if feedItem.typedContent != nil {
      return nil
    }
    if let context = ThreadReplyContext(tags: feedItem.tags) {
      self = context
      return
    }

    let rootID = Self.normalizedEventID(feedItem.rootEventId)
    guard let parentID = Self.normalizedEventID(feedItem.replyTo) ?? rootID else { return nil }

    let parent = ThreadReference.event(id: parentID, kind: 1, publicKey: nil, relayHints: [])
    if let rootID, rootID != parentID {
      target = ThreadTarget(
        focused: parent,
        root: .event(id: rootID, kind: 1, publicKey: nil, relayHints: []),
        commentProtocol: .nip10
      )
    } else {
      target = ThreadTarget(focused: parent)
    }
    parentAuthorPublicKey = nil
  }

  init?(threadItem: ThreadItem) {
    guard let target = threadItem.parentTarget else { return nil }
    self.target = target
    parentAuthorPublicKey = Self.normalizedPublicKey(target.focused.publicKey)
  }

  private static func normalizedEventID(_ value: String?) -> String? {
    guard let value, value.count == 64 else { return nil }
    let lowered = value.lowercased()
    return lowered.allSatisfy(\.isHexDigit) ? lowered : nil
  }

  /// The answered note as an event to look up and show, nil when it is not
  /// addressed by event id. NIP-10 `e` tags carry no kind, so none is assumed:
  /// the lookup tries a note first, then the other kinds a reply can answer.
  var parentEventReference: NostrEventReference? {
    guard case .event(let id, _, let publicKey, let relayHints) = target.focused else {
      return nil
    }
    return NostrEventReference(
      id: id,
      relayHints: relayHints,
      publicKey: parentAuthorPublicKey ?? publicKey
    )
  }

  /// True when the answered note is itself a reply, deeper in a conversation.
  var answersNoteInThread: Bool {
    target.root.canonicalKey != target.focused.canonicalKey
  }

  private static func normalizedPublicKey(_ value: String?) -> String? {
    guard let value, value.count == 64 else { return nil }
    let lowered = value.lowercased()
    return lowered.allSatisfy(\.isHexDigit) ? lowered : nil
  }

  private static func singleParticipantPublicKey(in tags: [NostrTag]) -> String? {
    var unique: Set<String> = []
    for tag in tags where tag.id.lowercased() == "p" {
      guard let normalized = normalizedPublicKey(tag.values.first) else { continue }
      unique.insert(normalized)
      if unique.count > 1 { return nil }
    }
    return unique.first
  }
}

/// A reply that is already cached, reduced to what a summary of the replies under
/// a comment needs.
struct ThreadReplyStub: Hashable, Sendable {
  let id: String
  let publicKey: String
  let createdAt: Date
}

/// A cached reply together with the key of the note it answers.
struct ThreadStoredReply: Hashable, Sendable {
  let parentKey: String
  let reply: ThreadReplyStub
}

/// How many replies a comment has already received and who wrote the latest
/// ones. It is computed only from events that are cached; building it never
/// fetches, so it does not preload the replies of replies.
struct ThreadReplySummary: Hashable, Sendable {
  static let maximumParticipants = 3

  let replyCount: Int
  /// Distinct authors, the one who replied most recently first.
  let participantPublicKeys: [String]

  init?(replies: [ThreadReplyStub]) {
    var knownIDs = Set<String>()
    let unique = replies.filter { knownIDs.insert($0.id).inserted }
    guard !unique.isEmpty else { return nil }

    let newestFirst = unique.sorted { lhs, rhs in
      lhs.createdAt == rhs.createdAt ? lhs.id > rhs.id : lhs.createdAt > rhs.createdAt
    }
    var knownAuthors = Set<String>()
    var authors: [String] = []
    for reply in newestFirst {
      let author = reply.publicKey.lowercased()
      guard knownAuthors.insert(author).inserted else { continue }
      authors.append(author)
      if authors.count == Self.maximumParticipants { break }
    }

    self.replyCount = unique.count
    self.participantPublicKeys = authors
  }
}

struct ThreadRelayQuery: Hashable, Sendable {
  let eventKind: Int
  let indexedTag: String
  let indexedValue: String
  let until: Int64?
  let limit: Int
  var includesLegacyTextReplies = false

  var eventKinds: [Int] {
    let commentKinds = [1111, LookupOnlyEventKind.voiceReply]
    switch eventKind {
    case 1:
      return [1] + commentKinds
    case 1111:
      return includesLegacyTextReplies ? commentKinds + [1] : commentKinds
    default:
      return [eventKind]
    }
  }
}

enum ThreadProtocolValidationError: LocalizedError {
  case unsupportedTarget
  case malformedNIP10
  case malformedNIP22
  case missingRootKind
  case missingParentKind

  var errorDescription: String? {
    switch self {
    case .unsupportedTarget: return "This event cannot be replied to."
    case .malformedNIP10: return "The NIP-10 thread reference is invalid."
    case .malformedNIP22: return "The NIP-22 comment reference is invalid."
    case .missingRootKind:
      return "The post that started this conversation couldn't be found, so the reply can't be sent yet. Try again."
    case .missingParentKind: return "The comment parent kind is missing."
    }
  }
}

protocol ThreadProtocolStrategy {
  var protocolKind: CommentProtocolKind { get }
  var publishedEventKind: Int { get }

  func parse(event: Event) -> ThreadItem?
  func replyQuery(for target: ThreadTarget, cursor: ThreadCursor?, limit: Int) throws
    -> ThreadRelayQuery
  func isDirectChild(_ item: ThreadItem, of target: ThreadTarget) -> Bool
  func makeReplyDraft(
    content: String,
    target: ThreadTarget,
    parseProfileMentions: Bool
  ) throws -> NostrWriteEventDraft
}

enum ThreadProtocolStrategies {
  static let nip10 = NIP10ThreadStrategy()
  static let nip22 = NIP22ThreadStrategy()

  static func strategy(for target: ThreadTarget) -> any ThreadProtocolStrategy {
    switch target.commentProtocol {
    case .nip10: return nip10
    case .nip22: return nip22
    }
  }

  static func parse(_ event: Event, context: ThreadTarget? = nil) -> ThreadItem? {
    switch event.kind.integerValue {
    case 1:
      return nip10.parse(event: event, context: context)
    case 1111, LookupOnlyEventKind.voiceReply:
      return nip22.parse(event: event)
    default:
      return rootItem(event: event)
    }
  }

  private static func rootItem(event: Event) -> ThreadItem? {
    let kind = event.kind.integerValue
    let tags = event.tags.map(NostrTag.init(eventTag:))
    let typedContent = LookupOnlyEvent.parseContent(event)
    guard !LookupOnlyEventKind.contains(kind) || typedContent != nil else { return nil }
    // Comments on an addressable event (an article) name its address, so the
    // thread of an edition is the thread of the article.
    let address = kind == NostrAddressReference.articleKind
      ? NostrArticleDocument.address(tags: tags, publicKey: event.publicKey) : nil
    let reference: ThreadReference = address.map {
      .address(
        coordinate: $0.coordinate, eventID: event.id, kind: kind,
        publicKey: event.publicKey.lowercased(), relayHints: $0.relayHints
      )
    } ?? ThreadReference.event(
      id: event.id,
      kind: kind,
      publicKey: event.publicKey,
      relayHints: typedContent?.poll?.relayHints ?? []
    )
    let warning = contentWarning(from: tags)

    return ThreadItem(
      id: event.id,
      reference: reference,
      root: reference,
      parent: nil,
      commentProtocol: kind == 1 ? .nip10 : .nip22,
      publicKey: event.publicKey,
      kind: kind,
      createdAt: Date(timeIntervalSince1970: TimeInterval(event.createdAt.timestamp)),
      content: event.content,
      tags: tags,
      participantPublicKeys: participantPublicKeys(in: tags),
      isSensitiveContent: warning.isSensitive,
      sensitiveContentReason: warning.reason,
      rawEventJSON: encodedEvent(event),
      typedContent: typedContent
    )
  }

  static func participantPublicKeys(in tags: [NostrTag]) -> Set<String> {
    Set(
      tags
        .filter { $0.id.lowercased() == "p" }
        .compactMap { $0.values.first }
        .filter { !$0.isEmpty }
    )
  }

  static func contentWarning(from tags: [NostrTag]) -> (isSensitive: Bool, reason: String) {
    ContentSafetyPolicy.contentWarning(from: tags)
  }

  static func encodedEvent(_ event: Event) -> String? {
    guard let data = try? JSONEncoder().encode(event) else { return nil }
    return String(data: data, encoding: .utf8)
  }
}

struct NIP10ThreadStrategy: ThreadProtocolStrategy {
  let protocolKind: CommentProtocolKind = .nip10
  let publishedEventKind = 1

  func parse(event: Event) -> ThreadItem? {
    parse(event: event, context: nil)
  }

  func parse(event: Event, context: ThreadTarget?) -> ThreadItem? {
    guard event.kind.integerValue == 1 else { return nil }

    let tags = event.tags.map(NostrTag.init(eventTag:))
    let reference = ThreadReference.event(
      id: event.id,
      kind: 1,
      publicKey: event.publicKey,
      relayHints: []
    )
    let threadReferences = self.references(in: tags, context: context)
    let root = threadReferences.root ?? reference
    let parent = threadReferences.parent
    let warning = ThreadProtocolStrategies.contentWarning(from: tags)

    return ThreadItem(
      id: event.id,
      reference: reference,
      root: root,
      parent: parent,
      commentProtocol: .nip10,
      publicKey: event.publicKey,
      kind: 1,
      createdAt: Date(timeIntervalSince1970: TimeInterval(event.createdAt.timestamp)),
      content: event.content,
      tags: tags,
      participantPublicKeys: ThreadProtocolStrategies.participantPublicKeys(in: tags),
      isSensitiveContent: warning.isSensitive,
      sensitiveContentReason: warning.reason,
      rawEventJSON: ThreadProtocolStrategies.encodedEvent(event)
    )
  }

  func replyQuery(for target: ThreadTarget, cursor: ThreadCursor?, limit: Int) throws
    -> ThreadRelayQuery
  {
    guard target.commentProtocol == .nip10,
      case .event(let id, let kind, _, _) = target.focused,
      kind == 1
    else {
      throw ThreadProtocolValidationError.malformedNIP10
    }

    return ThreadRelayQuery(
      eventKind: 1,
      indexedTag: "e",
      indexedValue: id,
      until: cursor?.until,
      limit: limit
    )
  }

  func isDirectChild(_ item: ThreadItem, of target: ThreadTarget) -> Bool {
    guard item.parent?.canonicalKey == target.focused.canonicalKey else { return false }
    if item.commentProtocol == .nip10 { return true }
    // A NIP-22 comment or voice reply on a kind 1 note belongs here when its
    // root is this thread's root (a note, article or poll) or the note itself.
    return item.parent?.nostrKind == 1
      && (item.root.canonicalKey == target.root.canonicalKey
        || item.root.canonicalKey == target.focused.canonicalKey)
  }

  func makeReplyDraft(
    content: String,
    target: ThreadTarget,
    parseProfileMentions: Bool
  ) throws -> NostrWriteEventDraft {
    guard target.commentProtocol == .nip10,
      case .event(let parentID, let parentKind, let parentPublicKey, let parentRelays) = target.focused,
      parentKind == 1
    else {
      throw ThreadProtocolValidationError.malformedNIP10
    }

    switch target.root {
    case .event(let rootID, let rootKind, let rootPublicKey, let rootRelays):
      guard rootKind == 1 || rootID != parentID else {
        throw ThreadProtocolValidationError.malformedNIP10
      }
      return NIP10.reply(
        content: content,
        rootEventID: rootID,
        replyEventID: parentID,
        rootPublicKey: rootPublicKey ?? "",
        replyPublicKey: parentPublicKey ?? "",
        rootRelayHint: rootRelays.first,
        replyRelayHint: parentRelays.first,
        participantPublicKeys: target.participantPublicKeys,
        parseProfileMentions: parseProfileMentions
      )
    case .address(let coordinate, _, _, let rootPublicKey, let rootRelays):
      return NIP10.reply(
        content: content,
        rootEventID: "",
        replyEventID: parentID,
        rootPublicKey: rootPublicKey ?? "",
        replyPublicKey: parentPublicKey ?? "",
        rootRelayHint: rootRelays.first,
        replyRelayHint: parentRelays.first,
        rootAddress: coordinate,
        participantPublicKeys: target.participantPublicKeys,
        parseProfileMentions: parseProfileMentions
      )
    case .external:
      throw ThreadProtocolValidationError.malformedNIP10
    }
  }

  /// The root and the parent a note's `e` tags name, by NIP-10: marked tags
  /// first, positional ones for older clients, mentions never. A note that
  /// answers nothing has neither.
  func references(in tags: [NostrTag], context: ThreadTarget? = nil) -> (root: ThreadReference?, parent: ThreadReference?) {
    let eventTags = tags.filter {
      $0.id.lowercased() == "e" && marker(in: $0) != "mention"
    }
    // A note marked as the reply of an addressable event (an article) answers
    // that address, or the note its `reply` e tag names.
    if let addressRoot = addressRoot(in: tags) {
      let replyTag = eventTags.first { marker(in: $0) == "reply" }
      return (
        addressRoot,
        replyTag.flatMap { eventReference(from: $0, context: context) } ?? addressRoot
      )
    }
    let markedRoot = eventTags.first { marker(in: $0) == "root" }
    let markedReply = eventTags.first { marker(in: $0) == "reply" }
    let rootTag = markedRoot ?? eventTags.first
    let replyTag = markedReply ?? (eventTags.count > 1 ? eventTags.last : rootTag)
    return (
      root: rootTag.flatMap { eventReference(from: $0, context: context) },
      parent: replyTag.flatMap { eventReference(from: $0, context: context) }
    )
  }

  /// The addressable event an `a` tag marked `root` or `reply` names. Unmarked
  /// and `mention` address tags are references, never a conversation.
  private func addressRoot(in tags: [NostrTag]) -> ThreadReference? {
    for tag in tags where tag.id.lowercased() == "a" {
      guard let marker = marker(in: tag), marker == "root" || marker == "reply",
        let coordinate = tag.values.first?.trimmingCharacters(in: .whitespacesAndNewlines),
        let address = NostrAddressReference(
          coordinate: coordinate, relayHint: tag.values.dropFirst().first
        )
      else { continue }
      return .address(
        coordinate: address.coordinate,
        eventID: nil,
        kind: address.kind,
        publicKey: address.publicKey,
        relayHints: address.relayHints
      )
    }
    return nil
  }

  private func marker(in tag: NostrTag) -> String? {
    guard tag.values.count > 2 else { return nil }
    let marker = tag.values[2].lowercased()
    return ["root", "reply", "mention"].contains(marker) ? marker : nil
  }

  private func eventReference(from tag: NostrTag, context: ThreadTarget?) -> ThreadReference? {
    guard let eventID = tag.values.first, !eventID.isEmpty else { return nil }
    let relayHint = tag.values.count > 1 ? tag.values[1] : ""
    let publicKey = tag.values.count > 3 ? tag.values[3] : nil
    // Legacy text replies can point at non-text events. Their e tags do not
    // carry kinds, so use a matching reference from the known conversation.
    let knownReference = context.flatMap { target in
      [target.focused, target.root, target.parent].compactMap { $0 }
        .first { $0.canonicalKey == "e:\(eventID)" }
    }
    let relayHints = (relayHint.isEmpty ? [] : [relayHint]) + (knownReference?.relayHints ?? [])
    return .event(
      id: eventID,
      kind: knownReference?.nostrKind ?? 1,
      publicKey: knownReference?.publicKey ?? (publicKey?.isEmpty == false ? publicKey : nil),
      relayHints: relayHints.uniqued(by: \.self)
    )
  }
}

struct NIP22ThreadStrategy: ThreadProtocolStrategy {
  let protocolKind: CommentProtocolKind = .nip22
  let publishedEventKind = 1111

  func parse(event: Event) -> ThreadItem? {
    let kind = event.kind.integerValue
    guard kind == 1111 || kind == LookupOnlyEventKind.voiceReply else { return nil }
    let typedContent = kind == LookupOnlyEventKind.voiceReply ? LookupOnlyEvent.parseContent(event) : nil
    guard kind == 1111 || typedContent != nil else { return nil }

    let tags = event.tags.map(NostrTag.init(eventTag:))
    guard let parentKind = tags.first(where: { $0.id == "k" })?.values.first,
      let root = rootReference(in: tags, parentKind: parentKind),
      let parent = parentReference(in: tags, kind: parentKind)
    else {
      return nil
    }

    let reference = ThreadReference.event(
      id: event.id,
      kind: kind,
      publicKey: event.publicKey,
      relayHints: []
    )
    let warning = ThreadProtocolStrategies.contentWarning(from: tags)

    return ThreadItem(
      id: event.id,
      reference: reference,
      root: root,
      parent: parent,
      commentProtocol: .nip22,
      publicKey: event.publicKey,
      kind: kind,
      createdAt: Date(timeIntervalSince1970: TimeInterval(event.createdAt.timestamp)),
      content: event.content,
      tags: tags,
      participantPublicKeys: ThreadProtocolStrategies.participantPublicKeys(in: tags),
      isSensitiveContent: warning.isSensitive,
      sensitiveContentReason: warning.reason,
      rawEventJSON: ThreadProtocolStrategies.encodedEvent(event),
      typedContent: typedContent
    )
  }

  func replyQuery(for target: ThreadTarget, cursor: ThreadCursor?, limit: Int) throws
    -> ThreadRelayQuery
  {
    guard target.commentProtocol == .nip22 else {
      throw ThreadProtocolValidationError.malformedNIP22
    }

    return ThreadRelayQuery(
      eventKind: 1111,
      indexedTag: target.focused.parentQueryTag,
      indexedValue: target.focused.parentQueryValue,
      until: cursor?.until,
      limit: limit,
      includesLegacyTextReplies: acceptsLegacyTextReplies(for: target)
    )
  }

  func isDirectChild(_ item: ThreadItem, of target: ThreadTarget) -> Bool {
    guard item.parent?.canonicalKey == target.focused.canonicalKey else { return false }
    if item.commentProtocol == .nip22 {
      return item.root.canonicalKey == target.root.canonicalKey
    }
    // A legacy kind 1 note is attached by the comment it answers, whatever
    // root its own tags name.
    return item.kind == 1 && acceptsLegacyTextReplies(for: target)
  }

  /// Notes of kind 1 answer posts, comments and articles in clients that
  /// predate NIP-22. Only external identifiers (`i`) have no such notes.
  private func acceptsLegacyTextReplies(for target: ThreadTarget) -> Bool {
    target.root.parentQueryTag != "i" && target.focused.parentQueryTag != "i"
  }

  func makeReplyDraft(
    content: String,
    target: ThreadTarget,
    parseProfileMentions: Bool
  ) throws -> NostrWriteEventDraft {
    guard target.commentProtocol == .nip22 else {
      throw ThreadProtocolValidationError.malformedNIP22
    }

    return try NIP22.comment(
      content: content,
      root: target.root,
      parent: target.focused,
      participantPublicKeys: target.participantPublicKeys,
      parseProfileMentions: parseProfileMentions
    )
  }

  /// Some clients leave out the `K` tag NIP-22 requires. The comment is still
  /// readable: its kind comes from the address, or from `k` when the root is
  /// also the parent. Otherwise an event root keeps an unknown kind.
  private func rootReference(in tags: [NostrTag], parentKind: String) -> ThreadReference? {
    let rootPublicKey = tags.first(where: { $0.id == "P" })?.values.first
    let taggedKind = tags.first(where: { $0.id == "K" })?.values.first
    func kind(ifParentIs parentTagID: String, _ rootTag: NostrTag) -> String? {
      if let taggedKind { return taggedKind }
      let parentTag = tags.first { $0.id == parentTagID }
      return parentTag?.values.first == rootTag.values.first ? parentKind : nil
    }

    if let addressTag = tags.first(where: { $0.id == "A" }) {
      let coordinateKind = addressTag.values.first?.split(separator: ":").first.map(String.init)
      guard let kind = taggedKind ?? coordinateKind else { return nil }
      return addressReference(from: addressTag, eventID: nil, kind: kind, publicKey: rootPublicKey)
    }

    if let eventTag = tags.first(where: { $0.id == "E" }) {
      return eventReference(
        from: eventTag, kind: kind(ifParentIs: "e", eventTag), fallbackPublicKey: rootPublicKey
      )
    }

    if let externalTag = tags.first(where: { $0.id == "I" }) {
      guard let kind = kind(ifParentIs: "i", externalTag) else { return nil }
      return externalReference(from: externalTag, kind: kind)
    }

    return nil
  }

  private func parentReference(in tags: [NostrTag], kind: String) -> ThreadReference? {
    let parentPublicKey = tags.first(where: { $0.id == "p" })?.values.first

    if let addressTag = tags.first(where: { $0.id == "a" }) {
      let concreteEventID = tags.first(where: { $0.id == "e" })?.values.first
      return addressReference(
        from: addressTag,
        eventID: concreteEventID,
        kind: kind,
        publicKey: parentPublicKey
      )
    }

    if let eventTag = tags.first(where: { $0.id == "e" }) {
      return eventReference(from: eventTag, kind: kind, fallbackPublicKey: parentPublicKey)
    }

    if let externalTag = tags.first(where: { $0.id == "i" }) {
      return externalReference(from: externalTag, kind: kind)
    }

    return nil
  }

  private func eventReference(
    from tag: NostrTag,
    kind: String?,
    fallbackPublicKey: String?
  ) -> ThreadReference? {
    guard let eventID = tag.values.first, !eventID.isEmpty else { return nil }
    let eventKind = kind.flatMap { Int($0) }
    // A kind that is present must be a number; only a missing one is unknown.
    guard kind == nil || eventKind != nil else { return nil }

    let relayHint = tag.values.count > 1 ? tag.values[1] : ""
    let taggedPublicKey = tag.values.count > 2 ? tag.values[2] : nil
    return .event(
      id: eventID,
      kind: eventKind,
      publicKey: taggedPublicKey?.isEmpty == false ? taggedPublicKey : fallbackPublicKey,
      relayHints: relayHint.isEmpty ? [] : [relayHint]
    )
  }

  private func addressReference(
    from tag: NostrTag,
    eventID: String?,
    kind: String,
    publicKey: String?
  ) -> ThreadReference? {
    guard let coordinate = tag.values.first,
      let eventKind = Int(kind),
      !coordinate.isEmpty
    else {
      return nil
    }

    let relayHint = tag.values.count > 1 ? tag.values[1] : ""
    let coordinatePublicKey = coordinate.split(separator: ":", maxSplits: 2).dropFirst().first
      .map(String.init)
    return .address(
      coordinate: coordinate,
      eventID: eventID,
      kind: eventKind,
      publicKey: publicKey ?? coordinatePublicKey,
      relayHints: relayHint.isEmpty ? [] : [relayHint]
    )
  }

  private func externalReference(from tag: NostrTag, kind: String) -> ThreadReference? {
    guard let identifier = tag.values.first, !identifier.isEmpty, !kind.isEmpty else { return nil }
    let hint = tag.values.count > 1 ? tag.values[1] : ""
    return .external(
      identifier: identifier,
      kind: kind,
      hints: hint.isEmpty ? [] : [hint]
    )
  }
}

extension EventKind {
  var integerValue: Int {
    switch self {
    case .setMetadata: return 0
    case .textNote: return 1
    case .recommentServer: return 2
    case .custom(let value): return value
    }
  }
}

final class ThreadRequest {
  private let lock = NSLock()
  private var cancellation: (() -> Void)?

  init(cancellation: @escaping () -> Void = {}) {
    self.cancellation = cancellation
  }

  func cancel() {
    lock.lock()
    let action = cancellation
    cancellation = nil
    lock.unlock()
    action?()
  }
}

protocol ThreadRepositoryProtocol: AnyObject {
  func cachedFocusedItem(for target: ThreadTarget) -> ThreadItem?
  func cachedReplies(for target: ThreadTarget, limit: Int) -> [ThreadItem]
  /// One batched read of what is already cached under each reply. Never fetches.
  func cachedReplySummaries(for replies: [ThreadItem]) -> [String: ThreadReplySummary]
  @MainActor func persistPublishedEvent(_ event: Event) -> ThreadItem?

  @discardableResult
  func fetchFocusedItem(
    for target: ThreadTarget,
    completion: @escaping (Result<ThreadItem?, Error>) -> Void
  ) -> ThreadRequest

  @discardableResult
  func fetchReplyPage(
    for target: ThreadTarget,
    cursor: ThreadCursor?,
    limit: Int,
    completion: @escaping (Result<ThreadPage<ThreadItem>, Error>) -> Void
  ) -> ThreadRequest
}

struct ThreadProcessedRelayPage {
  let parsedItems: [ThreadItem]
  let directItems: [ThreadItem]
  let nextCursor: ThreadCursor?
  let rawExhausted: Bool
  let isIncomplete: Bool
  var hasCompletedEmptyRead = false
}

struct ThreadRelayPage {
  let events: [Event]
  let outcome: SourceOutcome
}

final class NostrThreadRepository: ThreadRepositoryProtocol {
  private static let maximumSummarizedReplies = 600
  private let nostrData: NostrData
  private(set) var allowsExternalRelayReads: Bool
  private let rawPageSize = 40
  private static let maximumRawPageSize = 320
  private let maximumScansPerPage = 3

  init(nostrData: NostrData, allowsExternalRelayReads: Bool) {
    self.nostrData = nostrData
    self.allowsExternalRelayReads = allowsExternalRelayReads
  }

  func allowExternalRelayReadsForCurrentScreen() {
    allowsExternalRelayReads = true
  }

  func setAllowsExternalRelayReads(_ value: Bool) {
    allowsExternalRelayReads = value
  }

  func cachedFocusedItem(for target: ThreadTarget) -> ThreadItem? {
    guard let eventID = target.focused.eventID else { return nil }
    // Any event the app has seen and verified, from the feed or elsewhere.
    return NostrEventStore.shared.eventNow(id: eventID).flatMap { ThreadItem(event: $0, context: target) }
  }

  /// Replies the app received anywhere (feed, profiles, other threads), read
  /// from the event store by the same tag a relay would be asked for.
  func cachedReplies(for target: ThreadTarget, limit: Int) -> [ThreadItem] {
    let strategy = ThreadProtocolStrategies.strategy(for: target)
    guard let query = try? strategy.replyQuery(for: target, cursor: nil, limit: max(1, limit)) else {
      return []
    }
    let stored = NostrEventStore.shared.eventsNow(matching: StoreFilter(
      kinds: query.eventKinds,
      tags: [query.indexedTag: [query.indexedValue]],
      limit: query.limit
    ))
    return Array(
      stored.compactMap { ThreadItem(event: $0, context: target) }
        .filter { strategy.isDirectChild($0, of: target) }
        .uniqued(by: \.id)
        .sorted(by: Self.oldestItemFirst)
        .suffix(max(1, limit))
    )
  }

  /// Direct replies the event store holds for each comment, NIP-10 notes and
  /// NIP-22 comments alike, found by the `e` tag that names the comment they
  /// answer.
  func cachedReplySummaries(for replies: [ThreadItem]) -> [String: ThreadReplySummary] {
    let parentKeys = Set(replies.map { $0.reference.canonicalKey })
    let parentIDs = replies.compactMap { $0.reference.eventID }
    guard !parentIDs.isEmpty else { return [:] }

    let events = NostrEventStore.shared.eventsNow(matching: StoreFilter(
      kinds: [1, 1111, LookupOnlyEventKind.voiceReply],
      tags: ["e": parentIDs],
      limit: Self.maximumSummarizedReplies
    ))
    let stored = events.compactMap { event -> ThreadStoredReply? in
      guard let item = ThreadItem(event: event),
        let parentKey = item.parent?.canonicalKey,
        parentKeys.contains(parentKey)
      else {
        return nil
      }
      return ThreadStoredReply(
        parentKey: parentKey,
        reply: ThreadReplyStub(id: item.id, publicKey: item.publicKey, createdAt: item.createdAt)
      )
    }
    return Self.replySummaries(for: replies, stored: stored)
  }

  /// Groups cached replies under the comment they answer. Comments nobody has
  /// answered, as far as the cache knows, get no entry.
  static func replySummaries(
    for replies: [ThreadItem],
    stored: [ThreadStoredReply]
  ) -> [String: ThreadReplySummary] {
    let grouped = Dictionary(grouping: stored) { $0.parentKey }
    var summaries: [String: ThreadReplySummary] = [:]
    for reply in replies {
      let group = grouped[reply.reference.canonicalKey] ?? []
      if let summary = ThreadReplySummary(replies: group.map(\.reply)) {
        summaries[reply.id] = summary
      }
    }
    return summaries
  }

  @MainActor func persistPublishedEvent(_ event: Event) -> ThreadItem? {
    guard let item = ThreadItem(event: event) else { return nil }
    persist([item])
    nostrData.storeAcceptedEvent(event)
    return item
  }

  /// The event a target names, of whatever kind it really is. A kind the thread
  /// cannot show is accepted only when the target asked for it by name.
  static func focusedItem(from event: Event, for target: ThreadTarget) -> ThreadItem? {
    let kind = event.kind.integerValue
    guard kind == target.focused.nostrKind || EventReferenceLookupJob.isSupportedOriginalKind(kind)
    else { return nil }
    return ThreadItem(event: event, context: target)
  }

  /// Asks by id alone. An id names one event, while the target's kind is often
  /// a guess: `note` links, many `nevent` links and NIP-10 parents carry none.
  @discardableResult
  func fetchFocusedItem(
    for target: ThreadTarget,
    completion: @escaping (Result<ThreadItem?, Error>) -> Void
  ) -> ThreadRequest {
    guard let eventID = target.focused.eventID else {
      completion(.success(nil))
      return ThreadRequest()
    }

    var fallbackTask: Task<Void, Never>?
    let directRequest = aggregateRelayEvents(
      subscribe: { relay, relayCompletion in
        relay.subscribeThreadEvent(
          eventID: eventID,
          eventKind: nil,
          completion: relayCompletion
        )
      }
    ) { [weak self] (pages: [[Event]]) in
      guard let self else { return }
      let item = pages.joined()
        .first(where: { $0.id == eventID })
        .flatMap { Self.focusedItem(from: $0, for: target) }
      if let item {
        self.persist([item])
        completion(.success(item))
        return
      }
      fallbackTask = Task { @MainActor [weak self] in
        guard let self else { return }
        let item = await self.recoverFocusedItem(for: target, eventID: eventID)
        guard !Task.isCancelled else { return }
        if let item { self.persist([item]) }
        completion(.success(item))
      }
    }
    return ThreadRequest {
      directRequest.cancel()
      fallbackTask?.cancel()
    }
  }

  /// The target a reply is published with. A root whose kind its comments
  /// leave out is looked up by id, on the device first, so the reply can name
  /// it. A root that is not found stays unknown and the draft is refused.
  @MainActor
  func resolvingRootKind(of target: ThreadTarget) async -> ThreadTarget {
    guard target.commentProtocol == .nip22, target.root.nostrKind == nil,
      target.root.eventID != nil
    else { return target }
    let rootTarget = ThreadTarget(focused: target.root)
    var root = cachedFocusedItem(for: rootTarget)
    if root == nil {
      root = await withCheckedContinuation { continuation in
        fetchFocusedItem(for: rootTarget) { continuation.resume(returning: try? $0.get()) }
      }
    }
    return root.map(target.withRoot) ?? target
  }

  @MainActor
  private func recoverFocusedItem(for target: ThreadTarget, eventID: String) async -> ThreadItem? {
    let reference = NostrEventReference(
      id: eventID, relayHints: target.focused.relayHints,
      kind: nil, publicKey: target.focused.publicKey
    )
    if let original = try? await NostrEventStore.shared.recoverOriginal(matching: reference),
      let item = Self.focusedItem(from: original, for: target)
    {
      return item
    }
    guard nostrData.isNetworkEnabled, !Task.isCancelled else { return nil }

    guard !(await NostrEventStore.shared.isExpired(reference)) else { return nil }
    let active = nostrData.storedRelays.activeRelayAddresses.compactMap(URL.init(string:))
    let cached = await EmbeddedEventLookup.lookupOnPublicCache(
      reference, activeRelayURLs: active, allowsExternalRelayReads: allowsExternalRelayReads
    )
    if let event = cached.value { return Self.focusedItem(from: event, for: target) }
    guard !Task.isCancelled else { return nil }

    let hints = reference.relayHints.compactMap(PublishedRelayListPolicy.normalizedRelayURL)
    if allowsExternalRelayReads, reference.publicKey != nil || !hints.isEmpty {
      let found = await AuthorOutboxLookup.fetchEvent(
        id: eventID, authorPublicKey: reference.publicKey, hintRelayURLs: hints,
        discoveryRelayURLs: active, excludingRelayURLs: active, modelContainer: nostrData.modelContainer
      )
      if let found, EmbeddedEventLookup.matches(found, reference),
        let item = Self.focusedItem(from: found, for: target)
      {
        return item
      }
    }
    guard !Task.isCancelled, EmbeddedEventLookup.supportsSignedCopyRecovery(for: reference)
    else { return nil }
    let plan = await EmbeddedEventLookup.relayReadPlan(
      hints: reference.relayHints,
      authorPublicKey: allowsExternalRelayReads ? reference.publicKey : nil,
      activeRelayURLs: active,
      modelContainer: nostrData.modelContainer
    )
    let relays = allowsExternalRelayReads ? plan.allRelayURLs : plan.trustedRelayURLs
    let recovered = await EmbeddedEventLookup.recoverSignedCopy(for: reference, relays: relays)
    return recovered.value.flatMap { Self.focusedItem(from: $0, for: target) }
  }

  @discardableResult
  func fetchReplyPage(
    for target: ThreadTarget,
    cursor: ThreadCursor?,
    limit: Int,
    completion: @escaping (Result<ThreadPage<ThreadItem>, Error>) -> Void
  ) -> ThreadRequest {
    let strategy = ThreadProtocolStrategies.strategy(for: target)
    let request = ThreadRequest()
    let state = ThreadScanState(cursor: cursor)

    func scan() {
      let query: ThreadRelayQuery
      do {
        query = try strategy.replyQuery(
          for: target,
          cursor: state.cursor,
          limit: state.cursor?.relayLimit ?? rawPageSize
        )
      } catch {
        completion(.failure(error))
        return
      }

      let relayRequest = aggregateRelayEvents(
        subscribe: { relay, relayCompletion in
          relay.subscribeThreadPage(query: query, completion: relayCompletion)
        }
      ) { [weak self] pages in
        guard let self, !state.cancelled else { return }

        state.scanCount += 1
        let processed = Self.processRelayPage(
          relayPages: pages,
          target: target,
          cursor: state.cursor,
          limit: limit,
          rawPageSize: query.limit
        )
        self.persist(processed.parsedItems)

        if processed.directItems.isEmpty,
          !processed.rawExhausted,
          !processed.isIncomplete,
          state.scanCount < self.maximumScansPerPage,
          processed.nextCursor != state.cursor
        {
          state.cursor = processed.nextCursor
          scan()
          return
        }

        let page = ThreadPage(
          items: processed.directItems.sorted(by: Self.oldestItemFirst),
          cursor: processed.nextCursor,
          exhausted: processed.rawExhausted,
          isIncomplete: processed.isIncomplete,
          hasCompletedEmptyRead: processed.hasCompletedEmptyRead
        )
        completion(.success(page))
      }

      state.activeRequest?.cancel()
      state.activeRequest = relayRequest
    }

    request.replaceCancellation {
      state.cancelled = true
      state.activeRequest?.cancel()
    }
    scan()
    return request
  }

  static func processRelayPage(
    relayPages: [ThreadRelayPage],
    target: ThreadTarget,
    cursor: ThreadCursor?,
    limit: Int,
    rawPageSize: Int
  ) -> ThreadProcessedRelayPage {
    let strategy = ThreadProtocolStrategies.strategy(for: target)
    let uniqueEvents = relayPages.flatMap(\.events).uniqued(by: \.id).sorted(by: newestEventFirst)
    let parsedByID = Dictionary(uniqueKeysWithValues: uniqueEvents.compactMap { event in
      ThreadItem(event: event, context: target).map { (event.id, $0) }
    })
    let parsedItems = uniqueEvents.compactMap { parsedByID[$0.id] }
    let hasAnsweredSource = relayPages.contains { $0.outcome == .answered }
    let hasUnansweredSources = !hasAnsweredSource || relayPages.contains { page in
      switch page.outcome {
      case .answered:
        return false
      case .refused:
        // An explicit CLOSED refusal (for example a write-only or restricted relay)
        // must not fail every thread when healthy relays already answered with EOSE.
        return !hasAnsweredSource
      case .failed, .timedOut, .deferred, .cancelled:
        return true
      }
    }

    // A full relay page may end halfway through a second. Use the newest
    // such boundary across relays so no source's unseen events are skipped.
    let boundary = relayPages.filter { $0.events.count >= rawPageSize }.compactMap { page in
      page.events.map { Int64($0.createdAt.timestamp) }.min()
    }.max()
    var directItems: [ThreadItem] = []
    var consumedTimestamp: Int64?
    var didReachPageSize = false

    for event in uniqueEvents {
      let timestamp = Int64(event.createdAt.timestamp)
      if let boundary, timestamp <= boundary { break }
      if didReachPageSize, consumedTimestamp != timestamp {
        return ThreadProcessedRelayPage(
          parsedItems: parsedItems, directItems: directItems,
          nextCursor: hasUnansweredSources ? cursor : ThreadCursor(until: timestamp),
          rawExhausted: false, isIncomplete: hasUnansweredSources
        )
      }
      consumedTimestamp = timestamp
      guard let item = parsedByID[event.id] else { continue }
      guard strategy.isDirectChild(item, of: target) else { continue }

      directItems.append(item)
      didReachPageSize = directItems.count >= max(1, limit)
    }

    var nextCursor: ThreadCursor?
    var incomplete = hasUnansweredSources
    if let boundary {
      // The first revisit keeps the normal limit. If it fills up at the
      // same second again, widen the bounded request before moving past it.
      let needsWiderPage = boundary == cursor?.until
      incomplete = incomplete || (needsWiderPage && rawPageSize >= maximumRawPageSize)
      nextCursor = ThreadCursor(
        until: boundary,
        relayLimit: needsWiderPage ? min(rawPageSize * 2, maximumRawPageSize) : nil
      )
    }
    return ThreadProcessedRelayPage(
      parsedItems: parsedItems,
      directItems: directItems,
      nextCursor: incomplete ? cursor : nextCursor,
      rawExhausted: !incomplete && boundary == nil,
      isIncomplete: incomplete,
      hasCompletedEmptyRead: uniqueEvents.isEmpty && hasAnsweredSource
    )
  }

  /// Thread pages reach the event store through the ingester, like everything
  /// the relays send, so screens counting these replies hear about them.
  private func persist(_ items: [ThreadItem]) {
    guard !items.isEmpty else { return }
    nostrData.nostrRelays.forEach { $0.subscribeProfiles() }

    let decoder = JSONDecoder()
    let events = items.compactMap { item in
      item.rawEventJSON.flatMap { try? decoder.decode(Event.self, from: Data($0.utf8)) }
    }
    events.forEach { RelayEventIngester.shared.submit($0) }
  }

  private func aggregateRelayEvents<Page>(
    subscribe: @escaping (NostrRelay, @escaping (Page) -> Void) -> String,
    completion: @escaping ([Page]) -> Void
  ) -> ThreadRequest {
    guard nostrData.isNetworkEnabled else {
      completion([])
      return ThreadRequest()
    }

    nostrData.bootstrapConfiguredRelays()
    let relays = Self.participatingRelays(
      from: nostrData.nostrRelays,
      readRelayAddresses: Set(nostrData.storedRelays.readRelayAddresses)
    )
    guard !relays.isEmpty else {
      completion([])
      return ThreadRequest()
    }

    let state = ThreadRelayAggregationState<Page>(expectedCount: relays.count)
    for relay in relays {
      let subscriptionID = subscribe(relay) { page in
        state.lock.lock()
        guard !state.cancelled else {
          state.lock.unlock()
          return
        }
        state.pages.append(page)
        let pages = state.pages
        state.lock.unlock()

        if pages.count == state.expectedCount {
          completion(pages)
        }
      }
      state.requests.append((relay, subscriptionID))
    }

    return ThreadRequest {
      state.lock.lock()
      guard !state.cancelled else {
        state.lock.unlock()
        return
      }
      state.cancelled = true
      let requests = state.requests
      state.lock.unlock()

      for request in requests {
        request.0.cancelThreadRequest(subscriptionID: request.1)
      }
    }
  }

  static func participatingRelays(
    from relays: [NostrRelay],
    readRelayAddresses: Set<String>
  ) -> [NostrRelay] {
    let candidates = readRelayAddresses.isEmpty
      ? relays
      : relays.filter { readRelayAddresses.contains($0.urlString) }
    let connected = candidates.filter(\.connected)
    return connected.isEmpty ? candidates.filter(\.isConnecting) : connected
  }

  private static func newestEventFirst(_ lhs: Event, _ rhs: Event) -> Bool {
    if lhs.createdAt.timestamp == rhs.createdAt.timestamp {
      return lhs.id < rhs.id
    }
    return lhs.createdAt.timestamp > rhs.createdAt.timestamp
  }

  private static func oldestItemFirst(_ lhs: ThreadItem, _ rhs: ThreadItem) -> Bool {
    if lhs.createdAt == rhs.createdAt {
      return lhs.id < rhs.id
    }
    return lhs.createdAt < rhs.createdAt
  }
}

private final class ThreadScanState {
  var cursor: ThreadCursor?
  var scanCount = 0
  var activeRequest: ThreadRequest?
  var cancelled = false

  init(cursor: ThreadCursor?) {
    self.cursor = cursor
  }
}

private final class ThreadRelayAggregationState<Page> {
  let lock = NSLock()
  let expectedCount: Int
  var pages: [Page] = []
  var requests: [(NostrRelay, String)] = []
  var cancelled = false

  init(expectedCount: Int) {
    self.expectedCount = expectedCount
  }
}

extension ThreadRequest {
  fileprivate func replaceCancellation(_ cancellation: @escaping () -> Void) {
    lock.lock()
    self.cancellation = cancellation
    lock.unlock()
  }
}

@MainActor
final class ThreadController: ObservableObject {
  @Published private(set) var focusedItem: ThreadItem?
  @Published private(set) var directReplies: [ThreadItem] = []
  @Published private(set) var target: ThreadTarget
  @Published private(set) var isLoadingFocusedItem = false
  @Published private(set) var isLoadingInitialReplies = false
  @Published private(set) var isLoadingOlderReplies = false
  @Published private(set) var hasReachedReplyEnd = false
  @Published private(set) var errorMessage: String?
  /// The notes this one answers, oldest first: at most `maximumAncestors`
  /// of them, resolved from the cache first.
  @Published private(set) var ancestors: [ThreadItem] = []
  /// Where "show earlier" leads: the note above the oldest ancestor shown, or
  /// above the focused note while none could be resolved. Nil for a root.
  @Published private(set) var earlierTarget: ThreadTarget?
  @Published private(set) var isLoadingAncestors = false
  /// For each visible reply, what is already cached under it, by reply ID.
  @Published private(set) var replySummaries: [String: ThreadReplySummary] = [:]

  static let maximumAncestors = 3
  let pageSize = 10
  private var cursor: ThreadCursor?
  private var visibleIDs = Set<String>()
  private var olderReplyBuffer: [ThreadItem] = []
  private var bufferedReplyIDs = Set<String>()
  private var didReachReplyRepositoryEnd = false
  private var isFetchingInitialReplies = false
  private var focusedRequest: ThreadRequest?
  private var replyRequest: ThreadRequest?
  private var ancestorRequest: ThreadRequest?
  private var ancestorGeneration = 0
  private var ancestorsResolvedFor: String?
  private var repository: ThreadRepositoryProtocol?
  private var didStart = false

  init(target: ThreadTarget) {
    self.target = target
  }

  var canLoadOlderReplies: Bool {
    !olderReplyBuffer.isEmpty || !didReachReplyRepositoryEnd
  }

  func start(repository: ThreadRepositoryProtocol) {
    self.repository = repository

    if didStart {
      if focusedItem == nil {
        loadFocusedItemIfNeeded(force: true)
      }
      if let focusedItem {
        resolveAncestors(from: focusedItem)
      }
      if directReplies.isEmpty {
        loadInitialReplies(force: true)
      }
      return
    }

    didStart = true

    focusedItem = repository.cachedFocusedItem(for: target)
    if let focusedItem {
      _ = refineTarget(using: focusedItem)
      resolveAncestors(from: focusedItem)
    }

    appendInitial(repository.cachedReplies(for: target, limit: pageSize))
    loadFocusedItemIfNeeded()
    loadInitialReplies()
  }

  func loadOlderReplies() {
    guard errorMessage == nil,
      !isLoadingInitialReplies,
      !isFetchingInitialReplies,
      !isLoadingOlderReplies
    else { return }

    errorMessage = nil
    if presentBufferedReplies() {
      return
    }

    guard !didReachReplyRepositoryEnd, let repository else { return }

    isLoadingOlderReplies = true
    replyRequest = repository.fetchReplyPage(
      for: target,
      cursor: cursor,
      limit: pageSize
    ) { [weak self] result in
      DispatchQueue.main.async {
        guard let self else { return }
        self.isLoadingOlderReplies = false
        self.consumeOlder(result)
      }
    }
  }

  func registerPublishedReply(_ item: ThreadItem) {
    insertNewest(item)
  }

  func replacePublishedReply(eventID: String, with item: ThreadItem) {
    guard let index = directReplies.firstIndex(where: { $0.id == eventID }) else {
      insertNewest(item)
      return
    }

    visibleIDs.remove(eventID)
    guard visibleIDs.insert(item.id).inserted else {
      directReplies.remove(at: index)
      return
    }
    directReplies[index] = item
  }

  func retry() {
    errorMessage = nil
    if focusedItem == nil {
      loadFocusedItemIfNeeded(force: true)
    }
    if directReplies.isEmpty {
      loadInitialReplies(force: true)
    } else {
      loadOlderReplies()
    }
  }

  func cancel() {
    focusedRequest?.cancel()
    replyRequest?.cancel()
    ancestorRequest?.cancel()
    focusedRequest = nil
    replyRequest = nil
    ancestorRequest = nil
    ancestorGeneration += 1
    if isLoadingAncestors {
      isLoadingAncestors = false
      ancestorsResolvedFor = nil
    }
    isLoadingFocusedItem = false
    isLoadingInitialReplies = false
    isLoadingOlderReplies = false
    isFetchingInitialReplies = false
  }

  private func loadFocusedItemIfNeeded(force: Bool = false) {
    guard (force || focusedItem == nil),
      !isLoadingFocusedItem,
      let repository,
      target.focused.eventID != nil
    else { return }

    isLoadingFocusedItem = true
    focusedRequest = repository.fetchFocusedItem(for: target) { [weak self] result in
      DispatchQueue.main.async {
        guard let self else { return }
        self.isLoadingFocusedItem = false
        switch result {
        case .success(let item):
          if let item {
            self.focusedItem = item
            self.resolveAncestors(from: item)
            if self.refineTarget(using: item) {
              self.replyRequest?.cancel()
              self.replyRequest = nil
              self.resetReplies()
              if let repository = self.repository {
                self.appendInitial(repository.cachedReplies(for: self.target, limit: self.pageSize))
              }
              self.loadInitialReplies(force: true)
            }
          }
        case .failure(let error):
          self.errorMessage = error.localizedDescription
        }
      }
    }
  }

  private func loadInitialReplies(force: Bool = false) {
    guard (force || cursor == nil),
      !isFetchingInitialReplies,
      !isLoadingOlderReplies,
      let repository
    else { return }

    if force {
      errorMessage = nil
    }

    isFetchingInitialReplies = true
    isLoadingInitialReplies = directReplies.isEmpty
    replyRequest = repository.fetchReplyPage(
      for: target,
      cursor: nil,
      limit: pageSize
    ) { [weak self] result in
      DispatchQueue.main.async {
        guard let self else { return }
        self.isFetchingInitialReplies = false
        self.isLoadingInitialReplies = false
        self.consumeInitial(result)
      }
    }
  }

  private func consumeInitial(_ result: Result<ThreadPage<ThreadItem>, Error>) {
    switch result {
    case .success(let page):
      updateReplyPagination(page)
      appendInitial(page.items)
      updateReplyEndState()
      refreshReplySummaries()
    case .failure(let error):
      errorMessage = error.localizedDescription
    }
  }

  private func consumeOlder(_ result: Result<ThreadPage<ThreadItem>, Error>) {
    switch result {
    case .success(let page):
      updateReplyPagination(page)
      if let tail = directReplies.last {
        appendInitial(page.items.filter { !Self.belongsAfterReplyTail($0, tail) })
      }
      prepareOlderReplies(page.items)
      presentBufferedReplies()
    case .failure(let error):
      errorMessage = error.localizedDescription
    }
  }

  private func updateReplyPagination(_ page: ThreadPage<ThreadItem>) {
    cursor = page.cursor ?? cursor
    didReachReplyRepositoryEnd = page.exhausted
    if page.isIncomplete && !(directReplies.isEmpty && page.items.isEmpty && page.hasCompletedEmptyRead) {
      errorMessage = "Couldn’t finish loading replies."
    }
  }

  private func appendInitial(_ items: [ThreadItem]) {
    let additions = items
      .filter { !visibleIDs.contains($0.id) }
      .uniqued(by: \.id)
    guard !additions.isEmpty else { return }

    visibleIDs.formUnion(additions.map(\.id))
    directReplies = (directReplies + additions).sorted(by: Self.newestReplyFirst)
    refreshReplySummaries()
  }

  private func prepareOlderReplies(_ items: [ThreadItem]) {
    for item in items.uniqued(by: \.id).sorted(by: Self.newestReplyFirst) {
      guard !visibleIDs.contains(item.id), !bufferedReplyIDs.contains(item.id) else { continue }

      if let tail = olderReplyBuffer.last ?? directReplies.last {
        guard Self.belongsAfterReplyTail(item, tail) else { continue }
      }

      olderReplyBuffer.append(item)
      bufferedReplyIDs.insert(item.id)
    }
  }

  /// Appends up to one page of buffered replies in a single update, so the
  /// list applies them as one batch instead of one row per demand.
  @discardableResult
  private func presentBufferedReplies() -> Bool {
    var replies = directReplies
    var presentedCount = 0
    while presentedCount < pageSize, !olderReplyBuffer.isEmpty {
      let item = olderReplyBuffer.removeFirst()
      bufferedReplyIDs.remove(item.id)
      if IncrementalTailPresentation.append(
        item,
        id: \.id,
        to: &replies,
        visibleIDs: &visibleIDs,
        belongsAfterTail: Self.belongsAfterReplyTail
      ) {
        presentedCount += 1
      }
    }

    if presentedCount > 0 {
      directReplies = replies
      refreshReplySummaries()
    }
    updateReplyEndState()
    return presentedCount > 0
  }

  private func insertNewest(_ item: ThreadItem) {
    guard visibleIDs.insert(item.id).inserted else { return }
    directReplies.insert(item, at: 0)
  }

  private func resetReplies() {
    cursor = nil
    directReplies.removeAll()
    visibleIDs.removeAll()
    olderReplyBuffer.removeAll()
    bufferedReplyIDs.removeAll()
    didReachReplyRepositoryEnd = false
    hasReachedReplyEnd = false
    errorMessage = nil
    replySummaries = [:]
  }

  private func updateReplyEndState() {
    hasReachedReplyEnd = didReachReplyRepositoryEnd && olderReplyBuffer.isEmpty
  }

  /// Replies persisted while the page was being fetched are descendants of the
  /// visible replies; reading them back is what lets a comment say how many
  /// replies it already has. The read never reaches the network.
  private func refreshReplySummaries() {
    guard let repository else { return }
    let summaries = repository.cachedReplySummaries(for: directReplies)
    if summaries != replySummaries {
      replySummaries = summaries
    }
  }

  /// Walks up from the focused note through the cache. Only the one parent the
  /// cache lacks is asked of the relays, and the walk continues from it.
  private func resolveAncestors(from item: ThreadItem, force: Bool = false) {
    guard let repository, force || ancestorsResolvedFor != item.id else { return }

    ancestorsResolvedFor = item.id
    ancestorRequest?.cancel()
    ancestorRequest = nil
    ancestorGeneration += 1
    extendAncestors(
      from: item,
      resolved: [],
      generation: ancestorGeneration,
      repository: repository
    )
  }

  private func extendAncestors(
    from focused: ThreadItem,
    resolved: [ThreadItem],
    generation: Int,
    repository: ThreadRepositoryProtocol
  ) {
    var chain = resolved
    var oldest = chain.last ?? focused

    while chain.count < Self.maximumAncestors,
      let parentTarget = oldest.parentTarget,
      let cached = repository.cachedFocusedItem(for: parentTarget),
      Self.isNewAncestor(cached, focused: focused, chain: chain)
    {
      chain.append(cached)
      oldest = cached
    }

    publishAncestors(chain, oldest: oldest)

    guard chain.count < Self.maximumAncestors,
      let parentTarget = oldest.parentTarget,
      parentTarget.focused.eventID != nil
    else {
      isLoadingAncestors = false
      return
    }

    let resolvedChain = chain
    isLoadingAncestors = true
    ancestorRequest = repository.fetchFocusedItem(for: parentTarget) { [weak self] result in
      DispatchQueue.main.async {
        guard let self, self.ancestorGeneration == generation else { return }
        self.ancestorRequest = nil
        guard case .success(let fetched?) = result,
          Self.isNewAncestor(fetched, focused: focused, chain: resolvedChain)
        else {
          self.isLoadingAncestors = false
          return
        }
        self.extendAncestors(
          from: focused,
          resolved: resolvedChain + [fetched],
          generation: generation,
          repository: repository
        )
      }
    }
  }

  private func publishAncestors(_ chain: [ThreadItem], oldest: ThreadItem) {
    let ordered = Array(chain.reversed())
    if ancestors != ordered {
      ancestors = ordered
    }
    let earlier = oldest.parentTarget
    if earlierTarget != earlier {
      earlierTarget = earlier
    }
  }

  /// A parent that points back at the focused note or at an ancestor already
  /// found would otherwise repeat forever.
  private static func isNewAncestor(
    _ candidate: ThreadItem,
    focused: ThreadItem,
    chain: [ThreadItem]
  ) -> Bool {
    candidate.id != focused.id && !chain.contains { $0.id == candidate.id }
  }

  private static func newestReplyFirst(_ lhs: ThreadItem, _ rhs: ThreadItem) -> Bool {
    if lhs.createdAt == rhs.createdAt { return lhs.id < rhs.id }
    return lhs.createdAt > rhs.createdAt
  }

  private static func belongsAfterReplyTail(_ candidate: ThreadItem, _ tail: ThreadItem) -> Bool {
    candidate.createdAt < tail.createdAt
      || (candidate.createdAt == tail.createdAt && candidate.id > tail.id)
  }

  @discardableResult
  private func refineTarget(using item: ThreadItem) -> Bool {
    let previousTarget = target

    if item.parent != nil || item.kind == 1111 {
      target = item.target
      return target != previousTarget
    }

    let focused = target.focused.enriched(with: item)
    let root = target.root.canonicalKey == target.focused.canonicalKey
      ? focused
      : target.root
    target = ThreadTarget(
      focused: focused,
      root: root,
      commentProtocol: item.commentProtocol,
      participantPublicKeys: target.participantPublicKeys.union(item.participantPublicKeys)
    )
    return target != previousTarget
  }
}

private extension Sequence {
  func uniqued<Key: Hashable>(by keyPath: KeyPath<Element, Key>) -> [Element] {
    var keys = Set<Key>()
    return filter { keys.insert($0[keyPath: keyPath]).inserted }
  }
}
