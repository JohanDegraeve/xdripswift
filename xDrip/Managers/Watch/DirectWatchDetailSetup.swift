import Foundation

/// Direct to Watch controls and reading status for the selected peripheral detail screen.
struct DirectWatchDetailSetup {
    enum Link {
        case dualLink(context: DirectWatchSetupContext, diagnostics: DirectWatchDualLinkSetupView.Diagnostics)
        case singleLink(
            readStatus: @MainActor () -> DirectWatchSingleLinkSetupView.Status,
            updateStandby: @MainActor (DirectWatchSingleLinkPolicy.StandbyAction) async throws -> Void,
            handoff: (@MainActor (DirectWatchPolicyControls.Direction) async throws -> Void)?,
            liveControls: DirectWatchSingleLinkSetupView.LiveControls
        )
    }

    struct ReadingStatus {
        let isEnabled: @MainActor () -> Bool
        let at: @MainActor (Date) -> DirectWatchReadingStatus
    }

    let sectionID: String
    let link: Link?
    let readingStatus: ReadingStatus?

    static func resolve(
        for peripheral: BluetoothPeripheral?, manager: BluetoothPeripheralManaging?,
        deviceName: @autoclosure () -> String, watchManager: WatchManager?
    ) -> Self? {
        guard let peripheral else { return nil }
        return DirectWatchDexcomSetup.detail(for: peripheral, manager: manager, deviceName: deviceName(), watchManager: watchManager)
            ?? DirectWatchLibre2Setup.detail(for: peripheral, manager: manager, watchManager: watchManager)
    }

    @MainActor static func listReadingStatus(
        for peripheral: BluetoothPeripheral, at date: Date, watchManager: WatchManager?
    ) -> DirectWatchReadingStatus? {
        if let status = DirectWatchLibre2Setup.readingStatus(for: peripheral, at: date, watchManager: watchManager) {
            return status == .off ? nil : status
        }
        return DirectWatchDexcomSetup.readingStatus(for: peripheral, at: date)
    }
}
