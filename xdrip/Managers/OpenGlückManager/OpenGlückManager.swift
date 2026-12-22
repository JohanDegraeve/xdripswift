import Foundation
import OG
import os

public class OpenGlückManager: NSObject, OpenGluckSyncClientDelegate {
    // MARK: - public properties

    // MARK: - private properties

    /// to solve problem that sometemes UserDefaults key value changes is triggered twice for just one change
    private let keyValueObserverTimeKeeper: KeyValueObserverTimeKeeper = .init()

    /// for logging
    private var log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryOpenGlückManager)

    /// reference to coredatamanager
    private var coreDataManager: CoreDataManager

    /// reference to BgReadingsAccessor
    private var bgReadingsAccessor: BgReadingsAccessor

    /// is OpenGlück fully initiazed or not, that includes checking if OpenGlück is available, created successfully bloodGlucoseType, user authorized - value will get changed
    private var openGlückInitialized = false

    /// reference to the OpenGlück client, should be used only if we're sure OpenGlück is supported on the device
    private var openGlückClient: OpenGluckClient?
    private var openGlückSyncClient: OpenGluckSyncClient?
    
    /// dismisses low notifications 30m after low record
    private let dismissLowAfter: TimeInterval = 30 * 60 // 30m
    private var lastLowRecordAt: Date? = nil

    // MARK: - intialization

    init(coreDataManager: CoreDataManager) {
        // initialize non optional private properties
        self.coreDataManager = coreDataManager
        bgReadingsAccessor = BgReadingsAccessor(coreDataManager: coreDataManager)

        // call super.init
        super.init()

        // listen for changes to userdefaults
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.openGlückEnabled.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.openGlückUploadEnabled.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.openGlückHostname.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.openGlückToken.rawValue, options: .new, context: nil)

        // call initializeOpenGlück, set openGlückInitialized according to result of initialization
        openGlückInitialized = initializeOpenGlück()

        // do first store
        storeBgReadings()
    }

    // MARK: - private functions

    /// checks if OpenGlück enabled, creates client
    /// - returns:
    ///     - result which indicates if initialize was successful or not
    ///
    /// the return value of the function does not depend on UserDefaults.standard.openGlückEnabled - this setting needs to be verified each time there's  an new reading to store
    private func initializeOpenGlück() -> Bool {
        openGlückClient = nil
        openGlückSyncClient = nil
        guard UserDefaults.standard.openGlückEnabled, let openGlückHostname =  UserDefaults.standard.openGlückHostname, let openGlückToken = UserDefaults.standard.openGlückToken else { return false }

        openGlückClient = OpenGluckClient(hostname: openGlückHostname, token: openGlückToken, target: "xdripswift")
        Task {
            let openGlückSyncClient = OpenGluckSyncClient()
            await openGlückSyncClient.setDelegate(self)
            self.openGlückSyncClient = openGlückSyncClient
        }

        // all checks ok , return true
        return true
    }
    
    public func getClient() -> OpenGluckClient? {
        openGlückClient
    }
    
    /// identifies the iPhone on the server, the Watch uses the same id so that both upload the same records
    static var deviceId: String { UIDevice.current.identifierForVendor?.uuidString ?? "(unknown-ifv)" }

    /// readings are uploaded again at most this far back
    private static let maximumUploadAge: TimeInterval = 7 * 24 * 60 * 60 // 1 week

    /// number of times readings arrived late, to know if some arrived while an upload was in progress
    private var lateReadingsCount = 0

    /// To be called before storing readings that can be older than those already uploaded, e.g. when the Watch delivers
    /// what it collected while it was away. The next successful upload will include all readings since then.
    func willStoreReadings(since date: Date) {
        guard UserDefaults.standard.openGlückEnabled else { return }
        lateReadingsCount += 1
        UserDefaults.standard.openGlückUploadAgainSince = min(date, UserDefaults.standard.openGlückUploadAgainSince ?? date)
    }

    /// Start of the readings to load for an upload.
    /// - parameters:
    ///     - latest : timestamp of the latest reading uploaded, if any
    ///     - lateSince : timestamp of the oldest reading that arrived late, if any
    static func uploadStart(latest: Date?, lateSince: Date?, now: Date) -> Date {
        // the values of the last historic records can still change, because of post-processing
        let regular = latest?.addingTimeInterval(-OpenGluckRecordSelection.historicAge) ?? now.addingTimeInterval(-24 * 60 * 60)
        let start = max(min(regular, lateSince ?? regular), now.addingTimeInterval(-maximumUploadAge))
        // the historic record is the first reading of its slot, so always load full slots
        return OpenGluckRecordSelection.slotStart(of: start)
    }

    /// stores latest readings in OpenGlück, only if OG supported, authorized, enabled in settings
    public func storeBgReadings() {
        // OpenGlück setting must be on, and OG must be initialized successfully
        if !UserDefaults.standard.openGlückEnabled || !openGlückInitialized { return }

        guard let openGlückClient = openGlückClient else { return }

        let now = Date()
        let latest = UserDefaults.standard.timeStampLatestOpenGlückBgReading
        let lateSince = UserDefaults.standard.openGlückUploadAgainSince
        let lateReadingsCount = self.lateReadingsCount
        let modelName = OpenGluckRecordSelection.modelName
        let deviceId = Self.deviceId

        // NOTE: we upload finalValue, not calculatedValue: smoothing is no longer applied when readings are stored but by
        // post processing, so calculatedValue is now the unsmoothed value. To stay close to the former "smooth Libre values"
        // behaviour, enable smoothing with the Savitzky-Golay algorithm and the strong strength.

        if UserDefaults.standard.openGlückUploadEnabled {
            let bgReadings = bgReadingsAccessor.getLatestBgReadings(limit: nil, fromDate: Self.uploadStart(latest: latest, lateSince: lateSince, now: now), forSensor: nil, ignoreRawData: true, ignoreCalculatedValue: false, includingStartDate: true)
            let (historics, scans) = OpenGluckRecordSelection.split(bgReadings, now: now, timeStamp: { $0.timeStamp })
            // NOTE: when Libre smoothing is enabled, we kind of lose scan records and only have one available; if we don't want this
            // we should store scan readings and re-upload them later -- though not sure this is a feature we'd want
            let glucoseRecords = historics.map {
                OpenGluckGlucoseRecord(timestamp: $0.timeStamp, mgDl: Int(round($0.finalValue)), recordType: "historic")
            } + scans.map {
                OpenGluckGlucoseRecord(timestamp: $0.timeStamp, mgDl: Int(round($0.finalValue)), recordType: "scan")
            }
            guard !glucoseRecords.isEmpty else { return }
            // only historic records move the timestamp, scans will be uploaded again as historic later
            // nil when we only have scans, e.g. when all readings of the last day are more recent than historicAge
            let latestUploaded = historics.last?.timeStamp
            Task {
                do {
                    // we don't need to specifically upload instant glucose records as this will update the latest scan record,
                    // and all records uploaded here also end up in the instant glucose records
                    let device = OpenGluckDevice(modelName: modelName, deviceId: deviceId)
                    _ = try await openGlückClient.upload(currentCgmProperties: CgmCurrentDeviceProperties(hasRealTime: true, realTimeInterval: OpenGluckRecordSelection.realTimeInterval), device: device, glucoseRecords: glucoseRecords)
                    await MainActor.run { self.didUpload(until: latestUploaded, lateReadingsCount: lateReadingsCount) }
                } catch {
                    trace("Could not upload to OpenGlück", log: self.log, category: ConstantsLog.categoryOpenGlückManager, type: .error, error.localizedDescription)
                }
            }
        } else {
            // limit to 2016, just to avoid a huge array is being returned here
            let isLate = lateSince.map { late in latest.map { late <= $0 } ?? false } ?? false
            let bgReadings = bgReadingsAccessor.getLatestBgReadings(limit: 2016, fromDate: isLate ? lateSince : latest, forSensor: nil, ignoreRawData: true, ignoreCalculatedValue: false, includingStartDate: isLate)
            let instantGlucoseRecords = OpenGluckRecordSelection.distinct(bgReadings, timeStamp: { $0.timeStamp }).map {
                OpenGluckInstantGlucoseRecord(timestamp: $0.timeStamp, mgDl: Int(round($0.finalValue)), modelName: modelName, deviceId: deviceId)
            }
            guard let latestUploaded = instantGlucoseRecords.last?.timestamp else { return }
            Task {
                do {
                    let result = try await openGlückClient.upload(instantGlucoseRecords: instantGlucoseRecords)
                    if result.success {
                        await MainActor.run { self.didUpload(until: latestUploaded, lateReadingsCount: lateReadingsCount) }
                    }
                } catch {
                    trace("Could not upload to OpenGlück", log: self.log, category: ConstantsLog.categoryOpenGlückManager, type: .error, error.localizedDescription)
                }
            }
        }
    }

    /// to be called on the main thread after a successful upload
    private func didUpload(until latestUploaded: Date?, lateReadingsCount: Int) {
        if let latestUploaded {
            let latest = UserDefaults.standard.timeStampLatestOpenGlückBgReading
            UserDefaults.standard.timeStampLatestOpenGlückBgReading = max(latestUploaded, latest ?? latestUploaded)
        }
        // keep the date if more late readings arrived during the upload, as they were not part of it
        if lateReadingsCount == self.lateReadingsCount {
            UserDefaults.standard.openGlückUploadAgainSince = nil
        }
    }

    public func getClient() -> OpenGluckClient {
        return openGlückClient!
    }
    
    /// whether we should dismiss a low notification — typically this happens when a low has been recorded in the last 30 minutes
    public func shouldDismissLow(at: Date) async -> Bool {
        guard let openGlückSyncClient else { return false }

        if let lastLowRecordAt, at >= lastLowRecordAt && at <= lastLowRecordAt.addingTimeInterval(dismissLowAfter) {
            trace("shouldDismissLow => true (cache)", log: self.log, category: ConstantsLog.categoryOpenGlückManager, type: .info, "Low bg reading at \(at) should be dismissed because of a low at \(lastLowRecordAt)")
            return true
        }
        
        // get the latest low
        do {
            if let latest = try await openGlückSyncClient.getLastData(), let lows = latest.lowRecords {
                lastLowRecordAt = lows
                    .filter { !$0.deleted }
                    .filter {at >= $0.timestamp && at <= $0.timestamp.addingTimeInterval(dismissLowAfter) }
                    .sorted(by: { $0.timestamp > $1.timestamp })
                    .first?.timestamp
            }
            if let lastLowRecordAt, at >= lastLowRecordAt && at <= lastLowRecordAt.addingTimeInterval(dismissLowAfter) {
                trace("shouldDismissLow => true (sync)", log: self.log, category: ConstantsLog.categoryOpenGlückManager, type: .info, "Low bg reading at \(at) should be dismissed because of a low at \(lastLowRecordAt)")
                return true
            }
        } catch {
            // ignore errors
            trace("Caught error while syncing OpenGlück, ignoring", log: self.log, category: ConstantsLog.categoryOpenGlückManager, type: .error, error.localizedDescription)
        }
        
        return false
    }

    // MARK: - observe function

    /// when UserDefaults openGlückEnabled, openGlückUploadEnabled or openGlückToken changes, then reinitialize the property openGlückInitialized
    override public func observeValue(forKeyPath keyPath: String?, of _: Any?, change _: [NSKeyValueChangeKey: Any]?, context _: UnsafeMutableRawPointer?) {
        if let keyPath = keyPath {
            if let keyPathEnum = UserDefaults.Key(rawValue: keyPath) {
                switch keyPathEnum {
                case UserDefaults.Key.openGlückEnabled, UserDefaults.Key.openGlückUploadEnabled, UserDefaults.Key.openGlückHostname, UserDefaults.Key.openGlückToken:
                    openGlückInitialized = initializeOpenGlück()
                    storeBgReadings()

                default:
                    break
                }
            }
        }
    }
}
