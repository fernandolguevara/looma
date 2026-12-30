import NostrKit
import SwiftUI

struct ModerationResourceView<Value: Decodable, Content: View>: View {
  @EnvironmentObject private var keys: KeyManager
  @EnvironmentObject private var moderation: ModerationStore
  let path: String
  @ViewBuilder let content: (Value, @escaping () async -> Void) -> Content
  @State private var value: Value?
  @State private var error: String?

  var body: some View {
    Group {
      if let value {
        content(value, load)
      } else if let error {
        ContentUnavailableView {
          Label("Unable to Load", systemImage: "exclamationmark.triangle")
        } description: { Text(error) } actions: {
          Button("Retry") { Task { await load() } }
            .buttonStyle(.inlineAction)
        }
      } else {
        ProgressView()
      }
    }
    .task(id: "\(keys.selectedKey)|\(path)") {
      value = nil
      error = nil
      await load()
    }
    .refreshable { await load() }
  }

  private func load() async {
    let identity = keys.selectedKey
    do {
      let result: Value = try await moderation.client.request(path, privateKey: keys.selectedPrivateKeyHex)
      guard !Task.isCancelled, keys.selectedKey == identity else { return }
      value = result
      error = nil
    } catch {
      guard !Task.isCancelled, keys.selectedKey == identity else { return }
      value = nil
      self.error = error.localizedDescription
      if case ModerationClientError.server(403, _) = error { moderation.activate(publicKey: keys.selectedPublicKeyHex) }
    }
  }
}

struct ModerationView: View {
  @EnvironmentObject private var moderation: ModerationStore
  @EnvironmentObject private var keys: KeyManager
  @State private var before: Int64?
  @State private var status = "open"
  @State private var showOfficialMessages = false
  private var oldestFirst: Bool { status == "open" || status == "approval" }

  var body: some View {
    ModerationResourceView<ModerationQueue, _>(path: "admin/reports?status=\(status)&grouped=1&order=\(oldestFirst ? "oldest" : "newest")\(before.map { "&\(oldestFirst ? "after" : "before")=\($0)" } ?? "")") { queue, _ in
      List {
        Section {
          Picker("Reports", selection: $status) {
            Text("Open").tag("open")
            Text("Approval").tag("approval")
            Text("All").tag("all")
          }.pickerStyle(.segmented)
          if moderation.role == .owner {
            NavigationLink(value: AppNavigation.Route.bugReports) {
              Label("Bug Reports", systemImage: "ladybug")
            }
            Button("Official Messages", systemImage: "envelope") { showOfficialMessages = true }
            NavigationLink(value: AppNavigation.Route.officialRecommendedRelays) {
              Label("Official Recommended Relays", systemImage: "antenna.radiowaves.left.and.right")
            }
          }
          NavigationLink(value: AppNavigation.Route.moderationAppeals) {
            Label("Open Appeals", systemImage: "text.bubble")
          }
          if moderation.role?.canManageTeam == true {
            NavigationLink(value: AppNavigation.Route.moderationTeam) {
              Label("Moderation Team", systemImage: "person.2")
            }
          }
        }
        Section("Reports") {
          if let summary = queue.summary {
            LabeledContent("Awaiting review", value: String(summary.openCount))
            if let reports = summary.reportCount {
              LabeledContent("Individual reports", value: String(reports))
            }
            if summary.overdueCount > 0 {
              Label("\(summary.overdueCount) overdue", systemImage: "clock.badge.exclamationmark")
                .foregroundStyle(.red)
            }
            if let deadline = summary.nextDeadline {
              LabeledContent("Earliest deadline") {
                Text(Date(timeIntervalSince1970: deadline), format: .dateTime)
              }
            }
          }
          ForEach(queue.reports) { report in
            NavigationLink(value: AppNavigation.Route.moderationCase(id: report.id)) {
              VStack(alignment: .leading, spacing: 4) {
                HStack {
                  Text(report.reason.capitalized)
                  Spacer()
                  Text(report.status.capitalized).foregroundStyle(.secondary)
                }
                Text(report.userContext ?? report.targetId).lineLimit(2).font(.subheadline)
                if let count = report.reportCount, count > 1 {
                  Text("\(count) reports").font(.caption.weight(.semibold))
                }
                Text(Date(timeIntervalSince1970: report.createdAt), style: .relative)
                  .font(.caption).foregroundStyle(.secondary)
                if ["open", "reviewing"].contains(report.status), Date().timeIntervalSince1970 - report.createdAt >= 86400 {
                  Label("Review overdue", systemImage: "clock.badge.exclamationmark").font(.caption).foregroundStyle(.red)
                }
              }
            }
          }
          if queue.reports.isEmpty { Text("No reports").foregroundStyle(.secondary) }
          if let next = queue.nextCursor {
            Button("More Reports") { before = next }
          }
          if before != nil { Button("First Reports") { before = nil } }
        }
      }
    }
    .navigationTitle("Moderation")
    .sheet(isPresented: $showOfficialMessages) {
      NavigationStack { ModerationOfficialMessagesView() }
    }
    .onChange(of: keys.selectedKey) { _, _ in before = nil }
    .onChange(of: status) { _, _ in before = nil }
  }
}

struct OfficialRecommendedRelaysView: View {
  private struct Draft: Codable {
    let recommendations: [OfficialRecommendedRelay]
  }

  private struct LegacyDraft: Codable {
    let relayAddresses: [String]
  }

  @EnvironmentObject private var keys: KeyManager
  @AppStorage("moderation.officialRecommendedRelaysDraft.v1") private var draftData = Data()

  @State private var recommendations: [OfficialRecommendedRelay] = []
  @State private var newAddress = ""
  @State private var isLoading = true
  @State private var isPublishing = false
  @State private var loadError: String?

  private var ownerPublicKey: String {
    ModerationConfiguration.current.ownerPublicKey
  }

  private var isOfficialIdentitySelected: Bool {
    keys.selectedPublicKeyHex == ownerPublicKey && keys.selectedPrivateKeyHex != nil
  }

  var body: some View {
    Form {
      if isLoading {
        Section {
          Label {
            Text("Loading Official Relay Set…")
          } icon: {
            ProgressView().controlSize(.small)
          }
          .foregroundStyle(.secondary)
        }
      } else if let loadError {
        Section {
          ContentUnavailableView {
            Label("Unable to Load", systemImage: "exclamationmark.triangle")
          } description: {
            Text(loadError)
          } actions: {
            Button("Retry") { Task { await load() } }
              .buttonStyle(.inlineAction)
          }
        }
      } else {
        Section {
          HStack(spacing: 8) {
            TextField("wss://relay.example.com", text: $newAddress)
              .textInputAutocapitalization(.never)
              .autocorrectionDisabled()

            if !newAddress.isEmpty {
              Button {
                newAddress = ""
              } label: {
                Image(systemName: "xmark.circle.fill")
                  .foregroundStyle(.secondary)
              }
              .buttonStyle(.borderless)
            }

            Button {
              addRelays()
            } label: {
              Image(systemName: "plus.circle.fill")
            }
            .buttonStyle(.borderless)
            .disabled(
              newAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || recommendations.count >= OfficialRecommendedRelayPolicy.maxRelayCount
            )
          }
        } header: {
          Text("Add Relay")
        } footer: {
          Text("Paste one relay, or several separated by commas. Keep the official set small and intentional.")
        }

        Section {
          if recommendations.isEmpty {
            Label("No relays recommended", systemImage: "antenna.radiowaves.left.and.right")
              .foregroundStyle(.secondary)
          } else {
            ForEach($recommendations) { $recommendation in
              NavigationLink {
                OfficialRecommendedRelayDetailView(
                  recommendation: $recommendation,
                  onChange: saveDraft
                )
              } label: {
                VStack(alignment: .leading, spacing: 3) {
                  Text(recommendation.address)
                    .lineLimit(1)
                  Text(recommendation.purposeSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
              }
              .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button(role: .destructive) {
                  removeRelay(recommendation.address)
                } label: {
                  Label("Delete", systemImage: "trash")
                }
              }
            }
          }
        } header: {
          Text("Recommended Relays")
        } footer: {
          Text("Open a relay to choose whether a recommends it for posts, direct messages, or both.")
        }

        Section {
          Button {
            publish()
          } label: {
            if isPublishing {
              Label {
                Text("Publishing Recommended Relays…")
              } icon: {
                ProgressView().controlSize(.small)
              }
            } else {
              Label("Publish Recommended Relays", systemImage: "dot.radiowaves.left.and.right")
            }
          }
          .disabled(isPublishing || !isOfficialIdentitySelected)
        } footer: {
          Text("Publishes one signed NIP-78 kind 30078 app configuration only to a’s HTTP service. It is not broadcast to public relays.")
        }
      }
    }
    .navigationTitle("Official Recommended Relays")
    .navigationBarTitleDisplayMode(.inline)
    .task(id: keys.selectedKey) {
      await load()
    }
  }

  @MainActor
  private func load() async {
    isLoading = true
    loadError = nil
    defer { isLoading = false }

    if let draft = try? JSONDecoder().decode(Draft.self, from: draftData) {
      recommendations = draft.recommendations
      return
    }
    if let legacyDraft = try? JSONDecoder().decode(LegacyDraft.self, from: draftData) {
      recommendations = legacyDraft.relayAddresses.map {
        OfficialRecommendedRelay(address: $0, posts: true, directMessages: false)
      }
      saveDraft()
      return
    }

    guard let events = await OwnedIdentityEventStore.shared.fetch(publicKey: ownerPublicKey) else {
      loadError = "The official list could not be read from a right now."
      return
    }

    recommendations = OfficialRecommendedRelayPolicy.currentRecommendations(
      from: events,
      ownerPublicKey: ownerPublicKey
    )
  }

  private func addRelays() {
    let incoming = PublishedRelayListPolicy.normalizedRelayURLs(from: newAddress)
      .map(\.absoluteString)
    let existing = Set(recommendations.map { $0.address.lowercased() })
    let additions = incoming
      .filter { !existing.contains($0.lowercased()) }
      .map { OfficialRecommendedRelay(address: $0, posts: true, directMessages: false) }
    guard !incoming.isEmpty,
      recommendations.count + additions.count <= OfficialRecommendedRelayPolicy.maxRelayCount
    else {
      EfimerousManager.shared.showMessage(
        incoming.isEmpty ? "Enter a valid wss relay" : "Keep the official list to eight relays"
      )
      return
    }

    recommendations.append(contentsOf: additions)
    newAddress = ""
    saveDraft()
  }

  private func removeRelay(_ address: String) {
    recommendations.removeAll { $0.address == address }
    saveDraft()
  }

  private func saveDraft() {
    draftData = (try? JSONEncoder().encode(Draft(recommendations: recommendations))) ?? Data()
  }

  private func publish() {
    guard keys.selectedPrivateKeyHex != nil, !isPublishing else {
      EfimerousManager.shared.showMessage("Select the a social media owner key")
      return
    }

    isPublishing = true
    Task { @MainActor in
      defer { isPublishing = false }
      guard let privateKeyHex = await keys.authorizedPrivateKey(for: .moderation) else { return }
      do {
        let event = try OfficialRecommendedRelayPolicy.signedEvent(
          recommendations: recommendations,
          privateKeyHex: privateKeyHex,
          ownerPublicKey: ownerPublicKey
        )
        try await OwnedIdentityEventStore.shared.publish(event)
        draftData = Data()
        EfimerousManager.shared.showMessage("Recommended relays published")
      } catch {
        EfimerousManager.shared.showMessage(error.localizedDescription)
      }
    }
  }
}

private struct OfficialRecommendedRelayDetailView: View {
  @Binding var recommendation: OfficialRecommendedRelay
  let onChange: () -> Void

  var body: some View {
    Form {
      Section {
        Toggle("Posts", isOn: Binding(
          get: { recommendation.posts },
          set: {
            recommendation.posts = $0
            onChange()
          }
        ))
        .disabled(recommendation.posts && !recommendation.directMessages)

        Toggle("Direct Messages", isOn: Binding(
          get: { recommendation.directMessages },
          set: {
            recommendation.directMessages = $0
            onChange()
          }
        ))
        .disabled(recommendation.directMessages && !recommendation.posts)
      } header: {
        Text("Recommended For")
      } footer: {
        Text("Posts configures Read and Write. Direct Messages configures DM Inbox. Every relay must have at least one purpose.")
      }
    }
    .navigationTitle(recommendation.address)
    .navigationBarTitleDisplayMode(.inline)
  }
}

struct ModerationCaseView: View {
  private enum Presentation: String, Identifiable {
    case decision, returnReview
    var id: String { rawValue }
  }
  @EnvironmentObject private var moderation: ModerationStore
  let id: String
  @State private var presentation: Presentation?

  var body: some View {
    ModerationResourceView<ModerationCaseDetail, _>(path: "admin/reports/\(id)") { detail, reload in
      List {
        Section("Report") {
          LabeledContent("Reason", value: detail.report.reason.capitalized)
          LabeledContent("Status", value: detail.report.status.capitalized)
          LabeledContent("Related reports", value: String(detail.relatedReports))
          Text(Date(timeIntervalSince1970: detail.report.createdAt), format: .dateTime)
          if let context = detail.report.userContext { Text(context).textSelection(.enabled) }
        }
        ModerationEvidenceSection(report: detail.report, reload: reload)
        if let review = detail.pendingReview {
          let reviewIsStale = detail.report.moderationVersion.map { $0 != review.reportVersion } ?? false
          Section("Awaiting Principal Approval") {
            LabeledContent("Proposed decision", value: review.action.capitalized)
            LabeledContent("Scope", value: review.scope == "targetAndAuthor" ? "Post and author" : "Reported target")
            Text(review.reason).textSelection(.enabled)
            LabeledContent("Reviewed by") { Text(review.reviewerPubkey).font(.caption.monospaced()).lineLimit(1) }
            Text(Date(timeIntervalSince1970: review.createdAt), format: .dateTime)
            if reviewIsStale {
              Label("Case changed since review. Return it for a new review.", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
            }
            if moderation.role == .owner {
              Button("Approve Review", systemImage: "checkmark.shield") { presentation = .decision }
                .disabled(reviewIsStale)
              Button("Return to Reviewer", systemImage: "arrow.uturn.backward") { presentation = .returnReview }
            }
          }
        }
        if let restrictions = detail.restrictions, !restrictions.isEmpty {
          Section("Active Restrictions") {
            ForEach(restrictions) { restriction in
              Label(restriction.targetType == "pubkey" ? "Account restricted" : "Post unavailable",
                    systemImage: "hand.raised")
              Text(restriction.reason)
            }
          }
        }
        ForEach(detail.appeals) { appeal in
          Section("Appeal - \(appeal.status.capitalized)") {
            Text(appeal.context).textSelection(.enabled)
            Text(Date(timeIntervalSince1970: appeal.createdAt), format: .dateTime).font(.caption)
          }
        }
        Section {
          if let caseID = detail.report.resolvedByReportId, caseID != id {
            NavigationLink("Open Group Decision", value: AppNavigation.Route.moderationCase(id: caseID))
          } else if detail.pendingReview == nil {
            Button(moderation.role == .owner ? "Resolve Case" : "Submit Review", systemImage: "checkmark.shield") { presentation = .decision }
          }
        }
        if !detail.audit.isEmpty {
          Section("History") {
            ForEach(detail.audit) { entry in
              VStack(alignment: .leading, spacing: 4) {
                Text(entry.action.capitalized).font(.headline)
                Text(entry.reason)
                Text(entry.actorPubkey).font(.caption.monospaced()).lineLimit(1)
                Text(Date(timeIntervalSince1970: entry.createdAt), format: .dateTime).font(.caption)
              }
            }
          }
        }
      }
      .sheet(item: $presentation) { selection in
        switch selection {
        case .decision:
          ModerationDecisionForm(report: detail.report, canRestrictAuthor: detail.canRestrictAuthor == true, review: detail.pendingReview, reload: reload)
        case .returnReview:
          if let review = detail.pendingReview { ModerationReturnReviewForm(review: review, reload: reload) }
        }
      }
    }
    .navigationTitle("Review Report")
  }
}

private struct ModerationEvidenceSection: View {
  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var moderation: ModerationStore
  @EnvironmentObject private var keys: KeyManager
  let report: ModerationCase
  let reload: () async -> Void
  @State private var recovering = false
  @State private var error: String?

  var body: some View {
    Section("Reported Content") {
      Text(report.targetId).font(.caption.monospaced()).textSelection(.enabled)
      if report.targetType == "pubkey" {
        NavigationLink("Open Profile", value: AppNavigation.Route.profile(publicKey: report.targetId))
      } else {
        NavigationLink("Open Event", value: AppNavigation.Route.event(reference: NostrEventReference(
          id: report.targetId, relayHints: report.relayHints, kind: nil, publicKey: report.targetAuthorPubkey
        )))
        if let author = report.targetAuthorPubkey {
          NavigationLink("Open Author Profile", value: AppNavigation.Route.profile(publicKey: author))
        }
        if let raw = report.evidenceJson,
          let event = try? JSONDecoder().decode(Event.self, from: Data(raw.utf8)) {
          Text(event.content).textSelection(.enabled)
        } else {
          Label("Signed evidence not attached", systemImage: "doc.badge.ellipsis")
          Button("Recover Signed Evidence", systemImage: "arrow.down.doc") { recovering = true }
            .disabled(recovering)
          if recovering { ProgressView("Looking up event") }
        }
      }
      if let error { Text(error).foregroundStyle(.red) }
      ForEach(report.relayHints, id: \.self) { Text($0).font(.caption).textSelection(.enabled) }
    }
    .task(id: recovering) {
      guard recovering else { return }
      await recover()
    }
    .onChange(of: keys.selectedKey) { _, _ in recovering = false; error = nil }
  }

  private func recover() async {
    let identity = keys.selectedKey
    guard let signingKey = await keys.authorizedPrivateKey(for: .moderation) else {
      recovering = false
      return
    }
    defer { recovering = false }
    do {
      guard let author = report.targetAuthorPubkey else {
        error = "The report is missing the author's public key. You can still resolve the case for the reported post."
        return
      }
      let reference = NostrEventReference(id: report.targetId, relayHints: report.relayHints, publicKey: author)
      var event = try await NostrEventStore.shared.moderationEvidence(for: reference)
      if event == nil {
        let activeRelays = nostrData.storedRelays.activeRelayAddresses.compactMap(URL.init(string:))
        event = await ModerationEvidenceLookup.fetch(reference, from: activeRelays)
        if event == nil, !Task.isCancelled {
          guard await keys.authorizeExternalRelayRead(), keys.selectedKey == identity else { return }
          let plan = await EmbeddedEventLookup.relayReadPlan(
            hints: reference.relayHints, authorPublicKey: reference.publicKey,
            activeRelayURLs: activeRelays, modelContainer: nostrData.modelContainer
          )
          event = await ModerationEvidenceLookup.fetch(reference, from: plan.externalRelayURLs)
          if event == nil {
            event = await ModerationEvidenceLookup.fetch(reference, from: [EmbeddedEventLookup.publicCacheRelay])
          }
        }
      }
      guard !Task.isCancelled, keys.selectedKey == identity else { return }
      guard let event, EmbeddedEventLookup.matches(event, reference) else {
        error = "The signed event could not be recovered. You can still resolve the case for the reported post."
        return
      }
      struct Submission: Encodable { let evidence: Event }
      let body = try JSONEncoder().encode(Submission(evidence: event))
      let _: ModerationAcknowledgement = try await moderation.client.request(
        "admin/reports/\(report.id)/evidence", privateKey: signingKey, method: "POST", body: body
      )
      guard !Task.isCancelled, keys.selectedKey == identity else { return }
      error = nil
      await reload()
    } catch {
      guard !Task.isCancelled, keys.selectedKey == identity else { return }
      self.error = error.localizedDescription
    }
  }
}

private struct ModerationDecisionForm: View {
  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject private var keys: KeyManager
  @EnvironmentObject private var moderation: ModerationStore
  @EnvironmentObject private var safety: ContentSafetyStore
  let report: ModerationCase
  let canRestrictAuthor: Bool
  let review: ModerationReview?
  let reload: () async -> Void
  @State private var action = "block"
  @State private var reason = ""
  @State private var submitting = false
  @State private var error: String?
  @State private var includeAuthor: Bool
  @State private var decisionID = UUID().uuidString
  @State private var saved = false
  private var isOwner: Bool { moderation.role == .owner }
  private var scope: String { action == "block" && includeAuthor && canRestrictAuthor ? "targetAndAuthor" : "target" }

  init(report: ModerationCase, canRestrictAuthor: Bool, review: ModerationReview? = nil, reload: @escaping () async -> Void) {
    self.report = report
    self.canRestrictAuthor = canRestrictAuthor
    self.reload = reload
    self.review = review
    _includeAuthor = State(initialValue: review.map { $0.scope == "targetAndAuthor" } ?? canRestrictAuthor)
    _action = State(initialValue: review?.action ?? "block")
    _reason = State(initialValue: review?.reason ?? "")
  }

  var body: some View {
    NavigationStack {
      Form {
        Picker("Decision", selection: $action) {
          Text("Restrict Content").tag("block")
          Text("Lift Case Restrictions").tag("allow")
          Text("Dismiss Report").tag("dismiss")
        }
        .disabled(review != nil || saved)
        if action == "block", report.targetType == "event" {
          Toggle("Also restrict the author", isOn: $includeAuthor)
            .disabled(!canRestrictAuthor || review != nil || saved)
          if !canRestrictAuthor {
            Text("Recover signed evidence before restricting the author.")
              .font(.caption).foregroundStyle(.secondary)
          }
        }
        TextField("Reason", text: $reason, axis: .vertical).lineLimit(3...6)
          .disabled(review != nil || saved)
        if isOwner {
          Section("Message to Reporters") {
            Text(message(audience: "reporter")).font(.subheadline).textSelection(.enabled)
          }
          if action != "dismiss" {
            Section("Message to Reported Author") {
              Text(message(audience: "author")).font(.subheadline).textSelection(.enabled)
            }
          }
        }
        if saved { Label("Decision saved", systemImage: "checkmark.shield") }
        if let error { Text(error).foregroundStyle(.red) }
      }
      .navigationTitle(isOwner ? "Approve Decision" : "Submit Review")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button(saved ? "Retry Messages" : isOwner ? "Approve & Send" : "Submit") { Task { await submit() } }
            .disabled(submitting || reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || reason.count > 500)
        }
      }
      .disabled(submitting)
      .interactiveDismissDisabled(submitting)
    }
    .onChange(of: keys.selectedKey) { _, _ in dismiss() }
  }

  private func submit() async {
    guard let key = await keys.authorizedPrivateKey(for: .moderation) else { return }
    let identity = keys.selectedPublicKeyHex
    let principal = isOwner
    submitting = true
    defer { submitting = false }
    do {
      if !saved {
        struct Submission: Encodable {
          let id: String; let action: String; let reason: String; let scope: String
          let reviewID: String?; let reportVersion: Int?
        }
        let input = Submission(id: decisionID, action: action, reason: reason, scope: scope,
          reviewID: review?.id, reportVersion: report.moderationVersion)
        let body = try JSONEncoder().encode(input)
        let _: ModerationAcknowledgement = try await moderation.client.request(
          "admin/reports/\(report.id)/\(principal ? "decision" : "review")", privateKey: key, method: "POST", body: body
        )
        guard !Task.isCancelled, keys.selectedPublicKeyHex == identity else { return }
        saved = true
      }
      if principal {
        await moderation.refreshPolicy(into: safety, force: true)
        try await moderation.client.deliverOfficialDecision(decisionID, privateKey: key)
      }
      guard !Task.isCancelled, keys.selectedPublicKeyHex == identity else { return }
      await reload()
      dismiss()
    } catch {
      guard keys.selectedPublicKeyHex == identity else { return }
      self.error = saved ? "The decision is saved. Official messages are pending: \(error.localizedDescription)" : error.localizedDescription
    }
  }

  private func message(audience: String) -> String {
    ModerationOfficialMessage.content(audience: audience, reportID: report.id, decisionID: decisionID,
      action: action, scope: scope, reason: reason.trimmingCharacters(in: .whitespacesAndNewlines))
  }
}

private struct ModerationReturnReviewForm: View {
  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject private var moderation: ModerationStore
  @EnvironmentObject private var keys: KeyManager
  let review: ModerationReview
  let reload: () async -> Void
  @State private var reason = ""
  @State private var submitting = false
  @State private var error: String?

  var body: some View {
    NavigationStack {
      Form {
        TextField("Requested changes", text: $reason, axis: .vertical).lineLimit(3...6)
        if let error { Text(error).foregroundStyle(.red) }
      }
      .navigationTitle("Return Review")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Return") { Task { await submit() } }
            .disabled(submitting || reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || reason.count > 500)
        }
      }
      .disabled(submitting).interactiveDismissDisabled(submitting)
    }
    .onChange(of: keys.selectedKey) { _, _ in dismiss() }
  }

  private func submit() async {
    guard let key = await keys.authorizedPrivateKey(for: .moderation) else { return }
    submitting = true
    defer { submitting = false }
    let identity = keys.selectedPublicKeyHex
    do {
      let body = try JSONEncoder().encode(["reviewID": review.id, "reason": reason])
      let _: ModerationAcknowledgement = try await moderation.client.request(
        "admin/reports/\(review.reportId)/return-review", privateKey: key, method: "POST", body: body
      )
      guard !Task.isCancelled, identity == keys.selectedPublicKeyHex else { return }
      await reload()
      dismiss()
    } catch { if identity == keys.selectedPublicKeyHex { self.error = error.localizedDescription } }
  }
}

private struct ModerationOfficialMessagesView: View {
  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject private var moderation: ModerationStore
  @EnvironmentObject private var keys: KeyManager
  @State private var sending = false
  @State private var error: String?

  var body: some View {
    ModerationResourceView<ModerationNotificationQueue, _>(path: "admin/notifications") { queue, reload in
      List {
        LabeledContent("Pending delivery", value: String(queue.pendingCount))
        if let error { Text(error).foregroundStyle(.red) }
        ForEach(queue.notifications) { notification in
          Section {
            Text(notification.recipientPubkey).font(.caption.monospaced()).textSelection(.enabled)
            Text(notification.content).textSelection(.enabled)
            Button("Sign & Send", systemImage: "paperplane") {
              Task { await send(notification, reload: reload) }
            }.disabled(sending)
          }
        }
      }
    }
    .navigationTitle("Official Messages")
    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
    .onChange(of: keys.selectedKey) { _, _ in dismiss() }
  }

  private func send(_ notification: ModerationOfficialNotification, reload: () async -> Void) async {
    guard let key = await keys.authorizedPrivateKey(for: .moderation) else { return }
    let identity = keys.selectedPublicKeyHex
    sending = true
    defer { sending = false }
    do {
      try await moderation.client.deliverOfficialNotification(notification, privateKey: key)
      guard !Task.isCancelled, identity == keys.selectedPublicKeyHex else { return }
      error = nil
      await reload()
    } catch { if identity == keys.selectedPublicKeyHex { self.error = error.localizedDescription } }
  }
}

struct ModerationAppealsView: View {
  private struct Queue: Decodable { let appeals: [ModerationAppeal] }
  var body: some View {
    ModerationResourceView<Queue, _>(path: "admin/appeals") { queue, _ in
      List {
        ForEach(queue.appeals) { appeal in
          NavigationLink(value: AppNavigation.Route.moderationCase(id: appeal.reportId)) {
            Text(appeal.context).lineLimit(3)
          }
        }
        if queue.appeals.isEmpty { Text("No open appeals").foregroundStyle(.secondary) }
      }
    }
    .navigationTitle("Appeals")
  }
}

struct ModerationTeamView: View {
  @EnvironmentObject private var moderation: ModerationStore
  @EnvironmentObject private var keys: KeyManager
  private struct Edit: Identifiable { let id: String; let role: ModerationRole? }
  @State private var edit: Edit?

  var body: some View {
    ModerationResourceView<ModerationTeam, _>(path: "admin/roles") { team, reload in
      List {
        Section("Owner") { Text(team.ownerPublicKey).font(.caption.monospaced()).textSelection(.enabled) }
        Section("Team") {
          ForEach(team.roles) { member in
            Button {
              edit = Edit(id: member.pubkey, role: member.role)
            } label: {
              VStack(alignment: .leading) {
                Text(member.pubkey).lineLimit(1).font(.caption.monospaced())
                Text(member.role.rawValue.capitalized).foregroundStyle(.secondary)
              }
            }
            .disabled(member.pubkey == keys.selectedPublicKeyHex || (moderation.role != .owner && member.role == .admin))
          }
          Button("Add Moderator", systemImage: "person.badge.plus") { edit = Edit(id: "", role: nil) }
        }
      }
      .sheet(item: $edit) { selection in
        ModerationRoleForm(publicKey: selection.id, currentRole: selection.role, reload: reload)
      }
    }
    .navigationTitle("Moderation Team")
  }
}

private struct ModerationRoleForm: View {
  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject private var moderation: ModerationStore
  @EnvironmentObject private var keys: KeyManager
  let publicKey: String
  let currentRole: ModerationRole?
  let reload: () async -> Void
  @State private var identity = ""
  @State private var role = "moderator"
  @State private var submitting = false
  @State private var error: String?

  var body: some View {
    NavigationStack {
      Form {
        TextField("npub or public key", text: $identity)
          .textInputAutocapitalization(.never).autocorrectionDisabled().disabled(!publicKey.isEmpty)
        Picker("Role", selection: $role) {
          Text("Moderator").tag("moderator")
          if moderation.role == .owner { Text("Administrator").tag("admin") }
          if currentRole != nil { Text("Remove Access").tag("revoke") }
        }
        if let error { Text(error).foregroundStyle(.red) }
      }
      .navigationTitle("Moderator Access")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") { Task { await submit() } }.disabled(submitting || identity.isEmpty)
        }
      }
      .disabled(submitting).interactiveDismissDisabled(submitting)
    }
    .onAppear { identity = publicKey; role = currentRole?.rawValue ?? "moderator" }
    .onChange(of: keys.selectedKey) { _, _ in dismiss() }
  }

  private func submit() async {
    guard let target = PublicKeyIdentity.publicKeyHex(from: identity) else {
      error = "Enter a valid public key."
      return
    }
    guard let key = await keys.authorizedPrivateKey(for: .moderation) else { return }
    submitting = true
    defer { submitting = false }
    do {
      let body = try JSONEncoder().encode(["role": role == "revoke" ? nil : role])
      let _: ModerationAcknowledgement = try await moderation.client.request(
        "admin/roles/\(target)", privateKey: key, method: "PUT", body: body
      )
      await reload()
      dismiss()
    } catch { self.error = error.localizedDescription }
  }
}

struct ModerationAccountView: View {
  private struct AppealSelection: Identifiable { let id: String }
  @State private var appeal: AppealSelection?

  var body: some View {
    ModerationResourceView<ModerationAccountStatus, _>(path: "my-status") { status, reload in
      List {
        Section("Restrictions") {
          ForEach(status.restrictions) { restriction in
            VStack(alignment: .leading, spacing: 8) {
              Text(restriction.reason)
              Text(restriction.targetId).font(.caption.monospaced()).lineLimit(1)
              if !status.appeals.contains(where: { $0.reportId == restriction.reportId && $0.status == "open" }) {
                Button("Appeal") { appeal = AppealSelection(id: restriction.reportId) }
              }
            }
          }
          if status.restrictions.isEmpty { Text("No active restrictions").foregroundStyle(.secondary) }
        }
        Section("Appeals") {
          ForEach(status.appeals) { appeal in
            VStack(alignment: .leading) {
              Text(appeal.context)
              Text(appeal.status.capitalized).foregroundStyle(.secondary)
            }
          }
        }
      }
      .sheet(item: $appeal) { selection in
        NavigationStack {
          ModerationAppealForm(
            reportID: selection.id,
            reason: status.restrictions.first(where: { $0.reportId == selection.id })?.reason,
            reload: reload
          )
        }
      }
    }
    .navigationTitle("Safety & Appeals")
  }
}

struct ModerationAppealForm: View {
  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject private var moderation: ModerationStore
  @EnvironmentObject private var keys: KeyManager
  let reportID: String
  var reason: String? = nil
  let reload: () async -> Void
  @State private var context = ""
  @State private var submitting = false
  @State private var error: String?

  var body: some View {
    Form {
      if let reason {
        Section("Restriction Reason") { Text(reason) }
      }
      TextField("Why should this decision be reconsidered?", text: $context, axis: .vertical).lineLimit(4...8)
      if let error { Text(error).foregroundStyle(.red) }
    }
    .navigationTitle("Appeal")
    .toolbar {
      ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
      ToolbarItem(placement: .confirmationAction) {
        Button("Submit") { Task { await submit() } }
          .disabled(submitting || context.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || context.count > 500)
      }
    }
    .disabled(submitting).interactiveDismissDisabled(submitting)
    .onChange(of: keys.selectedKey) { _, _ in dismiss() }
  }

  private func submit() async {
    guard let key = await keys.authorizedPrivateKey(for: .moderation) else { return }
    let identity = keys.selectedPublicKeyHex
    submitting = true
    defer { submitting = false }
    do {
      let body = try JSONEncoder().encode(["reportID": reportID, "context": context])
      let _: ModerationAcknowledgement = try await moderation.client.request(
        "appeals", privateKey: key, method: "POST", body: body
      )
      guard keys.selectedPublicKeyHex == identity else { return }
      await moderation.refreshAccountStatus(publicKey: identity, privateKey: key, force: true)
      await reload()
      dismiss()
    } catch { self.error = error.localizedDescription }
  }
}

struct ModerationRestrictionNotice: View {
  let notice: ModerationAccountNotice
  let onOpen: () -> Void
  let onDismiss: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .top) {
        Label(notice.title, systemImage: "exclamationmark.shield")
          .font(.headline)
          .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 8)
        Button(action: onDismiss) { Image(systemName: "xmark") }
          .buttonStyle(.borderless)
          .accessibilityLabel("Dismiss restriction notice")
          .help("Dismiss restriction notice")
      }
      Text(notice.restriction.reason).font(.subheadline).lineLimit(3)
      Text("This restriction applies only to a social media, not to your Nostr identity.")
        .font(.caption).foregroundStyle(.secondary)
      Button(notice.hasOpenAppeal ? "View Appeal" : "Appeal", systemImage: "text.bubble", action: onOpen)
        .buttonStyle(.inlineAction)
    }
    .padding()
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(.regularMaterial)
  }
}

struct ModerationReportView: View {
  @EnvironmentObject private var keys: KeyManager
  @EnvironmentObject private var moderation: ModerationStore
  @EnvironmentObject private var safety: ContentSafetyStore
  @EnvironmentObject private var nostrData: NostrData
  let target: ModerationReportTarget
  var threadTarget: ThreadTarget? = nil
  @State private var reason = NIP56.ReportType.spam
  @State private var context = ""
  @State private var submitting = false
  @State private var received = false
  @State private var error: String?
  @State private var evidence: Event?
  @State private var evidenceRequest: ThreadRequest?

  var body: some View {
    Form {
      if received {
        Label("Report Received", systemImage: "checkmark.circle")
      } else {
        Picker("Reason", selection: $reason) {
          ForEach(NIP56.ReportType.allCases) { Text($0.title).tag($0) }
        }
        TextField("Additional context", text: $context, axis: .vertical).lineLimit(3...6)
        if let error { Text(error).foregroundStyle(.red) }
        Button("Submit Report", systemImage: "exclamationmark.bubble") { Task { await submit() } }
          .disabled(submitting || context.count > 500 || keys.selectedPrivateKeyHex == nil)
      }
      if let url = AppSafetyContact.reportURL(target: target) {
        Link("Contact Safety Support", destination: url)
      }
    }
    .navigationTitle("Report to a")
    .task(id: keys.selectedKey) { received = false; error = nil }
    .onAppear { loadEvidence() }
    .onDisappear { evidenceRequest?.cancel() }
  }

  private func loadEvidence() {
    guard let threadTarget else { return }
    let repository = NostrThreadRepository(
      nostrData: nostrData,
      allowsExternalRelayReads: !keys.requiresAuthenticationForExternalRelayReads
    )
    if let raw = repository.cachedFocusedItem(for: threadTarget)?.rawEventJSON {
      evidence = try? JSONDecoder().decode(Event.self, from: Data(raw.utf8))
    }
    guard evidence == nil else { return }
    evidenceRequest = repository.fetchFocusedItem(for: threadTarget) { result in
      Task { @MainActor in
        if case .success(let item) = result, let raw = item?.rawEventJSON {
          evidence = try? JSONDecoder().decode(Event.self, from: Data(raw.utf8))
        }
      }
    }
  }

  private func submit() async {
    let identity = keys.selectedKey
    guard let key = await keys.authorizedPrivateKey(for: .publicReport) else { return }
    submitting = true
    defer { submitting = false }
    do {
      let draft = NIP56.report(target: target, type: reason, note: context)
      let event = try NostrEventFactory.signedEvent(
        privateKeyHex: key, kind: draft.kind, tags: draft.tags, content: draft.content,
        createdAt: Timestamp(date: Date())
      )
      struct Submission: Encodable { let report: Event; let evidence: Event?; let relayHints: [String] }
      let body = try JSONEncoder().encode(Submission(
        report: event, evidence: evidence,
        relayHints: Array((threadTarget?.focused.relayHints ?? []).filter { $0.hasPrefix("wss://") }.prefix(8))
      ))
      let _: ModerationAcknowledgement = try await moderation.client.request("reports", privateKey: key, method: "POST", body: body)
      guard keys.selectedKey == identity else { return }
      switch target {
      case .event(let id, _): safety.hideEvent(id)
      case .profile(let publicKey): safety.block(publicKey)
      }
      received = true
    } catch { if keys.selectedKey == identity { self.error = error.localizedDescription } }
  }
}
