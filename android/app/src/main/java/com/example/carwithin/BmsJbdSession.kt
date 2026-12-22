package com.example.carwithin

// JBD read and module authentication from the CarWithin iOS maibms adapter (MIT).
internal class JbdBmsSession(private val password: String, mac: String = "") : BmsReadSession {
    private var pending = 0
    private var sent = 0L
    private var command = 3
    private val address = mac.takeIf { it.matches(Regex("(?i)([0-9a-f]{2}:){5}[0-9a-f]{2}")) }
        ?.split(':')?.map { it.toInt(16).toByte() }?.toByteArray()
    private var legacy = false
    private var challenge = 0
    private var authenticated = false
    private var triedLogin = false
    private var halted = false
    private var buffer = ByteArray(0)
    private var cells = emptyList<Double?>()
    private var cellsAt = -10000L
    private var model: String? = null
    private var modelChecked = false
    private var auxFailures = 0
    private var skipAuxUntil = Long.MIN_VALUE
    private var lastFragment = -10_000L
    var error: String? = null
        private set

    private fun auxFailed(cmd: Int, now: Long) {
        if (cmd == 5) {
            modelChecked = true
            command = 3
            return
        }
        auxFailures += 1
        if (auxFailures >= 2) skipAuxUntil = now + 30_000L
        command = 3
    }

    override fun request(now: Long): ByteArray? {
        if (halted) return null
        if (pending != 0) {
            if (now - sent < 3000) return null
            if (pending >= 0x15) {
                retryLegacy()
                if (halted) return null
            }
            if (pending == 3) tryLogin()
            else if (pending < 0x15) auxFailed(pending, now)
        }
        pending = command
        sent = now
        val keepFragment = command < 0x15 && buffer.isNotEmpty() &&
            (buffer[0].toInt() and 255) == 0xdd && buffer.size < 262 &&
            lastFragment >= 0 && now - lastFragment < 800L
        if (!keepFragment) buffer = ByteArray(0)
        if (command >= 0x15) {
            val pass = password.toByteArray(Charsets.US_ASCII)
            val payload = when (command) {
                0x15 -> if (legacy) "000000".toByteArray(Charsets.US_ASCII) else pass
                0x17 -> byteArrayOf()
                0x18 -> checkNotNull(address).mapIndexed { index, byte ->
                    ((byte.toInt() xor pass[index].toInt()) + challenge).toByte()
                }.toByteArray()
                else -> error("Invalid authentication stage")
            }
            val body = byteArrayOf(command.toByte(), payload.size.toByte()) + payload
            return byteArrayOf(-1, -86) + body + body.sumOf { it.toInt() }.toByte()
        }
        return byteArrayOf(-35, -91, command.toByte(), 0, -1, (-command).toByte(), 0x77)
    }

    override fun append(bytes: ByteArray, now: Long): List<BmsReading> {
        val inAuth = pending >= 0x15
        if (inAuth && now - sent >= 3000) return emptyList()
        if (bytes.isNotEmpty()) lastFragment = now
        buffer = (buffer + bytes).takeLast(520).toByteArray()
        while (buffer.size >= 4) {
            val d = BmsBytes(buffer)
            if (pending >= 0x15 && d.u(0) == 255 && d.u(1) == 170) {
                if (d.u(2) != pending || d.u(3) != 1) { discard(1); continue }
                if (buffer.size < 6) break
                if (((d.u(2) + d.u(3) + d.u(4)) and 255) != d.u(5)) { discard(1); continue }
                pending = 0
                val status = d.u(4)
                when (command) {
                    0x15 -> when {
                        status == 0 && legacy -> command = 0x17
                        status == 0 || status == 2 -> loginSucceeded()
                        else -> retryLegacy()
                    }
                    0x17 -> { challenge = status; command = 0x18 }
                    0x18 -> if (status == 0) loginSucceeded() else rejectLogin()
                }
                break
            }
            if (d.u(0) != 0xdd || d.u(1) !in listOf(3, 4, 5, 0x80, 0x83)) { discard(1); continue }
            val length = d.u(3) + 7
            if (buffer.size < length) break
            val sum = (2 until length - 3).sumOf { d.u(it) }
            if (d.u(length - 1) != 0x77 || d.be(length - 3) != (-sum and 65535)) { discard(1); continue }
            val frame = buffer.copyOf(length)
            discard(length)
            val cmd = d.u(1)
            val errorResponse = cmd in listOf(0x80, 0x83) && !inAuth && (pending == 3 || pending == 4 || pending == 5)
            val unsolicitedBasic = cmd == 3 && d.u(2) == 0 && !inAuth && (pending == 0 || pending == 4 || pending == 5)
            if (cmd != pending && !errorResponse && !unsolicitedBasic) continue
            val wasPending = pending
            pending = 0
            if (d.u(2) != 0 || cmd !in 3..5) {
                if (cmd == 3 || (wasPending == 3 && cmd in listOf(0x80, 0x83))) tryLogin()
                else auxFailed(if (wasPending != 0) wasPending else cmd, now)
                return emptyList()
            }
            return when (cmd) {
                3 -> {
                    if (wasPending == 4 || wasPending == 5) {
                        auxFailed(wasPending, now)
                    } else if (wasPending != 0) {
                        command = if (now >= skipAuxUntil) 4 else 3
                    }
                    val r = ReadOnlyBms.JBD.decode(frame) ?: return emptyList()
                    listOf(r.copy(cells = cells.takeIf { now - cellsAt < 5000 }.orEmpty(),
                        details = r.details + listOfNotNull(model?.let { "型号" to it }).toMap()))
                }
                4 -> {
                    if (d.u(3) in 2..64 && d.u(3) % 2 == 0) {
                        auxFailures = 0
                        skipAuxUntil = Long.MIN_VALUE
                        cells = (4 until length - 3 step 2).map { d.be(it).takeIf { raw -> raw in 500..6000 }?.div(1000.0) }
                        cellsAt = now
                        command = if (!modelChecked && model == null) 5 else 3
                    } else {
                        auxFailed(4, now)
                    }
                    emptyList()
                }
                else -> {
                    modelChecked = true
                    command = 3
                    if (d.u(3) > 0) model = d.text(4, d.u(3))
                    emptyList()
                }
            }
        }
        return emptyList()
    }

    private fun discard(count: Int) { buffer = buffer.copyOfRange(count, buffer.size) }

    private fun tryLogin() {
        if (password.length == 6 && password.all { it in ' '..'~' } && !triedLogin && !authenticated) {
            triedLogin = true
            command = 0x15
        } else command = 3
    }

    private fun loginSucceeded() {
        authenticated = true
        command = 3
    }

    private fun retryLegacy() {
        if (address == null || legacy) {
            rejectLogin()
        } else {
            legacy = true
            command = 0x15
        }
    }

    private fun rejectLogin() {
        halted = true
        error = "嘉佰达登录失败，请核对设备密码和旧模块的真实 MAC"
    }
}

