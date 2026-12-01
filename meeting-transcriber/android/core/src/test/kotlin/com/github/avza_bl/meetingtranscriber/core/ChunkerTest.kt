package com.github.avza_bl.meetingtranscriber.core

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/** Chunking against mt.py's constants and answers (core_vectors.json): resolve_granularity, group_spans, looks_mixed;
 *  and the VAD windows of speech_spans. */
class ChunkerTest {
    private val core = Fixtures.core

    @Test
    fun constantsAreMtPys() {
        val k = core["constants"]
        assertEquals(Chunking.RATE, k["rate"].int)
        assertEquals(Chunking.CHUNK_S, k["chunk_s"].int)
        assertEquals(Chunking.MIN_S, k["min_s"].int)
        assertEquals(Chunking.LIVE_CLOSE_S, k["live_close_s"].int)
        assertEquals(Chunking.SPLIT_CONF, k["split_conf"].double)
        assertEquals(Chunking.SPLIT_SECOND, k["split_second"].double)
        assertEquals(Chunking.CHUNK_S, k["vad"]["max_speech_s"].int)
        assertEquals(Chunking.MIN_SPEECH_MS, k["vad"]["min_speech_ms"].int)
        assertEquals(Chunking.VAD_WINDOW_S, k["vad"]["window_s"].int)
        assertEquals(listOf(Chunking.AUTO_ANY_LANGUAGE.id, Chunking.AUTO_SEVERAL_LANGUAGES.id), k["auto_granularity"].strings)
        val table = k["granularity"].obj
        assertEquals(Granularity.entries.map { it.id }.toSet(), table.keys)
        for (g in Granularity.entries) {
            assertEquals(listOf(g.minS, g.pauseMs), table.getValue(g.id).array.map { it.int }, g.id)
            assertEquals(VoiceDetection(g.pauseMs, 250, 30), Chunking.voiceDetection(g))
        }
    }

    @Test
    fun resolveGranularity() {
        val vectors = core["resolve_granularity"].array
        assertEquals(32, vectors.size)
        for (v in vectors) {
            val name = v["granularity"].string
            val spoken = v["languages"].strings
            if (v["error"].bool == true) {
                assertThrows(IllegalArgumentException::class.java, { Chunking.resolveGranularity(name, spoken) }, "$v")
            } else {
                assertEquals(v["result"].string, Chunking.resolveGranularity(name, spoken).id, "$v")
            }
        }
    }

    @Test
    fun groupSpans() {
        val vectors = core["group_spans"].array
        assertEquals(12, vectors.size)
        for (v in vectors) {
            val spans = v["spans"].array.map { SampleSpan(it[0].long!!, it[1].long!!) }
            val got = Chunking.groupSpans(spans, v["rate"].int!!, v["min_s"].int!!, v["max_s"].int!!)
            assertEquals(v["chunks"].array.map { SampleSpan(it[0].long!!, it[1].long!!) }, got, "$v")
        }
    }

    @Test
    fun looksMixed() {
        val vectors = core["looks_mixed"].array
        assertEquals(9, vectors.size)
        for (v in vectors) assertEquals(v["result"].bool, Chunking.looksMixed(probabilities(v["probs"])), "$v")
    }

    @Test
    fun onlyAnAdaptiveChunkWithoutAForcedLanguageIsCutAgain() {
        val mixed = listOf(LanguageProbability("en", 0.9), LanguageProbability("de", 0.1))
        assertTrue(Chunking.shouldRecut(Granularity.ADAPTIVE, null, mixed))
        assertFalse(Chunking.shouldRecut(Granularity.ADAPTIVE, "en", mixed))
        assertFalse(Chunking.shouldRecut(Granularity.NORMAL, null, mixed))
        assertFalse(Chunking.shouldRecut(Granularity.ADAPTIVE, null, listOf(LanguageProbability("en", 0.995))))
    }

    /** A stand-in VAD over a fixed list of speech spans of the whole audio: what of them lies in [from, to), counted
     *  from `from`, cut at the window's end (a span that goes on past it ends there, as the VAD sees it). */
    private fun vad(speech: List<SampleSpan>, calls: MutableList<Pair<Long, Long>>) = { from: Long, to: Long ->
        calls.add(Pair(from, to))
        speech.filter { it.end > from && it.start < to }
            .map { SampleSpan(maxOf(it.start, from) - from, minOf(it.end, to) - from) }
    }

    @Test
    fun speechSpansWalkTheAudioInWindowsAndNeverCutASpan() {
        val r = Chunking.RATE.toLong()
        val window = 10                                        // seconds, so the test stays small
        val speech = listOf(
            SampleSpan(1 * r, 3 * r),                           // inside the first window
            SampleSpan(9 * r, 12 * r),                          // across the first window's end: left to the next one
            SampleSpan(25 * r, 26 * r),
        )
        val calls = ArrayList<Pair<Long, Long>>()
        val got = Chunking.speechSpans(40 * r, 0, 700, window, vad(speech, calls))
        assertEquals(speech, got)
        // The second window starts where the cut span starts; a window after a whole span starts where that span ended
        // (mt.py:2357), one without speech at its end; the last is shorter.
        assertEquals(
            listOf(0L to 10 * r, 9 * r to 19 * r, 12 * r to 22 * r, 22 * r to 32 * r, 26 * r to 36 * r, 36 * r to 40 * r),
            calls,
        )
    }

    @Test
    fun speechSpansKeepSpeechThatFillsAWholeWindow() {
        val r = Chunking.RATE.toLong()
        val speech = listOf(SampleSpan(0, 25 * r))
        val calls = ArrayList<Pair<Long, Long>>()
        val got = Chunking.speechSpans(30 * r, 0, 200, 10, vad(speech, calls))
        // From the window's start to its end: kept as it is, and the next window starts at the end.
        assertEquals(listOf(SampleSpan(0, 10 * r), SampleSpan(10 * r, 20 * r), SampleSpan(20 * r, 25 * r)), got)
        assertEquals(listOf(0L to 10 * r, 10 * r to 20 * r, 20 * r to 30 * r), calls)
    }
}
