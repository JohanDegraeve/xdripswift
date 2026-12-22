import Foundation
import os

/// The NFC patch identifies the protocol independently of the sensor's market.
struct Libre2SensorIdentification {
    private static let libre2Family: UInt8 = 3
    private static let firstGen2SecurityVersion: UInt8 = 9

    let patchInfo: Data
    let usesGen2: Bool
    let modelName: String
    let securityVersion: UInt8
    let regionCode: UInt8
    let marketHint: String?

    init?(patchInfo: Data) {
        guard patchInfo.count == 6 || patchInfo.count == 8 else { return nil }
        let bytes = Array(patchInfo)
        guard bytes[2] >> 4 == Self.libre2Family else { return nil }

        self.patchInfo = Data(patchInfo)
        securityVersion = bytes[2] & 0x0F
        regionCode = bytes[3]
        usesGen2 = securityVersion >= Self.firstGen2SecurityVersion

        if usesGen2 {
            // DiaBLE documents these signatures. Other Gen 2 patches can still pair
            // without an exact Libre 2 or Libre 2 Plus model name.
            // https://github.com/gui-dos/DiaBLE/blob/main/DiaBLE/Libre.swift
            switch Array(bytes.prefix(4)) {
            case [0x2B, 0x0A, 0x3A, 0x08]:
                modelName = "Libre 2 Plus"
                marketHint = String(localized: "Latin American variant")
            case [0x2C, 0x0A, 0x3A, 0x02]:
                modelName = "Libre 2 Plus"
                marketHint = nil
            case [0x2B, 0x0A, 0x39, 0x08]:
                modelName = "Libre 2"
                marketHint = String(localized: "Variant reported in Russia")
            case [0x2B, 0x0A, 0x39, 0x02]:
                modelName = "Libre 2"
                marketHint = nil
            default:
                modelName = "Libre 2/2 Plus"
                marketHint = nil
            }
        } else {
            marketHint = nil
            switch LibreSensorType.type(patchInfo: patchInfo.hexEncodedString()) {
            case .libre2, .libre2C5, .libre27FNonPlus: modelName = "Libre 2"
            case .libre2C6, .libre27F, .libre284: modelName = "Libre 2 Plus"
            default: modelName = "Libre 2/2 Plus"
            }
        }
    }

    var generation: Int { usesGen2 ? 2 : 1 }

    var legacyRadioType: LibreSensorType { legacyModel ?? .libre2 }

    var needsFullLegacyCRC: Bool { !usesGen2 && legacyModel == nil }

    private var legacyModel: LibreSensorType? {
        switch LibreSensorType.type(patchInfo: patchInfo.hexEncodedString()) {
        case .libre2, .libre2C5, .libre2C6, .libre27F, .libre27FNonPlus, .libre284:
            return LibreSensorType.type(patchInfo: patchInfo.hexEncodedString())
        default:
            return nil
        }
    }

    var supportsGen1Activation: Bool { !usesGen2 && !needsFullLegacyCRC && regionCode == 0x01 && securityVersion <= 1 }

    var diagnosticType: String { "\(modelName) Gen \(generation)" }

    var troubleshootingSource: TroubleshootingLogSource {
        if usesGen2 { return modelName == "Libre 2 Plus" ? .libre2PlusGen2 : .libre2Gen2 }
        guard regionCode == 0x01 else { return .libre2 }
        return modelName == "Libre 2 Plus" ? .libre2PlusEU : .libre2EU
    }

    func serialNumber(uid: Data) -> String? {
        let type: LibreSensorType = usesGen2 ? .libre2 : legacyModel ?? .libre2
        return LibreSensorSerialNumber(withUID: uid, with: type)?.serialNumber
    }

    var regionName: String? {
        // The region byte can represent several markets.
        // https://github.com/gui-dos/DiaBLE/blob/main/DiaBLE/Sensor.swift
        switch regionCode {
        case 0x01: return String(localized: "Europe")
        case 0x02: return String(localized: "United States")
        case 0x04: return String(localized: "Canada / Australia")
        case 0x08: return String(localized: "Rest of World")
        default: return nil
        }
    }

    var regionDescription: String? {
        guard let regionName else { return nil }
        guard let marketHint else { return regionName }
        return "\(regionName) (\(marketHint))"
    }

    var logDescription: String {
        let region = String(format: "0x%02X", regionCode)
        let market = regionName.map { " (\($0))" } ?? ""
        let variant = marketHint.map { ", \($0)" } ?? ""
        let prefix = Data(patchInfo.prefix(4)).hexEncodedString().uppercased()
        return "\(diagnosticType), security version \(securityVersion), region \(region)\(market)\(variant), patch prefix \(prefix)"
    }
}

public enum LibreSensorType: String {
    
    // Libre 1
    case libre1 = "DF"
    
    case libre1A2 = "A2"
    
    case libre2 = "9D"
    
    case libre2C5 = "C5"
    
    case libre2C6 = "C6" // EU Libre 2 Plus (May 2024)
    
    case libre27F = "7F" // EU Libre 2 Plus (May 2025)

    case libre27FNonPlus = "7F30" // EU Libre 2 (May 2025), source: https://github.com/gui-dos/DiaBLE

    case libre284 = "84" // EU Libre 2 Plus (November 2026)
    
    case libreUS = "E5"
    
    case libreUSE6 = "E6"
   
    case libreProH = "70"
    
    var description: String {
        
        switch self {
            
        case .libre1:
            return "Libre 1"
            
        case .libre1A2:
            return "Libre 1 A2"
            
        case .libre2:
            return "Libre 2 EU"
            
        case .libre2C5:
            return "Libre 2 EU C5"
            
        case .libre2C6:
            return "Libre 2 Plus EU C6"
            
        case .libre27F:
            return "Libre 2 Plus EU 7F"

        case .libre27FNonPlus:
            return "Libre 2 EU 7F"

        case .libre284:
            return "Libre 2 Plus EU 84"
            
        case .libreUS:
            return "Libre US"
            
        case .libreUSE6:
            return "Libre US E6"
            
        case .libreProH:
            return "Libre PRO H"

        }
        
    }

    /// True when the sensor's FRAM uses the Libre 2 encryption handled by PreLibre2.
    var requiresLibre2Decryption: Bool {
        switch self {
        case .libre2, .libre2C5, .libre2C6, .libre27F, .libre27FNonPlus, .libre284, .libreUS, .libreUSE6:
            return true

        case .libre1, .libre1A2, .libreProH:
            return false
        }
    }

    /// These Libre 2 sensors advertise the MAC address returned by NFC as their Bluetooth name.
    var usesMacAddressAsBluetoothName: Bool {
        switch self {
        case .libre27F, .libre27FNonPlus, .libre284:
            return true

        default:
            return false
        }
    }
    
    /// decrypts for libre2 and libreUs,
    func decryptIfPossibleAndNeeded(rxBuffer:inout Data, headerLength: Int, log: OSLog?, patchInfo: String?, uid: [UInt8]) -> Bool {
        
        // index of last byte to process
        let rxBufferEnd = headerLength + 344 - 1
        
        // rxBuffer size should be at least headerLength + 344, if not don't further process
        guard rxBuffer.count >= headerLength + 344 else {
            return false
        }
        
        // decrypt if libre2 or libreUS
        if requiresLibre2Decryption {
            
            var libreData = rxBuffer.subdata(in: headerLength..<(rxBufferEnd + 1))

            if let info = patchInfo?.hexadecimal() {
                
                if let log = log {
                    trace("    decrypting libre data", log: log, category: ConstantsLog.categoryLibreSensorType, type: .info)
                }
                
                libreData = Data(PreLibre2.decryptFRAM(uid, Array(info), Array(libreData)))
                
            } else {
                
                return false
                
            }
            
            // replace 344 bytes to Decrypted data
            rxBuffer.replaceSubrange(headerLength..<(rxBufferEnd + 1), with: libreData)
            
            return true

        }
        
        return false
        
    }
    
    /// checks crc if needed for the sensor type
    func crcIsOk(rxBuffer:inout Data, headerLength: Int, log: OSLog?) -> Bool {
        
        guard Crc.LibreCrc(data: &rxBuffer, headerOffset: headerLength, libreSensorType: self) else {
            
            if let log = log {
                trace("    in crcIsOk, CRC check failed", log: log, category: ConstantsLog.categoryCGMBubble, type: .info)
            }
            
            return false
        }

        return true

    }

    /// - reads the sensor type from patchInfo and returns the matching Libre type
    /// - if patchInfo = nil, then returnvalue is Libre1
    /// - if first byte is unknown, then returns nil
    static func type(patchInfo: String?) -> LibreSensorType? {
        
        guard let patchInfo = patchInfo else {return .libre1}
        
        guard let patchInfoBytes = Data(hexadecimalString: patchInfo), let sensorType = patchInfoBytes.first else {return nil}
        
        switch sensorType {
            
        case 0xDF:
            return .libre1
            
        case 0xA2:
            return .libre1A2
            
        case 0x9D:
            return .libre2
            
        case 0xC5:
            return .libre2C5 // new Libre 2 EU type (May 2023)
            
        case 0xC6:
            return .libre2C6 // new Libre 2 Plus EU type (May 2024)
            
        case 0x7F:
            // The low nibble of the third patch-info byte differentiates the two 7F sensors.
            // 7F 0E 30 01 is Libre 2 and 7F 0E 31 01 is Libre 2 Plus. Both use the same
            // Libre 2 encryption and MAC-address BLE discovery. See:
            // https://github.com/JohanDegraeve/xdripswift/issues/714
            // https://github.com/JohanDegraeve/xdripswift/pull/720
            guard patchInfoBytes.count >= 3 else {
                // Preserve the previous Plus classification if incomplete patch info is received.
                return .libre27F
            }

            return patchInfoBytes[2] & 0x0F == 0 ? .libre27FNonPlus : .libre27F

        case 0x84:
            return .libre284
            
        case 0xE5:
            return .libreUS
            
        case 0xE6:
            return .libreUSE6
            
        case 0x70:
            return .libreProH

        default:
            return nil
            
        }
            
    }
    
    /// maximum sensor age in days, nil if no maximum
    func maxSensorAgeInDays() -> Double? {
        
        switch self {
        
        case .libre1:
            return 14.5
            
        case .libre1A2:
            return 14.5

        case .libre2, .libre2C5, .libre27FNonPlus:
            return 14.5
            
        case .libre2C6, .libre27F, .libre284:
            return 15.5

        case .libreUS, .libreUSE6:
            return nil

        case .libreProH:
            return 14

        }
        
    }
    

    
}
