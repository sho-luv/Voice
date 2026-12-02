// Voice — local speech-to-text for macOS
// Copyright (C) 2026 Enfrosec LLC (dba Faraday Soft)
// SPDX-License-Identifier: GPL-3.0-or-later

// VoiceEngine.cpp — see VoiceEngine.h.
//
// Replaces the per-dictation `whisper-cli` / `llama-completion` subprocesses.
// Spawning those cost ~0.6 s (whisper) and ~0.95 s (llama) of process start,
// Metal init and model reload on every utterance, versus ~0.4 s and ~0.13 s of
// actual inference. Keeping the contexts resident in-process removes that.

#include "VoiceEngine.h"

#include "llama.h"
#include "parakeet.h"
#include "whisper.h"

#include <CommonCrypto/CommonDigest.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <cctype>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>

struct ve_asr {
    ve_asr_kind kind;
    whisper_context  * wctx = nullptr;
    parakeet_context * pctx = nullptr;
};

struct ve_llm {
    llama_model   * model = nullptr;
    llama_context * ctx   = nullptr;
    llama_sampler * smpl  = nullptr;
    const llama_vocab * vocab = nullptr;
    std::string tmpl;
    std::vector<llama_token> cached_prompt;
};

struct ve_vad {
    whisper_vad_context * ctx = nullptr;
};

struct ve_blob {
    unsigned char * data = nullptr;
    size_t size = 0;
};

static bool g_verbose = false;

static void ve_log(enum ggml_log_level level, const char * text, void *) {
    // CONT lines (e.g. the model-load progress dots) continue the previous
    // message, so they inherit its level rather than being filtered as-is.
    static enum ggml_log_level last = GGML_LOG_LEVEL_INFO;
    if (level != GGML_LOG_LEVEL_CONT) last = level;
    if (g_verbose || last >= GGML_LOG_LEVEL_ERROR) {
        fputs(text, stderr);
    }
}

static char * dup_string(const std::string & s) {
    char * out = static_cast<char *>(malloc(s.size() + 1));
    if (!out) return nullptr;
    memcpy(out, s.c_str(), s.size() + 1);
    return out;
}

void ve_init(bool verbose) {
    static std::once_flag once;
    g_verbose = verbose;
    std::call_once(once, [] {
        whisper_log_set(ve_log, nullptr);
        parakeet_log_set(ve_log, nullptr);
        llama_log_set(ve_log, nullptr);
        llama_backend_init();
    });
}

// MARK: - Verified model bytes

ve_blob * ve_blob_load_verified(const char * path, const char * sha256_hex,
                                long long max_bytes, ve_blob_status * status) {
    auto fail = [status](ve_blob_status s) -> ve_blob * {
        if (status) *status = s;
        return nullptr;
    };
    if (!path || !sha256_hex || strlen(sha256_hex) != CC_SHA256_DIGEST_LENGTH * 2) return fail(VE_BLOB_MISSING);

    // One descriptor for everything: no symlink at the last component, and it must be a regular file.
    const int fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return fail(VE_BLOB_MISSING);
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0
        || (max_bytes > 0 && st.st_size > max_bytes)) {
        close(fd);
        return fail(VE_BLOB_MISSING);
    }
    const size_t size = (size_t) st.st_size;
    auto * data = static_cast<unsigned char *>(malloc(size));
    if (!data) { close(fd); return fail(VE_BLOB_READ_FAIL); }

    size_t done = 0;
    while (done < size) {
        const size_t want = std::min<size_t>(size - done, (size_t) 64 << 20);
        const ssize_t got = read(fd, data + done, want);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) { free(data); close(fd); return fail(VE_BLOB_READ_FAIL); }
        done += (size_t) got;
    }
    close(fd);

    // Hash the bytes now in memory: these, and only these, are what the loaders parse.
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    for (size_t off = 0; off < size; ) {
        const size_t n = std::min<size_t>(size - off, (size_t) 1 << 30);
        CC_SHA256_Update(&ctx, data + off, (CC_LONG) n);
        off += n;
    }
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &ctx);
    static const char * hex = "0123456789abcdef";
    bool match = true;
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; ++i) {
        const char hi = (char) tolower((unsigned char) sha256_hex[2 * i]);
        const char lo = (char) tolower((unsigned char) sha256_hex[2 * i + 1]);
        if (hi != hex[digest[i] >> 4] || lo != hex[digest[i] & 0xf]) match = false;
    }
    if (!match) { free(data); return fail(VE_BLOB_MISMATCH); }

    auto * blob = new ve_blob();
    blob->data = data;
    blob->size = size;
    if (status) *status = VE_BLOB_OK;
    return blob;
}

void ve_blob_free(ve_blob * blob) {
    if (!blob) return;
    free(blob->data);
    delete blob;
}

// MARK: - Speech recognition

ve_asr * ve_asr_load(const ve_blob * model, ve_asr_kind kind) {
    if (!model || !model->data) return nullptr;
    auto * asr = new ve_asr();
    asr->kind = kind;
    if (kind == VE_ASR_PARAKEET) {
        parakeet_context_params cparams = parakeet_context_default_params();
        cparams.use_gpu = true;
        asr->pctx = parakeet_init_from_buffer_with_params(model->data, model->size, cparams);
        if (!asr->pctx) { delete asr; return nullptr; }
    } else {
        whisper_context_params cparams = whisper_context_default_params();
        cparams.use_gpu    = true;
        cparams.flash_attn = true;
        asr->wctx = whisper_init_from_buffer_with_params(model->data, model->size, cparams);
        if (!asr->wctx) { delete asr; return nullptr; }
    }
    return asr;
}

char * ve_asr_transcribe(ve_asr * asr, const float * pcm, int n_samples,
                         const char * prompt, const char * language, int n_threads) {
    if (!asr || !pcm || n_samples <= 0) return nullptr;
    std::string text;

    if (asr->kind == VE_ASR_PARAKEET) {
        parakeet_full_params params = parakeet_full_default_params(PARAKEET_SAMPLING_GREEDY);
        params.n_threads  = n_threads;
        params.no_context = true;
        if (parakeet_full(asr->pctx, params, pcm, n_samples) != 0) return nullptr;
        const int n = parakeet_full_n_segments(asr->pctx);
        for (int i = 0; i < n; ++i) {
            const char * seg = parakeet_full_get_segment_text(asr->pctx, i);
            if (!seg) continue;
            if (!text.empty() && seg[0] != ' ') text += ' ';
            text += seg;
        }
    } else {
        whisper_full_params params = whisper_full_default_params(WHISPER_SAMPLING_BEAM_SEARCH);
        // Wider beam than the default 5: better on ambiguous / whispered audio
        // and nearly free once the model is resident (batched decode on Metal).
        params.beam_search.beam_size = 8;
        params.n_threads        = n_threads;
        const bool autoDetect   = (language == nullptr || strcmp(language, "auto") == 0 || language[0] == '\0');
        // language "auto" makes whisper.cpp detect and transcribe. Note
        // detect_language must stay false — when true it detects and exits
        // without producing any text.
        params.language         = autoDetect ? "auto" : language;
        params.detect_language  = false;
        params.translate        = false;
        params.no_context       = true;
        params.no_timestamps    = true;
        params.suppress_nst     = true;  // drop "[music]"-style non-speech tokens
        params.print_progress   = false;
        params.print_realtime   = false;
        params.print_special    = false;
        params.print_timestamps = false;
        if (prompt && prompt[0]) params.initial_prompt = prompt;
        if (whisper_full(asr->wctx, params, pcm, n_samples) != 0) return nullptr;
        const int n = whisper_full_n_segments(asr->wctx);
        for (int i = 0; i < n; ++i) {
            const char * seg = whisper_full_get_segment_text(asr->wctx, i);
            if (seg) text += seg;
        }
    }
    return dup_string(text);
}

void ve_asr_free(ve_asr * asr) {
    if (!asr) return;
    if (asr->wctx) whisper_free(asr->wctx);
    if (asr->pctx) parakeet_free(asr->pctx);
    delete asr;
}

// MARK: - Voice activity detection

namespace {
struct blob_reader {
    const ve_blob * blob;
    size_t offset;
};
}

ve_vad * ve_vad_load(const ve_blob * model, int n_threads) {
    if (!model || !model->data) return nullptr;
    whisper_vad_context_params cparams = whisper_vad_default_context_params();
    cparams.n_threads = n_threads;
    // The model is under 1 MB: the CPU runs it far faster than real time, and
    // staying off Metal keeps it independent of the recognizer's GPU state.
    cparams.use_gpu   = false;
    blob_reader reader = { model, 0 };
    whisper_model_loader loader = {};
    loader.context = &reader;
    loader.read = [](void * ctx, void * output, size_t read_size) -> size_t {
        auto * r = static_cast<blob_reader *>(ctx);
        const size_t left = r->blob->size - r->offset;
        const size_t n = read_size < left ? read_size : left;
        if (n > 0) memcpy(output, r->blob->data + r->offset, n);
        // Past the end: zero-fill, as a short read of a file would leave the caller's buffer undefined.
        if (n < read_size) memset(static_cast<char *>(output) + n, 0, read_size - n);
        r->offset += n;
        return n;
    };
    loader.eof = [](void * ctx) -> bool {
        auto * r = static_cast<blob_reader *>(ctx);
        return r->offset >= r->blob->size;
    };
    loader.close = [](void *) {};
    whisper_vad_context * ctx = whisper_vad_init_with_params(&loader, cparams);
    if (!ctx) return nullptr;
    auto * vad = new ve_vad();
    vad->ctx = ctx;
    return vad;
}

int ve_vad_segments(ve_vad * vad, const float * pcm, int n_samples,
                    float max_speech_s, int * out, int max_segments) {
    if (!vad || !pcm || n_samples <= 0 || !out || max_segments <= 0) return -1;
    whisper_vad_params params = whisper_vad_default_params();
    // Short words ("yes", "no") must count as speech, and a breath between
    // words must not split a sentence. Padding is added by the caller.
    params.min_speech_duration_ms  = 100;
    params.min_silence_duration_ms = 200;
    params.speech_pad_ms           = 0;
    params.max_speech_duration_s   = max_speech_s;
    whisper_vad_segments * segs = whisper_vad_segments_from_samples(vad->ctx, params, pcm, n_samples);
    if (!segs) return -1;
    const int n = whisper_vad_segments_n_segments(segs);
    int count = 0;
    for (int i = 0; i < n && count < max_segments; ++i) {
        // Segment times are in centiseconds; 16 kHz audio has 160 samples in each.
        int start = (int) (whisper_vad_segments_get_segment_t0(segs, i) * 160.0f);
        int end   = (int) (whisper_vad_segments_get_segment_t1(segs, i) * 160.0f);
        if (start < 0) start = 0;
        if (end > n_samples) end = n_samples;
        if (end <= start) continue;
        out[2 * count]     = start;
        out[2 * count + 1] = end;
        ++count;
    }
    whisper_vad_free_segments(segs);
    return count;
}

void ve_vad_free(ve_vad * vad) {
    if (!vad) return;
    if (vad->ctx) whisper_vad_free(vad->ctx);
    delete vad;
}

// MARK: - Text cleanup LLM

ve_llm * ve_llm_load(const ve_blob * model, int n_ctx) {
    if (!model || !model->data) return nullptr;
    auto * llm = new ve_llm();

    llama_model_params mparams = llama_model_default_params();
    mparams.n_gpu_layers = 99;
    // Read from the verified bytes in memory, not the file: no mmap of a file that
    // could change underneath, so the tensors are the ones that were hashed.
    mparams.load_mode = LLAMA_LOAD_MODE_NONE;
    FILE * f = fmemopen(model->data, model->size, "rb");
    if (!f) { delete llm; return nullptr; }
    llm->model = llama_model_load_from_file_ptr(f, mparams);
    fclose(f);
    if (!llm->model) { delete llm; return nullptr; }
    llm->vocab = llama_model_get_vocab(llm->model);

    const char * tmpl = llama_model_chat_template(llm->model, nullptr);
    if (!tmpl) { ve_llm_free(llm); return nullptr; }
    llm->tmpl = tmpl;

    llama_context_params cparams = llama_context_default_params();
    cparams.n_ctx   = n_ctx;
    cparams.n_batch = n_ctx;
    cparams.no_perf = true;
    llm->ctx = llama_init_from_model(llm->model, cparams);
    if (!llm->ctx) { ve_llm_free(llm); return nullptr; }

    // Greedy: this is a rewrite task, not a creative one. Deterministic output
    // also makes the pipeline reproducible when debugging a bad cleanup.
    llm->smpl = llama_sampler_chain_init(llama_sampler_chain_default_params());
    llama_sampler_chain_add(llm->smpl, llama_sampler_init_greedy());
    return llm;
}

static bool tokenize(const llama_vocab * vocab, const std::string & text,
                     std::vector<llama_token> & out) {
    const int n = -llama_tokenize(vocab, text.c_str(), (int32_t) text.size(), nullptr, 0, true, true);
    if (n <= 0) return false;
    out.resize(n);
    return llama_tokenize(vocab, text.c_str(), (int32_t) text.size(), out.data(), n, true, true) >= 0;
}

int ve_llm_count_tokens(ve_llm * llm, const char * text) {
    if (!llm || !text) return -1;
    std::vector<llama_token> toks;
    return tokenize(llm->vocab, text, toks) ? (int) toks.size() : -1;
}

char * ve_llm_generate(ve_llm * llm, const char * system, const char * user, int max_tokens) {
    if (!llm || !system || !user) return nullptr;

    llama_chat_message msgs[2] = { { "system", system }, { "user", user } };
    std::vector<char> buf(strlen(system) + strlen(user) + 512);
    int len = llama_chat_apply_template(llm->tmpl.c_str(), msgs, 2, true, buf.data(), (int32_t) buf.size());
    if (len > (int) buf.size()) {
        buf.resize(len);
        len = llama_chat_apply_template(llm->tmpl.c_str(), msgs, 2, true, buf.data(), (int32_t) buf.size());
    }
    if (len < 0) return nullptr;

    std::vector<llama_token> prompt;
    if (!tokenize(llm->vocab, std::string(buf.data(), len), prompt)) return nullptr;

    const int n_ctx = (int) llama_n_ctx(llm->ctx);
    if ((int) prompt.size() >= n_ctx - 8) return nullptr;
    if ((int) prompt.size() + max_tokens > n_ctx) max_tokens = n_ctx - (int) prompt.size();

    size_t common = 0;
    while (common < llm->cached_prompt.size() && common + 1 < prompt.size()
           && llm->cached_prompt[common] == prompt[common]) ++common;
    auto memory = llama_get_memory(llm->ctx);
    if (!llama_memory_seq_rm(memory, 0, (llama_pos) common, -1)) {
        llama_memory_clear(memory, true);
        common = 0;
    }
    llm->cached_prompt.clear();
    llama_sampler_reset(llm->smpl);

    std::string out;
    llama_batch batch = llama_batch_get_one(prompt.data() + common, (int32_t) (prompt.size() - common));
    llama_token tok;
    for (int i = 0; i < max_tokens; ++i) {
        if (llama_decode(llm->ctx, batch) != 0) {
            llm->cached_prompt.clear();
            llama_memory_clear(memory, true);
            return nullptr;
        }
        if (i == 0) llm->cached_prompt = prompt;
        tok = llama_sampler_sample(llm->smpl, llm->ctx, -1);
        if (llama_vocab_is_eog(llm->vocab, tok)) break;
        char piece[256];
        const int n = llama_token_to_piece(llm->vocab, tok, piece, sizeof(piece), 0, false);
        if (n < 0) return nullptr;
        out.append(piece, n);
        batch = llama_batch_get_one(&tok, 1);
    }
    return dup_string(out);
}

void ve_llm_free(ve_llm * llm) {
    if (!llm) return;
    if (llm->smpl)  llama_sampler_free(llm->smpl);
    if (llm->ctx)   llama_free(llm->ctx);
    if (llm->model) llama_model_free(llm->model);
    delete llm;
}

void ve_free(void * p) { free(p); }
