#ifndef SUBTITLEME_SM_AUDIO_H
#define SUBTITLEME_SM_AUDIO_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * Native audio analysis for SubtitleMe.
 *
 * All functions take 16 kHz mono 16-bit PCM WAV input and write a JSON
 * document to out_path. Return 0 on success, non-zero on failure (the JSON
 * document then contains {"ok":false,"error":"..."}).
 */

int32_t sm_abi_version(void);

int32_t sm_analyze(const char *wav_path,
                   const char *vad_model,
                   const char *seg_model,
                   const char *emb_model,
                   const char *tag_model,
                   const char *tag_labels,
                   int32_t num_speakers,
                   int32_t n_threads,
                   int32_t run_tags,
                   const char *out_path);

int32_t sm_transcribe(const char *wav_path,
                      const char *whisper_model,
                      const char *language,
                      int32_t n_threads,
                      int32_t use_gpu,
                      const char *initial_prompt,
                      const char *out_path);

int32_t sm_transcribe_gigaam(const char *wav_path,
                             const char *model_path,
                             const char *tokens_path,
                             int32_t n_threads,
                             const char *out_path);

#ifdef __cplusplus
}
#endif

#endif
