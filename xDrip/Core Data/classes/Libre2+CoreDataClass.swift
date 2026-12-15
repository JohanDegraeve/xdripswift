import Foundation
import CoreData

public class Libre2: NSManagedObject {
    
    /// sensor time in Minutes if known
    var sensorTimeInMinutes: Int?

    var detectedSensor: Libre2SensorIdentification? {
        guard let patchInfo, let detected = Libre2SensorIdentification(patchInfo: patchInfo),
              detected.usesGen2 == usesGen2 else { return nil }
        return detected
    }

    var productName: String { detectedSensor?.modelName ?? "Libre 2/2 Plus" }

    func identificationForDiagnostics() -> Libre2SensorIdentification? {
        if let detectedSensor { return detectedSensor }
        // A pre-unified Gen 2 record can lack a Core Data patch until Bluetooth
        // reconnects. Its validated Keychain pairing can identify it immediately.
        guard usesGen2, let serial = blePeripheral.sensorSerialNumber,
              let pairing = try? Libre2Gen2PairingStore.load(serial: serial) else { return nil }
        return Libre2SensorIdentification(patchInfo: pairing.patchInfo)
    }
    
    /// create Libre2
    /// - parameters:
    init(address: String, name: String, alias: String?, nsManagedObjectContext:NSManagedObjectContext, type: BluetoothPeripheralType = .Libre2Type) {
        
        let entity = NSEntityDescription.entity(forEntityName: "Libre2", in: nsManagedObjectContext)!
        
        super.init(entity: entity, insertInto: nsManagedObjectContext)
        
        blePeripheral = BLEPeripheral(address: address, name: name, alias: nil, bluetoothPeripheralType: type, nsManagedObjectContext: nsManagedObjectContext)
        usesGen2 = type == .Libre2Gen2Type
        
    }
    
    private override init(entity: NSEntityDescription, insertInto context: NSManagedObjectContext?) {
        super.init(entity: entity, insertInto: context)
    }
    
}
