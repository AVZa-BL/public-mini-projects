package com.github.avza_bl.meetingtranscriber.engine

/**
 * One decoded segment. Times are seconds from the start of the samples given to [WhisperNative.decode].
 * [avgLogprob] is the mean token log-probability of the 30 s window the segment came from (what whisper.cpp's fallback
 * checks), [temperature] the temperature that window's decode ended at (0 = no fallback). The native code calls this
 * constructor, signature (DD[BFFF)V: keep it in step with mt_jni.c.
 */
class Segment(
    val t0: Double,
    val t1: Double,
    textUtf8: ByteArray,
    val avgLogprob: Float,
    val temperature: Float,
    val noSpeechProb: Float,
) {
    /** whisper.cpp's bytes may end inside a character; they are decoded leniently here rather than in JNI. */
    val text: String = String(textUtf8, Charsets.UTF_8)

    override fun toString() = "Segment($t0..$t1, lp=$avgLogprob, t=$temperature, nsp=$noSpeechProb, \"$text\")"
}

/**
 * The bridge to whisper.cpp (libmt_jni.so, app/src/main/cpp/mt_jni.c). Call [load] once before anything else.
 * Samples are 16 kHz mono floats in -1..1. A handle from [init] or [vadInit] must be used by one thread at a time and
 * released with [free] or [vadFree]. A threads value of 0 or less means the count given to [init].
 */
object WhisperNative {
    private var cpuVariant: String? = null

    /**
     * Loads the native libraries and the best ggml CPU variant found in [nativeLibraryDir] (pass
     * `applicationInfo.nativeLibraryDir`). Returns the variant's name, such as "android_armv8.2_2", or "" when no CPU
     * backend could be loaded (whisper cannot run then).
     */
    @Synchronized
    fun load(nativeLibraryDir: String): String {
        cpuVariant?.let { return it }
        // Dependencies first; libmt_jni registers the methods below when it loads.
        for (lib in listOf("c++_shared", "ggml-base", "ggml", "whisper", "mt_jni")) System.loadLibrary(lib)
        return loadBackends(nativeLibraryDir).also { cpuVariant = it }
    }

    private external fun loadBackends(nativeLibraryDir: String): String

    /** whisper.cpp's description of the CPU features in use. */
    external fun systemInfo(): String

    /** Whisper's 100 language codes in id order; index i belongs to probability i of [detect]. */
    external fun languageCodes(): Array<String>

    /** Loads a ggml Whisper model file. Returns a handle, or 0 when the model could not be loaded. */
    external fun init(modelPath: String, threads: Int): Long

    /**
     * Probability of each of the model's languages for these samples (whisper_lang_auto_detect): the first codes of
     * [languageCodes], 99 for the 99-language models (no "yue"), 100 for large-v3 and its turbo. Empty when detection
     * failed.
     */
    external fun detect(handle: Long, pcm: FloatArray, threads: Int): FloatArray

    /**
     * Decodes the samples in [lang] (a code from [languageCodes]). Throws IllegalArgumentException for a language the
     * model lacks, CancellationException when [abort] stopped it, RuntimeException when whisper.cpp fails.
     */
    external fun decode(handle: Long, pcm: FloatArray, lang: String, threads: Int): Array<Segment>

    /**
     * With [on], the decode under way on [handle] stops at whisper.cpp's next check (after an encoder pass or a decoder
     * step) and later ones stop at once, until called with false. Any thread, while the handle is not freed.
     */
    external fun abort(handle: Long, on: Boolean)

    external fun free(handle: Long)

    /** Loads the Silero VAD model (ggml-silero-*.bin). Returns a handle, or 0. */
    external fun vadInit(modelPath: String, threads: Int): Long

    /**
     * Speech spans as [start0, end0, start1, end1, ...] in samples, cut as faster-whisper's get_speech_timestamps cuts
     * them (speech_segments.c); null when the VAD failed.
     */
    external fun vadSpans(
        handle: Long,
        pcm: FloatArray,
        threshold: Float,
        minSpeechMs: Int,
        minSilenceMs: Int,
        maxSpeechS: Float,
        padMs: Int,
    ): IntArray?

    external fun vadFree(handle: Long)
}
