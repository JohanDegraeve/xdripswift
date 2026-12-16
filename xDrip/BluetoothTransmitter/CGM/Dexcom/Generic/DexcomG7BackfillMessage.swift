import Foundation

public struct DexcomG7BackfillMessage: Equatable {

    public let calculatedValue: Double
    
    public let timeStamp: Date
    
    let timeStampSincePairing: UInt32
    let state: UInt8
    private let glucose: UInt16?
    private let trend: Double?
    let glucoseIsDisplayOnly: Bool

    var isUsable: Bool {
        (state == 0x06 || state == 0x07 || state == 0x0E) && !glucoseIsDisplayOnly && (12...501).contains(calculatedValue)
    }

    init?(data: Data, sensorStartDate: Date) {
        //    0 1 2  3  4 5  6  7  8
        //   TTTTTT    BGBG SS    TR
        //   45a100 00 9600 06 0f fc

        guard data.count == 9 else {
            return nil
        }

        timeStampSincePairing = data[0..<3].toInt()
        state = data[6]
        
        // Anchor history to the same fixed session date as live readings. Using Date()
        // with a previously received age shifts history when backfill arrives later.
        timeStamp = sensorStartDate.addingTimeInterval(TimeInterval(timeStampSincePairing))

        let glucoseBytes = data[4..<6].to(UInt16.self)

        glucoseIsDisplayOnly = data[7] & 0x10 != 0
        if glucoseBytes != 0xffff {
            glucose = glucoseBytes & 0xfff
            calculatedValue = Double(glucose!)
        } else {
            glucose = nil
            calculatedValue = 0
        }

        if data[8] == 0x7f {
            trend = nil
        } else {
            trend = Double(Int8(bitPattern: data[8])) / 10
        }

    }


}


/// Backfill uses the sensor clock and the five-minute grid of the latest live sample.
struct DexcomG7BackfillRequest: Equatable {
    static let sampleInterval = 5 * 60
    static let historySlotCount = 24 * 60 * 60 / sampleInterval
    static let historyDuration = TimeInterval(historySlotCount * sampleInterval)
    static let maxSamplesPerRequest = 24
    private static let boundaryPadding = 90

    let start: UInt32
    let end: UInt32
    let slots: [Int]

    var data: Data {
        Self.encode(start: start, end: end)
    }

    static func encode(start: UInt32, end: UInt32) -> Data {
        var request = Data([0x59])
        for counter in [start, end] {
            var value = counter.littleEndian
            withUnsafeBytes(of: &value) { request.append(contentsOf: $0) }
        }
        return request
    }

    static func next(liveAge: Int, liveDate: Date, historyStartAge: Int, storedDates: [Date],
                     coolingDown: Set<Int>, sampleLimit: Int = maxSamplesPerRequest) -> Self? {
        let earliest = max(historyStartAge, liveAge - Int(historyDuration))
        guard liveAge >= earliest + sampleInterval else { return nil }

        // Match storage's half-cycle overlap window. Request padding is narrower so one request
        // does not include neighbouring live slots that storage already holds.
        let slotTolerance = Double(sampleInterval) / 2
        let filledOffsets = Set(storedDates.compactMap { date -> Int? in
            let elapsed = liveDate.timeIntervalSince(date)
            guard elapsed > slotTolerance, elapsed <= historyDuration + slotTolerance else { return nil }
            return Int((elapsed / Double(sampleInterval)).rounded())
        })

        let lastOffset = (liveAge - earliest) / sampleInterval
        let missingOffsets = Set((1...lastOffset).filter { offset in
            let age = liveAge - offset * sampleInterval
            let slot = (age + sampleInterval / 2) / sampleInterval
            return !filledOffsets.contains(offset) && !coolingDown.contains(slot)
        })
        guard let newestMissing = missingOffsets.min(), let oldestMissing = missingOffsets.max() else { return nil }

        // At the retention boundary, recover the oldest readings while the sensor still holds them.
        let oldestIsExpiring = earliest == liveAge - Int(historyDuration) && lastOffset - oldestMissing < 12
        let first = oldestIsExpiring ? oldestMissing : newestMissing
        let step = oldestIsExpiring ? -1 : 1
        var last = first
        var slots = [Int]()
        for offset in stride(from: first, through: oldestIsExpiring ? 1 : lastOffset, by: step) {
            guard missingOffsets.contains(offset), slots.count < max(1, sampleLimit) else { break }
            let age = liveAge - offset * sampleInterval
            slots.append((age + sampleInterval / 2) / sampleInterval)
            last = offset
        }
        let newest = liveAge - min(first, last) * sampleInterval
        let oldest = liveAge - max(first, last) * sampleInterval
        return Self(start: UInt32(max(earliest, oldest - boundaryPadding)),
                    end: UInt32(newest + boundaryPadding), slots: slots)
    }
}
