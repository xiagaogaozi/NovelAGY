import CoreLocation
import Foundation
import UserNotifications

@MainActor
final class BackgroundKeepAliveManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = BackgroundKeepAliveManager()

    @Published var isKeepAliveEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isKeepAliveEnabled, forKey: "novelagy.keepAliveEnabled")
            applyKeepAliveState()
        }
    }
    @Published var authorizationStatus: CLAuthorizationStatus = .notDetermined

    private let locationManager = CLLocationManager()
    private let liveNotificationId = "novelagy.live.task"
    private var lastNotificationPushAt: Date = .distantPast

    override init() {
        self.isKeepAliveEnabled = UserDefaults.standard.bool(forKey: "novelagy.keepAliveEnabled")
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        locationManager.distanceFilter = 500
        locationManager.pausesLocationUpdatesAutomatically = false
        authorizationStatus = locationManager.authorizationStatus
        if isKeepAliveEnabled {
            applyKeepAliveState()
        }
    }

    func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    func toggleKeepAlive(_ enabled: Bool) {
        if enabled {
            requestNotificationPermission()
        }
        isKeepAliveEnabled = enabled
    }

    private func applyKeepAliveState() {
        if isKeepAliveEnabled {
            let status = locationManager.authorizationStatus
            if status == .notDetermined || status == .authorizedWhenInUse {
                locationManager.requestAlwaysAuthorization()
            }
            if status == .authorizedAlways || status == .authorizedWhenInUse {
                locationManager.allowsBackgroundLocationUpdates = true
                locationManager.startUpdatingLocation()
            }
        } else {
            locationManager.stopUpdatingLocation()
            locationManager.allowsBackgroundLocationUpdates = false
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            self?.authorizationStatus = status
            self?.applyKeepAliveState()
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // 仅用于维持 iOS 后台网络保活周期，不上传或持久化任何位置坐标
    }

    func notifyProgress(title: String, body: String, throttle: Bool = true) {
        let now = Date()
        if throttle && now.timeIntervalSince(lastNotificationPushAt) < 4.0 {
            return
        }
        lastNotificationPushAt = now

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = nil
        if #available(iOS 15.0, *) {
            content.interruptionLevel = .passive
        }

        let req = UNNotificationRequest(identifier: liveNotificationId, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    func notifyFinished(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if #available(iOS 15.0, *) {
            content.interruptionLevel = .active
        }
        let req = UNNotificationRequest(identifier: liveNotificationId, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }
}
