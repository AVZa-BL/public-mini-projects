package com.github.avza_bl.meetingtranscriber.core

// How speech is cut into chunks before each language decision: the constants of mt.py:22-38, resolve_granularity
// (mt.py:45-52), group_spans (mt.py:1287-1295), the voice detection settings and windows of speech_spans
// (mt.py:2332-2365), and the adaptive re-cut decision, looks_mixed (mt.py:3462-3467) as decode_chunk uses it
// (mt.py:4054-4060).

/** How finely speech is cut: a chunk closes at the next pause once it is [minS] seconds long, a pause of [pauseMs]
 *  splits speech (mt.py:28-31 GRANULARITY). Adaptive cuts like normal and re-cuts a mixed-sounding chunk at finest. */
enum class Granularity(val id: String, val minS: Int, val pauseMs: Int) {
    COARSE("coarse", 15, 1000),
    NORMAL("normal", 5, 700),
    FINE("fine", 2, 350),
    FINEST("finest", 1, 200),
    ADAPTIVE("adaptive", 5, 700);

    companion object {
        fun fromId(id: String): Granularity? = entries.firstOrNull { it.id == id }
    }
}

/** A stretch of audio in samples, [start, end). */
data class SampleSpan(val start: Long, val end: Long)

/**
 * The voice detection options of one granularity (speech_spans, mt.py:2335-2340). mt.py sets max_speech, min_silence
 * and min_speech; [threshold] and [padMs] are faster-whisper's VadOptions defaults, which mt.py leaves as they are
 * (faster_whisper/vad.py, the same from v1.1.0 to v1.2.1).
 */
data class VoiceDetection(
    val minSilenceMs: Int,
    val minSpeechMs: Int,
    val maxSpeechS: Int,
    val threshold: Double = 0.5,
    val padMs: Int = 400,
)

object Chunking {
    /** mt.py:22-24, 33, 37-38. */
    const val RATE = 16000
    const val CHUNK_S = 30
    const val MIN_S = 5
    const val LIVE_CLOSE_S = 3
    const val SPLIT_CONF = 0.99
    const val SPLIT_SECOND = 0.03

    /** speech_spans: min_speech_duration_ms=250; the audio is read in windows of VAD_WINDOW_S (mt.py:2332). */
    const val MIN_SPEECH_MS = 250
    const val VAD_WINDOW_S = 600

    /** mt.py:32 AUTO_GRANULARITY: with no spoken language given, and with several. */
    val AUTO_ANY_LANGUAGE = Granularity.ADAPTIVE
    val AUTO_SEVERAL_LANGUAGES = Granularity.FINEST

    /** resolve_granularity (mt.py:45-52): null or "auto" gives finest with several spoken languages, normal with one (it
     *  is forced: nothing to detect), adaptive with none; a preset name stays. An unknown name throws. */
    fun resolveGranularity(name: String?, languages: List<String>): Granularity {
        if (name == null || name == "auto") {
            return when {
                languages.size > 1 -> AUTO_SEVERAL_LANGUAGES
                languages.isEmpty() -> AUTO_ANY_LANGUAGE
                else -> Granularity.NORMAL
            }
        }
        return Granularity.fromId(name) ?: throw IllegalArgumentException(
            "unknown granularity '$name'; use auto, " + Granularity.entries.joinToString(", ") { it.id },
        )
    }

    /** The voice detection settings of a granularity: the pause that splits speech is its own. */
    fun voiceDetection(granularity: Granularity) = VoiceDetection(granularity.pauseMs, MIN_SPEECH_MS, CHUNK_S)

    /** group_spans (mt.py:1287-1295): speech spans merged into chunks of minS..maxS seconds, split at pauses. A span
     *  joins the last chunk while that chunk is shorter than minS and the joined chunk stays within maxS. */
    fun groupSpans(spans: List<SampleSpan>, rate: Int = RATE, minS: Int = MIN_S, maxS: Int = CHUNK_S): List<SampleSpan> {
        val chunks = ArrayList<SampleSpan>()
        for (s in spans) {
            val last = chunks.lastOrNull()
            if (last != null && last.end - last.start < minS.toLong() * rate && s.end - last.start <= maxS.toLong() * rate) {
                chunks[chunks.size - 1] = last.copy(end = s.end)
            } else {
                chunks.add(SampleSpan(s.start, s.end))
            }
        }
        return chunks
    }

    /**
     * speech_spans (mt.py:2335-2365): the speech spans of samples [start] to [total] in windows of [windowS] seconds, so
     * a long recording is never given to the VAD whole. [detect] runs the VAD on samples [from, to) and returns spans
     * counted from `from`. A span that reaches a window's end is left to the next window, which starts where that span
     * starts, so no stretch of speech is cut in two.
     */
    inline fun speechSpans(total: Long, start: Long, pauseMs: Int, windowS: Int = VAD_WINDOW_S,
                           detect: (from: Long, to: Long) -> List<SampleSpan>): List<SampleSpan> {
        val spans = ArrayList<SampleSpan>()
        val size = windowS.toLong() * RATE
        var pos = start
        while (pos < total) {
            val end = minOf(total, pos + size)
            var found = detect(pos, end)
            val nextPos: Long
            if (end < total) {
                val margin = (RATE * pauseMs / 1000.0).toLong()
                val whole = found.filter { it.end + margin < end - pos }
                val partial = found.filter { it.end + margin >= end - pos }
                var next = when {
                    partial.isNotEmpty() && partial[0].start > 0 -> {
                        found = whole
                        pos + partial[0].start
                    }
                    partial.isNotEmpty() -> end              // speech from the window's start to its end: kept as it is
                    whole.isNotEmpty() -> pos + whole.last().end
                    else -> end
                }
                if (next <= pos) next = end
                nextPos = next
            } else {
                nextPos = end
            }
            for (sp in found) spans.add(SampleSpan(sp.start + pos, sp.end + pos))
            pos = nextPos
        }
        return spans
    }

    /** looks_mixed (mt.py:3462-3467): whether a chunk's probabilities (best first) suggest more than one language. */
    fun looksMixed(probs: List<LanguageProbability>): Boolean {
        val top = probs.firstOrNull() ?: return false
        val second = if (probs.size > 1) probs[1].p else 0.0
        return top.p < SPLIT_CONF || second > SPLIT_SECOND
    }

    /** decode_chunk (mt.py:4054-4060): an adaptive chunk without a forced language whose probabilities look mixed is
     *  cut again with voice detection at the finest pause and grouped with finest's minimum; when that gives two or more
     *  pieces, each piece gets its own language decision. */
    fun shouldRecut(granularity: Granularity, forced: String?, probs: List<LanguageProbability>): Boolean =
        granularity == Granularity.ADAPTIVE && forced.isNullOrEmpty() && looksMixed(probs)
}
