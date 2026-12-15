import Foundation
#if canImport(Darwin)
import Darwin
#endif

enum TailingDiscovery {
    static let savedAddressKey = "zeehoLastDiscoveredAddress"

    static func candidates(localIP: String, netmask: String, previousIP: String?) -> [String] {
        guard let ip = number(localIP), let mask = number(netmask), mask > 0,
              mask != UInt32.max else { return [] }
        let hostMask = ~mask
        guard hostMask & (hostMask + 1) == 0 else { return [] }
        let network = ip & mask, broadcast = network | hostMask
        let scanMask = max(mask, 0xffff_ff00)
        let scanNetwork = ip & scanMask, scanBroadcast = scanNetwork | ~scanMask
        let first = hostMask == 1 ? network : network + 1
        let last = hostMask == 1 ? broadcast : broadcast - 1
        var addresses: [UInt32] = []
        var seen = Set<UInt32>()
        func add(_ candidate: UInt32) {
            guard candidate >= first, candidate <= last, candidate != ip,
                  seen.insert(candidate).inserted else { return }
            addresses.append(candidate)
        }
        if let previousIP, let previous = number(previousIP) { add(previous) }
        add(first)
        add(scanNetwork + 1)
        if scanBroadcast > scanNetwork { add(scanBroadcast - 1) }
        if scanBroadcast > scanNetwork + 245 { add(scanNetwork + 245) }
        add(last)
        let scanFirst = hostMask == 1 ? scanNetwork : scanNetwork + 1
        let scanLast = hostMask == 1 ? scanBroadcast : scanBroadcast - 1
        if scanFirst <= scanLast {
            for candidate in scanFirst...scanLast { add(candidate) }
        }
        return addresses.map(text)
    }

    private static func number(_ address: String) -> UInt32? {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var result: UInt32 = 0
        for part in parts {
            guard !part.isEmpty, part.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let byte = UInt8(part) else { return nil }
            result = (result << 8) | UInt32(byte)
        }
        return result
    }

    private static func text(_ value: UInt32) -> String {
        "\(value >> 24).\((value >> 16) & 255).\((value >> 8) & 255).\(value & 255)"
    }

    #if canImport(Darwin)
    private static func netmask(localIP: String) -> String? {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return nil }
        defer { freeifaddrs(first) }
        var current = first
        while let entry = current {
            defer { current = entry.pointee.ifa_next }
            guard let address = entry.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET),
                  let mask = entry.pointee.ifa_netmask,
                  entry.pointee.ifa_flags & UInt32(IFF_UP) != 0,
                  entry.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            guard text(ip) == localIP else { continue }
            return mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                text(UInt32(bigEndian: $0.pointee.sin_addr.s_addr))
            }
        }
        return nil
    }

    static func matchingDashes(_ dashes: [ZeehoDiscoveredDash], localIP: String, mask: String,
                               port: UInt16) -> [ZeehoDiscoveredDash] {
        dashes.filter { dash in
            guard dash.port == Int(port), dash.host != localIP,
                  (dash.md5HUID?.isEmpty == false && dash.pxcVersion?.isEmpty == false) ||
                  dash.model?.uppercased().contains("ZEEHO") == true ||
                  dash.serviceName.uppercased().contains("ZEEHO") else { return false }
            return candidates(localIP: localIP, netmask: mask, previousIP: dash.host).first == dash.host
        }
    }

    private static func bonjourAddress(localIP: String, port: UInt16, mask: String,
                                       check: () throws -> Void) throws -> String? {
        guard !Thread.isMainThread else { return nil }
        let discovery = ZeehoDiscovery()
        defer { discovery.stop() }
        var address: String?
        var finished = false
        discovery.start(timeout: 1, onUpdate: { dashes in
            address = matchingDashes(dashes, localIP: localIP, mask: mask, port: port).first?.host
        }, completion: { _ in finished = true })
        let deadline = ProcessInfo.processInfo.systemUptime + 1
        while !finished && address == nil && ProcessInfo.processInfo.systemUptime < deadline {
            try check()
            _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        return address
    }

    static func isOnSameSubnet(localIP: String, peerIP: String) -> Bool {
        guard let maskText = netmask(localIP: localIP), let mask = number(maskText), mask > 0,
              let local = number(localIP), let peer = number(peerIP) else { return false }
        return local & mask == peer & mask
    }

    static func autoStartCandidates(localIP: String) -> [String] {
        guard let mask = netmask(localIP: localIP) else { return [] }
        return Array(candidates(localIP: localIP, netmask: mask,
                                previousIP: UserDefaults.standard.string(forKey: savedAddressKey)).prefix(4))
    }

    /// 自动启动探测：先快速检查高优先级地址（上次地址 / .1 / .254 / .245），
    /// 若未应答则并发扫描当前 /24 子网的 10930 端口，兼容 AE8 每次热点随机生成任意主机位 IP（如 .179 / .245）的情况。
    static func probeAutoStart(localIP: String, phoneType: PxcAutoStartProbe.PhoneType, hello: Data?) -> String? {
        guard let mask = netmask(localIP: localIP) else { return nil }
        let all = candidates(localIP: localIP, netmask: mask,
                             previousIP: UserDefaults.standard.string(forKey: savedAddressKey))
        for address in all.prefix(4) {
            if PxcAutoStartProbe.verify(localIP: localIP, targetIP: address, phoneType: phoneType, hello: hello) {
                UserDefaults.standard.set(address, forKey: savedAddressKey)
                return address
            }
        }
        let remaining = Array(all.dropFirst(4))
        for start in stride(from: 0, to: remaining.count, by: 64) {
            let openHosts = Connections()
            let group = DispatchGroup()
            for address in remaining[start..<min(start + 64, remaining.count)] {
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    defer { group.leave() }
                    var socket: TailingSocket?
                    do {
                        let next = try TailingSocket.create()
                        socket = next
                        try next.connect(localIP: localIP, remoteIP: address, port: 10930, timeout: 0.25)
                        openHosts.add(address: address, socket: next)
                    } catch { socket?.close() }
                }
            }
            group.wait()
            let hits = openHosts.take()
            hits.forEach { $0.socket.close() }
            for hit in hits {
                if PxcAutoStartProbe.verify(localIP: localIP, targetIP: hit.address, phoneType: phoneType, hello: hello) {
                    UserDefaults.standard.set(hit.address, forKey: savedAddressKey)
                    return hit.address
                }
            }
        }
        return nil
    }

    static func connect(localIP: String, port: UInt16,
                        track: @escaping (TailingSocket) throws -> TailingSocket,
                        check: @escaping () throws -> Void) throws -> (address: String, socket: TailingSocket) {
        let deadline = Date().timeIntervalSinceReferenceDate + 12.0
        var attempt = 0
        while true {
            try check()
            attempt += 1
            if let mask = netmask(localIP: localIP) {
                let saved = UserDefaults.standard.string(forKey: savedAddressKey)
                var addresses = candidates(localIP: localIP, netmask: mask, previousIP: saved)
                if attempt == 1 && addresses.first != saved,
                   let bonjourIP = try bonjourAddress(localIP: localIP, port: port, mask: mask, check: check) {
                    addresses = candidates(localIP: localIP, netmask: mask, previousIP: bonjourIP)
                }
                // First pass scans the full subnet; retry passes re-check priority hosts quickly,
                // then full subnet again if the dashboard came online after Wi-Fi association.
                let batchList = (attempt == 1 || attempt % 3 == 0) ? addresses : Array(addresses.prefix(16))
                // Unicast TCP avoids relying on a multicast entitlement for discovery.
                for start in stride(from: 0, to: batchList.count, by: 32) {
                    try check()
                    let results = Connections()
                    let group = DispatchGroup()
                    for address in batchList[start..<min(start + 32, batchList.count)] {
                        group.enter()
                        DispatchQueue.global(qos: .userInitiated).async {
                            defer { group.leave() }
                            var socket: TailingSocket?
                            do {
                                try check()
                                let next = try track(TailingSocket.create())
                                socket = next
                                try next.connect(localIP: localIP, remoteIP: address, port: port, timeout: 0.4)
                                try check()
                                results.add(address: address, socket: next)
                            } catch { socket?.close() }
                        }
                    }
                    group.wait()
                    let connected = results.take()
                    do { try check() }
                    catch { connected.forEach { $0.socket.close() }; throw error }
                    for address in batchList[start..<min(start + 32, batchList.count)] {
                        if let selected = connected.first(where: { $0.address == address }) {
                            connected.filter { $0.address != address }.forEach { $0.socket.close() }
                            return selected
                        }
                    }
                }
            } else if Date().timeIntervalSinceReferenceDate >= deadline {
                throw TailingError.protocolFailure("无法读取当前 Wi-Fi 子网，请连接仪表 Wi-Fi，或关闭自动查找并填写仪表 IP")
            }
            if Date().timeIntervalSinceReferenceDate >= deadline {
                throw TailingError.timeout("自动查找未发现仪表，请确认已连接仪表 Wi-Fi 并开启 MotoPlay 投屏，或关闭自动查找后填写仪表 IP")
            }
            Thread.sleep(forTimeInterval: 0.7)
        }
    }

    private final class Connections: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [(address: String, socket: TailingSocket)] = []

        func add(address: String, socket: TailingSocket) {
            lock.lock(); defer { lock.unlock() }
            values.append((address, socket))
        }

        func take() -> [(address: String, socket: TailingSocket)] {
            lock.lock(); defer { lock.unlock() }
            let result = values
            values.removeAll()
            return result
        }
    }
    #endif
}
