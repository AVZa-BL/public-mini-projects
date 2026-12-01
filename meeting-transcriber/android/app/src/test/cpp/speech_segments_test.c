// Host test of app/src/main/cpp/speech_segments.c, the speech spans the app cuts its chunks from. Build and run from
// meeting-transcriber/android:
//   gcc -std=c11 -Wall -Wextra -Werror -Iapp/src/main/cpp app/src/test/cpp/speech_segments_test.c
//       app/src/main/cpp/speech_segments.c -lm -o /tmp/speech_segments_test && /tmp/speech_segments_test
// The expected spans were computed by faster-whisper 1.2.1's own get_speech_timestamps (the function mt.py's
// speech_spans calls) fed the same probabilities, so they are the spans mt.py would cut. The first five cases are
// the ones that whisper.cpp's whisper_vad_segments_from_probs cut differently: it merges spans less than 200 ms apart,
// so a stretch without a 200 ms pause (150 ms dips, or steady noise) came out as one span of 70 s or 700 s.

#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#include "speech_segments.h"

#define RATE 16000
#define WINDOW 512

// Talk with a dip of dip_ms every `every` seconds (none for 0), one probability per window, as many as
// faster-whisper computes for n samples (it pads to a whole window, and adds one more when n is a multiple of 512).
static float * dips(int64_t n, int * k, double every, double dip_ms, float hi) {
    *k = (int) (n / WINDOW + 1);
    float * p = malloc(sizeof(float) * (size_t) *k);
    for (int i = 0; i < *k; i++) {
        double t = (double) i * WINDOW / RATE;
        p[i] = (dip_ms > 0 && fmod(t, every) >= every - dip_ms / 1000.0) ? 0.1f : hi;
    }
    return p;
}

// Stretches of (windows, probability).
static float * stretches(const double (*parts)[2], int n_parts, int * k) {
    int total = 0;
    for (int i = 0; i < n_parts; i++) total += (int) parts[i][0];
    float * p = malloc(sizeof(float) * (size_t) total);
    int j = 0;
    for (int i = 0; i < n_parts; i++) {
        for (int m = 0; m < (int) parts[i][0]; m++) p[j++] = (float) parts[i][1];
    }
    *k = total;
    return p;
}

// talk_150ms_dips: 3 spans, longest 25.06 s
static const int64_t talk_150ms_dips[] = {0, 335104, 335104, 719104, 719104, 1120000};
// talk_300ms_dips: 3 spans, longest 27.01 s
static const int64_t talk_300ms_dips[] = {0, 429824, 429824, 861952, 861952, 1120000};
// talk_500ms_dips: 3 spans, longest 26.99 s
static const int64_t talk_500ms_dips[] = {0, 428288, 428288, 860160, 860160, 1120000};
// noise_70s: 3 spans, longest 29.22 s
static const int64_t noise_70s[] = {0, 467200, 467200, 934656, 934656, 1120000};
// noise_700s: 24 spans, longest 29.22 s (700 s is a multiple of 512 samples: the extra window is used)
static const int64_t noise_700s[] = {
    0, 467200, 467200, 934656, 934656, 1402112, 1402112, 1869568, 1869568, 2337024, 2337024, 2804480, 2804480,
    3271936, 3271936, 3739392, 3739392, 4206848, 4206848, 4674304, 4674304, 5141760, 5141760, 5609216, 5609216,
    6076672, 6076672, 6544128, 6544128, 7011584, 7011584, 7479040, 7479040, 7946496, 7946496, 8413952, 8413952,
    8881408, 8881408, 9348864, 9348864, 9816320, 9816320, 10283776, 10283776, 10751232, 10751232, 11200000,
};
// short_pauses_and_a_blip: 3 spans, longest 2.30 s (the 0.2 s blip is under min_speech_ms and left out)
static const int64_t short_pauses_and_a_blip[] = {0, 19968, 19968, 46336, 100096, 136960};
// exactly_0_35: 1 span. 1.5 s at exactly float32(0.35) is not below neg_threshold 0.35 when, as in NumPy 2, the
// float32 probability is compared in float32; compared in double (NumPy 1.x) it is a pause: [0, 22272), [33536, 62208).
static const int64_t exactly_0_35[] = {0, 62208};

static int failures = 0;

static void check(const char * name, const float * probs, int k, int64_t n, struct mt_vad_options o,
                  const int64_t * want, int n_want) {
    int64_t * got = malloc(sizeof(int64_t) * 2 * (size_t) (2 * k + 1));
    int count = mt_speech_segments(probs, k, WINDOW, n, &o, got);
    int ok = count == n_want;
    double longest = 0;
    for (int i = 0; i < count; i++) {
        if (ok && (got[2 * i] != want[2 * i] || got[2 * i + 1] != want[2 * i + 1])) ok = 0;
        double d = (double) (got[2 * i + 1] - got[2 * i]) / RATE;
        if (d > longest) longest = d;
    }
    if (longest > o.max_speech_s) ok = 0;
    printf("%s %s: %d spans, longest %.2f s\n", ok ? "ok  " : "FAIL", name, count, longest);
    if (!ok) {
        failures++;
        for (int i = 0; i < count && i < 8; i++) printf("    got [%lld, %lld)\n", (long long) got[2 * i], (long long) got[2 * i + 1]);
    }
    free(got);
}

#define N(a) ((int) (sizeof(a) / sizeof(a[0]) / 2))

int main(void) {
    const struct mt_vad_options normal = {0.5, 250, 700, 30.0, 400};   // mt.py's speech_spans at granularity normal
    int k;
    float * p;

    p = dips(70 * RATE, &k, 3, 150, 0.9f);
    check("70 s of talk, a 150 ms dip every 3 s", p, k, 70 * RATE, normal, talk_150ms_dips, N(talk_150ms_dips));
    free(p);
    p = dips(70 * RATE, &k, 3, 300, 0.9f);
    check("70 s of talk, a 300 ms pause every 3 s", p, k, 70 * RATE, normal, talk_300ms_dips, N(talk_300ms_dips));
    free(p);
    p = dips(70 * RATE, &k, 3, 500, 0.9f);
    check("70 s of talk, a 500 ms pause every 3 s", p, k, 70 * RATE, normal, talk_500ms_dips, N(talk_500ms_dips));
    free(p);
    p = dips(70 * RATE, &k, 3, 0, 0.6f);
    check("70 s of steady noise (0.6)", p, k, 70 * RATE, normal, noise_70s, N(noise_70s));
    free(p);
    p = dips(700 * RATE, &k, 3, 0, 0.6f);
    check("700 s of steady noise (0.6)", p, k, 700 * RATE, normal, noise_700s, N(noise_700s));
    free(p);

    // About 1 s of speech, 0.5 s pause, 1 s, 2 s pause, a 0.2 s blip, 2 s pause, 1.5 s, 1 s pause (32 ms windows).
    const double parts[][2] = {{31, 0.9}, {16, 0.05}, {31, 0.9}, {62, 0.05}, {6, 0.9}, {62, 0.05}, {47, 0.9}, {31, 0.05}};
    int all;
    p = stretches(parts, (int) (sizeof parts / sizeof parts[0]), &all);
    const int64_t n = (int64_t) all * WINDOW - 100;
    const struct mt_vad_options finest = {0.5, 250, 200, 30.0, 400};
    check("short pauses and a 0.2 s blip (finest)", p, (int) (n / WINDOW + 1), n, finest, short_pauses_and_a_blip,
          N(short_pauses_and_a_blip));
    free(p);

    // 1 s of speech, 1.5 s at exactly float32(0.35), 1 s of speech, 1 s of silence.
    const double edge[][2] = {{31, 0.9}, {47, 0.35}, {31, 0.9}, {31, 0.05}};
    p = stretches(edge, (int) (sizeof edge / sizeof edge[0]), &all);
    const int64_t n_edge = (int64_t) all * WINDOW - 100;
    check("1.5 s at exactly 0.35 is not a pause (NumPy 2)", p, all, n_edge, normal, exactly_0_35, N(exactly_0_35));
    free(p);

    if (failures) printf("%d case(s) failed\n", failures);
    return failures ? 1 : 0;
}
