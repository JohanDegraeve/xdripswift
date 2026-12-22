//
//  CareSensReading.swift
//  xdrip
//

import Foundation

enum CareSensMeterLabel {
    static func serialNumber(from payload: String) -> String? {
        var payload = payload
        if payload.hasPrefix("]d2") { payload.removeFirst(3) }
        if payload.hasPrefix("\u{001D}") { payload.removeFirst() }
        let gtinStart = payload.hasPrefix("(01)") ? 4 : 2
        guard payload.hasPrefix("01") || payload.hasPrefix("(01)"), payload.count > gtinStart + 14 else { return nil }

        let fields = payload.dropFirst(gtinStart)
        guard fields.prefix(14).allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }

        let production = fields.dropFirst(14)
        let serialPrefix = production.hasPrefix("(21)") ? "(21)" : "21"
        guard production.hasPrefix(serialPrefix) else { return nil }
        let serial = production.dropFirst(serialPrefix.count).prefix { $0 != "\u{001D}" && $0 != "(" }
        guard (4...20).contains(serial.count), serial.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return String(serial)
    }

    static func matches(_ name: String, serial: String) -> Bool {
        name.caseInsensitiveCompare("CareSens " + serial.suffix(4)) == .orderedSame
    }
}

struct CareSensReading: Identifiable {
    let sequence: UInt16
    let date: Date
    let meterDate: Data
    let type: TreatmentType
    let value: Double
    let qualifier: String?

    var id: String {
        "\(sequence)|\(meterDate.base64EncodedString())"
    }

    func importDate(at syncDate: Date) -> Date? {
        guard date.timeIntervalSince(syncDate) <= 5 * 60 else { return nil }
        return min(date, syncDate)
    }

    func isPending(after sequence: UInt16?, deferred: Set<String>) -> Bool {
        guard let sequence else { return true }
        return self.sequence > sequence || deferred.contains(id)
    }

}

extension TreatmentType {
    func measurementValueText(_ value: Double, qualifier: String?) -> String {
        if let qualifier, value <= 0 { return qualifier }
        let number = self == .Ketones
            ? value.formatted(.number.precision(.fractionLength(1)).grouping(.never))
            : value.mgDlToMmolAndToString(mgDl: UserDefaults.standard.bloodGlucoseUnitIsMgDl)
        return qualifier.map { "\($0) \(number)" } ?? number
    }

    func measurementUnitText(_ value: Double, qualifier: String?) -> String? {
        qualifier != nil && value <= 0 ? nil : unit()
    }
}

/// Decodes the Bluetooth Glucose Service and the CareSens ketone measurement context.
/// See the Bluetooth SIG Glucose Service and Tidepool Uploader's Bluetooth LE driver.
struct CareSensRecords {
    enum TransferError: Error {
        case invalidPacket
        case missingContext
        case incomplete
        case unsupportedKetoneUnits
    }

    private struct Measurement {
        let sequence: UInt16
        let date: Date
        let meterDate: Data
        let concentration: UInt16?
        let usesMolarUnits: Bool
        let hasContext: Bool
        let isControlSolution: Bool
        let status: UInt16
    }

    private struct Context: Equatable {
        let isKetone: Bool
    }

    // Keep the measurements and their context separate until the record request completes.
    private var measurements: [UInt16: Measurement] = [:]
    private var contexts: [UInt16: Context] = [:]
    private let timeZone: TimeZone

    init(timeZone: TimeZone = .current) {
        self.timeZone = timeZone
    }

    var recordCount: Int { measurements.count }

    var lastSequence: UInt16? { measurements.keys.max() }

    func recordIdentifier(for sequence: UInt16) -> String? {
        measurements[sequence]?.meterDate.base64EncodedString()
    }

    mutating func addMeasurement(_ packet: Data) throws {
        let bytes = Array(packet)
        guard bytes.count >= 10 else { throw TransferError.invalidPacket }
        let flags = bytes[0]
        let sequence = Self.word(bytes, at: 1)
        let hasOffset = flags & 0x01 != 0
        let hasConcentration = flags & 0x02 != 0
        let hasStatus = flags & 0x08 != 0
        let concentrationIndex = hasOffset ? 12 : 10
        let statusIndex = concentrationIndex + (hasConcentration ? 3 : 0)
        guard bytes.count == statusIndex + (hasStatus ? 2 : 0),
              let baseDate = Self.date(Array(bytes[3..<10]), timeZone: timeZone) else {
            throw TransferError.invalidPacket
        }

        let offset = hasOffset ? Int16(bitPattern: Self.word(bytes, at: 10)) : 0
        guard (-1440...1440).contains(offset) || offset == Int16.min else { throw TransferError.invalidPacket }
        let date = baseDate.addingTimeInterval(offset == Int16.min ? 0 : Double(offset) * 60)
        let sample = hasConcentration ? bytes[concentrationIndex + 2] : 0
        let measurement = Measurement(
            sequence: sequence,
            date: date,
            meterDate: Data(bytes[3..<concentrationIndex]),
            concentration: hasConcentration ? Self.word(bytes, at: concentrationIndex) : nil,
            usesMolarUnits: flags & 0x04 != 0,
            hasContext: flags & 0x10 != 0,
            isControlSolution: sample & 0x0F == 0x0A || sample >> 4 == 0x04,
            status: hasStatus ? Self.word(bytes, at: statusIndex) : 0
        )

        if let previous = measurements[sequence] {
            guard previous.meterDate == measurement.meterDate,
                  previous.concentration == measurement.concentration,
                  previous.usesMolarUnits == measurement.usesMolarUnits,
                  previous.hasContext == measurement.hasContext,
                  previous.isControlSolution == measurement.isControlSolution,
                  previous.status == measurement.status else { throw TransferError.invalidPacket }
            return
        }
        measurements[sequence] = measurement
    }

    mutating func addContext(_ packet: Data) throws {
        let bytes = Array(packet)
        guard bytes.count >= 3 else { throw TransferError.invalidPacket }
        let flags = bytes[0]
        let sequence = Self.word(bytes, at: 1)
        var mealIndex = 3
        if flags & 0x80 != 0 { mealIndex += 1 }
        if flags & 0x01 != 0 { mealIndex += 3 }
        let hasMeal = flags & 0x02 != 0
        guard bytes.count >= mealIndex + (hasMeal ? 1 : 0) else { throw TransferError.invalidPacket }

        // i-SENS uses meal type 6 to tag a ketone value on the glucose service.
        let context = Context(isKetone: hasMeal && bytes[mealIndex] == 6)
        if let previous = contexts[sequence], previous != context { throw TransferError.invalidPacket }
        contexts[sequence] = context
    }

    func readings() throws -> [CareSensReading] {
        try measurements.values.sorted { $0.sequence < $1.sequence }.compactMap { measurement in
            if measurement.hasContext && contexts[measurement.sequence] == nil { throw TransferError.missingContext }
            guard !measurement.isControlSolution, let concentration = measurement.concentration else { return nil }

            let isKetone = contexts[measurement.sequence]?.isKetone == true
            // The documented CareSens encoding uses tenths of a mmol/L in the glucose mg/dL field.
            guard !isKetone || !measurement.usesMolarUnits else { throw TransferError.unsupportedKetoneUnits }

            let type: TreatmentType = isKetone ? .Ketones : .BgCheck
            let unitExponent = isKetone ? 4 : (measurement.usesMolarUnits ? 3 : 5)
            let concentrationValue = Self.concentration(concentration, unitExponent: unitExponent).map {
                measurement.usesMolarUnits ? $0.mmolToMgdl() : $0
            }
            let status = measurement.status
            let value: Double
            let qualifier: String?
            if concentration == 0x07FE || status & 0x0020 != 0 || concentrationValue.map({ $0 > (isKetone ? 8 : 600) }) == true {
                qualifier = "HI"
                value = isKetone ? 8 : 600
            } else if concentration == 0x0802 || status & 0x0040 != 0 || (!isKetone && concentrationValue.map { $0 >= 0 && $0 < 10 } == true) {
                qualifier = "LO"
                // The lower glucose limit can differ between meter versions.
                value = 0
            } else {
                guard let concentrationValue, concentrationValue >= 0 else { return nil }
                qualifier = nil
                value = concentrationValue
            }

            return CareSensReading(sequence: measurement.sequence, date: measurement.date, meterDate: measurement.meterDate,
                                   type: type, value: value, qualifier: qualifier)
        }
    }

    static func date(_ bytes: [UInt8], timeZone: TimeZone = .current) -> Date? {
        guard bytes.count == 7 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        // Some i-SENS firmware reports month 13 for January when applying the time offset.
        let month = bytes[2] == 13 ? 1 : Int(bytes[2])
        let components = DateComponents(year: Int(word(bytes, at: 0)), month: month, day: Int(bytes[3]),
                                        hour: Int(bytes[4]), minute: Int(bytes[5]), second: Int(bytes[6]))
        guard (1582...9999).contains(components.year ?? 0), components.isValidDate(in: calendar) else { return nil }
        return calendar.date(from: components)
    }

    static func word(_ bytes: [UInt8], at index: Int) -> UInt16 {
        UInt16(bytes[index]) | UInt16(bytes[index + 1]) << 8
    }

    private static func concentration(_ encoded: UInt16, unitExponent: Int) -> Double? {
        guard ![0x07FE, 0x07FF, 0x0800, 0x0801, 0x0802].contains(encoded) else { return nil }
        let mantissa = Int16(bitPattern: encoded << 4) >> 4
        let exponent = Int16(bitPattern: encoded) >> 12
        return Double(mantissa) * pow(10, Double(exponent) + Double(unitExponent))
    }
}
