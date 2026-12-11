// SPDX-License-Identifier: GPL-3.0-only
// Integrates NinebotDashCore (https://github.com/zyfzsi/NinebotDash, GPL-3.0-only)
// into CarWithin's H.264 instrument projection pipeline.
import AVFoundation
import CoreGraphics
import CoreImage
import CoreLocation
import CoreMotion
import Foundation
import NinebotDashCore
import PhotosUI
import UIKit
import UniformTypeIdentifiers
import VideoToolbox

/// Renders all 31 NinebotDash v1.7.0 themes (official + community) at the active CarWithin
/// instrument resolution and hardware-encodes them into Annex-B H.264 frames for NativeReceiver.
final class CustomDashboardEngine: NSObject, CLLocationManagerDelegate {
    private static let themeKey = "customDashboardNinebotTheme"
    private static let demoModeKey = "customDashboardDemoMode"

    private let renderQueue = DispatchQueue(label: "CarWithin.customDashboard", qos: .userInitiated)
    private let stateLock = NSLock()
    private let renderer = DashboardRenderer()
    private let wallpaperStore = CustomWallpaperStore()
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let demoGenerator = DemoRideSimulator()
    private let speedFusion = SpeedFusionEngine()
    private let imuOperationQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "CarWithin.customDashboard.imu"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInitiated
        return q
    }()

    private var themeStorage: DashboardTheme
    private var demoModeStorage: Bool

    private var speedKmh: Double = 0
    private var maxSpeedKmh: Double = 0
    private var tripKm: Double = 0
    private var longitudinalG: Double = 0
    private var hasGPSFix: Bool = false
    private var gpsAccuracy: Double = -1
    private var altitudeMeters: Double = 0
    private var headingDegrees: Double = 0
    private var speedHistory: [Double] = []
    private var lastHistoryAt: TimeInterval = 0

    private var bmsConnected: Bool = false
    private var bmsSoc: Int?
    private var bmsVoltage: Double?
    private var bmsPowerW: Double?
    private var peakPowerW: Double = 0
    private var peakRegenW: Double = 0

    private var timer: DispatchSourceTimer?
    private var encoder: H264Encoder?
    private var outputWidth: Int = 1280
    private var outputHeight: Int = 672
    private var targetFPS: Int = 25
    private var lastEncoderRecoveryAt: TimeInterval = 0
    private var cachedScreenProfile: DashScreenProfile?
    private var forceNextKeyframe = false
    private var frameIndex: Int64 = 0
    private var running = false
    private var startedAt = Date()
    private var lastFrameUptime: TimeInterval = 0

    private let locationManager = CLLocationManager()
    private var lastLocation: CLLocation?
    private let motionManager = CMMotionManager()

    var onEncodedFrame: ((Data, Bool) -> Void)?
    var onLog: ((String) -> Void)?

    override init() {
        let savedRaw = UserDefaults.standard.string(forKey: Self.themeKey)
        self.themeStorage = savedRaw.flatMap(DashboardTheme.init(rawValue:)) ?? .freedom
        self.demoModeStorage = UserDefaults.standard.bool(forKey: Self.demoModeKey)
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.activityType = .automotiveNavigation
        applySavedWallpaper(for: themeStorage)
    }

    var theme: DashboardTheme {
        get { stateLock.withLock { themeStorage } }
        set {
            stateLock.withLock {
                themeStorage = newValue
                forceNextKeyframe = true
            }
            UserDefaults.standard.set(newValue.rawValue, forKey: Self.themeKey)
            applySavedWallpaper(for: newValue)
        }
    }

    var isDemoMode: Bool {
        get { stateLock.withLock { demoModeStorage } }
        set {
            stateLock.withLock {
                demoModeStorage = newValue
                forceNextKeyframe = true
            }
            UserDefaults.standard.set(newValue, forKey: Self.demoModeKey)
        }
    }

    var allOfficialThemes: [DashboardTheme] { DashboardTheme.officialThemes }
    var allCommunityThemes: [DashboardTheme] { DashboardTheme.communityThemes }

    func importWallpaper(data: Data) throws {
        let currentTheme = theme
        let result = try wallpaperStore.saveImportedImage(data: data, for: currentTheme)
        renderQueue.async { [weak self] in
            guard let self else { return }
            self.renderer.setCustomWallpaper(result.image, for: currentTheme, config: result.config)
            self.stateLock.withLock { self.forceNextKeyframe = true }
        }
    }

    private func applySavedWallpaper(for targetTheme: DashboardTheme) {
        let loaded: (CGImage, CustomWallpaperConfig)? = targetTheme.capabilities.supportsCustomWallpaper
            ? wallpaperStore.loadImage(for: targetTheme).map { ($0, wallpaperStore.config(for: targetTheme)) }
            : nil
        renderQueue.async { [weak self] in
            guard let self else { return }
            if let (img, cfg) = loaded {
                self.renderer.setCustomWallpaper(img, for: targetTheme, config: cfg)
            } else {
                self.renderer.setCustomWallpaper(nil, for: nil)
            }
            self.stateLock.withLock { self.forceNextKeyframe = true }
        }
    }

    func updateBMS(_ reading: ANTBMSReading?) {
        stateLock.withLock {
            if let reading {
                bmsConnected = true
                bmsSoc = reading.stateOfCharge
                bmsVoltage = reading.voltage
                let power = Double(reading.power)
                bmsPowerW = power
                if power > peakPowerW { peakPowerW = power }
                if power < 0 && abs(power) > peakRegenW { peakRegenW = abs(power) }
            } else {
                bmsConnected = false
                bmsSoc = nil
                bmsVoltage = nil
                bmsPowerW = nil
            }
        }
    }

    func resetTrip() {
        stateLock.withLock {
            maxSpeedKmh = 0
            tripKm = 0
            peakPowerW = 0
            peakRegenW = 0
            speedHistory.removeAll()
            startedAt = Date()
            speedFusion.reset()
        }
        demoGenerator.reset()
        lastLocation = nil
    }

    /// Renders a live preview image for the home-screen card on a background queue.
    func renderPreviewImage(width: Int = 640, height: Int = 336, completion: @escaping (UIImage?) -> Void) {
        renderQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let uiImage: UIImage? = autoreleasepool {
                let currentTheme = self.theme
                let profile = Self.makeScreenProfile(width: width, height: height)
                let snap = self.buildSnapshot(dt: 1.0 / 15.0, dashboardConnected: self.running, forceDemoIfIdle: true)
                guard let pb = self.renderer.renderPixelBuffer(snapshot: snap, theme: currentTheme, screenProfile: profile) else {
                    return nil
                }
                let ci = CIImage(cvPixelBuffer: pb)
                let rect = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb))
                return self.ciContext.createCGImage(ci, from: rect).map(UIImage.init(cgImage:))
            }
            DispatchQueue.main.async { completion(uiImage) }
        }
    }

    func start(width: Int, height: Int, fps: Int = 25) {
        let evenW = max(480, width & ~1)
        let evenH = max(272, height & ~1)
        let targetFPS = max(15, min(30, fps))

        DispatchQueue.main.async { [weak self] in
            self?.startTelemetrySensors()
        }

        renderQueue.async { [weak self] in
            guard let self else { return }
            self.stopOnRenderQueue()
            self.outputWidth = evenW
            self.outputHeight = evenH
            self.targetFPS = targetFPS
            self.lastEncoderRecoveryAt = 0
            self.cachedScreenProfile = Self.makeScreenProfile(width: evenW, height: evenH)
            self.frameIndex = 0
            self.startedAt = Date()
            self.lastFrameUptime = ProcessInfo.processInfo.systemUptime
            self.running = true

            if !self.rebuildEncoderOnRenderQueue(logErrors: true) {
                self.running = false
                return
            }

            let source = DispatchSource.makeTimerSource(queue: self.renderQueue)
            let intervalNs = UInt64(1_000_000_000 / targetFPS)
            source.schedule(deadline: .now(), repeating: .nanoseconds(Int(intervalNs)), leeway: .milliseconds(4))
            source.setEventHandler { [weak self] in
                self?.renderAndEncodeFrame(fps: targetFPS)
            }
            self.timer = source
            source.resume()
            self.onLog?("自定义仪表已启动（\(evenW)×\(evenH) @ \(targetFPS) FPS，主题：\(self.theme.displayName)）")
        }
    }

    @discardableResult
    private func rebuildEncoderOnRenderQueue(logErrors: Bool) -> Bool {
        encoder?.invalidate()
        encoder = nil
        let pixels = outputWidth * outputHeight
        let bitrate = max(2_500_000, min(6_000_000, pixels * 5))
        do {
            encoder = try H264Encoder(
                width: outputWidth,
                height: outputHeight,
                fps: targetFPS,
                bitrate: bitrate,
                prioritizeQuality: false,
                profileLevel: kVTProfileLevel_H264_Baseline_AutoLevel
            ) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let frame):
                    self.onEncodedFrame?(frame.data, frame.isKeyframe)
                case .failure:
                    self.renderQueue.async { [weak self] in
                        self?.recoverEncoderIfNeededOnRenderQueue()
                    }
                }
            }
            stateLock.withLock { forceNextKeyframe = true }
            return true
        } catch {
            if logErrors {
                onLog?("自定义仪表编码器启动失败：\(error.localizedDescription)")
            }
            return false
        }
    }

    private func recoverEncoderIfNeededOnRenderQueue() {
        guard running else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastEncoderRecoveryAt >= 0.6 else { return }
        lastEncoderRecoveryAt = now
        if rebuildEncoderOnRenderQueue(logErrors: false) {
            onLog?("自定义仪表编码器已自动恢复（防锁屏/切后台卡死）")
        }
    }

    func stop() {
        DispatchQueue.main.async { [weak self] in
            self?.stopTelemetrySensors()
        }
        renderQueue.async { [weak self] in
            self?.stopOnRenderQueue()
        }
    }

    private func stopOnRenderQueue() {
        let wasRunning = running
        running = false
        timer?.cancel()
        timer = nil
        encoder?.invalidate()
        encoder = nil
        if wasRunning {
            onLog?("自定义仪表已停止")
        }
    }

    // MARK: - Telemetry Sensors

    private func startTelemetrySensors() {
        let auth = locationManager.authorizationStatus
        if auth == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
        }
        if CLLocationManager.locationServicesEnabled() {
            locationManager.startUpdatingLocation()
        }
        if motionManager.isDeviceMotionAvailable {
            motionManager.deviceMotionUpdateInterval = 0.02 // 50 Hz IMU fusion
            motionManager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: imuOperationQueue) { [weak self] motion, _ in
                guard let self, let motion else { return }
                let r = motion.attitude.rotationMatrix
                let a = motion.userAcceleration
                let gMps2 = 9.80665
                let axWorld = (r.m11 * a.x + r.m12 * a.y + r.m13 * a.z) * gMps2
                let ayWorld = (r.m21 * a.x + r.m22 * a.y + r.m23 * a.z) * gMps2
                let rot = motion.rotationRate
                let rotMag = sqrt(rot.x * rot.x + rot.y * rot.y + rot.z * rot.z)
                let uptime = ProcessInfo.processInfo.systemUptime
                self.stateLock.withLock {
                    self.speedFusion.ingestHorizontalWorldAccel(
                        axMps2: axWorld,
                        ayMps2: ayWorld,
                        rotationRateMag: rotMag,
                        uptime: uptime
                    )
                    self.speedKmh = self.speedFusion.speedKmh
                    self.longitudinalG = self.speedFusion.forwardG
                    if self.speedKmh > self.maxSpeedKmh { self.maxSpeedKmh = self.speedKmh }
                    if uptime - self.lastHistoryAt >= 0.35 {
                        self.lastHistoryAt = uptime
                        self.speedHistory.append(self.speedKmh)
                        if self.speedHistory.count > 60 { self.speedHistory.removeFirst() }
                    }
                }
            }
        }
    }

    private func stopTelemetrySensors() {
        locationManager.stopUpdatingLocation()
        motionManager.stopDeviceMotionUpdates()
        lastLocation = nil
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last, loc.horizontalAccuracy >= 0, loc.horizontalAccuracy <= 65 else { return }
        let rawSpeedMps = loc.speed >= 0 ? loc.speed : 0
        let fixAge = max(0, min(3.0, -loc.timestamp.timeIntervalSinceNow))
        let uptime = ProcessInfo.processInfo.systemUptime

        var deltaKm = 0.0
        if let prev = lastLocation {
            let d = loc.distance(from: prev)
            if d >= 2.0 && d <= 200.0 && rawSpeedMps >= 0.4 {
                deltaKm = d / 1000.0
            }
        }
        lastLocation = loc

        stateLock.withLock {
            hasGPSFix = true
            gpsAccuracy = loc.horizontalAccuracy
            altitudeMeters = loc.altitude
            if loc.course >= 0 { headingDegrees = loc.course }
            speedFusion.ingestGPSSpeed(
                gpsSpeedMps: rawSpeedMps,
                speedAccuracyMps: loc.speedAccuracy,
                fixAgeSeconds: fixAge,
                uptime: uptime,
                courseDegrees: loc.course >= 0 ? loc.course : nil,
                courseAccuracyDeg: loc.courseAccuracy
            )
            speedKmh = speedFusion.speedKmh
            longitudinalG = speedFusion.forwardG
            if speedKmh > maxSpeedKmh { maxSpeedKmh = speedKmh }
            tripKm += deltaKm
        }
    }

    // MARK: - Snapshot & Encoding

    private func buildSnapshot(dt: TimeInterval, dashboardConnected: Bool, forceDemoIfIdle: Bool) -> TelemetrySnapshot {
        let useDemo = stateLock.withLock { demoModeStorage } || (forceDemoIfIdle && !running)
        if useDemo {
            let (soc, voltage, power, connected) = stateLock.withLock { (bmsSoc, bmsVoltage, bmsPowerW, bmsConnected) }
            var snap = demoGenerator.advance(
                dt: dt,
                dashboardConnected: dashboardConnected,
                batteryLevel: soc.map { Double($0) / 100.0 } ?? 0.84,
                includeNavigation: false,
                includeTirePressure: false
            )
            if connected {
                snap.vehicleBatteryPercent = soc
                snap.vehicleBatteryVoltage = voltage
                snap.vehiclePowerWatts = power
                snap.batterySourceKind = .smartBMS
                snap.bleConnected = true
            }
            return snap
        }

        return stateLock.withLock {
            let duration = max(0, Date().timeIntervalSince(startedAt))
            let avg = duration > 5 ? (tripKm / (duration / 3600.0)) : 0
            return TelemetrySnapshot(
                speedKmh: speedKmh,
                maxSpeedKmh: maxSpeedKmh,
                avgSpeedKmh: avg,
                tripDistanceKm: tripKm,
                tripDurationSec: duration,
                altitudeMeters: altitudeMeters,
                headingDegrees: headingDegrees,
                gpsAccuracyMeters: gpsAccuracy,
                hasGPSFix: hasGPSFix,
                longitudinalG: longitudinalG,
                telemetrySource: .gpsIMU,
                vehiclePowerWatts: bmsPowerW,
                peakPowerWatts: peakPowerW,
                peakRegenWatts: peakRegenW,
                vehicleBatteryPercent: bmsSoc,
                vehicleBatteryVoltage: bmsVoltage,
                batterySourceKind: bmsConnected ? .smartBMS : .none,
                bleConnected: bmsConnected,
                batteryLevel: bmsSoc.map { Double($0) / 100.0 } ?? -1,
                speedHistory: speedHistory,
                timestamp: Date(),
                isSimulated: false,
                dashboardConnected: dashboardConnected,
                maxScaleKmh: 120
            )
        }
    }

    private func renderAndEncodeFrame(fps: Int) {
        guard running else { return }
        if encoder == nil {
            recoverEncoderIfNeededOnRenderQueue()
            guard encoder != nil else { return }
        }
        guard let encoder else { return }
        autoreleasepool {
            let now = ProcessInfo.processInfo.systemUptime
            let dt = max(1.0 / 60.0, min(0.25, now - lastFrameUptime))
            lastFrameUptime = now

            let (currentTheme, requestedIDR) = stateLock.withLock { () -> (DashboardTheme, Bool) in
                let idr = forceNextKeyframe
                forceNextKeyframe = false
                return (themeStorage, idr)
            }
            let profile = cachedScreenProfile ?? Self.makeScreenProfile(width: outputWidth, height: outputHeight)
            let snap = buildSnapshot(dt: dt, dashboardConnected: true, forceDemoIfIdle: false)

            guard let pixelBuffer = renderer.renderPixelBuffer(
                snapshot: snap,
                theme: currentTheme,
                screenProfile: profile
            ) else { return }

            let pts = CMTime(value: frameIndex, timescale: CMTimeScale(fps))
            let forceIDR = requestedIDR || (frameIndex % Int64(fps) == 0)
            frameIndex += 1
            do {
                try encoder.encode(pixelBuffer, presentationTime: pts, forceKeyframe: forceIDR)
            } catch {
                // iOS 锁屏/切后台/弹出系统相册会使 VTCompressionSession 失效（-12903），立即重建编码器恢复出画。
                recoverEncoderIfNeededOnRenderQueue()
            }
        }
    }

    private static func makeScreenProfile(width: Int, height: Int) -> DashScreenProfile {
        DashScreenProfile(
            id: "carwithin_\(width)x\(height)",
            displayName: "CarWithin \(width)×\(height)",
            width: Double(width),
            height: Double(height),
            physicalInches: width >= 1200 ? 8.0 : 6.2,
            brand: .zeeho,
            screenSize: .sixTwoInch,
            backingScale: 1.0
        )
    }
}

// MARK: - Native Theme Gallery Sheet (replaces nested UIMenu for 100% reliable selection & wallpaper picking)

final class CustomDashboardThemePickerViewController: UIViewController, UITableViewDataSource, UITableViewDelegate, PHPickerViewControllerDelegate {
    private let engine: CustomDashboardEngine
    private let onChanged: () -> Void
    private let onLog: (String) -> Void

    private let previewImageView = UIImageView()
    private let filterControl = UISegmentedControl(items: ["全部", "官方主题", "社区主题"])
    private let demoSwitch = UISwitch()
    private let wallpaperButton = UIButton(type: .system)
    private let resetTripButton = UIButton(type: .system)
    private let tableView = UITableView(frame: .zero, style: .insetGrouped)

    private var displayedThemes: [DashboardTheme] = []

    init(engine: CustomDashboardEngine, onChanged: @escaping () -> Void, onLog: @escaping (String) -> Void) {
        self.engine = engine
        self.onChanged = onChanged
        self.onLog = onLog
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "自定义仪表主题库"
        view.backgroundColor = .systemGroupedBackground
        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(closeTapped))

        let allCount = engine.allOfficialThemes.count + engine.allCommunityThemes.count
        filterControl.setTitle("全部 (\(allCount))", forSegmentAt: 0)
        filterControl.setTitle("官方 (\(engine.allOfficialThemes.count))", forSegmentAt: 1)
        filterControl.setTitle("社区 (\(engine.allCommunityThemes.count))", forSegmentAt: 2)
        filterControl.selectedSegmentIndex = 0
        filterControl.addTarget(self, action: #selector(filterChanged), for: .valueChanged)

        previewImageView.contentMode = .scaleAspectFill
        previewImageView.clipsToBounds = true
        previewImageView.layer.cornerRadius = 12
        previewImageView.backgroundColor = .secondarySystemBackground

        let demoLabel = UILabel()
        demoLabel.text = "模拟骑行（静态演示）"
        demoLabel.font = .preferredFont(forTextStyle: .subheadline)
        demoSwitch.isOn = engine.isDemoMode
        demoSwitch.addTarget(self, action: #selector(demoToggled), for: .valueChanged)
        let demoRow = UIStackView(arrangedSubviews: [demoLabel, UIView(), demoSwitch])
        demoRow.axis = .horizontal
        demoRow.alignment = .center

        wallpaperButton.configuration = .tinted()
        wallpaperButton.configuration?.title = "选择相册壁纸"
        wallpaperButton.configuration?.image = UIImage(systemName: "photo")
        wallpaperButton.configuration?.imagePadding = 6
        wallpaperButton.addTarget(self, action: #selector(pickWallpaperTapped), for: .touchUpInside)

        resetTripButton.configuration = .tinted()
        resetTripButton.configuration?.title = "重置里程"
        resetTripButton.configuration?.image = UIImage(systemName: "arrow.counterclockwise")
        resetTripButton.configuration?.imagePadding = 6
        resetTripButton.addTarget(self, action: #selector(resetTripTapped), for: .touchUpInside)

        let actionRow = UIStackView(arrangedSubviews: [wallpaperButton, resetTripButton])
        actionRow.axis = .horizontal
        actionRow.spacing = 10
        actionRow.distribution = .fillEqually

        let headerStack = UIStackView(arrangedSubviews: [previewImageView, filterControl, demoRow, actionRow])
        headerStack.axis = .vertical
        headerStack.spacing = 10
        headerStack.translatesAutoresizingMaskIntoConstraints = false

        tableView.dataSource = self
        tableView.delegate = self
        tableView.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(headerStack)
        view.addSubview(tableView)
        NSLayoutConstraint.activate([
            headerStack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 10),
            headerStack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            headerStack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            previewImageView.heightAnchor.constraint(equalTo: previewImageView.widthAnchor, multiplier: 672.0 / 1280.0),

            tableView.topAnchor.constraint(equalTo: headerStack.bottomAnchor, constant: 8),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        reloadThemes()
        refreshPreviewAndControls()
    }

    private func reloadThemes() {
        switch filterControl.selectedSegmentIndex {
        case 1: displayedThemes = engine.allOfficialThemes
        case 2: displayedThemes = engine.allCommunityThemes
        default: displayedThemes = engine.allOfficialThemes + engine.allCommunityThemes
        }
        tableView.reloadData()
    }

    private func refreshPreviewAndControls() {
        let supportsWallpaper = engine.theme.capabilities.supportsCustomWallpaper
        wallpaperButton.isEnabled = supportsWallpaper
        wallpaperButton.configuration?.title = supportsWallpaper ? "选择相册壁纸" : "当前主题不支持壁纸"
        engine.renderPreviewImage(width: 640, height: 336) { [weak self] image in
            guard let self, let image else { return }
            self.previewImageView.image = image
        }
    }

    @objc private func closeTapped() { dismiss(animated: true) }

    @objc private func filterChanged() { reloadThemes() }

    @objc private func demoToggled() {
        engine.isDemoMode = demoSwitch.isOn
        onChanged()
        refreshPreviewAndControls()
        onLog(engine.isDemoMode ? "已开启自定义仪表模拟骑行" : "已关闭自定义仪表模拟骑行")
    }

    @objc private func resetTripTapped() {
        engine.resetTrip()
        onLog("已重置自定义仪表本次里程与极速")
    }

    @objc private func pickWallpaperTapped() {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 1
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        present(picker, animated: true)
    }

    // MARK: UITableView

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        displayedThemes.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "theme") ?? UITableViewCell(style: .subtitle, reuseIdentifier: "theme")
        let item = displayedThemes[indexPath.row]
        var cfg = cell.defaultContentConfiguration()
        let badge = item.capabilities.supportsCustomWallpaper ? " · 可换壁纸" : ""
        cfg.text = item.displayName
        cfg.secondaryText = "\(item.tier.shortBadge) · \(item.subtitle)\(badge)"
        cfg.secondaryTextProperties.color = .secondaryLabel
        cfg.secondaryTextProperties.numberOfLines = 2
        cell.contentConfiguration = cfg
        cell.accessoryType = (item == engine.theme) ? .checkmark : .none
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let item = displayedThemes[indexPath.row]
        engine.theme = item
        tableView.reloadData()
        onChanged()
        refreshPreviewAndControls()
        onLog("自定义仪表主题已切换为：\(item.displayName)")
    }

    // MARK: PHPickerViewControllerDelegate

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        guard let provider = results.first?.itemProvider else {
            picker.dismiss(animated: true)
            return
        }
        let identifier = provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .image) == true }
            ?? UTType.image.identifier
        picker.dismiss(animated: true) { [weak self] in
            provider.loadFileRepresentation(forTypeIdentifier: identifier) { [weak self] url, _ in
                let data = url.flatMap { try? Data(contentsOf: $0) }
                DispatchQueue.main.async {
                    guard let self else { return }
                    guard let data else {
                        let ac = UIAlertController(title: "无法读取图片", message: "请选择另一张照片再试。", preferredStyle: .alert)
                        ac.addAction(UIAlertAction(title: "好", style: .default))
                        self.present(ac, animated: true)
                        return
                    }
                    do {
                        try self.engine.importWallpaper(data: data)
                        self.onChanged()
                        self.refreshPreviewAndControls()
                        self.onLog("已更新当前主题的自定义背景壁纸")
                    } catch {
                        let ac = UIAlertController(title: "壁纸设置失败", message: error.localizedDescription, preferredStyle: .alert)
                        ac.addAction(UIAlertAction(title: "好", style: .default))
                        self.present(ac, animated: true)
                    }
                }
            }
        }
    }
}
