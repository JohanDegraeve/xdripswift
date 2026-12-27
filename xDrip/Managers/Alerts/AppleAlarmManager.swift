import Foundation
import os
#if canImport(AlarmKit)
import ActivityKit
import AlarmKit
import AppIntents
import struct SwiftUI.Color
#endif

/// An alarm handed to Apple's alarm system.
struct AppleAlarm: Equatable {
    let id: UUID
    let kind: AlertKind
    let title: String
    /// nil rings with the default alarm sound.
    let soundFileName: String?
    /// Shows a Snooze button beside Stop.
    let snoozable: Bool
    let fireDate: Date
}

/// Apple's alarm system, reduced to what the app asks of it.
@MainActor
protocol AppleAlarmSystem: AnyObject {
    var isAuthorized: Bool { get }
    func requestAuthorization() async -> Bool
    func schedule(_ alarm: AppleAlarm) async throws
    /// Every alarm the app holds, each with whether it is ringing.
    func alarms() -> [UUID: Bool]
    func stop(_ id: UUID)
    func cancel(_ id: UUID)
}

/// Rings alarms as Apple alarms, which iOS sounds like the alarms of the Clock app.
/// It holds at most one alarm for each alert kind.
@MainActor
final class AppleAlarmManager {
    /// A button on a ringing alarm.
    enum Button { case stop, snooze }

    static let shared = AppleAlarmManager(system: makeSystem())

    /// Apple alarms exist from iOS 26.
    nonisolated static var isAvailable: Bool {
        #if canImport(AlarmKit)
        if #available(iOS 26, *) { return true }
        #endif
        return false
    }

    /// Settings key for the alarm held for each alert kind. It lets a planned alarm be removed after a restart.
    nonisolated static let identifiersKey = "appleAlarmIdentifiers"

    /// iOS accepts an alarm for a moment that has passed and never rings it, so an alarm is set at least this far ahead.
    private static let leadTime: TimeInterval = 2

    private let system: AppleAlarmSystem?
    private let userDefaults: UserDefaults
    private let now: () -> Date
    private let log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryAlertManager)
    private var buttonHandler: ((Button, AlertKind) -> Void)?
    private var pendingPresses = [(Button, AlertKind)]()

    init(system: AppleAlarmSystem?, userDefaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) {
        self.system = system
        self.userDefaults = userDefaults
        self.now = now
    }

    private static func makeSystem() -> AppleAlarmSystem? {
        #if canImport(AlarmKit)
        if #available(iOS 26, *) { return AlarmKitSystem() }
        #endif
        return nil
    }

    /// The alarm held for each alert kind.
    private var identifiers: [AlertKind: UUID] {
        get {
            let stored = userDefaults.dictionary(forKey: Self.identifiersKey) as? [String: String] ?? [:]
            return Dictionary(uniqueKeysWithValues: stored.compactMap { key, value in
                guard let rawValue = Int(key), let kind = AlertKind(rawValue: rawValue), let id = UUID(uuidString: value) else { return nil }
                return (kind, id)
            })
        }
        set {
            userDefaults.set(Dictionary(uniqueKeysWithValues: newValue.map { (String($0.key.rawValue), $0.value.uuidString) }), forKey: Self.identifiersKey)
        }
    }

    // MARK: - Setting alarms

    /// Rings an alarm now. Returns false when Apple alarms cannot be used, so that the caller plays the sound itself.
    /// `onFailure` runs when iOS did not set the alarm after all.
    func ring(kind: AlertKind, title: String, soundFileName: String?, onFailure: @escaping () -> Void) -> Bool {
        set(kind: kind, title: title, soundFileName: soundFileName, afterSeconds: 0, onFailure: onFailure)
    }

    /// Plans an alarm ahead, in place of the one planned before for the same kind.
    func plan(kind: AlertKind, title: String, soundFileName: String?, afterSeconds: Int) {
        _ = set(kind: kind, title: title, soundFileName: soundFileName, afterSeconds: TimeInterval(afterSeconds), onFailure: nil)
    }

    private func set(kind: AlertKind, title: String, soundFileName: String?, afterSeconds: TimeInterval, onFailure: (() -> Void)?) -> Bool {
        guard let system, system.isAuthorized else { return false }
        remove(kind: kind)
        let id = UUID()
        identifiers[kind] = id
        Task {
            let alarm = AppleAlarm(id: id, kind: kind, title: title.isEmpty ? kind.alertTitle() : title, soundFileName: soundFileName,
                                   snoozable: kind.supportsSnooze(), fireDate: now().addingTimeInterval(max(afterSeconds, Self.leadTime)))
            var failure: String?
            do {
                try await system.schedule(alarm)
            } catch {
                failure = String(describing: error)
            }
            guard identifiers[kind] == id else {
                // The alarm was replaced or removed while iOS was setting it.
                take(id)
                return
            }
            // iOS accepts an alarm for a moment that has passed and never rings it. Such an alarm is still held, and silent.
            if failure == nil, alarm.fireDate <= now(), system.alarms()[id] == false {
                failure = "set after its moment had passed"
            }
            guard let failure else {
                trace("Apple alarm '%{public}@' set for %{public}@", log: log, category: ConstantsLog.categoryAlertManager, type: .info, kind.descriptionForLogging(), alarm.fireDate.description)
                return
            }
            trace("Apple alarm '%{public}@' not set: %{public}@", log: log, category: ConstantsLog.categoryAlertManager, type: .error, kind.descriptionForLogging(), failure)
            identifiers[kind] = nil
            take(id)
            onFailure?()
        }
        return true
    }

    // MARK: - Removing and silencing alarms

    /// Takes away the alarm of one kind, whether it is planned or ringing.
    func remove(kind: AlertKind) {
        guard let id = identifiers[kind] else { return }
        identifiers[kind] = nil
        take(id)
    }

    /// Stops ringing alarms, of one kind or of every kind. A planned alarm is left alone.
    func silence(kind: AlertKind? = nil) {
        let held = identifiers.filter { kind == nil || $0.key == kind }
        guard let system, !held.isEmpty else { return }
        let alarms = system.alarms()
        for (heldKind, id) in held where alarms[id] == true {
            identifiers[heldKind] = nil
            system.stop(id)
            trace("Apple alarm '%{public}@' silenced", log: log, category: ConstantsLog.categoryAlertManager, type: .info, heldKind.descriptionForLogging())
        }
    }

    /// Stops a ringing alarm and cancels a planned one.
    private func take(_ id: UUID) {
        guard let system, let isRinging = system.alarms()[id] else { return }
        if isRinging {
            system.stop(id)
        } else {
            system.cancel(id)
        }
    }

    // MARK: - The alarm's buttons

    /// Sets what a press on a button of an alarm does. Presses made while the app was still starting are handed over now.
    func onButtonPressed(_ handler: @escaping (Button, AlertKind) -> Void) {
        buttonHandler = handler
        let presses = pendingPresses
        pendingPresses = []
        presses.forEach { handler($0.0, $0.1) }
    }

    /// Called when Stop or Snooze is pressed on an alarm.
    func buttonPressed(_ button: Button, kind: AlertKind, id: UUID) {
        let isHeld = identifiers[kind] == id
        if isHeld { identifiers[kind] = nil }
        switch button {
        case .stop:
            // A Stop for an alarm the app has already taken away is not acted on.
            guard isHeld else { return }
        case .snooze:
            // Opening the app silences the alarm, but not when the button is what starts the app.
            system?.stop(id)
        }
        trace("%{public}@ pressed on Apple alarm '%{public}@'", log: log, category: ConstantsLog.categoryAlertManager, type: .info, button == .stop ? "Stop" : "Snooze", kind.descriptionForLogging())
        if let buttonHandler {
            buttonHandler(button, kind)
        } else {
            pendingPresses.append((button, kind))
        }
    }

    // MARK: - The switch

    /// Turns Apple Alarms on once iOS allows the app to set alarms, or off, which takes away every alarm the app holds.
    func setEnabled(_ enabled: Bool) async {
        if enabled, let system, await system.requestAuthorization() {
            userDefaults.appleAlarmsEnabled = true
        } else {
            userDefaults.appleAlarmsEnabled = false
            userDefaults.removeObject(forKey: Self.identifiersKey)
            system?.alarms().keys.forEach(take)
        }
        trace("Apple Alarms switched %{public}@", log: log, category: ConstantsLog.categoryAlertManager, type: .info, userDefaults.appleAlarmsEnabled ? "on" : "off")
    }
}

#if canImport(AlarmKit)
/// Apple's alarm system itself.
@available(iOS 26, *)
private final class AlarmKitSystem: AppleAlarmSystem {
    var isAuthorized: Bool { AlarmManager.shared.authorizationState == .authorized }

    func requestAuthorization() async -> Bool {
        (try? await AlarmManager.shared.requestAuthorization()) == .authorized
    }

    func schedule(_ alarm: AppleAlarm) async throws {
        let kind = alarm.kind.rawValue
        let id = alarm.id.uuidString
        let stopButton = AlarmButton(text: LocalizedStringResource(stringLiteral: Texts_SettingsView.appleAlarmsStop), textColor: .white, systemImageName: "stop.circle")
        let snoozeButton = alarm.snoozable ? AlarmButton(text: LocalizedStringResource(stringLiteral: Texts_Alerts.snooze), textColor: .white, systemImageName: "zzz") : nil
        let snoozeIntent: (any LiveActivityIntent)? = alarm.snoozable ? SnoozeAppleAlarmIntent(kind: kind, alarmID: id) : nil
        let alert = AlarmPresentation.Alert(title: LocalizedStringResource(stringLiteral: alarm.title), stopButton: stopButton, secondaryButton: snoozeButton, secondaryButtonBehavior: alarm.snoozable ? .custom : nil)
        let configuration = AlarmManager.AlarmConfiguration<AppleAlarmMetadata>.alarm(
            schedule: .fixed(alarm.fireDate),
            attributes: AlarmAttributes<AppleAlarmMetadata>(presentation: AlarmPresentation(alert: alert), tintColor: .red),
            stopIntent: StopAppleAlarmIntent(kind: kind, alarmID: id),
            secondaryIntent: snoozeIntent,
            sound: alarm.soundFileName.map { .named($0) } ?? .default
        )
        _ = try await AlarmManager.shared.schedule(id: alarm.id, configuration: configuration)
    }

    func alarms() -> [UUID: Bool] {
        let alarms = (try? AlarmManager.shared.alarms) ?? []
        return Dictionary(uniqueKeysWithValues: alarms.map { ($0.id, $0.state == .alerting) })
    }

    func stop(_ id: UUID) {
        try? AlarmManager.shared.stop(id: id)
    }

    func cancel(_ id: UUID) {
        try? AlarmManager.shared.cancel(id: id)
    }
}

@available(iOS 26, *)
struct AppleAlarmMetadata: AlarmMetadata {}

/// Runs when Stop is pressed on an Apple alarm.
@available(iOS 26, *)
struct StopAppleAlarmIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Stop Alarm"
    static var isDiscoverable: Bool = false

    @Parameter(title: "Alarm Kind") var kind: Int
    @Parameter(title: "Alarm Identifier") var alarmID: String

    init() {}

    init(kind: Int, alarmID: String) {
        self.kind = kind
        self.alarmID = alarmID
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        if let kind = AlertKind(rawValue: kind), let id = UUID(uuidString: alarmID) {
            AppleAlarmManager.shared.buttonPressed(.stop, kind: kind, id: id)
        }
        return .result()
    }
}

/// Runs when Snooze is pressed on an Apple alarm, and opens the app so that the snooze picker can be shown.
@available(iOS 26, *)
struct SnoozeAppleAlarmIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Snooze Alarm"
    static var isDiscoverable: Bool = false
    static var openAppWhenRun: Bool = true

    @Parameter(title: "Alarm Kind") var kind: Int
    @Parameter(title: "Alarm Identifier") var alarmID: String

    init() {}

    init(kind: Int, alarmID: String) {
        self.kind = kind
        self.alarmID = alarmID
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        if let kind = AlertKind(rawValue: kind), let id = UUID(uuidString: alarmID) {
            AppleAlarmManager.shared.buttonPressed(.snooze, kind: kind, id: id)
        }
        return .result()
    }
}
#endif
