// SPDX-License-Identifier: GPL-3.0-only
// Integrates NinebotDashCore v1.7.2 (https://github.com/zyfzsi/NinebotDash, GPL-3.0-only)
// including built-in themes + HotTheme marketplace into NFX car's H.264 instrument projection pipeline.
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

/// Renders all built-in NinebotDash v1.7.2 themes + dynamically installed HotThemes
/// (WRC, JDM, LFA, NIGHTLINE G, EVA NERV, RIDE DASH, Kuromi, MiSport, plus direct GitHub/ZIP imports)
/// at the active instrument resolution and hardware-encodes them into Annex-B H.264 frames for NativeReceiver.
final class CustomDashboardEngine: NSObject, CLLocationManagerDelegate {
    static let ninebotDashCoreVersion = "1.7.2"
    private static let themeKey = "customDashboardNinebotTheme"
    private static let demoModeKey = "customDashboardDemoMode"
    private static let lowSpeedScaleKey = "customDashboardLowSpeedScale25"

    private let renderQueue = DispatchQueue(label: "CarWithin.customDashboard", qos: .userInitiated)
    private let stateLock = NSLock()
    let hotThemeStore = HotThemeStore()
    let registryClient = ThemeRegistryClient()
    private let renderer: DashboardRenderer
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

    private var selectionStorage: ThemeSelection
    private var demoModeStorage: Bool
    private var lowSpeedScale25Storage: Bool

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
    private var lastEncoderRecoveryLogAt: TimeInterval = -.infinity
    private var consecutiveEncoderFailures: Int = 0
    private var foregroundObserver: NSObjectProtocol?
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
        self.renderer = DashboardRenderer(hotThemeStore: hotThemeStore)
        let savedRaw = UserDefaults.standard.string(forKey: Self.themeKey)
        if let savedRaw, !savedRaw.isEmpty {
            self.selectionStorage = ThemeSelection.fromSaved(savedRaw) { [hotThemeStore] id in
                hotThemeStore.isInstalled(id)
            }
        } else {
            self.selectionStorage = .builtin(.freedom)
        }
        self.demoModeStorage = UserDefaults.standard.bool(forKey: Self.demoModeKey)
        self.lowSpeedScale25Storage = UserDefaults.standard.bool(forKey: Self.lowSpeedScaleKey)
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.activityType = .automotiveNavigation
        applySavedWallpaper(for: selectionStorage)
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleForegroundActive()
        }
    }

    deinit {
        if let foregroundObserver {
            NotificationCenter.default.removeObserver(foregroundObserver)
        }
    }

    private func handleForegroundActive() {
        renderQueue.async { [weak self] in
            guard let self, self.running else { return }
            let hadFailures = self.stateLock.withLock { () -> Bool in
                let failed = self.consecutiveEncoderFailures > 0
                self.consecutiveEncoderFailures = 0
                self.forceNextKeyframe = true
                return failed
            }
            self.lastEncoderRecoveryAt = 0
            if self.encoder == nil || hadFailures {
                _ = self.rebuildEncoderOnRenderQueue(logErrors: false)
            }
        }
    }

    var selection: ThemeSelection {
        get { stateLock.withLock { selectionStorage } }
        set {
            stateLock.withLock {
                selectionStorage = newValue
                forceNextKeyframe = true
            }
            UserDefaults.standard.set(newValue.storageKey, forKey: Self.themeKey)
            applySavedWallpaper(for: newValue)
        }
    }

    /// Backwards-compatible accessor for built-in theme callers.
    var theme: DashboardTheme {
        get { selection.builtinTheme ?? .freedom }
        set { selection = .builtin(newValue) }
    }

    var currentDescriptor: AnyThemeDescriptor {
        hotThemeStore.descriptor(for: selection)
    }

    var currentThemeDisplayName: String {
        currentDescriptor.displayName
    }

    var currentThemeSupportsWallpaper: Bool {
        currentDescriptor.capabilities.supportsCustomWallpaper
    }

    var totalInstalledThemeCount: Int {
        DashboardTheme.officialThemes.count + DashboardTheme.communityThemes.count + hotThemeStore.installedThemes().count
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

    var isLowSpeedScale25: Bool {
        get { stateLock.withLock { lowSpeedScale25Storage } }
        set {
            stateLock.withLock {
                lowSpeedScale25Storage = newValue
                forceNextKeyframe = true
            }
            UserDefaults.standard.set(newValue, forKey: Self.lowSpeedScaleKey)
        }
    }

    var currentWallpaperDimStrength: Double {
        let desc = currentDescriptor
        return wallpaperStore.config(forThemeId: desc.id).dimStrength
    }

    func setWallpaperDimStrength(_ value: Double) {
        let desc = currentDescriptor
        let clamped = max(0.0, min(0.85, value))
        var cfg = wallpaperStore.config(forThemeId: desc.id)
        cfg.dimStrength = clamped
        let saved = wallpaperStore.updateConfig(
            cfg,
            forThemeId: desc.id,
            supportsCustomWallpaper: desc.capabilities.supportsCustomWallpaper
        )
        let img = wallpaperStore.loadImage(forThemeId: desc.id, supportsCustomWallpaper: desc.capabilities.supportsCustomWallpaper)
        renderQueue.async { [weak self] in
            guard let self else { return }
            self.renderer.setCustomWallpaper(
                img,
                forThemeId: desc.id,
                supportsCustomWallpaper: desc.capabilities.supportsCustomWallpaper,
                config: saved
            )
            self.stateLock.withLock { self.forceNextKeyframe = true }
        }
    }

    var allOfficialThemes: [DashboardTheme] { DashboardTheme.officialThemes }
    var allCommunityThemes: [DashboardTheme] { DashboardTheme.communityThemes }
    var installedHotThemes: [InstalledHotTheme] { hotThemeStore.installedThemes() }

    func importWallpaper(data: Data) throws {
        let desc = currentDescriptor
        let result = try wallpaperStore.saveImportedImage(
            data: data,
            forThemeId: desc.id,
            supportsCustomWallpaper: desc.capabilities.supportsCustomWallpaper
        )
        renderQueue.async { [weak self] in
            guard let self else { return }
            self.renderer.setCustomWallpaper(
                result.image,
                forThemeId: desc.id,
                supportsCustomWallpaper: desc.capabilities.supportsCustomWallpaper,
                config: result.config
            )
            self.stateLock.withLock { self.forceNextKeyframe = true }
        }
    }

    enum GitImportOutcome {
        case installed(InstalledHotTheme, nodeName: String)
        case monorepoSelection(source: ParsedGitSource, ref: String, subpaths: [String])
    }

    private func invalidateCachesAfterInstall(installId: String) {
        renderQueue.async { [weak self] in
            self?.renderer.evictHotThemeSprites(installId: installId)
            self?.stateLock.withLock { self?.forceNextKeyframe = true }
        }
    }

    func installMarketplaceTheme(_ entry: ThemeRegistryEntry) async throws -> InstalledHotTheme {
        let downloaded = try await registryClient.downloadTheme(from: entry)
        let installed = try hotThemeStore.installFromFileMap(
            downloaded.files,
            sourceKind: downloaded.sourceKind,
            sourceURL: downloaded.sourceURL,
            ownerSlug: downloaded.ownerSlug,
            subpath: downloaded.subpath,
            originSubpath: downloaded.originSubpath,
            sourceRef: downloaded.sourceRef,
            commitSha: downloaded.commitSha,
            overrideInstallId: downloaded.overrideInstallId
        )
        invalidateCachesAfterInstall(installId: installed.installId)
        return installed
    }

    func installHotTheme(fromURL urlString: String, selectedSubpath: String? = nil) async throws -> GitImportOutcome {
        let result = try await registryClient.importFromURL(urlString, selectedSubpath: selectedSubpath)
        switch result {
        case .package(let downloaded):
            let installed = try hotThemeStore.installFromFileMap(
                downloaded.files,
                sourceKind: downloaded.sourceKind,
                sourceURL: downloaded.sourceURL,
                ownerSlug: downloaded.ownerSlug,
                subpath: downloaded.subpath,
                originSubpath: downloaded.originSubpath,
                sourceRef: downloaded.sourceRef,
                commitSha: downloaded.commitSha,
                overrideInstallId: downloaded.overrideInstallId
            )
            invalidateCachesAfterInstall(installId: installed.installId)
            return .installed(installed, nodeName: downloaded.usedNodeName)
        case .monorepoSelection(let source, let ref, let subpaths):
            return .monorepoSelection(source: source, ref: ref, subpaths: subpaths)
        }
    }

    func installHotTheme(fromZipData data: Data, sourceURL: String? = nil) throws -> InstalledHotTheme {
        let installed = try hotThemeStore.installFromZipData(
            data,
            sourceKind: .zip,
            sourceURL: sourceURL,
            ownerSlug: "local"
        )
        invalidateCachesAfterInstall(installId: installed.installId)
        return installed
    }

    func uninstallHotTheme(installId: String) {
        if selection == .hot(installId) {
            selection = .builtin(.freedom)
        }
        hotThemeStore.uninstall(installId: installId)
        renderQueue.async { [weak self] in
            self?.renderer.evictHotThemeSprites(installId: installId)
            self?.stateLock.withLock { self?.forceNextKeyframe = true }
        }
    }

    private func applySavedWallpaper(for targetSelection: ThemeSelection) {
        let desc = hotThemeStore.descriptor(for: targetSelection)
        let supports = desc.capabilities.supportsCustomWallpaper
        let loaded: (CGImage, CustomWallpaperConfig)? = supports
            ? wallpaperStore.loadImage(forThemeId: desc.id, supportsCustomWallpaper: true).map { ($0, wallpaperStore.config(forThemeId: desc.id)) }
            : nil
        renderQueue.async { [weak self] in
            guard let self else { return }
            if let (img, cfg) = loaded {
                self.renderer.setCustomWallpaper(img, forThemeId: desc.id, supportsCustomWallpaper: true, config: cfg)
            } else {
                self.renderer.setCustomWallpaper(nil, forThemeId: nil, supportsCustomWallpaper: false)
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

    func requestKeyframe() {
        stateLock.withLock { forceNextKeyframe = true }
    }

    func discardRenderCaches() {
        renderQueue.async { [weak self] in
            self?.renderer.clearSpriteCache()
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
        renderQueue.async { [weak self] in
            self?.demoGenerator.reset()
        }
        DispatchQueue.main.async { [weak self] in
            self?.lastLocation = nil
        }
    }

    /// Renders a live preview image for the home-screen card on a background queue.
    func renderPreviewImage(width: Int = 640, height: Int = 336, completion: @escaping (UIImage?) -> Void) {
        renderQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let uiImage: UIImage? = autoreleasepool {
                let currentSel = self.selection
                let desc = self.hotThemeStore.descriptor(for: currentSel)
                let previewSize: DashboardScreenSize
                if self.running, let activeSize = self.cachedScreenProfile?.screenSize {
                    previewSize = activeSize
                } else if !desc.compatibility.supportsAllScreens,
                          desc.compatibility.screens.count == 1,
                          let preferred = desc.compatibility.screens.first {
                    previewSize = preferred
                } else {
                    previewSize = .sixTwoInch
                }
                let profile = Self.makeScreenProfile(width: width, height: height, screenSizeOverride: previewSize)
                let snap = self.buildSnapshot(dt: 1.0 / 15.0, dashboardConnected: self.running, forceDemoIfIdle: true)
                guard let pb = self.renderer.renderPixelBuffer(snapshot: snap, selection: currentSel, screenProfile: profile) else {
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
            self.lastEncoderRecoveryLogAt = -.infinity
            self.stateLock.withLock { self.consecutiveEncoderFailures = 0 }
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
            self.onLog?("自定义仪表已启动（\(evenW)×\(evenH) @ \(targetFPS) FPS，主题：\(self.currentThemeDisplayName)）")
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
                    self.stateLock.withLock { self.consecutiveEncoderFailures = 0 }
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
        let failures = stateLock.withLock { consecutiveEncoderFailures }
        let cooldown: TimeInterval = failures < 2 ? 0.6 : (failures < 5 ? 1.5 : 3.0)
        guard now - lastEncoderRecoveryAt >= cooldown else { return }
        lastEncoderRecoveryAt = now
        let nextFailures = stateLock.withLock { () -> Int in
            consecutiveEncoderFailures += 1
            return consecutiveEncoderFailures
        }
        if rebuildEncoderOnRenderQueue(logErrors: false) {
            if nextFailures <= 3 || now - lastEncoderRecoveryLogAt >= 30 {
                lastEncoderRecoveryLogAt = now
                onLog?("自定义仪表编码器已自动恢复（防锁屏/切后台卡死）")
            }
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
        let (useDemo, maxScale): (Bool, Double) = stateLock.withLock {
            (demoModeStorage || (forceDemoIfIdle && !running), lowSpeedScale25Storage ? 25 : 120)
        }
        if useDemo {
            let (soc, voltage, power, connected) = stateLock.withLock { (bmsSoc, bmsVoltage, bmsPowerW, bmsConnected) }
            var snap = demoGenerator.advance(
                dt: dt,
                dashboardConnected: dashboardConnected,
                batteryLevel: soc.map { Double($0) / 100.0 } ?? 0.84,
                includeNavigation: false,
                includeTirePressure: false
            )
            snap.maxScaleKmh = maxScale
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
                maxScaleKmh: maxScale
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

            let (currentSel, requestedIDR) = stateLock.withLock { () -> (ThemeSelection, Bool) in
                let idr = forceNextKeyframe
                forceNextKeyframe = false
                return (selectionStorage, idr)
            }
            let profile = cachedScreenProfile ?? Self.makeScreenProfile(width: outputWidth, height: outputHeight)
            let snap = buildSnapshot(dt: dt, dashboardConnected: true, forceDemoIfIdle: false)

            guard let pixelBuffer = renderer.renderPixelBuffer(
                snapshot: snap,
                selection: currentSel,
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

    private static func makeScreenProfile(
        width: Int,
        height: Int,
        screenSizeOverride: DashboardScreenSize? = nil
    ) -> DashScreenProfile {
        let screenSize: DashboardScreenSize
        let inches: Double
        if let override = screenSizeOverride {
            screenSize = override
            switch override {
            case .fourThreeInch: inches = 4.3
            case .fiveInch: inches = 5.0
            case .sixTwoInch: inches = 6.2
            case .sevenInch: inches = 7.0
            }
        } else if width <= 520 && height <= 320 {
            screenSize = .fourThreeInch
            inches = 4.3
        } else if width <= 900 {
            screenSize = .fiveInch
            inches = 5.0
        } else if width <= 1100 && height >= 560 {
            screenSize = .sevenInch
            inches = 7.0
        } else {
            screenSize = .sixTwoInch
            inches = 6.2
        }
        return DashScreenProfile(
            id: "nfx_\(width)x\(height)",
            displayName: "NFX car \(width)×\(height)",
            width: Double(width),
            height: Double(height),
            physicalInches: inches,
            brand: screenSize == .fiveInch || screenSize == .fourThreeInch ? .ninebot : .zeeho,
            screenSize: screenSize,
            backingScale: 1.0
        )
    }
}

// MARK: - Native Theme Gallery + Online Marketplace Sheet

final class CustomDashboardThemePickerViewController: UIViewController, UITableViewDataSource, UITableViewDelegate, PHPickerViewControllerDelegate, UIDocumentPickerDelegate {
    private static let communityShortcuts: [(title: String, subtitle: String, url: String)] = [
        (
            title: "武陵听雷 · 流光（极核 6.2 寸动态山水）",
            subtitle: "GitHub 社区主题 · becomingtrue114514-sketch",
            url: "https://github.com/becomingtrue114514-sketch/ninebotdash-theme-wuling-river"
        ),
        (
            title: "复古单色液晶（5 寸段码 LCD · GPL-3.0）",
            subtitle: "GitHub 社区主题 · @duckgagagaga-afk",
            url: "https://github.com/duckgagagaga-afk/ninebotdash_theme_throwbackLCD"
        )
    ]

    private let engine: CustomDashboardEngine
    private let onChanged: () -> Void
    private let onLog: (String) -> Void

    private let previewImageView = UIImageView()
    private let filterControl = UISegmentedControl(items: ["全部", "官方", "社区", "主题市场"])
    private let demoSwitch = UISwitch()
    private let lowSpeedSwitch = UISwitch()
    private let dimLabel = UILabel()
    private let dimSlider = UISlider()
    private let wallpaperButton = UIButton(type: .system)
    private let resetTripButton = UIButton(type: .system)
    private let marketStatusLabel = UILabel()
    private let tableView = UITableView(frame: .zero, style: .insetGrouped)
    private let marketRefreshControl = UIRefreshControl()
    private lazy var refreshBarButton = UIBarButtonItem(
        barButtonSystemItem: .refresh,
        target: self,
        action: #selector(retryMarketplaceTapped)
    )
    private lazy var doneBarButton = UIBarButtonItem(
        barButtonSystemItem: .done,
        target: self,
        action: #selector(closeTapped)
    )
    private lazy var importBarButton = UIBarButtonItem(
        title: "导入主题",
        style: .plain,
        target: self,
        action: #selector(importThemeTapped)
    )

    private var displayedDescriptors: [AnyThemeDescriptor] = []
    private var marketplaceEntries: [ThemeRegistryEntry] = []
    private var marketplaceSourceBadge: String = ""
    private var marketplaceLoading = false
    private var hasRefreshedMarketplaceThisSession = false
    private var isImportingExternal = false
    private var marketplaceError: String?
    private var downloadingInstallIds: Set<String> = []
    private var dimApplyWorkItem: DispatchWorkItem?

    init(engine: CustomDashboardEngine, onChanged: @escaping () -> Void, onLog: @escaping (String) -> Void) {
        self.engine = engine
        self.onChanged = onChanged
        self.onLog = onLog
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "主题库与主题市场"
        view.backgroundColor = .systemGroupedBackground
        navigationItem.leftBarButtonItem = importBarButton
        navigationItem.rightBarButtonItems = [doneBarButton, refreshBarButton]

        filterControl.selectedSegmentIndex = 0
        filterControl.addTarget(self, action: #selector(filterChanged), for: .valueChanged)

        previewImageView.contentMode = .scaleAspectFill
        previewImageView.clipsToBounds = true
        previewImageView.layer.cornerRadius = 12
        previewImageView.backgroundColor = .secondarySystemBackground

        let demoLabel = UILabel()
        demoLabel.text = "模拟骑行"
        demoLabel.font = .preferredFont(forTextStyle: .footnote)
        demoSwitch.isOn = engine.isDemoMode
        demoSwitch.addTarget(self, action: #selector(demoToggled), for: .valueChanged)

        let lowSpeedLabel = UILabel()
        lowSpeedLabel.text = "25km/h满刻度"
        lowSpeedLabel.font = .preferredFont(forTextStyle: .footnote)
        lowSpeedSwitch.isOn = engine.isLowSpeedScale25
        lowSpeedSwitch.addTarget(self, action: #selector(lowSpeedToggled), for: .valueChanged)

        let switchesRow = UIStackView(arrangedSubviews: [demoLabel, demoSwitch, UIView(), lowSpeedLabel, lowSpeedSwitch])
        switchesRow.axis = .horizontal
        switchesRow.alignment = .center
        switchesRow.spacing = 6

        dimLabel.font = .preferredFont(forTextStyle: .footnote)
        dimLabel.textColor = .secondaryLabel
        dimSlider.minimumValue = 0.0
        dimSlider.maximumValue = 0.80
        dimSlider.addTarget(self, action: #selector(dimSliderChanged), for: .valueChanged)
        dimSlider.addTarget(self, action: #selector(dimSliderEnded), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        let dimRow = UIStackView(arrangedSubviews: [dimLabel, dimSlider])
        dimRow.axis = .horizontal
        dimRow.alignment = .center
        dimRow.spacing = 10
        dimLabel.setContentHuggingPriority(.required, for: .horizontal)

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

        marketStatusLabel.font = .preferredFont(forTextStyle: .caption1)
        marketStatusLabel.textColor = .secondaryLabel
        marketStatusLabel.numberOfLines = 3
        marketStatusLabel.isHidden = true
        marketStatusLabel.isUserInteractionEnabled = true
        marketStatusLabel.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(retryMarketplaceTapped)))

        marketRefreshControl.addTarget(self, action: #selector(retryMarketplaceTapped), for: .valueChanged)

        let headerStack = UIStackView(arrangedSubviews: [previewImageView, filterControl, switchesRow, dimRow, actionRow, marketStatusLabel])
        headerStack.axis = .vertical
        headerStack.spacing = 8
        headerStack.translatesAutoresizingMaskIntoConstraints = false

        tableView.dataSource = self
        tableView.delegate = self
        tableView.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(headerStack)
        view.addSubview(tableView)
        NSLayoutConstraint.activate([
            headerStack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            headerStack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            headerStack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            previewImageView.heightAnchor.constraint(equalTo: previewImageView.widthAnchor, multiplier: 672.0 / 1280.0),

            tableView.topAnchor.constraint(equalTo: headerStack.bottomAnchor, constant: 6),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        if let cached = engine.registryClient.loadCachedIndex() {
            marketplaceEntries = cached.themes
            marketplaceSourceBadge = "本地缓存"
        }
        reloadThemes()
        refreshPreviewAndControls()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        cancelPendingDimWork()
    }

    private var isMarketplaceTab: Bool { filterControl.selectedSegmentIndex == 3 }

    private func cancelPendingDimWork() {
        dimApplyWorkItem?.cancel()
        dimApplyWorkItem = nil
    }

    private func presentAlertSafely(title: String, message: String) {
        guard viewIfLoaded?.window != nil, presentedViewController == nil else { return }
        let ac = UIAlertController(title: title, message: message, preferredStyle: .alert)
        ac.addAction(UIAlertAction(title: "好", style: .default))
        present(ac, animated: true)
    }

    private func updateVersionsMap() -> [String: String] {
        guard !marketplaceEntries.isEmpty else { return [:] }
        let index = ThemeRegistryIndex(themes: marketplaceEntries)
        let updates = ThemeRegistryClient.availableUpdates(installed: engine.installedHotThemes, index: index)
        return updates.mapValues(\.version)
    }

    private func reloadThemes() {
        let updates = updateVersionsMap()
        let all = engine.hotThemeStore.allDescriptors(updateVersions: updates)
        let officialCount = all.filter { !$0.isHotLoaded && $0.tier == .official }.count
        let communityCount = all.filter { !$0.isHotLoaded && $0.tier == .community }.count
        let hotCount = all.filter { $0.isHotLoaded }.count
        filterControl.setTitle("全部(\(all.count))", forSegmentAt: 0)
        filterControl.setTitle("官方(\(officialCount))", forSegmentAt: 1)
        filterControl.setTitle("社区(\(communityCount))", forSegmentAt: 2)
        filterControl.setTitle(hotCount > 0 ? "市场(\(hotCount)已装)" : "主题市场", forSegmentAt: 3)

        switch filterControl.selectedSegmentIndex {
        case 1:
            displayedDescriptors = all.filter { !$0.isHotLoaded && $0.tier == .official }
        case 2:
            displayedDescriptors = all.filter { !$0.isHotLoaded && $0.tier == .community }
        default:
            displayedDescriptors = all
        }

        importBarButton.isEnabled = !isImportingExternal
        refreshBarButton.isEnabled = !marketplaceLoading && !isImportingExternal
        navigationItem.rightBarButtonItems = isMarketplaceTab ? [doneBarButton, refreshBarButton] : [doneBarButton]
        let hasRefreshControl = (tableView.refreshControl === marketRefreshControl)
        if hasRefreshControl != isMarketplaceTab {
            if !isMarketplaceTab, marketRefreshControl.isRefreshing {
                marketRefreshControl.endRefreshing()
            }
            tableView.refreshControl = isMarketplaceTab ? marketRefreshControl : nil
        }
        if !marketplaceLoading, marketRefreshControl.isRefreshing {
            marketRefreshControl.endRefreshing()
        }

        marketStatusLabel.isHidden = !isMarketplaceTab && !isImportingExternal
        if isImportingExternal {
            marketStatusLabel.text = "正在导入外部主题包，请稍候…"
        } else if isMarketplaceTab {
            if marketplaceLoading {
                marketStatusLabel.text = marketplaceEntries.isEmpty
                    ? "正在通过国内加速节点拉取在线主题市场…"
                    : "正在刷新在线主题市场（当前显示 \(marketplaceEntries.count) 套缓存）…"
            } else if let err = marketplaceError {
                marketStatusLabel.text = "刷新失败：\(err)（下拉或点右上角刷新重试）"
            } else if marketplaceEntries.isEmpty {
                marketStatusLabel.text = "暂未拉取到市场列表，下拉或点右上角刷新重试；也可点左上角「导入主题」加载 GitHub / ZIP 主题。"
            } else {
                let badge = marketplaceSourceBadge.isEmpty ? "" : " · \(marketplaceSourceBadge)"
                let updateCount = updates.count
                let updateHint = updateCount > 0 ? "（\(updateCount) 套可更新）" : ""
                marketStatusLabel.text = "共 \(marketplaceEntries.count) 套官方在线热加载主题\(updateHint)\(badge)。轻点安装/升级，左滑卸载；点左上角「导入主题」可导入 GitHub / ZIP 主题。"
            }
        }
        tableView.reloadData()
    }

    private func loadMarketplaceIfNeeded(forceRefresh: Bool = false) {
        guard !marketplaceLoading else { return }
        if !forceRefresh, hasRefreshedMarketplaceThisSession, !marketplaceEntries.isEmpty { return }
        marketplaceLoading = true
        marketplaceError = nil
        reloadThemes()
        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.engine.registryClient.fetchRegistryIndex(forceRefresh: forceRefresh)
                await MainActor.run {
                    self.marketplaceLoading = false
                    self.hasRefreshedMarketplaceThisSession = true
                    self.marketplaceEntries = result.index.themes
                    self.marketplaceSourceBadge = result.fromCache ? "离线缓存" : "已同步 · \(result.usedNodeName)"
                    self.marketplaceError = nil
                    self.reloadThemes()
                }
            } catch {
                await MainActor.run {
                    self.marketplaceLoading = false
                    self.marketplaceError = error.localizedDescription
                    self.reloadThemes()
                }
            }
        }
    }

    private func refreshPreviewAndControls() {
        let supportsWallpaper = engine.currentThemeSupportsWallpaper
        wallpaperButton.isEnabled = supportsWallpaper
        wallpaperButton.configuration?.title = supportsWallpaper ? "选择相册壁纸" : "当前主题不支持壁纸"
        dimSlider.isEnabled = supportsWallpaper
        let dim = engine.currentWallpaperDimStrength
        dimSlider.value = Float(dim)
        dimLabel.text = String(format: "壁纸压暗 %d%%", Int((dim * 100).rounded()))
        engine.renderPreviewImage(width: 640, height: 336) { [weak self] image in
            guard let self, let image else { return }
            self.previewImageView.image = image
        }
    }

    @objc private func closeTapped() { dismiss(animated: true) }

    @objc private func filterChanged() {
        reloadThemes()
        if isMarketplaceTab {
            loadMarketplaceIfNeeded(forceRefresh: !hasRefreshedMarketplaceThisSession || marketplaceEntries.isEmpty)
        }
    }

    @objc private func demoToggled() {
        engine.isDemoMode = demoSwitch.isOn
        onChanged()
        refreshPreviewAndControls()
        onLog(engine.isDemoMode ? "已开启自定义仪表模拟骑行" : "已关闭自定义仪表模拟骑行")
    }

    @objc private func lowSpeedToggled() {
        engine.isLowSpeedScale25 = lowSpeedSwitch.isOn
        onChanged()
        refreshPreviewAndControls()
        onLog(engine.isLowSpeedScale25 ? "速度表满刻度已切换为 25 km/h" : "速度表满刻度已恢复 120 km/h")
    }

    @objc private func retryMarketplaceTapped() {
        guard isMarketplaceTab, !marketplaceLoading else {
            if marketRefreshControl.isRefreshing { marketRefreshControl.endRefreshing() }
            return
        }
        loadMarketplaceIfNeeded(forceRefresh: true)
    }

    @objc private func importThemeTapped() {
        guard !isImportingExternal, viewIfLoaded?.window != nil, presentedViewController == nil else { return }
        let sheet = UIAlertController(
            title: "导入外部热加载主题",
            message: "支持任意 GitHub / Gitee / GitCode / AtomGit 主题仓库链接，或本地 .zip / .ndtheme 压缩包。",
            preferredStyle: .actionSheet
        )
        sheet.addAction(UIAlertAction(title: "输入 Git / GitHub / 压缩包链接…", style: .default) { [weak self] _ in
            self?.promptGitURLImport(prefill: nil)
        })
        for item in Self.communityShortcuts {
            sheet.addAction(UIAlertAction(title: "快捷导入：\(item.title)", style: .default) { [weak self] _ in
                self?.runGitURLImport(urlString: item.url, selectedSubpath: nil)
            })
        }
        sheet.addAction(UIAlertAction(title: "从「文件」选择本地 .zip / .ndtheme…", style: .default) { [weak self] _ in
            self?.presentLocalZipPicker()
        })
        sheet.addAction(UIAlertAction(title: "取消", style: .cancel))
        if let pop = sheet.popoverPresentationController {
            pop.barButtonItem = importBarButton
        }
        present(sheet, animated: true)
    }

    private func promptGitURLImport(prefill: String?) {
        guard viewIfLoaded?.window != nil, presentedViewController == nil else { return }
        let ac = UIAlertController(
            title: "从 Git / 链接导入主题",
            message: "输入 owner/repo、https://github.com/owner/repo、Gitee/GitCode 链接，或 .zip/.ndtheme/theme.json 直链：",
            preferredStyle: .alert
        )
        ac.addTextField { tf in
            tf.placeholder = "例如 owner/repo 或 https://github.com/..."
            tf.text = prefill
            tf.keyboardType = .URL
            tf.autocapitalizationType = .none
            tf.autocorrectionType = .no
            tf.clearButtonMode = .whileEditing
        }
        ac.addAction(UIAlertAction(title: "取消", style: .cancel))
        ac.addAction(UIAlertAction(title: "导入并应用", style: .default) { [weak self] _ in
            let raw = ac.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !raw.isEmpty else { return }
            self?.runGitURLImport(urlString: raw, selectedSubpath: nil)
        })
        present(ac, animated: true)
    }

    private func runGitURLImport(urlString: String, selectedSubpath: String?) {
        guard !isImportingExternal else { return }
        cancelPendingDimWork()
        isImportingExternal = true
        reloadThemes()
        let engineRef = self.engine
        let onChanged = self.onChanged
        let onLog = self.onLog
        onLog("正在导入外部主题：\(urlString)…")
        Task { [weak self] in
            do {
                let outcome = try await engineRef.installHotTheme(fromURL: urlString, selectedSubpath: selectedSubpath)
                await MainActor.run {
                    switch outcome {
                    case .installed(let installed, let node):
                        let via = node.isEmpty ? "" : "（经由 \(node)）"
                        engineRef.selection = .hot(installed.installId)
                        onChanged()
                        onLog("外部主题导入并应用成功：\(installed.manifest.name) v\(installed.manifest.version)\(via)")
                        guard let self else { return }
                        self.isImportingExternal = false
                        self.reloadThemes()
                        self.refreshPreviewAndControls()
                        self.presentAlertSafely(
                            title: "主题导入成功",
                            message: "已安装并切换至「\(installed.manifest.name)」v\(installed.manifest.version)\(via)。"
                        )
                    case .monorepoSelection(let source, _, let subpaths):
                        guard let self else { return }
                        self.isImportingExternal = false
                        self.reloadThemes()
                        self.presentMonorepoSubpathPicker(sourceURL: source.originalURL, subpaths: subpaths)
                    }
                }
            } catch {
                await MainActor.run {
                    onLog("外部主题导入失败：\(error.localizedDescription)")
                    guard let self else { return }
                    self.isImportingExternal = false
                    self.reloadThemes()
                    self.presentAlertSafely(title: "主题导入失败", message: error.localizedDescription)
                }
            }
        }
    }

    private func presentMonorepoSubpathPicker(sourceURL: String, subpaths: [String]) {
        guard viewIfLoaded?.window != nil, presentedViewController == nil else { return }
        let sheet = UIAlertController(
            title: "选择仓库中的子主题",
            message: "检测到 \(subpaths.count) 套子主题，请选择要导入的一项：",
            preferredStyle: .actionSheet
        )
        for sub in subpaths {
            sheet.addAction(UIAlertAction(title: sub, style: .default) { [weak self] _ in
                self?.runGitURLImport(urlString: sourceURL, selectedSubpath: sub)
            })
        }
        sheet.addAction(UIAlertAction(title: "取消", style: .cancel))
        if let pop = sheet.popoverPresentationController {
            pop.barButtonItem = importBarButton
        }
        present(sheet, animated: true)
    }

    private func presentLocalZipPicker() {
        guard viewIfLoaded?.window != nil, presentedViewController == nil else { return }
        var types: [UTType] = [.zip]
        if let ndtheme = UTType(filenameExtension: "ndtheme") {
            types.append(ndtheme)
        }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first, !isImportingExternal else { return }
        cancelPendingDimWork()
        let accessed = url.startAccessingSecurityScopedResource()
        let readResult = Result { try Data(contentsOf: url) }
        if accessed { url.stopAccessingSecurityScopedResource() }
        let fileName = url.lastPathComponent
        switch readResult {
        case .failure(let error):
            onLog("无法读取本地主题包：\(error.localizedDescription)")
            presentAlertSafely(title: "本地主题导入失败", message: error.localizedDescription)
        case .success(let data):
            isImportingExternal = true
            reloadThemes()
            let engineRef = self.engine
            let onChanged = self.onChanged
            let onLog = self.onLog
            onLog("正在解析并校验本地主题包：\(fileName)…")
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let installResult = Result {
                    try engineRef.installHotTheme(fromZipData: data, sourceURL: fileName)
                }
                DispatchQueue.main.async {
                    switch installResult {
                    case .success(let installed):
                        engineRef.selection = .hot(installed.installId)
                        onChanged()
                        onLog("本地主题包导入并应用成功：\(installed.manifest.name) v\(installed.manifest.version)")
                        guard let self else { return }
                        self.isImportingExternal = false
                        self.reloadThemes()
                        self.refreshPreviewAndControls()
                        self.presentAlertSafely(
                            title: "本地主题导入成功",
                            message: "已安装并切换至「\(installed.manifest.name)」v\(installed.manifest.version)。"
                        )
                    case .failure(let error):
                        onLog("本地主题包导入失败：\(error.localizedDescription)")
                        guard let self else { return }
                        self.isImportingExternal = false
                        self.reloadThemes()
                        self.presentAlertSafely(title: "本地主题导入失败", message: error.localizedDescription)
                    }
                }
            }
        }
    }

    @objc private func dimSliderChanged() {
        let value = Double(dimSlider.value)
        dimLabel.text = String(format: "壁纸压暗 %d%%", Int((value * 100).rounded()))
        dimApplyWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.applyDimValue(value)
        }
        dimApplyWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    @objc private func dimSliderEnded() {
        cancelPendingDimWork()
        applyDimValue(Double(dimSlider.value))
    }

    private func applyDimValue(_ value: Double) {
        engine.setWallpaperDimStrength(value)
        engine.renderPreviewImage(width: 640, height: 336) { [weak self] image in
            guard let self, let image else { return }
            self.previewImageView.image = image
        }
    }

    @objc private func resetTripTapped() {
        engine.resetTrip()
        onLog("已重置自定义仪表本次里程与极速")
    }

    @objc private func pickWallpaperTapped() {
        guard viewIfLoaded?.window != nil, presentedViewController == nil else { return }
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 1
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        present(picker, animated: true)
    }

    // MARK: UITableView

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        isMarketplaceTab ? marketplaceEntries.count : displayedDescriptors.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "theme") ?? UITableViewCell(style: .subtitle, reuseIdentifier: "theme")
        var cfg = cell.defaultContentConfiguration()

        if isMarketplaceTab {
            let entry = marketplaceEntries[indexPath.row]
            let installed = engine.hotThemeStore.installedTheme(for: entry.installId)
            let isDownloading = downloadingInstallIds.contains(entry.installId)
            let isSelected = (engine.selection == .hot(entry.installId))
            let hasUpdate = installed.map { ThemeRegistryClient.isRemoteEntryNewer(remote: entry, installed: $0) } ?? false
            let isCompatible = ThemeRegistryClient.isAppVersionCompatible(
                minAppVersion: entry.minAppVersion,
                currentAppVersion: CustomDashboardEngine.ninebotDashCoreVersion
            )
            let statusTag: String
            if isDownloading {
                statusTag = "下载安装中…"
            } else if let installed {
                if hasUpdate {
                    statusTag = "有更新 v\(entry.version) · 点此升级"
                } else {
                    statusTag = isSelected
                        ? "已应用 v\(installed.manifest.version)"
                        : "已安装 v\(installed.manifest.version) · 点此应用"
                }
            } else if !isCompatible, let req = entry.minAppVersion {
                statusTag = "v\(entry.version) · 需引擎 v\(req)+"
            } else {
                statusTag = "v\(entry.version) · 点此下载安装"
            }
            cfg.text = "\(entry.name)  [\(statusTag)]"
            let runtimeErr = engine.hotThemeStore.lastRuntimeError(for: entry.installId)
            let baseSub = "@\(entry.author) · \(entry.subtitle)"
            cfg.secondaryText = runtimeErr.map { "\(baseSub) · 运行异常：\($0)" } ?? baseSub
            cfg.secondaryTextProperties.color = runtimeErr != nil ? .systemOrange : .secondaryLabel
            cfg.secondaryTextProperties.numberOfLines = 2
            cell.contentConfiguration = cfg
            cell.accessoryType = isSelected ? .checkmark : (installed != nil && !hasUpdate ? .none : .disclosureIndicator)
            return cell
        }

        let item = displayedDescriptors[indexPath.row]
        let badge = item.capabilities.supportsCustomWallpaper ? " · 可换壁纸" : ""
        let hotBadge = item.isHotLoaded ? " · 热加载" : ""
        let updateBadge = item.hasUpdate ? " · 有更新 v\(item.availableUpdateVersion ?? "")" : ""
        let runtimeErr = item.selection.hotInstallId.flatMap { engine.hotThemeStore.lastRuntimeError(for: $0) }
        cfg.text = item.displayName + (item.hasUpdate ? "  [可升级]" : "")
        let baseSub = "\(item.tier.shortBadge)\(hotBadge)\(updateBadge) · \(item.subtitle)\(badge)"
        cfg.secondaryText = runtimeErr.map { "\(baseSub) · 运行异常：\($0)" } ?? baseSub
        cfg.secondaryTextProperties.color = runtimeErr != nil ? .systemOrange : .secondaryLabel
        cfg.secondaryTextProperties.numberOfLines = 2
        cell.contentConfiguration = cfg
        cell.accessoryType = (item.selection == engine.selection) ? .checkmark : .none
        return cell
    }

    private func startMarketplaceInstall(_ entry: ThemeRegistryEntry) {
        guard !downloadingInstallIds.contains(entry.installId) else { return }
        if !ThemeRegistryClient.isAppVersionCompatible(
            minAppVersion: entry.minAppVersion,
            currentAppVersion: CustomDashboardEngine.ninebotDashCoreVersion
        ) {
            let req = entry.minAppVersion ?? "?"
            presentAlertSafely(
                title: "引擎版本不兼容",
                message: "主题「\(entry.name)」要求 NinebotDash 引擎 v\(req) 及以上，当前内置引擎为 v\(CustomDashboardEngine.ninebotDashCoreVersion)。"
            )
            return
        }
        downloadingInstallIds.insert(entry.installId)
        reloadThemes()
        let engineRef = self.engine
        let onChanged = self.onChanged
        let onLog = self.onLog
        onLog("正在从主题市场下载安装：\(entry.name)（v\(entry.version)）…")
        Task { [weak self] in
            do {
                let installed = try await engineRef.installMarketplaceTheme(entry)
                await MainActor.run {
                    engineRef.selection = .hot(installed.installId)
                    onChanged()
                    onLog("主题市场安装并应用成功：\(installed.manifest.name) v\(installed.manifest.version)")
                    guard let self else { return }
                    self.downloadingInstallIds.remove(entry.installId)
                    self.cancelPendingDimWork()
                    self.reloadThemes()
                    self.refreshPreviewAndControls()
                }
            } catch {
                await MainActor.run {
                    onLog("主题市场下载失败：\(entry.name) · \(error.localizedDescription)")
                    guard let self else { return }
                    self.downloadingInstallIds.remove(entry.installId)
                    self.reloadThemes()
                    self.presentAlertSafely(title: "主题下载失败", message: error.localizedDescription)
                }
            }
        }
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)

        if isMarketplaceTab {
            let entry = marketplaceEntries[indexPath.row]
            guard !downloadingInstallIds.contains(entry.installId) else { return }
            if let installed = engine.hotThemeStore.installedTheme(for: entry.installId),
               !ThemeRegistryClient.isRemoteEntryNewer(remote: entry, installed: installed) {
                cancelPendingDimWork()
                engine.selection = .hot(entry.installId)
                reloadThemes()
                onChanged()
                refreshPreviewAndControls()
                onLog("已应用热加载主题：\(entry.name)")
                return
            }
            startMarketplaceInstall(entry)
            return
        }

        let item = displayedDescriptors[indexPath.row]
        cancelPendingDimWork()
        engine.selection = item.selection
        tableView.reloadData()
        onChanged()
        refreshPreviewAndControls()
        if let hotId = item.selection.hotInstallId, let err = engine.hotThemeStore.lastRuntimeError(for: hotId) {
            onLog("自定义仪表主题已切换为：\(item.displayName)（运行提示：\(err)）")
        } else {
            onLog("自定义仪表主题已切换为：\(item.displayName)")
        }
    }

    func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        let installId: String?
        var upgradeEntry: ThemeRegistryEntry?
        if isMarketplaceTab {
            let entry = marketplaceEntries[indexPath.row]
            installId = engine.hotThemeStore.isInstalled(entry.installId) ? entry.installId : nil
        } else {
            let item = displayedDescriptors[indexPath.row]
            installId = item.selection.hotInstallId
            if item.hasUpdate, let hotId = installId {
                upgradeEntry = marketplaceEntries.first { $0.installId == hotId }
            }
        }
        guard let targetId = installId,
              !downloadingInstallIds.contains(targetId),
              !isImportingExternal else { return nil }
        let delete = UIContextualAction(style: .destructive, title: "卸载") { [weak self] _, _, done in
            self?.cancelPendingDimWork()
            self?.engine.uninstallHotTheme(installId: targetId)
            self?.reloadThemes()
            self?.onChanged()
            self?.refreshPreviewAndControls()
            self?.onLog("已卸载热加载主题：\(targetId)")
            done(true)
        }
        var actions = [delete]
        if let entry = upgradeEntry {
            let upgrade = UIContextualAction(style: .normal, title: "升级") { [weak self] _, _, done in
                self?.startMarketplaceInstall(entry)
                done(true)
            }
            upgrade.backgroundColor = .systemBlue
            actions.append(upgrade)
        }
        return UISwipeActionsConfiguration(actions: actions)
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
                        self.presentAlertSafely(title: "无法读取图片", message: "请选择另一张照片再试。")
                        return
                    }
                    do {
                        try self.engine.importWallpaper(data: data)
                        self.onChanged()
                        self.refreshPreviewAndControls()
                        self.onLog("已更新当前主题的自定义背景壁纸")
                    } catch {
                        self.presentAlertSafely(title: "壁纸设置失败", message: error.localizedDescription)
                    }
                }
            }
        }
    }
}
