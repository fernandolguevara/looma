// a

import Foundation
import NostrKit

// Private app data that travels between a person's own devices: settings,
// read markers, a long job's progress. It is a NIP-78 app-data event (kind
// 30078), encrypted to the person with NIP-44, so it rides the same relays as
// everything else and nobody else can read it. Two devices can change it at
// the same time, so every document is a CRDT: merging is commutative,
// associative and idempotent, and devices converge whatever order they sync
// in.
//
// Ready to use, not wired yet: no document is published or read by the app
// today. See docs/implementation-plans/local-relay.md, stage 6.

// MARK: - Clock

/// A hybrid logical clock stamp: wall time in milliseconds, a counter for
/// events within the same millisecond, and the device that wrote it as the
/// final tie-break. Stamps order changes across devices even when their
/// clocks disagree a little, and two stamps are never equal across devices.
struct AppDataStamp: Codable, Hashable, Comparable, Sendable {
  let milliseconds: Int64
  let counter: Int
  let device: String

  static func < (lhs: Self, rhs: Self) -> Bool {
    (lhs.milliseconds, lhs.counter, lhs.device) < (rhs.milliseconds, rhs.counter, rhs.device)
  }
}

/// Issues stamps for one device. A new stamp is always later than every stamp
/// this device issued or observed, even if the wall clock moved back.
struct AppDataClock: Sendable {
  let device: String
  private(set) var latest: AppDataStamp?

  init(device: String, latest: AppDataStamp? = nil) {
    self.device = device
    self.latest = latest
  }

  mutating func tick(now: Date = Date()) -> AppDataStamp {
    let wall = Int64((now.timeIntervalSince1970 * 1_000).rounded(.down))
    let stamp: AppDataStamp
    if let latest, latest.milliseconds >= wall {
      stamp = AppDataStamp(milliseconds: latest.milliseconds, counter: latest.counter + 1, device: device)
    } else {
      stamp = AppDataStamp(milliseconds: wall, counter: 0, device: device)
    }
    latest = stamp
    return stamp
  }

  /// Moves the clock past a stamp written by another device.
  mutating func observe(_ stamp: AppDataStamp) {
    if latest.map({ stamp > $0 }) ?? true {
      latest = AppDataStamp(milliseconds: stamp.milliseconds, counter: stamp.counter, device: device)
    }
  }
}

// MARK: - CRDTs

/// A value of which the latest write wins.
struct LWWRegister<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
  private(set) var value: Value
  private(set) var stamp: AppDataStamp

  init(_ value: Value, stamp: AppDataStamp) {
    self.value = value
    self.stamp = stamp
  }

  mutating func set(_ value: Value, stamp: AppDataStamp) {
    guard stamp > self.stamp else { return }
    self.value = value
    self.stamp = stamp
  }

  func merged(with other: Self) -> Self {
    other.stamp > stamp ? other : self
  }
}

/// A map whose keys are set and removed independently; for each key the latest
/// write wins. A removal is kept as a tombstone so an older write that arrives
/// later cannot bring the key back.
struct LWWMap<Key: Codable & Hashable & Sendable, Value: Codable & Equatable & Sendable>:
  Codable, Equatable, Sendable
{
  private var entries: [Key: LWWRegister<Value?>] = [:]

  init() {}

  subscript(key: Key) -> Value? {
    entries[key]?.value ?? nil
  }

  /// Keys whose latest write is a value, not a removal.
  var keys: [Key] {
    entries.compactMap { $0.value.value == nil ? nil : $0.key }
  }

  mutating func set(_ value: Value, for key: Key, stamp: AppDataStamp) {
    write(value, for: key, stamp: stamp)
  }

  mutating func remove(_ key: Key, stamp: AppDataStamp) {
    write(nil, for: key, stamp: stamp)
  }

  private mutating func write(_ value: Value?, for key: Key, stamp: AppDataStamp) {
    if var register = entries[key] {
      register.set(value, stamp: stamp)
      entries[key] = register
    } else {
      entries[key] = LWWRegister(value, stamp: stamp)
    }
  }

  func merged(with other: Self) -> Self {
    var result = self
    for (key, register) in other.entries {
      result.entries[key] = result.entries[key].map { $0.merged(with: register) } ?? register
    }
    return result
  }

  /// The latest stamp in the map, so a device can move its clock past it.
  var latestStamp: AppDataStamp? {
    entries.values.map(\.stamp).max()
  }
}

// MARK: - Documents

/// One kind of private app data, such as per-account settings. Merging must be
/// commutative, associative and idempotent; building a document from the CRDTs
/// above gives that for free.
protocol AppDataDocument: Codable, Equatable, Sendable {
  /// Names the document in its `d` tag. Never change it for an existing
  /// document: it is how every device finds the same event.
  static var namespace: String { get }
  /// An empty document, merged with whatever arrives.
  static var empty: Self { get }
  func merged(with other: Self) -> Self
}

enum AppDataEnvelopeError: Error, Equatable {
  case notAppData
  case wrongNamespace
  case wrongAuthor
}

/// Seals and opens app-data documents as NIP-78 events encrypted to their
/// author (NIP-44, conversation key of the author with themselves).
enum AppDataEnvelope {
  static let kind = 30_078
  /// `d` tag prefix, so the app's documents never collide with another app's.
  static let identifierPrefix = "logicomnipresence.a/"

  static func identifier<Document: AppDataDocument>(for _: Document.Type) -> String {
    identifierPrefix + Document.namespace
  }

  static func seal<Document: AppDataDocument>(
    _ document: Document,
    privateKeyHex: String,
    publicKeyHex: String,
    createdAt: Date = Date()
  ) throws -> Event {
    let plaintext = String(decoding: try JSONEncoder().encode(document), as: UTF8.self)
    let conversationKey = try NIP44.conversationKey(privateKeyHex: privateKeyHex, publicKeyHex: publicKeyHex)
    let ciphertext = try NIP44.encrypt(plaintext, conversationKey: conversationKey)
    return try NostrEventFactory.signedEvent(
      privateKeyHex: privateKeyHex,
      kind: .custom(kind),
      tags: [EventTag(id: "d", otherInformation: identifier(for: Document.self))],
      content: ciphertext,
      createdAt: Timestamp(date: createdAt)
    )
  }

  static func open<Document: AppDataDocument>(
    _ event: Event,
    as _: Document.Type,
    privateKeyHex: String,
    publicKeyHex: String
  ) throws -> Document {
    guard event.kind.integerValue == kind else { throw AppDataEnvelopeError.notAppData }
    guard event.publicKey.lowercased() == publicKeyHex.lowercased() else {
      throw AppDataEnvelopeError.wrongAuthor
    }
    let identifier = event.tags.first(where: { $0.id == "d" })?.otherInformation.first
    guard identifier == self.identifier(for: Document.self) else {
      throw AppDataEnvelopeError.wrongNamespace
    }
    let conversationKey = try NIP44.conversationKey(privateKeyHex: privateKeyHex, publicKeyHex: publicKeyHex)
    let plaintext = try NIP44.decrypt(event.content, conversationKey: conversationKey)
    return try JSONDecoder().decode(Document.self, from: Data(plaintext.utf8))
  }
}

/// What a device does when it syncs a document: merge what it has with the
/// newest version on the relays, keep the result, and publish it only when the
/// relays do not already hold exactly that.
enum AppDataSync {
  struct Plan<Document: AppDataDocument>: Equatable {
    let merged: Document
    let needsPublish: Bool
  }

  static func reconcile<Document: AppDataDocument>(
    local: Document?,
    remote: Document?
  ) -> Plan<Document> {
    let merged = (local ?? .empty).merged(with: remote ?? .empty)
    return Plan(merged: merged, needsPublish: merged != (remote ?? .empty))
  }
}
