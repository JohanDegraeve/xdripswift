import CoreData
import Foundation

/// Supplies the saved-source evidence needed to create or remove a Standby binding.
@MainActor protocol DirectWatchSingleLinkPhone: AnyObject {
    static func readSelection(
        for peripheralID: NSManagedObjectID, in context: NSManagedObjectContext,
        watchID: String, readActiveSensor: () -> Sensor?
    ) -> DirectWatchPolicyControls.Binding?
}

@MainActor final class DirectWatchLibre2Phone: DirectWatchSingleLinkPhone {
    static func readSelection(
        for peripheralID: NSManagedObjectID, in context: NSManagedObjectContext,
        watchID: String, readActiveSensor: () -> Sensor?
    ) -> DirectWatchPolicyControls.Binding? {
        let libre2 = try? context.existingObject(with: peripheralID) as? Libre2
        return binding(for: libre2, sensor: readActiveSensor(), watchID: watchID)
    }

    private static func binding(
        for libre2: Libre2?, sensor: Sensor?, watchID: String
    ) -> DirectWatchPolicyControls.Binding? {
        guard UserDefaults.standard.isMaster, let libre2, !libre2.isDeleted, !libre2.isInserted,
              !libre2.blePeripheral.isDeleted,
              let serial = libre2.blePeripheral.sensorSerialNumber, !serial.isEmpty,
              let sensor, !sensor.isDeleted, sensor.endDate == nil, !sensor.id.isEmpty else { return nil }
        return .init(watchID: watchID, deviceID: serial, sensorSessionID: sensor.id)
    }

    static func canPrepare(for peripheralID: NSManagedObjectID, manager: BluetoothPeripheralManaging?) -> Bool {
        guard let manager, let associated = activePeripheral(manager: manager) else { return false }
        return associated.blePeripheral.shouldconnect && associated.objectID == peripheralID
    }

    private static func activePeripheral(manager: BluetoothPeripheralManaging) -> Libre2? {
        guard let transmitter = manager.getCGMTransmitter() as? CGMLibre2Transmitter else { return nil }
        return manager.getBluetoothPeripheral(for: transmitter) as? Libre2
    }
}
