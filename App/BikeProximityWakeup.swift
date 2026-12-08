import CoreBluetooth
import Foundation

/// 零待机耗电的蓝牙靠近唤醒（CoreBluetooth 硬件连接监听 + 状态恢复）。
/// 绑定车辆蓝牙（如 ZEEHO-xxxx）后，由 iPhone 蓝牙芯片在硬件层等待设备出现；
/// 平时 App 可完全挂起（0 CPU、无状态栏定位图标），靠近车辆通电连上蓝牙瞬间唤醒自动起投，离开断开后自动停投。
final class BikeProximityWakeup: NSObject, CBCentralManagerDelegate {
    static let shared = BikeProximityWakeup()

    struct DiscoveredDevice {
        let id: UUID
        let name: String
        let rssi: Int
    }

    private let restoreIdentifier = "com.carwithin.bike-proximity-wakeup"
    private let enabledKey = "bikeProximityWakeupEnabled"
    private let idKey = "bikeProximityWakeupPeripheralID"
    private let nameKey = "bikeProximityWakeupPeripheralName"

    private var central: CBCentralManager?
    private var trackedPeripheral: CBPeripheral?
    private var isScanning = false
    private var scanStopWorkItem: DispatchWorkItem?
    private var discovered: [UUID: DiscoveredDevice] = [:]
    private var onScanUpdate: (([DiscoveredDevice]) -> Void)?

    private(set) var isConnected = false
    private(set) var statusText = "未绑定车辆蓝牙"

    var onStatusChange: (() -> Void)?
    var onLog: ((String) -> Void)?
    var onApproached: ((String) -> Void)?
    var onDeparted: ((String) -> Void)?

    var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: enabledKey)
    }

    var boundPeripheralID: UUID? {
        guard let raw = UserDefaults.standard.string(forKey: idKey) else { return nil }
        return UUID(uuidString: raw)
    }

    var boundPeripheralName: String? {
        UserDefaults.standard.string(forKey: nameKey)
    }

    private override init() {
        super.init()
        refreshStatusText()
    }

    /// 仅在已开启且已绑定设备时初始化 CBCentralManager，避免未启用时弹蓝牙权限框。
    func activateIfEnabled() {
        guard isEnabled, boundPeripheralID != nil else {
            refreshStatusText()
            return
        }
        ensureCentral()
        armConnectionIfReady()
    }

    func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: enabledKey)
        if !enabled {
            disarmConnection()
            refreshStatusText()
            onLog?("蓝牙靠近唤醒已关闭")
            return
        }
        guard boundPeripheralID != nil else {
            refreshStatusText()
            return
        }
        ensureCentral()
        armConnectionIfReady()
    }

    func bind(id: UUID, name: String) {
        stopScan()
        disarmConnection()
        UserDefaults.standard.set(id.uuidString, forKey: idKey)
        UserDefaults.standard.set(name, forKey: nameKey)
        UserDefaults.standard.set(true, forKey: enabledKey)
        ensureCentral()
        onLog?("已绑定靠近唤醒蓝牙：\(name)")
        armConnectionIfReady()
    }

    func unbind() {
        stopScan()
        disarmConnection()
        UserDefaults.standard.removeObject(forKey: idKey)
        UserDefaults.standard.removeObject(forKey: nameKey)
        UserDefaults.standard.set(false, forKey: enabledKey)
        refreshStatusText()
        onLog?("已解除绑定车辆蓝牙")
    }

    func startScan(duration: TimeInterval = 10, onUpdate: @escaping ([DiscoveredDevice]) -> Void) {
        onScanUpdate = onUpdate
        discovered.removeAll()
        ensureCentral()
        guard let central else { return }
        if central.state == .poweredOn {
            beginScanning(on: central, duration: duration)
        } else {
            isScanning = true
        }
    }

    func stopScan() {
        scanStopWorkItem?.cancel()
        scanStopWorkItem = nil
        onScanUpdate = nil
        if isScanning {
            isScanning = false
            if central?.state == .poweredOn {
                central?.stopScan()
            }
        }
    }

    private func ensureCentral() {
        guard central == nil else { return }
        central = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [
                CBCentralManagerOptionRestoreIdentifierKey: restoreIdentifier,
                CBCentralManagerOptionShowPowerAlertKey: false
            ]
        )
    }

    private func beginScanning(on central: CBCentralManager, duration: TimeInterval) {
        isScanning = true
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        scanStopWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.stopScan()
        }
        scanStopWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    private func armConnectionIfReady() {
        guard isEnabled, let id = boundPeripheralID else {
            refreshStatusText()
            return
        }
        guard let central else { return }
        guard central.state == .poweredOn else {
            refreshStatusText()
            return
        }
        if let existing = trackedPeripheral, existing.identifier == id {
            if existing.state == .connected {
                isConnected = true
                refreshStatusText()
                return
            }
            if existing.state == .connecting {
                refreshStatusText()
                return
            }
            central.connect(existing, options: nil)
            refreshStatusText()
            return
        }
        if let peripheral = central.retrievePeripherals(withIdentifiers: [id]).first {
            trackedPeripheral = peripheral
            central.connect(peripheral, options: nil)
            onLog?("蓝牙靠近唤醒待机中：等待 \(boundPeripheralName ?? id.uuidString) 出现")
            refreshStatusText()
        } else {
            statusText = "未找到已保存蓝牙，请重新选择车辆蓝牙"
            onStatusChange?()
        }
    }

    private func disarmConnection() {
        if let peripheral = trackedPeripheral, central?.state == .poweredOn {
            central?.cancelPeripheralConnection(peripheral)
        }
        trackedPeripheral = nil
        isConnected = false
    }

    private func refreshStatusText() {
        let name = boundPeripheralName
        if !isEnabled {
            statusText = name.map { "未开启（已绑 \($0)）" } ?? "未开启"
        } else if name == nil || boundPeripheralID == nil {
            statusText = "请先点击「选择车辆蓝牙」绑定"
        } else if let central, central.state == .unauthorized {
            statusText = "请在系统设置中允许蓝牙权限"
        } else if let central, central.state == .poweredOff {
            statusText = "系统蓝牙未开启"
        } else if isConnected {
            statusText = "已靠近 · \(name!)（已连接）"
        } else {
            statusText = "零耗电待机中 · 等待 \(name!)"
        }
        onStatusChange?()
    }

    private func sortedDevices() -> [DiscoveredDevice] {
        func priority(_ name: String) -> Int {
            let upper = name.uppercased()
            if upper.hasPrefix("ZEEHO") { return 0 }
            if upper.hasPrefix("CFMOTO") || upper.hasPrefix("NINEBOT") || upper.hasPrefix("TAILING") { return 1 }
            if upper.hasPrefix("ANT") { return 2 }
            return 3
        }
        return discovered.values.sorted { a, b in
            let pa = priority(a.name), pb = priority(b.name)
            if pa != pb { return pa < pb }
            return a.rssi > b.rssi
        }
    }

    // MARK: - CBCentralManagerDelegate

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        if let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
           let id = boundPeripheralID,
           let restored = peripherals.first(where: { $0.identifier == id }) {
            trackedPeripheral = restored
            isConnected = restored.state == .connected
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            if isScanning {
                beginScanning(on: central, duration: 10)
            }
            armConnectionIfReady()
        } else {
            isConnected = false
            refreshStatusText()
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard isScanning else { return }
        let rawName = (peripheral.name ?? advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawName.isEmpty else { return }
        let signal = RSSI.intValue == 127 ? -100 : RSSI.intValue
        discovered[peripheral.identifier] = DiscoveredDevice(id: peripheral.identifier, name: rawName, rssi: signal)
        onScanUpdate?(sortedDevices())
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard isEnabled, peripheral.identifier == boundPeripheralID else {
            central.cancelPeripheralConnection(peripheral)
            return
        }
        trackedPeripheral = peripheral
        isConnected = true
        let name = boundPeripheralName ?? peripheral.name ?? "车辆蓝牙"
        onLog?("蓝牙靠近唤醒：已连上 \(name)，准备自动起投…")
        refreshStatusText()
        onApproached?(name)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == boundPeripheralID else { return }
        let wasConnected = isConnected
        isConnected = false
        let name = boundPeripheralName ?? peripheral.name ?? "车辆蓝牙"
        refreshStatusText()
        if wasConnected {
            onLog?("蓝牙离开车辆：\(name) 已断开")
            onDeparted?(name)
        }
        if isEnabled, central.state == .poweredOn {
            central.connect(peripheral, options: nil)
        }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard isEnabled, peripheral.identifier == boundPeripheralID, central.state == .poweredOn else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.armConnectionIfReady()
        }
    }
}
