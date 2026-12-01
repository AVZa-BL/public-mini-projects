package com.github.avza_bl.meetingtranscriber.engine

import com.github.avza_bl.meetingtranscriber.core.Chunking
import com.github.avza_bl.meetingtranscriber.core.DecodedSegment
import com.github.avza_bl.meetingtranscriber.core.Granularity
import com.github.avza_bl.meetingtranscriber.core.LanguageProbability
import com.github.avza_bl.meetingtranscriber.core.SampleSpan
import com.github.avza_bl.meetingtranscriber.core.VoiceDetection

// The seam between the pipeline and whisper.cpp. The pipeline, the live track and the speed check use only these
// interfaces (no Android classes), so the JVM tests run them with a fake engine.

/** Whisper: language probabilities and decoding of 16 kHz mono samples. One caller at a time. */
interface SpeechEngine {
    /** Every language's probability, best first; empty when detection failed. */
    fun languages(samples: FloatArray): List<LanguageProbability>

    /** The segments of the samples decoded in [language]; times in seconds from the first sample. */
    fun decode(samples: FloatArray, language: String): List<DecodedSegment>
}

/** The voice detector: speech spans in samples, counted from the first sample given. */
interface VoiceDetector {
    fun spans(samples: FloatArray, options: VoiceDetection): List<SampleSpan>
}

/** A loaded engine, given to one user until closed. */
interface EngineLease : java.io.Closeable {
    val engine: SpeechEngine
    val detector: VoiceDetector

    /** Seconds the model took to load for this lease; 0 when it was loaded already. */
    val loadS: Double
}

/** Hands out the engine with a model loaded, one user at a time ([EngineHolder]; a fake in the tests). */
fun interface EngineProvider {
    fun lease(modelId: String): EngineLease

    /** Frees the loaded model, so the next lease loads it (and times the load). */
    fun unload() {}
}

/** 16 kHz mono audio read by sample range. [sampleCount] may grow (a recording that goes on). */
interface AudioSource {
    val sampleCount: Long

    /** Samples [from, to) as floats in -1..1. */
    fun samples(from: Long, to: Long): FloatArray
}

/** Audio held in memory (the speed-check clip, a chunk). */
class MemoryAudio(private val data: FloatArray) : AudioSource {
    override val sampleCount: Long get() = data.size.toLong()

    override fun samples(from: Long, to: Long): FloatArray =
        data.copyOfRange(from.coerceIn(0, sampleCount).toInt(), to.coerceIn(0, sampleCount).toInt())
}

/** The first [count] samples of another source: what a cut sees of a recording that is still growing. */
class AudioPrefix(private val source: AudioSource, count: Long) : AudioSource {
    override val sampleCount: Long = minOf(count, source.sampleCount)

    override fun samples(from: Long, to: Long): FloatArray = source.samples(from, minOf(to, sampleCount))
}

/** The cancel flag of a job; checked between chunks, and [onCancel] stops the decode under way. */
class Cancel {
    @Volatile
    var cancelled = false
        private set

    @Volatile
    var reason: String? = null
        private set

    private val hooks = java.util.concurrent.CopyOnWriteArrayList<() -> Unit>()

    fun cancel(why: String? = null) {
        reason = why
        cancelled = true
        for (hook in hooks) hook()
    }

    /** Runs [hook] on the cancelling thread when cancelled, or at once when cancelled already (it may run twice). */
    fun onCancel(hook: () -> Unit) {
        hooks.add(hook)
        if (cancelled) hook()
    }

    fun check() {
        if (cancelled) throw java.util.concurrent.CancellationException(reason ?: "cancelled")
    }
}

object Chunks {
    /** cut_chunks (mt.py:2368-2372): the chunks of the audio from sample [start] on, speech spans found by the voice
     *  detector in windows of 600 s (speech_spans) and grouped with the granularity's minimum (group_spans). [cancel]
     *  is checked before each window. */
    fun cut(source: AudioSource, start: Long, granularity: Granularity, detector: VoiceDetector,
            cancel: Cancel? = null): List<SampleSpan> {
        val total = source.sampleCount
        if (start >= total) return emptyList()
        val options = Chunking.voiceDetection(granularity)
        val spans = Chunking.speechSpans(total, start, granularity.pauseMs) { from, to ->
            cancel?.check()
            detector.spans(source.samples(from, to), options)
        }
        return Chunking.groupSpans(spans, minS = granularity.minS)
    }
}
