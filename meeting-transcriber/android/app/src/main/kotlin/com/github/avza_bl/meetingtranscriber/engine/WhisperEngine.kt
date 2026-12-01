package com.github.avza_bl.meetingtranscriber.engine

import com.github.avza_bl.meetingtranscriber.core.DecodedSegment
import com.github.avza_bl.meetingtranscriber.core.LanguageProbability
import com.github.avza_bl.meetingtranscriber.core.LanguageRule
import com.github.avza_bl.meetingtranscriber.core.MadeUpRules
import com.github.avza_bl.meetingtranscriber.core.SampleSpan
import com.github.avza_bl.meetingtranscriber.core.VoiceDetection
import java.io.Closeable
import java.io.File
import java.io.IOException
import java.util.concurrent.locks.ReentrantLock

/** The engine's name and version: the engine note, phone.json "engine" and the speed check's key. */
const val ENGINE_NAME = "whisper.cpp 1.9.6"

/** The voice detector's name, recorded in the engine note only (spec 1.5: the screens never show it). */
const val VAD_NAME = "Silero VAD 6.2.0"

/** The engine note's engine part. */
const val ENGINE_NOTE = "$ENGINE_NAME, $VAD_NAME"

/**
 * whisper.cpp through [WhisperNative]: one loaded speech model and the Silero voice detector. Not thread-safe: the
 * [EngineHolder] lease gives it to one user at a time. Call [WhisperNative.load] first.
 */
class WhisperEngine private constructor(
    val modelId: String,
    @Volatile private var handle: Long,
    private var vad: Long,
    val threads: Int,
) : SpeechEngine, VoiceDetector, Closeable {
    private val codes: List<String> = WhisperNative.languageCodes().toList()

    override fun languages(samples: FloatArray): List<LanguageProbability> {
        if (samples.isEmpty()) return emptyList()
        val p = WhisperNative.detect(live(), samples, threads)
        // The model's own languages, the first codes in id order: a 99-language model has no "yue" (the last).
        if (p.isEmpty() || p.size > codes.size) return emptyList()
        return LanguageRule.probabilities(codes.take(p.size), p)
    }

    override fun decode(samples: FloatArray, language: String): List<DecodedSegment> {
        if (samples.isEmpty()) return emptyList()
        return segments(WhisperNative.decode(live(), samples, language, threads).toList())
    }

    override fun spans(samples: FloatArray, options: VoiceDetection): List<SampleSpan> {
        if (samples.isEmpty()) return emptyList()
        val v = vad.takeIf { it != 0L } ?: throw IllegalStateException("the voice detector is closed")
        val s = WhisperNative.vadSpans(v, samples, options.threshold.toFloat(), options.minSpeechMs, options.minSilenceMs,
                                       options.maxSpeechS.toFloat(), options.padMs)
            ?: throw IOException("the voice detector failed")
        return toSpans(s, samples.size.toLong())
    }

    /** [WhisperNative.abort] on this model: [EngineHolder.Lease.abort] calls it while the lease is open. */
    internal fun abort(on: Boolean) {
        val h = handle
        if (h != 0L) WhisperNative.abort(h, on)
    }

    private fun live(): Long = handle.takeIf { it != 0L } ?: throw IllegalStateException("the model is closed")

    override fun close() {
        if (handle != 0L) WhisperNative.free(handle)
        if (vad != 0L) WhisperNative.vadFree(vad)
        handle = 0
        vad = 0
    }

    companion object {
        /** Loads a model file and the voice detector; throws IOException when either does not load. */
        fun open(modelId: String, model: File, vadModel: File, threads: Int): WhisperEngine {
            val h = WhisperNative.init(model.path, threads)
            if (h == 0L) throw IOException("the model ${model.name} did not load")
            val v = WhisperNative.vadInit(vadModel.path, threads)
            if (v == 0L) {
                WhisperNative.free(h)
                throw IOException("the voice detector ${vadModel.name} did not load")
            }
            return WhisperEngine(modelId, h, v, threads)
        }

        /** whisper.cpp's segments as the core's: the window's mean log-probability and temperature as they come, the
         *  compression ratio of the window's whole text, as faster-whisper gives every segment of a window
         *  (transcribe.py:1468-1469). The native side reports both values per 30 s window, so segments in a row with
         *  the same pair belong to one window. */
        fun segments(native: List<Segment>): List<DecodedSegment> {
            val out = ArrayList<DecodedSegment>(native.size)
            var k = 0
            while (k < native.size) {
                var j = k + 1
                while (j < native.size && native[j].avgLogprob == native[k].avgLogprob &&
                    native[j].temperature == native[k].temperature) j++
                val window = native.subList(k, j)
                val ratio = MadeUpRules.windowCompressionRatio(window.map { it.text })
                for (s in window) {
                    out.add(DecodedSegment(s.t0, s.t1, s.text, s.avgLogprob.toDouble(), s.temperature.toDouble(), ratio))
                }
                k = j
            }
            return out
        }

        /** [s0, e0, s1, e1, ...] in samples as sample spans within [0, total). */
        fun toSpans(samples: IntArray, total: Long): List<SampleSpan> {
            val out = ArrayList<SampleSpan>(samples.size / 2)
            var i = 0
            while (i + 1 < samples.size) {
                val a = samples[i].toLong().coerceIn(0, total)
                val b = samples[i + 1].toLong().coerceIn(0, total)
                if (b > a) out.add(SampleSpan(a, b))
                i += 2
            }
            return out
        }
    }
}

/**
 * One speech model in memory at a time, given to one user at a time (a job, the live worker, the speed check). A
 * lease for another model frees the loaded one first. The lock is fair, so a waiting live recording gets the engine
 * as soon as the job ahead of it lets go.
 */
class EngineHolder(
    private val modelFile: (String) -> File,
    private val vadFile: () -> File,
    private val threads: () -> Int,
) : EngineProvider {
    private val lock = ReentrantLock(true)
    private var loaded: WhisperEngine? = null

    inner class Lease internal constructor(val whisper: WhisperEngine, override val loadS: Double) : EngineLease {
        private var open = true
        override val engine: SpeechEngine get() = whisper
        override val detector: VoiceDetector get() = whisper

        /**
         * Stops this lease's decode under way at whisper.cpp's next check, and its later decodes at once
         * (CancellationException): a cancelled job lets go of the engine within moments. Any thread; nothing once the
         * lease is closed, so the next user's decodes are not touched.
         */
        @Synchronized
        fun abort() {
            if (open) whisper.abort(true)
        }

        @Synchronized
        override fun close() {
            if (open) {
                open = false
                whisper.abort(false)
                lock.unlock()
            }
        }
    }

    /** Waits for the engine and loads [modelId] if another is loaded. Close the lease when done. */
    override fun lease(modelId: String): Lease {
        lock.lockInterruptibly()
        try {
            val current = loaded
            if (current != null && current.modelId == modelId) {
                current.abort(false)                                 // cleared by the last close already
                return Lease(current, 0.0)
            }
            current?.close()
            loaded = null
            val started = monotonicSeconds()
            val engine = WhisperEngine.open(modelId, modelFile(modelId), vadFile(), threads())
            loaded = engine
            return Lease(engine, monotonicSeconds() - started)
        } catch (e: Throwable) {
            lock.unlock()
            throw e
        }
    }

    /** Frees the loaded model (memory), waiting for its user. */
    override fun unload() {
        lock.lock()
        try {
            loaded?.close()
            loaded = null
        } finally {
            lock.unlock()
        }
    }

    val isBusy: Boolean get() = lock.isLocked
}
