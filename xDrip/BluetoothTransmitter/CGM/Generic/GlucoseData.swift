import Foundation

/// glucose,
public class GlucoseData {
    
    var timeStamp:Date

    var glucoseLevelRaw:Double

    var backfilledAt: Date?
    // Capture the collection path before batching or phone/Watch delivery can delay it.
    // Backfill may merge with a live value, but does not confirm a second live collector.
    var isHistoricalCollection: Bool
    /// The sensor didn't send this minute in this frame. It is from an earlier frame, found by comparing values, or was calculated
    /// from its neighbours. Both can be wrong, and a later frame can have the real value.
    var isReconstructed = false
    var valueIsFromWatch = false
    var watchReceivedAt: Date?
    var watchCollectedAt: Date?
    var watchNightscoutOwned = false
    var watchDexcomShareOwned = false
    /// Only for a reading of an automatic handoff.
    var automaticWatchIDPrefix: String?
    #if os(iOS)
    var watchAdjustment: WatchReadingAdjustment?
    /// The Watch used an adjustment that the user has changed on the iPhone since then.
    var hasOutdatedWatchAdjustment = false
    #endif

    init(timeStamp:Date, glucoseLevelRaw:Double, backfilledAt: Date? = nil) {
        
        self.timeStamp = timeStamp
        
        self.glucoseLevelRaw = glucoseLevelRaw

        self.backfilledAt = backfilledAt
        self.isHistoricalCollection = backfilledAt != nil
        
    }
    
    func fillsHistoricalGap(for transmitterType: CGMTransmitterType, slotCutoff: Date) -> Bool {
        if transmitterType == .Libre3 || (transmitterType == .Libre2 && valueIsFromWatch) {
            return isHistoricalCollection
        }
        return timeStamp <= slotCutoff
    }

    var description: String {
        
        return "timeStamp = " + timeStamp.description(with: .current) + ", glucoseLevelRaw = " + glucoseLevelRaw.description
        
    }
    
}
