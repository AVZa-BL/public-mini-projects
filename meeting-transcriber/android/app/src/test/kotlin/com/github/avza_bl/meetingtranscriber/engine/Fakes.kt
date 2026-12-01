package com.github.avza_bl.meetingtranscriber.engine

import com.github.avza_bl.meetingtranscriber.core.DecodedSegment
import com.github.avza_bl.meetingtranscriber.core.LanguageProbability
import com.github.avza_bl.meetingtranscriber.core.MadeUpRules
import com.github.avza_bl.meetingtranscriber.core.RegexEngine
import com.github.avza_bl.meetingtranscriber.core.SampleSpan
import com.github.avza_bl.meetingtranscriber.core.SpeedContract
import com.github.avza_bl.meetingtranscriber.core.VoiceDetection
import java.io.File
import java.nio.file.Files

/** The shared files the tests read (the build sets mt.shared to meeting-transcriber/shared). */
object Shared {
    val dir = File(System.getProperty("mt.shared") ?: error("system property mt.shared is not set"))
    val rules: MadeUpRules by lazy { MadeUpRules.read(File(dir, "made_up.json"), RegexEngine.JVM) }
    val contract: SpeedContract by lazy { SpeedContract.read(File(dir, "speed_contract.json")) }

    fun temp(): File = Files.createTempDirectory("mt-app-test").toFile().also { it.deleteOnExit() }
}

/**
 * Synthetic speech: a stretch of samples of one value stands for a language (0.1 en, 0.2 de, 0.3 ru, 0.4 fr), zero is
 * silence. [FakeVoiceDetector] finds the stretches, [FakeEngine] "recognises" the value and "decodes" a sentence.
 */
object Speech {
    val codes = mapOf(1 to "en", 2 to "de", 3 to "ru", 4 to "fr")
    const val RATE = 16000

    /** Stretches of (language code or null for silence, seconds). */
    fun audio(vararg parts: Pair<String?, Double>): FloatArray {
        val out = ArrayList<Float>()
        for ((lang, seconds) in parts) {
            val v = lang?.let { l -> codes.entries.first { it.value == l }.key / 10f } ?: 0f
            repeat((seconds * RATE).toInt()) { out.add(v) }
        }
        return out.toFloatArray()
    }

    fun langOf(v: Float): String? = codes[Math.round(v * 10)]
}

class FakeVoiceDetector : VoiceDetector {
    var calls = 0

    override fun spans(samples: FloatArray, options: VoiceDetection): List<SampleSpan> {
        calls++
        val gap = options.minSilenceMs.toLong() * Speech.RATE / 1000
        val raw = ArrayList<SampleSpan>()
        var k = 0
        while (k < samples.size) {
            if (samples[k] == 0f) {
                k++
                continue
            }
            val start = k
            while (k < samples.size && samples[k] != 0f) k++
            raw.add(SampleSpan(start.toLong(), k.toLong()))
        }
        val merged = ArrayList<SampleSpan>()
        for (s in raw) {
            val last = merged.lastOrNull()
            if (last != null && s.start - last.end < gap) merged[merged.size - 1] = SampleSpan(last.start, s.end) else merged.add(s)
        }
        // Speech longer than max_speech is cut, as the VAD does.
        val max = options.maxSpeechS.toLong() * Speech.RATE
        return merged.flatMap { s ->
            generateSequence(s.start) { it + max }.takeWhile { it < s.end }.map { SampleSpan(it, minOf(it + max, s.end)) }.toList()
        }.filter { it.end - it.start >= options.minSpeechMs.toLong() * Speech.RATE / 1000 }
    }
}

/** Recognises the language of the stretch's value and decodes "Sentence in <lang>." (or the texts it is told to). */
class FakeEngine(
    private val texts: Map<String, String> = emptyMap(),
    private val failOn: Set<String> = emptySet(),
) : SpeechEngine {
    val decoded = ArrayList<String>()
    var detections = 0

    override fun languages(samples: FloatArray): List<LanguageProbability> {
        detections++
        val counts = samples.filter { it != 0f }.groupingBy { Speech.langOf(it) }.eachCount()
        val top = counts.maxByOrNull { it.value }?.key ?: return emptyList()
        return Speech.codes.values.map { LanguageProbability(it, if (it == top) 0.996 else 0.001) }.sortedByDescending { it.p }
    }

    override fun decode(samples: FloatArray, language: String): List<DecodedSegment> {
        decoded.add(language)
        if (language in failOn) throw IllegalStateException("cannot decode $language")
        val first = samples.indexOfFirst { it != 0f }
        if (first < 0) return emptyList()
        val last = samples.indexOfLast { it != 0f } + 1
        val text = texts[language] ?: "Sentence in $language."
        return listOf(DecodedSegment(first.toDouble() / Speech.RATE, last.toDouble() / Speech.RATE, " $text", -0.2, 0.0, 1.1))
    }
}
