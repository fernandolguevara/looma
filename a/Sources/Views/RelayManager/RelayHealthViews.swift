// a

import Kingfisher
import SwiftUI
import UIKit

extension RelayHealthStatus {
  var color: Color {
    switch self {
    case .working: return .green
    case .slow, .accessDenied: return .orange
    case .writeOnly: return .blue
    case .notResponding: return .red
    }
  }
}

/// A saved relay in the Relay Manager list: its icon, address, latency,
/// checks of the last seven days and what the last one found.
struct RelayHealthRow: View {
  let address: String
  /// False for a relay saved without connecting, which is never checked.
  let isActive: Bool
  let roles: String
  @ObservedObject private var health = RelayHealthStore.shared
  private var metadata: RelayMetadataSnapshot? {
    RelayMetadataStore.shared.snapshot(for: address)
  }

  var body: some View {
    HStack(spacing: 12) {
      RelayIconView(iconURL: metadata?.document?.iconURL, size: 32)

      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 8) {
          Text(address)
            .lineLimit(1)
          Spacer(minLength: 8)
          if isActive {
            RelayCheckCounts(counts: health.log.counts(address, now: .now))
          }
        }

        HStack(spacing: 6) {
          if isActive {
            if health.isChecking(address) {
              ProgressView()
                .controlSize(.mini)
            } else if let status = health.log.relay(address)?.lastCheck?.status {
              Circle()
                .fill(status.color)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
            }
          }
          Text(summary)
          if let ms = metadata?.latencyMilliseconds {
            Text("· \(ms) ms")
              .monospacedDigit()
          }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
      }
    }
    .accessibilityElement(children: .combine)
    .task(id: address) {
      RelayMetadataStore.shared.loadIfNeeded(addresses: [address])
    }
  }

  private var summary: String {
    guard isActive else { return "Saved, not connected" }
    let state =
      health.isChecking(address)
      ? "Checking…" : health.log.relay(address)?.lastCheck?.status.title ?? "Not checked"
    return roles.isEmpty ? state : "\(state) · \(roles)"
  }
}

/// A relay's NIP-11 icon when available, or a clean system antenna symbol.
struct RelayIconView: View {
  let iconURL: URL?
  var size: CGFloat = 32

  var body: some View {
    let cornerRadius = size * 0.28
    Group {
      if let iconURL {
        KFImage(iconURL)
          .placeholder { fallback }
          .onFailureImage(nil)
          .resizable()
          .scaledToFill()
      } else {
        fallback
      }
    }
    .frame(width: size, height: size)
    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
  }

  private var fallback: some View {
    Image(systemName: "antenna.radiowaves.left.and.right")
      .font(.system(size: size * 0.44, weight: .medium))
      .foregroundStyle(.secondary)
      .frame(width: size, height: size)
  }
}

struct RelayCheckCounts: View {
  let counts: RelayDayCount

  var body: some View {
    HStack(spacing: 8) {
      Label("\(counts.successes)", systemImage: "checkmark")
        .foregroundStyle(.secondary)
      Label("\(counts.failures)", systemImage: "xmark")
        .foregroundStyle(counts.failures > 0 ? Color.red : Color.secondary)
    }
    .labelStyle(CompactCountLabelStyle())
    .font(.caption.monospacedDigit())
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(
      "\(counts.successes) successful and \(counts.failures) failed checks in the last seven days")
  }
}

private struct CompactCountLabelStyle: LabelStyle {
  func makeBody(configuration: Configuration) -> some View {
    HStack(spacing: 2) {
      configuration.icon
      configuration.title
    }
  }
}

/// The health sections of one connected relay's detail.
struct RelayHealthSections: View {
  let target: RelayHealthStore.Target
  @ObservedObject private var health = RelayHealthStore.shared
  @State private var recheck = 0

  private struct CheckRequest: Equatable {
    let target: RelayHealthStore.Target
    let attempt: Int
  }

  var body: some View {
    let relay = health.log.relay(target.address)

    Section {
      LabeledContent("Status") {
        if health.isChecking(target.address) {
          ProgressView()
        } else if let status = relay?.lastCheck?.status {
          Text(status.title)
            .foregroundStyle(status.color)
        } else {
          Text("Not checked")
        }
      }
      if let check = relay?.lastCheck {
        if check.status == .working || check.status == .slow {
          LabeledContent(
            "Response Time",
            value: "\(check.seconds.formatted(.number.precision(.fractionLength(1)))) s")
        }
        LabeledContent("Last Checked") {
          Text(check.date, format: .relative(presentation: .named))
        }
      }
      LabeledContent("Publishing") {
        if let publication = relay?.lastPublication {
          Text(publication.accepted ? "Accepted" : "Rejected")
          Text(publication.date, format: .relative(presentation: .named))
        } else {
          Text("Not confirmed yet")
        }
      }
      LabeledContent("Checks, Last 7 Days") {
        RelayCheckCounts(counts: health.log.counts(target.address, now: .now))
      }
      Button("Check Again", systemImage: "arrow.clockwise") {
        recheck += 1
      }
      .disabled(health.isChecking(target.address))
    } header: {
      Text("Health")
    }
    .task(id: CheckRequest(target: target, attempt: recheck)) {
      await health.check([target], force: recheck > 0)
    }

    Section {
      let failures = health.log.failures(for: target.address)
      if failures.isEmpty {
        Text("No failures in the last 7 days.")
          .foregroundStyle(.secondary)
      } else {
        ForEach(failures) { failure in
          RelayFailureRow(failure: failure, showsRelay: false)
        }
      }
    } header: {
      Text("Recent Failures")
    }
  }
}

struct RelayFailureRow: View {
  let failure: RelayFailure
  let showsRelay: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 3) {
      if showsRelay {
        Text(failure.relay)
          .lineLimit(1)
      }
      Text("\(failure.operation.rawValue): \(failure.reason)")
        .font(showsRelay ? .subheadline : .body)
      HStack(spacing: 4) {
        Text(failure.date, format: .dateTime.day().month().hour().minute())
        if failure.count > 1 {
          Text("· \(failure.count) times")
        }
      }
      .font(.caption)
      .foregroundStyle(.secondary)
    }
    .accessibilityElement(children: .combine)
  }
}

/// A notice above the app, shown only when failing relays leave fewer than two
/// to post to. It can swap one for an official recommendation that answers.
struct RelayRiskNotice: View {
  @ObservedObject var storedRelays: StoredRelays
  /// False while the network is off or missing: nothing is the relays' fault.
  let isOnline: Bool
  let onReview: () -> Void

  @EnvironmentObject private var keyManager: KeyManager
  @ObservedObject private var health = RelayHealthStore.shared
  @AppStorage("relayHealth.dismissedRisk") private var dismissedRisk = ""
  @State private var replacement: OfficialRecommendedRelay?
  @State private var isConfirming = false
  @State private var proposal: Replacement?
  @State private var isReplacing = false

  private struct Replacement {
    let owner: String
    let old: String
    let new: String
  }

  private struct RecommendationScope: Equatable {
    let signature: String
    let isVisible: Bool
    let allowsExternalRelayReads: Bool
    let configuredRelays: [String]
  }

  private var failing: [String] {
    health.log.relaysPuttingPostsAtRisk(
      writeRelays: storedRelays.writeRelayAddresses, now: .now)
  }

  private var signature: String {
    guard let owner = keyManager.selectedPublicKeyHex, !failing.isEmpty else { return "" }
    return "\(owner)|\(failing.sorted().joined(separator: ","))"
  }

  private var isVisible: Bool {
    isOnline && !signature.isEmpty && signature != dismissedRisk
  }

  private var recommendationScope: RecommendationScope {
    RecommendationScope(
      signature: signature,
      isVisible: isVisible,
      allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads,
      configuredRelays: storedRelays.activeRelayAddresses
    )
  }

  var body: some View {
    VStack(spacing: 0) {
      if isVisible { notice }
    }
    .task(id: health.publicationProblems) {
      guard isOnline, health.publicationProblems > 0 else { return }
      await health.check(targets(storedRelays.writeRelayAddresses))
    }
    .task(id: recommendationScope) {
      let scope = recommendationScope
      replacement = nil
      guard !failing.isEmpty else {
        // A later failure of the same relays is news again.
        if !storedRelays.writeRelayAddresses.isEmpty { dismissedRisk = "" }
        return
      }
      guard scope.isVisible else { return }
      // What put them on the list may be old; a relay that recovered leaves it.
      await health.check(targets(failing))
      guard !Task.isCancelled else { return }
      let found = await workingRecommendation(scope: scope)
      if !Task.isCancelled, recommendationScope == scope { replacement = found }
    }
  }

  private var notice: some View {
    let hasNone = failing.count == storedRelays.writeRelayAddresses.count
    return VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .top) {
        Label(
          "Your posts may not reach others", systemImage: "antenna.radiowaves.left.and.right.slash"
        )
        .font(.headline)
        .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 8)
        Button {
          dismissedRisk = signature
        } label: {
          Image(systemName: "xmark")
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Dismiss relay notice")
      }
      Text(
        hasNone
          ? "None of the relays you post to are working."
          : "Only one of the relays you post to is working."
      )
      .font(.subheadline)
      HStack(spacing: 16) {
        if let replacement, let owner = keyManager.selectedPublicKeyHex,
          let old = failing.first {
          Button("Replace With Recommended", systemImage: "arrow.triangle.2.circlepath") {
            proposal = Replacement(owner: owner, old: old, new: replacement.address)
            isConfirming = true
          }
          .buttonStyle(.inlineAction)
          .disabled(isReplacing)
        }
        Button("Review Relays", systemImage: "list.bullet", action: onReview)
          .buttonStyle(.inlineAction)
      }
    }
    .padding()
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(.regularMaterial)
    .confirmationDialog(
      "Replace Relay?", isPresented: $isConfirming, titleVisibility: .visible, presenting: proposal
    ) { proposal in
      Button("Replace") {
        Task { await replace(proposal) }
      }
    } message: { proposal in
      Text("Posts will go to \(proposal.new) instead of \(proposal.old) on this device. To tell others, use Publish Relay Lists in Relays.")
    }
  }

  private func item(_ address: String) -> RelayItem? {
    storedRelays.relayItems.first {
      RelayHealthLog.key($0.address) == RelayHealthLog.key(address)
    }
  }

  private func targets(_ addresses: [String]) -> [RelayHealthStore.Target] {
    addresses.map {
      RelayHealthStore.Target(
        address: $0,
        authPrivateKeyHex: item($0)?.isDmInbox == true ? keyManager.selectedPrivateKeyHex : nil)
    }
  }

  /// The first recommendation for posts, not already in use, that answers now.
  private func workingRecommendation(scope: RecommendationScope) async -> OfficialRecommendedRelay? {
    let inUse = Set(storedRelays.writeRelayAddresses.map(RelayHealthLog.key))
    let configured = Set(scope.configuredRelays.map(RelayHealthLog.key))
    for candidate in await OfficialRecommendedRelayPolicy.fetchCurrentRecommendations()
    where candidate.posts && !inUse.contains(RelayHealthLog.key(candidate.address)) {
      guard !Task.isCancelled else { return nil }
      guard scope.allowsExternalRelayReads || configured.contains(RelayHealthLog.key(candidate.address))
      else { continue }
      await health.check(targets([candidate.address]))
      guard !Task.isCancelled else { return nil }
      let status = health.log.relay(candidate.address)?.lastCheck?.status
      if status == .working || status == .slow,
        !health.log.isFailingToPublish(candidate.address, now: .now)
      {
        return candidate
      }
    }
    return nil
  }

  @MainActor
  private func replace(_ proposal: Replacement) async {
    guard !isReplacing, canApply(proposal) else { return }
    isReplacing = true
    defer { isReplacing = false }
    guard await keyManager.authorizedPrivateKey(for: .relayChanges) != nil, canApply(proposal) else {
      return
    }
    guard storedRelays.replaceWriteRelay(proposal.old, with: proposal.new) else {
      EfimerousManager.shared.showMessage("Relay could not be replaced")
      return
    }
    if let old = item(proposal.old), !storedRelays.isActive(old) {
      NostrData.shared.disconnectRelay(urlString: old.address)
    }
    NostrData.shared.bootstrapConfiguredRelays()
    EfimerousManager.shared.showMessage("Relay replaced")
  }

  private func canApply(_ proposal: Replacement) -> Bool {
    keyManager.selectedPublicKeyHex == proposal.owner
      && storedRelays.activeOwnerPublicKey == proposal.owner
      && isVisible && failing.contains(proposal.old)
      && replacement?.address == proposal.new
  }
}

/// Settings → Diagnostics: the same failures for every relay.
struct DiagnosticsView: View {
  @ObservedObject private var health = RelayHealthStore.shared

  var body: some View {
    List {
      Section {
        ForEach(health.log.failures) { failure in
          RelayFailureRow(failure: failure, showsRelay: true)
        }
      } header: {
        if !health.log.failures.isEmpty { Text("Relay Failures") }
      } footer: {
        if !health.log.failures.isEmpty {
          Text("Kept on this device for 7 days, up to 200 entries. Nothing is sent anywhere.")
        }
      }
    }
    .overlay {
      if health.log.failures.isEmpty {
        PlaceholderStatusView(message: Text("No relay failures in the last 7 days."))
      }
    }
    .navigationTitle("Diagnostics")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItemGroup(placement: .topBarTrailing) {
        Group {
          Button("Copy", systemImage: "doc.on.doc") {
            UIPasteboard.general.string = report
            EfimerousManager.shared.showMessage("Copied")
          }
          Button("Clear", systemImage: "trash", role: .destructive) {
            health.clearFailures()
          }
        }
        .disabled(health.log.failures.isEmpty)
      }
    }
  }

  private var report: String {
    health.log.failures.map {
      "\($0.date.formatted(.iso8601)) \($0.relay) \($0.operation.rawValue): \($0.reason) (×\($0.count))"
    }
    .joined(separator: "\n")
  }
}
