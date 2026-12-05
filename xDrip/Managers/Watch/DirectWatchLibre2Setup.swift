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
        return DirectWatchDetailSetup(sectionID: "libre-2", link: .singleLink(
            readStatus: { watchManager.singleLink.watchStandbyStatus(for: peripheralID, canPrepare: canPrepare()) },
            updateStandby: { _ = try await watchManager.singleLink.updateWatchStandby($0, for: peripheralID, canPrepare: canPrepare) }
        ), readingStatus: nil)
    }
}
