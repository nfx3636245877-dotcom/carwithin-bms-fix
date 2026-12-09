// SPDX-License-Identifier: GPL-3.0-or-later
import AVFoundation
import CoreGraphics
import CoreLocation
import CoreMotion
import Foundation
import UIKit
import VideoToolbox

enum CustomDashboardTheme: String, CaseIterable, Sendable {
    case cyberNeon
    case trackGT
    case classicAnalog
    case wallpaperHUD

    var title: String {
        switch self {
        case .cyberNeon: return "赛博霓虹"
        case .trackGT: return "极简赛道"
        case .classicAnalog: return "机械指针"
        case .wallpaperHUD: return "壁纸仪表"
        }
    }

    var subtitle: String {
        switch self {
        case .cyberNeon: return "霓虹青/品红弧形速度表 + G 值 + BMS 卡片"
        case .trackGT: return "高对比赛道能量条 + 居中大时速 + BMS 功率条"
        case .classicAnalog: return "经典双圆机械表盘 + 指针时速 + BMS 电量环"
        case .wallpaperHUD: return "相册自选全屏壁纸 + 磨砂时速/BMS 悬浮层"
        }
    }

    var iconName: String {
        switch self {
        case .cyberNeon: return "sparkles"
        case .trackGT: return "flag.checkered"
        case .classicAnalog: return "gauge.with.needle"
        case .wallpaperHUD: return "photo.on.rectangle.angled"
        }
    }
}

struct CustomDashboardTelemetry: Sendable {
    var speedKmh: Double = 0
    var maxSpeedKmh: Double = 0
    var tripKm: Double = 0
    var tripSeconds: TimeInterval = 0
    var longitudinalG: Double = 0
    var gpsActive: Bool = false
    var soc: Int?
    var voltage: Double?
    var current: Double?
    var powerW: Int?
    var temperatureC: Double?
    var cellDeltaMv: Int?
    var bmsConnected: Bool = false
}

/// Renders NinebotDash-style full-canvas custom dashboards at the active instrument resolution
/// and hardware-encodes them into Annex-B H.264 frames for NativeReceiver.
final class CustomDashboardEngine: NSObject, CLLocationManagerDelegate {
    private static let themeKey = "customDashboardTheme"
    private static let maxScaleKey = "customDashboardMaxScale"

    private let renderQueue = DispatchQueue(label: "CarWithin.customDashboard", qos: .userInitiated)
    private let stateLock = NSLock()
    private var telemetry = CustomDashboardTelemetry()
    private var themeStorage: CustomDashboardTheme
    private var maxScaleKmhStorage: Double
    private var wallpaperCGImage: CGImage?

    private var timer: DispatchSourceTimer?
    private var encoder: H264Encoder?
    private var pixelBufferPool: CVPixelBufferPool?
    private var outputWidth: Int = 1280
    private var outputHeight: Int = 672
    private var frameIndex: Int64 = 0
    private var running = false
    private var startedAt: Date?

    private let locationManager = CLLocationManager()
    private var lastLocation: CLLocation?
    private let motionManager = CMMotionManager()

    var onEncodedFrame: ((Data, Bool) -> Void)?
    var onLog: ((String) -> Void)?

    override init() {
        let savedRaw = UserDefaults.standard.string(forKey: Self.themeKey)
        self.themeStorage = savedRaw.flatMap(CustomDashboardTheme.init(rawValue:)) ?? .cyberNeon
        let savedMax = UserDefaults.standard.double(forKey: Self.maxScaleKey)
        self.maxScaleKmhStorage = savedMax >= 40 ? savedMax : 120
        super.init()
        self.wallpaperCGImage = Self.loadSavedWallpaper()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.activityType = .automotiveNavigation
    }

    var theme: CustomDashboardTheme {
        get { stateLock.withLock { themeStorage } }
        set {
            stateLock.withLock { themeStorage = newValue }
            UserDefaults.standard.set(newValue.rawValue, forKey: Self.themeKey)
        }
    }

    var maxScaleKmh: Double {
        get { stateLock.withLock { maxScaleKmhStorage } }
        set {
            let clamped = max(60, min(200, newValue))
            stateLock.withLock { maxScaleKmhStorage = clamped }
            UserDefaults.standard.set(clamped, forKey: Self.maxScaleKey)
        }
    }

    var hasWallpaper: Bool {
        stateLock.withLock { wallpaperCGImage != nil }
    }

    func setWallpaper(_ image: UIImage?) {
        guard let image else {
            stateLock.withLock { wallpaperCGImage = nil }
            try? FileManager.default.removeItem(at: Self.wallpaperFileURL())
            return
        }
        let normalized = Self.downscaleForWallpaper(image, maxDimension: 1600)
        if let cg = normalized.cgImage {
            stateLock.withLock { wallpaperCGImage = cg }
        }
        if let jpeg = normalized.jpegData(compressionQuality: 0.85) {
            let url = Self.wallpaperFileURL()
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? jpeg.write(to: url, options: .atomic)
        }
    }

    func updateBMS(_ reading: ANTBMSReading?) {
        stateLock.withLock {
            if let reading {
                telemetry.bmsConnected = true
                telemetry.soc = reading.stateOfCharge
                telemetry.voltage = reading.voltage
                telemetry.current = reading.current
                telemetry.powerW = reading.power
                telemetry.temperatureC = reading.mosTemperature ?? reading.temperatures.compactMap { $0 }.max()
                if let delta = reading.reportedCellDelta {
                    telemetry.cellDeltaMv = Int((delta * 1000.0).rounded())
                } else {
                    let validCells = reading.cells.compactMap { $0 }
                    if let hi = validCells.max(), let lo = validCells.min(), validCells.count >= 2 {
                        telemetry.cellDeltaMv = Int(((hi - lo) * 1000.0).rounded())
                    }
                }
            } else {
                telemetry.bmsConnected = false
                telemetry.soc = nil
                telemetry.voltage = nil
                telemetry.current = nil
                telemetry.powerW = nil
                telemetry.temperatureC = nil
                telemetry.cellDeltaMv = nil
            }
        }
    }

    func resetTrip() {
        stateLock.withLock {
            telemetry.maxSpeedKmh = 0
            telemetry.tripKm = 0
            telemetry.tripSeconds = 0
        }
        startedAt = Date()
        lastLocation = nil
    }

    func start(width: Int, height: Int, fps: Int = 25) {
        let evenW = max(480, width & ~1)
        let evenH = max(272, height & ~1)
        let targetFPS = max(15, min(30, fps))

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.startTelemetrySensors()
        }

        renderQueue.async { [weak self] in
            guard let self else { return }
            self.stopOnRenderQueue()
            self.outputWidth = evenW
            self.outputHeight = evenH
            self.frameIndex = 0
            self.startedAt = Date()
            self.running = true

            let pixels = evenW * evenH
            let bitrate = max(2_500_000, min(6_000_000, pixels * 5))
            do {
                self.pixelBufferPool = try Self.makePixelBufferPool(width: evenW, height: evenH)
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
            self.onLog?("自定义仪表已启动（\(evenW)×\(evenH) @ \(targetFPS) FPS，主题：\(self.theme.title)）")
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
        pixelBufferPool = nil
        if wasRunning {
            onLog?("自定义仪表已停止")
        }
    }

    // MARK: - Sensors (Main Queue)

    private func startTelemetrySensors() {
        let auth = locationManager.authorizationStatus
        if auth == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
        }
        if CLLocationManager.locationServicesEnabled() {
            locationManager.startUpdatingLocation()
        }
        if motionManager.isDeviceMotionAvailable {
            motionManager.deviceMotionUpdateInterval = 0.1
            motionManager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
                guard let self, let motion else { return }
                let accel = motion.userAcceleration
                let g = max(-1.5, min(1.5, -accel.z))
                self.stateLock.withLock {
                    self.telemetry.longitudinalG = self.telemetry.longitudinalG * 0.7 + g * 0.3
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
        let rawSpeedKmh = loc.speed >= 0 ? loc.speed * 3.6 : 0
        let speedKmh = rawSpeedKmh < 1.2 ? 0 : rawSpeedKmh

        var deltaKm = 0.0
        if let prev = lastLocation {
            let d = loc.distance(from: prev)
            if d >= 2.0 && d <= 200.0 && speedKmh >= 1.5 {
                deltaKm = d / 1000.0
            }
        }
        lastLocation = loc

        stateLock.withLock {
            telemetry.gpsActive = true
            telemetry.speedKmh = telemetry.speedKmh * 0.35 + speedKmh * 0.65
            if telemetry.speedKmh < 0.8 { telemetry.speedKmh = 0 }
            if telemetry.speedKmh > telemetry.maxSpeedKmh {
                telemetry.maxSpeedKmh = telemetry.speedKmh
            }
            telemetry.tripKm += deltaKm
        }
    }

    // MARK: - Frame Render & Encode

    private func renderAndEncodeFrame(fps: Int) {
        guard running, let pool = pixelBufferPool, let encoder else { return }

        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess,
              let pixelBuffer = buffer else { return }

        let (snap, currentTheme, maxScale, wallpaper) = stateLock.withLock { () -> (CustomDashboardTelemetry, CustomDashboardTheme, Double, CGImage?) in
            var copy = telemetry
            if let startedAt {
                copy.tripSeconds = Date().timeIntervalSince(startedAt)
            }
            return (copy, themeStorage, maxScaleKmhStorage, wallpaperCGImage)
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: base,
            width: outputWidth,
            height: outputHeight,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return }

        // Flip to standard UIKit top-left origin so drawing & text match screen coordinates cleanly.
        ctx.translateBy(x: 0, y: CGFloat(outputHeight))
        ctx.scaleBy(x: 1, y: -1)

        UIGraphicsPushContext(ctx)
        CustomDashboardRenderer.draw(
            in: ctx,
            size: CGSize(width: outputWidth, height: outputHeight),
            telemetry: snap,
            theme: currentTheme,
            maxScaleKmh: maxScale,
            wallpaper: wallpaper,
            now: Date()
        )
        UIGraphicsPopContext()

        let pts = CMTime(value: frameIndex, timescale: CMTimeScale(fps))
        let forceIDR = (frameIndex % Int64(fps) == 0)
        frameIndex += 1
        try? encoder.encode(pixelBuffer, presentationTime: pts, forceKeyframe: forceIDR)
    }

    private static func makePixelBufferPool(width: Int, height: Int) throws -> CVPixelBufferPool {
        let poolAttrs: [CFString: Any] = [kCVPixelBufferPoolMinimumBufferCountKey: 3]
        let pixelAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, pixelAttrs as CFDictionary, &pool)
        guard status == kCVReturnSuccess, let pool else {
            throw NSError(domain: "CustomDashboardEngine", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "无法创建帧缓冲池"])
        }
        return pool
    }

    private static func wallpaperFileURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("CarWithin", isDirectory: true)
            .appendingPathComponent("custom_dashboard_wallpaper.jpg")
    }

    private static func loadSavedWallpaper() -> CGImage? {
        guard let data = try? Data(contentsOf: wallpaperFileURL()),
              let image = UIImage(data: data) else { return nil }
        return image.cgImage
    }

    private static func downscaleForWallpaper(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxDimension, longest > 0 else { return image }
        let scale = maxDimension / longest
        let target = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        let renderer = UIGraphicsImageRenderer(size: target)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }
}

// MARK: - CoreGraphics Theme Renderer

private enum CustomDashboardRenderer {
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    static func draw(
        in ctx: CGContext,
        size: CGSize,
        telemetry: CustomDashboardTelemetry,
        theme: CustomDashboardTheme,
        maxScaleKmh: Double,
        wallpaper: CGImage?,
        now: Date
    ) {
        switch theme {
        case .cyberNeon:
            drawCyberNeon(in: ctx, size: size, t: telemetry, maxScale: maxScaleKmh, now: now)
        case .trackGT:
            drawTrackGT(in: ctx, size: size, t: telemetry, maxScale: maxScaleKmh, now: now)
        case .classicAnalog:
            drawClassicAnalog(in: ctx, size: size, t: telemetry, maxScale: maxScaleKmh, now: now)
        case .wallpaperHUD:
            drawWallpaperHUD(in: ctx, size: size, t: telemetry, maxScale: maxScaleKmh, wallpaper: wallpaper, now: now)
        }
    }

    // MARK: Theme 1 — 赛博霓虹 (Cyber Neon)

    private static func drawCyberNeon(in ctx: CGContext, size: CGSize, t: CustomDashboardTelemetry, maxScale: Double, now: Date) {
        let w = size.width, h = size.height
        let s = min(w / 1280.0, h / 672.0)

        // Deep cyber gradient background
        drawLinearGradient(
            in: ctx,
            rect: CGRect(origin: .zero, size: size),
            colors: [
                UIColor(red: 0.03, green: 0.05, blue: 0.12, alpha: 1).cgColor,
                UIColor(red: 0.06, green: 0.03, blue: 0.14, alpha: 1).cgColor,
                UIColor(red: 0.02, green: 0.02, blue: 0.06, alpha: 1).cgColor
            ],
            start: CGPoint(x: 0, y: 0),
            end: CGPoint(x: w, y: h)
        )

        // Subtle grid lines
        ctx.saveGState()
        ctx.setStrokeColor(UIColor(red: 0.0, green: 0.9, blue: 1.0, alpha: 0.06).cgColor)
        ctx.setLineWidth(1)
        let step = 48 * s
        var gx: CGFloat = step
        while gx < w { ctx.move(to: CGPoint(x: gx, y: 0)); ctx.addLine(to: CGPoint(x: gx, y: h)); gx += step }
        var gy: CGFloat = step
        while gy < h { ctx.move(to: CGPoint(x: 0, y: gy)); ctx.addLine(to: CGPoint(x: w, y: gy)); gy += step }
        ctx.strokePath()
        ctx.restoreGState()

        // Top bar: Time + GPS badge + BMS status
        drawTopStatusBar(size: size, scale: s, t: t, now: now, accent: UIColor(red: 0.0, green: 0.92, blue: 1.0, alpha: 1))

        // Center neon speed arc
        let center = CGPoint(x: w * 0.5, y: h * 0.45)
        let radius = min(w * 0.25, h * 0.34)
        let startAngle = CGFloat.pi * 0.78
        let endAngle = CGFloat.pi * 2.22
        let ratio = CGFloat(max(0, min(1, t.speedKmh / maxScale)))

        // Background track arc
        drawArc(in: ctx, center: center, radius: radius, start: startAngle, end: endAngle,
                lineWidth: 22 * s, color: UIColor(white: 1, alpha: 0.10))

        // Glowing active arc
        if ratio > 0.005 {
            let activeEnd = startAngle + (endAngle - startAngle) * ratio
            let activeColor = ratio > 0.78
                ? UIColor(red: 1.0, green: 0.18, blue: 0.55, alpha: 1)
                : UIColor(red: 0.0, green: 0.92, blue: 1.0, alpha: 1)
            drawArc(in: ctx, center: center, radius: radius, start: startAngle, end: activeEnd,
                    lineWidth: 28 * s, color: activeColor.withAlphaComponent(0.22))
            drawArc(in: ctx, center: center, radius: radius, start: startAngle, end: activeEnd,
                    lineWidth: 16 * s, color: activeColor)
        }

        // Giant speed digits
        let speedInt = Int(t.speedKmh.rounded())
        drawCenteredText(
            "\(speedInt)",
            at: CGPoint(x: center.x, y: center.y - 12 * s),
            font: .monospacedDigitSystemFont(ofSize: 152 * s, weight: .black),
            color: .white
        )
        drawCenteredText(
            "KM/H",
            at: CGPoint(x: center.x, y: center.y + 72 * s),
            font: .systemFont(ofSize: 22 * s, weight: .bold),
            color: UIColor(red: 0.0, green: 0.92, blue: 1.0, alpha: 0.9)
        )

        // Left side card: Trip & Peak Speed
        let sideW = w * 0.20
        let sideH = 156 * s
        let leftRect = CGRect(x: 34 * s, y: center.y - sideH * 0.5, width: sideW, height: sideH)
        drawGlassCard(in: ctx, rect: leftRect, radius: 18 * s, borderColor: UIColor(red: 0, green: 0.9, blue: 1, alpha: 0.35))
        drawLabelValue(in: leftRect.insetBy(dx: 16 * s, dy: 16 * s), scale: s,
                       topTitle: "本次里程", topValue: String(format: "%.1f km", t.tripKm),
                       bottomTitle: "极速峰值", bottomValue: String(format: "%.0f km/h", t.maxSpeedKmh),
                       accent: UIColor(red: 0, green: 0.92, blue: 1, alpha: 1))

        // Right side card: G-Force & Duration
        let rightRect = CGRect(x: w - sideW - 34 * s, y: center.y - sideH * 0.5, width: sideW, height: sideH)
        drawGlassCard(in: ctx, rect: rightRect, radius: 18 * s, borderColor: UIColor(red: 1.0, green: 0.25, blue: 0.65, alpha: 0.35))
        drawLabelValue(in: rightRect.insetBy(dx: 16 * s, dy: 16 * s), scale: s,
                       topTitle: "纵向 G 值", topValue: String(format: "%+.2f G", t.longitudinalG),
                       bottomTitle: "骑行时长", bottomValue: formatDuration(t.tripSeconds),
                       accent: UIColor(red: 1.0, green: 0.35, blue: 0.72, alpha: 1))

        // Bottom BMS telemetry strip (4 cards)
        drawBottomBMSStrip(in: ctx, size: size, scale: s, t: t, accent: UIColor(red: 0.0, green: 0.92, blue: 1.0, alpha: 1))
    }

    // MARK: Theme 2 — 极简赛道 (Track GT)

    private static func drawTrackGT(in ctx: CGContext, size: CGSize, t: CustomDashboardTelemetry, maxScale: Double, now: Date) {
        let w = size.width, h = size.height
        let s = min(w / 1280.0, h / 672.0)

        ctx.setFillColor(UIColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1).cgColor)
        ctx.fill(CGRect(origin: .zero, size: size))

        drawTopStatusBar(size: size, scale: s, t: t, now: now, accent: UIColor(red: 1.0, green: 0.32, blue: 0.14, alpha: 1))

        // Segmented motorsport speed bar across top
        let barMargin = 40 * s
        let barY = 78 * s
        let barW = w - barMargin * 2
        let barH = 44 * s
        let segments = 32
        let gap = 6 * s
        let segW = (barW - gap * CGFloat(segments - 1)) / CGFloat(segments)
        let ratio = max(0, min(1, t.speedKmh / maxScale))
        let litCount = Int((Double(segments) * ratio).rounded())

        for i in 0..<segments {
            let x = barMargin + CGFloat(i) * (segW + gap)
            let segRect = CGRect(x: x, y: barY, width: segW, height: barH)
            let color: UIColor
            if i < litCount {
                let frac = Double(i) / Double(segments)
                if frac < 0.55 {
                    color = UIColor(red: 0.15, green: 0.88, blue: 0.45, alpha: 1)
                } else if frac < 0.80 {
                    color = UIColor(red: 1.0, green: 0.78, blue: 0.08, alpha: 1)
                } else {
                    color = UIColor(red: 1.0, green: 0.22, blue: 0.18, alpha: 1)
                }
            } else {
                color = UIColor(white: 1, alpha: 0.10)
            }
            ctx.setFillColor(color.cgColor)
            UIBezierPath(roundedRect: segRect, cornerRadius: 5 * s).fill()
        }

        // Giant center speed
        let centerY = h * 0.48
        drawCenteredText(
            "\(Int(t.speedKmh.rounded()))",
            at: CGPoint(x: w * 0.5, y: centerY - 22 * s),
            font: .monospacedDigitSystemFont(ofSize: 210 * s, weight: .heavy),
            color: .white
        )
        drawCenteredText(
            String(format: "KM/H   ·   MAX %.0f   ·   TRIP %.1f km", t.maxSpeedKmh, t.tripKm),
            at: CGPoint(x: w * 0.5, y: centerY + 102 * s),
            font: .monospacedDigitSystemFont(ofSize: 22 * s, weight: .semibold),
            color: UIColor(white: 0.72, alpha: 1)
        )

        drawBottomBMSStrip(in: ctx, size: size, scale: s, t: t, accent: UIColor(red: 1.0, green: 0.36, blue: 0.16, alpha: 1))
    }

    // MARK: Theme 3 — 机械指针 (Classic Analog)

    private static func drawClassicAnalog(in ctx: CGContext, size: CGSize, t: CustomDashboardTelemetry, maxScale: Double, now: Date) {
        let w = size.width, h = size.height
        let s = min(w / 1280.0, h / 672.0)

        drawLinearGradient(
            in: ctx,
            rect: CGRect(origin: .zero, size: size),
            colors: [
                UIColor(red: 0.06, green: 0.07, blue: 0.09, alpha: 1).cgColor,
                UIColor(red: 0.02, green: 0.02, blue: 0.03, alpha: 1).cgColor
            ],
            start: CGPoint(x: 0, y: 0),
            end: CGPoint(x: 0, y: h)
        )

        drawTopStatusBar(size: size, scale: s, t: t, now: now, accent: UIColor(red: 0.96, green: 0.26, blue: 0.22, alpha: 1))

        // Left dial: Speedometer with needle
        let leftCenter = CGPoint(x: w * 0.30, y: h * 0.53)
        let dialR = min(w * 0.22, h * 0.37)
        drawDialFrame(in: ctx, center: leftCenter, radius: dialR, scale: s)

        let startA = CGFloat.pi * 0.75
        let sweepA = CGFloat.pi * 1.50
        let majorTicks = 6
        for i in 0...majorTicks {
            let frac = CGFloat(i) / CGFloat(majorTicks)
            let angle = startA + sweepA * frac
            let p1 = CGPoint(x: leftCenter.x + cos(angle) * (dialR - 14 * s), y: leftCenter.y + sin(angle) * (dialR - 14 * s))
            let p2 = CGPoint(x: leftCenter.x + cos(angle) * (dialR - 34 * s), y: leftCenter.y + sin(angle) * (dialR - 34 * s))
            ctx.setStrokeColor(UIColor(white: 0.9, alpha: 0.85).cgColor)
            ctx.setLineWidth(4 * s)
            ctx.move(to: p1); ctx.addLine(to: p2); ctx.strokePath()

            let labelR = dialR - 58 * s
            let val = Int((maxScale * Double(frac)).rounded())
            drawCenteredText(
                "\(val)",
                at: CGPoint(x: leftCenter.x + cos(angle) * labelR, y: leftCenter.y + sin(angle) * labelR),
                font: .monospacedDigitSystemFont(ofSize: 20 * s, weight: .bold),
                color: UIColor(white: 0.82, alpha: 1)
            )
        }

        // Needle
        let speedFrac = CGFloat(max(0, min(1, t.speedKmh / maxScale)))
        let needleAngle = startA + sweepA * speedFrac
        ctx.saveGState()
        ctx.setStrokeColor(UIColor(red: 1.0, green: 0.22, blue: 0.18, alpha: 1).cgColor)
        ctx.setLineWidth(6 * s)
        ctx.setLineCap(.round)
        ctx.move(to: leftCenter)
        ctx.addLine(to: CGPoint(x: leftCenter.x + cos(needleAngle) * (dialR - 32 * s),
                                y: leftCenter.y + sin(needleAngle) * (dialR - 32 * s)))
        ctx.strokePath()
        ctx.setFillColor(UIColor(white: 0.9, alpha: 1).cgColor)
        ctx.fillEllipse(in: CGRect(x: leftCenter.x - 12 * s, y: leftCenter.y - 12 * s, width: 24 * s, height: 24 * s))
        ctx.restoreGState()

        drawCenteredText(
            "\(Int(t.speedKmh.rounded())) km/h",
            at: CGPoint(x: leftCenter.x, y: leftCenter.y + dialR * 0.50),
            font: .monospacedDigitSystemFont(ofSize: 32 * s, weight: .bold),
            color: .white
        )

        // Right dial: BMS SOC & Power gauge
        let rightCenter = CGPoint(x: w * 0.70, y: h * 0.53)
        drawDialFrame(in: ctx, center: rightCenter, radius: dialR, scale: s)

        let socRatio = CGFloat(max(0, min(100, t.soc ?? 0))) / 100.0
        drawArc(in: ctx, center: rightCenter, radius: dialR - 22 * s, start: startA, end: startA + sweepA,
                lineWidth: 16 * s, color: UIColor(white: 1, alpha: 0.10))
        if socRatio > 0.01 {
            let socColor: UIColor = socRatio > 0.35
                ? UIColor(red: 0.18, green: 0.88, blue: 0.48, alpha: 1)
                : UIColor(red: 1.0, green: 0.55, blue: 0.12, alpha: 1)
            drawArc(in: ctx, center: rightCenter, radius: dialR - 22 * s, start: startA, end: startA + sweepA * socRatio,
                    lineWidth: 16 * s, color: socColor)
        }
        drawCenteredText(
            t.soc.map { "\($0)%" } ?? "--%",
            at: CGPoint(x: rightCenter.x, y: rightCenter.y - 26 * s),
            font: .monospacedDigitSystemFont(ofSize: 64 * s, weight: .black),
            color: .white
        )
        let voltText = t.voltage.map { String(format: "%.1fV", $0) } ?? "--V"
        let powText = t.powerW.map { "\($0)W" } ?? "--W"
        drawCenteredText(
            "\(voltText)  ·  \(powText)",
            at: CGPoint(x: rightCenter.x, y: rightCenter.y + 42 * s),
            font: .monospacedDigitSystemFont(ofSize: 24 * s, weight: .semibold),
            color: UIColor(white: 0.78, alpha: 1)
        )
        drawCenteredText(
            t.bmsConnected ? "BMS 实时联动" : "未连接 BMS",
            at: CGPoint(x: rightCenter.x, y: rightCenter.y + dialR * 0.50),
            font: .systemFont(ofSize: 20 * s, weight: .medium),
            color: t.bmsConnected ? UIColor(red: 0.25, green: 0.92, blue: 0.52, alpha: 1) : UIColor(white: 0.5, alpha: 1)
        )
    }

    // MARK: Theme 4 — 壁纸仪表 (Wallpaper HUD)

    private static func drawWallpaperHUD(
        in ctx: CGContext,
        size: CGSize,
        t: CustomDashboardTelemetry,
        maxScale: Double,
        wallpaper: CGImage?,
        now: Date
    ) {
        let w = size.width, h = size.height
        let s = min(w / 1280.0, h / 672.0)

        if let wallpaper {
            // Aspect-fill draw
            let imgW = CGFloat(wallpaper.width), imgH = CGFloat(wallpaper.height)
            let fillScale = max(w / imgW, h / imgH)
            let drawW = imgW * fillScale, drawH = imgH * fillScale
            let drawRect = CGRect(x: (w - drawW) * 0.5, y: (h - drawH) * 0.5, width: drawW, height: drawH)
            ctx.saveGState()
            ctx.translateBy(x: 0, y: h)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(wallpaper, in: drawRect)
            ctx.restoreGState()
        } else {
            drawLinearGradient(
                in: ctx,
                rect: CGRect(origin: .zero, size: size),
                colors: [
                    UIColor(red: 0.08, green: 0.16, blue: 0.30, alpha: 1).cgColor,
                    UIColor(red: 0.18, green: 0.10, blue: 0.26, alpha: 1).cgColor,
                    UIColor(red: 0.04, green: 0.06, blue: 0.12, alpha: 1).cgColor
                ],
                start: CGPoint(x: 0, y: 0),
                end: CGPoint(x: w, y: h)
            )
        }

        // Top & bottom readability scrim
        drawLinearGradient(
            in: ctx,
            rect: CGRect(origin: .zero, size: size),
            colors: [
                UIColor(white: 0, alpha: 0.45).cgColor,
                UIColor(white: 0, alpha: 0.18).cgColor,
                UIColor(white: 0, alpha: 0.72).cgColor
            ],
            start: CGPoint(x: 0, y: 0),
            end: CGPoint(x: 0, y: h)
        )

        drawTopStatusBar(size: size, scale: s, t: t, now: now, accent: .white)

        // Floating HUD speed card on left-center
        let speedCard = CGRect(x: 42 * s, y: h * 0.22, width: 390 * s, height: 240 * s)
        drawGlassCard(in: ctx, rect: speedCard, radius: 26 * s, borderColor: UIColor(white: 1, alpha: 0.28))
        drawCenteredText(
            "\(Int(t.speedKmh.rounded()))",
            at: CGPoint(x: speedCard.midX, y: speedCard.midY - 22 * s),
            font: .monospacedDigitSystemFont(ofSize: 132 * s, weight: .black),
            color: .white
        )
        drawCenteredText(
            String(format: "KM/H  ·  %.1f km", t.tripKm),
            at: CGPoint(x: speedCard.midX, y: speedCard.maxY - 38 * s),
            font: .monospacedDigitSystemFont(ofSize: 22 * s, weight: .semibold),
            color: UIColor(white: 0.88, alpha: 1)
        )

        drawBottomBMSStrip(in: ctx, size: size, scale: s, t: t, accent: UIColor(red: 0.25, green: 0.86, blue: 1.0, alpha: 1))
    }

    // MARK: - Shared Drawing Primitives

    private static func drawTopStatusBar(size: CGSize, scale s: CGFloat, t: CustomDashboardTelemetry, now: Date, accent: UIColor) {
        let timeStr = timeFormatter.string(from: now)
        drawLeftText(
            timeStr,
            at: CGPoint(x: 36 * s, y: 20 * s),
            font: .monospacedDigitSystemFont(ofSize: 28 * s, weight: .bold),
            color: .white
        )
        let gpsLabel = t.gpsActive ? "● GPS 已定位" : "○ GPS 搜星中"
        let bmsLabel = t.bmsConnected ? "● BMS 在线" : "○ BMS 未连"
        drawRightText(
            "\(gpsLabel)    \(bmsLabel)",
            rightX: size.width - 36 * s,
            y: 24 * s,
            font: .systemFont(ofSize: 20 * s, weight: .semibold),
            color: accent.withAlphaComponent(0.92)
        )
    }

    private static func drawBottomBMSStrip(in ctx: CGContext, size: CGSize, scale s: CGFloat, t: CustomDashboardTelemetry, accent: UIColor) {
        let margin = 34 * s
        let stripH = 112 * s
        let y = size.height - stripH - 24 * s
        let gap = 16 * s
        let cardW = (size.width - margin * 2 - gap * 3) / 4.0

        let items: [(String, String, UIColor)] = [
            ("剩余电量", t.soc.map { "\($0)%" } ?? "--%",
             (t.soc ?? 100) <= 20 ? UIColor(red: 1, green: 0.28, blue: 0.22, alpha: 1) : UIColor(red: 0.22, green: 0.92, blue: 0.52, alpha: 1)),
            ("电池电压", t.voltage.map { String(format: "%.1f V", $0) } ?? "-- V", accent),
            ("实时功率", t.powerW.map { "\($0) W" } ?? "-- W", UIColor(red: 1.0, green: 0.72, blue: 0.16, alpha: 1)),
            ("电流 / 温度",
             t.current != nil
                ? String(format: "%.1fA · %.0f℃", abs(t.current ?? 0), t.temperatureC ?? 0)
                : "-- A",
             UIColor(white: 0.92, alpha: 1))
        ]

        for (idx, item) in items.enumerated() {
            let rect = CGRect(x: margin + CGFloat(idx) * (cardW + gap), y: y, width: cardW, height: stripH)
            drawGlassCard(in: ctx, rect: rect, radius: 18 * s, borderColor: item.2.withAlphaComponent(0.30))
            drawCenteredText(
                item.0,
                at: CGPoint(x: rect.midX, y: rect.minY + 28 * s),
                font: .systemFont(ofSize: 18 * s, weight: .semibold),
                color: UIColor(white: 0.70, alpha: 1)
            )
            drawCenteredText(
                item.1,
                at: CGPoint(x: rect.midX, y: rect.minY + 72 * s),
                font: .monospacedDigitSystemFont(ofSize: 32 * s, weight: .bold),
                color: item.2
            )
        }
    }

    private static func drawDialFrame(in ctx: CGContext, center: CGPoint, radius: CGFloat, scale s: CGFloat) {
        let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        ctx.setFillColor(UIColor(white: 0.08, alpha: 0.92).cgColor)
        ctx.fillEllipse(in: rect)
        ctx.setStrokeColor(UIColor(white: 1, alpha: 0.22).cgColor)
        ctx.setLineWidth(4 * s)
        ctx.strokeEllipse(in: rect)
    }

    private static func drawGlassCard(in ctx: CGContext, rect: CGRect, radius: CGFloat, borderColor: UIColor) {
        let path = UIBezierPath(roundedRect: rect, cornerRadius: radius)
        ctx.setFillColor(UIColor(white: 0.08, alpha: 0.72).cgColor)
        path.fill()
        ctx.setStrokeColor(borderColor.cgColor)
        path.lineWidth = 1.5
        path.stroke()
    }

    private static func drawLabelValue(
        in rect: CGRect,
        scale s: CGFloat,
        topTitle: String,
        topValue: String,
        bottomTitle: String,
        bottomValue: String,
        accent: UIColor
    ) {
        drawLeftText(topTitle, at: CGPoint(x: rect.minX, y: rect.minY), font: .systemFont(ofSize: 16 * s, weight: .medium), color: UIColor(white: 0.68, alpha: 1))
        drawLeftText(topValue, at: CGPoint(x: rect.minX, y: rect.minY + 24 * s), font: .monospacedDigitSystemFont(ofSize: 28 * s, weight: .bold), color: accent)
        drawLeftText(bottomTitle, at: CGPoint(x: rect.minX, y: rect.midY + 6 * s), font: .systemFont(ofSize: 16 * s, weight: .medium), color: UIColor(white: 0.68, alpha: 1))
        drawLeftText(bottomValue, at: CGPoint(x: rect.minX, y: rect.midY + 30 * s), font: .monospacedDigitSystemFont(ofSize: 26 * s, weight: .bold), color: .white)
    }

    private static func drawArc(in ctx: CGContext, center: CGPoint, radius: CGFloat, start: CGFloat, end: CGFloat, lineWidth: CGFloat, color: UIColor) {
        ctx.saveGState()
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(lineWidth)
        ctx.setLineCap(.round)
        ctx.addArc(center: center, radius: radius, startAngle: start, endAngle: end, clockwise: false)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private static func drawLinearGradient(in ctx: CGContext, rect: CGRect, colors: [CGColor], start: CGPoint, end: CGPoint) {
        guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: nil) else { return }
        ctx.saveGState()
        ctx.clip(to: rect)
        ctx.drawLinearGradient(gradient, start: start, end: end, options: [])
        ctx.restoreGState()
    }

    private static func drawCenteredText(_ text: String, at center: CGPoint, font: UIFont, color: UIColor) {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let ns = text as NSString
        let sz = ns.size(withAttributes: attrs)
        ns.draw(at: CGPoint(x: center.x - sz.width * 0.5, y: center.y - sz.height * 0.5), withAttributes: attrs)
    }

    private static func drawLeftText(_ text: String, at origin: CGPoint, font: UIFont, color: UIColor) {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        (text as NSString).draw(at: origin, withAttributes: attrs)
    }

    private static func drawRightText(_ text: String, rightX: CGFloat, y: CGFloat, font: UIFont, color: UIColor) {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let ns = text as NSString
        let sz = ns.size(withAttributes: attrs)
        ns.draw(at: CGPoint(x: rightX - sz.width, y: y), withAttributes: attrs)
    }

    private static func formatDuration(_ sec: TimeInterval) -> String {
        let total = max(0, Int(sec))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%02d:%02d", m, s)
    }
}
