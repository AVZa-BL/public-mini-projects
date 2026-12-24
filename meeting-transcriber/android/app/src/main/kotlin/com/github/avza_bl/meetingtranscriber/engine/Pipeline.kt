package com.github.avza_bl.meetingtranscriber.engine

import com.github.avza_bl.meetingtranscriber.core.ChunkCheckpoint
import com.github.avza_bl.meetingtranscriber.core.Chunking
import com.github.avza_bl.meetingtranscriber.core.Doubt
import com.github.avza_bl.meetingtranscriber.core.Granularity
import com.github.avza_bl.meetingtranscriber.core.LanguageProbability
import com.github.avza_bl.meetingtranscriber.core.LanguageRule
import com.github.avza_bl.meetingtranscriber.core.MadeUpRules
import com.github.avza_bl.meetingtranscriber.core.MeetingFiles
import com.github.avza_bl.meetingtranscriber.core.PauseReason
import com.github.avza_bl.meetingtranscriber.core.PhoneState
import com.github.avza_bl.meetingtranscriber.core.ScreenContext
import com.github.avza_bl.meetingtranscriber.core.Transcript
import com.github.avza_bl.meetingtranscriber.core.TranscriptDocument
import com.github.avza_bl.meetingtranscriber.core.TranscriptLine
import java.util.concurrent.CancellationException

// Chunk -> language decision -> decoding -> made-up screen -> checkpoint: mt.py's decode_chunk (mt.py:4054-4087) and
// transcribe_lines (mt.py:2167-2310) for one track, the phone's own recording. The same steps as the iPhone's
// Pipeline.swift. No Android classes: the JVM tests run it with a fake engine.

/** How one meeting is transcribed. */
data class TranscribeSettings(
    /** The languages spoken (codes); empty: any, recognised per chunk. */
    val allowed: List<String>,
    val granularity: Granularity,
    /** The phone's audio is its own recording (mt.py:4121-4128). */
    val context: ScreenContext = ScreenContext.RECORDING,
) {
    /** One language spoken: it is forced, nothing is detected. */
    val forced: String? get() = allowed.singleOrNull()

    companion object {
        /** The settings of a meeting's phone.json; an unknown granularity name is read as "auto". */
        fun of(spoken: List<String>, granularity: String?): TranscribeSettings {
            val resolved = try {
                Chunking.resolveGranularity(granularity, spoken)
            } catch (_: IllegalArgumentException) {
                Chunking.resolveGranularity(null, spoken)
            }
            return TranscribeSettings(spoken, resolved)
        }
    }
}

/** decode_chunk: the lines of one chunk that starts at sample `a`. */
class ChunkDecoder(
    val engine: SpeechEngine,
    val detector: VoiceDetector,
    val rules: MadeUpRules,
    val settings: TranscribeSettings,
) {
    fun decode(samples: FloatArray, a: Long): List<TranscriptLine> {
        val forced = settings.forced
        val probs: List<LanguageProbability> = if (forced == null) engine.languages(samples) else emptyList()
        if (Chunking.shouldRecut(settings.granularity, forced, probs)) {
            // A chunk that sounds mixed is cut again at the finest settings; with two pieces or more, each gets its own
            // language decision (mt.py:4054-4071).
            val spans = Chunking.speechSpans(samples.size.toLong(), 0, Granularity.FINEST.pauseMs) { from, to ->
                detector.spans(samples.copyOfRange(from.toInt(), to.toInt()), Chunking.voiceDetection(Granularity.FINEST))
            }
            val pieces = Chunking.groupSpans(spans, minS = Granularity.FINEST.minS)
            if (pieces.size >= 2) {
                val out = ArrayList<TranscriptLine>()
                for (p in pieces) {
                    val piece = samples.copyOfRange(p.start.toInt(), minOf(p.end, samples.size.toLong()).toInt())
                    var lines = unit(piece, a + p.start, engine.languages(piece))
                    lines = rules.screen(lines, (a + p.end).toDouble() / RATE, settings.context)
                    if (lines.isEmpty()) {
                        lines = listOf(TranscriptLine.note(Transcript.notRecognisedNote((p.end - p.start).toDouble() / RATE),
                                                           Transcript.lineTime((a + p.start).toDouble() / RATE)))
                    }
                    out.addAll(lines)
                }
                return out
            }
        }
        var lines = unit(samples, a, probs)
        lines = rules.screen(lines, (a + samples.size).toDouble() / RATE, settings.context)
        if (lines.isEmpty()) {
            lines = listOf(TranscriptLine.note(Transcript.notRecognisedNote(samples.size.toDouble() / RATE),
                                               Transcript.lineTime(a.toDouble() / RATE)))
        }
        return lines
    }

    /** decode_unit, then segment_lines. */
    private fun unit(samples: FloatArray, a: Long, probs: List<LanguageProbability>): List<TranscriptLine> {
        var first = true
        val (segments, choice) = LanguageRule.decodeUnit(probs, settings.allowed, settings.forced) { language ->
            if (first) {
                first = false
                engine.decode(samples, language)                 // a language the model lacks: the chunk fails
            } else {
                // The second try, when the first choice is unsure. A language the model lacks ("yue" on a 99-language
                // model, refused by the engine) decodes nothing there, so the first decode stands.
                try {
                    engine.decode(samples, language)
                } catch (_: IllegalArgumentException) {
                    emptyList()
                }
            }
        }
        return Transcript.segmentLines(segments, a, choice.lang, choice.conf, choice.guess)
    }

    companion object {
        const val RATE = Chunking.RATE.toDouble()

        /** The note of a chunk whose decoding failed (mt.py:2253): "<type>: <message>". */
        fun failedNote(error: Throwable, a: Long): TranscriptLine =
            TranscriptLine.note(Transcript.chunkFailedNote("${error.javaClass.simpleName}: ${error.message}"),
                                Transcript.lineTime(a.toDouble() / RATE))
    }
}

/** How far a transcription is. */
data class PipelineProgress(
    val chunksDone: Int,
    val chunks: Int,
    /** The end of the last chunk done, and of the audio, in seconds. */
    val audioDoneS: Double,
    val audioS: Double,
    /** Seconds spent decoding in this run (reused chunks cost nothing). */
    val procS: Double,
    /** Audio seconds decoded in this run. */
    val decodedS: Double,
) {
    val fraction: Double get() = if (chunks > 0) chunksDone.toDouble() / chunks else 0.0
}

class EveryChunkFailedException : RuntimeException("every chunk failed to decode")

/** transcribe_lines for one recording. */
class Pipeline(val decoder: ChunkDecoder, val model: String, private val clock: () -> Double = ::monotonicSeconds) {
    /**
     * The lines of the audio. [resume]: finished chunks of an earlier run with this model (a run cut short, or the
     * live transcript); they are kept and the audio after the last of them is cut and decoded. A chunk whose decoding
     * failed is decoded again (mt.py's Checkpoint.is_failure, mt.py:1882-1896). [checkpoint] is called with every
     * chunk decoded. [cancel] stops at the next chunk (CancellationException); a chunk ended by the cancel is not
     * recorded.
     */
    fun run(
        source: AudioSource,
        resume: List<ChunkCheckpoint> = emptyList(),
        checkpoint: ((ChunkCheckpoint) -> Unit)? = null,
        progress: ((PipelineProgress) -> Unit)? = null,
        cancel: Cancel = Cancel(),
    ): List<TranscriptLine> {
        val total = source.sampleCount
        val kept = resume.sortedBy { it.a }.filter { it.b <= total }
        val covered = kept.lastOrNull()?.b ?: 0L
        val tail = Chunks.cut(source, covered, decoder.settings.granularity, decoder.detector, cancel)
        val done = HashMap<Long, ChunkCheckpoint>()
        for (c in kept) done.putIfAbsent(c.a, c)
        val chunks = kept.map { com.github.avza_bl.meetingtranscriber.core.SampleSpan(it.a, it.b) } + tail
        var state = PipelineProgress(0, chunks.size, 0.0, total / RATE, 0.0, 0.0)
        val perChunk = ArrayList<List<TranscriptLine>>()
        var speech = 0.0
        var unrecognised = 0L
        var failed = 0
        progress?.invoke(state)
        for (chunk in chunks) {
            speech += (chunk.end - chunk.start) / RATE
            // A failed chunk keeps its span in the list, so it is decoded again where it was (and counted when it
            // fails again), not left out.
            val reused = done[chunk.start]?.takeIf { it.b == chunk.end && !isFailure(it.lines) }
            val lines: List<TranscriptLine>
            if (reused != null) {
                lines = reused.lines
            } else {
                cancel.check()
                val started = clock()
                lines = try {
                    decoder.decode(source.samples(chunk.start, chunk.end), chunk.start)
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    failed++                                 // one bad chunk must not cost the hours already done
                    listOf(ChunkDecoder.failedNote(e, chunk.start))
                }
                cancel.check()
                state = state.copy(procS = state.procS + (clock() - started),
                                   decodedS = state.decodedS + (chunk.end - chunk.start) / RATE)
                checkpoint?.invoke(ChunkCheckpoint(chunk.start, chunk.end, model, lines))
            }
            for (line in lines) line.note?.let { unrecognisedSeconds(it) }?.let { unrecognised += it }
            perChunk.add(lines)
            state = state.copy(chunksDone = state.chunksDone + 1, audioDoneS = chunk.end / RATE)
            progress?.invoke(state)
        }
        if (failed > 0 && failed == chunks.size) throw EveryChunkFailedException()
        val (finished, madeUp) = decoder.rules.finish(perChunk, decoder.settings.context)
        // The signs that a kept line may be made up all the same (mark_doubt): it is greyed and marked, never left out.
        val lines = Doubt.mark(decoder.rules, finished).toMutableList()
        val end = Transcript.lineTime(total / RATE)
        if (madeUp > 0) lines.add(TranscriptLine.note(Transcript.madeUpNote(madeUp), end))
        val doubtful = lines.count { it.doubtful }
        if (doubtful > 0) lines.add(TranscriptLine.note(Transcript.doubtNote(doubtful), end))
        if (unrecognised > 0) lines.add(TranscriptLine.note(Transcript.coverageNote(speech, unrecognised.toDouble()), end))
        if (lines.none { it.isSpeech }) lines.add(TranscriptLine.note(noSpeechNote(), end))
        return lines
    }

    companion object {
        const val RATE = Chunking.RATE.toDouble()

        private val UNRECOGNISED = Regex("""^speech not recognised for (\d+) s""")

        /** The seconds of a "speech not recognised for N s" note (transcribe_lines reads them back the same way). */
        fun unrecognisedSeconds(note: String): Long? = UNRECOGNISED.find(note)?.groupValues?.get(1)?.toLongOrNull()

        /** Checkpoint.is_failure (mt.py:1894-1896): the lines a chunk got when decoding raised, one "chunk failed" note. */
        fun isFailure(lines: List<TranscriptLine>): Boolean =
            lines.size == 1 && (lines[0].note ?: "").startsWith("chunk failed")

        /** no_speech_text (mt.py:2310-2316) for the phone's one file. */
        fun noSpeechNote() = "No speech was found in ${MeetingFiles.AUDIO}"

        /**
         * The whole transcript of a meeting: the engine note and the microphone note first (untimed), the recording's
         * notes at their times (pauses, the app closed, the microphone changed), then the lines, in time order
         * (transcribe, mt.py:4136).
         */
        fun document(lines: List<TranscriptLine>, phone: PhoneState, device: String, model: String, engine: String):
            TranscriptDocument {
            val notes = phone.pauses.map { Transcript.pauseNote(it.atS, it.lengthS, PauseReason.fromText(it.reason)) } +
                phone.notes
            val head = ArrayList<TranscriptLine>()
            head.add(TranscriptLine.note(Transcript.engineNote(device, model, engine), null))
            phone.mic?.let { head.add(TranscriptLine.note(Transcript.micSourceNote(it.source), null)) }
            val all = head + Transcript.headerNotes(notes) + lines
            return TranscriptDocument(TranscriptDocument.phoneSource(device), model, Transcript.inTimeOrder(all))
        }
    }
}

fun monotonicSeconds(): Double = System.nanoTime() / 1e9
