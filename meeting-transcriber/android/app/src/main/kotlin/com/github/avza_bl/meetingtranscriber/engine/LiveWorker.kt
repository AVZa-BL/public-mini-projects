package com.github.avza_bl.meetingtranscriber.engine

import com.github.avza_bl.meetingtranscriber.core.ChunkCheckpoint
import com.github.avza_bl.meetingtranscriber.core.Chunking
import com.github.avza_bl.meetingtranscriber.core.Doubt
import com.github.avza_bl.meetingtranscriber.core.Granularity
import com.github.avza_bl.meetingtranscriber.core.MadeUpRules
import com.github.avza_bl.meetingtranscriber.core.OutroTrack
import com.github.avza_bl.meetingtranscriber.core.SampleSpan
import com.github.avza_bl.meetingtranscriber.core.TranscriptLine
import java.io.Closeable
import java.util.concurrent.CancellationException

/**
 * mt.py's LiveTrack (mt.py:2374-2457) for the phone's one track, reading the recording's own audio.wav while it grows:
 * once a stretch of speech is closed (a pause follows it, and the chunk is long enough) it is handed out as a chunk.
 * Used by one thread.
 */
class LiveTrack(val granularity: Granularity, private val source: AudioSource) {
    /** Samples cut into chunks so far. */
    var covered = 0L
        private set
    private val pendingSpans = ArrayDeque<SampleSpan>()
    val pending: List<SampleSpan> get() = pendingSpans.toList()

    /** The end of the last chunk decoded. */
    var decodedEnd = 0L
        private set

    val fed: Long get() = source.sampleCount

    /** How far the live transcript is behind the recording: from the oldest chunk not yet decoded to now, in seconds;
     *  0 when every closed chunk is decoded. */
    val backlogS: Double get() = pendingSpans.firstOrNull()?.let { (fed - it.start).coerceAtLeast(0) / RATE } ?: 0.0

    /** cut (mt.py:2427-2457): closes the chunks that can be closed, speech that ends a pause before the end of what was
     *  fed (everything, when [final]). Returns how many new chunks there are. */
    fun cut(final: Boolean, detector: VoiceDetector): Int {
        val rate = Chunking.RATE.toLong()
        val end = source.sampleCount
        if (end - covered < if (final) rate / 2 else rate * 2) return 0
        var new = Chunks.cut(AudioPrefix(source, end), covered, granularity, detector)
        if (new.isEmpty()) {
            if (!final && end - covered > rate * 60) covered = end - rate * 2   // a minute without speech
            return 0
        }
        if (!final) {
            val keep = end - rate * granularity.pauseMs / 1000 - rate / 2
            val closed = new.filter { it.end <= keep }.toMutableList()
            // The last chunk may still grow when the next span comes (group_spans joins a short chunk with what
            // follows), so a short one is held back while the silence after it is short.
            val last = closed.lastOrNull()
            if (last != null && last == new.last() && last.end - last.start < granularity.minS * rate &&
                end - last.end < Chunking.LIVE_CLOSE_S * rate
            ) closed.removeAt(closed.size - 1)
            new = closed
        }
        val last = new.lastOrNull() ?: return 0
        pendingSpans.addAll(new)
        covered = last.end
        return new.size
    }

    /** The next chunk to decode, or null. */
    fun next(): SampleSpan? = pendingSpans.firstOrNull()

    fun samples(span: SampleSpan): FloatArray = source.samples(span.start, span.end)

    /** The chunk [next] gave is decoded. */
    fun done(span: SampleSpan) {
        if (pendingSpans.firstOrNull() == span) pendingSpans.removeFirst()
        decodedEnd = maxOf(decodedEnd, span.end)
    }

    companion object {
        const val RATE = Chunking.RATE.toDouble()
    }
}

/** What the record screen shows of the live transcript. */
data class LiveUpdate(
    /** The lines decoded so far, without those Whisper made up, with the signs that it may have made them up
     *  (Doubt.mark, worked out again over the whole track each time: a later copy can mark an earlier line). */
    val lines: List<TranscriptLine>,
    val backlogS: Double,
    val chunksDone: Int,
)

/**
 * Decodes the closed chunks of the live track while the recording goes on and writes each to the meeting's
 * checkpoint, so after Stop only the tail is left for the job (mt.py's record --live). An outro that comes again and
 * again is withdrawn from what was shown, and the earlier chunks that held it are written again with the mark
 * (mark_repeated_outros, LiveWorker._record_withdrawn). [openDecoder] is called on the worker's thread and holds the
 * engine until [stop]; the first chunks wait while it loads. A checkpoint that cannot be written ends the worker
 * (onError), and the engine is let go.
 */
class LiveWorker(
    private val track: LiveTrack,
    private val rules: MadeUpRules,
    private val model: String,
    private val openDecoder: () -> Pair<ChunkDecoder, Closeable>,
    private val checkpoint: (ChunkCheckpoint) -> Unit,
    private val publish: (LiveUpdate) -> Unit,
    private val onError: (Throwable) -> Unit = {},
    private val idleMs: Long = 1000,
) {
    @Volatile
    private var stopped = false
    private var thread: Thread? = null
    private val outros = OutroTrack(rules)
    private val spans = ArrayList<SampleSpan>()

    fun start() {
        thread = Thread({ run() }, "live-worker").apply {
            priority = Thread.NORM_PRIORITY
            start()
        }
    }

    /** Ends the loop once the chunk being decoded is done, and waits for it. */
    fun stop() {
        stopped = true
        thread?.interrupt()
        thread?.join()
        thread = null
    }

    private fun run() {
        val (decoder, lease) = try {
            openDecoder()
        } catch (e: InterruptedException) {
            return
        } catch (e: Throwable) {
            onError(e)
            return
        }
        lease.use {
            try {
                while (!stopped) {
                    try {
                        track.cut(false, decoder.detector)
                    } catch (e: Exception) {
                        onError(e)
                    }
                    val span = track.next()
                    if (span == null) {
                        sleepOrStop()
                        continue
                    }
                    step(decoder, span)
                }
            } catch (_: InterruptedException) {
            } catch (_: CancellationException) {
            } catch (e: Exception) {
                // A checkpoint that could not be written (the storage is full): live transcription ends here, so the
                // checkpoints stay the chunks from the start up to this one and the job after Stop decodes the rest.
                stopped = true
                onError(e)
            }
        }
    }

    /** decode (mt.py:2459-2499) of one pending chunk. */
    private fun step(decoder: ChunkDecoder, span: SampleSpan) {
        val lines = try {
            decoder.decode(track.samples(span), span.start)
        } catch (e: Exception) {
            listOf(ChunkDecoder.failedNote(e, span.start))
        }
        // A stop during the decode still records the chunk: the job would only decode it again.
        spans.add(span)
        val withdrawn = outros.add(lines)
        val all = outros.chunks
        for (c in withdrawn) checkpoint(ChunkCheckpoint(spans[c].start, spans[c].end, model, all[c]))
        checkpoint(ChunkCheckpoint(span.start, span.end, model, all.last()))
        track.done(span)
        publish(LiveUpdate(Doubt.mark(rules, MadeUpRules.withoutMadeUp(outros.lines)), track.backlogS, spans.size))
    }

    /** Waits for more audio; [stop]'s interrupt ends the wait and the loop. */
    private fun sleepOrStop() = Thread.sleep(idleMs)

    val backlogS: Double get() = track.backlogS
}
