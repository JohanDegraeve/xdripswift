import Foundation

/// Resolves Dexcom setup inputs from the selected peripheral and its existing transmitter.
struct DirectWatchDexcomSetup {
    let transmitterID: String
    var family: DirectWatchTransmitterFamily = .g6
    private let isAnubis: Bool
    private let phoneSlot: UInt8
    private let nativeGlucose: Bool
    private var pairingCode: String? = nil
    private var deviceName: String? = nil

    static func resolve(
        for peripheral: BluetoothPeripheral?, deviceName: @autoclosure () -> String,
        transmitterForG6: (DexcomG5) -> CGMG5Transmitter?
    ) -> Self? {
        if let g7 = peripheral as? DexcomG7, let id = g7.blePeripheral.transmitterId,
           g7.blePeripheral.shouldconnect, !g7.useOtherApp {
            let code = g7.sensorCode
            return Self(transmitterID: id, family: .g7, isAnubis: false, phoneSlot: g7.effectiveDexcomG7BluetoothSlot().rawValue,
                        nativeGlucose: code?.count == 4 && code?.allSatisfy(\.isNumber) == true,
                        pairingCode: code, deviceName: deviceName())
        }
        guard let g6 = peripheral as? DexcomG5, let id = g6.blePeripheral.transmitterId,
              g6.blePeripheral.shouldconnect, g6.isAnubis || id.hasPrefix("8") else { return nil }
        let transmitter = transmitterForG6(g6)
        return Self(transmitterID: id, isAnubis: g6.isAnubis, phoneSlot: g6.effectiveDexcomG6BluetoothSlot().rawValue,
                    nativeGlucose: transmitter.map { $0.isWebOOPEnabled() || $0.overruleIsWebOOPEnabled() } ?? false)
    }

    var context: DirectWatchSetupContext {
        let availableSlots = family.availableSlots(isAnubis: isAnubis).filter { $0 != phoneSlot }
        return DirectWatchSetupContext(
            options: (1...3).map { option(for: $0, isAvailable: availableSlots.contains(UInt8($0)), isSaved: false) },
            defaultOption: [3, 1, 2].first { availableSlots.contains(UInt8($0)) } ?? 1,
            optionsTitle: TextsDirectWatch.bluetoothSlot, optionsAdvice: TextsDirectWatch.separateSlots,
            pairingGuidance: TextsDirectWatch.pairingGuidance, uploadServices: [.nightscout, .dexcomShare],
            unavailableReason: nativeGlucose ? nil : TextsDirectWatch.nativeRequired,
            missingSensorReason: TextsDirectWatch.startSensor, noOptionReason: TextsDirectWatch.noSlot,
            savedOption: { configuration in
                guard let configuration, configuration.transmitterID == transmitterID,
                      configuration.transmitterFamily == family else { return nil }
                return option(for: Int(configuration.slot), isAvailable: availableSlots.contains(configuration.slot), isSaved: true)
            },
            addConnection: addConnection(for:sensorStart:isMgDl:low:high:)
        )
    }

    private func option(for slot: Int, isAvailable: Bool, isSaved: Bool) -> DirectWatchSetupContext.Option {
        let title: String
        let guidance: String
        let confirmation: DirectWatchSetupContext.Confirmation?
        switch slot {
        case 1:
            title = TextsDirectWatch.slotMedical
            guidance = TextsDirectWatch.slotMedicalDetail
            confirmation = .init(title: TextsDirectWatch.medicalSlot, message: TextsDirectWatch.medicalWarning,
                                 actionTitle: TextsDirectWatch.confirmUnusedSlot)
        case 2:
            title = TextsDirectWatch.slotMobile
            guidance = TextsDirectWatch.slotMobileDetail
            confirmation = nil
        default:
            title = family == .g7 ? TextsDirectWatch.slotWatch : TextsDirectWatch.slotAnubis
            guidance = family == .g7 ? TextsDirectWatch.recommendedWatch
                : isAnubis ? TextsDirectWatch.recommendedTransmitter : TextsDirectWatch.anubisOnly
            confirmation = family == .g7 && slot == 3
                ? .init(title: TextsDirectWatch.watchSlot, message: TextsDirectWatch.watchSlotWarning,
                        actionTitle: TextsDirectWatch.confirmUnusedSlot) : nil
        }
        return .init(id: slot, title: title,
                     detail: isSaved ? TextsDirectWatch.usedWatch : slot == Int(phoneSlot) ? TextsDirectWatch.usedPhone : guidance,
                     isAvailable: isAvailable, confirmation: isSaved ? nil : confirmation)
    }

    private func addConnection(for option: Int, sensorStart: Date, isMgDl: Bool, low: Double, high: Double) -> Bool {
        guard let slot = UInt8(exactly: option) else { return false }
        let configuration = DirectWatchConfiguration(transmitterID: transmitterID, slot: slot, isAnubis: isAnubis,
                                                     sensorStartDate: sensorStart, isMgDl: isMgDl, low: low, high: high,
                                                     family: family, pairingCode: pairingCode, deviceName: deviceName)
        guard configuration.isValid() else { return false }
        return DirectWatchSettings.addConnection(configuration, phoneSlot: phoneSlot)
    }
}
