// The native side of WhisperNative.kt: ggml backends, whisper.cpp language detection and decoding, Silero VAD.
// Methods are bound by name in JNI_OnLoad (RegisterNatives), so the Kotlin class and Segment's constructor must keep
// the names and signatures listed in `methods` below.
// A handle is used by one thread at a time: whisper.cpp keeps the mel and the results in the context's state.

#define _GNU_SOURCE   // dl_iterate_phdr outside bionic (the host test build)

#include <jni.h>
#include <android/log.h>
#include <link.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "ggml-backend.h"
#include "whisper.h"
#include "speech_segments.h"

#define TAG "mt_jni"
#define NATIVE_CLASS "com/github/avza_bl/meetingtranscriber/engine/WhisperNative"
#define SEGMENT_CLASS "com/github/avza_bl/meetingtranscriber/engine/Segment"

static jclass segment_class;
static jmethodID segment_init;

struct engine {
    struct whisper_context * ctx;
    int threads;
    // Set by abort (any thread): whisper_full stops at its next check, after an encoder pass or a decoder step.
    atomic_bool abort;
};

static void throw_new(JNIEnv * env, const char * cls, const char * msg) {
    jclass c = (*env)->FindClass(env, cls);
    if (c) (*env)->ThrowNew(env, c, msg);
}

static int threads_for(const struct engine * e, jint threads) {
    return threads > 0 ? threads : e->threads;
}

static void log_to_logcat(enum ggml_log_level level, const char * text, void * user_data) {
    (void) user_data;
    int prio;
    switch (level) {
        case GGML_LOG_LEVEL_ERROR: prio = ANDROID_LOG_ERROR; break;
        case GGML_LOG_LEVEL_WARN:  prio = ANDROID_LOG_WARN;  break;
        case GGML_LOG_LEVEL_DEBUG: return;
        default:                   prio = ANDROID_LOG_INFO;  break;
    }
    __android_log_write(prio, TAG, text);
}

// ---- backends ----

// The name of the loaded CPU variant library, "libggml-cpu-<variant>.so" -> "<variant>".
static int find_cpu_variant(struct dl_phdr_info * info, size_t size, void * data) {
    (void) size;
    static const char prefix[] = "libggml-cpu-";
    const char * path = info->dlpi_name;
    if (!path) return 0;
    const char * base = strrchr(path, '/');
    base = base ? base + 1 : path;
    if (strncmp(base, prefix, sizeof prefix - 1) != 0) return 0;
    const char * tag = base + sizeof prefix - 1;
    size_t n = strlen(tag);
    if (n > 3 && strcmp(tag + n - 3, ".so") == 0) n -= 3;
    snprintf((char *) data, 64, "%.*s", (int) n, tag);
    return 1;
}

static jstring load_backends(JNIEnv * env, jobject thiz, jstring jdir) {
    (void) thiz;
    static bool loaded = false;
    if (!loaded) {
        const char * dir = (*env)->GetStringUTFChars(env, jdir, NULL);
        if (!dir) return NULL;
        ggml_backend_load_all_from_path(dir);
        (*env)->ReleaseStringUTFChars(env, jdir, dir);
        loaded = true;
    }
    char variant[64] = "";
    if (ggml_backend_dev_by_type(GGML_BACKEND_DEVICE_TYPE_CPU) != NULL) {
        if (dl_iterate_phdr(find_cpu_variant, variant) == 0) snprintf(variant, sizeof variant, "cpu");
    }
    return (*env)->NewStringUTF(env, variant);
}

static jstring system_info(JNIEnv * env, jobject thiz) {
    (void) thiz;
    return (*env)->NewStringUTF(env, whisper_print_system_info());
}

static jobjectArray language_codes(JNIEnv * env, jobject thiz) {
    (void) thiz;
    int n = whisper_lang_max_id() + 1;
    jobjectArray out = (*env)->NewObjectArray(env, n, (*env)->FindClass(env, "java/lang/String"), NULL);
    if (!out) return NULL;
    for (int i = 0; i < n; i++) {
        jstring s = (*env)->NewStringUTF(env, whisper_lang_str(i));
        (*env)->SetObjectArrayElement(env, out, i, s);
        (*env)->DeleteLocalRef(env, s);
    }
    return out;
}

// ---- speech model ----

// The languages the model knows are whisper ids 0 .. n-1 (whisper.cpp's num_languages, src/whisper.cpp:433-439).
// The 99-language models (n_vocab 51865: tiny, base, small) lack id 99, "yue": for them whisper_token_lang(ctx, 99)
// is <|translate|> (src/whisper.cpp:1634-1645, 4389-4391). An English-only model knows "en" only.
static int model_languages(struct whisper_context * ctx) {
    int all = whisper_lang_max_id() + 1;
    if (!whisper_is_multilingual(ctx)) return 1;
    int n = whisper_model_n_vocab(ctx) - 51765 - 1;
    return n < 1 ? 1 : (n > all ? all : n);
}

static jlong engine_init(JNIEnv * env, jobject thiz, jstring jpath, jint threads) {
    (void) thiz;
    const char * path = (*env)->GetStringUTFChars(env, jpath, NULL);
    if (!path) return 0;
    struct whisper_context_params cparams = whisper_context_default_params();
    cparams.use_gpu = false;
    struct whisper_context * ctx = whisper_init_from_file_with_params(path, cparams);
    (*env)->ReleaseStringUTFChars(env, jpath, path);
    if (!ctx) return 0;
    struct engine * e = calloc(1, sizeof *e);
    if (!e) {
        whisper_free(ctx);
        return 0;
    }
    e->ctx = ctx;
    e->threads = threads > 0 ? threads : 4;
    atomic_init(&e->abort, false);
    return (jlong) (intptr_t) e;
}

// Stops the decode under way on this handle (and refuses later ones) while on is true. Any thread; the handle must
// not be freed meanwhile.
static void engine_abort(JNIEnv * env, jobject thiz, jlong handle, jboolean on) {
    (void) env; (void) thiz;
    struct engine * e = (struct engine *) (intptr_t) handle;
    if (e) atomic_store(&e->abort, on == JNI_TRUE);
}

static bool on_abort(void * user) {
    return atomic_load(&((struct engine *) user)->abort);
}

static void engine_free(JNIEnv * env, jobject thiz, jlong handle) {
    (void) env; (void) thiz;
    struct engine * e = (struct engine *) (intptr_t) handle;
    if (!e) return;
    whisper_free(e->ctx);
    free(e);
}

// Probabilities of the model's languages (index = whisper language id, see languageCodes: the first
// model_languages(ctx) of them) for 16 kHz mono samples. An empty array when whisper.cpp could not detect.
static jfloatArray engine_detect(JNIEnv * env, jobject thiz, jlong handle, jfloatArray jpcm, jint threads) {
    (void) thiz;
    struct engine * e = (struct engine *) (intptr_t) handle;
    if (!e) {
        throw_new(env, "java/lang/IllegalStateException", "no model loaded");
        return NULL;
    }
    int n_all = whisper_lang_max_id() + 1;   // whisper_lang_auto_detect fills one value per entry of g_lang
    int n_lang = model_languages(e->ctx);
    float * probs = calloc((size_t) n_all, sizeof *probs);
    if (!probs) return (*env)->NewFloatArray(env, 0);
    int nt = threads_for(e, threads);
    jsize n = (*env)->GetArrayLength(env, jpcm);
    jfloat * pcm = (*env)->GetFloatArrayElements(env, jpcm, NULL);
    if (!pcm) {
        free(probs);
        return NULL;
    }
    int top = -1;
    if (whisper_pcm_to_mel(e->ctx, pcm, n, nt) == 0) {
        top = whisper_lang_auto_detect(e->ctx, 0, nt, probs);
    }
    (*env)->ReleaseFloatArrayElements(env, jpcm, pcm, JNI_ABORT);
    if (top >= 0 && n_lang < n_all) {
        // whisper.cpp's softmax also counted the ids the model lacks (for "yue" the <|translate|> logit). Scaled to the
        // model's own languages, it is the softmax over their tokens alone, as CTranslate2 computes it for mt.py.
        double sum = 0.0;
        for (int i = 0; i < n_lang; i++) sum += probs[i];
        if (sum > 0.0) {
            for (int i = 0; i < n_lang; i++) probs[i] = (float) (probs[i] / sum);
        }
    }
    jfloatArray out = (*env)->NewFloatArray(env, top < 0 ? 0 : n_lang);
    if (out && top >= 0) (*env)->SetFloatArrayRegion(env, out, 0, n_lang, probs);
    free(probs);
    return out;
}

// whisper.cpp does not report the temperature its fallback ended at, nor the log-probability per segment. These
// callbacks recover both: encoder_begin starts each 30 s window; the logits filter sees an empty token list once per
// temperature tried (decoder 0, first step: src/whisper.cpp whisper_full_with_state at v1.9.6); new_segment marks the
// segments of the current window.
struct decode_run {
    float temps[16];
    int n_temps;
    int window;
    int tries;
    int cap;
    int * seg_window;
    float * seg_temp;
};

static bool on_encoder_begin(struct whisper_context * ctx, struct whisper_state * state, void * user) {
    (void) ctx; (void) state;
    struct decode_run * r = user;
    r->window++;
    r->tries = 0;
    return true;
}

static void on_logits(struct whisper_context * ctx, struct whisper_state * state, const whisper_token_data * tokens,
                      int n_tokens, float * logits, void * user) {
    (void) ctx; (void) state; (void) tokens; (void) logits;
    if (n_tokens == 0) ((struct decode_run *) user)->tries++;
}

static void on_new_segment(struct whisper_context * ctx, struct whisper_state * state, int n_new, void * user) {
    (void) ctx;
    struct decode_run * r = user;
    int total = whisper_full_n_segments_from_state(state);
    if (total > r->cap) {
        int cap = total * 2;
        int * w = realloc(r->seg_window, (size_t) cap * sizeof *w);
        if (w) r->seg_window = w;
        float * t = realloc(r->seg_temp, (size_t) cap * sizeof *t);
        if (t) r->seg_temp = t;
        if (!w || !t) return;
        r->cap = cap;
    }
    int k = r->tries > 0 ? r->tries - 1 : 0;
    if (k >= r->n_temps) k = r->n_temps - 1;
    for (int i = total - n_new; i < total; i++) {
        if (i < 0) continue;
        r->seg_window[i] = r->window;
        r->seg_temp[i] = r->temps[k];
    }
}

// Segments of 16 kHz mono samples decoded in the given language (a whisper code such as "en"), with greedy decoding and
// whisper.cpp's default temperature fallback. Times in seconds from the start of the samples. Throws
// IllegalArgumentException for a language the model does not know, CancellationException when stopped by abort.
static jobjectArray engine_decode(JNIEnv * env, jobject thiz, jlong handle, jfloatArray jpcm, jstring jlang,
                                  jint threads) {
    (void) thiz;
    struct engine * e = (struct engine *) (intptr_t) handle;
    if (!e) {
        throw_new(env, "java/lang/IllegalStateException", "no model loaded");
        return NULL;
    }
    if (atomic_load(&e->abort)) {
        throw_new(env, "java/util/concurrent/CancellationException", "the decoding was stopped");
        return NULL;
    }
    struct whisper_full_params p = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
    p.n_threads = threads_for(e, threads);
    p.translate = false;
    p.no_context = true;
    // mt.py decodes with condition_on_previous_text=False (mt.py:1631): no 30 s window is prompted with the text of
    // the one before. no_context only clears the prompt carried between whisper_full calls (src/whisper.cpp:7108);
    // with no past text allowed in the prompt, later windows of a chunk are not conditioned either (7298).
    p.n_max_text_ctx = 0;
    // faster-whisper's default suppress_tokens=[-1] (transcribe.py:282) keeps the non-speech symbols, such as
    // brackets and music notes, from being sampled; suppress_nst applies the same list (src/whisper.cpp:6297, 6445).
    p.suppress_nst = true;
    p.single_segment = false;
    p.no_timestamps = false;
    p.print_special = false;
    p.print_progress = false;
    p.print_realtime = false;
    p.print_timestamps = false;
    p.detect_language = false;

    struct decode_run run = {0};
    for (float t = p.temperature; t < 1.0f + 1e-6f && run.n_temps < 16; t += p.temperature_inc) {
        run.temps[run.n_temps++] = t;
        if (p.temperature_inc <= 0.0f) break;
    }
    p.encoder_begin_callback = on_encoder_begin;
    p.encoder_begin_callback_user_data = &run;
    p.logits_filter_callback = on_logits;
    p.logits_filter_callback_user_data = &run;
    p.new_segment_callback = on_new_segment;
    p.new_segment_callback_user_data = &run;
    p.abort_callback = on_abort;
    p.abort_callback_user_data = e;

    const char * lang = (*env)->GetStringUTFChars(env, jlang, NULL);
    if (!lang) return NULL;
    int lang_id = whisper_lang_id(lang);
    if (lang_id < 0 || lang_id >= model_languages(e->ctx)) {
        // whisper.cpp would build the prompt with another token (for "yue" on a 99-language model, <|translate|>).
        char msg[96];
        snprintf(msg, sizeof msg, "the model has no language \"%s\"", lang);
        (*env)->ReleaseStringUTFChars(env, jlang, lang);
        throw_new(env, "java/lang/IllegalArgumentException", msg);
        return NULL;
    }
    p.language = lang;
    jsize n = (*env)->GetArrayLength(env, jpcm);
    jfloat * pcm = (*env)->GetFloatArrayElements(env, jpcm, NULL);
    if (!pcm) {
        (*env)->ReleaseStringUTFChars(env, jlang, lang);
        return NULL;
    }
    int rc = whisper_full(e->ctx, p, pcm, n);
    (*env)->ReleaseFloatArrayElements(env, jpcm, pcm, JNI_ABORT);
    (*env)->ReleaseStringUTFChars(env, jlang, lang);
    if (rc != 0 || atomic_load(&e->abort)) {
        free(run.seg_window);
        free(run.seg_temp);
        if (atomic_load(&e->abort)) {
            throw_new(env, "java/util/concurrent/CancellationException", "the decoding was stopped");
            return NULL;
        }
        char msg[64];
        snprintf(msg, sizeof msg, "whisper_full failed (%d)", rc);
        throw_new(env, "java/lang/RuntimeException", msg);
        return NULL;
    }

    int n_seg = whisper_full_n_segments(e->ctx);
    whisper_token eot = whisper_token_eot(e->ctx);
    whisper_token beg = whisper_token_beg(e->ctx);

    // Mean log-probability of the sampled text and timestamp tokens per window: what whisper.cpp's fallback compares
    // with logprob_thold, and what faster-whisper reports as avg_logprob for every segment of the window.
    double * sum = calloc((size_t) (run.window + 1), sizeof *sum);
    int * count = calloc((size_t) (run.window + 1), sizeof *count);
    for (int i = 0; sum && count && i < n_seg; i++) {
        int w = (run.seg_window && i < run.cap) ? run.seg_window[i] : 0;
        if (w < 0 || w > run.window) w = 0;
        int nt = whisper_full_n_tokens(e->ctx, i);
        for (int j = 0; j < nt; j++) {
            whisper_token_data td = whisper_full_get_token_data(e->ctx, i, j);
            if (td.id < eot || td.id >= beg) {
                sum[w] += td.plog;
                count[w]++;
            }
        }
    }

    jobjectArray out = (*env)->NewObjectArray(env, n_seg, segment_class, NULL);
    for (int i = 0; out && i < n_seg; i++) {
        int w = (run.seg_window && i < run.cap) ? run.seg_window[i] : 0;
        if (w < 0 || w > run.window) w = 0;
        float avg = (sum && count && count[w] > 0) ? (float) (sum[w] / count[w]) : 0.0f;
        float temp = (run.seg_temp && i < run.cap) ? run.seg_temp[i] : 0.0f;
        const char * text = whisper_full_get_segment_text(e->ctx, i);
        jsize len = (jsize) strlen(text);
        jbyteArray bytes = (*env)->NewByteArray(env, len);
        if (!bytes) break;
        (*env)->SetByteArrayRegion(env, bytes, 0, len, (const jbyte *) text);
        jvalue args[6];
        args[0].d = (double) whisper_full_get_segment_t0(e->ctx, i) / 100.0;   // centiseconds -> seconds
        args[1].d = (double) whisper_full_get_segment_t1(e->ctx, i) / 100.0;
        args[2].l = bytes;
        args[3].f = avg;
        args[4].f = temp;
        args[5].f = whisper_full_get_segment_no_speech_prob(e->ctx, i);
        jobject seg = (*env)->NewObjectA(env, segment_class, segment_init, args);
        (*env)->DeleteLocalRef(env, bytes);
        if (!seg) break;
        (*env)->SetObjectArrayElement(env, out, i, seg);
        (*env)->DeleteLocalRef(env, seg);
    }
    free(sum);
    free(count);
    free(run.seg_window);
    free(run.seg_temp);
    return out;
}

// ---- voice activity (Silero) ----

static jlong vad_init(JNIEnv * env, jobject thiz, jstring jpath, jint threads) {
    (void) thiz;
    const char * path = (*env)->GetStringUTFChars(env, jpath, NULL);
    if (!path) return 0;
    struct whisper_vad_context_params cparams = whisper_vad_default_context_params();
    cparams.use_gpu = false;
    if (threads > 0) cparams.n_threads = threads;
    struct whisper_vad_context * vctx = whisper_vad_init_from_file_with_params(path, cparams);
    (*env)->ReleaseStringUTFChars(env, jpath, path);
    return (jlong) (intptr_t) vctx;
}

static void vad_free(JNIEnv * env, jobject thiz, jlong handle) {
    (void) env; (void) thiz;
    struct whisper_vad_context * vctx = (struct whisper_vad_context *) (intptr_t) handle;
    if (vctx) whisper_vad_free(vctx);
}

// Silero's window at 16 kHz, faster-whisper's window_size_samples (faster_whisper/vad.py:70).
#define VAD_WINDOW 512

// Speech spans of 16 kHz mono samples as [start0, end0, start1, end1, ...] in samples. Null when the VAD failed.
// whisper.cpp gives the probabilities; the spans are cut from them as faster-whisper cuts them (speech_segments.c),
// not by whisper_vad_segments_from_probs, whose merge of spans less than 200 ms apart undoes the max_speech_s split.
static jintArray vad_spans(JNIEnv * env, jobject thiz, jlong handle, jfloatArray jpcm, jfloat threshold,
                           jint min_speech_ms, jint min_silence_ms, jfloat max_speech_s, jint pad_ms) {
    (void) thiz;
    struct whisper_vad_context * vctx = (struct whisper_vad_context *) (intptr_t) handle;
    if (!vctx) {
        throw_new(env, "java/lang/IllegalStateException", "no VAD model loaded");
        return NULL;
    }
    jsize n = (*env)->GetArrayLength(env, jpcm);
    if (n <= 0) return (*env)->NewIntArray(env, 0);
    jfloat * pcm = (*env)->GetFloatArrayElements(env, jpcm, NULL);
    if (!pcm) return NULL;
    bool detected = whisper_vad_detect_speech(vctx, pcm, n);
    (*env)->ReleaseFloatArrayElements(env, jpcm, pcm, JNI_ABORT);
    if (!detected) return NULL;
    int n_probs = whisper_vad_n_probs(vctx);
    if (n_probs != (n + VAD_WINDOW - 1) / VAD_WINDOW) {
        __android_log_write(ANDROID_LOG_ERROR, TAG, "the VAD model's window is not 512 samples\n");
        return NULL;
    }
    // faster-whisper pads the audio with zeros to a whole window, and with one window more when its length is a
    // multiple of 512 (np.pad(audio, (0, 512 - len % 512)), vad.py:86-89). That window's probability comes from
    // Silero going on after the others (its state is kept).
    int total = n_probs + (n % VAD_WINDOW == 0 ? 1 : 0);
    float * probs = malloc((size_t) total * sizeof *probs);
    int64_t * spans = malloc((size_t) (2 * total + 1) * 2 * sizeof *spans);
    if (!probs || !spans) {
        free(probs);
        free(spans);
        return NULL;
    }
    memcpy(probs, whisper_vad_probs(vctx), (size_t) n_probs * sizeof *probs);
    if (total > n_probs) {
        static const float silence[VAD_WINDOW];
        if (!whisper_vad_detect_speech_no_reset(vctx, silence, VAD_WINDOW) || whisper_vad_n_probs(vctx) != 1) {
            free(probs);
            free(spans);
            return NULL;
        }
        probs[n_probs] = whisper_vad_probs(vctx)[0];
    }
    struct mt_vad_options options = {threshold, min_speech_ms, min_silence_ms, max_speech_s, pad_ms};
    int count = mt_speech_segments(probs, total, VAD_WINDOW, n, &options, spans);
    free(probs);
    jint * values = malloc((size_t) (2 * count + 1) * sizeof *values);
    jintArray out = values ? (*env)->NewIntArray(env, 2 * count) : NULL;
    if (out && count > 0) {
        for (int i = 0; i < 2 * count; i++) values[i] = (jint) spans[i];   // 0 <= spans[i] <= n, a jsize
        (*env)->SetIntArrayRegion(env, out, 0, 2 * count, values);
    }
    free(values);
    free(spans);
    return out;
}

// ---- binding ----

static const JNINativeMethod methods[] = {
    {"loadBackends",  "(Ljava/lang/String;)Ljava/lang/String;", (void *) load_backends},
    {"systemInfo",    "()Ljava/lang/String;",                   (void *) system_info},
    {"languageCodes", "()[Ljava/lang/String;",                  (void *) language_codes},
    {"init",          "(Ljava/lang/String;I)J",                 (void *) engine_init},
    {"detect",        "(J[FI)[F",                               (void *) engine_detect},
    {"decode",        "(J[FLjava/lang/String;I)[L" SEGMENT_CLASS ";", (void *) engine_decode},
    {"abort",         "(JZ)V",                                  (void *) engine_abort},
    {"free",          "(J)V",                                   (void *) engine_free},
    {"vadInit",       "(Ljava/lang/String;I)J",                 (void *) vad_init},
    {"vadSpans",      "(J[FFIIFI)[I",                           (void *) vad_spans},
    {"vadFree",       "(J)V",                                   (void *) vad_free},
};

JNIEXPORT jint JNI_OnLoad(JavaVM * vm, void * reserved) {
    (void) reserved;
    JNIEnv * env;
    if ((*vm)->GetEnv(vm, (void **) &env, JNI_VERSION_1_6) != JNI_OK) return JNI_ERR;
    jclass seg = (*env)->FindClass(env, SEGMENT_CLASS);
    if (!seg) return JNI_ERR;
    segment_class = (*env)->NewGlobalRef(env, seg);
    segment_init = (*env)->GetMethodID(env, seg, "<init>", "(DD[BFFF)V");
    if (!segment_init) return JNI_ERR;
    jclass native = (*env)->FindClass(env, NATIVE_CLASS);
    if (!native) return JNI_ERR;
    if ((*env)->RegisterNatives(env, native, methods, sizeof methods / sizeof methods[0]) != JNI_OK) return JNI_ERR;
    whisper_log_set(log_to_logcat, NULL);
    return JNI_VERSION_1_6;
}
