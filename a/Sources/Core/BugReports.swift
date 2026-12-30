import Foundation

enum BugReportStatus: String, CaseIterable, Identifiable {
  case open, resolved

  var id: Self { self }
  var title: String {
    switch self {
    case .open: "Open"
    case .resolved: "Resolved"
    }
  }
}

struct BugReportSubmission: Encodable, Equatable {
  let id: String
  let description: String
  let appVersion: String
  let appBuild: String
  let postId: String?

  static let descriptionLimit = 1500

  static func failureMessage(for error: Error) -> String {
    switch error {
    case ModerationClientError.notConfigured,
      ModerationClientError.server(404, _), ModerationClientError.server(405, _),
      ModerationClientError.server(500...599, _):
      return "Bug reporting is currently unavailable. Please try again later."
    case URLError.notConnectedToInternet, URLError.networkConnectionLost:
      return "Couldn’t send your bug report. Check your connection and try again."
    default:
      return "Couldn’t send your bug report. Please try again."
    }
  }
}

struct BugReportReceipt: Decodable {
  let id: String
}

struct BugReportSummary: Decodable, Identifiable {
  let id: String
  let description: String
  let appVersion: String
  let appBuild: String
  let createdAt: Double
}

struct BugReportPage: Decodable {
  let reports: [BugReportSummary]
  let nextCursor: Int64?
}

struct BugReportDetail: Decodable {
  let id: String
  let reporterPubkey: String
  let description: String
  let appVersion: String
  let appBuild: String
  let postId: String?
  let createdAt: Double
  let resolvedAt: Double?
  let resolutionNote: String?
  let resolvedBuild: String?
  let notificationContent: String?
  let notifiedAt: Double?

  var pendingNotification: ModerationOfficialNotification? {
    guard let resolvedAt, let notificationContent, notifiedAt == nil else { return nil }
    return ModerationOfficialNotification(
      id: id, recipientPubkey: reporterPubkey, content: notificationContent, createdAt: resolvedAt
    )
  }
}

struct BugReportResolution: Encodable {
  let note: String?
  let build: String?
  let notification: String?

  static let noteLimit = 1000
  static let buildLimit = 32
  static let notificationLimit = 1500

  static func notificationText(reportID: String, note: String?, build: String?) -> String {
    var paragraphs = ["Your bug report has been resolved."]
    if let note { paragraphs.append(note) }
    if let build { paragraphs.append("Build \(build)") }
    paragraphs.append("Report \(reportID)")
    return paragraphs.joined(separator: "\n\n")
  }
}

extension ModerationClient {
  func submitBugReport(_ submission: BugReportSubmission, privateKey: String) async throws -> BugReportReceipt {
    try await request(
      "bug-reports", privateKey: privateKey, method: "POST", body: JSONEncoder().encode(submission)
    )
  }

  func resolveBugReport(
    _ id: String, resolution: BugReportResolution, privateKey: String
  ) async throws -> BugReportDetail {
    try await request(
      "admin/bug-reports/\(id)/resolve", privateKey: privateKey, method: "POST",
      body: JSONEncoder().encode(resolution)
    )
  }

  func deliverBugReportNotification(_ notification: ModerationOfficialNotification, privateKey: String) async throws {
    try await deliverOfficialNotification(
      notification, to: "admin/bug-reports/\(notification.id)/notification", privateKey: privateKey
    )
  }
}
