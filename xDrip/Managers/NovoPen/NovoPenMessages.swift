import Foundation

struct NovoPenDose: Equatable {
    static let validFlags = 0x0800_0000
    private static let maxUnitValue = 60.0

    let relativeTime: Int
    let date: Date
    let units: Double
    let flags: Int

    func isValid(now: Date = Date()) -> Bool {
        units > 0 && units < 100
            && flags == Self.validFlags
            && date < now
            && date > now.addingTimeInterval(-365 * 24 * 3600)
    }

    static func parse(_ reader: inout NovoPenByteReader, eventRelativeTime: Int, now: Date) throws -> NovoPenDose {
        let relativeTime = try reader.u32()
        let date = now.addingTimeInterval(-Double(eventRelativeTime - relativeTime))
        let rawUnits = try reader.u32()
        var units = -1.0
        if rawUnits & 0xFFFF_0000 == 0xFF00_0000 {
            units = Double(rawUnits & 0xFFFF) / 10
            if units > maxUnitValue { units = -1 }
        }
        let flags = try reader.u32()
        return NovoPenDose(relativeTime: relativeTime, date: date, units: units, flags: flags)
    }
}

enum NovoPenApduType: Int {
    case associationRequest = 0xE200
    case associationResponse = 0xE300
    case releaseRequest = 0xE400
    case releaseResponse = 0xE500
    case abort = 0xE600
    case presentation = 0xE700
}

struct NovoPenApdu {
    let type: NovoPenApduType

    static func encode(type: NovoPenApduType, payload: [UInt8]) -> [UInt8] {
        var writer = NovoPenByteWriter()
        writer.u16(type.rawValue)
        writer.indexed(payload)
        return writer.bytes
    }

    static func parse(_ reader: inout NovoPenByteReader) throws -> NovoPenApdu? {
        guard let type = NovoPenApduType(rawValue: try reader.u16()) else { return nil }
        _ = try reader.u16()
        return NovoPenApdu(type: type)
    }
}

struct NovoPenDataApdu {
    var invokeId = 0
    var choice = 0

    static func encode(invokeId: Int, choice: Int, payload: [UInt8]) -> [UInt8] {
        var writer = NovoPenByteWriter()
        writer.u16(payload.count + 6)
        writer.u16(invokeId)
        writer.u16(choice)
        writer.indexed(payload)
        return writer.bytes
    }

    static func parse(_ reader: inout NovoPenByteReader) throws -> NovoPenDataApdu {
        _ = try reader.u16()
        let invokeId = try reader.u16()
        let choice = try reader.u16()
        _ = try reader.u16()
        return NovoPenDataApdu(invokeId: invokeId, choice: choice)
    }
}

struct NovoPenAttribute {
    static let systemId = 2436
    static let model = 2344
    static let productSpecification = 2349
    static let metricStoreCapacityCount = 2369
    static let metricStoreUsageCount = 2372
    static let numberOfSegments = 2385
    static let segmentUsageCount = 2427
    static let relativeTime = 2447
    static let unitCode = 2454
    static let segmentMap = 2638

    let type: Int
    let bytes: [UInt8]

    var integerValue: Int {
        var reader = NovoPenByteReader(bytes)
        switch bytes.count {
        case 4: return (try? reader.u32()) ?? -1
        case 2: return (try? reader.u16()) ?? -1
        default: return -1
        }
    }

    static func parse(_ reader: inout NovoPenByteReader) throws -> NovoPenAttribute {
        let type = try reader.u16()
        let length = try reader.u16()
        return NovoPenAttribute(type: type, bytes: try reader.take(length))
    }
}

struct NovoPenApoepElement {
    static let protocolId = 20601
    static let systemTypeManager = 0x8000_0000

    var version = 0
    var encoding = 0
    var nomenclature = 0
    var functional = 0
    var systemType = 0
    var systemId: [UInt8] = []
    var configId = 0
    var recMode = 0
    var olistCount = 0
    var olistLength = 0

    static func parse(_ bytes: [UInt8]) throws -> NovoPenApoepElement {
        var reader = NovoPenByteReader(bytes)
        var element = NovoPenApoepElement()
        element.version = try reader.u32()
        element.encoding = try reader.u16()
        element.nomenclature = try reader.u32()
        element.functional = try reader.u32()
        element.systemType = try reader.u32()
        element.systemId = try reader.indexedBytes()
        element.configId = try reader.u16()
        element.recMode = try reader.u32()
        element.olistCount = try reader.u16()
        element.olistLength = try reader.u16()
        return element
    }

    func encode() -> [UInt8] {
        var writer = NovoPenByteWriter()
        writer.u32(version)
        writer.u16(encoding)
        writer.u32(nomenclature)
        writer.u32(functional)
        writer.u32(systemType)
        writer.indexed(systemId)
        writer.u16(configId)
        writer.u32(recMode)
        writer.u16(olistCount)
        writer.u16(olistLength)
        return writer.bytes
    }
}

struct NovoPenAssociationRequest {
    let apoep: NovoPenApoepElement?
    let protocolId: Int

    var isValid: Bool {
        protocolId == NovoPenApoepElement.protocolId && apoep?.systemId.count == 8
    }

    static func parse(_ reader: inout NovoPenByteReader) throws -> NovoPenAssociationRequest {
        _ = try reader.u32()
        let elements = try reader.u16()
        _ = try reader.u16()
        var protocolId = 0
        var apoep: NovoPenApoepElement?
        for _ in 0..<elements {
            protocolId = try reader.u16()
            let bytes = try reader.indexedBytes()
            if protocolId == NovoPenApoepElement.protocolId {
                apoep = try NovoPenApoepElement.parse(bytes)
            }
        }
        return NovoPenAssociationRequest(apoep: apoep, protocolId: protocolId)
    }

    func encodeResponse() -> [UInt8] {
        var element = apoep ?? NovoPenApoepElement()
        element.recMode = 0
        element.configId = 0
        element.systemType = NovoPenApoepElement.systemTypeManager
        element.olistCount = 0
        element.olistLength = 0

        var writer = NovoPenByteWriter()
        writer.u16(3)
        writer.u16(NovoPenApoepElement.protocolId)
        writer.indexed(element.encode())
        return NovoPenApdu.encode(type: .associationResponse, payload: writer.bytes)
    }
}

struct NovoPenConfiguration {
    static let internationalUnit = 5472

    var id = -1
    var handle = -1
    var numberOfSegments = -1
    var totalStoredEntries = -1
    var unitCode = -1

    var isAsExpected: Bool {
        unitCode == Self.internationalUnit && numberOfSegments >= 0 && totalStoredEntries >= 0
    }

    static func parse(_ reader: inout NovoPenByteReader) throws -> NovoPenConfiguration? {
        let id = try reader.u16()
        let count = try reader.u16()
        _ = try reader.u16()
        var configuration: NovoPenConfiguration?
        for _ in 0..<count {
            _ = try reader.u16()
            let handle = try reader.u16()
            let attributeCount = try reader.u16()
            _ = try reader.u16()
            for _ in 0..<attributeCount {
                if configuration == nil {
                    configuration = NovoPenConfiguration(id: id, handle: handle)
                }
                let attribute = try NovoPenAttribute.parse(&reader)
                switch attribute.type {
                case NovoPenAttribute.numberOfSegments: configuration?.numberOfSegments = attribute.integerValue
                case NovoPenAttribute.metricStoreUsageCount: configuration?.totalStoredEntries = attribute.integerValue
                case NovoPenAttribute.unitCode: configuration?.unitCode = attribute.integerValue
                default: break
                }
            }
        }
        return configuration
    }
}

struct NovoPenEventReport {
    static let configurationNotification = 3356
    static let segmentDataNotification = 3361

    var handle = -1
    var instance = -1
    var index = -1
    var count = -1
    var doses: [NovoPenDose] = []
    var configuration: NovoPenConfiguration?

    static func parse(_ reader: inout NovoPenByteReader, now: Date) throws -> NovoPenEventReport? {
        var report = NovoPenEventReport()
        report.handle = try reader.u16()
        let relativeTime = try reader.u32()
        let eventType = try reader.u16()
        _ = try reader.u16()

        switch eventType {
        case segmentDataNotification:
            report.instance = try reader.u16()
            report.index = try reader.u32()
            report.count = try reader.u32()
            _ = try reader.u16()
            _ = try reader.u16()
            for _ in 0..<report.count {
                report.doses.append(try NovoPenDose.parse(&reader, eventRelativeTime: relativeTime, now: now))
            }
            return report
        case configurationNotification:
            report.configuration = try NovoPenConfiguration.parse(&reader)
            return report
        default:
            return nil
        }
    }
}

struct NovoPenSegmentEntry {
    var otype = 0
    var metricType = 0
    var val1 = 0
}

struct NovoPenSegmentInfo {
    var instanceNumber = 0
    var usage = -1
    var entries: [NovoPenSegmentEntry]?
    var isProcessed = false

    var isTypical: Bool {
        guard usage >= 0, let entries, entries.count == 3 else { return false }
        let expected = [(13313, 2646), (13314, 2662), (61440, 2662)]
        return zip(entries, expected).allSatisfy { $0.otype == $1.0 && $0.metricType == 130 && $0.val1 == $1.1 }
    }

    static func parseMap(_ bytes: [UInt8]) throws -> [NovoPenSegmentEntry] {
        var reader = NovoPenByteReader(bytes)
        _ = try reader.u16()
        let count = try reader.u16()
        _ = try reader.u16()
        var entries: [NovoPenSegmentEntry] = []
        for _ in 0..<count {
            var entry = NovoPenSegmentEntry()
            _ = try reader.u16()
            entry.metricType = try reader.u16()
            entry.otype = try reader.u16()
            _ = try reader.u16()
            _ = try reader.u16()
            let length = try reader.u16()
            if length == 4 {
                entry.val1 = try reader.u16()
                _ = try reader.u16()
            } else {
                _ = try reader.take(length)
            }
            entries.append(entry)
        }
        return entries
    }

    static func parse(_ reader: inout NovoPenByteReader) throws -> NovoPenSegmentInfo {
        var info = NovoPenSegmentInfo()
        info.instanceNumber = try reader.u16()
        let count = try reader.u16()
        _ = try reader.u16()
        for _ in 0..<count {
            let attribute = try NovoPenAttribute.parse(&reader)
            switch attribute.type {
            case NovoPenAttribute.segmentMap: info.entries = try parseMap(attribute.bytes)
            case NovoPenAttribute.segmentUsageCount: info.usage = attribute.integerValue
            default: break
            }
        }
        return info
    }
}

struct NovoPenSegmentInfoList {
    var items: [NovoPenSegmentInfo] = []

    var isTypical: Bool { items.count == 1 && items.allSatisfy(\.isTypical) }
    var nextUnprocessed: NovoPenSegmentInfo? { items.first { !$0.isProcessed } }

    mutating func markProcessed(_ instance: Int) {
        for index in items.indices where items[index].instanceNumber == instance {
            items[index].isProcessed = true
        }
    }

    static func parse(_ reader: inout NovoPenByteReader) throws -> NovoPenSegmentInfoList {
        let count = try reader.u16()
        _ = try reader.u16()
        var list = NovoPenSegmentInfoList()
        for _ in 0..<count {
            list.items.append(try NovoPenSegmentInfo.parse(&reader))
        }
        return list
    }
}

struct NovoPenSpecification {
    var serial: String?

    static func parse(_ bytes: [UInt8]) throws -> NovoPenSpecification {
        var reader = NovoPenByteReader(bytes)
        let count = try reader.u16()
        _ = try reader.u16()
        var specification = NovoPenSpecification()
        for _ in 0..<count {
            let type = try reader.u16()
            _ = try reader.u16()
            let value = try reader.indexedString()
            if type == 1 { specification.serial = value }
        }
        return specification
    }
}

struct NovoPenOperationContext {
    var specification: NovoPenSpecification?
    var model: String?
    var eventReport: NovoPenEventReport?
    var configuration: NovoPenConfiguration?
    var transferTrigger: (segmentId: Int, responseCode: Int)?
    var segmentInfoList: NovoPenSegmentInfoList?
    var associationRequest: NovoPenAssociationRequest?
    var apduType: NovoPenApduType?
    var invokeId = -1

    var isError: Bool { apduType == nil || apduType == .abort }
    var wantsRelease: Bool { apduType == .releaseRequest }
}

enum NovoPenMessage {
    private static let confirmedEventReport = 0x0101
    private static let confirmedAction = 0x0107
    private static let simpleGet = 0x0103
    private static let confirmedActionChosen = 0x0207
    private static let simpleConfirmedEventReport = 0x0201
    private static let getChosen = 0x0203
    private static let segmentGetInfo = 0x0C0D
    private static let segmentTriggerTransfer = 0x0C1C
    private static let storeHandle = 0x100

    struct ParsedMessage {
        let length: Int
        let isUsable: Bool
        let isClosed: Bool
    }

    // Updates the context from a received payload
    static func parse(_ payload: [UInt8], into context: inout NovoPenOperationContext, now: Date) throws -> ParsedMessage {
        let length = payload.count
        guard length >= 4 else { return ParsedMessage(length: length, isUsable: true, isClosed: false) }
        var reader = NovoPenByteReader(payload)
        guard let apdu = try NovoPenApdu.parse(&reader) else {
            return ParsedMessage(length: length, isUsable: false, isClosed: false)
        }
        context.apduType = apdu.type
        let result = ParsedMessage(length: length, isUsable: true, isClosed: apdu.type == .releaseResponse)

        guard apdu.type == .associationRequest || apdu.type == .presentation else { return result }

        if apdu.type == .associationRequest {
            context.associationRequest = try NovoPenAssociationRequest.parse(&reader)
            return result
        }

        let data = try NovoPenDataApdu.parse(&reader)
        context.invokeId = data.invokeId

        switch data.choice {
        case confirmedActionChosen:
            _ = try reader.u16()
            let actionType = try reader.u16()
            _ = try reader.u16()
            if actionType == segmentGetInfo {
                context.segmentInfoList = try NovoPenSegmentInfoList.parse(&reader)
            } else if actionType == segmentTriggerTransfer {
                context.transferTrigger = (try reader.u16(), try reader.u16())
            }
        case confirmedEventReport:
            if let report = try NovoPenEventReport.parse(&reader, now: now) {
                context.eventReport = report
                if let configuration = report.configuration {
                    context.configuration = configuration
                }
            }
        case getChosen, simpleGet:
            _ = try reader.u16()
            let count = try reader.u16()
            _ = try reader.u16()
            for _ in 0..<count {
                let attribute = try NovoPenAttribute.parse(&reader)
                switch attribute.type {
                case NovoPenAttribute.productSpecification:
                    context.specification = try NovoPenSpecification.parse(attribute.bytes)
                case NovoPenAttribute.model:
                    var modelReader = NovoPenByteReader(attribute.bytes)
                    var parts: [String] = []
                    while modelReader.remaining > 0 {
                        parts.append(try modelReader.indexedString())
                    }
                    context.model = parts.joined(separator: " ")
                default:
                    break
                }
            }
        default:
            break
        }
        return result
    }

    private static func presentation(invokeId: Int, choice: Int, payload: [UInt8]) -> [UInt8] {
        NovoPenApdu.encode(
            type: .presentation,
            payload: NovoPenDataApdu.encode(invokeId: invokeId, choice: choice, payload: payload)
        )
    }

    static func acceptConfiguration(_ context: NovoPenOperationContext) -> [UInt8]? {
        guard let configuration = context.configuration else { return nil }
        var writer = NovoPenByteWriter()
        writer.u16(0)
        writer.u32(0)
        writer.u16(NovoPenEventReport.configurationNotification)
        writer.u16(4)
        writer.u16(configuration.id)
        writer.u16(0)
        return presentation(invokeId: context.invokeId, choice: simpleConfirmedEventReport, payload: writer.bytes)
    }

    static func askInformation(_ context: NovoPenOperationContext) -> [UInt8]? {
        guard context.configuration != nil, let handle = context.eventReport?.handle else { return nil }
        var writer = NovoPenByteWriter()
        writer.u16(handle)
        writer.u16(0)
        writer.u16(0)
        return presentation(invokeId: context.invokeId, choice: simpleGet, payload: writer.bytes)
    }

    private static func action(_ context: NovoPenOperationContext, type: Int, parameters: [UInt8]) -> [UInt8]? {
        guard context.configuration != nil else { return nil }
        var writer = NovoPenByteWriter()
        writer.u16(storeHandle)
        writer.u16(type)
        writer.indexed(parameters)
        return presentation(invokeId: context.invokeId, choice: confirmedAction, payload: writer.bytes)
    }

    static func requestSegmentInfo(_ context: NovoPenOperationContext) -> [UInt8]? {
        var parameters = NovoPenByteWriter()
        parameters.u16(1)
        parameters.u16(2)
        parameters.u16(0)
        return action(context, type: segmentGetInfo, parameters: parameters.bytes)
    }

    static func requestTransfer(_ context: NovoPenOperationContext, segment: Int) -> [UInt8]? {
        var parameters = NovoPenByteWriter()
        parameters.u16(segment)
        return action(context, type: segmentTriggerTransfer, parameters: parameters.bytes)
    }

    static func confirmTransfer(_ context: NovoPenOperationContext, instance: Int, index: Int, count: Int) -> [UInt8]? {
        guard context.configuration != nil else { return nil }
        var writer = NovoPenByteWriter()
        writer.u16(storeHandle)
        writer.u32(0xFFFF_FFFF)
        writer.u16(NovoPenEventReport.segmentDataNotification)
        writer.u16(12)
        writer.u16(instance)
        writer.u16(0)
        writer.u16(index)
        writer.u16(0)
        writer.u16(count)
        writer.u8(0)
        writer.u8(0x80)
        return presentation(invokeId: context.invokeId, choice: simpleConfirmedEventReport, payload: writer.bytes)
    }

    static func associationResponse(_ context: NovoPenOperationContext) -> [UInt8]? {
        context.associationRequest?.encodeResponse()
    }

    static var releaseResponse: [UInt8] {
        NovoPenApdu.encode(type: .releaseResponse, payload: [0, 0])
    }

    static var releaseRequest: [UInt8] {
        NovoPenApdu.encode(type: .releaseRequest, payload: [0, 0])
    }
}
