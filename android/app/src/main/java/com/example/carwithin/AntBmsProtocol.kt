package com.example.carwithin

import kotlin.math.max
import kotlin.math.min

/**
 * ANT BMS realtime-only protocol decoder, ported from CarWithin iOS ANTBMSProtocol.swift
 * (framing and field layout adapted from https://github.com/lswlc33/maibms).
 */
data class AntBmsReading(
    val voltage: Double,
    val current: Double,
    val power: Int,
    val stateOfCharge: Int,
    val stateOfHealth: Int?,
    val stateCode: Int,
    val capacityAh: Double,
    val remainingAh: Double,
    val cells: List<Double?>,
    val temperatures: List<Double?>,
    val mosTemperature: Double?,
    val protectionBits: Long,
    val warningBits: Long,
) {
    val alarmBits: Long
        get() {
            val stateBits = (17..30).toList() + listOf(35, 36, 37, 39, 40, 41, 42, 45, 48, 50, 51, 52)
            var mask = 0L
            for (bit in stateBits) mask = mask or (1L shl bit)
            return warningBits and mask.inv()
        }

    val hasAlarm: Boolean
        get() = protectionBits != 0L || alarmBits != 0L

    val maximumTemperature: Double?
        get() = temperatures.filterNotNull().maxOrNull()

    val cellDelta: Double?
        get() {
            val valid = cells.filterNotNull()
            if (valid.size < 2) return null
            return valid.max() - valid.min()
        }

    companion object {
        fun decode(data: ByteArray): AntBmsReading? {
            if (data.size < 28) return null
            val temperatureCount = data[2].toInt() and 0xff
            val cellCount = data[3].toInt() and 0xff
            if (cellCount !in 1..64 || temperatureCount > 16) return null
            val core = 28 + 2 * cellCount + 2 * temperatureCount
            if (data.size < core + 70) return null

            fun u16(offset: Int): Int =
                (data[offset].toInt() and 0xff) or ((data[offset + 1].toInt() and 0xff) shl 8)

            fun i16(offset: Int): Int = u16(offset).toShort().toInt()

            fun u32(offset: Int): Long {
                var v = 0L
                for (i in 0 until 4) v = v or ((data[offset + i].toLong() and 0xffL) shl (i * 8))
                return v
            }

            fun u64(offset: Int): Long {
                var v = 0L
                for (i in 0 until 8) v = v or ((data[offset + i].toLong() and 0xffL) shl (i * 8))
                return v
            }

            fun temperature(offset: Int): Double? {
                val raw = i16(offset)
                return if (raw != -40 && raw in -50..200) raw.toDouble() else null
            }

            val voltage = u16(core + 4) / 100.0
            val soc = u16(core + 8)
            val soh = u16(core + 10)
            if (voltage <= 0.0 || voltage > 650.0 || soc > 100) return null

            val cells = List(cellCount) { index ->
                val raw = u16(28 + index * 2)
                val value = (raw and 0x1fff) / 1000.0
                if (raw != 0xffff && value in 0.5..6.0) value else null
            }
            val temps = List(temperatureCount) { index ->
                temperature(28 + cellCount * 2 + index * 2)
            }

            return AntBmsReading(
                voltage = voltage,
                current = i16(core + 6) / 10.0,
                power = u32(core + 28).toInt(),
                stateOfCharge = soc,
                stateOfHealth = if (soh <= 100) soh else null,
                stateCode = data[1].toInt() and 0xff,
                capacityAh = u32(core + 16) / 1_000_000.0,
                remainingAh = u32(core + 20) / 1_000_000.0,
                cells = cells,
                temperatures = temps,
                mosTemperature = temperature(core),
                protectionBits = u64(4),
                warningBits = u64(12),
            )
        }
    }
}

data class AntBmsSample(
    val reading: AntBmsReading,
    val uptimeMs: Long,
) {
    fun isFresh(nowMs: Long, maxAgeMs: Long = 5_000L): Boolean =
        nowMs >= uptimeMs && (nowMs - uptimeMs) <= maxAgeMs
}

class AntBmsProtocol {
    private val buffer = ArrayList<Byte>(512)

    val bufferedByteCount: Int get() = buffer.size

    fun reset() {
        buffer.clear()
    }

    fun append(chunk: ByteArray): List<AntBmsReading> {
        val start = max(0, chunk.size - MAXIMUM_BUFFERED_BYTES)
        for (i in start until chunk.size) buffer.add(chunk[i])
        if (buffer.size > MAXIMUM_BUFFERED_BYTES) {
            val drop = buffer.size - MAXIMUM_BUFFERED_BYTES
            buffer.subList(0, drop).clear()
        }
        val readings = ArrayList<AntBmsReading>()
        while (buffer.size >= 6) {
            val b0 = buffer[0].toInt() and 0xff
            val b1 = buffer[1].toInt() and 0xff
            val b2 = buffer[2].toInt() and 0xff
            val b3 = buffer[3].toInt() and 0xff
            val b4 = buffer[4].toInt() and 0xff
            if (b0 != 0x7e || (b1 != 0xa1 && b1 != 0xc1) || b2 != 0x11 || b3 != 0 || b4 != 0) {
                buffer.removeAt(0)
                continue
            }
            val length = buffer[5].toInt() and 0xff
            val body = 8 + length
            if (buffer.size < body) break
            val expected = crc16(buffer, 1, 6 + length)
            val lo = buffer[body - 2].toInt() and 0xff
            val hi = buffer[body - 1].toInt() and 0xff
            if (lo != (expected and 0xff) || hi != ((expected ushr 8) and 0xff)) {
                buffer.removeAt(0)
                continue
            }
            val payload = ByteArray(length) { idx -> buffer[6 + idx] }
            AntBmsReading.decode(payload)?.let { readings.add(it) }
            buffer.subList(0, body).clear()
        }
        return readings
    }

    companion object {
        const val MAXIMUM_BUFFERED_BYTES = 4096
        val REALTIME_REQUEST = byteArrayOf(
            0x7e, 0xa1.toByte(), 0x01, 0x00, 0x00, 0xf5.toByte(), 0x58, 0x62, 0xaa.toByte(), 0x55
        )

        fun crc16(bytes: List<Byte>, fromIndex: Int = 0, toIndex: Int = bytes.size): Int {
            var crc = 0xffff
            for (i in fromIndex until min(toIndex, bytes.size)) {
                crc = crc xor (bytes[i].toInt() and 0xff)
                repeat(8) {
                    crc = if ((crc and 1) == 0) crc ushr 1 else (crc ushr 1) xor 0xa001
                }
            }
            return crc and 0xffff
        }

        fun crc16(bytes: ByteArray, fromIndex: Int = 0, toIndex: Int = bytes.size): Int {
            var crc = 0xffff
            for (i in fromIndex until min(toIndex, bytes.size)) {
                crc = crc xor (bytes[i].toInt() and 0xff)
                repeat(8) {
                    crc = if ((crc and 1) == 0) crc ushr 1 else (crc ushr 1) xor 0xa001
                }
            }
            return crc and 0xffff
        }
    }
}
