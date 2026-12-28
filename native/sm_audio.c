#include "sm_audio.h"

#include <ctype.h>
#include <math.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "whisper.h"
#include "sherpa-onnx/c-api/c-api.h"

#define SM_VERSION 1
#define SM_SAMPLE_RATE 16000
#ifndef SM_DIAR_THRESHOLD
#define SM_DIAR_THRESHOLD 0.5f
#endif

typedef struct {
    char *p;
    size_t len;
    size_t cap;
    int oom;
} Sb;

static void sb_init(Sb *b) {
    b->p = NULL;
    b->len = 0;
    b->cap = 0;
    b->oom = 0;
}

static void sb_reserve(Sb *b, size_t extra) {
    if (b->oom) return;
    if (b->len + extra + 1 <= b->cap) return;
    size_t cap = b->cap ? b->cap : 4096;
    while (cap < b->len + extra + 1) cap *= 2;
    char *p = (char *)realloc(b->p, cap);
    if (!p) {
        b->oom = 1;
        return;
    }
    b->p = p;
    b->cap = cap;
}

static void sb_putn(Sb *b, const char *s, size_t n) {
    sb_reserve(b, n);
    if (b->oom) return;
    memcpy(b->p + b->len, s, n);
    b->len += n;
    b->p[b->len] = '\0';
}

static void sb_puts(Sb *b, const char *s) { sb_putn(b, s, strlen(s)); }

static void sb_fmt(Sb *b, const char *fmt, ...) {
    char tmp[256];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(tmp, sizeof(tmp), fmt, ap);
    va_end(ap);
    if (n < 0) return;
    if ((size_t)n < sizeof(tmp)) {
        sb_putn(b, tmp, (size_t)n);
        return;
    }
    char *big = (char *)malloc((size_t)n + 1);
    if (!big) {
        b->oom = 1;
        return;
    }
    va_start(ap, fmt);
    vsnprintf(big, (size_t)n + 1, fmt, ap);
    va_end(ap);
    sb_putn(b, big, (size_t)n);
    free(big);
}

static size_t utf8_seq_len(const unsigned char *p) {
    unsigned char c = p[0];
    if (c >= 0xC2 && c <= 0xDF) {
        return (p[1] && (p[1] & 0xC0) == 0x80) ? 2 : 0;
    }
    if (c >= 0xE0 && c <= 0xEF) {
        if (!p[1] || (p[1] & 0xC0) != 0x80 || !p[2] || (p[2] & 0xC0) != 0x80) return 0;
        if (c == 0xE0 && p[1] < 0xA0) return 0;
        if (c == 0xED && p[1] >= 0xA0) return 0;
        return 3;
    }
    if (c >= 0xF0 && c <= 0xF4) {
        if (!p[1] || (p[1] & 0xC0) != 0x80 || !p[2] || (p[2] & 0xC0) != 0x80 || !p[3] || (p[3] & 0xC0) != 0x80) return 0;
        if (c == 0xF0 && p[1] < 0x90) return 0;
        if (c == 0xF4 && p[1] >= 0x90) return 0;
        return 4;
    }
    return 0;
}

static void sb_json_str(Sb *b, const char *s) {
    if (!s) s = "";
    sb_putn(b, "\"", 1);
    const unsigned char *p = (const unsigned char *)s;
    while (*p) {
        unsigned char c = *p;
        if (c == '"') { sb_putn(b, "\\\"", 2); p++; }
        else if (c == '\\') { sb_putn(b, "\\\\", 2); p++; }
        else if (c == '\n') { sb_putn(b, "\\n", 2); p++; }
        else if (c == '\r') { sb_putn(b, "\\r", 2); p++; }
        else if (c == '\t') { sb_putn(b, "\\t", 2); p++; }
        else if (c < 0x20) { sb_fmt(b, "\\u%04x", (unsigned)c); p++; }
        else if (c < 0x80) { sb_putn(b, (const char *)p, 1); p++; }
        else {
            size_t n = utf8_seq_len(p);
            if (n > 0) { sb_putn(b, (const char *)p, n); p += n; }
            else { sb_putn(b, "\xEF\xBF\xBD", 3); p++; }
        }
    }
    sb_putn(b, "\"", 1);
}

static void sb_free(Sb *b) {
    free(b->p);
    b->p = NULL;
    b->len = b->cap = 0;
}

static int write_doc(const char *out_path, Sb *b) {
    FILE *f = fopen(out_path, "wb");
    if (!f) return 2;
    size_t n = b->len;
    int ok = (n == 0 || fwrite(b->p, 1, n, f) == n);
    if (fclose(f) != 0) ok = 0;
    return ok ? 0 : 3;
}

static int write_fail(const char *out_path, const char *msg) {
    Sb b;
    sb_init(&b);
    sb_puts(&b, "{\"ok\":false,\"error\":");
    sb_json_str(&b, msg ? msg : "unknown native audio error");
    sb_puts(&b, "}");
    int rc = write_doc(out_path, &b);
    sb_free(&b);
    return rc ? rc : 1;
}

int32_t sm_abi_version(void) { return SM_VERSION; }

static const SherpaOnnxWave *load_wave(const char *wav_path, Sb *err) {
    const SherpaOnnxWave *wave = SherpaOnnxReadWave(wav_path);
    if (!wave) {
        sb_puts(err, "cannot read 16 kHz mono PCM16 WAV file");
        return NULL;
    }
    if (wave->sample_rate != SM_SAMPLE_RATE) {
        sb_puts(err, "WAV must be 16 kHz mono PCM16");
        SherpaOnnxFreeWave(wave);
        return NULL;
    }
    if (wave->num_samples <= 0 || !wave->samples) {
        sb_puts(err, "WAV contains no audio samples");
        SherpaOnnxFreeWave(wave);
        return NULL;
    }
    return wave;
}

typedef struct {
    int32_t start_ms;
    int32_t end_ms;
} SmSpan;

typedef struct {
    SmSpan *v;
    size_t len;
    size_t cap;
} SpanVec;

static void span_push(SpanVec *a, int32_t s, int32_t e) {
    if (a->len == a->cap) {
        size_t cap = a->cap ? a->cap * 2 : 64;
        SmSpan *v = (SmSpan *)realloc(a->v, cap * sizeof(SmSpan));
        if (!v) return;
        a->v = v;
        a->cap = cap;
    }
    a->v[a->len].start_ms = s;
    a->v[a->len].end_ms = e;
    a->len++;
}

/* ---------- env experiment/default knobs ---------- */

static float env_float(const char *name, float fallback) {
    const char *v = getenv(name);
    if (!v || !*v) return fallback;
    char *end = NULL;
    double x = strtod(v, &end);
    if (end == v) return fallback;
    return (float)x;
}

static int env_int(const char *name, int fallback) {
    const char *v = getenv(name);
    if (!v || !*v) return fallback;
    char *end = NULL;
    long x = strtol(v, &end, 10);
    if (end == v) return fallback;
    return (int)x;
}

/* ---------- VAD ---------- */

static int run_vad_once(const char *vad_model, const float *samples, int32_t n,
                        float threshold, float min_silence, float min_speech,
                        SpanVec *out, Sb *warn) {
    if (!vad_model || !*vad_model) {
        sb_puts(warn, "VAD model not configured; using whole audio as speech");
        span_push(out, 0, (int32_t)((int64_t)n * 1000 / SM_SAMPLE_RATE));
        return 0;
    }
    SherpaOnnxVadModelConfig cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.silero_vad.model = vad_model;
    cfg.silero_vad.threshold = threshold;
    cfg.silero_vad.min_silence_duration = min_silence;
    cfg.silero_vad.min_speech_duration = min_speech;
    cfg.silero_vad.window_size = 512;
    cfg.silero_vad.max_speech_duration = 30.0f;
    cfg.sample_rate = SM_SAMPLE_RATE;
    cfg.num_threads = 1;
    cfg.provider = "cpu";
    cfg.debug = 0;
    const SherpaOnnxVoiceActivityDetector *vad =
        SherpaOnnxCreateVoiceActivityDetector(&cfg, 60.0f);
    if (!vad) {
        sb_puts(warn, "VAD model failed to load; using whole audio as speech");
        span_push(out, 0, (int32_t)((int64_t)n * 1000 / SM_SAMPLE_RATE));
        return 0;
    }
    int32_t pos = 0;
    while (pos < n) {
        int32_t chunk = n - pos < 512 ? n - pos : 512;
        SherpaOnnxVoiceActivityDetectorAcceptWaveform(vad, samples + pos, chunk);
        pos += chunk;
    }
    SherpaOnnxVoiceActivityDetectorFlush(vad);
    while (!SherpaOnnxVoiceActivityDetectorEmpty(vad)) {
        const SherpaOnnxSpeechSegment *seg = SherpaOnnxVoiceActivityDetectorFront(vad);
        if (seg) {
            int64_t start = seg->start;
            int64_t end = seg->start + seg->n;
            span_push(out, (int32_t)(start * 1000 / SM_SAMPLE_RATE),
                      (int32_t)(end * 1000 / SM_SAMPLE_RATE));
            SherpaOnnxDestroySpeechSegment(seg);
        }
        SherpaOnnxVoiceActivityDetectorPop(vad);
    }
    SherpaOnnxDestroyVoiceActivityDetector(vad);
    return 0;
}

static int run_vad(const char *vad_model, const float *samples, int32_t n,
                   SpanVec *out, Sb *warn) {
    float threshold = env_float("SUBTITLEME_VAD_THRESHOLD", 0.5f);
    float min_silence = env_float("SUBTITLEME_VAD_MIN_SILENCE", 0.35f);
    float min_speech = env_float("SUBTITLEME_VAD_MIN_SPEECH", 0.25f);
    run_vad_once(vad_model, samples, n, threshold, min_silence, min_speech, out, warn);
    /* Sensitivity fallback: recover speech that the primary VAD misses (crowd/shouted/overlapping
       lines) without changing the primary windows that the dense-split pipeline relies on.
       Only segments wholly outside primary speech are added. */
    if (env_int("SUBTITLEME_VAD_FALLBACK", 1) != 0) {
        float ft = env_float("SUBTITLEME_VAD_FALLBACK_THRESHOLD", 0.30f);
        float fs = env_float("SUBTITLEME_VAD_FALLBACK_MIN_SILENCE", 0.20f);
        float fp = env_float("SUBTITLEME_VAD_FALLBACK_MIN_SPEECH", 0.15f);
        SpanVec sec = {0};
        run_vad_once(vad_model, samples, n, ft, fs, fp, &sec, warn);
        for (size_t i = 0; i < sec.len; i++) {
            int overlaps = 0;
            for (size_t j = 0; j < out->len; j++) {
                if (sec.v[i].start_ms < out->v[j].end_ms && sec.v[i].end_ms > out->v[j].start_ms) {
                    overlaps = 1;
                    break;
                }
            }
            if (!overlaps) span_push(out, sec.v[i].start_ms, sec.v[i].end_ms);
        }
        free(sec.v);
    }
    return 0;
}

/* ---------- Diarization ---------- */

static int run_diarization(const char *seg_model, const char *emb_model,
                           const float *samples, int32_t n, int32_t num_speakers,
                           int32_t n_threads, Sb *out, Sb *warn) {
    if (!seg_model || !*seg_model || !emb_model || !*emb_model) {
        sb_puts(warn, "diarization models not configured; no speaker turns");
        return 0;
    }
    SherpaOnnxOfflineSpeakerDiarizationConfig cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.segmentation.pyannote.model = seg_model;
    cfg.segmentation.pyannote.window_shift_ratio = 0.1f;
    cfg.segmentation.num_threads = n_threads;
    cfg.segmentation.provider = "cpu";
    cfg.segmentation.debug = 0;
    cfg.embedding.model = emb_model;
    cfg.embedding.num_threads = n_threads;
    cfg.embedding.provider = "cpu";
    cfg.embedding.debug = 0;
    cfg.clustering.num_clusters = num_speakers;
    cfg.clustering.threshold = SM_DIAR_THRESHOLD;
    cfg.clustering.compute_confidence = 1;
    cfg.min_duration_on = 0.3f;
    cfg.min_duration_off = 0.3f;

    const SherpaOnnxOfflineSpeakerDiarization *sd =
        SherpaOnnxCreateOfflineSpeakerDiarization(&cfg);
    if (!sd) {
        sb_puts(warn, "diarization models failed to load; no speaker turns");
        return 0;
    }
    const SherpaOnnxOfflineSpeakerDiarizationResult *res =
        SherpaOnnxOfflineSpeakerDiarizationProcess(sd, samples, n);
    if (!res) {
        SherpaOnnxDestroyOfflineSpeakerDiarization(sd);
        sb_puts(warn, "diarization failed; no speaker turns");
        return 0;
    }
    int32_t ns = SherpaOnnxOfflineSpeakerDiarizationResultGetNumSpeakers(res);
    int32_t nseg = SherpaOnnxOfflineSpeakerDiarizationResultGetNumSegments(res);
    const SherpaOnnxOfflineSpeakerDiarizationSegment *segs =
        SherpaOnnxOfflineSpeakerDiarizationResultSortByStartTime(res);
    sb_fmt(out, "{\"num_speakers\":%d,\"turns\":[", ns);
    if (segs) {
        for (int32_t i = 0; i < nseg; i++) {
            if (i) sb_putn(out, ",", 1);
            int32_t s = (int32_t)(segs[i].start * 1000.0f + 0.5f);
            int32_t e = (int32_t)(segs[i].end * 1000.0f + 0.5f);
            if (e < s) e = s;
            sb_fmt(out, "{\"start_ms\":%d,\"end_ms\":%d,\"speaker\":\"SPEAKER_%02d\",\"confidence\":%.3f}",
                   s, e, segs[i].speaker, (double)segs[i].confidence);
        }
        SherpaOnnxOfflineSpeakerDiarizationDestroySegment(segs);
    }
    sb_puts(out, "]}");
    SherpaOnnxOfflineSpeakerDiarizationDestroyResult(res);
    SherpaOnnxDestroyOfflineSpeakerDiarization(sd);
    return 0;
}

/* ---------- Audio tagging ---------- */

static int span_overlaps(const SpanVec *v, int32_t s, int32_t e) {
    for (size_t i = 0; i < v->len; i++) {
        if (v->v[i].end_ms > s && v->v[i].start_ms < e) return 1;
    }
    return 0;
}

static int run_tags(const char *tag_model, const char *tag_labels,
                    const float *samples, int32_t n, const SpanVec *speech,
                    int32_t n_threads, Sb *out, Sb *warn) {
    if (!tag_model || !*tag_model || !tag_labels || !*tag_labels) {
        sb_puts(warn, "audio tagging model not configured; no tags");
        return 0;
    }
    SherpaOnnxAudioTaggingConfig cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.model.ced = tag_model;
    cfg.model.num_threads = n_threads > 0 ? n_threads : 2;
    cfg.model.provider = "cpu";
    cfg.model.debug = 0;
    cfg.labels = tag_labels;
    cfg.top_k = 5;
    const SherpaOnnxAudioTagging *tagger = SherpaOnnxCreateAudioTagging(&cfg);
    if (!tagger) {
        sb_puts(warn, "audio tagging model failed to load; no tags");
        return 0;
    }
    sb_puts(out, "[");
    int first = 1;
    const int64_t win = 10 * SM_SAMPLE_RATE;
    int64_t total_samples = n;
    /* Only tag 10-second windows that overlap speech; pure music/silence windows are not needed. */
    for (int64_t start = 0; start < total_samples; start += win) {
        int32_t s_ms = (int32_t)(start * 1000 / SM_SAMPLE_RATE);
        int64_t end_sample = start + win < total_samples ? start + win : total_samples;
        int32_t e_ms = (int32_t)(end_sample * 1000 / SM_SAMPLE_RATE);
        if (speech->len > 0 && !span_overlaps(speech, s_ms, e_ms)) continue;
        int32_t count = (int32_t)(end_sample - start);
        const SherpaOnnxOfflineStream *stream =
            SherpaOnnxAudioTaggingCreateOfflineStream(tagger);
        if (!stream) continue;
        SherpaOnnxAcceptWaveformOffline(stream, SM_SAMPLE_RATE, samples + start, count);
        const SherpaOnnxAudioEvent *const *events =
            SherpaOnnxAudioTaggingCompute(tagger, stream, 5);
        if (events) {
            if (!first) sb_putn(out, ",", 1);
            first = 0;
            sb_fmt(out, "{\"start_ms\":%d,\"end_ms\":%d,\"events\":[", s_ms, e_ms);
            for (int i = 0; i < 5 && events[i]; i++) {
                if (i) sb_putn(out, ",", 1);
                sb_puts(out, "{\"name\":");
                sb_json_str(out, events[i]->name);
                sb_fmt(out, ",\"prob\":%.4f}", (double)events[i]->prob);
            }
            sb_puts(out, "]}");
            SherpaOnnxAudioTaggingFreeResults(events);
        }
        SherpaOnnxDestroyOfflineStream(stream);
    }
    sb_puts(out, "]");
    SherpaOnnxDestroyAudioTagging(tagger);
    return 0;
}

/* Write the analysis object (without outer ok/error). */
static void build_analysis(Sb *out, const SherpaOnnxWave *wave,
                           const char *vad_model, const char *seg_model,
                           const char *emb_model, const char *tag_model,
                           const char *tag_labels, int32_t num_speakers,
                           int32_t n_threads, int32_t run_tagging) {
    SpanVec speech = {0};
    Sb warn;
    sb_init(&warn);
    run_vad(vad_model, wave->samples, wave->num_samples, &speech, &warn);

    Sb dia;
    sb_init(&dia);
    run_diarization(seg_model, emb_model, wave->samples, wave->num_samples,
                    num_speakers, n_threads, &dia, &warn);
    if (!dia.len) sb_puts(&dia, "{\"num_speakers\":0,\"turns\":[]}");

    Sb tags;
    sb_init(&tags);
    if (run_tagging) {
        run_tags(tag_model, tag_labels, wave->samples, wave->num_samples, &speech,
                 n_threads, &tags, &warn);
    }
    if (!tags.len) sb_puts(&tags, "[]");

    sb_puts(out, "{\"duration_ms\":");
    sb_fmt(out, "%d", (int32_t)((int64_t)wave->num_samples * 1000 / SM_SAMPLE_RATE));
    sb_puts(out, ",\"speech\":[");
    for (size_t i = 0; i < speech.len; i++) {
        if (i) sb_putn(out, ",", 1);
        sb_fmt(out, "{\"start_ms\":%d,\"end_ms\":%d}",
               speech.v[i].start_ms, speech.v[i].end_ms);
    }
    sb_puts(out, "],\"diarization\":");
    sb_putn(out, dia.p ? dia.p : "{\"num_speakers\":0,\"turns\":[]}", dia.len);
    sb_puts(out, ",\"tags\":");
    sb_putn(out, tags.p ? tags.p : "[]", tags.len);
    sb_puts(out, ",\"warnings\":[");
    sb_json_str(out, warn.p ? warn.p : "");
    sb_puts(out, "]}");

    sb_free(&dia);
    sb_free(&tags);
    sb_free(&warn);
    free(speech.v);
}

int32_t sm_analyze(const char *wav_path, const char *vad_model,
                   const char *seg_model, const char *emb_model,
                   const char *tag_model, const char *tag_labels,
                   int32_t num_speakers, int32_t n_threads, int32_t run_tags,
                   const char *out_path) {
    Sb err;
    sb_init(&err);
    const SherpaOnnxWave *wave = load_wave(wav_path, &err);
    if (!wave) {
        int rc = write_fail(out_path, err.p);
        sb_free(&err);
        return rc;
    }
    Sb out;
    sb_init(&out);
    sb_puts(&out, "{\"ok\":true,\"analysis\":");
    build_analysis(&out, wave, vad_model, seg_model, emb_model, tag_model,
                   tag_labels, num_speakers, n_threads, run_tags);
    sb_puts(&out, "}");
    SherpaOnnxFreeWave(wave);
    int rc = out.oom ? 4 : write_doc(out_path, &out);
    if (rc && rc != 4) rc = 3;
    if (rc) write_fail(out_path, "native analysis ran out of memory");
    sb_free(&out);
    sb_free(&err);
    return rc;
}

/* ---------- Whisper ---------- */

static void quiet_log(enum ggml_log_level level, const char *text, void *user_data) {
    (void)level;
    (void)text;
    (void)user_data;
}

/* One Whisper context per process, reused across ASR windows/model calls. */
static struct whisper_context *g_whisper_ctx = NULL;
static char *g_whisper_model = NULL;
static int g_whisper_use_gpu = -1;
static int g_whisper_atexit = 0;

static void whisper_ctx_cleanup(void) {
    if (g_whisper_ctx) {
        whisper_free(g_whisper_ctx);
        g_whisper_ctx = NULL;
    }
    free(g_whisper_model);
    g_whisper_model = NULL;
    g_whisper_use_gpu = -1;
}

static int whisper_ctx_ensure(const char *whisper_model, int use_gpu) {
    if (g_whisper_ctx && g_whisper_model && g_whisper_use_gpu == use_gpu &&
        strcmp(g_whisper_model, whisper_model) == 0) {
        return 0;
    }
    whisper_ctx_cleanup();
    struct whisper_context_params cparams = whisper_context_default_params();
    cparams.use_gpu = use_gpu != 0;
    cparams.flash_attn = false;
    g_whisper_ctx = whisper_init_from_file_with_params(whisper_model, cparams);
    if (!g_whisper_ctx) return 1;
    g_whisper_model = strdup(whisper_model);
    if (!g_whisper_model) {
        whisper_ctx_cleanup();
        return 1;
    }
    g_whisper_use_gpu = use_gpu;
    if (!g_whisper_atexit) {
        atexit(whisper_ctx_cleanup);
        g_whisper_atexit = 1;
    }
    return 0;
}

int32_t sm_transcribe(const char *wav_path, const char *whisper_model,
                      const char *language, int32_t n_threads, int32_t use_gpu,
                      const char *initial_prompt, const char *out_path) {
    Sb err;
    sb_init(&err);
    const SherpaOnnxWave *wave = load_wave(wav_path, &err);
    if (!wave) {
        int rc = write_fail(out_path, err.p);
        sb_free(&err);
        return rc;
    }
    whisper_log_set(quiet_log, NULL);
    if (whisper_ctx_ensure(whisper_model, use_gpu != 0) != 0) {
        SherpaOnnxFreeWave(wave);
        int rc = write_fail(out_path, "cannot load whisper model");
        sb_free(&err);
        return rc;
    }
    struct whisper_context *ctx = g_whisper_ctx;
    int beam_size = env_int("SUBTITLEME_WHISPER_BEAM", 0);
    int best_of = env_int("SUBTITLEME_WHISPER_BEST_OF", 5);
    struct whisper_full_params wparams = beam_size > 0
        ? whisper_full_default_params(WHISPER_SAMPLING_BEAM_SEARCH)
        : whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
    wparams.n_threads = n_threads > 0 ? n_threads : 8;
    wparams.translate = false;
    wparams.no_context = true;
    wparams.no_timestamps = false;
    wparams.token_timestamps = true;
    wparams.single_segment = false;
    wparams.print_special = false;
    wparams.print_progress = false;
    wparams.print_realtime = false;
    wparams.print_timestamps = false;
    wparams.suppress_blank = true;
    wparams.suppress_nst = true;
    wparams.temperature = 0.0f;
    wparams.temperature_inc = 0.2f;
    wparams.max_len = 0;
    wparams.split_on_word = false;
    if (beam_size > 0) {
        wparams.beam_search.beam_size = beam_size;
        wparams.beam_search.patience = 1.0f;
    } else {
        wparams.greedy.best_of = best_of > 0 ? best_of : 5;
    }
    const char *lang = (language && *language) ? language : "auto";
    if (strcmp(lang, "auto") == 0) {
        wparams.language = "auto";
        wparams.detect_language = true;
    } else {
        wparams.language = lang;
        wparams.detect_language = false;
    }
    if (initial_prompt && *initial_prompt) wparams.initial_prompt = initial_prompt;

    int wrc = whisper_full(ctx, wparams, wave->samples, wave->num_samples);
    if (wrc != 0) {
        SherpaOnnxFreeWave(wave);
        int rc = write_fail(out_path, "whisper transcription failed");
        sb_free(&err);
        return rc;
    }

    Sb out;
    sb_init(&out);
    int lang_id = whisper_full_lang_id(ctx);
    const char *detected = lang_id >= 0 ? whisper_lang_str(lang_id) : NULL;
    if (!detected) detected = (strcmp(lang, "auto") == 0) ? "und" : lang;

    sb_puts(&out, "{\"ok\":true,\"language\":");
    sb_json_str(&out, detected);
    sb_fmt(&out, ",\"duration_ms\":%d", (int32_t)((int64_t)wave->num_samples * 1000 / SM_SAMPLE_RATE));
    sb_puts(&out, ",\"segments\":[");
    int nseg = whisper_full_n_segments(ctx);
    for (int i = 0; i < nseg; i++) {
        if (i) sb_putn(&out, ",", 1);
        int64_t t0 = whisper_full_get_segment_t0(ctx, i) * 10;
        int64_t t1 = whisper_full_get_segment_t1(ctx, i) * 10;
        if (t1 < t0) t1 = t0;
        const char *text = whisper_full_get_segment_text(ctx, i);
        sb_fmt(&out, "{\"start_ms\":%lld,\"end_ms\":%lld,\"text\":",
               (long long)t0, (long long)t1);
        sb_json_str(&out, text ? text : "");
        sb_fmt(&out, ",\"no_speech_prob\":%.4f}",
               (double)whisper_full_get_segment_no_speech_prob(ctx, i));
    }
    sb_puts(&out, "],\"tokens\":[");
    int first_tok = 1;
    for (int i = 0; i < nseg; i++) {
        int ntok = whisper_full_n_tokens(ctx, i);
        int64_t seg_t0 = whisper_full_get_segment_t0(ctx, i) * 10;
        int64_t seg_t1 = whisper_full_get_segment_t1(ctx, i) * 10;
        for (int j = 0; j < ntok; j++) {
            const char *text = whisper_full_get_token_text(ctx, i, j);
            if (!text || !*text) continue;
            if (text[0] == '[' && text[1] == '_') continue;
            if (text[0] == '<' && text[1] == '|') continue;
            whisper_token_data td = whisper_full_get_token_data(ctx, i, j);
            int64_t t0 = td.t0 * 10;
            int64_t t1 = td.t1 * 10;
            if (t1 <= 0 || t1 < t0) {
                t0 = seg_t0;
                t1 = seg_t1;
            }
            if (t0 < 0) t0 = 0;
            if (t1 < t0) t1 = t0;
            if (!first_tok) sb_putn(&out, ",", 1);
            first_tok = 0;
            sb_fmt(&out, "{\"start_ms\":%lld,\"end_ms\":%lld,\"p\":%.4f,\"seg\":%d,\"text\":",
                   (long long)t0, (long long)t1, (double)td.p, i);
            sb_json_str(&out, text);
            sb_putn(&out, "}", 1);
        }
    }
    sb_puts(&out, "]}");

    SherpaOnnxFreeWave(wave);
    int rc = out.oom ? 4 : write_doc(out_path, &out);
    if (rc && rc != 4) rc = 3;
    if (rc) write_fail(out_path, "native transcription ran out of memory");
    sb_free(&out);
    sb_free(&err);
    return rc;
}


/* ---------- GigaAM (sherpa-onnx offline NeMo CTC) ---------- */

typedef struct {
    int64_t start_ms;
    int64_t end_ms;
    char *text;
} GigaWord;

typedef struct {
    GigaWord *v;
    size_t len;
    size_t cap;
} GigaWords;

static void giga_words_push(GigaWords *ws, int64_t start_ms, int64_t end_ms, const char *text) {
    if (ws->len == ws->cap) {
        size_t cap = ws->cap ? ws->cap * 2 : 64;
        GigaWord *v = (GigaWord *)realloc(ws->v, cap * sizeof(GigaWord));
        if (!v) return;
        ws->v = v;
        ws->cap = cap;
    }
    ws->v[ws->len].start_ms = start_ms;
    ws->v[ws->len].end_ms = end_ms;
    ws->v[ws->len].text = strdup(text ? text : "");
    if (!ws->v[ws->len].text) ws->v[ws->len].text = strdup("");
    ws->len++;
}

static void giga_words_free(GigaWords *ws) {
    for (size_t i = 0; i < ws->len; i++) free(ws->v[i].text);
    free(ws->v);
    ws->v = NULL;
    ws->len = ws->cap = 0;
}

static const SherpaOnnxOfflineRecognizer *g_giga_rec = NULL;
static char *g_giga_model = NULL;
static char *g_giga_tokens = NULL;
static int g_giga_threads = -1;
static int g_giga_atexit = 0;

static void giga_cleanup(void) {
    if (g_giga_rec) {
        SherpaOnnxDestroyOfflineRecognizer(g_giga_rec);
        g_giga_rec = NULL;
    }
    free(g_giga_model);
    g_giga_model = NULL;
    free(g_giga_tokens);
    g_giga_tokens = NULL;
    g_giga_threads = -1;
}

static int giga_rec_ensure(const char *model_path, const char *tokens_path, int n_threads) {
    if (g_giga_rec && g_giga_model && g_giga_tokens && g_giga_threads == n_threads &&
        strcmp(g_giga_model, model_path) == 0 && strcmp(g_giga_tokens, tokens_path) == 0) {
        return 0;
    }
    giga_cleanup();
    SherpaOnnxOfflineRecognizerConfig config;
    memset(&config, 0, sizeof(config));
    config.feat_config.sample_rate = SM_SAMPLE_RATE;
    config.feat_config.feature_dim = 64;
    config.model_config.nemo_ctc.model = model_path;
    config.model_config.tokens = tokens_path;
    config.model_config.num_threads = n_threads > 0 ? n_threads : 4;
    config.model_config.provider = "cpu";
    config.model_config.debug = 0;
    config.decoding_method = "greedy_search";
    g_giga_rec = SherpaOnnxCreateOfflineRecognizer(&config);
    if (!g_giga_rec) return 1;
    g_giga_model = strdup(model_path);
    g_giga_tokens = strdup(tokens_path);
    g_giga_threads = n_threads;
    if (!g_giga_model || !g_giga_tokens) {
        giga_cleanup();
        return 1;
    }
    if (!g_giga_atexit) {
        atexit(giga_cleanup);
        g_giga_atexit = 1;
    }
    return 0;
}

static bool giga_is_space_only(const char *s) {
    if (!s || !*s) return true;
    for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
        if (!isspace(*p)) return false;
    }
    return true;
}

static bool giga_ends_sentence(const char *s) {
    size_t n = strlen(s);
    if (n == 0) return false;
    unsigned char c = (unsigned char)s[n - 1];
    if (c == '.' || c == '!' || c == '?' || c == ';') return true;
    if (n >= 3 && (unsigned char)s[n - 3] == 0xE2 && (unsigned char)s[n - 2] == 0x80 &&
        (unsigned char)s[n - 1] == 0xA6) return true;
    return false;
}

int32_t sm_transcribe_gigaam(const char *wav_path, const char *model_path,
                             const char *tokens_path, int32_t n_threads,
                             const char *out_path) {
    Sb err;
    sb_init(&err);
    const SherpaOnnxWave *wave = load_wave(wav_path, &err);
    if (!wave) {
        int rc = write_fail(out_path, err.p);
        sb_free(&err);
        return rc;
    }
    if (giga_rec_ensure(model_path, tokens_path, n_threads) != 0) {
        SherpaOnnxFreeWave(wave);
        int rc = write_fail(out_path, "cannot load GigaAM model");
        sb_free(&err);
        return rc;
    }
    const SherpaOnnxOfflineStream *stream = SherpaOnnxCreateOfflineStream(g_giga_rec);
    if (!stream) {
        SherpaOnnxFreeWave(wave);
        int rc = write_fail(out_path, "cannot create GigaAM stream");
        sb_free(&err);
        return rc;
    }
    SherpaOnnxAcceptWaveformOffline(stream, wave->sample_rate, wave->samples, wave->num_samples);
    SherpaOnnxDecodeOfflineStream(g_giga_rec, stream);
    const SherpaOnnxOfflineRecognizerResult *res = SherpaOnnxGetOfflineStreamResult(stream);
    if (!res) {
        SherpaOnnxDestroyOfflineStream(stream);
        SherpaOnnxFreeWave(wave);
        int rc = write_fail(out_path, "GigaAM decoding failed");
        sb_free(&err);
        return rc;
    }

    int64_t duration_ms = (int64_t)wave->num_samples * 1000 / SM_SAMPLE_RATE;
    GigaWords words;
    memset(&words, 0, sizeof(words));
    Sb chunk;
    sb_init(&chunk);
    int64_t chunk_start = 0;
    double last_ts = 0.0;
    int32_t count = res->count;
    for (int32_t i = 0; i < count; i++) {
        const char *tok = (res->tokens_arr && res->tokens_arr[i]) ? res->tokens_arr[i] : "";
        if (!*tok) continue;
        double ts = (res->timestamps && i < res->count) ? (double)res->timestamps[i]
                                                        : (count > 0 ? (double)i * ((double)duration_ms / 1000.0) / count : 0.0);
        if (ts < 0.0) ts = 0.0;
        if (giga_is_space_only(tok)) {
            if (chunk.len > 0) {
                int64_t st = chunk_start;
                int64_t en = (int64_t)(ts * 1000.0 + 0.5);
                if (en <= st) en = st + 40;
                giga_words_push(&words, st, en, chunk.p ? chunk.p : "");
                chunk.len = 0;
                if (chunk.p) chunk.p[0] = '\0';
            }
        } else {
            if (chunk.len == 0) chunk_start = (int64_t)(ts * 1000.0 + 0.5);
            sb_puts(&chunk, tok);
            last_ts = ts;
        }
    }
    if (chunk.len > 0) {
        int64_t st = chunk_start;
        int64_t en = (int64_t)(last_ts * 1000.0 + 0.5) + 80;
        if (en <= st) en = st + 40;
        if (en > duration_ms) en = duration_ms;
        if (en <= st) en = st + 1;
        giga_words_push(&words, st, en, chunk.p ? chunk.p : "");
    }
    sb_free(&chunk);

    size_t nw = words.len;
    size_t *seg_of = (size_t *)calloc(nw ? nw : 1, sizeof(size_t));
    size_t *seg_start = (size_t *)calloc(nw ? nw + 1 : 1, sizeof(size_t));
    size_t *seg_end = (size_t *)calloc(nw ? nw + 1 : 1, sizeof(size_t));
    size_t nseg = 0;
    size_t cur_start = 0;
    size_t cur_seg = 0;
    for (size_t i = 0; i < nw; i++) {
        bool split = false;
        if (i > cur_start) {
            const GigaWord *prev = &words.v[i - 1];
            const GigaWord *cur = &words.v[i];
            if (giga_ends_sentence(prev->text)) split = true;
            else if (cur->start_ms - prev->end_ms > 900) split = true;
            else if (cur->end_ms - words.v[cur_start].start_ms > 8000) split = true;
        }
        if (split) {
            seg_start[nseg] = cur_start;
            seg_end[nseg] = i;
            nseg++;
            cur_start = i;
            cur_seg = nseg;
        }
        seg_of[i] = cur_seg;
    }
    if (nw > 0) {
        seg_start[nseg] = cur_start;
        seg_end[nseg] = nw;
        nseg++;
    }

    Sb out;
    sb_init(&out);
    sb_puts(&out, "{\"ok\":true,\"language\":\"ru\",\"duration_ms\":");
    sb_fmt(&out, "%lld", (long long)duration_ms);
    sb_puts(&out, ",\"segments\":[");
    for (size_t s = 0; s < nseg; s++) {
        if (s) sb_putn(&out, ",", 1);
        int64_t ss = words.v[seg_start[s]].start_ms;
        int64_t se = words.v[seg_end[s] - 1].end_ms;
        Sb text;
        sb_init(&text);
        for (size_t i = seg_start[s]; i < seg_end[s]; i++) {
            if (i > seg_start[s]) sb_putn(&text, " ", 1);
            sb_puts(&text, words.v[i].text);
        }
        sb_fmt(&out, "{\"start_ms\":%lld,\"end_ms\":%lld,\"text\":",
               (long long)ss, (long long)se);
        sb_json_str(&out, text.p ? text.p : "");
        sb_puts(&out, ",\"no_speech_prob\":0.0}");
        sb_free(&text);
    }
    sb_puts(&out, "],\"tokens\":[");
    for (size_t i = 0; i < nw; i++) {
        if (i) sb_putn(&out, ",", 1);
        sb_fmt(&out, "{\"start_ms\":%lld,\"end_ms\":%lld,\"p\":1.0,\"seg\":%lld,\"text\":",
               (long long)words.v[i].start_ms, (long long)words.v[i].end_ms,
               (long long)seg_of[i]);
        Sb text;
        sb_init(&text);
        sb_putn(&text, " ", 1);
        sb_puts(&text, words.v[i].text);
        sb_json_str(&out, text.p ? text.p : "");
        sb_free(&text);
        sb_putn(&out, "}", 1);
    }
    sb_puts(&out, "]}");

    free(seg_of);
    free(seg_start);
    free(seg_end);
    giga_words_free(&words);
    SherpaOnnxDestroyOfflineRecognizerResult(res);
    SherpaOnnxDestroyOfflineStream(stream);
    SherpaOnnxFreeWave(wave);
    int rc = out.oom ? 4 : write_doc(out_path, &out);
    if (rc && rc != 4) rc = 3;
    if (rc) write_fail(out_path, "native GigaAM transcription ran out of memory");
    sb_free(&out);
    sb_free(&err);
    return rc;
}
