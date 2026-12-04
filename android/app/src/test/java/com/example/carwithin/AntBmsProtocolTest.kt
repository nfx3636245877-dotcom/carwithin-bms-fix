package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AntBmsProtocolTest {
    @Test
    fun decodesSyntheticAntRealtimeFrameAcrossFragments() {
        val cellCount = 20
        val tempCount = 4
        val core = 28 + 2 * cellCount + 2 * tempCount
        val payload = ByteArray(core + 70)
        payload[1] = 2 // discharging
        payload[2] = tempCount.toByte()
        payload[3] = cellCount.toByte()
        for (i in 0 until cellCount) {
            val mv = 3600 + i * 5
            payload[28 + i * 2] = (mv and 0xff).toByte()
            payload[28 + i * 2 + 1] = ((mv ushr 8) and 0xff).toByte()
        }
        for (i in 0 until tempCount) {
            val t = 28 + i
            payload[28 + cellCount * 2 + i * 2] = (t and 0xff).toByte()
            payload[28 + cellCount * 2 + i * 2 + 1] = ((t ushr 8) and 0xff).toByte()
        }
        // MOS temp = 35
        payload[core] = 35
        // Voltage = 72.40 V -> 7240
        payload[core + 4] = (7240 and 0xff).toByte()
        payload[core + 5] = ((7240 ushr 8) and 0xff).toByte()
        // Current = -12.5 A -> -125
        val cur = (-125).toShort().toInt() and 0xffff
        payload[core + 6] = (cur and 0xff).toByte()
        payload[core + 7] = ((cur ushr 8) and 0xff).toByte()
        // SOC = 84, SOH = 98
        payload[core + 8] = 84
        payload[core + 10] = 98
        // Capacity = 50.0 Ah (50_000_000 uAh), Remaining = 42.0 Ah (42_000_000 uAh)
        fun putU32(offset: Int, value: Long) {
            for (b in 0 until 4) payload[offset + b] = ((value ushr (b * 8)) and 0xff).toByte()
        }
        putU32(core + 16, 50_000_000L)
        putU32(core + 20, 42_000_000L)
        putU32(core + 28, 905L)

        val frame = ByteArray(8 + payload.size)
        frame[0] = 0x7e
        frame[1] = 0xa1.toByte()
        frame[2] = 0x11
        frame[3] = 0
        frame[4] = 0
        frame[5] = payload.size.toByte()
        System.arraycopy(payload, 0, frame, 6, payload.size)
        val crc = AntBmsProtocol.crc16(frame, 1, 6 + payload.size)
        frame[frame.size - 2] = (crc and 0xff).toByte()
        frame[frame.size - 1] = ((crc ushr 8) and 0xff).toByte()

        val protocol = AntBmsProtocol()
        val withNoise = byteArrayOf(0x00, 0x55) + frame
        val firstHalf = withNoise.copyOfRange(0, 40)
        val secondHalf = withNoise.copyOfRange(40, withNoise.size)
        assertTrue(protocol.append(firstHalf).isEmpty())
        val readings = protocol.append(secondHalf)
        assertEquals(1, readings.size)
        val r = readings[0]
        assertEquals(72.40, r.voltage, 0.001)
        assertEquals(-12.5, r.current, 0.001)
        assertEquals(84, r.stateOfCharge)
        assertEquals(98, r.stateOfHealth)
        assertEquals(905, r.power)
        assertEquals(50.0, r.capacityAh, 0.01)
        assertEquals(42.0, r.remainingAh, 0.01)
        assertEquals(31.0, r.maximumTemperature ?: 0.0, 0.001)
        assertEquals(35.0, r.mosTemperature ?: 0.0, 0.001)
        assertNotNull(r.cellDelta)
        assertEquals(0.095, r.cellDelta!!, 0.001)
    }
}
