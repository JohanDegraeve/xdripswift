
import Foundation
import CoreData
import os

class BgReadingsAccessor: ObservableObject {

    // MARK: - Properties

    /// for logging
    private var log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryApplicationDataBgReadings)

    /// CoreDataManager to use
    private let coreDataManager:CoreDataManager

    // MARK: - initializer

    init(coreDataManager:CoreDataManager) {

        self.coreDataManager = coreDataManager

    }

    // MARK: - public functions

    func saveChanges() { coreDataManager.saveChangesSynchronously() }

    /// The readings of an automatic handoff that a service doesn't have and should get now, oldest first. The rows themselves are
    /// the queue: this is decided again before each upload. Empty while the state of the service can't be read or saved.
    /// The `refused` ones are left out first, so that a neighbour can take their place.
    func automaticReadingsToUpload(to service: DirectWatchUploadService, destination: String, since earliest: Date, lastUpload: Date?,
                                   minutesApart: Double, refused: Set<Date> = []) -> [BgReading] {
        // One interval more, for the neighbours of the first one.
        guard let (nearby, uploads, changedAt) = checkedReadings(for: service, destination: destination,
                                                      since: earliest.addingTimeInterval(-minutesApart * 60), lastUpload: lastUpload) else { return [] }
        let sent = Self.sentFlag(of: service)
        let waiting = nearby.filter {
            $0.timeStamp >= earliest && $0.isAutomaticWatchReading && !$0[keyPath: sent] && !$0.isSuppressedByFiveMinuteCadence && $0.calculatedValue > 0
                && !refused.contains($0.timeStamp)
        }.filter { row in
            // Unless they may be close together, none fits between two uploads of a period, also when the Watch took over for a moment.
            2 * minutesApart <= ServiceState.longestPause || !uploads.contains { $0.contains(row.timeStamp) }
        }
        // A reading of a manual handoff keeps its flag, but an earlier destination got it.
        let taken = nearby.filter { $0[keyPath: sent] && ($0.isAutomaticWatchReading || $0.timeStamp >= changedAt) }.map(\.timeStamp)
        return BgReading.spaced(waiting, by: \.timeStamp, taken: taken + uploads.flatMap { [$0.start, $0.end] }, minutesApart: minutesApart)
    }

    /// What is known about a service apart from the flags of the rows. Saved only once an automatic handoff has delivered readings.
    private struct ServiceState: Codable, Equatable {
        /// A digest, because an address can contain a password.
        var destination: String
        /// The iPhone's last upload before the destination changed. The new one doesn't have it.
        var ignoredUpload: Date?
        var changedAt: Date?
        /// The periods in which the iPhone uploaded without a longer interruption.
        var uploads: [DateInterval] = []
        /// Rows of the iPhone that count as sent only because the Watch sent its copy in an automatic handoff.
        var sentByWatch: Set<Date>? = []
        /// In minutes, between two uploads of the same period.
        static let longestPause = 6.0

        mutating func add(_ upload: Date) {
            guard let last = uploads.last else { return uploads = [.init(start: upload, end: upload)] }
            guard upload > last.end else { return }
            if upload.timeIntervalSince(last.end) <= Self.longestPause * 60 {
                uploads[uploads.count - 1].end = upload
            } else {
                uploads.append(.init(start: upload, end: upload))
            }
        }
    }

    static func stateKey(of service: DirectWatchUploadService) -> String { "automaticReadings.\(service.rawValue)" }

    private static func sentFlag(of service: DirectWatchUploadService) -> ReferenceWritableKeyPath<BgReading, Bool> {
        service == .nightscout ? \.watchNightscoutOwned : \.watchDexcomShareOwned
    }

    /// Whether a reading of an automatic handoff ever arrived for this service.
    static func hasUploadState(for service: DirectWatchUploadService) -> Bool { savedState(of: service) != nil }

    /// The iPhone's own rows of which the service has the Watch's copy, possibly with a time some seconds apart.
    static func sentByWatch(to service: DirectWatchUploadService) -> Set<Date> { savedState(of: service)?.sentByWatch ?? [] }

    private static func savedState(of service: DirectWatchUploadService) -> ServiceState? {
        UserDefaults.standard.data(forKey: stateKey(of: service)).flatMap { try? JSONDecoder().decode(ServiceState.self, from: $0) }
    }

    /// The Watch says which services have its copy of a reading.
    static func markAsSent(_ row: BgReading, nightscout: Bool, dexcomShare: Bool, isAutomatic: Bool, defaults: UserDefaults = .standard) {
        for (service, isSent, lastUpload) in [(DirectWatchUploadService.nightscout, nightscout, defaults.timeStampLatestNightscoutUploadedBgReading),
                                              (.dexcomShare, dexcomShare, defaults.timeStampLatestDexcomShareUploadedBgReading)] where isSent {
            if isAutomatic {
                // The iPhone's own row counts as sent once its upload has come that far. Then it also corrects it.
                guard row.isAutomaticWatchReading || row.timeStamp > lastUpload ?? .distantPast else { continue }
                // Nightscout's copy of a hidden one may have been deleted since. Otherwise it would keep its neighbours out.
                if service == .nightscout, row.isAutomaticWatchReading, row.isSuppressedByFiveMinuteCadence { continue }
            }
            if isAutomatic, !row.isAutomaticWatchReading, !row[keyPath: sentFlag(of: service)], var state = savedState(of: service) {
                state.sentByWatch = (state.sentByWatch ?? []).union([row.timeStamp])
                defaults.set(try? JSONEncoder().encode(state), forKey: stateKey(of: service))
            }
            row[keyPath: sentFlag(of: service)] = true
        }
    }

    /// The flags belong to one address or account. When there is another one, it gets the readings, too. Returns the rows and the
    /// iPhone's own uploads that this destination has, or nil when that is not certain now.
    /// `beforeImport`: the first readings are about to arrive.
    func checkedReadings(for service: DirectWatchUploadService, destination: String, since earliest: Date,
                         lastUpload: Date?, beforeImport: Bool = false) -> (rows: [BgReading], uploads: [DateInterval], changedAt: Date)? {
        let defaults = UserDefaults.standard
        let key = Self.stateKey(of: service)
        // Also those just before the period, because they keep out their neighbours in it.
        guard let rows = try? automaticOrSentReadings(since: earliest.addingTimeInterval(-ServiceState.longestPause * 60)) else { return nil }
        let saved = Self.savedState(of: service)
        guard saved != nil || beforeImport || rows.contains(where: \.isAutomaticWatchReading) else { return ([], [], .distantPast) }
        let digest = destination.sha256()
        var state = saved ?? .init(destination: digest)
        // Without a saved state, nobody knows who got them.
        if saved?.destination != digest {
            // Those of a manual handoff keep their flag, as without an automatic one.
            rows.filter { $0.isAutomaticWatchReading || saved?.sentByWatch?.contains($0.timeStamp) == true }
                .forEach { $0[keyPath: Self.sentFlag(of: service)] = false }
            guard coreDataManager.saveChangesSynchronously() else { return nil }
            if saved != nil { state = .init(destination: digest, ignoredUpload: lastUpload, changedAt: Date()) }
        }
        if lastUpload != state.ignoredUpload {
            state.ignoredUpload = nil
            if let lastUpload { state.add(lastUpload) }
        }
        state.uploads.removeAll { $0.end < earliest }
        state.sentByWatch = state.sentByWatch?.filter { $0 >= earliest }
        if state != saved { defaults.set(try? JSONEncoder().encode(state), forKey: key) }
        return (rows, state.uploads, state.changedAt ?? .distantPast)
    }

    func automaticReadingsInNightscout(since earliest: Date) -> [BgReading] {
        ((try? automaticReadings(since: earliest)) ?? []).filter(\.watchNightscoutOwned)
    }

    func automaticReadings(since earliest: Date) throws -> [BgReading] {
        try automaticOrSentReadings(since: earliest).filter(\.isAutomaticWatchReading)
    }

    private func automaticOrSentReadings(since earliest: Date) throws -> [BgReading] {
        let request: NSFetchRequest<BgReading> = BgReading.fetchRequest()
        request.predicate = NSPredicate(format: "timeStamp >= %@ AND (id BEGINSWITH %@ OR watchNightscoutOwned == YES OR watchDexcomShareOwned == YES)",
                                        earliest as NSDate, BgReading.automaticWatchIDPrefix)
        return try coreDataManager.mainManagedObjectContext.fetch(request)
    }


    /// - Gives 2 latest readings with calculatedValue != 0, minimum time between the two readings specified by minimumTimeIntervalInMinutes
    ///
    /// - parameters:
    ///     - minimumTimeIntervalInMinutes : minimum time between the two readings in seconds
    /// - returns: 0 1 or 2 readings, minimum time diff between the two readings
    ///     Order by timestamp, descending meaning the reading at index 0 is the youngest
    func get2LatestBgReadings(minimumTimeIntervalInMinutes: Double) -> [BgReading] {

        // assuming there will be at most 1 reading per minute stored, feching minimumTimeIntervalInMinutes readings should be enough, adding 5 to be sure we fetch enough readings
        let readingsToFetch = Int(minimumTimeIntervalInMinutes) + 5

        // to define the fromDate, assume there's one reading every 5 minutes, and multiple with readingsToFetch
        let fromDate = Date(timeIntervalSinceNow: -(Double(readingsToFetch) * 5.0 * 60.0))

        // get latest readings
        let latestReadings = getLatestBgReadings(limit: readingsToFetch, fromDate: fromDate, forSensor: nil, ignoreRawData: true, ignoreCalculatedValue: false)

        // if there's no readings, then return empty array
        if latestReadings.count == 0 {return [BgReading]()}

        // if there's only one reading, then return it
        if latestReadings.count == 1 {return [latestReadings[0]]}

        // there's more than one reading, search the first with time difference >= minimumTimeIntervalInMinutes
        var indexNextReading = 1
        while indexNextReading < latestReadings.count && (abs(latestReadings[indexNextReading].timeStamp.timeIntervalSince(latestReadings[0].timeStamp)) < minimumTimeIntervalInMinutes * 60.0 ) {

            indexNextReading = indexNextReading + 1

        }

        // if indexNextReading = size of latestReadings, then it means we didn't find a second reading with time difference >= minimumTimeIntervalInMinutes, return only the first
        if indexNextReading == latestReadings.count {return [latestReadings[0]]}

        // return the first, and the one found matching the expected time difference
        return [latestReadings[0], latestReadings[indexNextReading]]

    }

    /// Gives readings for which calculatedValue != 0, rawdata != 0, matching sensorid if sensorid not nil, with maximumDays old
    ///
    /// - parameters:
    ///     - limit : maximum amount of readings to return, if nil then no limit in amount
    ///     - howOld : maximum age in days, it will calculate exacte (24 hours) * howOld, if nil then no limit in age
    ///     - forSensor : if not nil, then only readings for the given sensor will be returned - if nil, then sensor is ignored
    ///     - if ignoreRawData = true, then value of rawdata will be ignored
    ///     - if ignoreCalculatedValue = true, then value of calculatedValue will be ignored
    /// - returns: an array with readings, can be empty array.
    ///     Order by timestamp, descending meaning the reading at index 0 is the youngest
    func getLatestBgReadings(limit:Int?, howOld:Int?, forSensor sensor:Sensor?, ignoreRawData:Bool, ignoreCalculatedValue:Bool, includingSuppressed: Bool = false) -> [BgReading] {

        // if maximum age specified then create fromdate
        var fromDate:Date?
        if let howOld = howOld, howOld >= 0 {
            fromDate = Date(timeIntervalSinceNow: Double(-howOld * 60 * 60 * 24))
        }

        return getLatestBgReadings(limit: limit, fromDate: fromDate, forSensor: sensor, ignoreRawData: ignoreRawData, ignoreCalculatedValue: ignoreCalculatedValue, includingSuppressed: includingSuppressed)

    }

    /// Gives readings for which calculatedValue != 0, rawdata != 0, matching sensorid if sensorid not nil, with timestamp higher than fromDate
    ///
    /// - parameters:
    ///     - limit : maximum amount of readings to return, if nil then no limit in amount
    ///     - fromDate : reading must have date > fromDate
    ///     - forSensor : if not nil, then only readings for the given sensor will be returned - if nil, then sensor is ignored
    ///     - if ignoreRawData = true, then value of rawdata will be ignored
    ///     - if ignoreCalculatedValue = true, then value of calculatedValue will be ignored
    /// - returns: an array with readings, can be empty array.
    ///     Order by timestamp, descending meaning the reading at index 0 is the youngest

    func getLatestBgReadings(limit: Int?, fromDate: Date?, forSensor sensor: Sensor?, ignoreRawData: Bool, ignoreCalculatedValue: Bool, includingSuppressed: Bool = false, includingStartDate: Bool = false) -> [BgReading] {

        var returnValue: [BgReading] = []

        // Core Data contexts are not thread-safe. We must run fetches/updates inside
        // performAndWait to ensure all access happens on the context's own queue.
        coreDataManager.mainManagedObjectContext.performAndWait {
            let fetchRequest: NSFetchRequest<BgReading> = BgReading.fetchRequest()
            fetchRequest.sortDescriptors = [NSSortDescriptor(key: #keyPath(BgReading.timeStamp), ascending: false)]
            fetchRequest.returnsObjectsAsFaults = false
            fetchRequest.includesPropertyValues = true
            fetchRequest.relationshipKeyPathsForPrefetching = ["sensor"]

            var subPredicates = [NSPredicate]()

            if let fromDate = fromDate {
                subPredicates.append(NSPredicate(format: includingStartDate ? "timeStamp >= %@" : "timeStamp > %@", fromDate as NSDate))
            }

            if !includingSuppressed {
                subPredicates.append(NSPredicate(format: "isSuppressedByFiveMinuteCadence == NO"))
            }

            if subPredicates.count > 0 {
                fetchRequest.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: subPredicates)
            }

            if let limit = limit, limit >= 0 {
                fetchRequest.fetchLimit = limit
            }

            do {
                let bgReadings = try fetchRequest.execute()
                let sensorId = sensor?.id
                let ignoreSensorId = (sensorId == nil)

                for bgReading in bgReadings {
                    if !ignoreSensorId {
                        guard let fetchedSensor = bgReading.sensor, fetchedSensor.id == sensorId else { continue }
                    }

                    guard (ignoreCalculatedValue || bgReading.calculatedValue != 0.0) && (ignoreRawData || bgReading.rawData != 0.0) else { continue }

                    returnValue.append(bgReading)

                    if let limit = limit, returnValue.count == limit { break }
                }
            } catch {
                let fetchError = error as NSError

                trace("in getLatestBgReading, Unable to Execute BgReading Fetch Request: %{public}@", log: self.log, category: ConstantsLog.categoryApplicationDataBgReadings, type: .error, fetchError.localizedDescription)
            }
        }

        return returnValue
    }

    /// Nightscout needs the latest downloaded reading even if the five-minute cadence hides it.
    func latestCalculatedReadingTimestamp(after date: Date) -> Date? {
        let context = coreDataManager.mainManagedObjectContext
        return context.performAndWait {
            let request: NSFetchRequest<BgReading> = BgReading.fetchRequest()
            // Filter before limiting the fetch so a newer uncalculated reading cannot hide a valid one.
            request.predicate = NSPredicate(format: "timeStamp > %@ AND calculatedValue != 0", date as NSDate)
            request.sortDescriptors = [NSSortDescriptor(key: #keyPath(BgReading.timeStamp), ascending: false)]
            request.fetchLimit = 1

            do {
                return try context.fetch(request).first?.timeStamp
            } catch {
                trace("Unable to fetch latest calculated reading timestamp: %{public}@", log: log, category: ConstantsLog.categoryApplicationDataBgReadings, type: .error, error.localizedDescription)
                return nil
            }
        }
    }

    /// Snapshot variant that returns value types (thread-safe, no Core Data objects escape)
    ///
    /// Gives readings for which calculatedValue != 0, rawdata != 0, matching sensorid if sensorid not nil, with timestamp higher than fromDate
    ///
    /// - parameters:
    ///     - limit : maximum amount of readings to return, if nil then no limit in amount
    ///     - fromDate : reading must have date > fromDate
    ///     - forSensor : if not nil, then only readings for the given sensor will be returned - if nil, then sensor is ignored
    ///     - if ignoreRawData = true, then value of rawdata will be ignored
    ///     - if ignoreCalculatedValue = true, then value of calculatedValue will be ignored
    /// - returns: an array with 'Snapshot" readings, can be empty array.
    ///     Order by timestamp, descending meaning the reading at index 0 is the youngest
    func getLatestBgReadingSnapshots(limit: Int?, fromDate: Date?, forSensor sensor: Sensor?, ignoreRawData: Bool, ignoreCalculatedValue: Bool, includingSuppressed: Bool = false, includingAutomatic: Bool = true) -> [BgReadingSnapshot] {
        var returnValue: [BgReadingSnapshot] = []

        // Core Data contexts are not thread-safe. We must run fetches/updates inside
        // performAndWait to ensure all access happens on the context's own queue.
        coreDataManager.mainManagedObjectContext.performAndWait {
            let fetchRequest: NSFetchRequest<BgReading> = BgReading.fetchRequest()
            fetchRequest.sortDescriptors = [NSSortDescriptor(key: #keyPath(BgReading.timeStamp), ascending: false)]
            fetchRequest.returnsObjectsAsFaults = false
            fetchRequest.includesPropertyValues = true
            fetchRequest.relationshipKeyPathsForPrefetching = ["sensor"]

            var subPredicates = [NSPredicate]()

            if let fromDate = fromDate {
                subPredicates.append(NSPredicate(format: "timeStamp > %@", NSDate(timeIntervalSince1970: fromDate.timeIntervalSince1970)))
            }

            if !includingSuppressed {
                subPredicates.append(NSPredicate(format: "isSuppressedByFiveMinuteCadence == NO"))
            }

            // Before the limit, so that those of an automatic handoff don't take the place of others.
            if !includingAutomatic {
                subPredicates.append(NSPredicate(format: "NOT (id BEGINSWITH %@)", BgReading.automaticWatchIDPrefix))
            }

            if subPredicates.count > 0 {
                fetchRequest.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: subPredicates)
            }

            if let limit = limit, limit >= 0 {
                fetchRequest.fetchLimit = limit
            }

            do {
                let bgReadings = try fetchRequest.execute()
                let sensorId = sensor?.id
                let ignoreSensorId = (sensorId == nil)

                for bgReading in bgReadings {
                    if !ignoreSensorId {
                        guard let fetchedSensor = bgReading.sensor, fetchedSensor.id == sensorId else { continue }
                    }

                    guard (ignoreCalculatedValue || bgReading.calculatedValue != 0.0) && (ignoreRawData || bgReading.rawData != 0.0) else { continue }

                    // this is the big difference here.
                    // Use snapshots instead of BgReading objects to avoid Core Data crashes.
                    // They’re plain value types, detached from the context, and safe to use on any thread.
                    let calibrationSnapshot: CalibrationSnapshot?
                    if let calibration = bgReading.calibration {
                        calibrationSnapshot = CalibrationSnapshot(id: calibration.id, timeStamp: calibration.timeStamp, slope: calibration.slope, intercept: calibration.intercept, bg: calibration.bg, rawValue: calibration.rawValue)
                    } else {
                        calibrationSnapshot = nil
                    }

                    returnValue.append(BgReadingSnapshot(timeStamp: bgReading.timeStamp, calculatedValue: bgReading.calculatedValue, rawData: bgReading.rawData, finalValue: bgReading.finalValue, adjustedValue: bgReading.adjustedValue?.doubleValue, smoothedValue: bgReading.smoothedValue?.doubleValue, backfilledAt: bgReading.backfilledAt, valueIsFromWatch: bgReading.valueIsFromWatch, watchReceivedAt: bgReading.watchReceivedAt, wasAlsoCollectedByWatch: bgReading.wasAlsoCollectedByWatch, calculatedValueSlope: bgReading.calculatedValueSlope, hideSlope: bgReading.hideSlope, id: bgReading.id, deviceName: bgReading.deviceName, calibrationSnapshot: calibrationSnapshot, sensorID: bgReading.sensor?.id, objectID: bgReading.objectID))

                    if let limit = limit, returnValue.count == limit { break }
                }
            } catch {
                let fetchError = error as NSError

                trace("in getLatestBgReadingSnapshots, Unable to Execute BgReading Fetch Request: %{public}@", log: self.log, category: ConstantsLog.categoryApplicationDataBgReadings, type: .error, fetchError.localizedDescription)
            }
        }

        return returnValue
    }

    /// File and service exports use the unfiltered live edge and the stored historical series.
    func historicalUploadTrend(for reading: BgReading) -> (slope: Double, hidden: Bool) {
        guard reading.latestSmoothedValue != nil else {
            return (reading.calculatedValueSlope, reading.hideSlope)
        }
        let interval = TimeInterval.minutes(Double(ConstantsBGGraphBuilder.maxSlopeInMinutes))
        let minimum = TimeInterval.minutes(Double(ConstantsBGGraphBuilder.minSlopeInMinutes))
        let prior = getLatestBgReadings(limit: nil, fromDate: reading.timeStamp.addingTimeInterval(-interval),
                                       forSensor: nil, ignoreRawData: true, ignoreCalculatedValue: false)
            .first { reading.timeStamp.timeIntervalSince($0.timeStamp) >= minimum }
        guard let prior else { return (0, true) }
        return BgReading.slope(currentValue: reading.historicalValue, currentDate: reading.timeStamp,
                               previousValue: prior.historicalValue, previousDate: prior.timeStamp)
    }

    /// Returns plain Date timestamps for readings in the last 24 hours up to endingAt.
    /// Only readings with meaningful values are included (calculatedValue != 0.0 OR rawData != 0.0).
    /// - Parameters:
    ///   - forSensor: If not nil, restrict results to this sensor.
    ///   - endingAt: The window end time. The window start is "endingAt - 24h".
    /// - Returns: An array of timestamps sorted ascending. May be empty.
    func getReadingTimestampsForLast24h(forSensor sensor: Sensor?, endingAt endDate: Date) -> [Date] {
        let twentyFourHoursBefore = endDate.addingTimeInterval(-24 * 3600)

        return getReadingTimestamps(fromDate: twentyFourHoursBefore, toDate: endDate, forSensor: sensor)
    }

    /// Returns plain Date timestamps for readings in the requested window.
    ///
    /// This can optionally filter by Sensor relationship, but callers that represent a physical
    /// sensor session should prefer passing nil and clamping `fromDate` to the sensor start date.
    func getReadingTimestamps(fromDate: Date, toDate: Date, forSensor sensor: Sensor?) -> [Date] {
        var timestamps: [Date] = []

        coreDataManager.mainManagedObjectContext.performAndWait {
            let fetchRequest: NSFetchRequest<BgReading> = BgReading.fetchRequest()
            fetchRequest.sortDescriptors = [NSSortDescriptor(key: #keyPath(BgReading.timeStamp), ascending: true)]
            fetchRequest.returnsObjectsAsFaults = false
            fetchRequest.includesPropertyValues = true
            fetchRequest.fetchBatchSize = 512

            var subpredicates: [NSPredicate] = []
            // Meaningful values only
            subpredicates.append(NSCompoundPredicate(orPredicateWithSubpredicates: [
                NSPredicate(format: "calculatedValue != 0.0"),
                NSPredicate(format: "rawData != 0.0")
            ]))
            // Time window
            subpredicates.append(NSPredicate(format: "timeStamp >= %@ AND timeStamp <= %@", NSDate(timeIntervalSince1970: fromDate.timeIntervalSince1970), NSDate(timeIntervalSince1970: toDate.timeIntervalSince1970)))
            // Sensor filter if provided
            if let sensorId = sensor?.id {
                subpredicates.append(NSPredicate(format: "sensor.id == %@", sensorId as CVarArg))
            }
            fetchRequest.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: subpredicates)

            do {
                let results = try fetchRequest.execute()
                timestamps.reserveCapacity(results.count)
                for reading in results {
                    timestamps.append(reading.timeStamp)
                }
            } catch {
                let fetchError = error as NSError
                trace("in getReadingTimestamps, fetch error: %{public}@", log: self.log, category: ConstantsLog.categoryApplicationDataBgReadings, type: .error, fetchError.localizedDescription)
            }
        }

        return timestamps
    }

    /// gets last reading, ignores rawData and calculatedValue
    /// - parameters:
    ///     - sensor: sensor for which reading is asked, if nil then sensor value is ignored
    func last(forSensor sensor:Sensor?, includingSuppressed: Bool = false) -> BgReading? {
        let readings = getLatestBgReadings(limit: 1, howOld: nil, forSensor: sensor, ignoreRawData: true, ignoreCalculatedValue: true, includingSuppressed: includingSuppressed)
        if readings.count > 0 {
            return readings.last
        } else {
            return nil
        }
    }

    /// Convenience: last snapshot, ignoring value filters
    ///
    /// gets last reading, ignores rawData and calculatedValue
    /// - parameters:
    ///     - sensor: sensor for which reading is asked, if nil then sensor value is ignored
    func lastSnapshot(forSensor sensor: Sensor?, includingSuppressed: Bool = false) -> BgReadingSnapshot? {
        getLatestBgReadingSnapshots(limit: 1, fromDate: nil, forSensor: sensor, ignoreRawData: true, ignoreCalculatedValue: true, includingSuppressed: includingSuppressed).first
    }

    /// gets bgReadings, synchronously, in the managedObjectContext's thread
    /// - returns:
    ///        readings sorted by timestamp, ascending (ie first is oldest)
    /// - parameters:
    ///     - to : if specified, only return readings with timestamps before this date
    ///     - from : if specified, only return readings with timestamps after this date
    ///     - managedObjectContext : the ManagedObjectContext to use
    ///     - includingEndpoints : include both dates when a bounded range is supplied
    func getBgReadings(from: Date?, to: Date?, on managedObjectContext: NSManagedObjectContext, includingSuppressed: Bool = false, includingEndpoints: Bool = false) -> [BgReading] {
        do {
            return try bgReadings(from: from, to: to, on: managedObjectContext, includingSuppressed: includingSuppressed, includingEndpoints: includingEndpoints)
        } catch {
            let fetchError = error as NSError
            trace("in getBgReadings, Unable to Execute BgReading Fetch Request : %{public}@", log: self.log, category: ConstantsLog.categoryApplicationDataBgReadings, type: .error, fetchError.localizedDescription)
            return []
        }
    }

    /// The same, for a decision that must not take an error for "no readings".
    func bgReadings(from: Date?, to: Date?, on managedObjectContext: NSManagedObjectContext, includingSuppressed: Bool = false, includingEndpoints: Bool = false) throws -> [BgReading] {

        let fetchRequest: NSFetchRequest<BgReading> = BgReading.fetchRequest()
        fetchRequest.sortDescriptors = [NSSortDescriptor(key: #keyPath(BgReading.timeStamp), ascending: true)]

        // create predicate
        var subPredicates = [NSPredicate]()

        if includingEndpoints, let from, let to {
            subPredicates.append(NSPredicate(format: "timeStamp >= %@ AND timeStamp <= %@", from as NSDate, to as NSDate))
        } else if let from = from, to == nil {
            subPredicates.append(NSPredicate(format: "timeStamp > %@", NSDate(timeIntervalSince1970: from.timeIntervalSince1970)))
        } else if let to = to, from == nil {
            subPredicates.append(NSPredicate(format: "timeStamp < %@", NSDate(timeIntervalSince1970: to.timeIntervalSince1970)))
        } else if let to = to, let from = from {
            subPredicates.append(NSPredicate(format: "timeStamp < %@ AND timeStamp > %@", NSDate(timeIntervalSince1970: to.timeIntervalSince1970), NSDate(timeIntervalSince1970: from.timeIntervalSince1970)))
        }

        if !includingSuppressed {
            subPredicates.append(NSPredicate(format: "isSuppressedByFiveMinuteCadence == NO"))
        }

        if subPredicates.count > 0 {
            fetchRequest.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: subPredicates)
        }

        return try managedObjectContext.performAndWait { try fetchRequest.execute() }

    }

    /// Summary accessor for TransmitterReadSuccess feature
    /// Returns earliest timestamp, latest timestamp, and a distinct count of timestamps within the range.
    /// - Parameters:
    ///   - fromDate: If specified, only include readings with timeStamp >= fromDate
    ///   - toDate: If specified, only include readings with timeStamp <= toDate
    ///   - forSensor: If not nil, only include readings belonging to this sensor
    /// - Returns: TransmitterReadSuccessResultwith optional earliest/latest and a distinct timestamps count
    func getTransmitterReadSuccess(fromDate: Date?, toDate: Date?, forSensor sensor: Sensor?) -> TransmitterReadSuccessResult {
        var earliest: Date?
        var latest: Date?
        var distinctCount: Int = 0

        // Build a shared predicate: valid values, optional sensor, optional date range
        var subpredicates: [NSPredicate] = []
        // Only consider readings that have meaningful values
        let validValuePredicate = NSCompoundPredicate(orPredicateWithSubpredicates: [
            NSPredicate(format: "calculatedValue != 0.0"),
            NSPredicate(format: "rawData != 0.0")
        ])
        subpredicates.append(validValuePredicate)

        if let sensorId = sensor?.id {
            subpredicates.append(NSPredicate(format: "sensor.id == %@", sensorId as CVarArg))
        }
        if let from = fromDate {
            subpredicates.append(NSPredicate(format: "timeStamp >= %@", NSDate(timeIntervalSince1970: from.timeIntervalSince1970)))
        }
        if let to = toDate {
            subpredicates.append(NSPredicate(format: "timeStamp <= %@", NSDate(timeIntervalSince1970: to.timeIntervalSince1970)))
        }
        let fullPredicate = NSCompoundPredicate(andPredicateWithSubpredicates: subpredicates)

        coreDataManager.mainManagedObjectContext.performAndWait {
            do {
                // 1) Earliest
                do {
                    let fetchRequest: NSFetchRequest<BgReading> = BgReading.fetchRequest()
                    fetchRequest.predicate = fullPredicate
                    fetchRequest.sortDescriptors = [NSSortDescriptor(key: #keyPath(BgReading.timeStamp), ascending: true)]
                    fetchRequest.fetchLimit = 1
                    fetchRequest.includesPropertyValues = true
                    fetchRequest.returnsObjectsAsFaults = false
                    if let first = try fetchRequest.execute().first { earliest = first.timeStamp }
                }

                // 2) Latest
                do {
                    let fetchRequest: NSFetchRequest<BgReading> = BgReading.fetchRequest()
                    fetchRequest.predicate = fullPredicate
                    fetchRequest.sortDescriptors = [NSSortDescriptor(key: #keyPath(BgReading.timeStamp), ascending: false)]
                    fetchRequest.fetchLimit = 1
                    fetchRequest.includesPropertyValues = true
                    fetchRequest.returnsObjectsAsFaults = false
                    if let last = try fetchRequest.execute().first { latest = last.timeStamp }
                }

                // 3) Distinct count of timestamps (timestamp-only, distinct)
                do {
                    let fetchRequest = NSFetchRequest<NSDictionary>(entityName: "BgReading")
                    fetchRequest.predicate = fullPredicate
                    fetchRequest.resultType = .dictionaryResultType
                    fetchRequest.returnsDistinctResults = true

                    let timeStampDescription = NSExpressionDescription()
                    timeStampDescription.name = "timeStamp"
                    timeStampDescription.expression = NSExpression(forKeyPath: "timeStamp")
                    timeStampDescription.expressionResultType = .dateAttributeType
                    fetchRequest.propertiesToFetch = [timeStampDescription]

                    let dicts = try coreDataManager.mainManagedObjectContext.fetch(fetchRequest)
                    distinctCount = dicts.count
                }

            } catch {
                let fetchError = error as NSError
                trace("in getTransmitterReadSuccess, fetch error: %{public}@", log: self.log, category: ConstantsLog.categoryApplicationDataBgReadings, type: .error, fetchError.localizedDescription)
            }
        }

        return TransmitterReadSuccessResult(earliestTimestamp: earliest, latestTimestamp: latest, distinctTimestampsCount: distinctCount)
    }

    /// deletes bgReading, synchronously, in the managedObjectContext's thread
    ///     - bgReading : bgReading to delete
    ///     - managedObjectContext : the ManagedObjectContext to use
    func delete(bgReading: BgReading, on managedObjectContext: NSManagedObjectContext) {

        managedObjectContext.performAndWait {

            managedObjectContext.delete(bgReading)

            // save changes to coredata
            do {

                try managedObjectContext.save()

            } catch {

                trace("in delete bgReading,  Unable to Save Changes, error.localizedDescription  = %{public}@", log: self.log, category: ConstantsLog.categoryApplicationDataBgReadings, type: .error, error.localizedDescription)

            }

        }

    }


    /// deletes bgReading
    ///     - bgReading : bgReading to delete
    func delete(bgReading: BgReading) {

        coreDataManager.mainManagedObjectContext.performAndWait {

            coreDataManager.mainManagedObjectContext.delete(bgReading)

            // save changes to coredata
            do {

                try coreDataManager.mainManagedObjectContext.save()

            } catch {

                trace("in delete bgReading,  Unable to Save Changes, error.localizedDescription  = %{public}@", log: self.log, category: ConstantsLog.categoryApplicationDataBgReadings, type: .error, error.localizedDescription)

            }

        }

    }

    /// Deletes a BG reading using its object ID.
    ///
    /// The Boolean result is intentionally based on the Core Data save, not merely on marking the
    /// object as deleted in the context. User-facing callers use it to avoid claiming in the Activity
    /// Log that a reading was removed when persistence actually failed.
    ///
    /// - Returns: `true` only when the object existed as a `BgReading` and the deletion was saved.
    @discardableResult
    func delete(bgReadingObjectID: NSManagedObjectID) -> Bool {
        var deletionSaved = false

        coreDataManager.mainManagedObjectContext.performAndWait {
            do {
                if let bgReading = try coreDataManager.mainManagedObjectContext.existingObject(with: bgReadingObjectID) as? BgReading {
                    coreDataManager.mainManagedObjectContext.delete(bgReading)
                    try coreDataManager.mainManagedObjectContext.save()
                    deletionSaved = true
                }
            } catch {
                trace("in delete bgReadingObjectID, Unable to Save Changes, error.localizedDescription  = %{public}@", log: self.log, category: ConstantsLog.categoryApplicationDataBgReadings, type: .error, error.localizedDescription)
            }
        }

        return deletionSaved
    }


    // MARK: - private helper functions

    /// returnvalue can be empty array
    /// - parameters:
    ///     - limit: maximum amount of readings to fetch, if 0 then no limit
    ///     - fromDate : if specified, only return readings with timestamp > fromDate
    /// - returns:
    ///     List of readings, descending, ie first is youngest
    private func fetchBgReadings(limit:Int?, fromDate:Date?) -> [BgReading] {
        let fetchRequest: NSFetchRequest<BgReading> = BgReading.fetchRequest()
        fetchRequest.sortDescriptors = [NSSortDescriptor(key: #keyPath(BgReading.timeStamp), ascending: false)]

        // if fromDate specified then create predicate
        if let fromDate = fromDate {
            let predicate = NSPredicate(format: "timeStamp > %@", NSDate(timeIntervalSince1970: fromDate.timeIntervalSince1970))
            fetchRequest.predicate = predicate
        }

        // set fetchLimit
        if let limit = limit, limit >= 0 {
            fetchRequest.fetchLimit = limit
        }

        var bgReadings = [BgReading]()

        coreDataManager.mainManagedObjectContext.performAndWait {
            do {
                // Execute Fetch Request
                bgReadings = try fetchRequest.execute()
            } catch {
                let fetchError = error as NSError
                trace("in fetchBgReadings, Unable to Execute BgReading Fetch Request : %{public}@", log: self.log, category: ConstantsLog.categoryApplicationDataBgReadings, type: .error, fetchError.localizedDescription)
            }
        }

        return bgReadings
    }

}
