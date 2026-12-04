package com.example.carwithin

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import android.os.SystemClock
import java.util.Locale

/**
 * Renders a compact, cached BMS telemetry card onto the instrument video canvas.
 * Re-renders the small card bitmap only when the BMS state or freshness changes (~1 Hz).
 */
internal class BmsOverlayRenderer(
    private val stateProvider: () -> AntBmsState,
) {
    private val bitmapPaint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
    private var cachedKey: String? = null
    private var cachedBitmap: Bitmap? = null
    private var lastDrawnKey: String? = null

    @Synchronized
    fun needsRedraw(frameWidth: Int, frameHeight: Int): Boolean {
        val state = stateProvider()
        if (!state.showCard) return lastDrawnKey != null
        val now = SystemClock.elapsedRealtime()
        val sample = state.sample?.takeIf { it.isFresh(now, 8_000L) }
        return buildKey(sample, frameWidth, frameHeight) != lastDrawnKey
    }

    /** Draws the BMS overlay onto [canvas] if enabled. Returns true if the overlay appearance changed. */
    @Synchronized
    fun draw(canvas: Canvas, frameWidth: Int, frameHeight: Int): Boolean {
        val state = stateProvider()
        if (!state.showCard) {
            val changed = lastDrawnKey != null
            lastDrawnKey = null
            return changed
        }
        val now = SystemClock.elapsedRealtime()
        val sample = state.sample?.takeIf { it.isFresh(now, 8_000L) }
        val key = buildKey(sample, frameWidth, frameHeight)
        if (key != cachedKey || cachedBitmap == null) {
            cachedBitmap?.recycle()
            cachedBitmap = renderCard(sample, frameWidth, frameHeight)
            cachedKey = key
        }
        val card = cachedBitmap ?: return false
        val margin = (frameHeight * 0.03f).coerceAtLeast(10f)
        val left = (frameWidth - card.width - margin).coerceAtLeast(margin)
        val top = margin
        canvas.drawBitmap(card, left, top, bitmapPaint)
        val changed = lastDrawnKey != key
        lastDrawnKey = key
        return changed
    }

    @Synchronized
    fun reset() {
        cachedBitmap?.recycle()
        cachedBitmap = null
        cachedKey = null
        lastDrawnKey = null
    }

    private fun buildKey(sample: AntBmsSample?, width: Int, height: Int): String {
        if (sample == null) return "offline:${width}x${height}"
        val r = sample.reading
        val maxT = r.maximumTemperature?.toInt() ?: -999
        val deltaMv = r.cellDelta?.let { (it * 1000.0).toInt() } ?: -1
        return String.format(
            Locale.US,
            "%dx%d|%d|%.1f|%.1f|%d|%.1f|%.1f|%d|%d|%b",
            width, height, r.stateOfCharge, r.voltage, r.current, r.power,
            r.remainingAh, r.capacityAh, maxT, deltaMv, r.hasAlarm,
        )
    }

    private fun renderCard(sample: AntBmsSample?, frameWidth: Int, frameHeight: Int): Bitmap {
        val scale = (frameHeight / 480f).coerceIn(0.6f, 2.2f)
        val cardW = (248f * scale).toInt().coerceAtMost((frameWidth * 0.45f).toInt().coerceAtLeast(140))
        val cardH = (92f * scale).toInt().coerceAtLeast(56)
        val bmp = Bitmap.createBitmap(cardW, cardH, Bitmap.Config.ARGB_8888)
        val c = Canvas(bmp)

        val radius = 14f * scale
        val bgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.argb(205, 12, 18, 30)
            style = Paint.Style.FILL
        }
        val borderPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = if (sample?.reading?.hasAlarm == true) Color.argb(230, 255, 82, 82) else Color.argb(140, 120, 160, 220)
            style = Paint.Style.STROKE
            strokeWidth = 1.6f * scale
        }
        val rect = RectF(1f * scale, 1f * scale, cardW - 1f * scale, cardH - 1f * scale)
        c.drawRoundRect(rect, radius, radius, bgPaint)
        c.drawRoundRect(rect, radius, radius, borderPaint)

        val padX = 12f * scale
        if (sample == null) {
            val titlePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = Color.argb(235, 220, 230, 245)
                textSize = 18f * scale
                typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
            }
            val subPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = Color.argb(180, 170, 185, 205)
                textSize = 13f * scale
            }
            c.drawText("ANT BMS", padX, 34f * scale, titlePaint)
            c.drawText("等待实时数据…", padX, 62f * scale, subPaint)
            return bmp
        }

        val r = sample.reading
        val socColor = when {
            r.hasAlarm || r.stateOfCharge <= 15 -> Color.rgb(255, 92, 92)
            r.stateOfCharge <= 30 -> Color.rgb(255, 184, 77)
            else -> Color.rgb(74, 222, 128)
        }
        val socPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = socColor
            textSize = 30f * scale
            typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
        }
        val primaryPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            textSize = 16f * scale
            typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
        }
        val secondaryPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.argb(215, 196, 212, 232)
            textSize = 13f * scale
        }

        val socText = "${r.stateOfCharge}%"
        c.drawText(socText, padX, 38f * scale, socPaint)

        val rightColX = padX + 86f * scale
        val line1 = String.format(Locale.US, "%.1fV  %+.1fA", r.voltage, r.current)
        c.drawText(line1, rightColX, 26f * scale, primaryPaint)

        val powerW = if (r.power != 0) "${r.power}W" else String.format(Locale.US, "%.0fW", r.voltage * r.current)
        val tempText = r.maximumTemperature?.let { String.format(Locale.US, "%.0f°C", it) } ?: "--°C"
        c.drawText("$powerW · $tempText", rightColX, 46f * scale, secondaryPaint)

        val ahText = if (r.capacityAh > 0.1) {
            String.format(Locale.US, "%.1f/%.0fAh", r.remainingAh, r.capacityAh)
        } else {
            ""
        }
        val deltaText = r.cellDelta?.let { String.format(Locale.US, "压差 %dmV", (it * 1000.0).toInt()) } ?: ""
        val bottomLine = listOf(ahText, deltaText).filter { it.isNotEmpty() }.joinToString("  ·  ")
        if (bottomLine.isNotEmpty()) {
            c.drawText(bottomLine, padX, 76f * scale, secondaryPaint)
        }
        return bmp
    }
}
