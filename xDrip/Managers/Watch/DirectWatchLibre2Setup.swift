import CoreData
import Foundation

/// Resolves Direct to Watch controls for the selected saved Libre 2.
enum DirectWatchLibre2Setup {
    static func detail(
        for peripheral: BluetoothPeripheral, manager: BluetoothPeripheralManaging?, watchManager: WatchManager?
    ) -> DirectWatchDetailSetup? {
        guard let libre2 = peripheral as? Libre2, !libre2.isDeleted, !libre2.isInserted, let watchManager else { return nil }
        let peripheralID = libre2.objectID
        let canPrepare: @MainActor () -> Bool = { [weak manager] in
            DirectWatchLibre2Phone.canPrepare(for: peripheralID, manager: manager)
        }
        let handoff: (@MainActor (DirectWatchPolicyControls.Direction) async throws -> Void)?
        if let manager {
            handoff = { [weak manager] direction in
                guard let manager else { throw DirectWatchSingleLinkPolicy.HandoffError.unavailable }
                try await watchManager.singleLink.handoffSingleLink(direction, for: peripheralID, manager: manager)
            }
        } else {
            handoff = nil
        }
        let readingStatus: @MainActor (Date) -> DirectWatchReadingStatus = {
            watchManager.singleLink.singleLinkReadingStatus(for: peripheralID, at: $0)
        }
        return DirectWatchDetailSetup(sectionID: "libre-2", link: .singleLink(
            readStatus: { watchManager.singleLink.watchStandbyStatus(for: peripheralID, canPrepare: canPrepare()) },
            updateStandby: { _ = try await watchManager.singleLink.updateWatchStandby($0, for: peripheralID, canPrepare: canPrepare) },
            handoff: handoff,
            liveControls: .init(uploadServices: DirectWatchLibre2Profile.uploadServices,
                                connectionReport: { watchManager.singleLink.singleLinkConnectionReport(for: peripheralID) },
                                isPhoneCollectionDisabled: { !libre2.blePeripheral.shouldconnect },
                                syncOverride: { watchManager.singleLink.singleLinkSyncOverride(for: peripheralID) },
                                setSyncBlocked: { watchManager.singleLink.setSingleLinkSyncBlocked($0, for: peripheralID) },
                                testing: watchManager.watchTesting(for: .singleLink(peripheralID)))
        ), readingStatus: .init(isEnabled: { readingStatus(.now) != .off }, at: readingStatus))
    }

    @MainActor static func readingStatus(
        for peripheral: BluetoothPeripheral, at date: Date, watchManager: WatchManager?
    ) -> DirectWatchReadingStatus? {
        guard let libre2 = peripheral as? Libre2 else { return nil }
        return watchManager?.singleLink.singleLinkReadingStatus(for: libre2.objectID, at: date)
    }
}
