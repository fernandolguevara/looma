import Foundation
import Combine
import NostrKit
import Testing
@testable import a

@MainActor
struct ContentSafetyTests {
  private let privateKeyHex = String(repeating: "1", count: 64)

  private func noticeTestClient() -> ModerationClient {
    ModerationClient(configuration: ModerationConfiguration(
      ownerPublicKey: String(repeating: "a", count: 64),
      policyPublicKey: String(repeating: "b", count: 64),
      endpoint: URL(string: "https://moderation.test/api/moderation/")!
    ))
  }

  private func noticeTestStatus(
    type: String = "pubkey", updatedAt: Double = 1, reason: String = "Confirmed violation",
    openAppeal: Bool = false
  ) -> ModerationAccountStatus {
    ModerationAccountStatus(
      restrictions: [.init(reportId: "report-one", targetType: type, targetId: String(repeating: "a", count: 64), reason: reason, updatedAt: updatedAt)],
      appeals: openAppeal ? [.init(id: "appeal-one", reportId: "report-one", context: "Please reconsider", status: "open", createdAt: 1)] : []
    )
  }

  @Test func restrictionNoticeLinksDirectlyToAppealAndPersistsAcknowledgement() async throws {
    let defaults = UserDefaults(suiteName: UUID().uuidString)!
    let status = noticeTestStatus()
    let publicKey = try #require(privkey_to_pubkey(privkey: privateKeyHex))
    let store = ModerationStore(client: noticeTestClient(), defaults: defaults, accountStatusLoader: { _ in status })
    store.activate(publicKey: publicKey)
    await store.refreshAccountStatus(publicKey: publicKey, privateKey: privateKeyHex)
    let notice = try #require(store.accountNotice)
    #expect(notice.title == "Account restricted in a")
    #expect(notice.route == .moderationAppeal(reportID: "report-one"))
    #expect(!notice.hasOpenAppeal)
    store.acknowledgeNotice(notice.id)
    #expect(store.accountNotice == nil)
    let restored = ModerationStore(client: noticeTestClient(), defaults: defaults, accountStatusLoader: { _ in status })
    restored.activate(publicKey: publicKey)
    await restored.refreshAccountStatus(publicKey: publicKey, privateKey: privateKeyHex)
    #expect(restored.accountNotice == nil)
    #expect(restored.accountStatus?.restrictions.count == 1)
  }

  @Test func combinedCaseUsesDistinctRowsAndOneAccountNotice() async throws {
    let eventRestriction = noticeTestStatus(type: "event").restrictions[0]
    let accountRestriction = noticeTestStatus(type: "pubkey").restrictions[0]
    #expect(eventRestriction.id != accountRestriction.id)
    let status = ModerationAccountStatus(restrictions: [eventRestriction, accountRestriction], appeals: [])
    let publicKey = try #require(privkey_to_pubkey(privkey: privateKeyHex))
    let store = ModerationStore(
      client: noticeTestClient(), defaults: UserDefaults(suiteName: UUID().uuidString)!,
      accountStatusLoader: { _ in status }
    )
    store.activate(publicKey: publicKey)
    await store.refreshAccountStatus(publicKey: publicKey, privateKey: privateKeyHex)
    let notice = try #require(store.accountNotice)
    #expect(notice.title == "Account restricted in a")
    store.acknowledgeNotice(notice.id)
    #expect(store.accountNotice == nil)
    #expect(store.accountStatus?.restrictions.count == 2)
  }

  @Test func postRestrictionWithPendingAppealOpensStatusInsteadOfDuplicateAppeal() async throws {
    let status = noticeTestStatus(type: "event", openAppeal: true)
    let publicKey = try #require(privkey_to_pubkey(privkey: privateKeyHex))
    let store = ModerationStore(client: noticeTestClient(), defaults: UserDefaults(suiteName: UUID().uuidString)!, accountStatusLoader: { _ in status })
    store.activate(publicKey: publicKey)
    await store.refreshAccountStatus(publicKey: publicKey, privateKey: privateKeyHex)
    #expect(store.accountNotice?.title == "Post restricted in a")
    #expect(store.accountNotice?.hasOpenAppeal == true)
    #expect(store.accountNotice?.route == .moderationAccount)
  }

  @Test func acknowledgedRestrictionNoticeDoesNotHideAnotherKeypairsNotice() async throws {
    let status = noticeTestStatus()
    let firstKey = try #require(privkey_to_pubkey(privkey: privateKeyHex))
    let secondPrivateKey = String(repeating: "2", count: 64)
    let secondKey = try #require(privkey_to_pubkey(privkey: secondPrivateKey))
    let store = ModerationStore(client: noticeTestClient(), defaults: UserDefaults(suiteName: UUID().uuidString)!, accountStatusLoader: { _ in status })
    store.activate(publicKey: firstKey)
    await store.refreshAccountStatus(publicKey: firstKey, privateKey: privateKeyHex)
    store.acknowledgeNotice(try #require(store.accountNotice?.id))
    store.activate(publicKey: secondKey)
    await store.refreshAccountStatus(publicKey: secondKey, privateKey: secondPrivateKey)
    #expect(store.accountNotice != nil)
    store.activate(publicKey: firstKey)
    await store.refreshAccountStatus(publicKey: firstKey, privateKey: privateKeyHex)
    #expect(store.accountNotice == nil)
  }

  @Test func restrictionNoticeClearsOnUnbanAndReturnsForRevisedDecision() async throws {
    var status = noticeTestStatus()
    let publicKey = try #require(privkey_to_pubkey(privkey: privateKeyHex))
    let store = ModerationStore(client: noticeTestClient(), defaults: UserDefaults(suiteName: UUID().uuidString)!, accountStatusLoader: { _ in status })
    store.activate(publicKey: publicKey)
    await store.refreshAccountStatus(publicKey: publicKey, privateKey: privateKeyHex)
    let firstID = try #require(store.accountNotice?.id)
    store.acknowledgeNotice(firstID)
    status = noticeTestStatus(updatedAt: 2)
    await store.refreshAccountStatus(publicKey: publicKey, privateKey: privateKeyHex, force: true)
    #expect(store.accountNotice != nil)
    #expect(store.accountNotice?.id != firstID)
    status = ModerationAccountStatus(restrictions: [], appeals: [])
    await store.refreshAccountStatus(publicKey: publicKey, privateKey: privateKeyHex, force: true)
    #expect(store.accountNotice == nil)
    #expect(store.accountStatus?.restrictions.isEmpty == true)
  }

  @Test func statusRefreshIsThrottledAndNetworkFailureKeepsCurrentIdentityStatus() async throws {
    let status = noticeTestStatus()
    var calls = 0
    let publicKey = try #require(privkey_to_pubkey(privkey: privateKeyHex))
    let store = ModerationStore(client: noticeTestClient(), defaults: UserDefaults(suiteName: UUID().uuidString)!, accountStatusLoader: { _ in
      calls += 1
      if calls > 1 { throw URLError(.notConnectedToInternet) }
      return status
    })
    store.activate(publicKey: publicKey)
    await store.refreshAccountStatus(publicKey: publicKey, privateKey: privateKeyHex)
    await store.refreshAccountStatus(publicKey: publicKey, privateKey: privateKeyHex)
    #expect(calls == 1)
    await store.refreshAccountStatus(publicKey: publicKey, privateKey: privateKeyHex, force: true)
    #expect(calls == 2)
    #expect(store.accountStatus == status)
    #expect(store.accountNotice != nil)
    store.activate(publicKey: String(repeating: "c", count: 64))
    #expect(store.accountStatus == nil)
    #expect(store.accountNotice == nil)
  }

  @Test func publicOnlyOrMismatchedSigningIdentityCannotFetchPrivateStatus() async throws {
    var calls = 0
    let status = noticeTestStatus()
    let publicKey = try #require(privkey_to_pubkey(privkey: privateKeyHex))
    let store = ModerationStore(client: noticeTestClient(), defaults: UserDefaults(suiteName: UUID().uuidString)!, accountStatusLoader: { _ in calls += 1; return status })
    store.activate(publicKey: publicKey)
    await store.refreshAccountStatus(publicKey: publicKey, privateKey: nil)
    await store.refreshAccountStatus(publicKey: publicKey, privateKey: String(repeating: "2", count: 64))
    #expect(calls == 0)
    #expect(store.accountNotice == nil)
  }

  @Test func lateStatusResponseCannotCrossIdentitySwitchEvenWhenSwitchingBack() async throws {
    let status = noticeTestStatus()
    let publicKey = try #require(privkey_to_pubkey(privkey: privateKeyHex))
    let (started, signal) = AsyncStream<Void>.makeStream()
    var response: CheckedContinuation<ModerationAccountStatus, any Error>?
    let store = ModerationStore(client: noticeTestClient(), defaults: UserDefaults(suiteName: UUID().uuidString)!, accountStatusLoader: { _ in
      try await withCheckedThrowingContinuation { continuation in
        response = continuation
        signal.yield(())
      }
    })
    store.activate(publicKey: publicKey)
    let request = Task { await store.refreshAccountStatus(publicKey: publicKey, privateKey: privateKeyHex) }
    var iterator = started.makeAsyncIterator()
    _ = await iterator.next()
    store.activate(publicKey: String(repeating: "c", count: 64))
    store.activate(publicKey: publicKey)
    response?.resume(returning: status)
    await request.value
    #expect(store.accountStatus == nil)
    #expect(store.accountNotice == nil)
    signal.finish()
  }

  @Test func newerStatusResponseWinsAndCancelledRefreshCannotShowNotice() async throws {
    let status = noticeTestStatus()
    let empty = ModerationAccountStatus(restrictions: [], appeals: [])
    let publicKey = try #require(privkey_to_pubkey(privkey: privateKeyHex))
    let (started, signal) = AsyncStream<Void>.makeStream()
    var responses: [CheckedContinuation<ModerationAccountStatus, any Error>] = []
    let store = ModerationStore(client: noticeTestClient(), defaults: UserDefaults(suiteName: UUID().uuidString)!, accountStatusLoader: { _ in
      try await withCheckedThrowingContinuation { continuation in responses.append(continuation); signal.yield(()) }
    })
    store.activate(publicKey: publicKey)
    var iterator = started.makeAsyncIterator()
    let first = Task { await store.refreshAccountStatus(publicKey: publicKey, privateKey: privateKeyHex) }
    _ = await iterator.next()
    let second = Task { await store.refreshAccountStatus(publicKey: publicKey, privateKey: privateKeyHex, force: true) }
    _ = await iterator.next()
    responses[1].resume(returning: empty)
    await second.value
    responses[0].resume(returning: status)
    await first.value
    #expect(store.accountStatus == empty)
    let cancelled = Task { await store.refreshAccountStatus(publicKey: publicKey, privateKey: privateKeyHex, force: true) }
    _ = await iterator.next()
    cancelled.cancel()
    responses[2].resume(returning: status)
    await cancelled.value
    #expect(store.accountStatus == empty)
    #expect(store.accountNotice == nil)
    signal.finish()
  }

  @Test func moderationPolicyRequiresPinnedSignerAndCorrectIdentifier() throws {
    let payload = ModerationPolicy(
      schemaVersion: 1, revision: 7,
      blockedPublicKeys: [String(repeating: "a", count: 64)],
      hiddenEventIDs: [String(repeating: "b", count: 64)]
    )
    let event = try NostrEventFactory.signedEvent(
      privateKeyHex: privateKeyHex, kind: .custom(30078),
      tags: [EventTag(id: "d", otherInformation: "a-social-media-moderation")],
      content: String(decoding: JSONEncoder().encode(payload), as: UTF8.self),
      createdAt: Timestamp(date: Date())
    )
    let data = try NostrCanonicalJSON.encode(event)
    #expect(try ModerationPolicy.verified(data, publicKey: event.publicKey) == payload)
    #expect(throws: (any Error).self) {
      try ModerationPolicy.verified(data, publicKey: String(repeating: "c", count: 64))
    }
    let invalid = try NostrEventFactory.signedEvent(
      privateKeyHex: privateKeyHex, kind: .custom(30078), tags: [],
      content: event.content, createdAt: event.createdAt
    )
    #expect(throws: (any Error).self) {
      try ModerationPolicy.verified(NostrCanonicalJSON.encode(invalid), publicKey: event.publicKey)
    }
  }

  @Test func globalModerationIsSeparateFromPersonalBlocksAndIdentityScopes() {
    let defaults = UserDefaults(suiteName: UUID().uuidString)!
    let store = ContentSafetyStore(defaults: defaults)
    let author = String(repeating: "a", count: 64)
    let event = String(repeating: "b", count: 64)
    store.applyModerationPolicy(ModerationPolicy(schemaVersion: 1, revision: 1, blockedPublicKeys: [author], hiddenEventIDs: [event]))
    store.block(author)
    store.unblock(author)
    #expect(store.isBlocked(author))
    #expect(store.isEventHidden(event))
    #expect(store.blockedPublicKeys.isEmpty)
    store.activate(ownerPublicKey: "another-keypair")
    #expect(store.shouldHide(eventID: event, authorPublicKey: author))
    store.removeLocalData(for: "another-keypair")
    #expect(store.isBlocked(author))
    store.applyModerationPolicy(ModerationPolicy(schemaVersion: 1, revision: 2, blockedPublicKeys: [], hiddenEventIDs: []))
    #expect(!store.shouldHide(eventID: event, authorPublicKey: author))
  }

  @Test func moderationRequestsUseDistinctNoncesInTheSameSecond() throws {
    let url = URL(string: "https://example.com/api/moderation/appeals")!
    let first = try NIP98.authorizationHeader(privateKeyHex: privateKeyHex, url: url, method: "POST", payload: Data("{}".utf8), requestID: "first")
    let second = try NIP98.authorizationHeader(privateKeyHex: privateKeyHex, url: url, method: "POST", payload: Data("{}".utf8), requestID: "second")
    #expect(first != second)
  }

  @Test func nip36ContentIsUnavailableAndNeverDownloaded() {
    #expect(
      ContentSafetyPolicy.presentationDecision(isSensitive: true)
        == .sensitiveUnavailable
    )
    #expect(!ContentSafetyPolicy.allowsAttachmentDownload(isSensitive: true))
  }

  @Test func onlyGlobalAccountRestrictionsDisablePublication() throws {
    let safety = ContentSafetyStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
    let author = String(repeating: "a", count: 64)
    safety.block(author)
    #expect(safety.canPublish(as: author))
    safety.applyModerationPolicy(ModerationPolicy(
      schemaVersion: 1, revision: 1, blockedPublicKeys: [], hiddenEventIDs: [String(repeating: "b", count: 64)]
    ))
    #expect(safety.canPublish(as: author))
    safety.applyModerationPolicy(ModerationPolicy(schemaVersion: 1, revision: 2, blockedPublicKeys: [author], hiddenEventIDs: []))
    #expect(!safety.canPublish(as: author.uppercased()))
    #expect(throws: AppPublicationError.self) { try safety.requirePublication(as: author) }
    safety.activate(ownerPublicKey: "different-identity")
    #expect(!safety.canPublish(as: author))
    #expect(safety.canPublish(as: String(repeating: "c", count: 64)))
    safety.applyModerationPolicy(ModerationPolicy(schemaVersion: 1, revision: 3, blockedPublicKeys: [], hiddenEventIDs: []))
    #expect(safety.canPublish(as: author))
  }

  @Test func restrictedSignedEventCannotReachPublisherOrUseSafetyChannel() throws {
    let safety = ContentSafetyStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)
    let event = try PostEventContent(privateKeyHex: privateKeyHex, content: "Test post")
    safety.applyModerationPolicy(ModerationPolicy(schemaVersion: 1, revision: 1, blockedPublicKeys: [event.event.publicKey], hiddenEventIDs: []))
    var publicationError: Error?
    event.sendToNostr(relayUrl: URL(string: "wss://unused.example")!, contentSafety: safety) {
      if case .failure(let error) = $0 { publicationError = error }
    }
    #expect(publicationError is AppPublicationError)
    var channelError: Error?
    event.sendSafetyEventToNostr(relayUrl: URL(string: "wss://unused.example")!) {
      if case .failure(let error) = $0 { channelError = error }
    }
    #expect(channelError is AppPublicationError)
  }

  @Test func regularContentRemainsDisplayableAndDownloadEligible() {
    #expect(ContentSafetyPolicy.presentationDecision(isSensitive: false) == .display)
    #expect(ContentSafetyPolicy.allowsAttachmentDownload(isSensitive: false))
  }

  @Test func composerWarningPresetsUseOnlyStandardNip36Tags() {
    for warning in ComposerContentWarning.allCases where warning.isPublishable {
      let draft = NIP01.textNote(
        content: "Test post", isSensitive: warning.isSensitive, sensitiveReason: warning.reason
      )
      if warning == .none {
        #expect(draft.tags.isEmpty)
        #expect(!draft.nips.contains(.nip36))
      } else {
        #expect(draft.tags.count == 1)
        #expect(draft.tags.first?.id == "content-warning")
        #expect(draft.tags.first?.otherInformation == [warning.reason])
        #expect(draft.nips.contains(.nip36))
      }
    }
  }

  @Test func declaredProhibitedCategoriesCannotBePublished() {
    for warning in [ComposerContentWarning.nudity, .graphicViolence] {
      #expect(!warning.isPublishable)
      #expect(warning.publicationError != nil)
    }
    for warning in ComposerContentWarning.allCases where warning.isPublishable {
      #expect(warning.publicationError == nil)
    }
  }

  @Test func contentWarningPreferenceDefaultsToHiddenPersistsAndPublishesChanges() throws {
    let suite = "ContentSafetyTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let coordinator = Coordinator(defaults: defaults)
    #expect(coordinator.hideGeneralContentWarnings)
    var publishedValues: [Bool] = []
    let subscription = coordinator.$hideGeneralContentWarnings.sink { publishedValues.append($0) }
    defer { subscription.cancel() }
    coordinator.hideGeneralContentWarnings = false
    #expect(publishedValues == [true, false])
    #expect(!Coordinator(defaults: defaults).hideGeneralContentWarnings)
    coordinator.hideGeneralContentWarnings = true
    #expect(Coordinator(defaults: defaults).hideGeneralContentWarnings)
  }

  @Test func generalWarningsAreHiddenByDefaultAndRespectPreferenceForDownloads() {
    for warning in ComposerContentWarning.allCases where warning.isSensitive && warning.isPublishable {
      #expect(ContentSafetyPolicy.presentationDecision(isSensitive: true, reason: warning.reason) == .sensitiveUnavailable)
      #expect(!ContentSafetyPolicy.allowsAttachmentDownload(isSensitive: true, reason: warning.reason))
      #expect(ContentSafetyPolicy.presentationDecision(
        isSensitive: true, reason: " \(warning.reason.uppercased()) ", hideGeneralWarnings: false
      ) == .display)
      #expect(ContentSafetyPolicy.allowsAttachmentDownload(
        isSensitive: true, reason: warning.reason, hideGeneralWarnings: false
      ))
    }
  }

  @Test func unknownAndProhibitedWarningsRemainUnavailableWithPreferenceOff() {
    for reason in ["", "Sensitive content", "NSFW", "nudity", "pornography", "gore", "Spoilers and nudity"] +
      [ComposerContentWarning.nudity.reason, ComposerContentWarning.graphicViolence.reason] {
      #expect(ContentSafetyPolicy.presentationDecision(
        isSensitive: true, reason: reason, hideGeneralWarnings: false
      ) == .sensitiveUnavailable)
      #expect(!ContentSafetyPolicy.allowsAttachmentDownload(
        isSensitive: true, reason: reason, hideGeneralWarnings: false
      ))
    }
  }

  @Test func nsfwOverridesPermittedWarningAndMissingSensitiveFlag() {
    for sensitive in [false, true] {
      #expect(ContentSafetyPolicy.presentationDecision(
        isSensitive: sensitive, reason: "Spoilers", hashtags: [" #NSFW "], hideGeneralWarnings: false
      ) == .sensitiveUnavailable)
      #expect(!ContentSafetyPolicy.allowsAttachmentDownload(
        isSensitive: sensitive, reason: "Spoilers",
        tags: [NostrTag(id: "t", values: ["NSFW"])], hideGeneralWarnings: false
      ))
    }
  }

  @Test func allWarningTagsMustBePermittedBeforeContentCanBeDisplayed() {
    let general = NostrTag(id: "content-warning", values: ["Spoilers"])
    for other in ["nudity", "", "Unknown warning"] {
      let tags = [general, NostrTag(id: "content-warning", values: [other])]
      #expect(ContentSafetyPolicy.presentationDecision(
        isSensitive: false, tags: tags, hideGeneralWarnings: false
      ) == .sensitiveUnavailable)
      #expect(!ContentSafetyPolicy.allowsAttachmentDownload(
        isSensitive: false, tags: tags, hideGeneralWarnings: false
      ))
    }
    #expect(ContentSafetyPolicy.presentationDecision(
      isSensitive: false, tags: [general], hideGeneralWarnings: false
    ) == .display)
  }

  @Test func warningPolicyMatchesThreadAndEventPresentations() throws {
    let draft = NIP01.textNote(content: "Test post", isSensitive: true, sensitiveReason: "Spoilers")
    let event = try PostEventContent(privateKeyHex: privateKeyHex, draft: draft).event
    let fresh = FeedItem(textNoteEvent: event)
    let thread = ThreadProtocolStrategies.contentWarning(from: fresh.tags)
    #expect(thread.reason == "Spoilers")
    for item in [fresh] {
      let model = EventViewModel(feedItem: item)
      #expect(model.contentPresentation(hideGeneralWarnings: true) == .sensitiveUnavailable)
      #expect(model.contentPresentation(hideGeneralWarnings: false) == .display)
      #expect(model.canRevealContentWarning)
      #expect(ContentSafetyPolicy.allowsAttachmentDownload(
        isSensitive: item.isSensitiveContent, reason: item.sensitiveContentReason,
        hashtags: item.hashtags, tags: item.tags, hideGeneralWarnings: false
      ))
    }
  }

  @Test func warningSummaryPreservesTheMostRestrictiveWarning() throws {
    for restriction in ["nudity", "", "Unrecognized warning"] {
      let draft = NostrWriteEventDraft(
        kind: .textNote,
        tags: [
          NIP36.contentWarningTag(reason: "Spoilers"),
          NIP36.contentWarningTag(reason: restriction)
        ],
        content: "Test post", nips: [.nip36]
      )
      let event = try PostEventContent(privateKeyHex: privateKeyHex, draft: draft).event
      let fresh = FeedItem(textNoteEvent: event)
      #expect(fresh.sensitiveContentReason == restriction)
      #expect(ThreadProtocolStrategies.contentWarning(from: fresh.tags).reason == restriction)
      for item in [fresh] {
        let model = EventViewModel(feedItem: item)
        #expect(model.contentPresentation(hideGeneralWarnings: false) == .sensitiveUnavailable)
        #expect(!model.canRevealContentWarning)
      }
    }
  }

  @Test func nsfwHashtagsAreFilteredWithoutMatchingUnrelatedTopics() {
    #expect(ContentSafetyPolicy.hasSensitiveHashtag(["bitcoin", "NSFW"]))
    #expect(ContentSafetyPolicy.hasSensitiveHashtag([" #nsfw "]))
    #expect(!ContentSafetyPolicy.hasSensitiveHashtag(["nsfwork", "news"]))
    #expect(!ContentSafetyPolicy.hasSensitiveHashtag([]))
    let warning = ThreadProtocolStrategies.contentWarning(
      from: [NostrTag(id: "t", values: ["NSFW"])]
    )
    #expect(warning.isSensitive)
    #expect(!ContentSafetyPolicy.allowsAttachmentDownload(isSensitive: warning.isSensitive))
  }

  @Test func safetyEmailIncludesOnlyTheSelectedPublicTarget() throws {
    let reportURL = try #require(AppSafetyContact.reportURL(
      target: .event(id: "event-id", authorPublicKey: "author-key")
    ))
    let components = try #require(URLComponents(url: reportURL, resolvingAgainstBaseURL: false))
    #expect(components.scheme == "mailto")
    #expect(components.path == AppSafetyContact.email)
    let body = try #require(components.queryItems?.first { $0.name == "body" }?.value)
    #expect(body.contains("Event ID: event-id"))
    #expect(body.contains("Author public key: author-key"))
    #expect(!body.contains("nsec"))
  }

  @Test func generalContactEmailDoesNotIncludeReportOrIdentityData() throws {
    let url = try #require(AppSafetyContact.emailURL)
    let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
    #expect(components.scheme == "mailto")
    #expect(components.path == "global@logicomnipresence.com")
    #expect(components.queryItems == nil)
  }

  @Test func nsfwFilteringCoversUnmarkedPosts() throws {
    let draft = NostrWriteEventDraft(
      kind: .textNote,
      tags: [EventTag(id: "t", otherInformation: "NSFW")],
      content: "An unmarked post",
      nips: []
    )
    let event = try PostEventContent(privateKeyHex: privateKeyHex, draft: draft).event
    #expect(FeedItem(textNoteEvent: event).isSensitiveContent)
  }

  @Test func bundledLegalDocumentsAreCompleteAndUseSecurePublicURLs() throws {
    #expect(AppLegalDocument.allCases.count == 6)

    let expectedURLs: [AppLegalDocument: String] = [
      .privacy: "https://a.logicomnipresence.com/privacy",
      .privacyChoices: "https://a.logicomnipresence.com/privacy#choices",
      .communityStandards: "https://a.logicomnipresence.com/community-standards",
      .terms: "https://a.logicomnipresence.com/terms",
      .security: "https://a.logicomnipresence.com/privacy#security",
      .support: "https://a.logicomnipresence.com/support"
    ]

    for document in AppLegalDocument.allCases {
      #expect(!document.title.isEmpty)
      #expect(!document.summary.isEmpty)
      #expect(!document.sections.isEmpty)
      #expect(document.sections.allSatisfy { !$0.title.isEmpty && !$0.paragraphs.isEmpty })

      let url = try #require(document.publicURL)
      #expect(url.scheme == "https")
      #expect(url.host() == "a.logicomnipresence.com")
      #expect(url.absoluteString == expectedURLs[document])
    }
  }

  @Test func safetyStateIsScopedByOwnerPublicKey() throws {
    let suiteName = "ContentSafetyTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let store = ContentSafetyStore(defaults: defaults)
    store.activate(ownerPublicKey: "owner-a")
    store.block("BLOCKED-A")
    store.hideEvent("EVENT-A")

    store.activate(ownerPublicKey: "owner-b")
    #expect(!store.isBlocked("blocked-a"))
    #expect(!store.isEventHidden("event-a"))

    store.block("blocked-b")
    store.activate(ownerPublicKey: "OWNER-A")
    #expect(store.isBlocked("blocked-a"))
    #expect(store.isEventHidden("event-a"))
    #expect(!store.isBlocked("blocked-b"))
  }

  @Test func guestStatePersistsWithoutLeakingIntoSavedKeys() throws {
    let suiteName = "ContentSafetyTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let store = ContentSafetyStore(defaults: defaults)
    store.block("guest-block")

    store.activate(ownerPublicKey: "saved-key")
    #expect(!store.isBlocked("guest-block"))

    store.activate(ownerPublicKey: nil)
    #expect(store.isBlocked("guest-block"))
  }

  @Test func eventVisibilityChecksAuthorAndReposter() throws {
    let suiteName = "ContentSafetyTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let store = ContentSafetyStore(defaults: defaults)
    store.block("author")
    #expect(store.shouldHide(eventID: "event", authorPublicKey: "author"))

    store.unblock("author")
    store.block("reposter")
    #expect(
      store.shouldHide(
        eventID: "event",
        authorPublicKey: "author",
        actorPublicKey: "reposter"
      )
    )

    store.unblock("reposter")
    store.hideEvent("event")
    #expect(store.shouldHide(eventID: "event", authorPublicKey: "author"))
  }

  @Test func mergingRemoteMuteListPreservesLocalFallback() throws {
    let suiteName = "ContentSafetyTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let store = ContentSafetyStore(defaults: defaults)
    store.activate(ownerPublicKey: "owner")
    store.block("local-block")
    store.mergeBlockedPublicKeys(["REMOTE-BLOCK", "local-block"])

    #expect(store.blockedPublicKeys == ["local-block", "remote-block"])
  }

  @Test func nip56BuildsProtocolCorrectEventAndProfileTargets() {
    let eventDraft = NIP56.report(
      target: .event(id: "event-id", authorPublicKey: "author-key"),
      type: .spam
    )
    #expect(eventDraft.kind == .custom(1984))
    #expect(
      eventDraft.tags.contains {
        $0.id == "e" && $0.otherInformation == ["event-id", "spam"]
      }
    )
    #expect(
      eventDraft.tags.contains {
        $0.id == "p" && $0.otherInformation == ["author-key"]
      }
    )

    let profileDraft = NIP56.report(
      target: .profile(publicKey: "profile-key"),
      type: .impersonation
    )
    #expect(profileDraft.kind == .custom(1984))
    #expect(profileDraft.tags.count == 1)
    #expect(profileDraft.tags.first?.id == "p")
    #expect(
      profileDraft.tags.first?.otherInformation
        == ["profile-key", "impersonation"]
    )
  }

  @Test func nip51MuteListUsesPrivateEncryptedContent() throws {
    let draft = try NIP51.privateMuteList(
      blockedPublicKeys: ["blocked-b", "blocked-a"],
      privateKeyHex: privateKeyHex
    )

    #expect(draft.kind == .custom(10000))
    #expect(draft.tags.isEmpty)
    #expect(!draft.content.isEmpty)
    #expect(draft.nips.contains(.nip51))

    let publicKeyHex = try #require(privkey_to_pubkey(privkey: privateKeyHex))
    let conversationKey = try NIP44.conversationKey(
      privateKeyHex: privateKeyHex,
      publicKeyHex: publicKeyHex
    )
    let plaintext = try NIP44.decrypt(draft.content, conversationKey: conversationKey)
    let data = try #require(plaintext.data(using: .utf8))
    let items = try #require(JSONSerialization.jsonObject(with: data) as? [[String]])

    #expect(items == [["p", "blocked-a"], ["p", "blocked-b"]])
  }

  @Test func nip51ReadsSignedPrivateMuteList() throws {
    let draft = try NIP51.privateMuteList(
      blockedPublicKeys: ["blocked-b", "blocked-a"],
      privateKeyHex: privateKeyHex
    )
    let event = try PostEventContent(privateKeyHex: privateKeyHex, draft: draft).event

    let mutedPublicKeys = try NIP51.mutedPublicKeys(
      from: MuteListEvent(event: event),
      privateKeyHex: privateKeyHex
    )

    #expect(mutedPublicKeys == ["blocked-a", "blocked-b"])
  }

  @Test func nip51ReadsPublicMuteTagsWithoutPrivateKey() throws {
    let draft = NostrWriteEventDraft(
      kind: .custom(10000),
      tags: [
        EventTag(id: "p", otherInformation: "PUBLIC-BLOCK"),
        EventTag(id: "e", otherInformation: "ignored-event"),
      ],
      content: "",
      nips: [.nip51]
    )
    let event = try PostEventContent(privateKeyHex: privateKeyHex, draft: draft).event

    let mutedPublicKeys = try NIP51.mutedPublicKeys(
      from: MuteListEvent(event: event),
      privateKeyHex: nil
    )

    #expect(mutedPublicKeys == ["public-block"])
  }

  @Test func accountScopedPreferencesStayIsolatedPerPublicKey() throws {
    let suite = "ContentSafetyTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let accountA = String(repeating: "a", count: 64)
    let accountB = String(repeating: "b", count: 64)

    let coordinator = Coordinator(defaults: defaults)
    coordinator.activate(publicKey: accountA)
    coordinator.setAccentColor(Coordinator.AccentColorOption.purple.rawValue)
    coordinator.blurredImages = false
    coordinator.autoplayVideos = false
    coordinator.setAttachmentLoadingMode(Coordinator.AttachmentLoadingMode.askFirst.rawValue)
    coordinator.hideGeneralContentWarnings = false
    coordinator.setNotifyMeAbout(Coordinator.NotificationScope.conversations.rawValue)
    coordinator.playNotificationSounds = true

    coordinator.activate(publicKey: accountB)
    #expect(coordinator.selectedAccentColor == .blue)
    #expect(coordinator.blurredImages)
    #expect(coordinator.autoplayVideos)
    #expect(coordinator.selectedAttachmentLoadingMode == .automatically)
    #expect(coordinator.hideGeneralContentWarnings)
    #expect(coordinator.selectedNotificationScope == .all)
    #expect(!coordinator.playNotificationSounds)

    coordinator.setAccentColor(Coordinator.AccentColorOption.orange.rawValue)
    coordinator.activate(publicKey: accountA.uppercased())
    #expect(coordinator.selectedAccentColor == .purple)
    #expect(!coordinator.blurredImages)
    #expect(!coordinator.autoplayVideos)
    #expect(coordinator.selectedAttachmentLoadingMode == .askFirst)
    #expect(!coordinator.hideGeneralContentWarnings)
    #expect(coordinator.selectedNotificationScope == .conversations)
    #expect(coordinator.playNotificationSounds)

    let reloaded = Coordinator(defaults: defaults)
    reloaded.activate(publicKey: accountB)
    #expect(reloaded.selectedAccentColor == .orange)
  }

  @MainActor
  @Test func foregroundActivityNotificationsFilterBySelectedScope() {
    let target = String(repeating: "a", count: 64)
    let actor = String(repeating: "b", count: 64)
    let now = Date().addingTimeInterval(5)

    let reactionItem = ActivityItem(
      id: "reaction-1",
      kind: .reaction,
      actorPublicKey: actor,
      targetPublicKey: target,
      actorProfile: nil,
      createdAt: now,
      context: "",
      detail: nil,
      relatedEventID: "event-1",
      relatedEventKind: 1,
      route: .profile(publicKey: actor)
    )
    let mentionItem = ActivityItem(
      id: "mention-1",
      kind: .mention,
      actorPublicKey: actor,
      targetPublicKey: target,
      actorProfile: nil,
      createdAt: now.addingTimeInterval(1),
      context: "Hello",
      detail: nil,
      relatedEventID: "event-2",
      relatedEventKind: 1,
      route: .profile(publicKey: actor)
    )

    let center = ForegroundActivityNotificationCenter()
    center.activate(publicKey: target)
    center.setPreferences(
      allowedKinds: Coordinator.NotificationScope.conversations.allowedActivityKinds,
      playsSound: false
    )
    center.receive([reactionItem])
    #expect(center.currentItem == nil)

    center.receive([mentionItem])
    #expect(center.currentItem?.id == "mention-1")

    center.setPreferences(
      allowedKinds: Coordinator.NotificationScope.off.allowedActivityKinds,
      playsSound: true
    )
    #expect(center.currentItem == nil)
  }
}
