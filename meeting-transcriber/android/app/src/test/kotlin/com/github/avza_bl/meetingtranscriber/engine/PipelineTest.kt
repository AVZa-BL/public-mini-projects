package com.github.avza_bl.meetingtranscriber.engine

import com.github.avza_bl.meetingtranscriber.core.ChunkCheckpoint
import com.github.avza_bl.meetingtranscriber.core.DecodedSegment
import com.github.avza_bl.meetingtranscriber.core.Granularity
import com.github.avza_bl.meetingtranscriber.core.LanguageProbability
import com.github.avza_bl.meetingtranscriber.core.MeetingState
import com.github.avza_bl.meetingtranscriber.core.PauseReason
import com.github.avza_bl.meetingtranscriber.core.PhoneState
import com.github.avza_bl.meetingtranscriber.core.Transcript
import com.github.avza_bl.meetingtranscriber.core.TranscriptLine
import java.util.concurrent.CancellationException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/** The pipeline (decode_chunk and transcribe_lines) with a fake engine and voice detector, and the real filter. */
class PipelineTest {
    private val rules = Shared.rules

    private fun pipeline(engine: SpeechEngine, settings: TranscribeSettings = TranscribeSettings.of(emptyList(), "auto")) =
        Pipeline(ChunkDecoder(engine, FakeVoiceDetector(), rules, settings), "ggml-tiny-q5_1.bin")

    /** The speed-check clip's shape: three 9 s stretches, each followed by 1 s of silence. */
    private val clip = Speech.audio("en" to 9.0, null to 1.0, "de" to 9.0, null to 1.0, "ru" to 9.0, null to 1.0)

    @Test
    fun threeLanguagesGiveThreeChunksTaggedInOrder() {
        val engine = FakeEngine()
        val written = ArrayList<ChunkCheckpoint>()
        val progress = ArrayList<PipelineProgress>()
        val lines = pipeline(engine).run(MemoryAudio(clip), checkpoint = { written.add(it) }, progress = { progress.add(it) })
        assertEquals(listOf("en", "de", "ru"), lines.filter { it.isSpeech }.map { it.lang })
        assertEquals(listOf(0.0, 10.0, 20.0), lines.filter { it.isSpeech }.map { it.t })
        assertEquals(
            "[00:00:00] [en] Sentence in en.\n[00:00:10] [de] Sentence in de.\n[00:00:20] [ru] Sentence in ru.\n",
            Transcript.render(lines),
        )
        assertEquals(3, written.size)
        assertEquals(listOf(0L, 160000L, 320000L), written.map { it.a })
        assertTrue(written.all { it.model == "ggml-tiny-q5_1.bin" })
        assertEquals(3, progress.last().chunksDone)
        assertEquals(1.0, progress.last().fraction, 0.0)
        assertEquals(27.0, progress.last().decodedS, 1e-9)
        // The engine's values are used by the screen and never kept on a line.
        assertTrue(lines.all { it.logprob == null && it.temperature == null && it.compression == null })
    }

    @Test
    fun finishedChunksAreReusedAndOnlyTheRestIsDecoded() {
        val first = FakeEngine()
        val written = ArrayList<ChunkCheckpoint>()
        pipeline(first).run(MemoryAudio(clip), checkpoint = { written.add(it) })
        val again = FakeEngine()
        val lines = pipeline(again).run(MemoryAudio(clip), resume = written.take(2), checkpoint = { written.add(it) })
        assertEquals(listOf("ru"), again.decoded)                // the first two chunks came from the checkpoint
        assertEquals(listOf("en", "de", "ru"), lines.filter { it.isSpeech }.map { it.lang })
    }

    @Test
    fun aLiveRunsChunksAreKeptAndTheTailIsCutAfterThem() {
        // The live worker cut its chunks differently (one ends at 12 s): the job keeps them and cuts from 12 s on.
        val live = listOf(
            ChunkCheckpoint(0, 12 * 16000L, "ggml-tiny-q5_1.bin", listOf(TranscriptLine.speech(0.0, "en", 1.0, "Live line.", end = 9.0))),
        )
        val engine = FakeEngine()
        val lines = pipeline(engine).run(MemoryAudio(clip), resume = live)
        assertEquals("Live line.", lines.first { it.isSpeech }.text)
        assertEquals(listOf("de", "ru"), engine.decoded)
    }

    @Test
    fun aFailedChunkIsANoteAndTheOthersStay() {
        val engine = FakeEngine(failOn = setOf("de"))
        val lines = pipeline(engine).run(MemoryAudio(clip))
        assertEquals(listOf("en", "ru"), lines.filter { it.isSpeech }.map { it.lang })
        val note = lines.single { it.isNote }
        assertEquals("chunk failed (IllegalStateException: cannot decode de)", note.note)
        assertEquals(10.0, note.t)
    }

    @Test
    fun everyChunkFailingFailsTheJob() {
        val engine = FakeEngine(failOn = setOf("en", "de", "ru"))
        assertThrows(EveryChunkFailedException::class.java) { pipeline(engine).run(MemoryAudio(clip)) }
    }

    @Test
    fun aRunWhereEveryChunkFailedIsDecodedAgainWhenContinued() {
        // The job fails and keeps its checkpoints, each one "chunk failed" note; Continue decodes every chunk again
        // (mt.py's Checkpoint.is_failure), instead of a "done" transcript of failure notes.
        val written = ArrayList<ChunkCheckpoint>()
        assertThrows(EveryChunkFailedException::class.java) {
            pipeline(FakeEngine(failOn = setOf("en", "de", "ru"))).run(MemoryAudio(clip), checkpoint = { written.add(it) })
        }
        assertEquals(3, written.size)
        assertTrue(written.all { Pipeline.isFailure(it.lines) })
        val again = FakeEngine()
        val lines = pipeline(again).run(MemoryAudio(clip), resume = written)
        assertEquals(listOf("en", "de", "ru"), again.decoded)
        assertEquals(listOf("en", "de", "ru"), lines.filter { it.isSpeech }.map { it.lang })
        assertTrue(lines.none { it.isNote })
        // Still failing when continued: the job fails again, the guard counts the chunks decoded again.
        assertThrows(EveryChunkFailedException::class.java) {
            pipeline(FakeEngine(failOn = setOf("en", "de", "ru"))).run(MemoryAudio(clip), resume = written)
        }
    }

    @Test
    fun aFailedChunkBetweenFinishedOnesIsDecodedAgainInItsPlace() {
        // As after a live recording whose middle chunk failed: the chunks around it are reused, it is decoded again.
        val written = ArrayList<ChunkCheckpoint>()
        pipeline(FakeEngine(failOn = setOf("de"))).run(MemoryAudio(clip), checkpoint = { written.add(it) })
        val again = FakeEngine()
        val rewritten = ArrayList<ChunkCheckpoint>()
        val lines = pipeline(again).run(MemoryAudio(clip), resume = written, checkpoint = { rewritten.add(it) })
        assertEquals(listOf("de"), again.decoded)
        assertEquals(listOf("en", "de", "ru"), lines.filter { it.isSpeech }.map { it.lang })
        assertEquals(listOf(160000L), rewritten.map { it.a })
        assertTrue(lines.none { it.isNote })
    }

    @Test
    fun aLanguageTheModelLacksFailsItsChunkButNotAnUnsureChunksSecondTry() {
        // A 99-language model has no "yue": the engine refuses it (IllegalArgumentException), as WhisperEngine does.
        class NoCantonese(private val enP: Double) : SpeechEngine {
            val decoded = ArrayList<String>()
            override fun languages(samples: FloatArray) =
                listOf(LanguageProbability("en", enP), LanguageProbability("zh", 1 - enP)).sortedByDescending { it.p }
            override fun decode(samples: FloatArray, language: String): List<DecodedSegment> {
                decoded.add(language)
                if (language == "yue") throw IllegalArgumentException("the model has no language \"yue\"")
                return FakeEngine().decode(samples, language)
            }
        }
        val audio = Speech.audio("en" to 6.0, null to 1.0)
        // Cantonese and English spoken, English unsure (0.4 < LOW_CONF): the second try in yue decodes nothing, and
        // the English decode stands.
        val unsure = NoCantonese(0.4)
        val lines = pipeline(unsure, TranscribeSettings.of(listOf("en", "yue"), "auto")).run(MemoryAudio(audio))
        assertEquals(listOf("en", "yue"), unsure.decoded)
        assertEquals(listOf("en"), lines.filter { it.isSpeech }.map { it.lang })
        // Cantonese the one language spoken: the chunk fails with a note, it is not decoded with another token.
        assertThrows(EveryChunkFailedException::class.java) {
            pipeline(NoCantonese(0.9), TranscribeSettings.of(listOf("yue"), "auto")).run(MemoryAudio(audio))
        }
    }

    @Test
    fun aDecodeStoppedByTheCancelIsNotRecorded() {
        // The engine's abort ends the decode under way with a CancellationException: the run stops, nothing is written.
        val cancel = Cancel()
        val written = ArrayList<ChunkCheckpoint>()
        val engine = object : SpeechEngine by FakeEngine() {
            override fun decode(samples: FloatArray, language: String): List<DecodedSegment> {
                if (language == "de") {
                    cancel.cancel("test")
                    throw CancellationException("the decoding was stopped")
                }
                return FakeEngine().decode(samples, language)
            }
        }
        assertThrows(CancellationException::class.java) {
            pipeline(engine).run(MemoryAudio(clip), checkpoint = { written.add(it) }, cancel = cancel)
        }
        assertEquals(listOf(0L), written.map { it.a })
    }

    @Test
    fun aCancelRunsItsHooksAndTheCutChecksIt() {
        val cancel = Cancel()
        var calls = 0
        cancel.onCancel { calls++ }
        assertEquals(0, calls)
        cancel.cancel("test")
        assertEquals(1, calls)
        cancel.onCancel { calls++ }                            // registered late: runs at once
        assertEquals(2, calls)
        assertThrows(CancellationException::class.java) {
            Chunks.cut(MemoryAudio(clip), 0, Granularity.NORMAL, FakeVoiceDetector(), cancel)
        }
    }

    @Test
    fun aCancelStopsBeforeTheNextChunkAndTheChunkIsNotRecorded() {
        val cancel = Cancel()
        val written = ArrayList<ChunkCheckpoint>()
        val engine = object : SpeechEngine by FakeEngine() {
            override fun decode(samples: FloatArray, language: String) =
                FakeEngine().decode(samples, language).also { if (language == "de") cancel.cancel("test") }
        }
        assertThrows(CancellationException::class.java) {
            pipeline(engine).run(MemoryAudio(clip), checkpoint = { written.add(it) }, cancel = cancel)
        }
        assertEquals(listOf(0L), written.map { it.a })
    }

    @Test
    fun whatWhisperMakesUpOnNoiseIsLeftOutWithANote() {
        // In the phone's own recording a published video's outro goes by its text (context "recording").
        val engine = FakeEngine(texts = mapOf("de" to "Untertitel im Auftrag des ZDF, 2020"))
        val lines = pipeline(engine).run(MemoryAudio(clip))
        assertEquals(listOf("en", "ru"), lines.filter { it.isSpeech }.map { it.lang })
        val note = lines.last()
        assertEquals(Transcript.madeUpNote(1), note.note)
        assertEquals(30.0, note.t)
    }

    @Test
    fun aLineSaidAgainAndAgainIsMarkedDoubtfulAndKeptWithANote() {
        // The same words 10 s apart, 3 times in a minute: a copy and repeated (mark_doubt). Kept, greyed and marked.
        val same = "We meet on Monday then."
        val engine = FakeEngine(texts = mapOf("en" to same, "de" to same, "ru" to same))
        val lines = pipeline(engine).run(MemoryAudio(clip))
        val spoken = lines.filter { it.isSpeech }
        assertEquals(listOf(listOf("repeated"), listOf("copy", "repeated"), listOf("copy", "repeated")), spoken.map { it.doubt })
        assertEquals(listOf(false, true, true), spoken.map { it.doubtful })
        val note = lines.last()
        assertEquals(Transcript.doubtNote(2), note.note)
        assertEquals(30.0, note.t)
        assertTrue(Transcript.render(lines).contains("[00:00:10] [de] [doubtful: copy, repeated] $same\n"))
    }

    @Test
    fun silenceGivesTheNoSpeechNote() {
        val lines = pipeline(FakeEngine()).run(MemoryAudio(Speech.audio(null to 20.0)))
        assertEquals(listOf("No speech was found in audio.wav"), lines.map { it.note })
        assertEquals(20.0, lines.single().t)
    }

    @Test
    fun aChunkWithNoTextIsNotRecognisedAndCounted() {
        val engine = FakeEngine(texts = mapOf("de" to " "))
        val lines = pipeline(engine).run(MemoryAudio(clip))
        assertEquals("speech not recognised for 9 s", lines.first { it.isNote }.note)
        assertEquals("decoded 67 % of the speech found (9 s not recognised)", lines.last().note)
    }

    @Test
    fun oneLanguageSpokenIsForcedWithoutDetection() {
        val engine = FakeEngine()
        val lines = pipeline(engine, TranscribeSettings.of(listOf("de"), "auto")).run(MemoryAudio(clip))
        assertEquals(0, engine.detections)
        assertEquals(listOf("de", "de", "de"), lines.filter { it.isSpeech }.map { it.lang })
        assertTrue(lines.filter { it.isSpeech }.all { it.conf == 1.0 })
        assertEquals(Granularity.NORMAL, TranscribeSettings.of(listOf("de"), "auto").granularity)
    }

    @Test
    fun aMixedChunkIsCutAgainAndEachPieceGetsItsLanguage() {
        // 3 s English and 3 s German with 0.3 s between them: one adaptive chunk (pause 700 ms) that sounds mixed,
        // cut again at the finest pause (200 ms) into two pieces.
        val audio = Speech.audio("en" to 3.0, null to 0.3, "de" to 3.0, null to 1.0)
        val engine = object : SpeechEngine {
            val inner = FakeEngine()
            override fun languages(samples: FloatArray) = inner.languages(samples).let { p ->
                if (samples.count { it != 0f } > 5 * 16000) p.mapIndexed { i, x -> x.copy(p = if (i == 0) 0.6 else 0.4 / 3) } else p
            }
            override fun decode(samples: FloatArray, language: String) = inner.decode(samples, language)
        }
        val lines = pipeline(engine).run(MemoryAudio(audio))
        assertEquals(listOf("en", "de"), lines.filter { it.isSpeech }.map { it.lang })
        assertEquals(listOf(0.0, 3.3), lines.filter { it.isSpeech }.map { it.t })
    }

    @Test
    fun theDocumentHasTheEngineAndMicrophoneNotesFirstAndThePausesAtTheirTimes() {
        val lines = pipeline(FakeEngine()).run(MemoryAudio(clip))
        val phone = PhoneState(
            state = MeetingState.UNFINISHED, created = "2026-11-29T14:05:00+01:00", limitS = 14400.0, recordedS = 30.0,
            pauses = listOf(PhoneState.Pause.of(12.4, 125.0, PauseReason.PHONE_CALL)),
            mic = PhoneState.Mic("UNPROCESSED", false, "Built-in microphone"),
            notes = listOf(Transcript.appClosedNote(29.0)),
        )
        val doc = Pipeline.document(lines, phone, "Google Pixel 8", "ggml-tiny-q5_1.bin", ENGINE_NOTE)
        assertEquals("phone:Google Pixel 8:audio.wav", doc.source)
        assertEquals("ggml-tiny-q5_1.bin", doc.whisper)
        assertEquals(
            listOf(
                "# Transcribed on the phone (Google Pixel 8) with ggml-tiny-q5_1.bin, whisper.cpp 1.9.6, Silero VAD 6.2.0",
                "# Microphone source: UNPROCESSED",
                "[00:00:00] [en] Sentence in en.",
                "[00:00:10] [de] Sentence in de.",
                "# [00:00:12] Paused here for 2 min 5 s (phone call)",
                "[00:00:20] [ru] Sentence in ru.",
                "# [00:00:29] The recording stopped here: the app was closed",
            ),
            Transcript.render(doc.lines).trimEnd('\n').split("\n"),
        )
        assertNull(doc.lines[0].t)
        // mt.py reads it back: parse_transcript keeps every line.
        assertEquals(doc.lines.size, Transcript.parse(Transcript.render(doc.lines)).size)
    }

    @Test
    fun theUnrecognisedNoteIsReadBack() {
        assertEquals(12L, Pipeline.unrecognisedSeconds("speech not recognised for 12 s"))
        assertNull(Pipeline.unrecognisedSeconds("decoded 90 % of the speech found (3 s not recognised)"))
    }
}
