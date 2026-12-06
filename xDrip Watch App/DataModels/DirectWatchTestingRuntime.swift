import CoreLocation
import WatchKit

/// Owns the optional Watch experiments while either collection policy is eligible.
@MainActor final class DirectWatchTestingRuntime: NSObject, @preconcurrency CLLocationManagerDelegate {
    private static let locationKey = "directWatch.testLocation"
    private static let bleProbeKey = "directWatch.testBLEProbe"
    private static let discoveryTimeoutKey = "directWatch.testDiscoveryConnectTimeout"

    private struct LocationSelection: Codable {
        let scope: DirectWatchTestRequest.Scope
        let settings: DirectWatchTestLocation
    }

    private var collectionScope: DirectWatchTestRequest.Scope?
    // Keep the latest accepted wire order across scope changes so a delayed retry cannot run again.
    private var latestRequest: (sentAt: Date, id: UUID)?
    private var locationManager: CLLocationManager?
    private var isUpdatingLocation = false
    private var requestedAuthorization = false
    private var locationPhase = DirectWatchTestLocation.Status.Phase.off
    private var locationSelection = UserDefaults.standard.data(forKey: DirectWatchTestingRuntime.locationKey)
        .flatMap { try? JSONDecoder().decode(LocationSelection.self, from: $0) }
    private var lastReportedLocationStatus: DirectWatchTestLocation.Status?
    private(set) var lastUpdateReceivedAt: Date?
    var locationStatusChanged: (() -> Void)?
    private let bleProbe: DirectWatchBLEProbe.Watch
    private var activeBLEProbeServiceID: UUID?
    private var bleProbeSelections = UserDefaults.standard.data(forKey: DirectWatchTestingRuntime.bleProbeKey)
        .flatMap { try? JSONDecoder().decode([DirectWatchTestRequest].self, from: $0) } ?? []
    private var discoveryTimeoutSelection = UserDefaults.standard.data(forKey: DirectWatchTestingRuntime.discoveryTimeoutKey)
        .flatMap { try? JSONDecoder().decode(DirectWatchTestRequest.self, from: $0) }

    init(logBLEProbe: @escaping (String) -> Void) {
        bleProbe = .init(log: logBLEProbe)
        super.init()
    }

    var locationStatus: DirectWatchTestLocation.Status {
        .init(settings: locationSettings, phase: locationPhase,
              approximate: locationManager?.accuracyAuthorization == .reducedAccuracy)
    }

    private var locationSettings: DirectWatchTestLocation {
        guard let locationSelection, locationSelection.scope == collectionScope else { return .init() }
        return locationSelection.settings
    }

    func updateCollectionScope(_ scope: DirectWatchTestRequest.Scope?) {
        if collectionScope != scope {
            collectionScope = scope
            discardLocationManager()
            lastReportedLocationStatus = nil
            bleProbe.stop()
            activeBLEProbeServiceID = nil
        }
        refreshLocation()
        if let scope, let selection = bleProbeSelections.first(where: { $0.scope == scope }),
           case .setBLEProbe(.some(let serviceID)) = selection.action {
            _ = startBLEProbe(serviceID)
        }
    }

    func run(_ request: DirectWatchTestRequest, isCurrent: () -> Bool) -> DirectWatchTestRequest.Reply.Result? {
        func isRequestCurrent() -> Bool {
            collectionScope == request.scope && request.isFresh() && isCurrent()
        }
        guard isRequestCurrent() else { return nil }
        if let latestRequest, request.id == latestRequest.id || request.sentAt <= latestRequest.sentAt { return nil }
        // Keep a saved disarm authoritative over older live BLE commands after relaunch.
        if case .setBLEProbe = request.action,
           let selection = bleProbeSelections.first(where: { $0.scope == request.scope }),
           selection.isFresh(), request.sentAt <= selection.sentAt { return nil }
        latestRequest = (request.sentAt, request.id)
        let result: DirectWatchTestRequest.Reply.Result
        switch request.action {
        case .setLocation(let settings): result = setLocation(settings, in: request.scope)
        case .setBLEProbe(let serviceID): result = setBLEProbe(serviceID, request: request)
        case .readDiscoveryConnectTimeout:
            if case .singleLink = request.scope { result = .discoveryConnectTimeout }
            else { result = .unavailable }
        case .setDiscoveryConnectTimeout:
            result = saveDiscoveryConnectTimeout(request)
        }
        return isRequestCurrent() ? result : nil
    }

    func discoveryConnectTimeout(for grant: DirectWatchPolicyControls.Grant.ID) -> DirectWatchTestRequest.DiscoveryConnectTimeout {
        guard let selection = discoveryTimeoutSelection, selection.scope == .singleLink(grant),
              case .setDiscoveryConnectTimeout(let timeout) = selection.action else { return .standard }
        return timeout
    }

    private func saveDiscoveryConnectTimeout(_ request: DirectWatchTestRequest) -> DirectWatchTestRequest.Reply.Result {
        guard case .singleLink = request.scope else { return .unavailable }
        if let selection = discoveryTimeoutSelection, selection.scope == request.scope,
           selection.isFresh(), request.sentAt <= selection.sentAt { return .unavailable }
        guard let data = try? JSONEncoder().encode(request) else { return .unavailable }
        UserDefaults.standard.set(data, forKey: Self.discoveryTimeoutKey)
        discoveryTimeoutSelection = request
        return .discoveryConnectTimeout
    }

    func foregroundBLEProbe() { bleProbe.foreground() }
    func backgroundBLEProbe() { bleProbe.background() }

    func sendBLEProbe(for currentScope: DirectWatchTestRequest.Scope?) {
        guard let currentScope, currentScope == collectionScope else { return }
        bleProbe.sendProbe()
    }

    private func setBLEProbe(_ serviceID: UUID?, request: DirectWatchTestRequest) -> DirectWatchTestRequest.Reply.Result {
        // An older scope's disarm must leave the current On choice available to its own scope.
        let selections = bleProbeSelections.filter { selection in
            guard selection.scope != request.scope else { return false }
            if case .setBLEProbe(.some) = selection.action { return serviceID == nil }
            return selection.isFresh()
        } + [request]
        guard let data = try? JSONEncoder().encode(selections) else { return .unavailable }
        if let serviceID, !startBLEProbe(serviceID) { return .openWatch }
        UserDefaults.standard.set(data, forKey: Self.bleProbeKey)
        bleProbeSelections = selections
        if serviceID == nil {
            bleProbe.stop()
            activeBLEProbeServiceID = nil
        }
        return .bleProbeUpdated
    }

    private func startBLEProbe(_ serviceID: UUID) -> Bool {
        if activeBLEProbeServiceID == serviceID { return true }
        guard bleProbe.start(serviceID: serviceID) else { return false }
        activeBLEProbeServiceID = serviceID
        return true
    }

    private func setLocation(
        _ settings: DirectWatchTestLocation, in scope: DirectWatchTestRequest.Scope
    ) -> DirectWatchTestRequest.Reply.Result {
        let selection = LocationSelection(scope: scope, settings: settings)
        guard let data = try? JSONEncoder().encode(selection) else { return .unavailable }
        UserDefaults.standard.set(data, forKey: Self.locationKey)
        locationSelection = selection
        refreshLocation()
        return .locationUpdated
    }

    private func refreshLocation() {
        defer { reportLocationChange() }
        guard locationSettings.enabled else {
            discardLocationManager()
            locationPhase = .off
            return
        }
        let isForeground = WKApplication.shared().applicationState == .active
        guard isUpdatingLocation || isForeground else {
            locationPhase = .openWatch
            return
        }
        if locationManager == nil {
            let manager = CLLocationManager()
            manager.distanceFilter = kCLDistanceFilterNone
            manager.allowsBackgroundLocationUpdates = true
            locationManager = manager
            manager.delegate = self
        }
        guard let manager = locationManager else { return }
        let accuracy = Double(locationSettings.accuracy.rawValue)
        if manager.desiredAccuracy != accuracy { manager.desiredAccuracy = accuracy }

        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            guard !isUpdatingLocation else { return }
            locationPhase = .starting
            isUpdatingLocation = true
            manager.startUpdatingLocation()
        case .notDetermined:
            stopLocation(phase: .permissionRequired)
            if isForeground && !requestedAuthorization {
                requestedAuthorization = true
                manager.requestWhenInUseAuthorization()
            }
        case .restricted, .denied:
            stopLocation(phase: .permissionDenied)
        @unknown default:
            stopLocation(phase: .unavailable)
        }
    }

    private func discardLocationManager() {
        locationManager?.delegate = nil
        if isUpdatingLocation { locationManager?.stopUpdatingLocation() }
        isUpdatingLocation = false
        lastUpdateReceivedAt = nil
        locationManager = nil
        requestedAuthorization = false
    }

    private func stopLocation(phase: DirectWatchTestLocation.Status.Phase) {
        let wasUpdatingLocation = isUpdatingLocation
        isUpdatingLocation = false
        lastUpdateReceivedAt = nil
        locationPhase = phase
        if wasUpdatingLocation { locationManager?.stopUpdatingLocation() }
    }

    private func reportLocationChange() {
        let status = locationStatus
        guard status != lastReportedLocationStatus else { return }
        lastReportedLocationStatus = status
        locationStatusChanged?()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard manager === locationManager else { return }
        if manager.authorizationStatus != .notDetermined { requestedAuthorization = false }
        refreshLocation()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard manager === locationManager, isUpdatingLocation, !locations.isEmpty else { return }
        lastUpdateReceivedAt = .now
        locationPhase = .receiving
        reportLocationChange()
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError _: Error) {
        guard manager === locationManager, isUpdatingLocation else { return }
        locationPhase = .unavailable
        reportLocationChange()
    }
}
