import CoreLocation
import UserNotifications
import WatchKit

/// Owns the optional Watch experiments while either collection policy is eligible.
@MainActor final class DirectWatchTestingRuntime: NSObject, @preconcurrency CLLocationManagerDelegate {
    private static let locationKey = "directWatch.testLocation"
    private static let notificationID = "directWatch.syncTest"

    private struct LocationSelection: Codable {
        let scope: DirectWatchTestRequest.Scope
        let settings: DirectWatchTestLocation
    }

    private let notifications = UNUserNotificationCenter.current()
    private var collectionScope: DirectWatchTestRequest.Scope?
    private var collectionGeneration = UUID()
    // Keep the latest accepted wire order across scope changes so a delayed retry cannot run again.
    private var latestRequest: (sentAt: Date, id: UUID)?
    private var isRunningTest = false
    private var locationManager: CLLocationManager?
    private var isUpdatingLocation = false
    private var requestedAuthorization = false
    private var locationPhase = DirectWatchTestLocation.Status.Phase.off
    private var locationSelection = UserDefaults.standard.data(forKey: DirectWatchTestingRuntime.locationKey)
        .flatMap { try? JSONDecoder().decode(LocationSelection.self, from: $0) }
    private var lastReportedLocationStatus: DirectWatchTestLocation.Status?
    var locationStatusChanged: (() -> Void)?

    override init() {
        super.init()
        // A notification from a prior process can no longer be tied to a live collection scope.
        cancelNotification()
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
            collectionGeneration = UUID()
            cancelNotification()
            discardLocationManager()
            lastReportedLocationStatus = nil
        }
        refreshLocation()
    }

    /// Recheck both the caller's authority and the local generation across every suspension.
    func run(_ request: DirectWatchTestRequest, isCurrent: () -> Bool) async -> DirectWatchTestRequest.Reply.Result? {
        let generation = collectionGeneration
        func isRequestCurrent() -> Bool {
            collectionScope == request.scope && collectionGeneration == generation && request.isFresh() && isCurrent()
        }
        guard isRequestCurrent() else { return nil }
        if let latestRequest, request.id == latestRequest.id || request.sentAt <= latestRequest.sentAt { return nil }
        latestRequest = (request.sentAt, request.id)
        guard !isRunningTest else { return .unavailable }
        isRunningTest = true
        defer { isRunningTest = false }

        let result: DirectWatchTestRequest.Reply.Result?
        switch request.action {
        case .setLocation(let settings): result = setLocation(settings, in: request.scope)
        case .notification: result = await scheduleNotification(isCurrent: isRequestCurrent)
        }
        return isRequestCurrent() ? result : nil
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
        locationManager = nil
        requestedAuthorization = false
    }

    private func stopLocation(phase: DirectWatchTestLocation.Status.Phase) {
        let wasUpdatingLocation = isUpdatingLocation
        isUpdatingLocation = false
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
        locationPhase = .receiving
        reportLocationChange()
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError _: Error) {
        guard manager === locationManager, isUpdatingLocation else { return }
        locationPhase = .unavailable
        reportLocationChange()
    }

    private func scheduleNotification(isCurrent: () -> Bool) async -> DirectWatchTestRequest.Reply.Result? {
        do {
            var settings = await notifications.notificationSettings()
            guard isCurrent() else { return nil }
            if settings.authorizationStatus == .notDetermined {
                guard WKApplication.shared().applicationState == .active else { return .openWatch }
                let granted = try await notifications.requestAuthorization(options: [.alert, .sound])
                guard isCurrent() else { return nil }
                guard granted else { return .notificationsDisabled }
                settings = await notifications.notificationSettings()
            }
            guard isCurrent() else { return nil }
            guard settings.authorizationStatus == .authorized, settings.alertSetting == .enabled else { return .notificationsDisabled }

            let content = UNMutableNotificationContent()
            content.title = TextsDirectWatch.testNotificationTitle
            content.body = TextsDirectWatch.testNotificationMessage
            content.sound = .default
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 30, repeats: false)
            // An enqueue can finish after the scope change already tried to cancel it.
            defer { if !isCurrent() { cancelNotification() } }
            try await notifications.add(UNNotificationRequest(identifier: Self.notificationID, content: content, trigger: trigger))
            return .notificationScheduled
        } catch { return .unavailable }
    }

    private func cancelNotification() {
        notifications.removePendingNotificationRequests(withIdentifiers: [Self.notificationID])
    }
}
