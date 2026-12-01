package com.github.avza_bl.meetingtranscriber.engine

import com.github.avza_bl.meetingtranscriber.core.ChunkCheckpoint
import com.github.avza_bl.meetingtranscriber.core.Granularity
import com.github.avza_bl.meetingtranscriber.core.SampleSpan
import java.io.Closeable
import java.io.IOException
import java.util.concurrent.CopyOnWriteArrayList
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** A recording that grows: the first [fed] samples of [data] exist so far. */
private class Growing(private val data: FloatArray) : AudioSource {
    @Volatile
    var fed = 0L
    override val sampleCount: Long get() = fed
    override fun samples(from: Long, to: Long) = data.copyOfRange(from.toInt(), minOf(to, fed).toInt())
}

/** mt.py's live cut rule (LiveTrack.cut, mt.py:2427-2457) and the live worker's checkpoints. */
class LiveTest {
    private val rate = 16000L
    private val detector = FakeVoiceDetector()

    @Test
    fun aChunkClosesOnlyAfterAPauseAndAShortOneWaitsForMoreSilence() {
        val data = Speech.audio("en" to 6.0, null to 0.5, null to 3.5, "de" to 2.0, null to 5.0)
        val source = Growing(data)
        val track = LiveTrack(Granularity.NORMAL, source)
        source.fed = 6 * rate                                  // speech up to now, no pause yet
        assertEquals(0, track.cut(false, detector))
        source.fed = (6.5 * rate).toLong()                      // half a second of pause: not enough (700 ms + 0.5 s)
        assertEquals(0, track.cut(false, detector))
        source.fed = (7.3 * rate).toLong()
        assertEquals(1, track.cut(false, detector))
        assertEquals(listOf(SampleSpan(0, 6 * rate)), track.pending)
        // A short stretch (2 s, under normal's 5 s) is held back while the silence after it is shorter than 3 s.
        source.fed = (13.0 * rate).toLong()                     // not yet closed: 700 ms + 0.5 s have not passed
        assertEquals(0, track.cut(false, detector))
        source.fed = (14.5 * rate).toLong()                     // closed, but short and only 2.5 s of silence: held
        assertEquals(0, track.cut(false, detector))
        source.fed = (15.1 * rate).toLong()
        assertEquals(1, track.cut(false, detector))
        assertEquals(SampleSpan(10 * rate, 12 * rate), track.pending.last())
        assertEquals(12 * rate, track.covered)
    }

    @Test
    fun aMinuteWithoutSpeechMovesOn() {
        val source = Growing(Speech.audio(null to 70.0))
        val track = LiveTrack(Granularity.NORMAL, source)
        source.fed = 70 * rate
        assertEquals(0, track.cut(false, detector))
        assertEquals(68 * rate, track.covered)
    }

    @Test
    fun theBacklogCountsFromTheOldestChunkNotDecoded() {
        val source = Growing(Speech.audio("en" to 6.0, null to 4.0))
        val track = LiveTrack(Granularity.NORMAL, source)
        source.fed = 10 * rate
        track.cut(false, detector)
        assertEquals(10.0, track.backlogS, 1e-9)
        track.done(track.next()!!)
        assertEquals(0.0, track.backlogS, 0.0)
    }

    @Test
    fun theWorkerDecodesClosedChunksAndWritesTheirCheckpoints() {
        val data = Speech.audio("en" to 6.0, null to 2.0, "de" to 6.0, null to 2.0)
        val source = Growing(data)
        val track = LiveTrack(Granularity.NORMAL, source)
        val written = CopyOnWriteArrayList<ChunkCheckpoint>()
        val updates = CopyOnWriteArrayList<LiveUpdate>()
        var closed = false
        val worker = LiveWorker(
            track, Shared.rules, "ggml-base-q5_1.bin",
            openDecoder = {
                Pair(ChunkDecoder(FakeEngine(), detector, Shared.rules, TranscribeSettings.of(emptyList(), "auto")),
                     Closeable { closed = true })
            },
            checkpoint = { written.add(it) }, publish = { updates.add(it) }, idleMs = 20,
        )
        worker.start()
        source.fed = data.size.toLong()
        val deadline = System.currentTimeMillis() + 10_000
        while (written.size < 2 && System.currentTimeMillis() < deadline) Thread.sleep(20)
        worker.stop()
        assertTrue(closed)
        assertEquals(listOf(SampleSpan(0, 6 * rate), SampleSpan(8 * rate, 14 * rate)), written.map { SampleSpan(it.a, it.b) })
        assertTrue(written.all { it.model == "ggml-base-q5_1.bin" })
        assertEquals(listOf("en", "de"), updates.last().lines.map { it.lang })
    }

    @Test
    fun aCheckpointThatCannotBeWrittenEndsLiveTranscriptionAndKeepsTheChunksBeforeIt() {
        // The storage fills up during a live recording: the error is reported (no uncaught exception, which would end
        // the app), the worker lets go of the engine, and the checkpoints stay the chunks from the start, so the job
        // after Stop decodes the rest.
        val data = Speech.audio("en" to 6.0, null to 2.0, "de" to 6.0, null to 2.0, "ru" to 6.0, null to 2.0)
        val source = Growing(data)
        val track = LiveTrack(Granularity.NORMAL, source)
        val written = CopyOnWriteArrayList<ChunkCheckpoint>()
        val errors = CopyOnWriteArrayList<Throwable>()
        var closed = false
        val worker = LiveWorker(
            track, Shared.rules, "ggml-base-q5_1.bin",
            openDecoder = {
                Pair(ChunkDecoder(FakeEngine(), detector, Shared.rules, TranscribeSettings.of(emptyList(), "auto")),
                     Closeable { closed = true })
            },
            checkpoint = { if (written.isEmpty()) written.add(it) else throw IOException("No space left on device") },
            publish = {}, onError = { errors.add(it) }, idleMs = 20,
        )
        worker.start()
        source.fed = data.size.toLong()
        val deadline = System.currentTimeMillis() + 10_000
        while (errors.isEmpty() && System.currentTimeMillis() < deadline) Thread.sleep(20)
        Thread.sleep(200)                                       // the third chunk is closed by now, and not decoded
        worker.stop()
        assertTrue(closed)
        assertEquals(1, errors.size)
        assertTrue(errors[0] is IOException)
        assertEquals(listOf(SampleSpan(0, 6 * rate)), written.map { SampleSpan(it.a, it.b) })
    }
}
