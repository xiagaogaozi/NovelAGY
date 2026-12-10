import CoreLocation
import Foundation
import UserNotifications

@MainActor
final class BackgroundKeepAliveManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = BackgroundKeepAliveManager()

    @Published var isKeepAliveEnabled: Bool {
        didSet { UserDefaults.standard.set(isKeepAliveEnabled, forKey: "novelagy.keepAliveEnabled"); applyKeepAliveState() }
    }
    @Published var authorizationStatus: CLAuthorizationStatus = .notDetermined

    private let locationManager = CLLocationManager()
    private let liveNotificationId = "novelagy.live.task"
    private var lastPushAt: Date = .distantPast

    override init() {
        isKeepAliveEnabled = UserDefaults.standard.bool(forKey: "novelagy.keepAliveEnabled")
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        locationManager.distanceFilter = 500
        locationManager.pausesLocationUpdatesAutomatically = false
        authorizationStatus = locationManager.authorizationStatus
        if isKeepAliveEnabled { applyKeepAliveState() }
    }

    func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    func toggleKeepAlive(_ enabled: Bool) {
        if enabled { requestNotificationPermission() }
        isKeepAliveEnabled = enabled
    }

    private func applyKeepAliveState() {
        if isKeepAliveEnabled {
            let st = locationManager.authorizationStatus
            if st == .notDetermined || st == .authorizedWhenInUse { locationManager.requestAlwaysAuthorization() }
            if st == .authorizedAlways || st == .authorizedWhenInUse {
                locationManager.allowsBackgroundLocationUpdates = true; locationManager.startUpdatingLocation()
            }
        } else {
            locationManager.stopUpdatingLocation(); locationManager.allowsBackgroundLocationUpdates = false
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let st = manager.authorizationStatus
        Task { @MainActor [weak self] in self?.authorizationStatus = st; self?.applyKeepAliveState() }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {}

    func notifyProgress(title: String, body: String, throttle: Bool = true) {
        let now = Date()
        if throttle && now.timeIntervalSince(lastPushAt) < 4.0 { return }
        lastPushAt = now
        pushNotification(title: title, body: body, finished: false)
    }

    func notifyFinished(title: String, body: String) {
        pushNotification(title: title, body: body, finished: true)
    }

    private func pushNotification(title: String, body: String, finished: Bool) {
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body; c.sound = finished ? .default : nil
        if #available(iOS 15.0, *) { c.interruptionLevel = finished ? .active : .passive }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: liveNotificationId, content: c, trigger: nil))
    }
}
