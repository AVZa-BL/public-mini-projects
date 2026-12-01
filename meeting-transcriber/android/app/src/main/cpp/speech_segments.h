// Speech spans from Silero voice probabilities, cut as faster-whisper 1.2.1's get_speech_timestamps cuts them
// (faster_whisper/vad.py:45-183), which mt.py's speech_spans uses. No JNI and no whisper.cpp here, so the host test
// (app/src/test/cpp/speech_segments_test.c) builds it with a plain C compiler.

#pragma once

#include <stdint.h>

// get_speech_timestamps' options (VadOptions; neg_threshold is threshold - 0.15, at least 0.01). Doubles, as
// Python's floats are: neg_threshold is computed from the threshold in double, as Python computes it.
struct mt_vad_options {
    double threshold;
    int    min_speech_ms;
    int    min_silence_ms;
    double max_speech_s;
    int    pad_ms;
};

// probs[i] is the speech probability of samples [i * window, (i + 1) * window) of audio n_samples long. Writes the
// spans as [start, end) sample pairs to spans, which has room for 2 * n_probs + 1 pairs (a window ends at most two
// spans), and returns how many there are.
int mt_speech_segments(const float * probs, int n_probs, int window, int64_t n_samples,
                       const struct mt_vad_options * options, int64_t * spans);
