// a

import NostrKit
import SwiftData
import SwiftUI

/// A curated account suggested to new or exploring readers.
struct RecommendedAccount: Identifiable, Sendable {
  var id: String { publicKey }
  let publicKey: String
  let fallbackName: String
}

/// A profile found by typed people search, with the first reason it ranked.
struct ProfileSearchResult: Identifiable, Sendable {
  var id: String { publicKey }
  let publicKey: String
  let profile: ProfileSearchProfile?
  let score: Int
  let reason: String
}

/// The one people search of the app: Search, the share sheet, the composer's
/// @mentions and a watcher's people all find and order people the same way.
/// One query runs three ways: cached profiles ranked by how well the name or
/// NIP-05 matches (exact, then prefix, then contained) and by the person's own
/// signals (messages, reactions, follows, liked posts, My Verse), NIP-50 search
/// on the active relays, and a NIP-05 lookup when the text is an identifier.
/// A pasted npub, `nostr:` link or hex key fetches that one profile instead.
@MainActor
@Observable
final class ProfileSearchController {
  static let recommendedAccounts = [
    RecommendedAccount(
      publicKey: "4c27eda72e9371c065c3d69568152c87607e4f0862f749eefd58776b06163730",
      fallbackName: "Fer"
    ),
    RecommendedAccount(
      publicKey: "ac44a2bad2e5308a18f38170fa5e0d9a4604a5ad1e37184c0284e4e6ce8f0df5",
      fallbackName: "a social media"
    ),
  ]

  static let recommendedPublicKeys = Set(recommendedAccounts.map(\.publicKey))

  struct Context {
    let modelContext: ModelContext
    let nostrData: NostrData
    let activePublicKey: String?
    let isBlocked: (String) -> Bool
  }

  /// How a screen uses the search. Search and the share sheet look people up;
  /// the composer and a watcher complete a name while it is typed.
  struct Options {
    /// Ranks suggestions before anything is typed (after a bare `@`).
    var suggestsWithoutQuery = false
    /// Fewest characters before cached profiles are ranked. Relays are asked
    /// from `minimumQueryLength` characters in every mode.
    var minimumLocalQueryLength = 2
    /// Ranks cached profiles on every keystroke instead of after a short pause.
    var ranksImmediately = false
    /// Leaves out profiles with no name, bio or picture.
    var requiresMetadata = false
    /// Also matches the text of a person's recent posts.
    var matchesPosts = true

    static let search = Options()
    static let completion = Options(
      suggestsWithoutQuery: true,
      minimumLocalQueryLength: 1,
      ranksImmediately: true,
      requiresMetadata: true,
      matchesPosts: false
    )
  }

  static let minimumQueryLength = 2
  static let resultLimit = 20

  let options: Options

  private(set) var results: [ProfileSearchResult] = []
  private(set) var isSearchingRelays = false
  /// Profiles relays or NIP-05 returned for the current query.
  private(set) var remoteProfiles: [ProfileSearchProfile] = []

  @ObservationIgnored private var context: Context?
  @ObservationIgnored private var searchTask: Task<Void, Never>?
  @ObservationIgnored private var remoteSearchRequest: ProfileSearchRequest?
  @ObservationIgnored private var nip05LookupTask: Task<Void, Never>?
  @ObservationIgnored private var nip05MetadataRequest: ProfileSearchRequest?
  @ObservationIgnored private var generation = UUID()
  /// Cached profiles and signals, read once per identity: completions rank on
  /// every keystroke. `invalidateCaches()` reads them again.
  @ObservationIgnored private var cachedProfileList: [ProfileSearchProfile]?
  @ObservationIgnored private var cachedSignals: Signals?
  @ObservationIgnored private var cachedSignalsOwner: String?

  init(options: Options = .search) {
    self.options = options
  }

  /// The key in a pasted npub, nprofile, `nostr:` link or 64-character hex key.
  static func pastedPublicKey(in rawText: String) -> String? {
    guard case .profile(let publicKey)? = NostrPastedIdentifier(rawText) else { return nil }
    return publicKey
  }

  /// Starts a search for the text, replacing the one in flight.
  func search(_ rawText: String, context: Context) {
    cancel()
    self.context = context
    let generation = UUID()
    self.generation = generation
    remoteProfiles = []

    let query = ProfileSearchText.normalizedQuery(rawText)
    switch NostrPastedIdentifier(rawText) {
    case .event?, .address?:
      // A pasted note or event is opened, not searched as a name.
      results = []
      return
    case .profile?, nil:
      break
    }

    if let publicKey = Self.pastedPublicKey(in: rawText) {
      results = []
      guard !context.isBlocked(publicKey) else { return }
      isSearchingRelays = true
      beginRemoteSearch(mode: .publicKey(publicKey), query: query, generation: generation)
      return
    }

    if query.isEmpty {
      if options.suggestsWithoutQuery {
        refreshResults(for: "")
      } else {
        results = []
      }
      return
    }

    guard query.count >= options.minimumLocalQueryLength else {
      results = []
      return
    }

    if options.ranksImmediately {
      refreshResults(for: query)
    }

    let asksRelays = query.count >= Self.minimumQueryLength
    guard asksRelays || !options.ranksImmediately else { return }

    isSearchingRelays = asksRelays
    let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
    let ranksImmediately = options.ranksImmediately
    searchTask = Task { [weak self] in
      if !ranksImmediately {
        try? await Task.sleep(for: .milliseconds(180))
        guard !Task.isCancelled, let self else { return }
        self.refreshResults(for: query)
      }

      try? await Task.sleep(for: .milliseconds(120))
      guard !Task.isCancelled, let self, self.generation == generation, asksRelays else { return }
      self.beginRemoteSearch(mode: .text(text), query: query, generation: generation)
      self.beginNIP05Lookup(query: text, generation: generation)
    }
  }

  /// Reads cached profiles and signals again on the next search.
  func invalidateCaches() {
    cachedProfileList = nil
    cachedSignals = nil
    cachedSignalsOwner = nil
  }

  /// Stops the search in flight; results stay until the next search.
  func cancel() {
    searchTask?.cancel()
    searchTask = nil
    remoteSearchRequest?.cancel()
    remoteSearchRequest = nil
    nip05LookupTask?.cancel()
    nip05LookupTask = nil
    nip05MetadataRequest?.cancel()
    nip05MetadataRequest = nil
    generation = UUID()
    isSearchingRelays = false
  }

  /// The newest of the stored profile and what this search received.
  func profile(for publicKey: String, in modelContext: ModelContext) -> ProfileSearchProfile? {
    let remoteProfile = remoteProfiles.first { $0.publicKey == publicKey }
    var descriptor = FetchDescriptor<RUserProfile>(
      predicate: #Predicate { $0.publicKey == publicKey }
    )
    descriptor.fetchLimit = 1

    let cachedProfile = (try? modelContext.fetch(descriptor).first)
      .flatMap(ProfileSearchProfile.init(cachedProfile:))

    guard let remoteProfile else { return cachedProfile }
    guard let cachedProfile else { return remoteProfile }
    return remoteProfile.createdAt >= cachedProfile.createdAt ? remoteProfile : cachedProfile
  }

  // MARK: - Searching

  private func refreshResults(for query: String) {
    guard let context else { return }
    if cachedSignalsOwner != context.activePublicKey {
      invalidateCaches()
    }
    let cached = cachedProfileList ?? Self.cachedProfiles(limit: 2_000, in: context.modelContext)
    cachedProfileList = cached
    let signals = cachedSignals ?? Self.signals(activePublicKey: context.activePublicKey, in: context.modelContext)
    cachedSignals = signals
    cachedSignalsOwner = context.activePublicKey

    let profiles = Self.merged(cached: cached, remote: remoteProfiles)
      .filter { !context.isBlocked($0.publicKey) }
    results = Array(
      Self.rank(
        profiles,
        query: query,
        remotePublicKeys: Set(remoteProfiles.map(\.publicKey)),
        signals: signals,
        options: options,
        activePublicKey: context.activePublicKey
      )
      .prefix(Self.resultLimit)
    )
  }

  private func beginRemoteSearch(mode: ProfileSearchMode, query: String, generation: UUID) {
    guard self.generation == generation, let context else { return }

    let repository = NostrProfileSearchRepository(nostrData: context.nostrData)
    remoteSearchRequest = repository.search(
      mode: mode,
      limit: Self.resultLimit,
      freshness: .refreshFromRelays
    ) { [weak self] profiles in
      Task { @MainActor in
        guard let self, self.generation == generation else { return }

        self.remoteProfiles = Self.merged(cached: self.remoteProfiles, remote: profiles)
        self.isSearchingRelays = false
        self.remoteSearchRequest = nil

        if !mode.isExactPublicKey {
          self.refreshResults(for: query)
        }
      }
    }
  }

  private func beginNIP05Lookup(query: String, generation: UUID) {
    let normalizedQuery = ProfileSearchText.normalizedQuery(query)
    guard NIP05.parse(normalizedQuery) != nil else { return }

    nip05LookupTask = Task { [weak self] in
      guard let resolvedProfile = await ProfileSearchText.resolvedNIP05Profile(for: query),
        !Task.isCancelled,
        let self,
        self.generation == generation,
        let context = self.context
      else {
        return
      }

      self.remoteProfiles = Self.merged(cached: self.remoteProfiles, remote: [resolvedProfile])
      self.refreshResults(for: normalizedQuery)

      let repository = NostrProfileSearchRepository(nostrData: context.nostrData)
      self.nip05MetadataRequest = repository.search(
        mode: .publicKey(resolvedProfile.publicKey),
        limit: 1,
        freshness: .refreshFromRelays
      ) { [weak self] profiles in
        Task { @MainActor in
          guard let self, self.generation == generation else { return }
          self.remoteProfiles = Self.merged(
            cached: self.remoteProfiles,
            remote: profiles.isEmpty ? [resolvedProfile] : profiles
          )
          self.nip05MetadataRequest = nil
          self.refreshResults(for: normalizedQuery)
        }
      }
    }
  }

  // MARK: - Ranking

  /// What the person's own activity says about other people.
  struct Signals {
    var interactionScores: [String: Int] = [:]
    var likeScores: [String: Int] = [:]
    var watcherMatches = Set<String>()
    var postText: [String: String] = [:]
    var followingPublicKeys = Set<String>()
  }

  nonisolated static func signals(activePublicKey: String?, in modelContext: ModelContext) -> Signals {
    let watcherTerms = fetchWatcherTerms(activePublicKey: activePublicKey, in: modelContext)
    let postSignals = fetchPostSignals(watcherTerms: watcherTerms)
    guard !Task.isCancelled else { return Signals() }
    return Signals(
      interactionScores: fetchInteractionScores(activePublicKey: activePublicKey, in: modelContext),
      likeScores: postSignals.likeScores,
      watcherMatches: postSignals.watcherMatches,
      postText: postSignals.profileText,
      followingPublicKeys: fetchFollowingPublicKeys(activePublicKey: activePublicKey, in: modelContext)
    )
  }

  /// Points for how well a field matches: the whole field, its start, or
  /// somewhere inside. `exact`, `prefix` and `contains` are the field's weights.
  nonisolated static func matchScore(
    of field: String,
    query: String,
    exact: Int,
    prefix: Int,
    contains: Int
  ) -> Int {
    let field = field.lowercased()
    guard !query.isEmpty, !field.isEmpty else { return 0 }
    if field == query { return exact }
    if field.hasPrefix(query) { return prefix }
    if field.contains(query) { return contains }
    return 0
  }

  /// Reads and ranks suggestions away from scene updates. Only the container
  /// crosses the executor boundary; the worker owns its own model context.
  static func suggestedProfiles(in container: ModelContainer, activePublicKey: String?) async -> [ProfileSearchResult] {
    let read = Task.detached(priority: .userInitiated) {
      guard !Task.isCancelled else { return [ProfileSearchResult]() }
      let context = ModelContext(container)
      let profiles = cachedProfiles(limit: 220, in: context)
      guard !profiles.isEmpty, !Task.isCancelled else { return [] }
      let signals = Self.signals(activePublicKey: activePublicKey, in: context)
      guard !Task.isCancelled else { return [] }
      return rank(
        profiles, query: "", remotePublicKeys: [], signals: signals,
        options: Options(), activePublicKey: activePublicKey
      )
    }
    return await withTaskCancellationHandler {
      await read.value
    } onCancel: {
      read.cancel()
    }
  }

  private nonisolated static func rank(
    _ profiles: [ProfileSearchProfile],
    query: String,
    remotePublicKeys: Set<String>,
    signals: Signals,
    options: Options,
    activePublicKey: String?
  ) -> [ProfileSearchResult] {
    profiles
      .compactMap { profile -> ProfileSearchResult? in
        guard profile.publicKey != activePublicKey else { return nil }
        guard !options.requiresMetadata || profile.hasMetadata else { return nil }

        let isRemoteResult = remotePublicKeys.contains(profile.publicKey)
        var score = 0
        var reasons: [String] = []

        if !query.isEmpty {
          let npub = bech32_pubkey(profile.publicKey) ?? profile.publicKey
          let postText = options.matchesPosts ? signals.postText[profile.publicKey] ?? "" : ""
          let searchableText = [profile.name, profile.about, profile.nip05, profile.publicKey, npub, postText]
            .joined(separator: " ")
            .lowercased()
          guard isRemoteResult || searchableText.contains(query) else { return nil }

          let nameScore = matchScore(of: profile.name, query: query, exact: 160, prefix: 120, contains: 80)
          if nameScore > 0 {
            score += nameScore
            reasons.append("Name")
          }
          let nip05Score = matchScore(of: profile.nip05, query: query, exact: 180, prefix: 130, contains: 90)
          if nip05Score > 0 {
            score += nip05Score
            reasons.append("NIP-05")
          }
          if npub.lowercased().contains(query) || profile.publicKey.lowercased().contains(query) {
            score += 70
            reasons.append("Public Key")
          }
          if profile.about.lowercased().contains(query) {
            score += 45
            reasons.append("Bio")
          }
          if postText.lowercased().contains(query) {
            score += 35
            reasons.append("Posts")
          }
        }

        let interactionScore = signals.interactionScores[profile.publicKey, default: 0]
        if interactionScore > 0 {
          score += 40 + min(interactionScore, 40)
          reasons.append("Interaction")
        }

        let likeScore = signals.likeScores[profile.publicKey, default: 0]
        if likeScore > 0 {
          score += min(likeScore, 50)
          reasons.append("Liked Posts")
        }

        if signals.followingPublicKeys.contains(profile.publicKey) {
          score += 30
          reasons.append("Following")
        }

        if signals.watcherMatches.contains(profile.publicKey) {
          score += 25
          reasons.append("My Verse")
        }

        if isRemoteResult {
          score += 20
        }

        if profile.createdAt > .distantPast {
          score += 4
        }

        guard !query.isEmpty || score > 0 || profile.hasMetadata else { return nil }

        return ProfileSearchResult(
          publicKey: profile.publicKey,
          profile: profile,
          score: score,
          reason: reasons.first
            ?? (isRemoteResult ? "Search" : (profile.hasMetadata ? "Cached" : "Profile"))
        )
      }
      .sorted { lhs, rhs in
        if lhs.score == rhs.score {
          return sortTitle(lhs.profile, publicKey: lhs.publicKey)
            .localizedCaseInsensitiveCompare(sortTitle(rhs.profile, publicKey: rhs.publicKey))
            == .orderedAscending
        }

        return lhs.score > rhs.score
      }
  }

  nonisolated static func cachedProfiles(limit: Int, in modelContext: ModelContext) -> [ProfileSearchProfile] {
    var descriptor = FetchDescriptor<RUserProfile>(
      sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
    )
    descriptor.fetchLimit = limit
    return ((try? modelContext.fetch(descriptor)) ?? [])
      .compactMap(ProfileSearchProfile.init(cachedProfile:))
  }

  /// One profile per key, the newest metadata winning.
  static func merged(
    cached: [ProfileSearchProfile],
    remote: [ProfileSearchProfile]
  ) -> [ProfileSearchProfile] {
    var profilesByPublicKey = Dictionary(
      cached.map { ($0.publicKey, $0) },
      uniquingKeysWith: { lhs, rhs in lhs.createdAt >= rhs.createdAt ? lhs : rhs }
    )

    for profile in remote {
      if let existing = profilesByPublicKey[profile.publicKey],
        existing.createdAt > profile.createdAt
      {
        continue
      }
      profilesByPublicKey[profile.publicKey] = profile
    }

    return Array(profilesByPublicKey.values)
  }

  nonisolated static func sortTitle(_ profile: ProfileSearchProfile?, publicKey: String) -> String {
    if let name = profile?.name, name.isValidName() {
      return name
    }

    return bech32_pubkey(publicKey) ?? publicKey
  }

  // MARK: - Signals

  private nonisolated static func fetchInteractionScores(
    activePublicKey: String?,
    in modelContext: ModelContext
  ) -> [String: Int] {
    guard let activePublicKey else { return [:] }

    var scores: [String: Int] = [:]

    var messageDescriptor = FetchDescriptor<RDirectMessage>(
      sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
    )
    messageDescriptor.fetchLimit = 160

    for message in (try? modelContext.fetch(messageDescriptor)) ?? [] {
      guard let peerPublicKey = message.peerPublicKey(for: activePublicKey) else { continue }
      scores[peerPublicKey, default: 0] += 6
    }

    // Reactions the key gave, and reactions to the key, from the event store.
    let store = NostrEventStore.shared
    let given = store.eventsNow(matching: StoreFilter(
      authors: [activePublicKey], kinds: [7], limit: 240
    ))
    for reaction in given.compactMap(NostrReaction.init(event:))
    where !reaction.targetPublicKey.isEmpty && reaction.targetPublicKey != activePublicKey {
      scores[reaction.targetPublicKey, default: 0] += 4
    }
    let received = store.eventsNow(matching: StoreFilter(
      kinds: [7], tags: ["p": [activePublicKey]], limit: 240
    ))
    for reaction in received.compactMap(NostrReaction.init(event:))
    where reaction.targetPublicKey == activePublicKey && reaction.reactorPublicKey != activePublicKey {
      scores[reaction.reactorPublicKey, default: 0] += 5
    }

    var followDescriptor = FetchDescriptor<RFollowNotification>(
      sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
    )
    followDescriptor.fetchLimit = 120

    for notification in (try? modelContext.fetch(followDescriptor)) ?? []
      where notification.targetPublicKey == activePublicKey
    {
      scores[notification.followerPublicKey, default: 0] += 5
    }

    return scores
  }

  private struct RecentNote {
    let eventID: String
    let publicKey: String
    let content: String
    let createdAt: Int64
  }

  private struct PostSignals {
    var likeScores: [String: Int] = [:]
    var watcherMatches = Set<String>()
    var profileText: [String: String] = [:]
  }

  private nonisolated static func fetchPostSignals(watcherTerms: [String]) -> PostSignals {
    // The event store's newest notes.
    let notes = NostrEventStore.shared
      .eventsNow(matching: StoreFilter(kinds: [1], limit: 220))
      .map { RecentNote(eventID: $0.id, publicKey: $0.publicKey, content: $0.content, createdAt: Int64($0.createdAt.timestamp)) }

    // Likes among the event store's newest reactions.
    var likeScoresByEventID: [String: Int] = [:]
    let reactions = NostrEventStore.shared
      .eventsNow(matching: StoreFilter(kinds: [7], limit: 600))
      .compactMap(NostrReaction.init(event:))
    for reaction in reactions where reaction.isLike {
      likeScoresByEventID[reaction.reactedEventId, default: 0] += 1
    }

    var signals = PostSignals()

    for note in notes {
      guard !Task.isCancelled else { break }
      guard TextNoteFeedPolicy.accepts(content: note.content) else { continue }
      signals.likeScores[note.publicKey, default: 0] += likeScoresByEventID[note.eventID, default: 0]

      let normalizedContent = note.content.lowercased()
      if watcherTerms.contains(where: { normalizedContent.contains($0) }) {
        signals.watcherMatches.insert(note.publicKey)
      }

      if signals.profileText[note.publicKey, default: ""].count < 2_000 {
        signals.profileText[note.publicKey, default: ""].append(" \(normalizedContent)")
      }
    }

    return signals
  }

  private nonisolated static func fetchWatcherTerms(
    activePublicKey: String?,
    in modelContext: ModelContext
  ) -> [String] {
    guard let activePublicKey else { return [] }

    let ownerPublicKey = activePublicKey
    let descriptor = FetchDescriptor<VerseWatcher>(
      predicate: #Predicate { $0.ownerPublicKey == ownerPublicKey && $0.isEnabled }
    )

    let watchers = (try? modelContext.fetch(descriptor)) ?? []
    return watchers.flatMap(\.terms)
  }

  private nonisolated static func fetchFollowingPublicKeys(
    activePublicKey: String?,
    in modelContext: ModelContext
  ) -> Set<String> {
    guard let activePublicKey else { return [] }

    let ownerPublicKey = activePublicKey
    var descriptor = FetchDescriptor<RContactList>(
      predicate: #Predicate { $0.publicKey == ownerPublicKey }
    )
    descriptor.fetchLimit = 1

    guard let contactList = try? modelContext.fetch(descriptor).first else {
      return []
    }

    return Set(contactList.effectiveFollowingPublicKeys)
  }
}
