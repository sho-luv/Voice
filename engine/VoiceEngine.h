// Voice — local speech-to-text for macOS
// Copyright (C) 2026 Enfrosec LLC (dba Faraday Soft)
// SPDX-License-Identifier: GPL-3.0-or-later

// VoiceEngine.h — minimal C surface over whisper.cpp, parakeet (whisper.cpp)
// and llama.cpp, all statically linked against one shared ggml.
//
// Swift sees only these functions. Every returned string is malloc'd and must
// be released with ve_free(). No function here is thread-safe per handle —
// callers serialize access to a given ve_asr / ve_llm.

#ifndef VOICE_ENGINE_H
#define VOICE_ENGINE_H

#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ve_asr ve_asr;
typedef struct ve_llm ve_llm;
typedef struct ve_vad ve_vad;
typedef struct ve_blob ve_blob;

typedef enum {
    VE_ASR_WHISPER  = 0,
    VE_ASR_PARAKEET = 1,
} ve_asr_kind;

// Backend init + log routing. Safe to call more than once.
void ve_init(bool verbose);

// A model file read once into private memory and checked against its SHA-256.
// The file is opened with O_NOFOLLOW, must be a regular file of at most
// max_bytes, and is read through that one descriptor; the loaders below parse
// exactly the bytes that were hashed, so swapping or rewriting the file after
// the check changes nothing. status (may be NULL) is set to one of these.
typedef enum {
    VE_BLOB_OK        = 0,
    VE_BLOB_MISSING   = 1, // could not open, not a regular file, a symlink, empty or too big
    VE_BLOB_MISMATCH  = 2, // read fine, checksum differs
    VE_BLOB_READ_FAIL = 3, // read error or out of memory
} ve_blob_status;
ve_blob * ve_blob_load_verified(const char * path, const char * sha256_hex,
                                long long max_bytes, ve_blob_status * status);
void      ve_blob_free(ve_blob * blob);

// The loaders copy what they need; the blob can be freed once they return.
ve_asr * ve_asr_load(const ve_blob * model, ve_asr_kind kind);
// pcm: 16 kHz mono float samples in [-1, 1].
// prompt: whisper initial prompt (ignored by parakeet); may be NULL.
// Returns NULL on failure.
// language: ISO code ("en", "es", …) for Whisper; NULL or "auto" auto-detects.
// Parakeet is inherently multilingual and ignores this.
char *   ve_asr_transcribe(ve_asr * asr, const float * pcm, int n_samples,
                           const char * prompt, const char * language, int n_threads);
void     ve_asr_free(ve_asr * asr);

// Voice activity detection (Silero, CPU). Finds where the speech is, so silence
// never reaches the recognizer and long recordings can be cut at pauses.
ve_vad * ve_vad_load(const ve_blob * model, int n_threads);
// Writes up to max_segments [start, end) pairs, in samples, into `out`
// (2 ints per segment) and returns how many were found, or -1 on failure.
// No stretch of speech is longer than max_speech_s: longer ones are split at
// their quietest point.
int      ve_vad_segments(ve_vad * vad, const float * pcm, int n_samples,
                         float max_speech_s, int * out, int max_segments);
void     ve_vad_free(ve_vad * vad);

ve_llm * ve_llm_load(const ve_blob * model, int n_ctx);
// Applies the model's built-in chat template to [system, user] and decodes
// greedily until end-of-generation or max_tokens. Returns NULL on failure.
char *   ve_llm_generate(ve_llm * llm, const char * system, const char * user,
                         int max_tokens);
// Number of tokens `text` encodes to, or -1 on failure.
int      ve_llm_count_tokens(ve_llm * llm, const char * text);
void     ve_llm_free(ve_llm * llm);

void     ve_free(void * p);

#ifdef __cplusplus
}
#endif

#endif
