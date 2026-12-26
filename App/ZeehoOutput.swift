import CoreImage
import Darwin
import Foundation
import VideoToolbox

/// Keeps encoding and the instrument's TCP frame requests off the CarPlay receive queue.
final class ZeehoOutput {
    private let queue = DispatchQueue(label: "CarWithin.zeeho", qos: .userInitiated)
    private var session: Session?
    private var bmsImage: CGImage?
    private var bmsConfiguration = ANTBMSCardConfiguration()

    func setBMSOverlay(_ image: CGImage?, configuration: ANTBMSCardConfiguration) {
        bmsImage = image; bmsConfiguration = configuration
        let current = session
        queue.async { current?.setBMSOverlay(image, configuration: configuration) }
    }

    func discardRenderCaches() {
        guard let session else { return }
        queue.async { [weak session] in session?.discardRenderCaches() }
    }

    deinit { stop() }

    func start(localAddress: String, targetAddress: String, profile: TailingDisplayProfile,
               frameRate: ZeehoFrameRate = .fps25, qianjiang: Bool = false,
               bitrateOverride: Int? = nil, encodeProfile: ZeehoEncodeProfile = .baseline,
               videoMode: ZeehoVideoMode = .transcode, sourceSize: InstrumentFrameSize? = nil,
               phone: TailingPhoneInfo, onState: @escaping (String) -> Void,
               onLog: @escaping (String) -> Void, onInput: ((ZeehoInputEvent) -> Void)? = nil,
               requestKeyframe: @escaping () -> Void,
               onConnectionChanged: @escaping (Bool) -> Void = { _ in }) {
        stop()
        // 自动档按像素数放大码率（2048×968 是旧款 1024×480 的 4 倍，再留余量给文字边缘），
        // 手动档直接采用用户选的 Mbit/s；上限 24 Mbit/s 是为了压住帧率抖动。
        let automatic = min(24_000_000, Int((Double(frameRate.bitrate) * profile.bitrateScale).rounded()))
        let bitrate = bitrateOverride ?? automatic
        let level: CFString = encodeProfile == .main
            ? kVTProfileLevel_H264_Main_AutoLevel
            : kVTProfileLevel_H264_Baseline_AutoLevel
        let next = Session(queue: queue, localAddress: localAddress, targetAddress: targetAddress,
                           profile: profile, frameRate: frameRate, qianjiang: qianjiang, videoMode: videoMode,
                           sourceSize: sourceSize ?? profile.preferredSize, bitrate: bitrate,
                           prioritizeQuality: profile.prioritizesEncodingQuality,
                           profileLevel: level, encodeProfileName: encodeProfile.title, phone: phone,
                           onState: onState, onLog: onLog, onInput: onInput,
                           requestKeyframe: requestKeyframe)
        session = next
        let overlay = bmsImage, configuration = bmsConfiguration
        queue.async {
            next.setBMSOverlay(overlay, configuration: configuration)
            next.start(onConnectionChanged: onConnectionChanged)
        }
    }

    func append(_ data: Data, codec: VideoCodec, keyframe: Bool) {
        guard codec == .h264 else { return }
        session?.append(data, keyframe: keyframe)
    }

    func stop() {
        guard let previous = session else { return }
        session = nil
        previous.cancel()
        queue.async { previous.close() }
    }

    private final class Session: @unchecked Sendable {
        let queue: DispatchQueue
        let onState: (String) -> Void
        let onLog: (String) -> Void
        let requestKeyframe: () -> Void
        private let lock = NSLock()
        private var cancelled = false
        private var acceptingFrames = true
        private var queued = 0
        private var skipping = false
        private var decoded: CVPixelBuffer?
        private var decodeError: Error?
        private var encoded: Result<H264EncodedFrame, Error>?

        private let localAddress: String
        private let targetAddress: String
        private let profile: TailingDisplayProfile
        private let qianjiang: Bool
        private let phone: TailingPhoneInfo
        private let onInput: ((ZeehoInputEvent) -> Void)?
        private var connection: TailingConnection
        private let frameRate: ZeehoFrameRate
        private let sourceSize: InstrumentFrameSize
        private let bitrate: Int
        private let prioritizeQuality: Bool
        private let profileLevel: CFString
        private let encodeProfileName: String
        private var usesRelay: Bool
        private var isRelaying: Bool { lock.withLock { usesRelay } }
        private let relayCondition = NSCondition()
        private var relayBuffer = ZeehoRelayBuffer()
        private var relayParameters = VideoParameterSets(codec: .h264)
        private var relayValidated = false
        private var relayError: Error?
        private var relayInputFrames = 0
        private var relayKeyframeRequestedAt = -Double.infinity
        private var relayPullTime = 0.0
        private var relayWriteTime = 0.0
        private var decoder: TailingH264Decoder?
        private var encoder: H264Encoder?
        private var parameters = VideoParameterSets(codec: .h264)
        private var waitingForIDR = true
        private var latest: CVPixelBuffer?
        private let canvas = InstrumentVideoCanvas()
        private var fresh = false
        private let origin = ProcessInfo.processInfo.systemUptime
        private var lastFrame = -Double.infinity
        private var lastKeyframe = -Double.infinity
        private var lastCodecFailure = -Double.infinity
        private var nextHeartbeat = 0.0
        private var counter: UInt32 = 0
        private var loggedSource = false
        private var lastReply: Double?
        private var sentPicture = false
        private var status = ""

        init(queue: DispatchQueue, localAddress: String, targetAddress: String, profile: TailingDisplayProfile,
             frameRate: ZeehoFrameRate, qianjiang: Bool,
             videoMode: ZeehoVideoMode, sourceSize: InstrumentFrameSize, bitrate: Int,
             prioritizeQuality: Bool, profileLevel: CFString, encodeProfileName: String,
             phone: TailingPhoneInfo, onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
             onInput: ((ZeehoInputEvent) -> Void)?, requestKeyframe: @escaping () -> Void) {
            self.queue = queue
            self.localAddress = localAddress
            self.targetAddress = targetAddress
            self.profile = profile
            self.qianjiang = qianjiang
            self.phone = phone
            self.onInput = onInput
            self.frameRate = frameRate
            self.sourceSize = sourceSize
            self.bitrate = bitrate
            self.prioritizeQuality = prioritizeQuality
            self.profileLevel = profileLevel
            self.encodeProfileName = encodeProfileName
            self.usesRelay = profile == .zeehoSEPlus && videoMode.effective(for: frameRate) == .relay
            self.connection = TailingConnection(localIP: localAddress, targetIP: targetAddress,
                profile: profile, phone: phone, qianjiang: qianjiang, onInput: onInput, log: onLog)
            self.onState = onState
            self.onLog = onLog
            self.requestKeyframe = requestKeyframe
        }

        func discardRenderCaches() {
            guard active else { return }
            canvas.discardRenderCaches()
        }

        // Output-queue only. Once compositing is needed, remain in transcode
        // until the next session to avoid switching codecs on a dependent P-frame.
        func setBMSOverlay(_ image: CGImage?, configuration: ANTBMSCardConfiguration) {
            canvas.setBMSOverlay(image, configuration: configuration)
            guard image != nil else { return }
            let switched = lock.withLock {
                guard usesRelay else { return false }
                usesRelay = false
                return true
            }
            if switched {
                relayCondition.lock(); relayCondition.broadcast(); relayCondition.unlock()
                onLog(CWL("BMS 电池卡片已启用，本次极核输出自动改用兼容转码"))
                requestKeyframe()
            }
        }

        func start(onConnectionChanged: @escaping (Bool) -> Void) {
            report(CWL("正在连接极核仪表…"))
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                var attempt = 0
                while active {
                    attempt += 1
                    let currentConnection: TailingConnection
                    if attempt == 1 {
                        currentConnection = lock.withLock { connection }
                    } else {
                        let reconnectLocalIP = Self.currentWiFiIPv4() ?? localAddress
                        let next = TailingConnection(localIP: reconnectLocalIP, targetIP: targetAddress,
                            profile: profile, phone: phone, qianjiang: qianjiang, onInput: onInput, log: onLog)
                        lock.withLock { connection = next }
                        currentConnection = next
                        queue.sync {
                            encoder?.invalidate(); encoder = nil
                            latest = nil
                            waitingForIDR = true
                            sentPicture = false
                            loggedSource = false
                        }
                        requestKeyframe()
                    }
                    do {
                        let size = try currentConnection.start()
                        guard active else { break }
                        onConnectionChanged(true)
                        report("仪表已连接 · \(size)，等待 CarPlay 画面…")
                        if isRelaying, sourceSize != size {
                            lock.withLock { usesRelay = false }
                            onLog("直传尺寸 \(sourceSize) 与仪表 \(size) 不同，本次改用兼容转码")
                            requestKeyframe()
                        }
                        if isRelaying {
                            onLog("极核使用 H.264 原码流直传，不执行手机端解码、缩放或编码；仪表兼容性需实测")
                            try runRelay(size: size, connection: currentConnection)
                        }
                        if active {
                            onLog("极核使用兼容转码，CarPlay 源画面 \(sourceSize)，仪表输出 \(size)")
                            var first = true
                            var nextFrame = ProcessInfo.processInfo.systemUptime
                            while active {
                                var shouldStop = false
                                try autoreleasepool {
                                    try currentConnection.checkHealth()
                                    let ready = queue.sync { latest != nil }
                                    if !ready { Thread.sleep(forTimeInterval: 0.05); return }
                                    let remaining = nextFrame - ProcessInfo.processInfo.systemUptime
                                    if remaining > 0 { Thread.sleep(forTimeInterval: min(remaining, 0.04)); return }
                                    try currentConnection.waitForH264Request()
                                    nextFrame = ProcessInfo.processInfo.systemUptime + 1.0 / Double(frameRate.rawValue)
                                    guard active else { shouldStop = true; return }
                                    let result = queue.sync { () -> H264EncodedFrame? in
                                        guard active, let image = latest else { return nil }
                                        return encode(image, size: size, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: first)
                                    }
                                    guard let result else {
                                        // Preserve the pending pull request until an encodable frame is available
                                        // (allow up to 3s for VideoToolbox recovery across iPhone lock/unlock transitions).
                                        var recovered: H264EncodedFrame?
                                        for retry in 0..<60 where active && recovered == nil {
                                            if retry == 10 || retry == 30 { requestKeyframe() }
                                            Thread.sleep(forTimeInterval: 0.05)
                                            recovered = queue.sync {
                                                guard let image = latest else { return nil }
                                                return encode(image, size: size, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: true)
                                            }
                                        }
                                        guard let recovered else { throw TailingError.timeout(CWL("等待 H.264 编码画面")) }
                                        try currentConnection.sendH264(recovered.data)
                                        first = false
                                        reportFrameSent(size: size)
                                        return
                                    }
                                    try currentConnection.sendH264(result.data)
                                    first = false
                                    reportFrameSent(size: size)
                                }
                                if shouldStop { break }
                            }
                        }
                    } catch {
                        if active {
                            onLog("极核连接中断（\(error.localizedDescription)），2 秒后自动重连…")
                            report("极核正在自动重连…")
                            // Notify on every retryable failure (not only transport errors) so the
                            // 3-minute expiry guard always tears down unreachable sessions cleanly.
                            onConnectionChanged(false)
                        }
                    }
                    if active && sentPicture { attempt = 1 }
                    currentConnection.close()
                    if !active { break }
                    let delayTicks = min(10 + max(0, attempt - 2) * 5, 25)
                    for _ in 0..<delayTicks where active {
                        Thread.sleep(forTimeInterval: 0.2)
                    }
                }
                lock.withLock { connection }.close()
                queue.async { [self] in close() }
            }
        }

        private var active: Bool { lock.withLock { !cancelled } }

        private static func isPrivateLANIPv4(_ ip: String) -> Bool {
            if ip.hasPrefix("172.20.10.") { return false }
            if ip.hasPrefix("192.168.") || ip.hasPrefix("10.") { return true }
            let parts = ip.split(separator: ".")
            guard parts.count == 4, parts[0] == "172", let second = Int(parts[1]) else { return false }
            return (16...31).contains(second)
        }

        private static func currentWiFiIPv4() -> String? {
            var ifaddr: UnsafeMutablePointer<ifaddrs>?
            guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
            defer { freeifaddrs(ifaddr) }
            var entries: [(interface: String, address: String)] = []
            var current: UnsafeMutablePointer<ifaddrs>? = first
            while let ptr = current {
                defer { current = ptr.pointee.ifa_next }
                let flags = Int32(ptr.pointee.ifa_flags)
                guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
                      let addr = ptr.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                      let namePtr = ptr.pointee.ifa_name else { continue }
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: host)
                    if !ip.hasPrefix("169.254.") && !ip.hasPrefix("0.") && !ip.hasPrefix("127.") {
                        entries.append((String(cString: namePtr), ip))
                    }
                }
            }
            if let en0 = entries.first(where: { $0.interface == "en0" }) { return en0.address }
            let otherEn = entries.filter { $0.interface.hasPrefix("en") }
            if let lanEn = otherEn.first(where: { $0.address.hasPrefix("192.168.") }) { return lanEn.address }
            if let privateEn = otherEn.first(where: { isPrivateLANIPv4($0.address) }) { return privateEn.address }
            let excluded = ["pdp_ip", "utun", "ipsec", "ppp", "tun", "tap", "lo", "awdl", "llw", "anpi"]
            return entries.first { entry in
                entry.address.hasPrefix("192.168.") && !excluded.contains(where: { entry.interface.hasPrefix($0) })
            }?.address
        }

        func cancel() {
            let current = lock.withLock { () -> TailingConnection in
                cancelled = true
                return connection
            }
            relayCondition.lock(); relayCondition.broadcast(); relayCondition.unlock()
            current.close()
        }

        func append(_ data: Data, keyframe: Bool) {
            if isRelaying {
                guard lock.withLock({ !cancelled && acceptingFrames }) else { return }
                appendRelay(data)
                return
            }
            let (accepted, needsKeyframe) = lock.withLock {
                guard !cancelled, acceptingFrames else { return (false, false) }
                if queued >= 6 {
                    let request = !skipping
                    skipping = true
                    return (false, request)
                }
                guard !skipping || keyframe else { return (false, false) }
                skipping = false
                queued += 1
                return (true, false)
            }
            if needsKeyframe { requestKeyframe() }
            guard accepted else { return }
            queue.async { [self] in
                defer { lock.withLock { queued -= 1 } }
                guard lock.withLock({ !cancelled && acceptingFrames }) else { return }
                decode(data, keyframe: keyframe)
            }
        }

        private func appendRelay(_ data: Data) {
            var needsKeyframe = false
            relayCondition.lock()
            defer {
                relayCondition.signal(); relayCondition.unlock()
                if needsKeyframe { requestRelayKeyframe() }
            }
            do {
                var picture: [Data] = []
                for unit in try AnnexB.units(in: data) {
                    if VideoCodec.h264.parameterSet(unit) != nil {
                        if relayParameters.absorb(unit) {
                            relayBuffer.reset(); relayValidated = false
                        }
                    } else { picture.append(unit) }
                }
                guard relayParameters.isComplete else { needsKeyframe = true; return }
                if !relayValidated {
                    let units = relayParameters.ordered.map { $0 as NSData }
                    let pointers = units.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
                    var description: CMVideoFormatDescription?
                    let status = CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault,
                        parameterSetCount: pointers.count, parameterSetPointers: pointers,
                        parameterSetSizes: units.map(\.length), nalUnitHeaderLength: 4, formatDescriptionOut: &description)
                    guard status == noErr, let description else { throw ConfigurationError("H.264 直传参数无效（\(status)），请改用兼容转码") }
                    let dimensions = CMVideoFormatDescriptionGetPresentationDimensions(description,
                        usePixelAspectRatio: false, useCleanAperture: true)
                    let actual = InstrumentFrameSize(width: Int(dimensions.width.rounded()), height: Int(dimensions.height.rounded()))
                    guard actual == sourceSize else { throw ConfigurationError("H.264 源尺寸 \(actual) 与直传尺寸 \(sourceSize) 不同，请改用兼容转码") }
                    relayValidated = true
                    onLog("极核直传源规格：\(try relayParameters.codecString()) · \(actual)")
                }
                guard picture.contains(where: { [1, 5].contains(Int(VideoCodec.h264.nalType($0) ?? 0)) }) else { return }
                relayInputFrames += 1
                let keyframe = picture.contains { VideoCodec.h264.isRandomAccess($0) }
                var frame = Data()
                for unit in (keyframe ? relayParameters.ordered : []) + picture {
                    frame.append(contentsOf: [0, 0, 0, 1]); frame.append(unit)
                }
                needsKeyframe = relayBuffer.append(frame, keyframe: keyframe)
            } catch {
                relayError = error
            }
        }

        private func requestRelayKeyframe() {
            let now = ProcessInfo.processInfo.systemUptime
            relayCondition.lock()
            let needed = now - relayKeyframeRequestedAt >= 1
            if needed { relayKeyframeRequestedAt = now }
            relayCondition.unlock()
            if needed, active { requestKeyframe() }
        }

        private func nextRelayFrame() throws -> Data? {
            relayCondition.lock(); defer { relayCondition.unlock() }
            if let error = relayError { throw error }
            if let frame = relayBuffer.pop() { return frame }
            _ = relayCondition.wait(until: Date(timeIntervalSinceNow: 0.5))
            if let error = relayError { throw error }
            return relayBuffer.pop()
        }

        private func runRelay(size: InstrumentFrameSize, connection currentConnection: TailingConnection) throws {
            var lastPicture = ProcessInfo.processInfo.systemUptime
            while active && isRelaying {
                try currentConnection.checkHealth()
                guard let frame = try nextRelayFrame() else {
                    guard active, isRelaying else { break }
                    requestRelayKeyframe()
                    if ProcessInfo.processInfo.systemUptime - lastPicture >= 25 {
                        throw ConfigurationError("H.264 直传连续 25 秒未收到完整源画面，请查看锁屏前后日志或改用兼容转码")
                    }
                    continue
                }
                guard active else { break }
                let pullStarted = ProcessInfo.processInfo.systemUptime
                try currentConnection.waitForH264Request()
                let writeStarted = ProcessInfo.processInfo.systemUptime
                try currentConnection.sendH264(frame)
                let now = ProcessInfo.processInfo.systemUptime
                relayPullTime += writeStarted - pullStarted
                relayWriteTime += now - writeStarted
                lastPicture = now
                reportFrameSent(size: size)
            }
        }

        private func decode(_ data: Data, keyframe: Bool) {
            autoreleasepool {
                do {
                    var picture: [Data] = []
                    for unit in try AnnexB.units(in: data) {
                        if VideoCodec.h264.parameterSet(unit) != nil {
                            if parameters.absorb(unit) { waitingForIDR = true }
                        } else { picture.append(unit) }
                    }
                    if waitingForIDR {
                        // Throttle rebuilds while VideoToolbox is unavailable during a lock transition.
                        guard parameters.isComplete, keyframe, !picture.isEmpty else { return }
                        guard ProcessInfo.processInfo.systemUptime - lastCodecFailure >= 0.5 else {
                            requestKeyframe()
                            return
                        }
                        decoder?.invalidate()
                        decoder = try TailingH264Decoder(configuration: parameters.decoderConfigurationRecord(),
                            output: { [weak self] image in
                                guard let self else { return }
                                self.lock.withLock { self.decoded = image }
                            }, failure: { [weak self] error in
                                guard let self else { return }
                                self.lock.withLock { self.decodeError = error }
                            })
                        waitingForIDR = false
                    }
                    guard let decoder, !picture.isEmpty else { return }
                    try decoder.decode(AnnexB.lengthPrefixed(picture),
                        presentationTimeMicroseconds: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000), isKeyframe: keyframe)
                    decoder.waitForFrames()
                    let (image, error) = lock.withLock {
                        defer { decoded = nil; decodeError = nil }
                        return (decoded, decodeError)
                    }
                    if let error { throw error }
                    if let image { latest = image; fresh = true }
                } catch {
                    decoder?.invalidate()
                    decoder = nil
                    lock.withLock { decoded = nil; decodeError = nil }
                    waitingForIDR = true
                    logCodecFailure(CWL("解码"), error)
                    requestKeyframe()
                }
            }
        }

        private func encode(_ image: CVPixelBuffer, size: InstrumentFrameSize, at now: Double, forceKeyframe: Bool) -> H264EncodedFrame? {
            autoreleasepool {
                do {
                    if !loggedSource {
                        loggedSource = true
                        let source = InstrumentFrameSize(width: CVPixelBufferGetWidth(image),
                                                         height: CVPixelBufferGetHeight(image))
                        onLog("极核源画面 \(source) → 输出 \(size)\(source == size ? "（一比一）" : "（\(source) 已缩放）")")
                    }
                    if encoder == nil {
                        guard now - lastCodecFailure >= 0.5 else { return nil }
                        encoder = try H264Encoder(width: size.width, height: size.height,
                                                  fps: frameRate.rawValue, bitrate: bitrate,
                                                  prioritizeQuality: prioritizeQuality,
                                                  profileLevel: profileLevel) { [weak self] result in
                            guard let self else { return }
                            self.lock.withLock { self.encoded = result }
                        }
                        lastKeyframe = -.infinity
                    }
                    guard let encoder else { return nil }
                    try encoder.encode(try fittedImage(image, to: size), presentationTime: CMTime(seconds: now, preferredTimescale: 1_000_000),
                                       forceKeyframe: forceKeyframe || lastKeyframe == -.infinity)
                    encoder.complete()
                    let result = lock.withLock {
                        defer { encoded = nil }
                        return encoded
                    }
                    let frame = try result?.get()
                    if frame?.isKeyframe == true { lastKeyframe = now }
                    return frame
                } catch H264EncoderError.frameDropped {
                    return nil
                } catch {
                    encoder?.invalidate()
                    encoder = nil
                    lastKeyframe = -.infinity
                    lock.withLock { encoded = nil }
                    logCodecFailure(CWL("编码"), error)
                    return nil
                }
            }
        }

        private func fittedImage(_ image: CVPixelBuffer, to size: InstrumentFrameSize) throws -> CVPixelBuffer {
            try canvas.fittedImage(image, width: size.width, height: size.height)
        }

        private func reportFrameSent(size: InstrumentFrameSize) {
            let now = ProcessInfo.processInfo.systemUptime
            if !sentPicture {
                sentPicture = true
                if isRelaying {
                    onLog("极核首帧已发送 · \(size) · H.264 直传 · 源目标 \(frameRate.rawValue) FPS · 码率由 CarPlay 决定")
                } else {
                    let actual = String(format: "%.1f", Double(bitrate) / 1_000_000)
                    onLog("极核首帧已发送 · \(size) · 兼容转码 · 目标 \(frameRate.rawValue) FPS · 码率 \(actual) Mbit/s")
                }
            }
            if let started = lastReply {
                counter &+= 1
                let duration = now - started
                if duration >= 15 {
                    let rate = Double(counter) / duration
                    onLog(String(format: "极核实际发送 %.1f FPS，目标 %d FPS（%.1f 秒 / %u 帧）",
                                 rate, frameRate.rawValue, duration, counter))
                    if isRelaying {
                        relayCondition.lock()
                        let inputs = relayInputFrames
                        let discarded = relayBuffer.discardedGroups
                        relayInputFrames = 0
                        relayCondition.unlock()
                        onLog(String(format: "极核直传输入 %.1f FPS，拉帧等待 %.1f ms/帧，写入 %.1f ms/帧，累计丢弃积压帧组 %d",
                            Double(inputs) / duration, relayPullTime * 1000 / Double(counter), relayWriteTime * 1000 / Double(counter), discarded))
                        relayPullTime = 0; relayWriteTime = 0
                    }
                    counter = 0
                    lastReply = now
                }
            } else {
                lastReply = now
                relayCondition.lock(); relayInputFrames = 0; relayCondition.unlock()
                relayPullTime = 0; relayWriteTime = 0
            }
            report("正在投屏 · \(size) · H.264 · 目标 \(frameRate.rawValue) FPS")
        }

        private func logCodecFailure(_ stage: String, _ error: Error) {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastCodecFailure > 4 { onLog(CWL("极核{1}恢复：{2}", [String(describing: stage), String(describing: error.localizedDescription)])) }
            lastCodecFailure = now
        }

        private func report(_ message: String) {
            guard active, message != status else { return }
            status = message
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active else { return }
                self.onState(message)
            }
        }

        private func fail(_ error: Error) {
            let message = CWL("极核输出失败：{1}", [String(describing: error.localizedDescription)])
            onLog(message)
            report(message)
            close()
        }

        func close() {
            lock.withLock { acceptingFrames = false }
            connection.close()
            decoder?.invalidate()
            decoder = nil
            encoder?.invalidate()
            encoder = nil
            latest = nil
            canvas.reset()
            relayCondition.lock(); relayBuffer.reset(); relayCondition.broadcast(); relayCondition.unlock()
        }
    }
}
