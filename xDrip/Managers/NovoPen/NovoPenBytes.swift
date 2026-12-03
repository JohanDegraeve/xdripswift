import Foundation

enum NovoPenError: Error, Equatable {
    case nfcUnavailable
    case tagLost
    case unsupportedTag
    case selectionFailed
    case malformedData
    case protocolFailure(String)
    case cancelled
}

struct NovoPenByteReader {
    private let bytes: [UInt8]
    private(set) var position = 0

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    var remaining: Int { bytes.count - position }

    mutating func u8() throws -> Int {
        guard remaining >= 1 else { throw NovoPenError.malformedData }
        defer { position += 1 }
        return Int(bytes[position])
    }

    mutating func u16() throws -> Int {
        guard remaining >= 2 else { throw NovoPenError.malformedData }
        defer { position += 2 }
        return Int(bytes[position]) << 8 | Int(bytes[position + 1])
    }

    mutating func u32() throws -> Int {
        guard remaining >= 4 else { throw NovoPenError.malformedData }
        defer { position += 4 }
        return (0..<4).reduce(0) { $0 << 8 | Int(bytes[position + $1]) }
    }

    mutating func take(_ count: Int) throws -> [UInt8] {
        guard count >= 0, remaining >= count else { throw NovoPenError.malformedData }
        defer { position += count }
        return Array(bytes[position..<(position + count)])
    }

    mutating func indexedBytes() throws -> [UInt8] {
        try take(try u16())
    }

    mutating func indexedString() throws -> String {
        let text = String(decoding: try indexedBytes(), as: UTF8.self)
        return text.replacingOccurrences(of: "\0", with: "")
    }
}

struct NovoPenByteWriter {
    private(set) var bytes: [UInt8] = []

    mutating func u8(_ value: Int) {
        bytes.append(UInt8(truncatingIfNeeded: value))
    }

    mutating func u16(_ value: Int) {
        u8(value >> 8)
        u8(value)
    }

    mutating func u32(_ value: Int) {
        u16(value >> 16)
        u16(value)
    }

    mutating func append(_ other: [UInt8]) {
        bytes.append(contentsOf: other)
    }

    mutating func indexed(_ other: [UInt8]) {
        u16(other.count)
        append(other)
    }
}
