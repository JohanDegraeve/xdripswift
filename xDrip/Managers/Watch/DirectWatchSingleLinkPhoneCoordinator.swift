import CoreData
import Foundation
import OSLog
import WatchConnectivity

/// Coordinates the phone side of Standby with the policy and the selected sensor provider.
final class DirectWatchSingleLinkPhoneCoordinator: @unchecked Sendable {
    private let session: WCSession
    private let coreDataManager: CoreDataManager
    private let sensorsAccessor: SensorsAccessor
    private let singleLinkPhone: any DirectWatchSingleLinkPhone.Type

    private let watchSelectionLock = NSLock()
    private var watchSelectionGeneration = UUID()
    @MainActor private var updatingWatchStandby = false

    init(
        session: WCSession, coreDataManager: CoreDataManager, sensorsAccessor: SensorsAccessor,
        singleLinkPhone: any DirectWatchSingleLinkPhone.Type
    ) {
        self.session = session
        self.coreDataManager = coreDataManager
        self.sensorsAccessor = sensorsAccessor
        self.singleLinkPhone = singleLinkPhone
    }

    func invalidateWatchSelection() {
        watchSelectionLock.withLock { watchSelectionGeneration = UUID() }
    }

    @MainActor private var canExchangeWatchStandby: Bool {
        session.activationState == .activated && session.isReachable
    }

    @MainActor func watchStandbyStatus(
        for peripheralID: NSManagedObjectID, canPrepare: Bool
    ) -> (policy: DirectWatchSingleLinkPolicy.PhoneStatus, canExchange: Bool) {
        let canExchange = canExchangeWatchStandby
        let status: DirectWatchSingleLinkPolicy.PhoneStatus
        do {
            let standby = try DirectWatchSettings.loadWatchStandby()
            status = DirectWatchSingleLinkPolicy.phoneStatus(
                selectedBinding: readStandbySelection(for: peripheralID).binding, standby: standby,
                canPrepareBinding: canExchange && canPrepare, isBusy: updatingWatchStandby
            )
        } catch {
            status = DirectWatchSingleLinkPolicy.phoneStatus(
                selectedBinding: nil, standby: nil, canPrepareBinding: false, isBusy: false
            )
        }
        return (status, canExchange)
    }

    @MainActor func updateWatchStandby(
        _ action: DirectWatchSingleLinkPolicy.StandbyAction, for peripheralID: NSManagedObjectID,
        canPrepare: @MainActor () -> Bool
    ) async throws -> Bool {
        typealias Policy = DirectWatchSingleLinkPolicy

        func readSelection() -> (binding: DirectWatchPolicyControls.Binding?, generation: UUID) {
            let current = readStandbySelection(for: peripheralID)
            return (action == .prepare && !canPrepare() ? nil : current.binding, current.generation)
        }

        let selection = readSelection()
        guard !updatingWatchStandby, canExchangeWatchStandby,
              let binding = selection.binding else { throw Policy.StandbyError.unavailable }
        let current = try DirectWatchSettings.loadWatchStandby()
        let revision = max(Date.now.timeIntervalSince1970, (current?.id.revision ?? 0).nextUp)
        guard revision.isFinite else { throw DirectWatchSingleLinkPolicy.StandbyError.unavailable }
        let candidate = DirectWatchPolicyControls.Standby.ID(binding: binding, generation: UUID(), revision: revision)
        updatingWatchStandby = true
        defer {
            updatingWatchStandby = false
            NotificationCenter.default.post(name: DirectWatchSettings.statusChanged, object: nil)
        }

        return try await DirectWatchSingleLinkPolicy.updateWatchStandby(
            action, candidate: candidate, current: current, canExchange: canExchangeWatchStandby,
            readSelection: readSelection,
            save: { standby in
                try self.watchSelectionLock.withLock {
                    guard self.watchSelectionGeneration == selection.generation else {
                        throw DirectWatchSingleLinkPolicy.StandbyError.unconfirmed
                    }
                    try DirectWatchSettings.saveWatchStandby(standby)
                }
                self.publishWatchStandbyStatus()
            },
            exchange: { action, id in
                let request = try DirectWatchMessages.StandbyRequest(action: action, id: id)
                guard self.canExchangeWatchStandby,
                      self.watchSelectionLock.withLock({ self.watchSelectionGeneration == selection.generation }) else {
                    throw DirectWatchSingleLinkPolicy.StandbyError.unavailable
                }
                return try await withCheckedThrowingContinuation { continuation in
                    self.session.sendMessage(request.payload, replyHandler: { reply in
                        continuation.resume(returning: request.receipt(in: reply))
                    }, errorHandler: { continuation.resume(throwing: $0) })
                }
            }
        )
    }

    @MainActor private func readStandbySelection(
        for peripheralID: NSManagedObjectID
    ) -> (binding: DirectWatchPolicyControls.Binding?, generation: UUID) {
        let generation = watchSelectionLock.withLock { watchSelectionGeneration }
        guard let watchID = selectedStandbyWatchID, !peripheralID.isTemporaryID else { return (nil, generation) }
        let binding = singleLinkPhone.readSelection(for: peripheralID, in: coreDataManager.mainManagedObjectContext,
                                                    watchID: watchID, readActiveSensor: { sensorsAccessor.fetchActiveSensor() })
        guard watchSelectionLock.withLock({ watchSelectionGeneration == generation }) else { return (nil, generation) }
        return (binding, generation)
    }

    private var selectedStandbyWatchID: String? {
        guard WCSession.isSupported(), session.activationState == .activated, session.isPaired, session.isWatchAppInstalled,
              let directory = session.watchDirectoryURL, directory.isFileURL else { return nil }
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).resolvingSymlinksInPath().path
        let path = directory.resolvingSymlinksInPath().path
        // Use a container-relative path when available so a container move preserves the identifier.
        let identifierPath = path.hasPrefix(home + "/") ? String(path.dropFirst(home.count + 1)) : path
        return identifierPath.sha256()
    }

    func publishWatchStandbyStatus() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: DirectWatchSettings.statusChanged, object: nil)
        }
    }
}
