import Foundation

protocol NovoPenTransport: AnyObject {
    func transceive(_ command: [UInt8]) async throws -> [UInt8]
}

private struct T4Reply {
    var data: [UInt8]
    var statusWord: Int

    var isOkay: Bool { statusWord == 0x9000 }

    init?(raw: [UInt8]) {
        guard raw.count >= 2 else { return nil }
        data = Array(raw.dropLast(2))
        statusWord = Int(raw[raw.count - 2]) << 8 | Int(raw[raw.count - 1])
    }
}

enum NovoPenT4Command {
    private static let applicationName: [UInt8] = [0xD2, 0x76, 0x00, 0x00, 0x85, 0x01, 0x01]
    private static let capabilityContainerId: [UInt8] = [0xE1, 0x03]
    private static let ndefFileId: [UInt8] = [0xE1, 0x04]

    static var selectApplication: [UInt8] {
        [0x00, 0xA4, 0x04, 0x00, UInt8(applicationName.count)] + applicationName + [0x00]
    }

    static var selectCapabilityContainer: [UInt8] {
        [0x00, 0xA4, 0x00, 0x0C, UInt8(capabilityContainerId.count)] + capabilityContainerId
    }

    static var selectNdefFile: [UInt8] {
        [0x00, 0xA4, 0x00, 0x0C, UInt8(ndefFileId.count)] + ndefFileId
    }

    static func readBinary(offset: Int, length: Int) -> [UInt8] {
        var writer = NovoPenByteWriter()
        writer.u8(0x00)
        writer.u8(0xB0)
        writer.u16(offset)
        writer.u8(length)
        return writer.bytes
    }

    static func updateBinary(offset: Int, bytes: [UInt8], firstFragment: Bool = false, lastFragment: Bool = false) -> [UInt8] {
        let hasLength = offset == 0 || firstFragment
        var writer = NovoPenByteWriter()
        writer.u8(0x00)
        writer.u8(0xD6)
        writer.u16(offset > 0 ? offset + 2 : 0)
        writer.u8(lastFragment ? 2 : bytes.count + (hasLength ? 2 : 0))
        if hasLength {
            writer.u16(firstFragment ? 0 : bytes.count)
        }
        if !lastFragment {
            writer.append(bytes)
        }
        return writer.bytes
    }

    static func updateCommands(for bytes: [UInt8], mtu: Int) -> [[UInt8]] {
        var commands: [[UInt8]] = []
        var offset = 0
        while offset < bytes.count {
            let chunkSize = min(bytes.count - offset, mtu - 7)
            let chunk = Array(bytes[offset..<(offset + chunkSize)])
            let isFirstOfMany = offset == 0 && offset + chunkSize < bytes.count
            commands.append(updateBinary(offset: offset, bytes: chunk, firstFragment: isFirstOfMany))
            offset += chunkSize
        }
        if commands.count > 1 {
            commands.append(updateBinary(offset: 0, bytes: bytes, lastFragment: true))
        } else if commands.isEmpty {
            commands.append(updateBinary(offset: 0, bytes: []))
        }
        return commands
    }
}

enum NovoPenPHDRecord {
    private static let typeName: [UInt8] = Array("PHD".utf8)
    private static let messageBegin = 0x80
    private static let messageEnd = 0x40
    private static let shortRecord = 0x10
    private static let idLengthPresent = 0x08
    private static let wellKnownType = 0x01

    static let emptyAcknowledgement: [UInt8] = [0xD0, 0x00, 0x00]

    static func encode(inner: [UInt8], sequence: Int) -> [UInt8] {
        var writer = NovoPenByteWriter()
        writer.u8(messageBegin | messageEnd | shortRecord | wellKnownType)
        writer.u8(typeName.count)
        writer.u8(inner.count + 1)
        writer.append(typeName)
        writer.u8((sequence & 0x0F) | 0x80)
        writer.append(inner)
        return writer.bytes
    }

    static func parse(_ bytes: [UInt8]) -> (sequence: Int, inner: [UInt8])? {
        var reader = NovoPenByteReader(bytes)
        guard let opcode = try? reader.u8(),
              (try? reader.u8()) != nil,
              let payloadLength = try? reader.u8().advanced(by: -1),
              payloadLength >= 0 else { return nil }
        var idLength = 0
        if opcode & idLengthPresent != 0 {
            guard let value = try? reader.u8() else { return nil }
            idLength = value
        }
        guard let type = try? reader.take(3), type == typeName,
              (try? reader.take(idLength)) != nil,
              let control = try? reader.u8(),
              let inner = try? reader.take(payloadLength) else { return nil }
        return (control & 0x0F, inner)
    }
}

final class NovoPenLinkLayer {
    private static let maxReadSize = 255
    private static let maxRetries = 3
    private static let retryPause: UInt64 = 50_000_000

    private let transport: NovoPenTransport
    private var maxReadLength = -1
    private var maxWriteLength = -1
    private var sequence = 0

    init(transport: NovoPenTransport) {
        self.transport = transport
    }

    private func exchange(_ command: [UInt8]) async throws -> T4Reply {
        guard let reply = T4Reply(raw: try await transport.transceive(command)) else {
            throw NovoPenError.malformedData
        }
        return reply
    }

    private func requireOkay(_ command: [UInt8]) async throws {
        guard try await exchange(command).isOkay else { throw NovoPenError.selectionFailed }
    }

    func selectNdefApplication() async throws {
        try await requireOkay(NovoPenT4Command.selectApplication)
        try await requireOkay(NovoPenT4Command.selectCapabilityContainer)

        let container = try await exchange(NovoPenT4Command.readBinary(offset: 0, length: 15))
        guard container.isOkay, container.data.count == 15 else { throw NovoPenError.selectionFailed }
        var reader = NovoPenByteReader(container.data)
        _ = try reader.u16()
        _ = try reader.u8()
        maxReadLength = try reader.u16()
        maxWriteLength = try reader.u16()

        try await requireOkay(NovoPenT4Command.selectNdefFile)
    }

    func readMessage() async throws -> [UInt8]? {
        for _ in 0..<Self.maxRetries {
            let lengthReply = try await exchange(NovoPenT4Command.readBinary(offset: 0, length: 2))
            guard lengthReply.isOkay, lengthReply.data.count == 2 else { continue }
            let length = Int(lengthReply.data[0]) << 8 | Int(lengthReply.data[1])

            var collected: [UInt8] = []
            var succeeded = true
            let chunkLimit = min(Self.maxReadSize, maxReadLength)
            var offset = 0
            while offset < length {
                let chunk = min(length - offset, chunkLimit)
                var reply = try await exchange(NovoPenT4Command.readBinary(offset: 2 + offset, length: chunk))
                var attempts = 1
                while !reply.isOkay && attempts < Self.maxRetries {
                    try await Task.sleep(nanoseconds: Self.retryPause)
                    reply = try await exchange(NovoPenT4Command.readBinary(offset: 2 + offset, length: chunk))
                    attempts += 1
                }
                guard reply.isOkay else {
                    succeeded = false
                    break
                }
                collected += reply.data
                offset += chunk
            }
            if succeeded, collected.count == length {
                return collected
            }
        }
        return nil
    }

    func writeMessage(_ message: [UInt8]) async throws {
        for command in NovoPenT4Command.updateCommands(for: message, mtu: maxWriteLength) {
            guard try await exchange(command).isOkay else { return }
        }
    }

    func readInnerPacket() async throws -> [UInt8]? {
        guard let message = try await readMessage(),
              let record = NovoPenPHDRecord.parse(message),
              record.sequence == sequence else { return nil }
        try await writeMessage(NovoPenPHDRecord.emptyAcknowledgement)
        return record.inner
    }

    func writeInnerPacket(_ inner: [UInt8]) async throws {
        sequence += 1
        let message = NovoPenPHDRecord.encode(inner: inner, sequence: sequence)
        sequence = (sequence + 1) & 0x0F
        try await writeMessage(message)
    }
}
