import SwiftUI

struct BugReportLink: View {
  @EnvironmentObject private var keys: KeyManager
  var postID: String? = nil

  var body: some View {
    if keys.canSignWithSelectedIdentity && ModerationConfiguration.current.isConfigured {
      NavigationLink(value: AppNavigation.Route.bugReport(postID: postID)) {
        Label("Report a Bug", systemImage: "ladybug")
      }
    }
  }
}

struct BugReportForm: View {
  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject private var keys: KeyManager
  @EnvironmentObject private var moderation: ModerationStore
  let postID: String?

  @State private var description = ""
  @State private var includesPost = true
  @State private var lastSubmission: BugReportSubmission?
  @State private var receipt: BugReportReceipt?
  @State private var isSubmitting = false
  @State private var error: String?

  private var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown" }
  private var build: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "Unknown" }
  private var trimmedDescription: String { description.trimmingCharacters(in: .whitespacesAndNewlines) }

  var body: some View {
    Form {
      if let receipt {
        Section {
          Label("Bug Report Received", systemImage: "checkmark.circle")
          Text(receipt.id).font(.caption.monospaced()).textSelection(.enabled)
          Button("Done") { dismiss() }
        }
      } else {
        Section("What happened?") {
          TextField("Describe the problem and how to reproduce it", text: $description, axis: .vertical)
            .lineLimit(4...8)
        }
        Section {
          LabeledContent("App Version", value: version)
          LabeledContent("Build", value: build)
          if postID != nil {
            Toggle("Include Post Reference", isOn: $includesPost)
          }
        } header: {
          Text("Included with Report")
        } footer: {
          Text("The app team can read this report and may reply to this account in Messages.")
        }
        Section {
          if let error { Text(error).foregroundStyle(.red) }
          Button("Send Bug Report", systemImage: "paperplane") { Task { await submit() } }
            .disabled(isSubmitting || !keys.canSignWithSelectedIdentity || trimmedDescription.isEmpty
              || trimmedDescription.utf16.count > BugReportSubmission.descriptionLimit)
          if isSubmitting { ProgressView() }
        }
      }
    }
    .navigationTitle("Report a Bug")
    .onChange(of: keys.selectedKey) { dismiss() }
  }

  private func submit() async {
    let identity = keys.selectedKey
    let postID = includesPost ? postID : nil
    let description = trimmedDescription
    guard !isSubmitting, !description.isEmpty, description.utf16.count <= BugReportSubmission.descriptionLimit else { return }
    isSubmitting = true
    error = nil
    defer { isSubmitting = false }
    guard let key = await keys.authorizedPrivateKey(for: .bugReport), keys.selectedKey == identity else { return }

    let submission: BugReportSubmission
    if let lastSubmission, lastSubmission.description == description, lastSubmission.postId == postID {
      submission = lastSubmission
    } else {
      submission = BugReportSubmission(
        id: UUID().uuidString.lowercased(), description: description,
        appVersion: version, appBuild: build, postId: postID
      )
      lastSubmission = submission
    }
    do {
      let result = try await moderation.client.submitBugReport(submission, privateKey: key)
      if keys.selectedKey == identity { receipt = result }
    } catch {
      if keys.selectedKey == identity { self.error = BugReportSubmission.failureMessage(for: error) }
    }
  }
}

struct BugReportsView: View {
  @State private var status = BugReportStatus.open
  @State private var before: Int64?

  private var path: String {
    "admin/bug-reports?status=\(status.rawValue)" + (before.map { "&before=\($0)" } ?? "")
  }

  var body: some View {
    BugReportOwnerAccess {
      queue
    }
    .navigationTitle("Bug Reports")
    .onChange(of: status) { before = nil }
  }

  private var queue: some View {
    ModerationResourceView<BugReportPage, _>(path: path) { page, _ in
      List {
        Picker("Status", selection: $status) {
          ForEach(BugReportStatus.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        if page.reports.isEmpty {
          Text(status == .open ? "No open bug reports" : "No resolved bug reports")
            .foregroundStyle(.secondary)
        }
        ForEach(page.reports) { report in
          NavigationLink(value: AppNavigation.Route.bugReportDetail(id: report.id)) {
            VStack(alignment: .leading, spacing: 4) {
              Text(report.description).lineLimit(2)
              Text("Build \(report.appBuild) · \(Date(timeIntervalSince1970: report.createdAt), style: .relative)")
                .font(.caption).foregroundStyle(.secondary)
            }
          }
        }
        if let next = page.nextCursor {
          Button("More Reports") { before = next }
        }
        if before != nil { Button("First Reports") { before = nil } }
      }
    }
  }
}

struct BugReportDetailView: View {
  @EnvironmentObject private var keys: KeyManager
  @EnvironmentObject private var moderation: ModerationStore
  let id: String

  @State private var note = ""
  @State private var build = ""
  @State private var notify = false
  @State private var editedNotification: String?
  @State private var isWorking = false
  @State private var error: String?

  private var resolutionNote: String? { optionalText(note) }
  private var resolvedBuild: String? { optionalText(build) }
  private var notification: String {
    editedNotification ?? BugReportResolution.notificationText(reportID: id, note: resolutionNote, build: resolvedBuild)
  }

  var body: some View {
    BugReportOwnerAccess {
      ModerationResourceView<BugReportDetail, _>(path: "admin/bug-reports/\(id)") { report, reload in
        Form {
          Section("Report") {
            Text(report.description).textSelection(.enabled)
            LabeledContent("App Version", value: report.appVersion)
            LabeledContent("Build", value: report.appBuild)
            LabeledContent("Received") {
              Text(Date(timeIntervalSince1970: report.createdAt), format: .dateTime)
            }
            if let postID = report.postId {
              NavigationLink(value: AppNavigation.Route.event(reference: NostrEventReference(id: postID))) {
                Label("Open Referenced Post", systemImage: "arrow.up.right.square")
              }
            }
          }
          if let error { Text(error).foregroundStyle(.red) }
          if let resolvedAt = report.resolvedAt {
            resolutionSummary(report, resolvedAt: resolvedAt, reload: reload)
          } else {
            resolutionForm(report, reload: reload)
          }
          if isWorking { ProgressView() }
        }
      }
    }
    .navigationTitle("Bug Report")
  }

  @ViewBuilder
  private func resolutionForm(_ report: BugReportDetail, reload: @escaping () async -> Void) -> some View {
    let canNotify = report.reporterPubkey != keys.selectedPublicKeyHex
    Section("Resolution") {
      TextField("Resolution note", text: $note, axis: .vertical).lineLimit(2...5)
      TextField("Build with the fix", text: $build)
      if canNotify { Toggle("Notify Reporter", isOn: $notify) }
    }
    if canNotify && notify {
      Section("Message Preview") {
        TextField("Message", text: Binding(get: { notification }, set: { editedNotification = $0 }), axis: .vertical)
          .lineLimit(4...8)
      }
    }
    Section {
      Button(canNotify && notify ? "Resolve and Send" : "Mark Resolved") {
        Task { await resolve(notifying: canNotify && notify, reload: reload) }
      }
      .disabled(isWorking || (resolutionNote?.utf16.count ?? 0) > BugReportResolution.noteLimit
        || (resolvedBuild?.utf16.count ?? 0) > BugReportResolution.buildLimit
        || (canNotify && notify && (optionalText(notification) == nil
          || notification.utf16.count > BugReportResolution.notificationLimit)))
    }
  }

  @ViewBuilder
  private func resolutionSummary(_ report: BugReportDetail, resolvedAt: Double, reload: @escaping () async -> Void) -> some View {
    Section("Resolution") {
      LabeledContent("Resolved") { Text(Date(timeIntervalSince1970: resolvedAt), format: .dateTime) }
      if let note = report.resolutionNote { Text(note).textSelection(.enabled) }
      if let build = report.resolvedBuild { LabeledContent("Fixed in Build", value: build) }
    }
    if let message = report.notificationContent {
      Section("Reporter Message") {
        Text(message).textSelection(.enabled)
        if let pending = report.pendingNotification {
          Button("Sign & Send", systemImage: "paperplane") { Task { await send(pending, reload: reload) } }
            .disabled(isWorking)
        } else {
          Label("Delivered", systemImage: "checkmark.circle")
        }
      }
    }
  }

  private func resolve(notifying: Bool, reload: () async -> Void) async {
    let resolution = BugReportResolution(
      note: resolutionNote, build: resolvedBuild, notification: notifying ? optionalText(notification) : nil
    )
    await perform(reload: reload) { key, identity in
      let report = try await moderation.client.resolveBugReport(id, resolution: resolution, privateKey: key)
      if let notification = report.pendingNotification, keys.selectedKey == identity {
        try await moderation.client.deliverBugReportNotification(notification, privateKey: key)
      }
    }
  }

  private func send(_ notification: ModerationOfficialNotification, reload: () async -> Void) async {
    await perform(reload: reload) { key, _ in
      try await moderation.client.deliverBugReportNotification(notification, privateKey: key)
    }
  }

  private func perform(reload: () async -> Void, operation: (String, String) async throws -> Void) async {
    guard !isWorking else { return }
    let identity = keys.selectedKey
    isWorking = true
    error = nil
    defer { isWorking = false }
    guard let key = await keys.authorizedPrivateKey(for: .moderation), keys.selectedKey == identity else { return }
    do {
      try await operation(key, identity)
    } catch {
      if keys.selectedKey == identity { self.error = error.localizedDescription }
    }
    if keys.selectedKey == identity { await reload() }
  }

  private func optionalText(_ value: String) -> String? {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }
}

private struct BugReportOwnerAccess<Content: View>: View {
  @EnvironmentObject private var keys: KeyManager
  @EnvironmentObject private var moderation: ModerationStore
  @ViewBuilder let content: () -> Content

  var body: some View {
    if keys.canSignWithSelectedIdentity,
      keys.selectedPublicKeyHex == moderation.client.configuration.ownerPublicKey {
      content()
    } else {
      ContentUnavailableView("Bug Reports Unavailable", systemImage: "ladybug")
    }
  }
}
