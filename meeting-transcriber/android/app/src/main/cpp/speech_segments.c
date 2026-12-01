// faster-whisper 1.2.1 get_speech_timestamps (faster_whisper/vad.py:45-183) from the probabilities on, line by line.
// whisper.cpp v1.9.6 has the same state machine in whisper_vad_segments_from_probs (src/whisper.cpp:5377-5611), but
// it then merges spans less than 200 ms apart (5514-5530), which undoes the split at max_speech_s, and drops spans
// shorter than min_speech_ms once more (5535-5544). faster-whisper has neither step, so neither is here. The lengths
// are compared in double precision, as Python compares its float lengths. A probability is compared with the
// thresholds in single precision: faster-whisper's probabilities are np.float32, and NumPy 2 (NEP 50; mt.py does not
// pin NumPy, and pip installs 2.x) compares a float32 with a Python float in float32. Under NumPy 1.x the comparison
// was in double; the two differ only for a probability exactly equal to float32(0.35).

#include "speech_segments.h"

#include <stdbool.h>

#define SAMPLE_RATE 16000.0

// Python's a // 2 for an int.
static int64_t half_floor(int64_t a) {
    return a >= 0 ? a / 2 : -((-a + 1) / 2);
}

// Python's int(x) of a float that is not negative here: truncation.
static int64_t clamp_low(double x) {
    return x > 0.0 ? (int64_t) x : 0;
}

static int64_t clamp_high(double x, int64_t limit) {
    return x < (double) limit ? (int64_t) x : limit;
}

int mt_speech_segments(const float * probs, int n_probs, int window, int64_t n_samples,
                       const struct mt_vad_options * o, int64_t * spans) {
    const double threshold = o->threshold;
    double neg_threshold = threshold - 0.15;
    if (neg_threshold < 0.01) neg_threshold = 0.01;
    const float threshold_f = (float) threshold;          // the thresholds as NumPy 2 compares them with a float32
    const float neg_threshold_f = (float) neg_threshold;
    const double min_speech_samples = SAMPLE_RATE * o->min_speech_ms / 1000.0;
    const double speech_pad_samples = SAMPLE_RATE * o->pad_ms / 1000.0;
    const double max_speech_samples = SAMPLE_RATE * o->max_speech_s - window - 2.0 * speech_pad_samples;
    const double min_silence_samples = SAMPLE_RATE * o->min_silence_ms / 1000.0;
    const double min_silence_samples_at_max_speech = SAMPLE_RATE * 98 / 1000.0;

    int count = 0;
    bool triggered = false;
    bool current = false;            // current_speech is not {}: it has a start
    int64_t current_start = 0;
    int64_t temp_end = 0;            // a possible end, to tolerate some silence
    int64_t prev_end = 0, next_start = 0;   // where to split when max_speech_s is reached

    for (int i = 0; i < n_probs; i++) {
        const float speech_prob = probs[i];
        const int64_t at = (int64_t) window * i;

        if (speech_prob >= threshold_f && temp_end) {
            temp_end = 0;
            if (next_start < prev_end) next_start = at;
        }

        if (speech_prob >= threshold_f && !triggered) {
            triggered = true;
            current = true;
            current_start = at;
            continue;
        }

        if (triggered && (double) (at - current_start) > max_speech_samples) {
            if (prev_end) {
                spans[2 * count] = current_start;
                spans[2 * count + 1] = prev_end;
                count++;
                current = false;
                if (next_start < prev_end) {     // silence reached before, and still no speech
                    triggered = false;
                } else {
                    current = true;
                    current_start = next_start;
                }
                prev_end = next_start = temp_end = 0;
            } else {
                spans[2 * count] = current_start;
                spans[2 * count + 1] = at;
                count++;
                current = false;
                prev_end = next_start = temp_end = 0;
                triggered = false;
                continue;
            }
        }

        if (speech_prob < neg_threshold_f && triggered) {
            if (!temp_end) temp_end = at;
            if ((double) (at - temp_end) > min_silence_samples_at_max_speech) prev_end = temp_end;   // no cut in a very short silence
            if ((double) (at - temp_end) < min_silence_samples) continue;
            if ((double) (temp_end - current_start) > min_speech_samples) {
                spans[2 * count] = current_start;
                spans[2 * count + 1] = temp_end;
                count++;
            }
            current = false;
            prev_end = next_start = temp_end = 0;
            triggered = false;
            continue;
        }
    }

    if (current && (double) (n_samples - current_start) > min_speech_samples) {
        spans[2 * count] = current_start;
        spans[2 * count + 1] = n_samples;
        count++;
    }

    for (int i = 0; i < count; i++) {
        int64_t * speech = spans + 2 * i;
        if (i == 0) speech[0] = clamp_low((double) speech[0] - speech_pad_samples);
        if (i != count - 1) {
            int64_t * next = spans + 2 * (i + 1);
            const int64_t silence_duration = next[0] - speech[1];
            if ((double) silence_duration < 2.0 * speech_pad_samples) {
                speech[1] += half_floor(silence_duration);
                next[0] = clamp_low((double) (next[0] - half_floor(silence_duration)));
            } else {
                speech[1] = clamp_high((double) speech[1] + speech_pad_samples, n_samples);
                next[0] = clamp_low((double) next[0] - speech_pad_samples);
            }
        } else {
            speech[1] = clamp_high((double) speech[1] + speech_pad_samples, n_samples);
        }
    }
    return count;
}
