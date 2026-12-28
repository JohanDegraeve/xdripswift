import Combine
import Foundation
import os

/// Upload diagnostics belong to this manager, not the Dexcom Share follower session.
/// They deliberately start unchecked each launch; the persisted upload cursor is a reading date.
final class DexcomShareUploadState: ObservableObject {
    @Published var isChecking = false
    @Published var lastConnection: Date?
    @Published var lastUpload: Date?
    @Published var authenticationError: String?
    @Published var uploadError: String?

    func reset() {
        isChecking = false
        lastConnection = nil
        lastUpload = nil
        authenticationError = nil
        uploadError = nil
    }
}

struct DexcomShareUploadBatch {
    let readings: [[String: Any]]
    let latestReading: Date
    var evaluatedWatchReadings: [Date] = []
}

struct DexcomShareBackfillReading {
    let measuredAt: Date
    let payload: [String: Any]
    /// For a reading that keeps this itself, and needs no receipt.
    var markAsSent: (() -> Void)? = nil
}

/// Owns automatic uploading and the read-only account check used by Settings.
/// Main-actor ownership keeps Core Data access, session changes and UI diagnostics serialized.
@MainActor final class DexcomShareUploadManager: NSObject {
    // MARK: - Properties

    /// Connection and upload activity for Settings; no account identifiers are exposed.
    let state: DexcomShareUploadState
    private let defaults: UserDefaults
    private let session: URLSession
    private let messageHandler: ((String, String) -> Void)?
    private let activityHandler: (TroubleshootingLogEntry) -> Void
    private static let backfillReceiptKey = "dexcomShareDirectWatchBackfillReceipts"
    private static let lookback: TimeInterval = 8 * 60 * 60
    private let makeBackfill: (Date, Date, Set<Date>) -> [DexcomShareBackfillReading]
    private let makeBatch: (Date, Date?) -> DexcomShareUploadBatch?
    /// Readings of an automatic handoff. The normal upload skips them, so its cursor says nothing about them.
    private var nextAutomaticReading: (_ destination: String, _ earliest: Date, _ refused: Set<Date>) -> DexcomShareBackfillReading? = { _, _, _ in nil }
    /// Notices a new account, which has none of them. False when that isn't certain now.
    private var checkAutomaticReadings: (_ destination: String, _ earliest: Date, _ beforeImport: Bool) -> Bool = { _, _, _ in true }
    private let log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryDexcomShareUploadManager)
    private var sessionId: String?
    /// Shared by automatic uploads and manual checks so only one login is in flight.
    private var loginTask: Task<String, Error>?
    private var loginTaskID: UUID?
    private var uploadTask: Task<Void, Never>?
    private var needsAnotherUploadPass = false
    private var refusedReadings = DirectWatchRefusedReadings()
    /// Own readings that were refused once when they were sent one by one. That can also be a passing problem.
    private var refusedOnce = Set<String>()
    /// So that an outage in the middle doesn't start all over again.
    private var sentOneByOne = Set<String>()
    /// Invalidates responses started before the account, mode or enable setting changed.
    private var generation = UUID()
    private var configuration: Configuration
    private let observedKeys: [UserDefaults.Key] = [
        .dexcomShareAccountName, .dexcomSharePassword, .useUSDexcomShareurl,
        .uploadReadingstoDexcomShare, .dexcomShareUploadSerialNumber,
        .dexcomShareUploadUseSchedule, .dexcomShareUploadSchedule, .isMaster
    ]

    private struct Configuration: Equatable {
        let username: String?
        let password: String?
        let serialNumber: String?
        let useUS: Bool
        let enabled: Bool
        let master: Bool

        init(_ defaults: UserDefaults) {
            username = defaults.dexcomShareAccountName
            password = defaults.dexcomSharePassword
            serialNumber = defaults.dexcomShareUploadSerialNumber
            useUS = defaults.useUSDexcomShareurl
            enabled = defaults.uploadReadingstoDexcomShare
            master = defaults.isMaster
        }

        var canAuthenticate: Bool {
            enabled && master && username?.isEmpty == false && password?.isEmpty == false
        }

        var backfillDestination: String {
            [baseURL.absoluteString, username ?? "", serialNumber ?? ""]
                .map { $0.sha256() }.joined()
        }

        var baseURL: URL {
            URL(string: useUS ? ConstantsDexcomShare.usBaseShareUrl : ConstantsDexcomShare.globalBaseShareUrl)!
        }
    }

    // MARK: - Initializers

    convenience init(bgReadingsAccessor: BgReadingsAccessor, state: DexcomShareUploadState? = nil, messageHandler: ((String, String) -> Void)?) {
        func payload(for reading: BgReading) -> [String: Any] {
            let trend = bgReadingsAccessor.historicalUploadTrend(for: reading)
            return reading.dictionaryRepresentationForDexcomShareUpload(
                trend: BgReading.slopeOrdinal(slope: trend.slope, hidden: trend.hidden),
                direction: BgReading.slopeName(slope: trend.slope, hidden: trend.hidden)
            )
        }

        func canUploadBehindCursor(_ reading: BgReading) -> Bool {
            if reading.valueIsFromWatch { return reading.watchReceivedAt != nil }
            return reading.backfilledAt != nil && reading.phoneCollectedLive?.boolValue == false
                && DexcomProductNameResolver.title(transmitterType: .dexcomG7, transmitterID: nil,
                                                    bluetoothName: reading.deviceName) != nil
        }

        self.init(state: state, messageHandler: messageHandler, makeBackfill: { earliest, cursor, evaluated in
            // Core Data retains pending rows across launch and lets retries use the saved final glucose value.
            bgReadingsAccessor.getLatestBgReadings(
                limit: nil, fromDate: earliest, forSensor: nil, ignoreRawData: true, ignoreCalculatedValue: false
            ).reversed().compactMap { reading in
                guard reading.timeStamp <= cursor, !evaluated.contains(reading.timeStamp),
                      canUploadBehindCursor(reading), !reading.watchDexcomShareOwned, !reading.isAutomaticWatchReading else { return nil }
                return DexcomShareBackfillReading(measuredAt: reading.timeStamp, payload: payload(for: reading))
            }
        }) { fromDate, lastConnectionChange in
            var watchOwnedCount = 0
            let eligibleReadings = bgReadingsAccessor.getLatestBgReadings(
                limit: nil, fromDate: fromDate, forSensor: nil, ignoreRawData: true, ignoreCalculatedValue: false
            ).filter {
                guard !$0.isLibre2Gen2, !$0.isAutomaticWatchReading else { return false }
                let eligible = DirectWatchUploadRouting.shouldUploadFromPhone(service: .dexcomShare,
                    watchNightscoutOwned: $0.watchNightscoutOwned,
                    watchDexcomShareOwned: $0.watchDexcomShareOwned)
                if !eligible { watchOwnedCount += 1 }
                return eligible
            }
            if watchOwnedCount > 0 {
                let category = ConstantsLog.categoryDexcomShareUploadManager
                trace("iPhone Dexcom Share upload skipped %{public}@ Watch-owned readings", log: OSLog(subsystem: ConstantsLog.subSystem, category: category), category: category, type: .debug, watchOwnedCount.description)
            }
            let readings = eligibleReadings.filter(
                minimumTimeBetweenTwoReadingsInMinutes: ConstantsDexcomShare.minimiumTimeBetweenTwoReadingsInMinutes,
                lastConnectionStatusChangeTimeStamp: lastConnectionChange,
                timeStampLastProcessedBgReading: fromDate
            )
            guard let latest = readings.first else { return nil }
            // A recovered reading that is sent here becomes a Watch reading when the Watch delivers its live copy later.
            let recovered = Set(readings.filter { $0.phoneCollectedLive?.boolValue == false }.map(\.timeStamp))
            // Keep the normal cadence decision for rows already considered by the forward upload.
            let evaluated = eligibleReadings.compactMap { reading in
                (reading.valueIsFromWatch || canUploadBehindCursor(reading) || recovered.contains(reading.timeStamp)) && reading.timeStamp <= latest.timeStamp
                    ? reading.timeStamp : nil
            }
            return DexcomShareUploadBatch(readings: readings.map { payload(for: $0) },
                                         latestReading: latest.timeStamp, evaluatedWatchReadings: evaluated)
        }

        nextAutomaticReading = { destination, earliest, refused in
            bgReadingsAccessor.automaticReadingsToUpload(to: .dexcomShare, destination: destination, since: earliest,
                                                         lastUpload: UserDefaults.standard.timeStampLatestDexcomShareUploadedBgReading,
                                                         minutesApart: ConstantsDexcomShare.minimiumTimeBetweenTwoReadingsInMinutes, refused: refused)
                .first.map { reading in
                DexcomShareBackfillReading(measuredAt: reading.timeStamp, payload: payload(for: reading)) {
                    // It can be deleted during the request.
                    guard reading.managedObjectContext != nil else { return }
                    reading.watchDexcomShareOwned = true
                    bgReadingsAccessor.saveChanges()
                }
            }
        }
        checkAutomaticReadings = {
            bgReadingsAccessor.checkedReadings(for: .dexcomShare, destination: $0, since: $1,
                                               lastUpload: UserDefaults.standard.timeStampLatestDexcomShareUploadedBgReading, beforeImport: $2) != nil
        }
    }

    /// Inject networking and value snapshots for focused tests without accessing real accounts or Core Data.
    init(
        defaults: UserDefaults = .standard,
        session: URLSession = .shared,
        state: DexcomShareUploadState? = nil,
        messageHandler: ((String, String) -> Void)? = nil,
        activityHandler: @escaping (TroubleshootingLogEntry) -> Void = { TroubleshootingLogStore.shared.record($0) },
        makeBackfill: @escaping (Date, Date, Set<Date>) -> [DexcomShareBackfillReading] = { _, _, _ in [] },
        makeBatch: @escaping (Date, Date?) -> DexcomShareUploadBatch?
    ) {
        self.defaults = defaults
        self.session = session
        self.state = state ?? DexcomShareUploadState()
        self.messageHandler = messageHandler
        self.makeBatch = makeBatch
        self.makeBackfill = makeBackfill
        self.activityHandler = activityHandler
        configuration = Configuration(defaults)
        super.init()
        for key in observedKeys {
            defaults.addObserver(self, forKeyPath: key.rawValue, options: .new, context: nil)
        }
    }

    deinit {
        for key in observedKeys { defaults.removeObserver(self, forKeyPath: key.rawValue) }
        loginTask?.cancel()
        uploadTask?.cancel()
    }

    // MARK: - Settings and account checks

    nonisolated override func observeValue(
        forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?
    ) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let changed = self.reconcileConfiguration()
            // Account verification is independent of serial-number readiness and the upload schedule.
            // Coalesced KVO callbacks must not trigger a second login after the first check finishes.
            if changed && self.configuration.canAuthenticate { await self.checkAccount(force: false) }
            // Settings still automatically trigger uploading; schedule edits never bypass the schedule.
            self.uploadLatestBgReadings(lastConnectionStatusChangeTimeStamp: Date())
        }
    }

    /// Verifies credentials only. It never posts glucose or starts remote monitoring.
    func testConnection() async {
        reconcileConfiguration()
        guard configuration.canAuthenticate else { return }
        await checkAccount(force: true)
    }

    private func checkAccount(force: Bool) async {
        let currentGeneration = generation
        do {
            _ = try await authenticate(configuration, generation: currentGeneration, force: force)
        } catch {
            recordAuthenticationError(error, generation: currentGeneration)
        }
    }

    /// Before an import, also while nothing may be sent: what arrives belongs to this account. False when that isn't certain now.
    func checkAutomaticDestination() -> Bool {
        reconcileConfiguration()
        return checkAutomaticReadings(configuration.backfillDestination, Date(timeIntervalSinceNow: -Self.lookback), true)
    }

    func uploadLatestBgReadings(lastConnectionStatusChangeTimeStamp: Date?) {
        reconcileConfiguration()
        // Also while nothing may be sent, so that a later change of the account is noticed.
        let isDestinationChecked = checkAutomaticReadings(configuration.backfillDestination, Date(timeIntervalSinceNow: -Self.lookback), false)
        guard canUpload else { return }
        // Otherwise this upload would pass a reading that only the old account has, and never return to it.
        guard isDestinationChecked || !BgReadingsAccessor.hasUploadState(for: .dexcomShare) else { return }
        guard uploadTask == nil else {
            needsAnotherUploadPass = true
            return
        }
        let currentGeneration = generation
        uploadTask = Task { [weak self] in
            guard let self else { return }
            await self.uploadIfNeeded(lastConnectionStatusChangeTimeStamp: lastConnectionStatusChangeTimeStamp)
            guard self.generation == currentGeneration else { return }
            self.uploadTask = nil
            if self.needsAnotherUploadPass {
                self.needsAnotherUploadPass = false
                self.uploadLatestBgReadings(lastConnectionStatusChangeTimeStamp: lastConnectionStatusChangeTimeStamp)
            }
        }
    }

    private var canUpload: Bool {
        configuration.canAuthenticate && configuration.serialNumber?.isEmpty == false && scheduleIsOn
    }

    private var scheduleIsOn: Bool {
        !defaults.dexcomShareUploadUseSchedule || defaults.dexcomShareUploadSchedule?.indicatesOn(forWhen: Date()) != false
    }

    @discardableResult private func reconcileConfiguration() -> Bool {
        let updated = Configuration(defaults)
        guard configuration != updated else { return false }
        if configuration.enabled != updated.enabled {
            activityHandler(.standard(.configuration(.dexcomShareUploadChanged(enabled: updated.enabled))))
        }
        configuration = updated
        generation = UUID()
        sessionId = nil
        loginTask?.cancel()
        loginTask = nil
        loginTaskID = nil
        uploadTask?.cancel()
        uploadTask = nil
        needsAnotherUploadPass = false
        refusedReadings = .init()
        refusedOnce = []
        sentOneByOne = []
        state.reset()
        return true
    }

    /// Compare the actual settings as well as the generation: KVO delivery can be queued behind a response.
    private func requireCurrent(_ config: Configuration, generation: UUID) throws {
        guard self.generation == generation, Configuration(defaults) == config, !Task.isCancelled else {
            throw CancellationError()
        }
    }

    private func authenticate(_ config: Configuration, generation: UUID, force: Bool = false) async throws -> String {
        try requireCurrent(config, generation: generation)
        if let loginTask { return try await loginTask.value }
        if !force, let sessionId { return sessionId }
        let taskID = UUID()
        state.isChecking = true
        let task = Task { () throws -> String in
            let accountData = try await self.request(
                config, path: ConstantsDexcomShare.dexcomShareFollowAuthPath,
                body: ["accountName": config.username!, "password": config.password!, "applicationId": ConstantsDexcomShare.applicationId],
                generation: generation, authentication: true
            )
            let accountID = try self.decodeIdentifier(accountData)
            let loginData = try await self.request(
                config, path: ConstantsDexcomShare.dexcomShareFollowLoginPath,
                body: ["accountId": accountID, "password": config.password!, "applicationId": ConstantsDexcomShare.applicationId],
                generation: generation, authentication: true
            )
            return try self.decodeIdentifier(loginData)
        }
        loginTask = task
        loginTaskID = taskID
        defer {
            if loginTaskID == taskID {
                loginTask = nil
                loginTaskID = nil
                state.isChecking = false
            }
        }
        let result = try await task.value
        try requireCurrent(config, generation: generation)
        sessionId = result
        // A valid account does not resolve a previous upload or receiver error.
        state.authenticationError = nil
        state.lastConnection = Date()
        activityHandler(.detailed(.integration(name: .dexcomShareUploadAccount, activity: .succeeded(itemCount: nil))))
        trace("Dexcom Share upload account verified", log: log, category: ConstantsLog.categoryDexcomShareUploadManager, type: .info)
        return result
    }

    // MARK: - Uploading

    /// Preserves the existing reading cursor and filtering. Acceptance time is tracked separately for the UI.
    func uploadIfNeeded(lastConnectionStatusChangeTimeStamp: Date?) async {
        reconcileConfiguration()
        guard canUpload else { return }
        let config = configuration
        let currentGeneration = generation
        do {
            var token: String
            do {
                token = try await authenticate(config, generation: currentGeneration)
            } catch {
                recordAuthenticationError(error, generation: currentGeneration)
                return
            }
            try requireCurrent(config, generation: currentGeneration)
            guard canUpload else { return }
            // A cursor from months ago must not turn the intended eight-hour upload into tens of
            // thousands of readings (HTTP 413). Keep the stored cursor until an upload is accepted.
            let earliest = Date(timeIntervalSinceNow: -Self.lookback)
            let fromDate = max(defaults.timeStampLatestDexcomShareUploadedBgReading ?? earliest, earliest)
            let destination = config.backfillDestination
            var delivered = backfillReceipts(for: destination, since: earliest)
            var cursor = defaults.timeStampLatestDexcomShareUploadedBgReading
            var batchRefusal: ShareError?
            if let batch = makeBatch(fromDate, lastConnectionStatusChangeTimeStamp), !batch.readings.isEmpty {
                let uploadStartedAt = Date()
                do {
                    try await postReadings(batch.readings, configuration: config, generation: currentGeneration, token: &token)
                    // Persist the dispositions before advancing the cursor to avoid replaying normal rows as backfill.
                    if !batch.evaluatedWatchReadings.isEmpty {
                        delivered.formUnion(batch.evaluatedWatchReadings)
                        saveBackfillReceipts(delivered, for: destination, since: earliest)
                    }
                    cursor = batch.latestReading
                    defaults.timeStampLatestDexcomShareUploadedBgReading = cursor
                    recordUploadSuccess(count: batch.readings.count)
                    trace("Dexcom Share upload accepted: readings=%{public}@ newest=%{public}@ elapsedMs=%{public}@", log: log,
                          category: ConstantsLog.categoryDexcomShareUploadManager, type: .info,
                          batch.readings.count.description, batch.latestReading.ISO8601Format(),
                          Int(Date().timeIntervalSince(uploadStartedAt) * 1_000).description)
                } catch let error as ShareError where error.isAboutReadings { batchRefusal = error }
            }

            var backfilledCount = 0
            // Chosen again before each request, because the Watch can report meanwhile that it sent one.
            var refusals = 0
            var refusal: ShareError?
            while refusals < 3 {
                guard let reading = nextAutomaticReading(destination, earliest, refusedReadings.dates) else {
                    refusedReadings.forgetWhenDue()
                    break
                }
                do {
                    let isSent = try await postReadings([reading.payload], configuration: config, generation: currentGeneration, token: &token) {
                        // Its value can have changed, too.
                        self.nextAutomaticReading(destination, earliest, self.refusedReadings.dates).map {
                            $0.measuredAt == reading.measuredAt && NSDictionary(dictionary: $0.payload).isEqual(to: reading.payload)
                        } == true
                    }
                    guard isSent else { continue }
                    reading.markAsSent?()
                    backfilledCount += 1
                } catch let error as ShareError where error.isAboutReadings {
                    refusedReadings.insert(reading.measuredAt)
                    refusals += 1
                    refusal = error
                }
            }
            // As before, not after a refused batch.
            let backfill = cursor.map { batchRefusal == nil && $0 >= earliest ? makeBackfill(earliest, $0, delivered) : [] } ?? []
            for reading in backfill where !delivered.contains(reading.measuredAt) {
                // A duplicate response can only confirm the one historical value in this request.
                try await postReadings([reading.payload], configuration: config, generation: currentGeneration, token: &token)
                delivered.insert(reading.measuredAt)
                saveBackfillReceipts(delivered, for: destination, since: earliest)
                backfilledCount += 1
            }
            if backfilledCount > 0 {
                recordUploadSuccess(count: backfilledCount)
                trace("Dexcom Share accepted %{public}@ recovered readings",
                      log: log, category: ConstantsLog.categoryDexcomShareUploadManager, type: .info, backfilledCount.description)
            }
            if let refusal = batchRefusal ?? refusal { throw refusal }
        } catch {
            guard isCurrent(currentGeneration), !(error is CancellationError) else { return }
            state.uploadError = errorMessage(error)
            activityHandler(.standard(.integration(name: .dexcomShareUpload, activity: .failed)))
            trace("Dexcom Share upload failed: %{public}@", log: log,
                  category: ConstantsLog.categoryDexcomShareUploadManager, type: .error, Self.diagnosticCode(for: error))
            if let error = error as? ShareError,
               ["MonitoredReceiverSerialNumberDoesNotMatch", "MonitoredReceiverNotAssigned"].contains(error.code) {
                messageHandler?(Texts_DexcomShareTestResult.uploadErrorWarning, errorMessage(error))
            }
        }
    }

    /// Returns false when the readings were not wanted any more, also after a renewed login.
    @discardableResult
    private func postReadings(_ readings: [[String: Any]], configuration config: Configuration,
                              generation currentGeneration: UUID, token: inout String, isWanted: () -> Bool = { true }) async throws -> Bool {
        guard let serialNumber = config.serialNumber else { throw CancellationError() }
        let body: [String: Any] = ["Egvs": readings, "SN": serialNumber, "TA": -5]
        var retriedSession = false
        var restartedMonitoring = false
        while true {
            try requireCurrent(config, generation: currentGeneration)
            guard scheduleIsOn else { throw CancellationError() }
            guard isWanted() else { return false }
            do {
                _ = try await request(
                    config, path: ConstantsDexcomShare.dexcomShareUploadPostReceiverEgvRecordsPath,
                    body: body, query: [.init(name: "sessionId", value: token)], generation: currentGeneration
                )
                break
            } catch let error as ShareError {
                if error.code == "DuplicateEgvPosted" {
                    // One known reading refuses the whole request. Sent one by one, the others arrive. One that is refused gets a
                    // second chance with the next upload. After that, it must not hold back the others.
                    var refusal: ShareError?
                    for reading in readings where readings.count > 1 {
                        let time = reading["ST"] as? String ?? ""
                        guard !sentOneByOne.contains(time) else { continue }
                        do {
                            try await postReadings([reading], configuration: config, generation: currentGeneration, token: &token)
                            sentOneByOne.insert(time)
                        } catch let error as ShareError where error.isAboutReadings {
                            if refusedOnce.insert(time).inserted { refusal = error }
                        }
                    }
                    if let refusal { throw refusal }
                    if readings.count > 1 { (refusedOnce, sentOneByOne) = ([], []) }
                    break
                }
                if ["SessionNotValid", "SessionIdNotFound"].contains(error.code), !retriedSession {
                    retriedSession = true
                    trace("Dexcom Share upload retry: renewing expired session", log: log,
                          category: ConstantsLog.categoryDexcomShareUploadManager, type: .debug)
                    sessionId = nil
                    do {
                        token = try await authenticate(config, generation: currentGeneration, force: true)
                    } catch {
                        recordAuthenticationError(error, generation: currentGeneration)
                        throw CancellationError()
                    }
                } else if error.code == "MonitoringSessionNotActive", !restartedMonitoring {
                    restartedMonitoring = true
                    trace("Dexcom Share upload recovery: starting monitoring session", log: log,
                          category: ConstantsLog.categoryDexcomShareUploadManager, type: .debug)
                    _ = try await request(
                        config, path: ConstantsDexcomShare.dexcomShareUploadStartRemoteMonitoringSessionPath,
                        query: [.init(name: "sessionId", value: token), .init(name: "serialNumber", value: config.serialNumber!)],
                        generation: currentGeneration
                    )
                } else {
                    throw error
                }
            }
        }
        try requireCurrent(config, generation: currentGeneration)
        return true
    }

    private func recordUploadSuccess(count: Int) {
        state.lastConnection = Date()
        state.lastUpload = state.lastConnection
        state.uploadError = nil
        activityHandler(.detailed(.integration(name: .dexcomShareUpload, activity: .succeeded(itemCount: count))))
    }

    private func backfillReceipts(for destination: String, since earliest: Date) -> Set<Date> {
        let saved = defaults.dictionary(forKey: Self.backfillReceiptKey)
        return Set((saved?[destination] as? [Date] ?? []).filter { $0 >= earliest })
    }

    private func saveBackfillReceipts(_ receipts: Set<Date>, for destination: String, since earliest: Date) {
        var saved = defaults.dictionary(forKey: Self.backfillReceiptKey) as? [String: [Date]] ?? [:]
        saved[destination] = receipts.sorted()
        saved = saved.mapValues { $0.filter { $0 >= earliest } }.filter { !$0.value.isEmpty }
        defaults.set(saved, forKey: Self.backfillReceiptKey)
    }

    private func isCurrent(_ generation: UUID) -> Bool {
        self.generation == generation && Configuration(defaults) == configuration
    }

    private func recordAuthenticationError(_ error: Error, generation: UUID) {
        guard isCurrent(generation), !(error is CancellationError) else { return }
        state.authenticationError = errorMessage(error)
        activityHandler(.standard(.integration(name: .dexcomShareUploadAccount, activity: .failed)))
        trace("Dexcom Share upload account verification failed: %{public}@", log: log,
              category: ConstantsLog.categoryDexcomShareUploadManager, type: .error, Self.diagnosticCode(for: error))
        sessionId = nil
    }

    // MARK: - Requests and errors

    private struct ShareError: Error {
        let code: String
        var httpStatus: Int? = nil

        /// Dexcom answers with status 500 and a code of its own when it refuses a reading. Without such a code, only these statuses
        /// are about what was sent. Everything else is an outage or an account problem, which the next request would have, too.
        var isAboutReadings: Bool {
            if let httpStatus, httpStatus == 429 || httpStatus > 500 { return false }
            if ["HTTP 400", "HTTP 413", "HTTP 422"].contains(code) { return true }
            return !["HTTP ", "InvalidResponse", "InvalidLoginResponse", "Session", "Monitor", "SSO_"].contains { code.hasPrefix($0) }
        }
    }

    /// Only known codes are safe to put in developer traces. Error descriptions, userInfo,
    /// unknown domains and server-provided text can contain request URLs or account/session details.
    static func diagnosticCode(for error: Error) -> String {
        if let error = error as? ShareError {
            let status = error.httpStatus.map { "HTTP \($0)" }
            switch error.code.lowercased() {
            case "duplicateegvposted", "sessionnotvalid", "sessionidnotfound", "monitoringsessionnotactive",
                 "monitoredreceiverserialnumberdoesnotmatch", "monitoredreceivernotassigned",
                 "sso_authenticateaccountnotfound", "sso_authenticatepasswordinvalid",
                 "sso_authenticatemaxattemptsexceeed", "sso_authenticatemaxattemptsexceeded",
                 "invalidloginresponse", "invalidresponse":
                return [status, error.code].compactMap { $0 }.joined(separator: " ")
            default:
                return status ?? "Unrecognized Dexcom error"
            }
        }
        let error = error as NSError
        let domain = [NSURLErrorDomain, NSCocoaErrorDomain, NSPOSIXErrorDomain].contains(error.domain) ? error.domain : "NSError"
        return "\(domain) code=\(error.code)"
    }

    private func decodeIdentifier(_ data: Data) throws -> String {
        guard let value = try? JSONDecoder().decode(String.self, from: data),
              UUID(uuidString: value) != nil, value != ConstantsDexcomShare.failedSessionId else {
            throw ShareError(code: "InvalidLoginResponse")
        }
        return value
    }

    private func request(
        _ config: Configuration, path: String, body: [String: Any]? = nil,
        query: [URLQueryItem] = [], generation: UUID, authentication: Bool = false
    ) async throws -> Data {
        try requireCurrent(config, generation: generation)
        var components = URLComponents(url: config.baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query }
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(
            authentication ? "Dexcom%20Share/3.0.2.11 CFNetwork/1390 Darwin/22.0.0" : "Dexcom Share/3.0.2.11 CFNetwork/711.2.23 Darwin/14.0.0",
            forHTTPHeaderField: "User-Agent"
        )
        request.httpBody = try body.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
        trace("Dexcom Share request started: %{public}@", log: log,
              category: ConstantsLog.categoryDexcomShareUploadManager, type: .debug, path)
        let requestStartedAt = Date()
        do {
            let (data, response) = try await session.data(for: request)
            try requireCurrent(config, generation: generation)
            guard let response = response as? HTTPURLResponse else { throw ShareError(code: "InvalidResponse") }
            // An empty body is only successful with a successful HTTP status. Never advance the cursor on HTTP errors.
            guard (200...299).contains(response.statusCode) else {
                let code = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                throw ShareError(code: code?["Code"] as? String ?? "HTTP \(response.statusCode)", httpStatus: response.statusCode)
            }
            trace("Dexcom Share request finished: %{public}@ HTTP=%{public}@ elapsedMs=%{public}@", log: log,
                  category: ConstantsLog.categoryDexcomShareUploadManager, type: .debug, path,
                  response.statusCode.description, Int(Date().timeIntervalSince(requestStartedAt) * 1_000).description)
            return data
        } catch {
            // Settings changes deliberately cancel obsolete requests; those are not service failures.
            if isCurrent(generation), !(error is CancellationError) {
                trace("Dexcom Share request failed: %{public}@ %{public}@ elapsedMs=%{public}@", log: log,
                      category: ConstantsLog.categoryDexcomShareUploadManager, type: .error,
                      path, Self.diagnosticCode(for: error), Int(Date().timeIntervalSince(requestStartedAt) * 1_000).description)
            }
            throw error
        }
    }

    private func errorMessage(_ error: Error) -> String {
        guard let error = error as? ShareError else {
            // Use the localized message for Settings; developer traces only use diagnosticCode.
            return (error as NSError).localizedDescription
        }
        switch error.code.lowercased() {
        case "sso_authenticateaccountnotfound", "sso_authenticatepasswordinvalid":
            return Texts_Common.invalidAccountOrPassword
        case "sso_authenticatemaxattemptsexceeed", "sso_authenticatemaxattemptsexceeded":
            return Texts_DexcomShareTestResult.authenticateMaxAttemptsExceeded
        case "monitoredreceiverserialnumberdoesnotmatch":
            return Texts_DexcomShareTestResult.monitoredReceiverSNDoesNotMatch
        case "monitoredreceivernotassigned":
            return Texts_SettingsView.shareUploadReceiverNotAssigned
        case "http 413":
            return Texts_SettingsView.shareUploadTooLarge
        default:
            return Texts_SettingsView.followerConnectionFailed
        }
    }
}
