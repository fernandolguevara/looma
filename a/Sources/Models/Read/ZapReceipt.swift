// a

import Foundation
import NostrKit
import SwiftData

struct ValidatedZapReceipt: Hashable, Sendable {
  let eventID: String
  let targetEventID: String?
  let targetPublicKey: String
  let senderPublicKey: String
  let providerPublicKey: String
  let amountMillisatoshis: Int64
  let comment: String
  let isAnonymous: Bool
  let createdAt: Date
  /// The `a` tag of a zap on an addressable event, such as an article or a
  /// live stream, which may name no event id.
  var targetAddress: String? = nil
}

extension ValidatedZapReceipt {
  init(storedReceipt: RZapReceipt) {
    eventID = storedReceipt.eventId
    targetEventID = storedReceipt.targetEventId.isEmpty ? nil : storedReceipt.targetEventId
    targetPublicKey = storedReceipt.targetPublicKey
    senderPublicKey = storedReceipt.senderPublicKey
    providerPublicKey = storedReceipt.providerPublicKey
    amountMillisatoshis = storedReceipt.amountMillisatoshis
    comment = storedReceipt.comment
    isAnonymous = storedReceipt.isAnonymous
    createdAt = storedReceipt.createdAt
    targetAddress = storedReceipt.targetAddress.isEmpty ? nil : storedReceipt.targetAddress
  }
}

enum ZapReceiptValidationOutcome: Sendable {
  case accepted(ValidatedZapReceipt)
  case deferred
  case rejected
}

@Model
final class RZapReceipt {
  @Attribute(.unique) var eventId: String
  var targetEventId: String
  var targetPublicKey: String
  var senderPublicKey: String
  var providerPublicKey: String
  var amountMillisatoshis: Int64
  var comment: String
  var isAnonymous: Bool
  var createdAt: Date
  var targetAddress: String = ""

  init(_ receipt: ValidatedZapReceipt) {
    eventId = receipt.eventID
    targetEventId = receipt.targetEventID ?? ""
    targetPublicKey = receipt.targetPublicKey
    senderPublicKey = receipt.senderPublicKey
    providerPublicKey = receipt.providerPublicKey
    amountMillisatoshis = receipt.amountMillisatoshis
    comment = receipt.comment
    isAnonymous = receipt.isAnonymous
    createdAt = receipt.createdAt
    targetAddress = receipt.targetAddress ?? ""
  }
}

extension RZapReceipt {
  /// The stored receipts Activity picks from, newest first: the ones paid to
  /// `publicKey`, plus the newest of any recipient, which can include a zap on
  /// one of the key's notes that was split with someone else. The key's own
  /// receipts are read apart so zaps on other people's posts cannot fill the
  /// limit and hide them.
  static func activityCandidates(
    for publicKey: String,
    through cutoff: Date,
    limit: Int,
    in context: ModelContext
  ) -> [RZapReceipt] {
    var received = FetchDescriptor<RZapReceipt>(
      predicate: #Predicate { $0.targetPublicKey == publicKey && $0.createdAt <= cutoff },
      sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
    )
    received.fetchLimit = limit
    var recent = FetchDescriptor<RZapReceipt>(
      predicate: #Predicate { $0.createdAt <= cutoff },
      sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
    )
    recent.fetchLimit = limit

    var seenIDs = Set<String>()
    return (((try? context.fetch(received)) ?? []) + ((try? context.fetch(recent)) ?? []))
      .filter { seenIDs.insert($0.eventId).inserted }
      .sorted { $0.createdAt > $1.createdAt }
  }
}

/// One row in the zap preview and the zappers sheet. Anonymous receipts are
/// folded into a single bucket so they cannot be linked to a person.
struct ZapSenderTotals: Hashable {
  let publicKey: String
  let isAnonymous: Bool
  let zapCount: Int
  let amountMillisatoshis: Int64

  var amountSatoshis: Int {
    Int(min(max(0, amountMillisatoshis / 1_000), Int64(Int.max)))
  }
}

enum ZapSenderAggregation {
  static let previewLimit = 40

  static func grouped(
    senderPublicKeys: [String],
    amountsMillisatoshis: [Int64],
    anonymousFlags: [Bool],
    limit: Int = previewLimit
  ) -> [ZapSenderTotals] {
    precondition(senderPublicKeys.count == amountsMillisatoshis.count)
    precondition(senderPublicKeys.count == anonymousFlags.count)

    var order: [String] = []
    var buckets: [String: ZapSenderTotals] = [:]
    buckets.reserveCapacity(min(senderPublicKeys.count, limit))

    for index in senderPublicKeys.indices {
      let isAnonymous = anonymousFlags[index]
      let publicKey = isAnonymous ? "" : senderPublicKeys[index].lowercased()
      let bucketKey = isAnonymous ? "anonymous" : publicKey
      if var existing = buckets[bucketKey] {
        existing = ZapSenderTotals(
          publicKey: existing.publicKey,
          isAnonymous: existing.isAnonymous,
          zapCount: existing.zapCount + 1,
          amountMillisatoshis: saturatingAdd(
            existing.amountMillisatoshis,
            amountsMillisatoshis[index]
          )
        )
        buckets[bucketKey] = existing
      } else {
        order.append(bucketKey)
        buckets[bucketKey] = ZapSenderTotals(
          publicKey: publicKey,
          isAnonymous: isAnonymous,
          zapCount: 1,
          amountMillisatoshis: max(0, amountsMillisatoshis[index])
        )
      }
    }

    return order.compactMap { buckets[$0] }
      .sorted { lhs, rhs in
        if lhs.amountMillisatoshis != rhs.amountMillisatoshis {
          return lhs.amountMillisatoshis > rhs.amountMillisatoshis
        }
        if lhs.zapCount != rhs.zapCount {
          return lhs.zapCount > rhs.zapCount
        }
        return lhs.publicKey < rhs.publicKey
      }
      .prefix(limit)
      .map { $0 }
  }

  static func grouped(receipts: [RZapReceipt], limit: Int = previewLimit) -> [ZapSenderTotals] {
    grouped(
      senderPublicKeys: receipts.map(\.senderPublicKey),
      amountsMillisatoshis: receipts.map(\.amountMillisatoshis),
      anonymousFlags: receipts.map(\.isAnonymous),
      limit: limit
    )
  }

  private static func saturatingAdd(_ lhs: Int64, _ rhs: Int64) -> Int64 {
    let sum = lhs.addingReportingOverflow(max(0, rhs))
    return sum.overflow ? Int64.max : sum.partialValue
  }
}

enum Bolt11Amount {
  private static let networkPrefixes = ["lnbcrt", "lnbc", "lntb"]

  static func millisatoshis(from invoice: String) -> Int64? {
    guard let prefix = try? Bech32Codec.humanReadablePart(of: invoice) else { return nil }
    guard let networkPrefix = networkPrefixes.first(where: prefix.hasPrefix) else {
      return nil
    }

    let encodedAmount = String(prefix.dropFirst(networkPrefix.count))
    guard !encodedAmount.isEmpty else { return nil }

    let unit = encodedAmount.last.flatMap { character in
      "munp".contains(character) ? character : nil
    }
    let digits = unit == nil ? encodedAmount : String(encodedAmount.dropLast())
    guard let amount = Int64(digits), amount > 0 else { return nil }

    switch unit {
    case "m": return multiplied(amount, by: 100_000_000)
    case "u": return multiplied(amount, by: 100_000)
    case "n": return multiplied(amount, by: 100)
    case "p":
      guard amount.isMultiple(of: 10) else { return nil }
      return amount / 10
    case nil: return multiplied(amount, by: 100_000_000_000)
    default: return nil
    }
  }

  private static func multiplied(_ value: Int64, by multiplier: Int64) -> Int64? {
    let result = value.multipliedReportingOverflow(by: multiplier)
    return result.overflow ? nil : result.partialValue
  }
}

enum LightningAddress {
  static func endpointURL(lud16: String, lud06: String) -> URL? {
    if let addressURL = lud16Endpoint(lud16) {
      return addressURL
    }
    return lud06Endpoint(lud06)
  }

  private static func lud16Endpoint(_ value: String) -> URL? {
    let address = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let components = address.split(separator: "@", omittingEmptySubsequences: false)
    guard components.count == 2 else { return nil }

    let localPart = String(components[0])
    let domain = String(components[1])
    guard !localPart.isEmpty,
      !domain.isEmpty,
      !localPart.contains("/"),
      !domain.contains("/")
    else {
      return nil
    }

    var urlComponents = URLComponents()
    urlComponents.scheme = "https"
    urlComponents.host = domain
    urlComponents.path = "/.well-known/lnurlp/\(localPart)"
    guard let url = urlComponents.url, isAllowedEndpointURL(url) else { return nil }
    return url
  }

  private static func lud06Endpoint(_ value: String) -> URL? {
    let encoded = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !encoded.isEmpty,
      let decoded = try? Bech32Codec.decode(encoded),
      decoded.humanReadablePart == "lnurl",
      let rawURL = String(data: decoded.data, encoding: .utf8),
      let url = URL(string: rawURL),
      isAllowedEndpointURL(url)
    else {
      return nil
    }
    return url
  }

  static func isAllowedEndpointURL(_ url: URL) -> Bool {
    guard url.scheme?.lowercased() == "https",
      url.user == nil,
      url.password == nil,
      let rawHost = url.host?.lowercased()
    else {
      return false
    }

    let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "."))
    guard host.contains("."),
      host != "localhost",
      !host.hasSuffix(".localhost"),
      !host.hasSuffix(".local"),
      !host.hasSuffix(".internal"),
      !host.hasSuffix(".lan")
    else {
      return false
    }

    let labels = host.split(separator: ".", omittingEmptySubsequences: false)
    guard labels.allSatisfy({ !$0.isEmpty }) else { return false }
    return !labels.allSatisfy { label in
      !label.isEmpty && label.allSatisfy(\.isNumber)
    }
  }
}

private final class LNURLSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    guard let url = request.url, LightningAddress.isAllowedEndpointURL(url) else {
      completionHandler(nil)
      return
    }
    completionHandler(request)
  }
}

/// What a zap receipt says, read from a well-formed event. Nothing here is
/// proof of payment: that takes `ValidatedZapReceipt`.
struct ZapReceiptContents: Hashable, Sendable {
  let eventID: String
  let targetEventID: String?
  let targetPublicKey: String
  let senderPublicKey: String
  let amountMillisatoshis: Int64
  let comment: String
  let isAnonymous: Bool
  let createdAt: Date
  let targetAddress: String?
}

/// NIP-57 validation of a receipt, kept apart from reading it.
enum ZapVerification: Hashable, Sendable {
  case pending
  /// Signed by the recipient's Lightning provider.
  case verified
  /// The provider could not be determined, so nothing vouches for the amount.
  case unverified
  /// Malformed, or signed by someone other than the recipient's provider.
  case invalid

  init(_ outcome: ZapReceiptValidationOutcome) {
    switch outcome {
    case .accepted: self = .verified
    case .deferred: self = .unverified
    case .rejected: self = .invalid
    }
  }
}

/// A receipt named by a mention, quote or repost. It is display data only:
/// totals and Activity count stored `RZapReceipt` rows, never this.
struct ReferencedZap: Hashable, Sendable {
  let eventID: String
  let signerPublicKey: String
  let createdAt: Date
  let expiresAt: Date?
  /// Nil when the receipt cannot be read, which makes it invalid.
  let contents: ZapReceiptContents?
  var verification: ZapVerification
  /// The signed event, handed back to the validator.
  let encodedReceipt: Data

  init(receipt: Event, expiresAt: Date?) {
    eventID = receipt.id
    signerPublicKey = receipt.publicKey.lowercased()
    createdAt = Date(timeIntervalSince1970: Double(receipt.createdAt.timestamp))
    self.expiresAt = expiresAt
    contents = ZapReceiptParser.contents(of: receipt)
    verification = contents == nil ? .invalid : .pending
    encodedReceipt = (try? JSONEncoder().encode(receipt)) ?? Data()
  }
}

enum ZapReceiptParser {
  /// NIP-57 zap receipt.
  static let kind = 9735

  static func targetPublicKey(in receipt: Event) -> String? {
    guard receipt.kind == .custom(9735),
      (try? NostrEventFactory.validateEventSignature(receipt)) != nil,
      let request = zapRequest(in: receipt),
      request.kind == .custom(9734),
      (try? NostrEventFactory.validateEventSignature(request)) != nil,
      let targetPublicKey = tagValue("p", in: request)?.lowercased(),
      isPublicKey(targetPublicKey),
      tagValue("p", in: receipt)?.lowercased() == targetPublicKey
    else {
      return nil
    }
    return targetPublicKey
  }

  /// Everything that can be checked without knowing the recipient's provider.
  static func contents(of receipt: Event) -> ZapReceiptContents? {
    guard let targetPublicKey = targetPublicKey(in: receipt),
      let request = zapRequest(in: receipt),
      let bolt11 = tagValue("bolt11", in: receipt),
      let invoiceAmount = Bolt11Amount.millisatoshis(from: bolt11)
    else {
      return nil
    }

    let requestEventID = normalizedEventID(tagValue("e", in: request))
    let receiptEventID = normalizedEventID(tagValue("e", in: receipt))
    guard requestEventID == receiptEventID else { return nil }

    if let requestedAmount = tagValue("amount", in: request) {
      guard Int64(requestedAmount) == invoiceAmount else { return nil }
    }

    let isAnonymous = request.tags.contains { $0.id == "anon" }
    let comment =
      isAnonymous
      ? ""
      : String(request.content.trimmingCharacters(in: .whitespacesAndNewlines).prefix(280))

    return ZapReceiptContents(
      eventID: receipt.id,
      targetEventID: requestEventID,
      targetPublicKey: targetPublicKey,
      senderPublicKey: request.publicKey.lowercased(),
      amountMillisatoshis: invoiceAmount,
      comment: comment,
      isAnonymous: isAnonymous,
      createdAt: Date(timeIntervalSince1970: Double(receipt.createdAt.timestamp)),
      targetAddress: tagValue("a", in: request)
    )
  }

  static func validatedReceipt(
    from receipt: Event,
    authorizedProviderPublicKey: String
  ) -> ValidatedZapReceipt? {
    let providerPublicKey = authorizedProviderPublicKey.lowercased()
    guard receipt.publicKey.lowercased() == providerPublicKey,
      isPublicKey(providerPublicKey),
      let contents = contents(of: receipt)
    else {
      return nil
    }

    return ValidatedZapReceipt(
      eventID: contents.eventID,
      targetEventID: contents.targetEventID,
      targetPublicKey: contents.targetPublicKey,
      senderPublicKey: contents.senderPublicKey,
      providerPublicKey: providerPublicKey,
      amountMillisatoshis: contents.amountMillisatoshis,
      comment: contents.comment,
      isAnonymous: contents.isAnonymous,
      createdAt: contents.createdAt,
      targetAddress: contents.targetAddress
    )
  }

  private static func zapRequest(in receipt: Event) -> Event? {
    guard let description = tagValue("description", in: receipt),
      let data = description.data(using: .utf8)
    else {
      return nil
    }
    return try? JSONDecoder().decode(Event.self, from: data)
  }

  private static func tagValue(_ id: String, in event: Event) -> String? {
    event.tags.first(where: { $0.id == id })?.otherInformation.first
  }

  private static func normalizedEventID(_ value: String?) -> String? {
    guard let value else { return nil }
    let normalized = value.lowercased()
    guard normalized.count == 64, hex_decode(normalized)?.count == 32 else { return nil }
    return normalized
  }

  private static func isPublicKey(_ value: String) -> Bool {
    value.count == 64 && hex_decode(value)?.count == 32
  }
}

actor ZapReceiptValidator {
  private struct LNURLPayEndpoint: Decodable {
    let allowsNostr: Bool?
    let nostrPubkey: String?
  }

  private struct CachedProvider {
    let publicKey: String
    let expiresAt: Date
  }

  private let modelContainer: ModelContainer
  private let session: URLSession
  private let sessionDelegate: LNURLSessionDelegate
  private var providerCache: [URL: CachedProvider] = [:]
  /// A page of receipts paid to one person asks for one provider: they share
  /// a single request.
  private var providerLookups: [URL: Task<String?, Never>] = [:]
  private static let maxCachedProviders = 256

  init(modelContainer: ModelContainer) {
    self.modelContainer = modelContainer
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 8
    configuration.timeoutIntervalForResource = 12
    configuration.requestCachePolicy = .reloadRevalidatingCacheData
    let sessionDelegate = LNURLSessionDelegate()
    self.sessionDelegate = sessionDelegate
    session = URLSession(
      configuration: configuration,
      delegate: sessionDelegate,
      delegateQueue: nil
    )
  }

  func validate(encodedReceipt: Data) async -> ZapReceiptValidationOutcome {
    guard let receipt = try? JSONDecoder().decode(Event.self, from: encodedReceipt),
      let targetPublicKey = ZapReceiptParser.targetPublicKey(in: receipt)
    else {
      return .rejected
    }

    guard let endpointURL = lightningEndpointURL(for: targetPublicKey) else {
      return .deferred
    }

    guard let providerPublicKey = await providerPublicKey(for: endpointURL) else {
      return .deferred
    }

    guard
      let validated = ZapReceiptParser.validatedReceipt(
        from: receipt,
        authorizedProviderPublicKey: providerPublicKey
      )
    else {
      return .rejected
    }
    return .accepted(validated)
  }

  private func lightningEndpointURL(for publicKey: String) -> URL? {
    let context = ModelContext(modelContainer)
    let key = publicKey.lowercased()
    var descriptor = FetchDescriptor<RUserProfile>(
      predicate: #Predicate { $0.publicKey == key }
    )
    descriptor.fetchLimit = 1
    guard let profile = try? context.fetch(descriptor).first else { return nil }
    return LightningAddress.endpointURL(lud16: profile.lud16, lud06: profile.lud06)
  }

  private func providerPublicKey(for endpointURL: URL) async -> String? {
    if let cached = providerCache[endpointURL], cached.expiresAt > Date() {
      return cached.publicKey
    }
    if let lookup = providerLookups[endpointURL] { return await lookup.value }

    let lookup = Task { await fetchProviderPublicKey(from: endpointURL) }
    providerLookups[endpointURL] = lookup
    defer { providerLookups[endpointURL] = nil }
    return await lookup.value
  }

  private func fetchProviderPublicKey(from endpointURL: URL) async -> String? {
    do {
      let (data, response) = try await session.data(from: endpointURL)
      guard let httpResponse = response as? HTTPURLResponse,
        (200..<300).contains(httpResponse.statusCode),
        httpResponse.url.map(LightningAddress.isAllowedEndpointURL) == true,
        data.count <= 64 * 1_024,
        let endpoint = try? JSONDecoder().decode(LNURLPayEndpoint.self, from: data),
        endpoint.allowsNostr == true,
        let rawPublicKey = endpoint.nostrPubkey?.lowercased(),
        rawPublicKey.count == 64,
        hex_decode(rawPublicKey)?.count == 32
      else {
        return nil
      }

      pruneProviderCache()
      providerCache[endpointURL] = CachedProvider(
        publicKey: rawPublicKey,
        expiresAt: Date().addingTimeInterval(12 * 60 * 60)
      )
      return rawPublicKey
    } catch {
      return nil
    }
  }

  private func pruneProviderCache() {
    let now = Date()
    providerCache = providerCache.filter { $0.value.expiresAt > now }
    while providerCache.count >= Self.maxCachedProviders,
      let oldest = providerCache.min(by: { $0.value.expiresAt < $1.value.expiresAt })?.key
    {
      providerCache.removeValue(forKey: oldest)
    }
  }
}
