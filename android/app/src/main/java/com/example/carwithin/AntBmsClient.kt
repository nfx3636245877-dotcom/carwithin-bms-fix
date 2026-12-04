package com.example.carwithin

import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import java.util.UUID

internal data class AntBmsDevice(
    val address: String,
    val name: String,
    val rssi: Int,
)

internal data class AntBmsState(
    val showCard: Boolean = false,
    val scanning: Boolean = false,
    val connected: Boolean = false,
    val status: String = "未连接 ANT BMS",
    val selectedAddress: String? = null,
    val selectedName: String? = null,
    val devices: List<AntBmsDevice> = emptyList(),
    val sample: AntBmsSample? = null,
)

/**
 * Android BLE client for ANT BMS (FFE0 / FFE1) with anti-flicker reconnect stability:
 * - 1.5s per-request retry + parser reset on timeout
 * - 20s steady-state silence timeout before reconnect
 * - Capped exponential backoff (1.5s -> 8s), only reset when valid data arrives
 * - Keeps fresh sample across brief BLE disconnects so dashboard card does not flicker
 */
@SuppressLint("MissingPermission")
internal class AntBmsClient(
    private val context: Context,
    private val onLog: (String) -> Unit,
) {
    private val prefs = context.getSharedPreferences("ant_bms", Context.MODE_PRIVATE)
    private val main = Handler(Looper.getMainLooper())
    private val mutableState = MutableStateFlow(
        AntBmsState(
            showCard = prefs.getBoolean("show_card", false),
            selectedAddress = prefs.getString("selected_address", null),
            selectedName = prefs.getString("selected_name", null),
        )
    )
    val state = mutableState.asStateFlow()

    private val protocol = AntBmsProtocol()
    private val foundDevices = LinkedHashMap<String, AntBmsDevice>()
    private var gatt: BluetoothGatt? = null
    private var notifyChar: BluetoothGattCharacteristic? = null
    private var writeChar: BluetoothGattCharacteristic? = null
    private var scanning = false
    private var closed = false
    private var lastValidDataMs = 0L
    private var lastRequestSentMs = 0L
    private var awaitingReply = false
    private var retryDelayMs = 1_500L
    private var writeErrorCount = 0

    private val adapter: BluetoothAdapter?
        get() = context.getSystemService(BluetoothManager::class.java)?.adapter

    private val stopScanRunnable = Runnable { stopScan() }
    private val reconnectRunnable = Runnable { connectSelected() }
    private val pollRunnable = object : Runnable {
        override fun run() {
            if (closed) return
            val now = SystemClock.elapsedRealtime()
            val activeGatt = gatt
            val wc = writeChar
            if (activeGatt != null && wc != null) {
                if (awaitingReply && now - lastRequestSentMs >= 1_500L) {
                    protocol.reset()
                    awaitingReply = false
                }
                if (lastValidDataMs > 0L && now - lastValidDataMs >= 20_000L) {
                    recordStatus("蚂蚁 BMS 实时数据中断，正在重连已选设备", connected = false, keepSample = true)
                    teardownGatt(keepSample = true)
                    scheduleReconnect()
                    return
                }
                sendRealtimeRequest(activeGatt, wc)
                main.postDelayed(this, 1_000L)
            }
        }
    }

    init {
        if (mutableState.value.selectedAddress != null) {
            recordStatus("已记住 ${mutableState.value.selectedName ?: mutableState.value.selectedAddress}，等待连接", connected = false, keepSample = false)
        }
    }

    fun setShowCard(enabled: Boolean) {
        prefs.edit().putBoolean("show_card", enabled).apply()
        mutableState.update { it.copy(showCard = enabled) }
        if (enabled && gatt == null && mutableState.value.selectedAddress != null) {
            connectSelected()
        }
    }

    fun startScan() {
        val bt = adapter
        if (bt == null || !bt.isEnabled) {
            recordStatus("请先开启手机蓝牙", connected = false, keepSample = true)
            return
        }
        val scanner = bt.bluetoothLeScanner ?: run {
            recordStatus("当前设备不支持 BLE 扫描", connected = false, keepSample = true)
            return
        }
        stopScan()
        foundDevices.clear()
        mutableState.update { it.copy(scanning = true, devices = emptyList(), status = "正在扫描 ANT 蚂蚁 BMS…") }
        onLog("BMS：正在扫描 ANT 蚂蚁 BMS…")
        val settings = ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY).build()
        runCatching {
            scanner.startScan(null, settings, scanCallback)
            scanning = true
            main.postDelayed(stopScanRunnable, 12_000L)
        }.onFailure { err ->
            scanning = false
            recordStatus("蓝牙扫描失败：${err.message ?: "请检查蓝牙权限"}", connected = false, keepSample = true)
        }
    }

    fun stopScan() {
        main.removeCallbacks(stopScanRunnable)
        if (!scanning) return
        scanning = false
        runCatching { adapter?.bluetoothLeScanner?.stopScan(scanCallback) }
        mutableState.update {
            it.copy(
                scanning = false,
                status = if (it.connected) it.status else if (foundDevices.isEmpty()) "未发现 ANT BMS 设备" else "请选择自己的 ANT BMS",
            )
        }
    }

    fun selectDevice(device: AntBmsDevice) {
        stopScan()
        prefs.edit()
            .putString("selected_address", device.address)
            .putString("selected_name", device.name)
            .apply()
        mutableState.update { it.copy(selectedAddress = device.address, selectedName = device.name) }
        retryDelayMs = 1_500L
        connectSelected()
    }

    fun disconnectAndClear() {
        stopScan()
        main.removeCallbacks(reconnectRunnable)
        teardownGatt(keepSample = false)
        prefs.edit().remove("selected_address").remove("selected_name").apply()
        mutableState.update {
            it.copy(
                selectedAddress = null,
                selectedName = null,
                connected = false,
                sample = null,
                status = "未连接 ANT BMS",
            )
        }
        onLog("BMS：已断开并清除已选设备")
    }

    fun ensureConnectedIfSelected() {
        if (closed || gatt != null) return
        if (mutableState.value.selectedAddress != null) {
            retryDelayMs = 1_500L
            connectSelected()
        }
    }

    fun close() {
        closed = true
        stopScan()
        main.removeCallbacks(reconnectRunnable)
        teardownGatt(keepSample = false)
    }

    private fun connectSelected() {
        if (closed) return
        val address = mutableState.value.selectedAddress ?: return
        val bt = adapter
        if (bt == null || !bt.isEnabled) {
            recordStatus("蓝牙未开启，等待重连", connected = false, keepSample = true)
            scheduleReconnect()
            return
        }
        main.removeCallbacks(reconnectRunnable)
        teardownGatt(keepSample = true)
        val displayName = mutableState.value.selectedName ?: address
        recordStatus("正在连接 $displayName…", connected = false, keepSample = true)
        runCatching {
            val remote = bt.getRemoteDevice(address)
            gatt = remote.connectGatt(context, false, gattCallback, BluetoothDevice.TRANSPORT_LE)
        }.onFailure { err ->
            recordStatus("连接 ANT BMS 失败：${err.message ?: "请检查蓝牙权限"}", connected = false, keepSample = true)
            scheduleReconnect()
        }
    }

    private fun scheduleReconnect() {
        if (closed || mutableState.value.selectedAddress == null) return
        main.removeCallbacks(reconnectRunnable)
        val delay = retryDelayMs
        retryDelayMs = (retryDelayMs * 3 / 2).coerceAtMost(8_000L)
        main.postDelayed(reconnectRunnable, delay)
    }

    private fun teardownGatt(keepSample: Boolean) {
        main.removeCallbacks(pollRunnable)
        notifyChar = null
        writeChar = null
        awaitingReply = false
        writeErrorCount = 0
        lastValidDataMs = 0L
        protocol.reset()
        val old = gatt
        gatt = null
        if (old != null) {
            runCatching { old.disconnect() }
            runCatching { old.close() }
        }
        if (!keepSample) {
            mutableState.update { it.copy(connected = false, sample = null) }
        } else {
            mutableState.update { it.copy(connected = false) }
        }
    }

    private fun sendRealtimeRequest(activeGatt: BluetoothGatt, characteristic: BluetoothGattCharacteristic) {
        val props = characteristic.properties
        val writeType = if ((props and BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE) != 0) {
            BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE
        } else {
            BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
        }
        val ok = runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                activeGatt.writeCharacteristic(characteristic, AntBmsProtocol.REALTIME_REQUEST, writeType) ==
                    android.bluetooth.BluetoothStatusCodes.SUCCESS
            } else {
                @Suppress("DEPRECATION")
                characteristic.writeType = writeType
                @Suppress("DEPRECATION")
                characteristic.value = AntBmsProtocol.REALTIME_REQUEST
                @Suppress("DEPRECATION")
                activeGatt.writeCharacteristic(characteristic)
            }
        }.getOrDefault(false)
        if (ok) {
            writeErrorCount = 0
            awaitingReply = true
            lastRequestSentMs = SystemClock.elapsedRealtime()
        } else {
            writeErrorCount++
            if (writeErrorCount >= 3) {
                recordStatus("蚂蚁 BMS 写入失败，正在重连", connected = false, keepSample = true)
                teardownGatt(keepSample = true)
                scheduleReconnect()
            }
        }
    }

    private fun handleIncomingBytes(value: ByteArray) {
        if (value.isEmpty()) return
        val readings = protocol.append(value)
        val latest = readings.lastOrNull() ?: return
        val now = SystemClock.elapsedRealtime()
        val wasConnected = mutableState.value.connected
        lastValidDataMs = now
        awaitingReply = false
        retryDelayMs = 1_500L
        val sample = AntBmsSample(latest, now)
        mutableState.update {
            it.copy(
                connected = true,
                status = "蚂蚁 BMS 实时数据已连接",
                sample = sample,
            )
        }
        if (!wasConnected) onLog("BMS：蚂蚁 实时数据已连接")
    }

    private fun recordStatus(message: String, connected: Boolean, keepSample: Boolean) {
        mutableState.update {
            it.copy(
                connected = connected,
                status = message,
                sample = if (keepSample) it.sample else null,
            )
        }
        onLog("BMS：$message")
    }

    private val scanCallback = object : ScanCallback() {
        override fun onScanResult(callbackType: Int, result: ScanResult) {
            val device = result.device ?: return
            val address = device.address ?: return
            val rawName = (result.scanRecord?.deviceName ?: runCatching { device.name }.getOrNull()).orEmpty().trim()
            val upper = rawName.uppercase()
            val hasFfe0 = result.scanRecord?.serviceUuids?.any {
                it.uuid.toString().uppercase().startsWith("0000FFE0-")
            } == true
            val isAnt = upper.startsWith("ANT-") || upper.startsWith("ANT@") || upper.contains("ANT-BLE") ||
                hasFfe0 || address == mutableState.value.selectedAddress
            if (!isAnt) return
            val displayName = rawName.ifBlank { "ANT BMS ($address)" }
            foundDevices[address] = AntBmsDevice(address, displayName, result.rssi)
            val sorted = foundDevices.values.sortedByDescending { it.rssi }
            main.post { mutableState.update { it.copy(devices = sorted) } }
        }
    }

    private val gattCallback = object : BluetoothGattCallback() {
        override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) {
            main.post {
                if (g !== gatt || closed) return@post
                if (newState == BluetoothProfile.STATE_CONNECTED && status == BluetoothGatt.GATT_SUCCESS) {
                    recordStatus("已连接蓝牙，正在发现蚂蚁通道…", connected = false, keepSample = true)
                    g.discoverServices()
                } else {
                    recordStatus("蚂蚁 BMS 蓝牙已断开，正在重连…", connected = false, keepSample = true)
                    teardownGatt(keepSample = true)
                    scheduleReconnect()
                }
            }
        }

        override fun onServicesDiscovered(g: BluetoothGatt, status: Int) {
            main.post {
                if (g !== gatt || closed) return@post
                if (status != BluetoothGatt.GATT_SUCCESS) {
                    recordStatus("发现蓝牙服务失败（$status），正在重连", connected = false, keepSample = true)
                    teardownGatt(keepSample = true)
                    scheduleReconnect()
                    return@post
                }
                val service = g.services.firstOrNull { it.uuid == SERVICE_FFE0 }
                val ch = service?.characteristics?.firstOrNull { it.uuid == CHAR_FFE1 }
                if (ch == null) {
                    recordStatus("未找到蚂蚁 FFE0/FFE1 通道", connected = false, keepSample = true)
                    teardownGatt(keepSample = true)
                    scheduleReconnect()
                    return@post
                }
                notifyChar = ch
                writeChar = ch
                g.setCharacteristicNotification(ch, true)
                val cccd = ch.getDescriptor(CCCD_UUID)
                if (cccd != null) {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        g.writeDescriptor(cccd, BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE)
                    } else {
                        @Suppress("DEPRECATION")
                        cccd.value = BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
                        @Suppress("DEPRECATION")
                        g.writeDescriptor(cccd)
                    }
                } else {
                    beginPolling(g, ch)
                }
            }
        }

        override fun onDescriptorWrite(g: BluetoothGatt, descriptor: BluetoothGattDescriptor, status: Int) {
            main.post {
                if (g !== gatt || closed) return@post
                val ch = writeChar ?: return@post
                beginPolling(g, ch)
            }
        }

        override fun onCharacteristicChanged(
            g: BluetoothGatt,
            characteristic: BluetoothGattCharacteristic,
            value: ByteArray,
        ) {
            main.post {
                if (g !== gatt || closed) return@post
                handleIncomingBytes(value)
            }
        }

        @Deprecated("Deprecated in API 33")
        @Suppress("DEPRECATION")
        override fun onCharacteristicChanged(g: BluetoothGatt, characteristic: BluetoothGattCharacteristic) {
            val copy = characteristic.value?.clone() ?: return
            main.post {
                if (g !== gatt || closed) return@post
                handleIncomingBytes(copy)
            }
        }
    }

    private fun beginPolling(g: BluetoothGatt, ch: BluetoothGattCharacteristic) {
        recordStatus("等待校验有效的蚂蚁实时数据…", connected = false, keepSample = true)
        lastValidDataMs = SystemClock.elapsedRealtime()
        main.removeCallbacks(pollRunnable)
        sendRealtimeRequest(g, ch)
        main.postDelayed(pollRunnable, 1_000L)
    }

    companion object {
        private val SERVICE_FFE0 = UUID.fromString("0000ffe0-0000-1000-8000-00805f9b34fb")
        private val CHAR_FFE1 = UUID.fromString("0000ffe1-0000-1000-8000-00805f9b34fb")
        private val CCCD_UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")
    }
}
