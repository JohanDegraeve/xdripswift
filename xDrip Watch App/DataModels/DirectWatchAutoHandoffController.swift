//
//  DirectWatchAutoHandoffController.swift
//  xDrip4iOS Watch app
//

// Runs the automatic Libre 2 handoff on the Watch: wait, take over, hold, release. The rules are in DirectWatchAutoHandoff.

import Foundation

#if os(iOS)
@testable import xdrip
#endif

extension DirectWatchAutoHandoff {
    enum LinkState: String, Sendable { case disconnected, connecting, connected, disconnecting }

    /// Delivered on the main queue, in the order in which they happened.
    enum RadioEvent {
        case bluetooth(isOn: Bool)
        /// The stock transmitter wants to connect, or a check asked for the state of the link.
        case requestNeeded(LinkState)
        /// watchOS doesn't know the saved Bluetooth identifier.
        case sensorUnknown
        case connected
        /// The app was relaunched while the sensor kept sending.
        case stillStreaming
        case numberReserved(UInt16, previous: UInt16)
        case numberRefused(NumberRefusal, previous: UInt16)
        case failed(String)
        case disconnected(String)
        /// The newest sample of a frame comes first, then the history in it.
        case sample(DirectWatchBgReading)
        case frameFinished
    }
}

@MainActor protocol DirectWatchAutoHandoffRadio: AnyObject {
    var onEvent: ((DirectWatchAutoHandoff.RadioEvent) -> Void)? { get set }
    /// Without `mayUnlock`, it is only started to cancel a request left by an earlier run, and never sends a number.
    func begin(anchor: DirectWatchAutoHandoff.Anchor, phoneNumber: UInt16, mayUnlock: Bool)
    func update(anchor: DirectWatchAutoHandoff.Anchor, phoneNumber: UInt16)
    /// From now on it can only cancel.
    func stopUnlocking()
    /// Answered with `requestNeeded`.
    func checkConnection()
    /// Does nothing while a request is pending or the link is up.
    func requestConnection(startDelay: Int)
    func disconnect()
    /// Disconnects and cancels a pending request.
    func end() async
}

@MainActor final class DirectWatchAutoHandoffController {
    typealias Auto = DirectWatchAutoHandoff
    typealias Alerts = DirectWatchMessages.GrantRequest.Settings.Alerts

    struct Saved: Codable, Equatable {
        var record: Auto.WatchRecord
        /// watchOS can keep a request while the app is not running, and would relaunch the app for it.
        var mayHavePendingRequest = false
        /// Set when that request is for the sensor before this one. It is cancelled first, also after a relaunch.
        var formerSensor: FormerSensor?
        var alerts: Alerts?
        var adjustment: WatchCollectionAdjustment?
        /// Names the upload settings that belong to this mode. The settings themselves are kept by the uploaders.
        var uploadRevision: Double?
        var uploadSpacing: DirectWatchUploadSpacing?
        /// When the iPhone wrote the alerts and the adjustment. They can arrive without the upload settings.
        var alertsAt: Date?
        /// When the iPhone wrote all settings. Nil while this sensor has none of its own.
        var settingsAt: Date?

        struct FormerSensor: Codable, Equatable {
            let peripheralID: UUID
            let profile: Data
        }

        mutating func replaceRecord(with next: Auto.WatchRecord) {
            if mayHavePendingRequest, formerSensor == nil, let id = record.peripheralID, id != next.peripheralID {
                formerSensor = .init(peripheralID: id, profile: record.mode.profile)
            }
            record = next
        }
    }

    /// What arrives with a message from the iPhone. Nil means unchanged.
    struct Settings {
        var alerts: Alerts?
        var adjustment: WatchCollectionAdjustment?
        var uploadRevision: Double?
        var uploadSpacing: DirectWatchUploadSpacing?
        /// False for only the alerts and the adjustment.
        var isComplete = true
        /// An upload service didn't accept its part, for example because the Keychain failed.
        var wasRefused = false
    }

    private struct Connection {
        var startedAt: Date
        /// Found after a relaunch. It can be sending already, once per minute.
        var isAdopted = false
        var hasReading = false
        var wasRefused = false
        var sentNumber: Auto.SentNumber?
        var lastFrameAt: Date?
        /// Also true for a link from before a relaunch that has not sent a reading since. A frame without a usable value proves nothing.
        var isUnproven: Bool { !hasReading }
        var awaitsFirstReading: Bool { !isAdopted && lastFrameAt == nil }
    }

    var log: (String) -> Void = { _ in }
    /// Stores a reading of the given collection period. Returns false when it could not be saved.
    var deliver: (DirectWatchBgReading, UUID) -> Bool = { _, _ in true }
    var onChange: () -> Void = {}
    var onEpisodeEnded: (UUID) -> Void = { _ in }
    /// The mode is off and its last request is cancelled, so the Watch can no longer take the sensor.
    var onStopped: () -> Void = {}
    var battery: () -> String = { "" }
    /// The last live reading is below the low limit, also when the Watch itself doesn't alert.
    var isLow: () -> Bool = { false }
    /// The same, but only when the Watch would also alert for it now.
    var canAlertLow: () -> Bool = { false }
    /// False while the Watch collects in another way, and nil while that can't be read.
    var isAllowed: () -> Bool? = { true }
    /// Runs something before the app is suspended. When there is no time left, it is cancelled and must finish at once.
    var beforeSuspension: (@escaping @MainActor () async -> Void) -> Void = { work in Task { await work() } }
    var sleep: (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }

    private(set) var saved: Saved?
    private let url: URL
    private let now: () -> Date
    private let makeRadio: (Data, UUID, @escaping @MainActor @Sendable (String) -> Void) -> (any DirectWatchAutoHandoffRadio)?
    private var radio: (any DirectWatchAutoHandoffRadio)?
    private var ending: Task<Void, Never>?
    private var recheck: Task<Void, Never>?
    private var loadFailed = false
    /// The file was read but makes no sense. Only then may a new message replace it. Otherwise a later read can still work.
    private var isDamaged = false
    /// The state in memory is newer than the saved one. The iPhone must not rely on it yet.
    private var needsSave = false
    private let directory: URL
    private var isLinkKnown = false
    private var isSensorUnknown = false
    private var isReleasing = false
    /// Waiting without a request. Only while the app is awake.
    private var isPaused = false
    private var isInForeground = false
    private var staysAwake = false
    /// The last request that was submitted during a pause and has not led to a connection.
    private var askedInPauseAt: Date?
    /// When even that request is refused, one with a delay is tried, once before each suspension.
    private var mayAskWithDelay = false
    private var pendingLoggedAt: Date?
    private var connection: Connection?
    private var frame: (time: Date, gap: TimeInterval)?
    private var lastReason: String?

    init(
        directory: URL, now: @escaping () -> Date = { Date() },
        makeRadio: @escaping (Data, UUID, @escaping @MainActor @Sendable (String) -> Void) -> (any DirectWatchAutoHandoffRadio)?
    ) {
        self.directory = directory
        url = directory.appendingPathComponent("direct-watch-auto-handoff.json")
        self.now = now
        self.makeRadio = makeRadio
        do { saved = try Auto.load(Saved.self, from: url) } catch { (loadFailed, isDamaged) = (true, error is DecodingError) }
    }

    // MARK: - State for the collector and the screens

    var isEnabled: Bool { saved?.record.mode.isEnabled == true }
    var isHolding: Bool { isEnabled && saved?.record.phase == .holding }
    /// Set only while the Watch collects.
    var collectingEpisode: UUID? { isHolding ? saved?.record.episode : nil }
    /// The missed-reading alert counts from here.
    var missedReadingReference: Date? { saved?.record.lastReadingWithoutSuccessor }
    /// True until the last request is cancelled.
    var isStopping: Bool { !isEnabled && (radio != nil || ending != nil) }
    /// Another collection of this Watch must wait until the radio of this mode is gone.
    var holdsBackOtherRadio: Bool { isEnabled || isStopping }
    var alerts: Alerts? { isEnabled ? saved?.alerts : nil }
    var profile: DirectWatchLibre2Profile? {
        guard isEnabled, let data = saved?.record.mode.profile else { return nil }
        return try? JSONDecoder().decode(DirectWatchLibre2Profile.self, from: data)
    }

    /// Nil when the mode was never used.
    var state: Auto.WatchState? {
        if loadFailed { return .unreadable }
        guard let record = saved?.record else { return nil }
        guard isEnabled else { return .off }
        guard record.peripheralID != nil, !isSensorUnknown else { return .notMet }
        guard record.anchor != nil, saved?.alerts != nil else { return .ageUnknown }
        switch record.phase {
        case .holding: return .holding
        case .released: return .released
        case .waiting: return .waiting
        }
    }

    /// For the screen: after the iPhone's turn, the Watch is ready to take over again.
    func displayedState(at now: Date) -> Auto.WatchState? {
        state == .released && saved?.record.isWaitingForPhone(at: now) == false ? .waiting : state
    }

    // MARK: - First meeting

    /// Set while the Watch needs to see the sensor once.
    var sensorToMeet: (generation: UUID, name: String)? {
        guard state == .notMet, let mode = saved?.record.mode, let profile else { return nil }
        return (mode.generation, profile.advertisementName)
    }

    func sensorMet(_ peripheralID: UUID, generation: UUID) {
        guard let sensorToMeet, sensorToMeet.generation == generation, var next = saved else { return }
        next.record.met(peripheralID, at: now())
        guard save(next) else { return }
        write("MET the sensor, the iPhone gets it back first")
        endRadio()
        startRadio()
        onChange()
    }

    // MARK: - On and off

    /// Call at launch, and again when `isAllowed` is known. It is false while another Watch collection is set up.
    func launch(isAllowed: Bool?) {
        if loadFailed { write("OFF, the saved state could not be read") }
        guard let saved, let isAllowed else { return }
        if isEnabled, !isAllowed { return turnOff("another Watch collection is set up") }
        guard isEnabled || saved.mayHavePendingRequest else { return }
        write("app started, \(isEnabled ? saved.record.phase.rawValue : "off, cancelling the pending request")")
        startRadio()
    }

    /// `next` must be complete, because the radio can use it at once, and a relaunch continues with it.
    func turnOn(_ next: Saved) -> Bool {
        if isEnabled { turnOff("replaced") }
        // Also one that is still waiting to cancel. It would never use the new sensor.
        endRadio()
        var next = next
        if var old = saved {
            old.replaceRecord(with: next.record)
            (next.mayHavePendingRequest, next.formerSensor) = (old.mayHavePendingRequest, old.formerSensor)
        }
        guard save(next) else { return false }
        loadFailed = false
        write("ON, \(next.record.canConnect ? "waiting for the sensor" : "NOT MET: the Watch has not met this sensor yet"), \(battery())")
        startRadio()
        onChange()
        return true
    }

    func turnOff(_ reason: String) {
        guard isEnabled, var next = saved else { return }
        // Also when the link was lost, because its period is still open.
        let episode = next.record.episode
        next.record.turnOff()
        // The readings that wait are given back to the iPhone.
        next.uploadRevision = nil
        // Stop also when this cannot be saved. The next launch then starts again.
        keep(next)
        recheck?.cancel()
        write("OFF: \(reason), \(battery())")
        isPaused = false
        radio?.stopUnlocking()
        if isLinkKnown || isSensorUnknown { endRadio() } else { startRadio() }
        if let episode { onEpisodeEnded(episode) }
        onChange()
    }

    /// Waits until the last request is cancelled, so that another collection doesn't compete with it.
    func waitUntilStopped() async {
        for _ in 0..<50 {
            guard isStopping else { return }
            await sleep(0.2)
        }
        write("still cancelling, the other collection starts now")
    }

    /// Starts another collection of this Watch once this radio is gone. Until its request is submitted, nothing would wake the app
    /// again, so the app stays awake. `attempt` returns nil while it can't start yet, and false when it isn't wanted any more.
    /// Returns nil when there is nothing to wait for.
    func startOther(_ attempt: @escaping @MainActor () -> Bool?) -> Task<Bool, Never>? {
        if !isStopping, attempt() != nil { return nil }
        return Task { await startLater(attempt) }
    }

    private func startLater(_ attempt: @escaping @MainActor () -> Bool?) async -> Bool {
        await withCheckedContinuation { continuation in
            beforeSuspension { [self] in
                await waitUntilStopped()
                // When the time is over, the wait above ends early.
                var result = Task.isCancelled && isStopping ? nil : attempt()
                while result == nil, !Task.isCancelled {
                    await sleep(0.2)
                    result = attempt()
                }
                // Bluetooth has to come up and take the request.
                if result == true { await sleep(1) }
                continuation.resume(returning: result == true)
                guard result == nil else { return }
                // No time is left. It goes on when the app runs again.
                Task {
                    await waitUntilStopped()
                    while attempt() == nil { await sleep(5) }
                }
            }
        }
    }

    // MARK: - Messages from the iPhone

    /// Settings of an older message must not replace newer ones, also when it arrives later.
    func acceptsSettings(of message: Auto.PhoneMessage, isComplete: Bool = true) -> Bool {
        guard message.mode.isEnabled else { return false }
        retryLoading()
        if loadFailed { return isDamaged && isFresh(message) }
        guard let saved else { return true }
        guard message.mode.revision >= saved.record.mode.revision else { return false }
        guard message.mode.generation == saved.record.mode.generation,
              let settingsAt = [saved.settingsAt, isComplete ? nil : saved.alertsAt].compactMap({ $0 }).max() else { return true }
        return message.settingsDate >= settingsAt
    }

    private func isFresh(_ message: Auto.PhoneMessage) -> Bool {
        abs(now().timeIntervalSince(message.sentAt)) <= Auto.Limits.messageIsFreshFor
    }

    /// `knownPeripheralID` must belong to the sensor of the message. `isAllowed` is as above.
    func receive(_ message: Auto.PhoneMessage, settings: Settings?, knownPeripheralID: UUID?, isAllowed: Bool?) {
        // An "off" needs no storage.
        guard isAllowed != nil || !message.mode.isEnabled else { return write("message ignored, the storage of the readings doesn't work now") }
        let isAllowed = isAllowed ?? false
        retryLoading()
        let now = now()
        let mode = message.mode
        let settings = settings.flatMap { acceptsSettings(of: message, isComplete: $0.isComplete || $0.wasRefused) ? $0 : nil }
        guard isAllowed || !mode.isEnabled else {
            return write("message ignored, another Watch collection is set up")
        }
        if saved == nil || loadFailed {
            if loadFailed, !isDamaged { return write("message ignored, the saved state can't be read yet") }
            // The damaged state may have been a newer "off".
            if loadFailed, !isFresh(message) {
                return write("message ignored, it is too old to replace the state that could not be read")
            }
            // Also for "off", because a lost request can only be cancelled with the sensor's identifier.
            let new = adding(message, settings, knownPeripheralID, to: Saved(record: .init(mode: mode), mayHavePendingRequest: loadFailed))
            if mode.isEnabled {
                _ = turnOn(new)
            } else if save(new) {
                loadFailed = false
                startRadio()
            }
            return
        }
        guard let old = saved else { return }
        var next = old
        let isNewer = next.record.apply(mode)
        guard next.record.mode.generation == mode.generation else { return }
        if !next.record.mode.isEnabled {
            guard isNewer else { return }
            turnOff("the iPhone turned it off")
            // Keep the revision, so that the report confirms this message and an older one cannot turn it on again.
            guard var off = saved else { return }
            next.record.turnOff()
            off.replaceRecord(with: next.record)
            return keep(off)
        }
        if isNewer, !old.record.mode.isEnabled || old.record.mode.generation != mode.generation {
            // These belong to one sensor or mode. The alerts and the upload revision stay until others arrive.
            if old.record.mode.sensorUID != mode.sensorUID { next.adjustment = nil }
            (next.alertsAt, next.settingsAt) = (nil, nil)
            _ = turnOn(adding(message, settings, knownPeripheralID, to: next))
            return
        }
        next = adding(message, settings, knownPeripheralID, to: next)
        guard next != old else { return }
        if isNewer {
            // Only a saved revision may be confirmed. The news counts in any case.
            guard save(next) else { return keep(adding(message, settings, knownPeripheralID, to: old)) }
            write("settings of the iPhone changed")
            if next.record.mode.profile != old.record.mode.profile { endRadio() }
        } else {
            keep(next)
        }
        updateRadio(next.record)
        startRadio()
        onChange()
    }

    /// Everything of a message except the mode itself, so that one save covers all of it.
    private func adding(_ message: Auto.PhoneMessage, _ settings: Settings?, _ knownPeripheralID: UUID?, to old: Saved) -> Saved {
        var next = old
        let now = now()
        if let anchor = message.anchor { next.record.apply(anchor, at: now) }
        next.record.apply(phoneNumber: message.phoneNumber)
        if next.record.peripheralID == nil { next.record.peripheralID = knownPeripheralID }
        if next.record.apply(message.evidence, at: now) {
            let news = message.evidence
            let reading = news.lastOwnReadingAt.map { "\(Int(now.timeIntervalSince($0))) s ago" } ?? "none"
            write("iPhone news, \(Int(now.timeIntervalSince(news.measuredAt))) s old: Bluetooth \(news.isBluetoothOn ? "on" : "off"), "
                + "sensor link \(news.isLinkEnabled ? "on" : "off"), last own reading \(reading)")
        }
        guard let settings else { return next }
        // The alerts of a later message stay, also when all settings arrive after it.
        if next.alertsAt.map({ message.settingsDate >= $0 }) ?? true {
            next.alerts = settings.alerts ?? next.alerts
            next.adjustment = settings.adjustment ?? next.adjustment
            next.alertsAt = message.settingsDate
        }
        next.uploadRevision = settings.uploadRevision ?? next.uploadRevision
        next.uploadSpacing = settings.uploadSpacing ?? next.uploadSpacing
        if settings.isComplete { next.settingsAt = message.settingsDate } else if settings.wasRefused { next.settingsAt = nil }
        return next
    }

    private func updateRadio(_ record: Auto.WatchRecord) {
        if let radio, let anchor = record.anchor { radio.update(anchor: anchor, phoneNumber: highestNumber().0) }
    }

    /// Reading can fail for a moment, for example before the first unlock after a restart.
    private func retryLoading() {
        guard loadFailed else { return }
        do { saved = try Auto.load(Saved.self, from: url) } catch { return isDamaged = error is DecodingError }
        loadFailed = false
        write("the saved state can be read again")
        launch(isAllowed: isAllowed())
        onChange()
    }

    /// At launch, the app can have ended after one or both uploaders saved newer settings and before this did. And a general message
    /// can say first that there is a newer address. The newest ones count at once, so an uploader with older ones sends nothing. The
    /// iPhone sends all settings again.
    func compareUploadSettings(with revisions: [Double?]) {
        guard isEnabled, var next = saved, let old = next.uploadRevision, revisions.contains(where: { $0 != old }) else { return }
        next.uploadRevision = revisions.compactMap { $0 }.reduce(old, max)
        next.settingsAt = nil
        keep(next)
    }

    /// Sent to the iPhone with other messages. The uploaders keep their settings, and can lose them alone.
    func report(from defaults: UserDefaults = .standard, hasNoUploadSettings: Bool = false) -> Auto.WatchReport? {
        saveAgain()
        guard let saved, !loadFailed else { return nil }
        let mode = saved.record.mode
        let (lastNumber, isCertain) = highestNumber(from: defaults)
        // A request that is still being cancelled could connect once more. And after a relaunch only the saved state counts.
        let isStopped = !isEnabled && !saved.mayHavePendingRequest && !needsSave && isCertain
        return Auto.WatchReport(generation: mode.generation, revision: mode.revision, isEnabled: !isStopped,
                                sensorUID: mode.sensorUID, lastNumber: lastNumber, state: state ?? .off,
                                needsSettings: isEnabled && (saved.settingsAt == nil || hasNoUploadSettings) ? true : nil,
                                order: Auto.PhoneMessage.nextOrder(at: now(), in: defaults))
    }

    /// The highest number known for the sensor, for the radio and for the iPhone. Not certain while a file can't be read.
    private func highestNumber(from defaults: UserDefaults = .standard) -> (UInt16, isCertain: Bool) {
        guard let record = saved?.record else { return (0, false) }
        let uid = record.mode.sensorUID
        let known = max(record.phoneNumber ?? 0, Auto.liveWatchNumber(sensorUID: uid, defaults: defaults))
        guard let profile = try? JSONDecoder().decode(DirectWatchLibre2Profile.self, from: record.mode.profile) else { return (known, true) }
        guard let own = try? Auto.highestWatchNumber(directory: directory, sensorUID: uid, unlockCode: profile.unlockCode, defaults: defaults) else {
            return (known, false)
        }
        // Damaged for good. The Watch counts with the sensor's age, so its numbers are not above this one.
        let estimate = own.isDamaged ? (record.anchor?.minute(at: now()) ?? 0) * 2 + 1 : 0
        return (max(known, own.number, estimate), true)
    }

    /// The Watch has other upload settings now, or the user doesn't allow uploads.
    func uploadSettingsReplaced() {
        guard var next = saved, next.uploadRevision != nil else { return }
        next.uploadRevision = nil
        keep(next)
    }

    private func startRadio() {
        // The previous radio uses the same restoration identifier, so it has to be gone first.
        if let ending {
            Task { [weak self] in
                await ending.value
                self?.startRadio()
            }
            // Until the next radio has submitted its request, nothing would wake the app again.
            beforeSuspension { [weak self] in
                for _ in 0..<50 where self?.radio == nil { await self?.sleep(0.2) }
                await self?.settleBeforeSuspension()
            }
            return
        }
        guard radio == nil, var next = saved, isEnabled || next.mayHavePendingRequest else { return }
        if let former = next.formerSensor, let radio = makeRadio(former.profile, former.peripheralID, { [weak self] in self?.log($0) }) {
            write("cancelling the request for the previous sensor first")
            return begin(radio, anchor: .init(sensorMinute: 0, receivedAt: now()), mayUnlock: false)
        }
        if !isEnabled, next.record.peripheralID == nil { return requestIsGone() }
        // Without alerts, a low could stay unnoticed.
        if isEnabled, next.alerts == nil { return }
        // To cancel, no sensor age is needed.
        guard let id = next.record.peripheralID, let anchor = next.record.anchor ?? (isEnabled ? nil : .init(sensorMinute: 0, receivedAt: now())) else { return }
        guard let radio = makeRadio(next.record.mode.profile, id, { [weak self] in self?.log($0) }) else {
            return isEnabled ? turnOff("the saved sensor data cannot be used") : requestIsGone()
        }
        // When it is saved already, a failing storage must not stop the request.
        if !next.mayHavePendingRequest {
            next.mayHavePendingRequest = true
            guard save(next) else {
                needsSave = true
                return
            }
        }
        begin(radio, anchor: anchor, mayUnlock: isEnabled)
    }

    private func begin(_ radio: any DirectWatchAutoHandoffRadio, anchor: Auto.Anchor, mayUnlock: Bool) {
        (isLinkKnown, isSensorUnknown, isReleasing, connection, frame, lastReason) = (false, false, false, nil, nil, nil)
        isPaused = false
        pendingLoggedAt = nil
        self.radio = radio
        radio.onEvent = { [weak self] in self?.handle($0) }
        radio.begin(anchor: anchor, phoneNumber: highestNumber().0, mayUnlock: mayUnlock)
    }

    private func endRadio() {
        guard let radio else { return }
        self.radio = nil
        radio.onEvent = nil
        isLinkKnown = false
        isSensorUnknown = false
        isPaused = false
        recheck?.cancel()
        connection = nil
        radio.stopUnlocking()
        ending = Task { [weak self] in
            await radio.end()
            guard let self else { return }
            self.ending = nil
            self.requestIsGone()
        }
    }

    /// Also while the mode is on again: a new radio saves its own request.
    private func requestIsGone() {
        guard var next = saved else { return }
        next.mayHavePendingRequest = false
        next.formerSensor = nil
        keep(next)
        guard !isEnabled else { return }
        write("pending request cancelled")
        // Otherwise the report follows once the state is saved.
        if !needsSave { onStopped() }
    }

    // MARK: - Checks

    func foreground() {
        isInForeground = true
        staysAwake = true
        check("app opened")
    }

    func background() {
        isInForeground = false
        let isUndecided = radio != nil && connection == nil && !isLinkKnown && !isSensorUnknown
        guard isUndecided || isLinkNew else {
            prepareForSuspension()
            return
        }
        beforeSuspension { [weak self] in await self?.settleBeforeSuspension() }
    }

    private func settleBeforeSuspension() async {
        // Closed straight after a launch, before Bluetooth said whether there is a link.
        for _ in 0..<10 where !isLinkKnown { await sleep(0.2) }
        // Just connected: the first reading needs a few seconds.
        while isLinkNew, !isInForeground, !Task.isCancelled { await sleep(0.5) }
        // The disconnect callback submits the next request.
        if !isInForeground, prepareForSuspension() { await sleep(0.7) }
    }

    private var isLinkNew: Bool {
        guard let connection, connection.awaitsFirstReading, !isReleasing else { return false }
        return abs(now().timeIntervalSince(connection.startedAt)) < Auto.Limits.firstReadingWait
    }

    /// Call when the app is opened, and after each wake or message.
    func check(_ trigger: String) {
        retryLoading()
        saveAgain()
        guard isEnabled, var record = saved?.record else { return }
        record.correctFutureTimes(at: now())
        if record.resumeDelaysIfDue(at: now()) { write("delayed requests are tried again") }
        update(record)
        radio?.checkConnection()
        closeSilentLink(trigger)
    }

    /// Also when the sensor still answers, but without a usable value. Returns true when it closed the link.
    @discardableResult private func closeSilentLink(_ trigger: String) -> Bool {
        let gap = saved?.record.gapWhileConnected(at: now()) ?? 0
        guard connection != nil, !isReleasing, gap > Auto.Limits.maximumGapWhileConnected else { return false }
        write("UNHEALTHY: connected without a reading for \(Int(gap)) s (\(trigger))")
        decide(gap: gap)
        // A silent link is closed in any case. Without a release, the Watch asks again at once.
        if !isReleasing { radio?.disconnect() }
        return true
    }

    /// Nothing may wake the app again, unless there is a request or a link that sends. Returns true when it did something.
    @discardableResult private func prepareForSuspension() -> Bool {
        staysAwake = false
        guard isEnabled, let radio else { return false }
        if isPaused {
            isPaused = false
            recheck?.cancel()
            write("request submitted before the end of the pause, because the app is suspended now")
            askedInPauseAt = now()
            mayAskWithDelay = true
            radio.requestConnection(startDelay: 0)
            return true
        }
        if closeSilentLink("before the app is suspended") { return true }
        // Also a link that sent before a relaunch: if it has become silent, nothing would wake the app.
        guard let connection, !isReleasing, connection.isUnproven else { return false }
        write("UNHEALTHY: no reading on this link, closing it before the app is suspended")
        radio.disconnect()
        return true
    }

    /// Keeps the Bluetooth task open until a reading is handled or a release is confirmed, within the time watchOS allows.
    func handleWake() async {
        retryLoading()
        saveAgain()
        // Without a request nothing may wake the app again, so this wake is used to try again.
        for _ in 0..<5 where radio == nil && ending == nil && !isDamaged && (loadFailed || needsSave) {
            await sleep(1)
            retryLoading()
            saveAgain()
        }
        guard radio != nil || ending != nil else { return }
        staysAwake = true
        var waited = 0
        func settle() async {
            // A link that came up late in this wake gets the time for its first reading.
            while waited < (connection?.awaitsFirstReading == true ? 25 : 15), isBusy, !Task.isCancelled {
                await sleep(1)
                waited += 1
            }
        }
        await settle()
        check("Bluetooth wake")
        // The answer to the check can submit a new request.
        await sleep(0.3)
        await settle()
        if !isInForeground, prepareForSuspension() { await sleep(0.7) }
    }

    private var isBusy: Bool {
        guard radio != nil else { return ending != nil }
        guard isLinkKnown || isSensorUnknown, !isReleasing, !isPaused else { return true }
        guard let connection else { return false }
        return connection.lastFrameAt.map { now().timeIntervalSince($0) > 20 } ?? true
    }

    // MARK: - Radio events

    private func handle(_ event: Auto.RadioEvent) {
        guard var record = saved?.record else { return }
        let now = now()
        record.correctFutureTimes(at: now)
        guard isEnabled, saved?.formerSensor == nil else {
            // Turned off before Bluetooth was ready, or another sensor. Only the pending request is left to cancel.
            switch event {
            case .requestNeeded, .sensorUnknown, .connected:
                endRadio()
                if isEnabled { startRadio() }
            default: break
            }
            return
        }
        switch event {
        case .bluetooth(let isOn):
            write("Bluetooth \(isOn ? "on" : "off or unavailable")")
            guard !isOn else { return }
            // Core Bluetooth forgets every request and connection, without a callback.
            isPaused = false
            askedInPauseAt = nil
            isLinkKnown = false
            isReleasing = false
            connection = nil
            record.linkLost()
            update(record)

        case .requestNeeded(let state):
            isLinkKnown = true
            isSensorUnknown = false
            requestNeeded(state, record: record, at: now)

        case .sensorUnknown:
            guard !isSensorUnknown else { return }
            isSensorUnknown = true
            write("NOT MET: watchOS doesn't know this sensor")
            onChange()

        case .connected:
            isLinkKnown = true
            isReleasing = false
            isPaused = false
            askedInPauseAt = nil
            connection = Connection(startedAt: now)
            var detail = ""
            if let release = record.pendingRelease {
                detail = ", \(Int(now.timeIntervalSince(release.releasedAt))) s after the release, "
                    + "delay \(Int(Auto.Limits.releaseDelay)) s, \(Int(now.timeIntervalSince(release.endsAt))) s after its end"
            }
            write("connected\(detail)")
            let timing = record.connected(at: now)
            update(record)
            if timing != .expected { write("EARLY: watchOS connected before the delay was over (\(record.delayReason?.rawValue ?? ""))") }
            if timing == .delayStoppedWorking { write("DELAYS OFF: too many early connections, the Watch keeps the sensor for 24 h") }

        case .stillStreaming:
            adoptConnection(record, at: now)
            let gap = record.gapWhileConnected(at: now)
            if record.phase == .holding, gap > Auto.Limits.maximumGapWhileConnected {
                // Each reading would have woken the app.
                write("UNHEALTHY: silent for \(Int(gap)) s while the app was not running, closing the link")
                radio?.disconnect()
            } else {
                write("the sensor kept sending while the app was restarted")
            }

        case .numberReserved(let number, let previous):
            // Now also a link from before a relaunch must send a reading soon.
            if connection?.isAdopted == true { connection = Connection(startedAt: now) }
            connection?.sentNumber = .init(number: number, sentAt: now)
            write("sending unlock number \(number) (previous \(previous))")

        case .numberRefused(let refusal, let previous):
            connection?.wasRefused = true
            record.numberRefused(refusal, at: now)
            update(record)
            write("NO UNLOCK: \(refusal.rawValue) (previous \(previous))")

        case .failed(let error):
            connection = nil
            if case .delayed = record.nextRequest(at: now) {
                write("the delayed request failed\(error)")
                if record.delayedRequestFailed(at: now) { write("DELAYS OFF: too many failed requests, for 24 h the Watch keeps the sensor longer") }
            } else {
                record.connectionEndedWithoutReading(at: now)
                write("connection failed\(error)")
            }
            record.linkLost()
            update(record)

        case .disconnected(let error):
            disconnected(error, record: record, at: now)

        case .sample(let reading):
            received(reading, record: record)

        case .frameFinished:
            connection?.lastFrameAt = now
            guard let frame else {
                closeSilentLink("frame without a reading")
                return
            }
            self.frame = nil
            decide(gap: frame.gap)
        }
    }

    private func requestNeeded(_ state: Auto.LinkState, record: Auto.WatchRecord, at now: Date) {
        switch state {
        case .connecting:
            isPaused = false
            linkIsGone(record)
            // Each message of the iPhone checks the link, too.
            if pendingLoggedAt.map({ abs(now.timeIntervalSince($0)) >= 60 }) ?? true {
                pendingLoggedAt = now
                write("request still pending")
            }
        case .disconnecting:
            break // The disconnect callback asks again.
        case .connected:
            // A release that was saved but not carried out before the app ended, or whose callback was missed.
            if isReleasing || (connection == nil && record.phase == .released && record.nextRequest(at: now) != .now) {
                isReleasing = true
                write("still connected after the release, disconnecting again")
                radio?.disconnect()
            } else {
                adoptConnection(record, at: now)
            }
        case .disconnected:
            isReleasing = false
            linkIsGone(record)
            let reason = record.delayReason.map { ", \($0.rawValue)" } ?? ""
            switch record.nextRequest(at: now) {
            case .now:
                write("request submitted")
                radio?.requestConnection(startDelay: 0)
            case .delayed(let seconds):
                write("request submitted with a \(seconds) s delay\(reason)")
                radio?.requestConnection(startDelay: seconds)
            case .notBefore(let date):
                // When watchOS refuses a request at once, the next one would only be refused, too. Its callback is a new wake,
                // which waits before it asks again.
                let isRefused = askedInPauseAt.map { abs(now.timeIntervalSince($0)) < 2 } ?? false
                guard staysAwake || isRefused else {
                    askedInPauseAt = now
                    write("request submitted without a delay, because the app can be suspended\(reason)")
                    radio?.requestConnection(startDelay: 0)
                    return
                }
                let seconds = max(1, date.timeIntervalSince(now))
                if !staysAwake, mayAskWithDelay {
                    mayAskWithDelay = false
                    write("request refused, submitted again with a \(Int(seconds)) s delay, because the app is suspended now")
                    radio?.requestConnection(startDelay: Int(seconds))
                    return
                }
                isPaused = true
                write("NO REQUEST for \(Int(seconds)) s\(reason)")
                // Before the app is suspended, the request is submitted anyway.
                recheck?.cancel()
                recheck = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                    self?.check("timer")
                }
            }
        }
    }

    /// The link can be lost without a callback, for example while the app was not running.
    private func linkIsGone(_ record: Auto.WatchRecord) {
        connection = nil
        var record = record
        let wasHolding = record.phase == .holding
        record.linkLost()
        update(record)
        if wasHolding { onChange() }
    }

    private func adoptConnection(_ record: Auto.WatchRecord, at now: Date) {
        guard connection == nil else { return }
        var record = record
        connection = Connection(startedAt: now, isAdopted: true)
        record.adoptConnection(at: now)
        update(record)
    }

    private func disconnected(_ error: String, record: Auto.WatchRecord, at now: Date) {
        var record = record
        let ended = connection
        connection = nil
        frame = nil
        if isReleasing {
            isReleasing = false
            write("released, the iPhone goes first")
        } else {
            if let ended, !ended.hasReading, !ended.wasRefused {
                record.connectionEndedWithoutReading(at: now)
                let note = ended.sentNumber?.note(disconnectedWith: error, at: now) ?? ""
                write("disconnected WITHOUT A READING\(error)\(note)\(record.delayReason == .noReadings ? ", pausing" : "")")
            } else {
                write("disconnected\(error)")
            }
        }
        record.linkLost()
        update(record)
        onChange()
    }

    private func received(_ reading: DirectWatchBgReading, record: Auto.WatchRecord) {
        // A frame can still arrive between a release and the disconnect. It must not take the sensor back.
        guard !isReleasing else { return }
        var record = record
        if reading.isWatchBackfill {
            guard frame != nil, let episode = record.episode, record.permitsBackfill(measuredAt: reading.timeStamp) else { return }
            store(reading, episode: episode)
            return
        }
        guard let prefix = profile?.readingIDPrefix,
              let minute = Auto.sensorMinute(ofReadingID: reading.id, prefix: prefix) else { return }
        let gap = record.gapWhileConnected(at: reading.timeStamp)
        let wasHolding = record.phase == .holding
        let previousEpisode = record.episode
        record.readingReceived(sensorMinute: minute, at: reading.timeStamp)
        update(record)
        connection?.hasReading = true
        frame = (reading.timeStamp, gap)
        updateRadio(record)
        if !wasHolding {
            write("\(record.episode == previousEpisode ? "collecting again, same hold" : "TAKEOVER") at sensor minute \(minute), "
                + "failed tries \(record.failedTries), costly returns \(record.costlyReturns), \(battery())")
            lastReason = nil
        }
        if gap > Auto.Limits.maximumGapWhileConnected { write("UNHEALTHY: \(Int(gap)) s without a reading while connected") }
        guard let episode = record.episode else { return }
        store(reading, episode: episode)
        if !wasHolding { onChange() }
    }

    private func store(_ reading: DirectWatchBgReading, episode: UUID) {
        var reading = reading
        reading.isAutomatic = true
        guard isEnabled, !deliver(reading, episode) else { return }
        write("a \(reading.isWatchBackfill ? "recovered " : "")reading could not be saved")
        // Without storage the Watch would only keep the sensor from the iPhone. It tries again after the usual delay. Missing
        // history is no reason: the live reading before it was saved, and the next one shows whether the storage works. During a
        // low the Watch keeps the sensor if it can alert itself. Otherwise only the iPhone can.
        if !reading.isWatchBackfill, !canAlertLow() { release() }
    }

    private func decide(gap: TimeInterval) {
        guard isHolding, !isReleasing, var record = saved?.record else { return }
        let now = now()
        if record.resumeDelaysIfDue(at: now) {
            write("delayed requests are tried again")
            update(record)
        }
        let decision = record.releaseDecision(at: now, gap: gap, isLow: isLow())
        if decision.releases || decision.reason != lastReason { write(decision.summary) }
        lastReason = decision.reason
        if decision.releases { release() }
    }

    private func release() {
        guard isHolding, !isReleasing, var record = saved?.record else { return }
        let episode = record.episode
        record.release(at: now())
        // Also when this can't be saved. Only a relaunch before the next save would then take the sensor back at once.
        update(record)
        isReleasing = true
        write("RELEASE, \(battery())")
        radio?.disconnect()
        if let episode { onEpisodeEnded(episode) }
        onChange()
    }

    // MARK: - Storage

    private func update(_ record: Auto.WatchRecord) {
        guard var next = saved, next.record != record else { return }
        next.record = record
        keep(next)
    }

    /// Continues with the new state in memory when it can't be saved now.
    private func keep(_ next: Saved) {
        guard !save(next) else { return }
        saved = next
        needsSave = true
    }

    private func saveAgain() {
        guard needsSave, let saved, save(saved) else { return }
        write("the state is saved now")
        if !isEnabled, !saved.mayHavePendingRequest { onStopped() }
        // It also needs storage, so it may not have started.
        startRadio()
    }

    private func save(_ next: Saved) -> Bool {
        do {
            try DirectWatchSettings.writeJSONAtomically(next, to: url)
            saved = next
            needsSave = false
            return true
        } catch {
            write("the state could not be saved: \(error.localizedDescription)")
            return false
        }
    }

    private func write(_ message: String) { log("Auto handoff: \(message)") }
}
