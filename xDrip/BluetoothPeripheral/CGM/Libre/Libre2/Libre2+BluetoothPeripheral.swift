import Foundation

extension Libre2: BluetoothPeripheral {
    
    func bluetoothPeripheralType() -> BluetoothPeripheralType {
        return usesGen2 ? .Libre2Gen2Type : .Libre2Type
    }
    
}
