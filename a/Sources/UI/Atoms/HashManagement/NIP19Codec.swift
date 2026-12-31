import Foundation

struct Bech32Payload: Equatable, Sendable {
  let humanReadablePart: String
  let data: Data
}

enum Bech32Error: Error, Equatable, LocalizedError {
  case invalidLength
  case invalidHumanReadablePart
  case invalidCharacter
  case mixedCase
  case missingSeparator
  case checksumTooShort
  case invalidChecksum
  case invalidDataValue
  case invalidPadding

  var errorDescription: String? {
    switch self {
    case .invalidLength: "The Bech32 value has an invalid length."
    case .invalidHumanReadablePart: "The Bech32 prefix is invalid."
    case .invalidCharacter: "The Bech32 value contains an invalid character."
    case .mixedCase: "The Bech32 value mixes uppercase and lowercase characters."
    case .missingSeparator: "The Bech32 separator is missing."
    case .checksumTooShort: "The Bech32 checksum is incomplete."
    case .invalidChecksum: "The Bech32 checksum is invalid."
    case .invalidDataValue: "The Bech32 payload contains an invalid value."
    case .invalidPadding: "The Bech32 payload has invalid bit padding."
    }
  }
}

enum Bech32Codec {
  private static let checksumLength = 6
  private static let maximumEncodedLength = 5_000
  private static let separator: UInt8 = 49
  private static let charset = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l".utf8)
  private static let generators: [UInt32] = [
    0x3b6a_57b2,
    0x2650_8e6d,
    0x1ea1_19fa,
    0x3d42_33dd,
    0x2a14_62b3,
  ]
  private static let decodedCharacters: [Int8] = {
    var result = [Int8](repeating: -1, count: 128)
    for (index, character) in charset.enumerated() {
      result[Int(character)] = Int8(index)
    }
    return result
  }()

  static func encode(humanReadablePart: String, data: Data) throws -> String {
    let normalizedPrefix = humanReadablePart.lowercased()
    let prefixBytes = Array(normalizedPrefix.utf8)
    guard !prefixBytes.isEmpty,
      prefixBytes.allSatisfy({ (33...126).contains($0) })
    else {
      throw Bech32Error.invalidHumanReadablePart
    }

    let payload = try convertBits(Array(data), from: 8, to: 5, pad: true)
    let checksum = createChecksum(prefix: prefixBytes, payload: payload)
    let encodedBytes = prefixBytes + [separator] + (payload + checksum).map { charset[Int($0)] }
    guard encodedBytes.count <= maximumEncodedLength else {
      throw Bech32Error.invalidLength
    }
    return String(decoding: encodedBytes, as: UTF8.self)
  }

  static func decode(_ value: String) throws -> Bech32Payload {
    let (humanReadablePart, dataValues) = try verifiedParts(of: value)
    return Bech32Payload(
      humanReadablePart: humanReadablePart,
      data: Data(try convertBits(dataValues, from: 5, to: 8, pad: false))
    )
  }

  /// The prefix of a value whose checksum is right. A Lightning invoice
  /// (BOLT 11) keeps its data in 5-bit groups that need not fill whole bytes,
  /// so `decode` refuses most of them.
  static func humanReadablePart(of value: String) throws -> String {
    try verifiedParts(of: value).humanReadablePart
  }

  /// The prefix and the 5-bit data groups, without the checksum they passed.
  private static func verifiedParts(
    of value: String
  ) throws -> (humanReadablePart: String, dataValues: [UInt8]) {
    let bytes = Array(value.utf8)
    guard bytes.count >= 8, bytes.count <= maximumEncodedLength else {
      throw Bech32Error.invalidLength
    }
    guard bytes.allSatisfy({ (33...126).contains($0) }) else {
      throw Bech32Error.invalidCharacter
    }

    let hasLowercase = bytes.contains { (97...122).contains($0) }
    let hasUppercase = bytes.contains { (65...90).contains($0) }
    guard !(hasLowercase && hasUppercase) else {
      throw Bech32Error.mixedCase
    }

    let normalizedBytes = Array(value.lowercased().utf8)
    guard let separatorIndex = normalizedBytes.lastIndex(of: separator) else {
      throw Bech32Error.missingSeparator
    }
    guard separatorIndex > normalizedBytes.startIndex else {
      throw Bech32Error.invalidHumanReadablePart
    }

    let payloadStart = normalizedBytes.index(after: separatorIndex)
    guard normalizedBytes.distance(from: payloadStart, to: normalizedBytes.endIndex) >= checksumLength else {
      throw Bech32Error.checksumTooShort
    }

    let prefixBytes = Array(normalizedBytes[..<separatorIndex])
    var encodedPayload: [UInt8] = []
    encodedPayload.reserveCapacity(normalizedBytes.count - payloadStart)
    for character in normalizedBytes[payloadStart...] {
      guard Int(character) < decodedCharacters.count else {
        throw Bech32Error.invalidCharacter
      }
      let decoded = decodedCharacters[Int(character)]
      guard decoded >= 0 else {
        throw Bech32Error.invalidCharacter
      }
      encodedPayload.append(UInt8(decoded))
    }

    guard polymod(expand(prefixBytes) + encodedPayload) == 1 else {
      throw Bech32Error.invalidChecksum
    }

    return (
      String(decoding: prefixBytes, as: UTF8.self),
      Array(encodedPayload.dropLast(checksumLength))
    )
  }

  private static func createChecksum(prefix: [UInt8], payload: [UInt8]) -> [UInt8] {
    let values = expand(prefix) + payload + [UInt8](repeating: 0, count: checksumLength)
    let checksum = polymod(values) ^ 1
    return (0..<checksumLength).map { index in
      UInt8((checksum >> UInt32(5 * (checksumLength - 1 - index))) & 31)
    }
  }

  private static func expand(_ prefix: [UInt8]) -> [UInt8] {
    prefix.map { $0 >> 5 } + [0] + prefix.map { $0 & 31 }
  }

  private static func polymod(_ values: [UInt8]) -> UInt32 {
    var checksum: UInt32 = 1
    for value in values {
      let highBits = checksum >> 25
      checksum = ((checksum & 0x01ff_ffff) << 5) ^ UInt32(value)
      for index in generators.indices where ((highBits >> UInt32(index)) & 1) == 1 {
        checksum ^= generators[index]
      }
    }
    return checksum
  }

  private static func convertBits(
    _ values: [UInt8],
    from sourceWidth: Int,
    to destinationWidth: Int,
    pad: Bool
  ) throws -> [UInt8] {
    let destinationMask = (1 << destinationWidth) - 1
    let maximumAccumulator = (1 << (sourceWidth + destinationWidth - 1)) - 1
    var accumulator = 0
    var bitCount = 0
    var result: [UInt8] = []

    for value in values {
      guard Int(value) >> sourceWidth == 0 else {
        throw Bech32Error.invalidDataValue
      }
      accumulator = ((accumulator << sourceWidth) | Int(value)) & maximumAccumulator
      bitCount += sourceWidth
      while bitCount >= destinationWidth {
        bitCount -= destinationWidth
        result.append(UInt8((accumulator >> bitCount) & destinationMask))
      }
    }

    if pad {
      if bitCount > 0 {
        result.append(UInt8((accumulator << (destinationWidth - bitCount)) & destinationMask))
      }
    } else {
      guard bitCount < sourceWidth,
        ((accumulator << (destinationWidth - bitCount)) & destinationMask) == 0
      else {
        throw Bech32Error.invalidPadding
      }
    }

    return result
  }
}

enum NIP19Entity: String, CaseIterable, Sendable {
  case publicKey = "npub"
  case privateKey = "nsec"
  case note = "note"
  case profile = "nprofile"
  case event = "nevent"
  case address = "naddr"
  case relay = "nrelay"

  fileprivate var requiresThirtyTwoBytePayload: Bool {
    self == .publicKey || self == .privateKey || self == .note
  }
}

struct NIP19Payload: Equatable, Sendable {
  let entity: NIP19Entity
  let data: Data
}

enum NIP19Error: Error, Equatable, LocalizedError {
  case unsupportedPrefix(String)
  case invalidPayload(NIP19Entity)
  case malformedTLV

  var errorDescription: String? {
    switch self {
    case .unsupportedPrefix(let prefix): "Unsupported NIP-19 prefix: \(prefix)."
    case .invalidPayload(let entity): "Invalid payload for \(entity.rawValue)."
    case .malformedTLV: "The NIP-19 TLV payload is truncated."
    }
  }
}

enum NIP19Codec {
  static func encode(_ entity: NIP19Entity, data: Data) throws -> String {
    try validate(data, for: entity)
    return try Bech32Codec.encode(humanReadablePart: entity.rawValue, data: data)
  }

  static func encode(_ entity: NIP19Entity, bytes: [UInt8]) throws -> String {
    try encode(entity, data: Data(bytes))
  }

  static func decode(_ value: String) throws -> NIP19Payload {
    let decoded = try Bech32Codec.decode(value)
    guard let entity = NIP19Entity(rawValue: decoded.humanReadablePart) else {
      throw NIP19Error.unsupportedPrefix(decoded.humanReadablePart)
    }
    try validate(decoded.data, for: entity)
    return NIP19Payload(entity: entity, data: decoded.data)
  }

  private static func validate(_ data: Data, for entity: NIP19Entity) throws {
    if entity.requiresThirtyTwoBytePayload {
      guard data.count == 32 else {
        throw NIP19Error.invalidPayload(entity)
      }
      return
    }

    guard !data.isEmpty else {
      throw NIP19Error.invalidPayload(entity)
    }
    var index = data.startIndex
    while index < data.endIndex {
      guard data.distance(from: index, to: data.endIndex) >= 2 else {
        throw NIP19Error.malformedTLV
      }
      let lengthIndex = data.index(after: index)
      let valueStart = data.index(after: lengthIndex)
      let valueLength = Int(data[lengthIndex])
      guard let valueEnd = data.index(valueStart, offsetBy: valueLength, limitedBy: data.endIndex) else {
        throw NIP19Error.malformedTLV
      }
      index = valueEnd
    }
  }
}
