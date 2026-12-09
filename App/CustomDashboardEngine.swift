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
import UIKit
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
        q.qualityOfService = .userInteractive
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
            stateLock.withLock { themeStorage = newValue }
            UserDefaults.standard.set(newValue.rawValue, forKey: Self.themeKey)
            applySavedWallpaper(for: newValue)
        }
    }

    var isDemoMode: Bool {
        get { stateLock.withLock { demoModeStorage } }
        set {
            stateLock.withLock { demoModeStorage = newValue }
            UserDefaults.standard.set(newValue, forKey: Self.demoModeKey)
        }
    }

    var allOfficialThemes: [DashboardTheme] { DashboardTheme.officialThemes }
    var allCommunityThemes: [DashboardTheme] { DashboardTheme.communityThemes }

    func importWallpaper(data: Data) throws {
        let currentTheme = theme
        let result = try wallpaperStore.saveImportedImage(data: data, for: currentTheme)
        renderer.setCustomWallpaper(result.image, for: currentTheme, config: result.config)
    }

    private func applySavedWallpaper(for targetTheme: DashboardTheme) {
        if targetTheme.capabilities.supportsCustomWallpaper,
           let img = wallpaperStore.loadImage(for: targetTheme) {
            let cfg = wallpaperStore.config(for: targetTheme)
            renderer.setCustomWallpaper(img, for: targetTheme, config: cfg)
        } else {
            renderer.setCustomWallpaper(nil, for: nil)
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
            let currentTheme = self.theme
            let profile = Self.makeScreenProfile(width: width, height: height)
            let snap = self.buildSnapshot(dt: 1.0 / 15.0, dashboardConnected: self.running, forceDemoIfIdle: true)
            guard let pb = self.renderer.renderPixelBuffer(snapshot: snap, theme: currentTheme, screenProfile: profile) else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let ci = CIImage(cvPixelBuffer: pb)
            let rect = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb))
            let uiImage = self.ciContext.createCGImage(ci, from: rect).map(UIImage.init(cgImage:))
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
            self.frameIndex = 0
            self.startedAt = Date()
            self.lastFrameUptime = ProcessInfo.processInfo.systemUptime
            self.running = true

            let pixels = evenW * evenH
            let bitrate = max(2_500_000, min(6_000_000, pixels * 5))
            do {
                self.encoder = try H264Encoder(
                    width: evenW,
                    height: evenH,
                    fps: targetFPS,
                    bitrate: bitrate,
                    prioritizeQuality: false,
                    profileLevel: kVTProfileLevel_H264_Baseline_AutoLevel
                ) { [weak self] result in
                    guard let self else { return }
                    if case .success(let frame) = result {
                        self.onEncodedFrame?(frame.data, frame.isKeyframe)
                    }
                }
            } catch {
                self.running = false
                self.onLog?("自定义仪表编码器启动失败：\(error.localizedDescription)")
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
        guard running, let encoder else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let dt = max(1.0 / 60.0, min(0.25, now - lastFrameUptime))
        lastFrameUptime = now

        let currentTheme = theme
        let profile = Self.makeScreenProfile(width: outputWidth, height: outputHeight)
        let snap = buildSnapshot(dt: dt, dashboardConnected: true, forceDemoIfIdle: false)

        guard let pixelBuffer = renderer.renderPixelBuffer(
            snapshot: snap,
            theme: currentTheme,
            screenProfile: profile
        ) else { return }

        let pts = CMTime(value: frameIndex, timescale: CMTimeScale(fps))
        let forceIDR = (frameIndex % Int64(fps) == 0)
        frameIndex += 1
        try? encoder.encode(pixelBuffer, presentationTime: pts, forceKeyframe: forceIDR)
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
