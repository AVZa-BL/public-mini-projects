package com.github.avza_bl.meetingtranscriber.audio

import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.roundToInt
import kotlin.math.sin

/**
 * 48 kHz to 16 kHz for a phone whose microphone does not open at 16 kHz: a windowed-sinc low-pass (cut-off 7.2 kHz,
 * Blackman window, 63 taps) and every third sample kept. Keeps its state between blocks. Not thread-safe.
 */
class Decimator3 {
    private val taps: FloatArray = FloatArray(TAPS) { k ->
        val m = k - (TAPS - 1) / 2.0
        val fc = 7200.0 / 48000.0
        val sinc = if (m == 0.0) 2 * fc else sin(2 * PI * fc * m) / (PI * m)
        val window = 0.42 - 0.5 * cos(2 * PI * k / (TAPS - 1)) + 0.08 * cos(4 * PI * k / (TAPS - 1))
        (sinc * window).toFloat()
    }.also { t ->
        val sum = t.sum()
        for (k in t.indices) t[k] /= sum
    }
    private val history = FloatArray(TAPS)
    private var filled = 0
    private var phase = 0

    /** The 16 kHz samples of a block of 48 kHz samples ([count] of [input]). */
    fun process(input: ShortArray, count: Int): ShortArray {
        val out = ShortArray(count / 3 + 1)
        var n = 0
        for (k in 0 until count) {
            System.arraycopy(history, 1, history, 0, TAPS - 1)
            history[TAPS - 1] = input[k].toFloat()
            if (filled < TAPS) filled++
            phase = (phase + 1) % 3
            if (phase == 0) {
                var acc = 0f
                for (j in 0 until TAPS) acc += taps[j] * history[j]
                out[n++] = acc.roundToInt().coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt()).toShort()
            }
        }
        return out.copyOf(n)
    }

    companion object {
        const val TAPS = 63
    }
}
