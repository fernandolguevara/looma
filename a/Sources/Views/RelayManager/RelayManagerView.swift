// a

import SwiftData
import SwiftUI
import UIKit

@Model
class RelayItem: Identifiable {
  @Attribute(.unique) var id = UUID().uuidString
  var address = ""
  var state = StoredRelays.activeState
  var reads = true
  var writes = true
  var isDmInbox = false

  init(
    id: String = UUID().uuidString,
    address: String = "",
    state: String = StoredRelays.activeState,
    reads: Bool = true,
    writes: Bool = true,
    isDmInbox: Bool = false
  ) {
    self.id = id
    self.address = address
    self.state = state
    self.reads = reads
    self.writes = writes
    self.isDmInbox = isDmInbox
  }
}

class StoredRelays: ObservableObject {
  static let activeState = "active"
  static let inactiveState = "inactive"

  private static let persistedRelayItemsKey = "storedRelays.items.v1"
  private static let scopedPersistedRelayItemsKeyPrefix = "storedRelays.items.v2."
  private static let legacyRelayItemsOwnerKey = "storedRelays.items.v1.owner"
  private static let activeOwnerPublicKeyKey = "storedRelays.activeOwner.v2"
  private static let adoptedPublishedRelayOwnersKey =
    "storedRelays.adoptedPublishedRelayOwners.v1"

  private let modelContext: ModelContext
  private let defaults: UserDefaults
  @Published var relayItems: [RelayItem] = []
  @Published private(set) var activeOwnerPublicKey: String?
  @Published private(set) var isResolvingActiveOwner = false

  private struct PersistedRelayItem: Codable, Equatable {
    var id: String
    var address: String
    var state: String
    var reads: Bool
    var writes: Bool
    var isDmInbox: Bool

    init(
      id: String = UUID().uuidString,
      address: String,
      state: String,
      reads: Bool = true,
      writes: Bool = true,
      isDmInbox: Bool = false
    ) {
      self.id = id
      self.address = address
      self.state = state
      self.reads = reads
      self.writes = writes
      self.isDmInbox = isDmInbox
    }

    init(_ item: RelayItem) {
      self.id = item.id
      self.address = item.address
      self.state = item.state
      self.reads = item.reads
      self.writes = item.writes
      self.isDmInbox = item.isDmInbox
    }

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      id = try container.decode(String.self, forKey: .id)
      address = try container.decode(String.self, forKey: .address)
      state = try container.decode(String.self, forKey: .state)
      reads = try container.decodeIfPresent(Bool.self, forKey: .reads) ?? true
      writes = try container.decodeIfPresent(Bool.self, forKey: .writes) ?? true
      isDmInbox = try container.decodeIfPresent(Bool.self, forKey: .isDmInbox) ?? false
    }
  }

  init(modelContainer: ModelContainer, defaults: UserDefaults = .standard) {
    self.modelContext = ModelContext(modelContainer)
    self.defaults = defaults
    let storedOwner = defaults
      .string(forKey: Self.activeOwnerPublicKeyKey)?
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    self.activeOwnerPublicKey = storedOwner?.isEmpty == false ? storedOwner : nil
    if let activeOwnerPublicKey {
      isResolvingActiveOwner = defaults.object(
        forKey: Self.scopedPersistedRelayItemsKeyPrefix + activeOwnerPublicKey
      ) == nil
    }
    loadData()
  }

  /// Changes the materialized relay list to the selected identity's private
  /// local scope. The legacy unscoped list is claimed once by the identity that
  /// was active when this migration first runs; every later identity starts
  /// empty until its own published lists are recovered or the user adds relays.
  func activate(ownerPublicKey: String?) {
    let owner = normalizedOwnerPublicKey(ownerPublicKey)
    guard owner != activeOwnerPublicKey else {
      loadData()
      return
    }

    if hasPersistedRelaySnapshot || !relayItems.isEmpty {
      savePersistedRelayItems(relayItems.map(PersistedRelayItem.init))
    }

    var hasScopedSnapshot = hasPersistedRelaySnapshot(for: owner)
    if let owner, !hasScopedSnapshot,
      defaults.string(forKey: Self.legacyRelayItemsOwnerKey) == nil
    {
      if let legacyItems = loadPersistedRelayItems(for: nil) {
        savePersistedRelayItems(legacyItems, for: owner)
        hasScopedSnapshot = true
      }
      defaults.set(owner, forKey: Self.legacyRelayItemsOwnerKey)
    }

    if let owner, !hasScopedSnapshot {
      var adoptedOwners = adoptedPublishedRelayOwners
      adoptedOwners.remove(owner)
      adoptedPublishedRelayOwners = adoptedOwners
    }

    activeOwnerPublicKey = owner
    if let owner {
      defaults.set(owner, forKey: Self.activeOwnerPublicKeyKey)
    } else {
      defaults.removeObject(forKey: Self.activeOwnerPublicKeyKey)
    }
    isResolvingActiveOwner = owner != nil && !hasScopedSnapshot
    loadData()
  }

  func finishResolution(ownerPublicKey: String) {
    guard normalizedOwnerPublicKey(ownerPublicKey) == activeOwnerPublicKey else { return }
    if !hasPersistedRelaySnapshot {
      savePersistedRelayItems(relayItems.map(PersistedRelayItem.init))
    }
    isResolvingActiveOwner = false
  }

  var activeRelayAddresses: [String] {
    relayItems
      .filter { isActive($0) }
      .compactMap { normalizedRelayAddress($0.address) }
  }

  /// Reads another account's saved configuration without switching identities.
  func activeRelayAddresses(for publicKey: String) -> [String] {
    guard let owner = normalizedOwnerPublicKey(publicKey) else { return [] }
    if owner == activeOwnerPublicKey { return activeRelayAddresses }
    return (loadPersistedRelayItems(for: owner) ?? [])
      .filter { $0.state != Self.inactiveState }
      .compactMap { normalizedRelayAddress($0.address) }
  }

  var activeRelayCount: Int {
    activeRelayAddresses.count
  }

  var readRelayAddresses: [String] {
    relayItems
      .filter { isActive($0) && $0.reads }
      .compactMap { normalizedRelayAddress($0.address) }
  }

  var writeRelayAddresses: [String] {
    relayItems
      .filter { isActive($0) && $0.writes }
      .compactMap { normalizedRelayAddress($0.address) }
  }

  var dmInboxRelayAddresses: [String] {
    relayItems
      .filter { isActive($0) && $0.isDmInbox }
      .compactMap { normalizedRelayAddress($0.address) }
  }

  var dmInboxCount: Int {
    dmInboxRelayAddresses.count
  }

  @discardableResult
  func addItem(address: String, state: String = StoredRelays.activeState) -> Bool {
    loadData()

    guard let normalizedAddress = normalizedRelayAddress(address) else {
      loadData()
      return false
    }

    guard !relayItems.contains(where: { $0.address == normalizedAddress }) else {
      loadData()
      return false
    }

    let item = RelayItem(
      address: normalizedAddress,
      state: sanitizedState(state),
      reads: true,
      writes: true,
      isDmInbox: false
    )
    modelContext.insert(item)
    try? modelContext.save()
    savePersistedRelayItems((relayItems + [item]).map(PersistedRelayItem.init))
    loadData()
    return true
  }

  @discardableResult
  func activateOrAdd(address: String) -> Bool {
    loadData()

    guard let normalizedAddress = normalizedRelayAddress(address) else {
      return false
    }

    if let existingItem = relayItems.first(where: { $0.address == normalizedAddress }) {
      if !isActive(existingItem) {
        setActive(true, for: existingItem)
      }
      return true
    }

    return addItem(address: normalizedAddress, state: Self.activeState)
  }

  @discardableResult
  func activateOrAdd(
    address: String,
    reads: Bool,
    writes: Bool,
    isDmInbox: Bool
  ) -> Bool {
    loadData()

    guard let normalizedAddress = normalizedRelayAddress(address) else {
      return false
    }
    if isDmInbox, dmInboxCount >= PublishedRelayListPolicy.maxInboxRelays,
      relayItems.first(where: { $0.address == normalizedAddress })?.isDmInbox != true
    {
      return false
    }

    var updatedItems = relayItems
    if let existingItem = updatedItems.first(where: { $0.address == normalizedAddress }) {
      existingItem.state = Self.activeState
      existingItem.reads = reads
      existingItem.writes = writes
      existingItem.isDmInbox = isDmInbox
    } else {
      let item = RelayItem(
        address: normalizedAddress,
        state: Self.activeState,
        reads: reads,
        writes: writes,
        isDmInbox: isDmInbox
      )
      modelContext.insert(item)
      updatedItems.append(item)
    }

    try? modelContext.save()
    savePersistedRelayItems(updatedItems.map(PersistedRelayItem.init))
    loadData()
    return true
  }

  @discardableResult
  func replaceWriteRelay(_ oldAddress: String, with newAddress: String) -> Bool {
    loadData()
    guard let oldAddress = normalizedRelayAddress(oldAddress),
      let newAddress = normalizedRelayAddress(newAddress), oldAddress != newAddress,
      let old = relayItems.first(where: { $0.address == oldAddress }),
      isActive(old), old.writes
    else { return false }

    var updatedItems = relayItems
    if let existing = updatedItems.first(where: { $0.address == newAddress }) {
      guard !isActive(existing) || !existing.writes else { return false }
      existing.state = Self.activeState
      existing.reads = true
      existing.writes = true
    } else {
      let replacement = RelayItem(
        address: newAddress, state: Self.activeState, reads: true, writes: true, isDmInbox: false
      )
      modelContext.insert(replacement)
      updatedItems.append(replacement)
    }

    old.writes = false
    if !old.reads && !old.isDmInbox { old.state = Self.inactiveState }
    do {
      try modelContext.save()
    } catch {
      modelContext.rollback()
      return false
    }
    savePersistedRelayItems(updatedItems.map(PersistedRelayItem.init))
    loadData()
    return true
  }

  func deleteItems(withIDs ids: [String]) {
    for item in relayItems where ids.contains(item.id) {
      modelContext.delete(item)
    }
    try? modelContext.save()
    savePersistedRelayItems(
      relayItems
        .filter { !ids.contains($0.id) }
        .map(PersistedRelayItem.init)
    )
    loadData()
  }

  func setActive(_ isActive: Bool, for item: RelayItem) {
    if isActive, !self.isActive(item), item.isDmInbox,
      dmInboxCount >= PublishedRelayListPolicy.maxInboxRelays
    {
      item.isDmInbox = false
    }
    item.state = isActive ? Self.activeState : Self.inactiveState
    persistItemMutation()
  }

  var localRelayRoles: LocalRelayRoles {
    LocalRelayRoles(
      active: activeRelayAddresses.compactMap(URL.init(string:)),
      read: readRelayAddresses.compactMap(URL.init(string:)),
      write: writeRelayAddresses.compactMap(URL.init(string:)),
      inbox: dmInboxRelayAddresses.compactMap(URL.init(string:))
    )
  }

  /// Saves every harvested relay as inactive so old inboxes stay recoverable
  /// without connecting to them. Roles come only from the current ads; when this
  /// device has no inbox yet, it adopts the current 10050 relays it already knows.
  func applyHarvest(_ events: [PublishedRelayListEvent]) {
    loadData()
    let outboxAd = PublishedRelayListPolicy.currentAd(in: events, kind: PublishedRelayListPolicy.outboxKind)
    let inboxAd = PublishedRelayListPolicy.currentAd(in: events, kind: PublishedRelayListPolicy.inboxKind)
    let currentReads = Set((outboxAd?.urls(for: .read) ?? []).compactMap { normalizedRelayAddress($0.absoluteString) })
    let currentWrites = Set((outboxAd?.urls(for: .write) ?? []).compactMap { normalizedRelayAddress($0.absoluteString) })
    let currentInboxes = (inboxAd?.urls ?? []).compactMap { normalizedRelayAddress($0.absoluteString) }
    let shouldAdoptInbox = dmInboxRelayAddresses.isEmpty

    var itemsByAddress = Dictionary(relayItems.map { ($0.address, $0) }, uniquingKeysWith: { first, _ in first })
    var didMutate = false
    var inboxCount = dmInboxCount

    let harvestedAddresses = PublishedRelayListPolicy.uniqueURLs(events.flatMap(\.urls))
      .compactMap { normalizedRelayAddress($0.absoluteString) }
    for address in harvestedAddresses where itemsByAddress[address] == nil {
      let item = RelayItem(
        address: address,
        state: Self.inactiveState,
        reads: currentReads.contains(address),
        writes: currentWrites.contains(address),
        isDmInbox: false
      )
      modelContext.insert(item)
      itemsByAddress[address] = item
      didMutate = true
    }

    for address in currentInboxes {
      guard let item = itemsByAddress[address], !item.isDmInbox else { continue }
      if isActive(item) {
        guard shouldAdoptInbox, inboxCount < PublishedRelayListPolicy.maxInboxRelays else { continue }
        inboxCount += 1
      }
      item.isDmInbox = true
      didMutate = true
    }

    guard didMutate else { return }
    try? modelContext.save()
    savePersistedRelayItems(
      itemsByAddress.values
        .sorted { $0.address < $1.address }
        .map(PersistedRelayItem.init)
    )
    loadData()
  }

  /// A fresh device starts on discovery defaults, but an imported identity may
  /// already advertise its real NIP-65 relay set. Adopt that set once, then
  /// leave subsequent device-local enable/disable choices alone.
  @discardableResult
  func adoptPublishedConfigurationIfNeeded(
    ownerPublicKey: String,
    events: [PublishedRelayListEvent]
  ) -> Bool {
    let normalizedOwner = ownerPublicKey
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    guard !normalizedOwner.isEmpty,
      !adoptedPublishedRelayOwners.contains(normalizedOwner),
      let outboxAd = PublishedRelayListPolicy.currentAd(
        in: events,
        kind: PublishedRelayListPolicy.outboxKind
      )
    else {
      return false
    }

    let readAddresses = Set(
      outboxAd.urls(for: .read)
        .compactMap { normalizedRelayAddress($0.absoluteString) }
    )
    let writeAddresses = Set(
      outboxAd.urls(for: .write)
        .compactMap { normalizedRelayAddress($0.absoluteString) }
    )
    let publishedAddresses = readAddresses.union(writeAddresses)
    guard !publishedAddresses.isEmpty else { return false }

    return replaceActiveConfiguration(
      ownerPublicKey: normalizedOwner,
      roles: LocalRelayRoles(
        active: publishedAddresses.compactMap(URL.init(string:)),
        read: readAddresses.compactMap(URL.init(string:)),
        write: writeAddresses.compactMap(URL.init(string:)),
        inbox: []
      )
    )
  }

  /// Applies a relay choice made during identity setup. Passing an owner marks
  /// the restored NIP-65 configuration as confirmed, so a later foreground
  /// harvest cannot silently undo the person's onboarding choice.
  @discardableResult
  func replaceActiveConfiguration(
    ownerPublicKey: String? = nil,
    roles: LocalRelayRoles
  ) -> Bool {
    if let owner = normalizedOwnerPublicKey(ownerPublicKey), owner != activeOwnerPublicKey {
      activate(ownerPublicKey: owner)
    }

    let activeAddresses = Set(
      roles.active.compactMap { normalizedRelayAddress($0.absoluteString) }
    )
    let readAddresses = Set(
      roles.read.compactMap { normalizedRelayAddress($0.absoluteString) }
    )
    let writeAddresses = Set(
      roles.write.compactMap { normalizedRelayAddress($0.absoluteString) }
    )
    let inboxAddresses = Set(
      roles.inbox.compactMap { normalizedRelayAddress($0.absoluteString) }
    )
    guard !activeAddresses.isEmpty else { return false }

    loadData()
    var itemsByAddress = Dictionary(
      relayItems.map { ($0.address, $0) },
      uniquingKeysWith: { first, _ in first }
    )

    for address in activeAddresses where itemsByAddress[address] == nil {
      let item = RelayItem(
        address: address,
        state: Self.activeState,
        reads: readAddresses.contains(address),
        writes: writeAddresses.contains(address),
        isDmInbox: inboxAddresses.contains(address)
      )
      modelContext.insert(item)
      itemsByAddress[address] = item
    }

    for item in itemsByAddress.values {
      let isSelected = activeAddresses.contains(item.address)
      item.state = isSelected ? Self.activeState : Self.inactiveState
      if isSelected {
        item.reads = readAddresses.contains(item.address)
        item.writes = writeAddresses.contains(item.address)
        if inboxAddresses.contains(item.address) {
          item.isDmInbox = true
        }
      }
    }

    try? modelContext.save()
    savePersistedRelayItems(
      itemsByAddress.values
        .sorted { $0.address < $1.address }
        .map(PersistedRelayItem.init)
    )
    if let ownerPublicKey {
      let normalizedOwner = ownerPublicKey
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
      if !normalizedOwner.isEmpty {
        var adoptedOwners = adoptedPublishedRelayOwners
        adoptedOwners.insert(normalizedOwner)
        adoptedPublishedRelayOwners = adoptedOwners
      }
    }
    loadData()
    return true
  }

  func setReads(_ reads: Bool, for item: RelayItem) {
    item.reads = reads
    persistItemMutation()
  }

  func setWrites(_ writes: Bool, for item: RelayItem) {
    item.writes = writes
    persistItemMutation()
  }

  @discardableResult
  func setDmInbox(_ isDmInbox: Bool, for item: RelayItem) -> Bool {
    if isDmInbox, !item.isDmInbox, dmInboxCount >= PublishedRelayListPolicy.maxInboxRelays {
      return false
    }

    item.isDmInbox = isDmInbox
    persistItemMutation()
    return true
  }

  private func persistItemMutation() {
    try? modelContext.save()
    savePersistedRelayItems(relayItems.map(PersistedRelayItem.init))
    loadData()
  }

  func isActive(_ item: RelayItem) -> Bool {
    item.state != Self.inactiveState
  }

  func loadData() {
    let descriptor = FetchDescriptor<RelayItem>(
      sortBy: [SortDescriptor(\.address, order: .forward)]
    )

    do {
      let fetchedItems = try modelContext.fetch(descriptor)
      let sanitizedItems = sanitizedRelayItems(from: fetchedItems)

      guard activeOwnerPublicKey != nil else {
        relayItems = mirrorPersistedRelays([], fetchedItems: sanitizedItems)
        return
      }

      if let persistedItems = loadPersistedRelayItems() {
        let normalizedPersistedItems = sanitizedPersistedRelayItems(from: persistedItems)
        if normalizedPersistedItems != persistedItems {
          savePersistedRelayItems(normalizedPersistedItems)
        }

        relayItems = mirrorPersistedRelays(normalizedPersistedItems, fetchedItems: sanitizedItems)
      } else {
        relayItems = mirrorPersistedRelays([], fetchedItems: sanitizedItems)
      }
    } catch {
      print("Error loading relay items: \(error)")
      relayItems = []
    }
  }

  func deleteAllItems() {
    for item in relayItems {
      modelContext.delete(item)
    }
    try? modelContext.save()
    savePersistedRelayItems([])
    loadData()
  }

  func deleteAllSnapshots() {
    if let storedItems = try? modelContext.fetch(FetchDescriptor<RelayItem>()) {
      for item in storedItems {
        modelContext.delete(item)
      }
      try? modelContext.save()
    }

    for key in defaults.dictionaryRepresentation().keys
      where key.hasPrefix(Self.scopedPersistedRelayItemsKeyPrefix)
    {
      defaults.removeObject(forKey: key)
    }
    defaults.removeObject(forKey: Self.persistedRelayItemsKey)
    defaults.removeObject(forKey: Self.legacyRelayItemsOwnerKey)
    defaults.removeObject(forKey: Self.activeOwnerPublicKeyKey)
    defaults.removeObject(forKey: Self.adoptedPublishedRelayOwnersKey)

    activeOwnerPublicKey = nil
    isResolvingActiveOwner = false
    relayItems = []
  }

  func normalizedRelayAddress(_ address: String) -> String? {
    var trimmed = address
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: " ", with: "")
      .lowercased()

    if trimmed.hasPrefix("https://") {
      trimmed = "wss://" + trimmed.dropFirst("https://".count)
    } else if trimmed.hasPrefix("http://") || trimmed.hasPrefix("ws://") {
      return nil
    } else if !trimmed.hasPrefix("wss://") {
      trimmed = "wss://" + trimmed
    }

    guard let url = URL(string: trimmed),
      url.scheme == "wss",
      url.host != nil
    else {
      return nil
    }

    var normalized = url.absoluteString
    if url.path == "/" && normalized.hasSuffix("/") {
      normalized.removeLast()
    }
    return normalized
  }

  private func sanitizedRelayItems(from fetchedItems: [RelayItem]) -> [RelayItem] {
    var seenAddresses = Set<String>()
    var sanitizedItems: [RelayItem] = []
    var didMutate = false

    for item in fetchedItems {
      guard let normalizedAddress = normalizedRelayAddress(item.address) else {
        modelContext.delete(item)
        didMutate = true
        continue
      }

      guard !seenAddresses.contains(normalizedAddress) else {
        modelContext.delete(item)
        didMutate = true
        continue
      }

      seenAddresses.insert(normalizedAddress)
      if item.address != normalizedAddress {
        item.address = normalizedAddress
        didMutate = true
      }
      sanitizedItems.append(item)
    }

    if didMutate {
      try? modelContext.save()
    }

    return sanitizedItems.sorted { $0.address < $1.address }
  }

  private func loadPersistedRelayItems() -> [PersistedRelayItem]? {
    loadPersistedRelayItems(for: activeOwnerPublicKey)
  }

  private func loadPersistedRelayItems(for ownerPublicKey: String?) -> [PersistedRelayItem]? {
    let key = persistedRelayItemsKey(for: ownerPublicKey)
    guard defaults.object(forKey: key) != nil else {
      return nil
    }

    guard let data = defaults.data(forKey: key) else {
      return []
    }

    return (try? JSONDecoder().decode([PersistedRelayItem].self, from: data)) ?? []
  }

  private var hasPersistedRelaySnapshot: Bool {
    hasPersistedRelaySnapshot(for: activeOwnerPublicKey)
  }

  private func hasPersistedRelaySnapshot(for ownerPublicKey: String?) -> Bool {
    defaults.object(forKey: persistedRelayItemsKey(for: ownerPublicKey)) != nil
  }

  private var adoptedPublishedRelayOwners: Set<String> {
    get {
      Set(
        defaults
          .stringArray(forKey: Self.adoptedPublishedRelayOwnersKey) ?? []
      )
    }
    set {
      defaults.set(
        newValue.sorted(),
        forKey: Self.adoptedPublishedRelayOwnersKey
      )
    }
  }

  private func savePersistedRelayItems(_ items: [PersistedRelayItem]) {
    savePersistedRelayItems(items, for: activeOwnerPublicKey)
  }

  private func savePersistedRelayItems(
    _ items: [PersistedRelayItem],
    for ownerPublicKey: String?
  ) {
    let sanitizedItems = sanitizedPersistedRelayItems(from: items)
    guard let data = try? JSONEncoder().encode(sanitizedItems) else {
      return
    }

    defaults.set(data, forKey: persistedRelayItemsKey(for: ownerPublicKey))
  }

  private func persistedRelayItemsKey(for ownerPublicKey: String?) -> String {
    guard let ownerPublicKey else { return Self.persistedRelayItemsKey }
    return Self.scopedPersistedRelayItemsKeyPrefix + ownerPublicKey
  }

  private func normalizedOwnerPublicKey(_ ownerPublicKey: String?) -> String? {
    guard let owner = ownerPublicKey?
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased(),
      !owner.isEmpty
    else {
      return nil
    }
    return owner
  }

  private func sanitizedPersistedRelayItems(from items: [PersistedRelayItem]) -> [PersistedRelayItem] {
    var seenAddresses = Set<String>()
    var sanitizedItems: [PersistedRelayItem] = []

    for item in items {
      guard let normalizedAddress = normalizedRelayAddress(item.address),
        !seenAddresses.contains(normalizedAddress)
      else {
        continue
      }

      seenAddresses.insert(normalizedAddress)
      sanitizedItems.append(
        PersistedRelayItem(
          id: item.id.isEmpty ? UUID().uuidString : item.id,
          address: normalizedAddress,
          state: sanitizedState(item.state),
          reads: item.reads,
          writes: item.writes,
          isDmInbox: item.isDmInbox
        )
      )
    }

    return sanitizedItems.sorted { $0.address < $1.address }
  }

  private func mirrorPersistedRelays(
    _ persistedItems: [PersistedRelayItem],
    fetchedItems: [RelayItem]
  ) -> [RelayItem] {
    var didMutate = false
    var mirroredItems: [RelayItem] = []
    var fetchedByID = Dictionary(uniqueKeysWithValues: fetchedItems.map { ($0.id, $0) })
    let fetchedByAddress = Dictionary(fetchedItems.map { ($0.address, $0) }, uniquingKeysWith: { first, _ in first })

    for persistedItem in persistedItems {
      let item = fetchedByID[persistedItem.id] ?? fetchedByAddress[persistedItem.address]

      if let item {
        if item.id != persistedItem.id {
          item.id = persistedItem.id
          didMutate = true
        }

        if item.address != persistedItem.address {
          item.address = persistedItem.address
          didMutate = true
        }

        if item.state != persistedItem.state {
          item.state = persistedItem.state
          didMutate = true
        }

        if item.reads != persistedItem.reads {
          item.reads = persistedItem.reads
          didMutate = true
        }

        if item.writes != persistedItem.writes {
          item.writes = persistedItem.writes
          didMutate = true
        }

        if item.isDmInbox != persistedItem.isDmInbox {
          item.isDmInbox = persistedItem.isDmInbox
          didMutate = true
        }

        fetchedByID[persistedItem.id] = item
        mirroredItems.append(item)
      } else {
        let newItem = RelayItem(
          id: persistedItem.id,
          address: persistedItem.address,
          state: persistedItem.state,
          reads: persistedItem.reads,
          writes: persistedItem.writes,
          isDmInbox: persistedItem.isDmInbox
        )
        modelContext.insert(newItem)
        mirroredItems.append(newItem)
        didMutate = true
      }
    }

    let persistedIDs = Set(persistedItems.map(\.id))
    for fetchedItem in fetchedItems where !persistedIDs.contains(fetchedItem.id) {
      modelContext.delete(fetchedItem)
      didMutate = true
    }

    if didMutate {
      try? modelContext.save()
    }

    return mirroredItems.sorted { $0.address < $1.address }
  }

  private func sanitizedState(_ state: String) -> String {
    state == Self.inactiveState ? Self.inactiveState : Self.activeState
  }
}

private enum RelayManagerAlert: Identifiable {
  case deleteLastRelays([String])
  case deleteAllRelays

  var id: String {
    switch self {
    case .deleteLastRelays: return "deleteLastRelays"
    case .deleteAllRelays: return "deleteAllRelays"
    }
  }
}

private enum RelayDetailAlert: String, Identifiable {
  case deactivateLastRelay

  var id: String { rawValue }
}

struct RelayDetailView: View {
  let relayID: String
  @ObservedObject var storedRelays: StoredRelays

  @EnvironmentObject private var keyManager: KeyManager

  init(relayID: String, storedRelays: StoredRelays = NostrData.shared.storedRelays) {
    self.relayID = relayID
    self._storedRelays = ObservedObject(initialValue: storedRelays)
  }
  @State private var alert: RelayDetailAlert?

  private var item: RelayItem? {
    storedRelays.relayItems.first { $0.id == relayID }
  }

  var body: some View {
    Form {
      if let item {
        let metadata = RelayMetadataStore.shared.snapshot(for: item.address)

        Section {
          HStack(spacing: 12) {
            RelayIconView(iconURL: metadata?.document?.iconURL, size: 44)

            VStack(alignment: .leading, spacing: 3) {
              Text(metadata?.document?.trimmedName ?? item.address)
                .font(.headline)
                .lineLimit(1)

              if let description = metadata?.document?.trimmedDescription {
                Text(description)
                  .font(.caption)
                  .foregroundStyle(.secondary)
                  .lineLimit(3)
              } else {
                Text(item.address)
                  .font(.caption)
                  .foregroundStyle(.secondary)
                  .lineLimit(1)
              }
            }
          }
          .padding(.vertical, 2)

          if let ms = metadata?.latencyMilliseconds {
            LabeledContent("Ping") {
              Text("\(ms) ms")
                .monospacedDigit()
            }
          }

          if let limitation = metadata?.document?.limitation {
            if limitation.authRequired == true {
              LabeledContent("Authentication", value: "Required")
            }
            if limitation.paymentRequired == true {
              LabeledContent("Access", value: "Paid")
            }
          }
        }
        .task(id: item.address) {
          RelayMetadataStore.shared.loadIfNeeded(addresses: [item.address])
        }

        Section {
          Toggle("Connect on This Device", isOn: Binding(
            get: { storedRelays.isActive(item) },
            set: { setActive($0, for: item) }
          ))
        } footer: {
          Text("Connected relays load your feed and receive what you post from this phone.")
        }

        Section {
          Toggle("Read", isOn: Binding(
            get: { item.reads },
            set: { storedRelays.setReads($0, for: item) }
          ))
          Toggle("Write", isOn: Binding(
            get: { item.writes },
            set: { storedRelays.setWrites($0, for: item) }
          ))
          Toggle("DM Inbox", isOn: Binding(
            get: { item.isDmInbox },
            set: { storedRelays.setDmInbox($0, for: item) }
          ))
          .disabled(isInboxFull(for: item))
        } header: {
          Text("Published Roles")
        } footer: {
          Text(rolesFooter(for: item))
        }

        if storedRelays.isActive(item) {
          RelayHealthSections(
            target: RelayHealthStore.Target(
              address: item.address,
              authPrivateKeyHex: item.isDmInbox ? keyManager.selectedPrivateKeyHex : nil))
        }
      } else {
        ContentUnavailableView("Relay Removed", systemImage: "antenna.radiowaves.left.and.right.slash")
      }
    }
    .navigationTitle(item?.address ?? "Relay")
    .navigationBarTitleDisplayMode(.inline)
    .alert(item: $alert) { alert in
      switch alert {
      case .deactivateLastRelay:
        return Alert(
          title: Text("Keep One Relay Active?"),
          message: Text("Without an active relay, the feed cannot receive new events."),
          dismissButton: .default(Text("OK"))
        )
      }
    }
  }

  private func isInboxFull(for item: RelayItem) -> Bool {
    !item.isDmInbox
      && storedRelays.isActive(item)
      && storedRelays.dmInboxCount >= PublishedRelayListPolicy.maxInboxRelays
  }

  private func rolesFooter(for item: RelayItem) -> String {
    let base = "Read and Write form your NIP-65 relay list. DM Inbox relays are where others send you private messages; NIP-17 keeps that list to three so every sender can reach all of them. Publish changes from Relays with Publish Relay Lists."
    guard isInboxFull(for: item) else { return base }
    let current = storedRelays.dmInboxRelayAddresses
      .map { $0.replacingOccurrences(of: "wss://", with: "") }
      .joined(separator: ", ")
    return "Your three DM inbox relays are \(current). Turn DM Inbox off on one of them to use this relay instead.\n\n" + base
  }

  private func setActive(_ active: Bool, for item: RelayItem) {
    if !active && storedRelays.isActive(item) && storedRelays.activeRelayCount <= 1 {
      alert = .deactivateLastRelay
      return
    }

    storedRelays.setActive(active, for: item)

    if active {
      NostrData.shared.bootstrapRelays(relay: item.address)
    } else {
      NostrData.shared.disconnectRelay(urlString: item.address)
    }
  }
}

struct RelayChangesAccessGate<Content: View>: View {
  let content: Content

  init(@ViewBuilder content: () -> Content) {
    self.content = content()
  }

  var body: some View {
    SigningActionAccessGate(
      action: .relayChanges,
      title: "Unlock Relay Changes",
      message: "Authenticate before viewing or changing this account's relay configuration.",
      navigationTitle: "Relays"
    ) {
      content
    }
  }
}

struct RelayManager: View {
  @EnvironmentObject private var keyManager: KeyManager
  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var messagingInboxCoordinator: MessagingInboxCoordinator
  @ObservedObject var storedRelays: StoredRelays

  @State private var newAddress = ""
  @State private var alert: RelayManagerAlert?
  @State private var isCheckingPublishedLists = false
  @State private var isPublishingLists = false
  @State private var officialRecommendedRelays: [OfficialRecommendedRelay] = []

  init(storedRelays: StoredRelays = NostrData.shared.storedRelays) {
    self._storedRelays = ObservedObject(initialValue: storedRelays)
  }

  var body: some View {
    Form {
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
                  .foregroundColor(.secondary)
              }
              .buttonStyle(.borderless)
            }

            Button {
              addRelays()
            } label: {
              Image(systemName: "plus.circle.fill")
            }
            .buttonStyle(.borderless)
            .disabled(newAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
          }
        } header: {
          Text("Add Relay")
        } footer: {
          Text("Paste one relay, or several separated by commas.")
        }

        Section {
          if storedRelays.relayItems.isEmpty {
            if isCheckingPublishedLists || storedRelays.isResolvingActiveOwner {
              Label {
                Text("Checking Published Relay Lists…")
              } icon: {
                ProgressView()
                  .controlSize(.small)
              }
              .foregroundStyle(.secondary)
            } else {
              Label("No relays saved", systemImage: "antenna.radiowaves.left.and.right")
                .foregroundColor(.secondary)
            }
          } else {
            ForEach(storedRelays.relayItems, id: \.id) { item in
              NavigationLink(value: AppNavigation.Route.relayDetail(relayID: item.id)) {
                RelayHealthRow(
                  address: item.address,
                  isActive: storedRelays.isActive(item),
                  roles: roleSummary(for: item)
                )
              }
              .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button(role: .destructive) {
                  requestDeleteRelay(item)
                } label: {
                  Label("Delete", systemImage: "trash")
                }
              }
            }
          }
        } header: {
          Text("Relays")
        } footer: {
          Text("Relays found in lists you published earlier are saved here without connecting, so older messages stay reachable.")
        }

        if keyManager.canSignWithSelectedIdentity {
          Section {
            NavigationLink {
              ArticlePrivateRelaysView()
            } label: {
              Label("Private Storage", systemImage: "lock")
            }
          }
        }

        if !availableRecommendedRelays.isEmpty {
          Section {
            ForEach(availableRecommendedRelays) { recommendation in
              Toggle(isOn: Binding(
                get: { false },
                set: { shouldConnect in
                  if shouldConnect {
                    connectRecommendedRelay(recommendation)
                  }
                }
              )) {
                VStack(alignment: .leading, spacing: 3) {
                  Text(recommendation.address)
                    .lineLimit(1)
                  Text("\(recommendation.purposeSummary) · Recommended by a")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
              }
              .accessibilityHint("Adds and connects this relay")
            }
          } header: {
            Text("Recommended Relays")
          } footer: {
            Text("Connect only to the relays you want. Each active relay adds network traffic and may increase battery and data use; two or three reliable relays are usually enough.")
          }
        }

        if !storedRelays.relayItems.isEmpty {
          Section {
            if isCheckingPublishedLists {
              Label {
                Text("Checking Published Relay Lists…")
              } icon: {
                ProgressView()
                  .controlSize(.small)
              }
              .foregroundStyle(.secondary)
            }

            Button {
              publishRelayLists()
            } label: {
              if isPublishingLists {
                Label {
                  Text("Publishing Relay Lists…")
                } icon: {
                  ProgressView()
                    .controlSize(.small)
                }
              } else {
                Label("Publish Relay Lists", systemImage: "dot.radiowaves.left.and.right")
              }
            }
            .disabled(isPublishingLists)

            Button {
              UIPasteboard.general.string =
                storedRelays.relayItems.map(\.address).sorted().joined(separator: ", ")
              EfimerousManager.shared.showMessage("Copied")
            } label: {
              Label("Copy All Relays", systemImage: "doc.on.doc")
            }

            Button(role: .destructive) {
              alert = .deleteAllRelays
            } label: {
              DestructiveLabel("Delete All Relays", systemImage: "trash")
            }
          }
        }
    }
    .navigationTitle("Relays")
    .navigationBarTitleDisplayMode(.inline)
    // Runs on entering and again when the connected relays change; leaving
    // the screen cancels it.
    .task(id: healthTargets) {
      await RelayHealthStore.shared.check(healthTargets)
    }
    .onAppear {
      storedRelays.activate(ownerPublicKey: keyManager.selectedPublicKeyHex)
      harvestPublishedLists()
      loadOfficialRecommendedRelays()
    }
    .onChange(of: keyManager.selectedKey) { _, _ in
      newAddress = ""
      alert = nil
      storedRelays.activate(ownerPublicKey: keyManager.selectedPublicKeyHex)
      harvestPublishedLists()
    }
    .alert(item: $alert) { alert in
      switch alert {
        case .deleteLastRelays(let ids):
          return Alert(
            title: Text("Delete Last Active Relay?"),
            message: Text("Without an active relay, the feed cannot receive events until you add or enable one again."),
            primaryButton: .destructive(Text("Delete")) {
              storedRelays.deleteItems(withIDs: ids)
              NostrData.shared.disconnect()
            },
            secondaryButton: .cancel()
          )

        case .deleteAllRelays:
          return Alert(
            title: Text("Delete All Relays?"),
            message: Text("Without relays, the feed cannot receive events until you add one again."),
            primaryButton: .destructive(Text("Delete All")) {
              storedRelays.deleteAllItems()
              NostrData.shared.disconnect()
            },
            secondaryButton: .cancel()
          )
      }
    }
  }

  /// The connected relays to check. A DM inbox relay signs in, as the inbox
  /// does.
  private var healthTargets: [RelayHealthStore.Target] {
    storedRelays.relayItems.filter { storedRelays.isActive($0) }.map {
      RelayHealthStore.Target(
        address: $0.address,
        authPrivateKeyHex: $0.isDmInbox ? keyManager.selectedPrivateKeyHex : nil)
    }
  }

  private func roleSummary(for item: RelayItem) -> String {
    let roles = [
      item.reads ? "Read" : nil,
      item.writes ? "Write" : nil,
      item.isDmInbox ? "DM Inbox" : nil,
    ].compactMap { $0 }
    return roles.joined(separator: ", ")
  }

  private var availableRecommendedRelays: [OfficialRecommendedRelay] {
    let savedAddresses = Set(storedRelays.relayItems.map { $0.address.lowercased() })
    return officialRecommendedRelays.filter {
      !savedAddresses.contains($0.address.lowercased())
    }
  }

  private func loadOfficialRecommendedRelays() {
    Task { @MainActor in
      officialRecommendedRelays = await OfficialRecommendedRelayPolicy
        .fetchCurrentRecommendations()
    }
  }

  private func connectRecommendedRelay(_ recommendation: OfficialRecommendedRelay) {
    guard storedRelays.activateOrAdd(
      address: recommendation.address,
      reads: recommendation.posts,
      writes: recommendation.posts,
      isDmInbox: recommendation.directMessages
    ) else {
      EfimerousManager.shared.showMessage(
        recommendation.directMessages
          ? "Keep DM Inbox to three relays"
          : "Relay could not be added"
      )
      return
    }
    NostrData.shared.bootstrapRelays(relay: recommendation.address)
  }

  private func harvestPublishedLists() {
    guard let publicKey = keyManager.publicKeyHex(for: keyManager.selectedKey),
      !isCheckingPublishedLists
    else {
      return
    }

    isCheckingPublishedLists = true
    let discovery = storedRelays.activeRelayAddresses.compactMap(URL.init(string:))
    Task {
      defer { isCheckingPublishedLists = false }
      let result = await PublishedRelayListCoordinator.shared.harvestIfStale(
        publicKey: publicKey,
        discoveryRelayURLs: discovery,
        modelContainer: nostrData.modelContainer
      )
      guard keyManager.selectedPublicKeyHex?.lowercased() == publicKey.lowercased(),
        storedRelays.activeOwnerPublicKey == publicKey.lowercased()
      else {
        return
      }
      storedRelays.applyHarvest(
        PublishedRelayListStore.events(
          ownerPublicKey: publicKey,
          in: ModelContext(nostrData.modelContainer)
        )
      )
      if result?.didComplete == true {
        messagingInboxCoordinator.relayListsDidChange()
      }
    }
  }

  private func publishRelayLists() {
    guard keyManager.selectedPrivateKeyHex != nil,
      let publicKey = keyManager.publicKeyHex(for: keyManager.selectedKey),
      !isPublishingLists
    else {
      if keyManager.selectedPrivateKeyHex == nil {
        EfimerousManager.shared.showMessage("Select a key before publishing relay lists")
      }
      return
    }

    isPublishingLists = true
    Task { @MainActor in
      defer { isPublishingLists = false }
      guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .relayChanges) else {
        return
      }
      do {
        try await PublishedRelayListCoordinator.shared.publishAdvertisedLists(
          privateKeyHex: privateKeyHex,
          publicKey: publicKey,
          roles: storedRelays.localRelayRoles,
          modelContainer: nostrData.modelContainer,
          messagingService: MessagingService(),
          includeOutbox: true,
          includeInbox: true
        )
        EfimerousManager.shared.showMessage("Relay lists published")
      } catch {
        EfimerousManager.shared.showMessage(
          (error as? MessagingError)?.userMessage ?? "Relay lists could not be published"
        )
      }
    }
  }

  private func addRelays() {
    let relayURLs = PublishedRelayListPolicy.normalizedRelayURLs(from: newAddress)

    var didAddRelay = false
    for relayURL in relayURLs {
      didAddRelay = storedRelays.addItem(address: relayURL.absoluteString) || didAddRelay
    }

    if didAddRelay {
      NostrData.shared.bootstrapConfiguredRelays()
      newAddress = ""
    } else {
      EfimerousManager.shared.showMessage("Enter a valid wss relay")
    }
  }

  private func requestDeleteRelay(_ item: RelayItem) {
    requestDeleteRelayIDs([item.id])
  }

  private func requestDeleteRelayIDs(_ relayIDs: [String]) {
    let activeRelaysLeft = storedRelays.relayItems.contains {
      !relayIDs.contains($0.id) && storedRelays.isActive($0)
    }

    if !activeRelaysLeft {
      alert = .deleteLastRelays(relayIDs)
      return
    }

    storedRelays.deleteItems(withIDs: relayIDs)
    NostrData.shared.bootstrapConfiguredRelays()
  }
}

struct RelayManager_Previews: PreviewProvider {
  static var previews: some View {
    NavigationStack {
      RelayManager()
        .environmentObject(KeyManager())
        .environmentObject(NostrData.shared)
        .environmentObject(MessagingInboxCoordinator(modelContainer: NostrData.shared.modelContainer))
    }
  }
}
