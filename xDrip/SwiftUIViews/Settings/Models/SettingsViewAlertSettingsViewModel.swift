import Foundation
import AVFoundation

fileprivate enum Setting:Int, CaseIterable {
    
    /// alert types
    case alertTypes = 0
    
    /// alerts
    case alerts = 1
    
    /// volume test for sound played by soundPlayer
    case volumeTestSoundPlayer = 2
    
    /// volume test for sound play in iOS notification
    case volumeTestiOSSound = 3

    /// Controls iOS notifications for flatline and temporary sensor issues.
    /// Home banners remain available. Terminal failures use the main Alerts screen setting.
    case sensorHealthNotifications = 4

    /// Selects the oversized picker for snoozing an active alarm.
    case preferLargeSnoozeScreen = 5

    /// Lowest volume used for alarms played by the app.
    case alarmMinimumVolume = 6

    /// Rings alarms that override mute as Apple alarms.
    case appleAlarms = 7
    
}

/// Lets a row redraw its section once an answer that iOS gives later has been stored.
private final class SectionReload {
    var reload: (() -> Void)?
}

enum AlertSettingsRowGroup {
    case alertTypes
    case alerts
    case sensorHealth
    case volumeTests
}

/// conforms to SettingsViewModelProtocol for all alert settings in the first sections screen
struct SettingsViewAlertSettingsViewModel:SettingsViewModelProtocol {

    private let rowGroup: AlertSettingsRowGroup
    private let sectionReload = SectionReload()

    init(rowGroup: AlertSettingsRowGroup = .alertTypes) {
        self.rowGroup = rowGroup
    }
    
    // MARK: - Native SwiftUI rows

    func settingsSectionTitle() -> String? {
        switch rowGroup {
        case .alertTypes, .alerts:
            return nil
        case .sensorHealth:
            return nil
        case .volumeTests:
            return Texts_SettingsView.volumeTestsSectionTitle
        }
    }

    func settingsSectionFooter() -> String? {
        switch rowGroup {
        case .alertTypes:
            return Texts_SettingsView.alertTypesSectionFooter
        case .alerts:
            guard AppleAlarmManager.isAvailable else { return Texts_SettingsView.alertsSectionFooter }
            return Texts_SettingsView.alertsSectionFooter + "\n\n" + Texts_SettingsView.appleAlarmsFooter
        case .sensorHealth:
            return Texts_SettingsView.sensorHealthNotificationsFooter
        case .volumeTests:
            return nil
        }
    }

    func settingsRows(sectionID: Int) -> [SettingsRow] {
        switch rowGroup {
        case .alertTypes:
            return [
                nativeSettingsRow(id: "alerts.alertTypes", index: Setting.alertTypes.rawValue, sectionID: sectionID)
            ]
        case .alerts:
            return [
                nativeSettingsRow(id: "alerts.alerts", index: Setting.alerts.rawValue, sectionID: sectionID),
                // Keep this presentation preference beside the Alarms destination it affects.
                nativeSettingsRow(
                    id: "alerts.preferLargeSnoozeScreen",
                    index: Setting.preferLargeSnoozeScreen.rawValue,
                    sectionID: sectionID
                ),
                alarmMinimumVolumeRow(sectionID: sectionID),
                nativeSettingsRow(id: "alerts.appleAlarms", index: Setting.appleAlarms.rawValue, sectionID: sectionID, isVisible: AppleAlarmManager.isAvailable)
            ]
        case .sensorHealth:
            return [
                nativeSettingsRow(
                    id: "alerts.sensorHealthNotifications",
                    index: Setting.sensorHealthNotifications.rawValue,
                    sectionID: sectionID
                )
            ]
        case .volumeTests:
            return [
                volumeTestRow(id: "alerts.volumeTestiOSSound", index: Setting.volumeTestiOSSound.rawValue, sectionID: sectionID, symbolName: "bell"),
                volumeTestRow(id: "alerts.volumeTestSoundPlayer", index: Setting.volumeTestSoundPlayer.rawValue, sectionID: sectionID, symbolName: "bell.slash")
            ]
        }
    }

    /// Minimum alarm volume choices in percent. 0 leaves the system volume alone.
    private static let alarmMinimumVolumeOptions = Array(stride(from: 0, through: 100, by: 10))

    /// Builds the minimum alarm volume row.
    private func alarmMinimumVolumeRow(sectionID: Int) -> SettingsRow {
        var row = nativeSettingsRow(id: "alerts.alarmMinimumVolume", index: Setting.alarmMinimumVolume.rawValue, sectionID: sectionID)
        row.control = .menu(
            options: {
                Self.alarmMinimumVolumeOptions.map {
                    SettingsMenuOption(title: $0 == 0 ? Texts_Common.disabled : "\($0)%", isSelected: $0 == UserDefaults.standard.alarmMinimumVolume)
                }
            },
            selectOption: { index in
                guard Self.alarmMinimumVolumeOptions.indices.contains(index) else { return }
                UserDefaults.standard.alarmMinimumVolume = Self.alarmMinimumVolumeOptions[index]
            }
        )
        return row
    }

    /// Builds the volume-test rows as visible action rows while keeping the original
    /// selection logic below. These rows play a sound immediately, so they should
    /// look tappable instead of reading like passive settings values.
    private func volumeTestRow(id: String, index: Int, sectionID: Int, symbolName: String) -> SettingsRow {
        var row = nativeSettingsRow(id: id, index: index, sectionID: sectionID)
        row.icon = SettingsIcon(symbolName: symbolName, color: .accentColor)
        row.titleColor = .accentColor
        return row
    }


    func storeMessageHandler(messageHandler: ((String, String) -> Void)) {
        // this ViewModel does need to send back messages to the viewcontroller asynchronously
    }
    
    func completeSettingsViewRefreshNeeded(index: Int) -> Bool {
        return false
    }
        
    func isEnabled(index: Int) -> Bool {
        return true
    }

    func settingsToggle(index: Int) -> SettingsToggleControl? {
        switch Setting(rawValue: index) {
        case .sensorHealthNotifications:
            return SettingsToggleControl(
                isOn: { UserDefaults.standard.sensorHealthNotificationsEnabled },
                setIsOn: { UserDefaults.standard.sensorHealthNotificationsEnabled = $0 }
            )
        case .preferLargeSnoozeScreen:
            return SettingsToggleControl(
                isOn: { UserDefaults.standard.preferLargeSnoozeScreen },
                setIsOn: { UserDefaults.standard.preferLargeSnoozeScreen = $0 }
            )
        case .appleAlarms:
            return SettingsToggleControl(
                isOn: { UserDefaults.standard.appleAlarmsEnabled },
                setIsOn: { [sectionReload] isOn in
                    // iOS may first ask the user to allow alarms, so the switch is redrawn once the answer is stored.
                    Task { @MainActor in
                        await AppleAlarmManager.shared.setEnabled(isOn)
                        sectionReload.reload?()
                    }
                }
            )
        default:
            return nil
        }
    }
    
    func onRowSelect(index: Int) -> SettingsSelectedRowAction {
        guard let setting = Setting(rawValue: index) else { fatalError("Unexpected Setting in SettingsViewAlertSettingsViewModel onRowSelect") }

        switch setting {
        case .alertTypes:
            return .performSegue(withIdentifier: SettingsSegueIdentifier.settingsToAlertTypeSettings.rawValue, sender: nil)
        case .alerts:
            return .performSegue(withIdentifier: SettingsSegueIdentifier.settingsToAlertSettings.rawValue, sender: nil)
        case .sensorHealthNotifications:
            return .nothing
        case .preferLargeSnoozeScreen:
            return .nothing
        case .alarmMinimumVolume, .appleAlarms:
            return .nothing
            
        case .volumeTestSoundPlayer:
            
            // here the volume of the soundplayer will be tested.
            // soundplayer is used for alerts with override mute = on, except for missed reading alerts or any other delayed alert
            
            // create a soundplayer
            let soundPlayer = SoundPlayer()
            
            // start playing the xdripalert.aif
            soundPlayer.playSound(soundFileName: "xdripalert.aif", minimumVolume: Float(UserDefaults.standard.alarmMinimumVolume) / 100)
            
            return SettingsSelectedRowAction.showInfoText(title: Texts_Common.warning, message: Texts_SettingsView.volumeTestSoundPlayerExplanation, actionHandler: {
                
                // user clicked ok, which will close the pop up and also player should stop playing
                soundPlayer.stopPlaying()
                
            })
            
        case .volumeTestiOSSound:

            // here the iOS sound volume will be tested.
            // this volume is used for alerts with override mute = off, and for missed reading alerts
            // we use a notification for that with sound = xdripalert.aif
            // The app is in the foreground  now (otherwise user wouldn't be able to select this option)
            //    the RootViewController is conforming to UNUserNotificationCenterDelegate. As soon as notification content is added to uNUserNotificationCenter, the function userNotificationCenter willPresent will be called. There the completionHandler with .sound is called, which will cause the sound to be played
            
            // define and set the content
            let content = UNMutableNotificationContent()
            // body and title will not be shown, because app is in the foreground
            content.body = "will not be shown"
            content.title = "will not be shown"
            // sound
            content.sound = UNNotificationSound.init(named: UNNotificationSoundName.init("xdripalert.aif"))
            // notification request
            let notificationRequest = UNNotificationRequest(identifier: ConstantsNotifications.notificationIdentifierForVolumeTest, content: content, trigger: nil)
            // Add Request to User Notification Center
            UNUserNotificationCenter.current().add(notificationRequest)
            
            return SettingsSelectedRowAction.showInfoText(title: Texts_Common.warning, message: Texts_SettingsView.volumeTestiOSSoundExplanation, actionHandler: nil)
            
        }
    }
    
    func storeRowReloadClosure(rowReloadClosure: ((Int) -> Void)) {}

    func storeSectionReloadClosure(sectionReloadClosure: @escaping (() -> Void)) {
        sectionReload.reload = sectionReloadClosure
    }
    
    func sectionTitle() -> String? {
        return Texts_SettingsView.sectionTitleAlerting
    }
    
    func numberOfRows() -> Int {
        return Setting.allCases.count
    }

    
    func settingsRowText(index: Int) -> String {
        guard let setting = Setting(rawValue: index) else { fatalError("Unexpected Setting in SettingsViewAlertSettingsViewModel onRowSelect") }
        
        switch setting {
            
        case .alertTypes:
            return Texts_SettingsView.labelAlertTypes
        case .alerts:
            return Texts_SettingsView.labelAlerts
        case .sensorHealthNotifications:
            return Texts_SettingsView.sensorHealthNotifications
        case .preferLargeSnoozeScreen:
            return Texts_SettingsView.preferLargeSnoozeScreen
        case .alarmMinimumVolume:
            return Texts_SettingsView.alarmMinimumVolume
        case .appleAlarms:
            return Texts_SettingsView.appleAlarms
            
        case .volumeTestSoundPlayer:
            return Texts_SettingsView.volumeTestSoundPlayer
            
        case .volumeTestiOSSound:
            return Texts_SettingsView.volumeTestiOSSound
            
        }
    }
    
    func accessoryType(index: Int) -> SettingsAccessory {
        
        guard let setting = Setting(rawValue: index) else { fatalError("Unexpected Section") }
        
        switch setting {

        case .alertTypes, .alerts:
            
            return .disclosure

        case .sensorHealthNotifications, .preferLargeSnoozeScreen, .alarmMinimumVolume, .appleAlarms:
            return .none
            
        case .volumeTestSoundPlayer, .volumeTestiOSSound:
            
            return .none
            
        }
        
    }
    
    func detailedText(index: Int) -> String? {
        return nil
    }
    
}
