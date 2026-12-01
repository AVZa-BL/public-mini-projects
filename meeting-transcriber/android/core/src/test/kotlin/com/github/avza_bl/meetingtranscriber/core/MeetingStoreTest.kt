package com.github.avza_bl.meetingtranscriber.core

import java.io.File
import java.time.Instant
import java.time.ZoneId
import java.time.ZoneOffset
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNotNull
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/** Folder and file names against mt.py's answers (core_vectors.json: data_folder, hour_stamp, claim_stem, check_name),
 *  the name rule, and the phone.json, transcript.json and checkpoint files. */
class MeetingStoreTest {
    private val core = Fixtures.core
    private val utc = ZoneOffset.UTC
    private val time = Instant.ofEpochSecond(1_795_000_000)              // 2026-11-18 11:06:40 UTC

    @Test
    fun dataFolderNames() {
        val vectors = core["data_folder"].array
        assertEquals(7, vectors.size)
        for (v in vectors) assertEquals(v["folder"].string, MeetingFolder.name(v["stamp"].string!!, v["name"].string, v["n"].int!!), v.write())
    }

    @Test
    fun hourStamps() {
        val vectors = core["hour_stamp"].array
        assertEquals(5, vectors.size)
        for (v in vectors) assertEquals(v["hour"].string, MeetingFolder.hourStamp(v["folder"].string!!), v.write())
        // strptime refuses these, and mt.py takes the current hour instead.
        for (bad in listOf("20261322-140512", "20260230-140512", "20261122-246012", "weekly", "2026112-1405120")) {
            assertNull(MeetingFolder.hourStamp(bad), bad)
        }
        assertEquals("24-02-29 23", MeetingFolder.hourStamp("20240229-235900"))
        assertEquals("26-11-18 11", MeetingFolder.hourStamp(time, utc))
        assertEquals("20261118-110640", MeetingFolder.stamp(time, utc))
        assertEquals("2026-11-18T12:06:40+01:00", MeetingFolder.timestamp(time, ZoneId.of("Europe/Berlin")))
        assertEquals("2026-11-18T11:06:40+00:00", MeetingFolder.timestamp(time, utc))
    }

    @Test
    fun claimStem() {
        val vectors = core["claim_stem"].array
        assertEquals(9, vectors.size)
        for (v in vectors) assertEquals(v["result"].string, MeetingFolder.claimStem(v["stem"].string!!, v["existing"].strings), v.write())
    }

    @Test
    fun folderNamesReadBack() {
        assertEquals("weekly call", MeetingFolder.parse("20261129-140500-weekly call")?.second)
        assertEquals("", MeetingFolder.parse("20261129-140500")?.second)
        assertEquals("20261129-140500", MeetingFolder.parse("20261129-140500-recording-2")?.first)
        assertNull(MeetingFolder.parse("notes"))
        assertEquals("recording", MeetingFolder.exportStem("20261129-140500"))
        assertEquals("Встреча", MeetingFolder.exportStem("20261129-140500-Встреча"))
        assertEquals("20261129-140500-weekly.zip", MeetingFolder.zipName("20261129-140500-weekly"))
        assertEquals("weekly.transcript.txt", Transcript.transcriptFileName("weekly"))
    }

    @Test
    fun mtPysNameCheck() {
        val vectors = core["check_name"].array
        assertEquals(10, vectors.size)
        for (v in vectors) assertEquals(v["ok"].bool, MeetingName.acceptedByMt(v["name"].string!!), v.write())
    }

    @Test
    fun thePhonesNameRuleIsStricterThanMtPys() {
        for (good in listOf("weekly", "Встреча 2", "planning_Q4-2026", "会議", "मीटिंग", "", "x".repeat(64))) {
            assertNull(MeetingName.problem(good), good)
            assertTrue(MeetingName.acceptedByMt(good), good)
        }
        for (bad in listOf("a/b", "a:b", "a.b", "a?", "x\ty", "x".repeat(65), "con", "LPT1", "Com9")) {
            assertNotNull(MeetingName.problem(bad), bad)
        }
        assertEquals("weekly", MeetingName.clean("  weekly \n"))
    }

    @Test
    fun phoneJsonRoundTripAndTheFormatExample() {
        val state = PhoneState(
            state = MeetingState.DONE, created = "2026-11-29T14:05:00+01:00", limitS = 14400.0, recordedS = 3601.5,
            spoken = listOf("en", "ru"), translateTo = listOf("English"), model = "ggml-large-v3-turbo-q5_0.bin",
            engine = "whisper.cpp 1.9.6",
            pauses = listOf(PhoneState.Pause.of(1200.0, 125.0, PauseReason.PHONE_CALL)),
            mic = PhoneState.Mic("UNPROCESSED", false, null),
            jobs = listOf(PhoneState.Job("2026-11-29T15:05:12+01:00", "ggml-large-v3-turbo-q5_0.bin", 3601.5, 610.2, "fair")),
        )
        assertEquals(state, PhoneState.parse(state.toJson().write()))
        val noted = state.copy(notes = listOf("[00:20:00] The microphone changed to a headset"))
        assertEquals(noted, PhoneState.parse(noted.toJson().write()))
        // FORMAT.md's example reads (its rtf is the rounded 0.17).
        val example = """
            {"schema": 1, "state": "done",
             "created": "2026-11-29T14:05:00+01:00", "recorded_s": 3601.5, "limit_s": 14400,
             "spoken": ["en", "ru"], "granularity": "auto", "translate_to": ["English"],
             "model": "openai_whisper-large-v3-v20240930_626MB", "engine": "WhisperKit 1.1.1", "live": false,
             "pauses": [{"at_s": 1200.0, "length_s": 125.0, "reason": "phone call"}],
             "mic": {"source": "measurement", "voice_processing": false, "route": "Built-in Microphone"},
             "jobs": [{"started": "2026-11-29T15:05:12+01:00", "model": "openai_whisper-large-v3-v20240930_626MB",
                       "audio_s": 3601.5, "proc_s": 610.2, "rtf": 0.17, "thermal_max": "fair"}]}
        """.trimIndent()
        val read = PhoneState.parse(example)
        assertEquals(0.17, read.jobs[0].rtf)
        assertEquals(PauseReason.PHONE_CALL, PauseReason.fromText(read.pauses[0].reason))
        assertEquals(PhoneState.Mic("measurement", false, "Built-in Microphone"), read.mic)
        assertEquals(14400.0, read.limitS)
        // A file with only the state still reads.
        assertEquals(14400.0, PhoneState.parse("""{"state":"recording"}""").limitS)
    }

    @Test
    fun transcriptJsonHasMtPysShape() {
        val doc = TranscriptDocument(
            TranscriptDocument.phoneSource("Pixel 9"), "ggml-large-v3-turbo-q5_0.bin",
            listOf(
                TranscriptLine.note("Transcribed on the phone (Pixel 9) with ggml-large-v3-turbo-q5_0.bin, whisper.cpp 1.9.6", null),
                TranscriptLine.speech(4.1, "en", 0.98, "Let's start with the budget.", end = 8.9),
                TranscriptLine.speech(9.4, "de", 0.41, "Danke, das passt.", end = 14.0, guess = true),
            ),
        )
        val folder = Fixtures.temporaryFolder()
        val store = MeetingStore(folder)
        assertFalse(store.hasTranscript(folder))
        store.writeTranscript(doc, folder)
        assertTrue(store.hasTranscript(folder))
        assertEquals(doc, store.readTranscript(folder))
        val raw = Json.parse(File(folder, "transcript.json").readText(Charsets.UTF_8))
        assertEquals("phone:Pixel 9:audio.wav", raw["source"].string)
        assertEquals(Json.Obj(emptyMap()), raw["translations"])
        assertEquals(Json.obj("t" to Json.Null, "note" to Json.Str(doc.lines[0].note!!)), raw["lines"][0])
        assertEquals(Json.Bool(true), raw["lines"][2]["guess"])
        assertEquals(setOf("source", "whisper", "lines", "translations"), raw.obj.keys)
        assertEquals(listOf("transcript.json"), folder.list()!!.toList())       // no temporary file is left
    }

    @Test
    fun checkpointsAreKeptPerModel() {
        val folder = Fixtures.temporaryFolder()
        val store = MeetingStore(folder)
        val made = TranscriptLine.speech(31.0, "ru", 0.9, "Продолжение следует...", end = 59.0).copy(madeUp = "a video's outro or channel plug")
        val first = ChunkCheckpoint(0, 480_000, "ggml-base-q5_1.bin", listOf(TranscriptLine.speech(0.5, "en", 0.98, "Hello.", end = 2.0)))
        val second = ChunkCheckpoint(480_000, 960_000, "ggml-base-q5_1.bin", listOf(made))
        val other = ChunkCheckpoint(960_000, 1_000_000, "ggml-tiny-q5_1.bin", emptyList())
        for (c in listOf(second, other, first)) store.writeCheckpoint(c, folder)
        File(folder, "checkpoint/5-6.json").writeText("{")
        assertEquals(listOf(first, second), store.checkpoints(folder, "ggml-base-q5_1.bin"))
        assertEquals(listOf(other), store.checkpoints(folder, "ggml-tiny-q5_1.bin"))
        assertEquals(made.madeUp, store.checkpoints(folder, "ggml-base-q5_1.bin")[1].lines[0].madeUp)
        assertEquals(SampleSpan(480_000, 960_000), ChunkCheckpoint.span("480000-960000.json"))
        assertNull(ChunkCheckpoint.span("x-1.json"))
        assertNull(ChunkCheckpoint.span("2-1.json"))
        store.removeCheckpoints(folder)
        assertEquals(emptyList<ChunkCheckpoint>(), store.checkpoints(folder, "ggml-base-q5_1.bin"))
    }

    @Test
    fun foldersOfOneSecondAreNumberedAsMtPyNumbersThem() {
        val store = MeetingStore(File(Fixtures.temporaryFolder(), "data"))
        val names = listOf("weekly", "weekly", "", "", "weekly").map { store.makeFolder(it, time, utc).name }
        assertEquals(listOf("20261118-110640-weekly", "20261118-110640-weekly-2", "20261118-110640",
                            "20261118-110640-recording-2", "20261118-110640-weekly-3"), names)
        File(store.data, "not a meeting").mkdirs()
        val later = store.makeFolder("later", time.plusSeconds(60), utc)
        assertEquals(later, store.folders().first())
        assertEquals(6, store.folders().size)
    }

    @Test
    fun aRecordingCutShortIsRepairedAtStartUp() {
        val store = MeetingStore(Fixtures.temporaryFolder())
        val cut = store.makeFolder("cut", time, utc)
        store.writePhone(PhoneState(MeetingState.RECORDING, "2026-11-29T14:05:00+01:00", 14400.0), cut)
        File(cut, "audio.wav").writeBytes(WavHeader.make(0) + ByteArray(64_001))
        val done = store.makeFolder("done", time, utc)
        store.writePhone(PhoneState(MeetingState.DONE, "2026-11-29T15:05:00+01:00", 14400.0), done)
        File(done, "audio.wav").writeBytes(WavHeader.make(0) + ByteArray(100))
        val repaired = store.repairInterrupted()
        assertEquals(listOf(cut), repaired.map { it.first })
        assertEquals(2.0, repaired.first().second)
        val audio = File(cut, "audio.wav").readBytes()
        assertEquals(64_000L, WavHeader.parse(audio)?.dataBytes)
        assertEquals(44 + 64_000, audio.size)
        assertEquals(0L, WavHeader.parse(File(done, "audio.wav"))?.dataBytes)
    }
}
