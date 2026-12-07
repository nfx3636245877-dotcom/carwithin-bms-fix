import CoreLocation
import Foundation

/// 低功耗后台常驻：采用 3 公里精度 + 200 米位移过滤（仅基站级别，不开 GPS 射频），
/// 让 iOS 在锁屏 / 揣兜里时继续保持 App 存活并监听仪表 Wi-Fi 热点，实现真正的无感上车自动投屏。
final class BackgroundResidency: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private(set) var isEnabled = false
    private(set) var isActive = false
    private(set) var statusText = "未开启"
    var onStatusChange: (() -> Void)?
    var onLog: ((String) -> Void)?

    override init() {
        super.init()
        manager.delegate = self
        manager.activityType = .other
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.distanceFilter = 500
        manager.pausesLocationUpdatesAutomatically = false
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        if !enabled {
            stopUpdating(status: "未开启")
            return
        }
        applyAuthorizationState()
    }

    private func applyAuthorizationState() {
        guard isEnabled else {
            stopUpdating(status: "未开启")
            return
        }
        let status = manager.authorizationStatus
        switch status {
        case .authorizedAlways, .authorizedWhenInUse:
            #if !targetEnvironment(macCatalyst)
            manager.allowsBackgroundLocationUpdates = true
            manager.showsBackgroundLocationIndicator = true
            #endif
            if !isActive {
                manager.startUpdatingLocation()
                isActive = true
                onLog?("后台常驻已开启（低功耗 3km / 200m，锁屏可等热点）")
            }
            statusText = "后台常驻中（状态栏有定位箭头）"
            onStatusChange?()
        case .notDetermined:
            statusText = "等待授予位置权限…"
            onStatusChange?()
            manager.requestAlwaysAuthorization()
        case .denied, .restricted:
            stopUpdating(status: "请在系统设置中允许位置权限")
        @unknown default:
            stopUpdating(status: "位置权限不可用")
        }
    }

    private func stopUpdating(status: String) {
        let wasActive = isActive
        manager.stopUpdatingLocation()
        #if !targetEnvironment(macCatalyst)
        manager.allowsBackgroundLocationUpdates = false
        manager.showsBackgroundLocationIndicator = false
        #endif
        isActive = false
        if wasActive {
            onLog?("后台常驻已关闭")
        }
        statusText = status
        onStatusChange?()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        applyAuthorizationState()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // 仅用于维持低功耗后台保活，不记录或上传任何位置坐标。
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // 忽略瞬时定位错误，保持常驻等待。
    }
}
