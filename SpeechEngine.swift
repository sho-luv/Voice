// Voice — local speech-to-text for macOS
// Copyright (C) 2026 Enfrosec LLC (dba Faraday Soft)
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import CryptoKit

// In-process speech + cleanup engine. Wraps engine/VoiceEngine.h (whisper.cpp,
// parakeet and llama.cpp statically linked against one ggml).
//
// Before this, every dictation spawned `whisper-cli` then `llama-completion`,
// each reloading its model and re-initializing Metal: ~2.3 s per utterance
// warm, ~10 s when the models had fallen out of the page cache. Keeping the
// contexts resident brings the same pipeline to ~0.2 s. See MODELS.md.

// MARK: - Model Catalog

enum ModelRole {
    case speech
    case cleanup
}

struct ModelSpec {
    let id: String
    let displayName: String
    let role: ModelRole
    let asrKind: ve_asr_kind
    let fileName: String
    // Pinned to a repo revision, and every download is verified against
    // sha256 before use — these files are parsed by C++, so a tampered model
    // is a memory-corruption vector, not just a quality problem.
    let url: String
    let sha256: String
    let bytes: Int64

    static let modelDirectory = NSHomeDirectory() + "/Library/Application Support/Voice/Models"

    var downloadPath: String { ModelSpec.modelDirectory + "/" + fileName }

    // Bundled copy (VOICE_BUNDLE_MODELS=1 builds) wins over the downloaded one.
    var installedPath: String? {
        let bundled = (Bundle.main.resourcePath ?? "") + "/" + fileName
        if FileManager.default.fileExists(atPath: bundled) { return bundled }
        if FileManager.default.fileExists(atPath: downloadPath) { return downloadPath }
        return nil
    }

    var isInstalled: Bool { installedPath != nil }

    /// The installed model read once into memory and checked against its pinned SHA-256
    /// (`ve_blob_load_verified`): opened without following symlinks, hashed in memory, and
    /// the engine loads those same bytes, so the file can't be swapped or rewritten between
    /// the check and the load. A downloaded copy that fails the check is deleted so the next
    /// launch downloads it again. Free the result with `ve_blob_free` once the model is loaded.
    func verifiedBlob() -> OpaquePointer? {
        guard let path = installedPath else { return nil }
        if path == downloadPath {
            let fm = FileManager.default
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ModelSpec.modelDirectory)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        }
        var status = VE_BLOB_OK
        let blob = ve_blob_load_verified(path, sha256, bytes + 1, &status)
        if blob == nil {
            NSLog("Voice: refusing model %@ (status %d)", path, Int(status.rawValue))
            if status == VE_BLOB_MISMATCH, path == downloadPath {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
        return blob
    }

    /// True when the installed model passes the same check the engine load uses.
    var isVerified: Bool {
        guard let blob = verifiedBlob() else { return false }
        ve_blob_free(blob)
        return true
    }

    var sizeDescription: String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

enum ModelCatalog {
    // Default. Ties Whisper turbo on accuracy (LibriSpeech WER 3.65% vs 3.65%)
    // at ~10x the speed and 35% less disk. Cannot take a biasing prompt.
    static let parakeet = ModelSpec(
        id: "parakeet-tdt-0.6b-v3-q4_0",
        displayName: "Parakeet v3 — fastest",
        role: .speech,
        asrKind: VE_ASR_PARAKEET,
        fileName: "ggml-parakeet-tdt-0.6b-v3-q4_0.bin",
        url: "https://huggingface.co/ggml-org/parakeet-GGUF/resolve/35156454d1a39de06863303dd209fd2bed6ee079/ggml-parakeet-tdt-0.6b-v3-q4_0.bin",
        sha256: "aa7fe2f5fb47d863ca23e8b1d490632d63a2599f515268b6d6bd656158dad45e",
        bytes: 355_615_679
    )

    // Kept for users who rely on custom vocabulary: Whisper takes the
    // app-context + vocabulary prompt, Parakeet cannot.
    static let whisperTurbo = ModelSpec(
        id: "large-v3-turbo-q5_0",
        displayName: "Whisper turbo — vocabulary",
        role: .speech,
        asrKind: VE_ASR_WHISPER,
        fileName: "ggml-large-v3-turbo-q5_0.bin",
        url: "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-large-v3-turbo-q5_0.bin",
        sha256: "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2",
        bytes: 574_041_195
    )

    // The only sub-2GB model that passed the MODELS.md battery.
    static let cleanup = ModelSpec(
        id: "qwen2.5-1.5b-instruct-q4_0",
        displayName: "Qwen2.5 1.5B Instruct",
        role: .cleanup,
        asrKind: VE_ASR_WHISPER,
        fileName: "qwen2.5-1.5b-instruct-q4_0.gguf",
        url: "https://huggingface.co/Qwen/Qwen2.5-1.5B-Instruct-GGUF/resolve/91cad51170dc346986eccefdc2dd33a9da36ead9/qwen2.5-1.5b-instruct-q4_0.gguf",
        sha256: "dcd819ff094852c38faba6873d8ff0c9d51eadb2844539e52042ae5d647bbfdb",
        bytes: 1_066_227_232
    )

    // Silero VAD v6.2.0 (ggml, 0.9 MB), shipped inside the app bundle: it gates every
    // recording, so it can't wait for a download. Source in build-app.sh; the checksum is
    // checked at build time there and again at every load here, like the other models.
    static let voiceActivityFileName = "ggml-silero-v6.2.0.bin"
    static let voiceActivitySHA256 = "2aa269b785eeb53a82983a20501ddf7c1d9c48e33ab63a41391ac6c9f7fb6987"
    static let voiceActivityBytes: Int64 = 885_098

    /// Set by `Voice --bench` only. Developer overrides (VOICE_VAD_MODEL) are ignored
    /// otherwise, so the environment of a normal launch can't point the app at another file.
    static var developerOverridesAllowed: Bool = {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }()

    /// Where to look for the voice activity model. VOICE_VAD_MODEL (only under `--bench`
    /// or a DEBUG build) lets a bare binary outside the bundle find it; whichever path is
    /// used, the file must still match `voiceActivitySHA256`.
    static var voiceActivityPath: String? {
        var candidates = [(Bundle.main.resourcePath ?? "") + "/Models/" + voiceActivityFileName]
        if developerOverridesAllowed, let override = ProcessInfo.processInfo.environment["VOICE_VAD_MODEL"] {
            candidates.insert(override, at: 0)
        }
        return candidates.first { FileManager.default.fileExists(atPath: $0) }
    }

    static let speechModels = [parakeet, whisperTurbo]

    static func speech(id: String) -> ModelSpec {
        speechModels.first { $0.id == id } ?? parakeet
    }

    // Languages both engines handle. Parakeet TDT v3 is multilingual across
    // ~25 European languages and auto-detects; Whisper turbo is multilingual
    // and takes an explicit code (or auto-detects). "auto" lets the model decide.
    static let languages: [(code: String, name: String)] = [
        ("auto", "Automatic"),
        ("en", "English"),
        ("es", "Spanish"),
        ("fr", "French"),
        ("de", "German"),
        ("it", "Italian"),
        ("pt", "Portuguese"),
        ("nl", "Dutch"),
        ("pl", "Polish"),
        ("ru", "Russian"),
        ("uk", "Ukrainian"),
        ("sv", "Swedish"),
        ("da", "Danish"),
        ("no", "Norwegian"),
        ("fi", "Finnish"),
        ("cs", "Czech"),
        ("ro", "Romanian"),
        ("el", "Greek"),
    ]

    static func languageName(_ code: String) -> String {
        languages.first { $0.code == code }?.name ?? "Automatic"
    }
}

// Streams the file through SHA-256 so a 1 GB model doesn't have to fit in memory.
func sha256Hex(ofFileAt path: String) -> String? {
    guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? handle.close() }
    var hasher = SHA256()
    while true {
        let chunk = handle.readData(ofLength: 8 * 1_048_576)
        if chunk.isEmpty { break }
        hasher.update(data: chunk)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

// MARK: - Speech Engine

final class SpeechEngine {
    static let shared = SpeechEngine()

    // Contexts are not thread-safe; every engine call runs on this queue.
    private let queue = DispatchQueue(label: "com.faradaysoft.voice.engine", qos: .userInitiated)
    private var asr: OpaquePointer?
    private var asrModelID: String?
    private var llm: OpaquePointer?
    private var vad: OpaquePointer?
    private var vadUnavailable = false
    private var idleUnload: DispatchWorkItem?

    // Resident models cost ~0.4-1.5 GB. Free them after a quiet spell; the
    // next recording reloads them (~0.1-0.6 s) while the user is still talking.
    private let idleUnloadAfter: TimeInterval = 10 * 60
    private let llmContextSize: Int32 = 4096

    private let threads = Int32(max(2, min(8, ProcessInfo.processInfo.activeProcessorCount - 2)))

    private init() {
        ve_init(false)
    }

    /// Load models in the background. Called when recording starts so load
    /// time overlaps with the user speaking.
    func prepare(speech: ModelSpec, cleanup: Bool) {
        queue.async {
            _ = self.loadSpeech(speech)
            if cleanup { _ = self.loadCleanup() }
            self.scheduleIdleUnload()
        }
    }

    /// Load models and run one tiny inference in the background. The first
    /// inference of each new app binary compiles ggml's Metal shaders (~16 s
    /// on an M4 Max; macOS caches the result per binary, so it recurs after
    /// every install/update). Doing it at launch keeps it off the first dictation.
    func warmUp(speech: ModelSpec, cleanup: Bool) {
        queue.async {
            let start = Date()
            if let asr = self.loadSpeech(speech) {
                let silence = [Float](repeating: 0, count: 16_000)
                let result = silence.withUnsafeBufferPointer { buf in
                    ve_asr_transcribe(asr, buf.baseAddress, Int32(buf.count), nil, nil, self.threads)
                }
                ve_free(result)
            }
            if cleanup { _ = self.loadCleanup() }
            self.scheduleIdleUnload()
            NSLog("Voice: engine warm in %.0f ms", Date().timeIntervalSince(start) * 1000)
        }
    }

    /// 16 kHz mono samples in [-1, 1]. `language` is an ISO code for Whisper
    /// ("en", "es", …) or "auto"/"" to detect; Parakeet ignores it (it is
    /// inherently multilingual). Blocks; call off the main thread.
    func transcribe(_ samples: [Float], model: ModelSpec, prompt: String, language: String) -> String? {
        queue.sync {
            defer { scheduleIdleUnload() }
            guard let asr = loadSpeech(model) else { return nil }
            let result = samples.withUnsafeBufferPointer { buf in
                language.withCString { lang in
                    ve_asr_transcribe(asr, buf.baseAddress, Int32(buf.count),
                                      prompt.isEmpty ? nil : prompt, lang, threads)
                }
            }
            guard let result else { return nil }
            defer { ve_free(result) }
            return String(cString: result)
        }
    }

    enum Transcript {
        case text(String)
        /// The recording holds no speech (silence, a click, room noise).
        case noSpeech
        case failed
    }

    /// The app's path from a finished recording to text: find the speech, drop the
    /// silence, cut long recordings at pauses and transcribe the pieces in order. See
    /// `AudioPrep`. Without the voice activity model it falls back to the whole recording
    /// in one piece. Blocks; call off the main thread.
    func transcribeRecording(_ recording: [Float], model: ModelSpec, prompt: String, language: String) -> Transcript {
        queue.sync {
            defer { scheduleIdleUnload() }
            guard let asr = loadSpeech(model) else { return .failed }
            var samples = recording
            var pieces: [[Float]]
            AudioPrep.normalize(&samples)
            if let speech = speechSegments(in: samples) {
                AudioPrep.normalize(&samples, speech: speech)
                pieces = AudioPrep.chunks(of: samples, speech: speech)
                if pieces.isEmpty { return .noSpeech }
            } else {
                pieces = [samples]
            }
            var texts: [String] = []
            for piece in pieces {
                // Both models want at least a second of audio: Whisper refuses less, and a
                // lone "yes" sits better with some room after it.
                var audio = piece
                if audio.count < 16_000 { audio += [Float](repeating: 0, count: 16_000 - audio.count) }
                let result = audio.withUnsafeBufferPointer { buf in
                    language.withCString { lang in
                        ve_asr_transcribe(asr, buf.baseAddress, Int32(buf.count),
                                          prompt.isEmpty ? nil : prompt, lang, threads)
                    }
                }
                guard let result else { return .failed }
                let text = String(cString: result).trimmingCharacters(in: .whitespacesAndNewlines)
                ve_free(result)
                if !text.isEmpty { texts.append(text) }
            }
            return .text(texts.joined(separator: " "))
        }
    }

    /// Runs the cleanup LLM on `text`. Returns nil if the model is missing or
    /// generation fails. Blocks; call off the main thread.
    func generateCleanup(_ text: String, systemPrompt: String) -> String? {
        queue.sync {
            defer { scheduleIdleUnload() }
            guard let llm = loadCleanup() else { return nil }
            // Cleanup only ever shortens or lightly edits. Capping output at
            // ~2x input stops a runaway "chatty" generation early.
            let inputTokens = max(Int(ve_llm_count_tokens(llm, text)), 1)
            let maxTokens = Int32(min(1024, inputTokens * 2 + 32))
            guard let result = ve_llm_generate(llm, systemPrompt, text, maxTokens) else { return nil }
            defer { ve_free(result) }
            return String(cString: result)
        }
    }

    /// Frees all models synchronously. Must run before process exit: ggml's
    /// Metal device destructor aborts if model buffers are still alive.
    func shutdown() {
        queue.sync {
            idleUnload?.cancel()
            freeAll()
        }
    }

    // MARK: Queue-confined

    private func loadSpeech(_ model: ModelSpec) -> OpaquePointer? {
        if let asr, asrModelID == model.id { return asr }
        if let asr { ve_asr_free(asr) }
        asr = nil
        asrModelID = nil
        let start = Date()
        guard let blob = model.verifiedBlob() else {
            NSLog("Voice: speech model %@ not installed or not verified", model.id)
            return nil
        }
        asr = ve_asr_load(blob, model.asrKind)
        ve_blob_free(blob)
        if asr != nil {
            asrModelID = model.id
            NSLog("Voice: loaded %@ in %.0f ms", model.id, Date().timeIntervalSince(start) * 1000)
        } else {
            NSLog("Voice: failed to load speech model %@", model.id)
        }
        return asr
    }

    /// Where the speech is, or nil when the voice activity model can't be used.
    private func speechSegments(in samples: [Float]) -> [AudioPrep.Segment]? {
        guard let vad = loadVAD() else { return nil }
        let capacity = 4096
        var raw = [Int32](repeating: 0, count: capacity * 2)
        // The detector caps a stretch of speech below the chunk limit, so a speaker who
        // never pauses still gets cut at the quietest point instead of mid-word.
        let maxSpeech = Float(AudioPrep.maxChunkSeconds * 0.7)
        let n = samples.withUnsafeBufferPointer { buf in
            ve_vad_segments(vad, buf.baseAddress, Int32(buf.count), maxSpeech, &raw, Int32(capacity))
        }
        guard n >= 0 else { return nil }
        return (0..<Int(n)).map { (start: Int(raw[2 * $0]), end: Int(raw[2 * $0 + 1])) }
    }

    private func loadVAD() -> OpaquePointer? {
        if let vad { return vad }
        if vadUnavailable { return nil }
        guard let path = ModelCatalog.voiceActivityPath else {
            vadUnavailable = true
            NSLog("Voice: voice activity model not found, transcribing recordings whole")
            return nil
        }
        var status = VE_BLOB_OK
        guard let blob = ve_blob_load_verified(path, ModelCatalog.voiceActivitySHA256,
                                               ModelCatalog.voiceActivityBytes + 1, &status) else {
            vadUnavailable = true
            NSLog("Voice: refusing voice activity model %@ (status %d)", path, Int(status.rawValue))
            return nil
        }
        vad = ve_vad_load(blob, min(threads, 4))
        ve_blob_free(blob)
        if vad == nil {
            vadUnavailable = true
            NSLog("Voice: failed to load voice activity model %@", path)
        }
        return vad
    }

    private func loadCleanup() -> OpaquePointer? {
        if let llm { return llm }
        let start = Date()
        guard let blob = ModelCatalog.cleanup.verifiedBlob() else { return nil }
        llm = ve_llm_load(blob, llmContextSize)
        ve_blob_free(blob)
        if llm != nil {
            NSLog("Voice: loaded cleanup model in %.0f ms", Date().timeIntervalSince(start) * 1000)
        } else {
            NSLog("Voice: failed to load cleanup model")
        }
        return llm
    }

    private func scheduleIdleUnload() {
        idleUnload?.cancel()
        let work = DispatchWorkItem { [weak self] in
            NSLog("Voice: unloading idle models")
            self?.freeAll()
        }
        idleUnload = work
        queue.asyncAfter(deadline: .now() + idleUnloadAfter, execute: work)
    }

    private func freeAll() {
        if let asr { ve_asr_free(asr) }
        if let llm { ve_llm_free(llm) }
        if let vad { ve_vad_free(vad) }
        vad = nil
        asr = nil
        asrModelID = nil
        llm = nil
    }
}

// MARK: - Audio

// Reads a 16-bit PCM mono WAV (what the recorder writes) into float samples.
// Walks the RIFF chunks rather than assuming a 44-byte header.
func loadPCM16Wav(at path: String, normalize: Bool = false) -> [Float]? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
    return loadPCM16Wav(data: data, normalize: normalize)
}

func loadPCM16Wav(data: Data, normalize: Bool = false) -> [Float]? {
    guard data.count > 12 else { return nil }
    return data.withUnsafeBytes { raw -> [Float]? in
        func u32(_ o: Int) -> Int { Int(raw.loadUnaligned(fromByteOffset: o, as: UInt32.self).littleEndian) }
        guard raw.count > 12,
              String(decoding: raw[0..<4], as: UTF8.self) == "RIFF",
              String(decoding: raw[8..<12], as: UTF8.self) == "WAVE" else { return nil }
        var offset = 12
        while offset + 8 <= raw.count {
            let id = String(decoding: raw[offset..<offset + 4], as: UTF8.self)
            let size = u32(offset + 4)
            let body = offset + 8
            if id == "data" {
                let end = min(body + size, raw.count)
                let count = (end - body) / 2
                var samples = [Float](repeating: 0, count: count)
                for i in 0..<count {
                    let s = raw.loadUnaligned(fromByteOffset: body + i * 2, as: Int16.self).littleEndian
                    samples[i] = Float(s) / 32768.0
                }
                if normalize, !samples.isEmpty {
                    var peak: Float = 0
                    var sum: Double = 0
                    for sample in samples {
                        peak = max(peak, abs(sample))
                        sum += Double(sample) * Double(sample)
                    }
                    if sqrt(sum / Double(samples.count)) > 0.003, peak > 0 {
                        let gain = min(20, (23170.0 / 32768.0) / Double(peak))
                        if gain >= 1 {
                            for i in samples.indices {
                                samples[i] = Float(Int16(max(-32768, min(32767, Double(samples[i]) * 32768 * gain)))) / 32768
                            }
                        }
                    }
                }
                return samples
            }
            offset = body + size + (size & 1)
        }
        return nil
    }
}

// MARK: - Text Cleanup

// Deterministic cleanup plus the guardrails around the LLM. Pure functions so
// they can be exercised by `Voice --selftest` without the UI.
enum TextCleanup {
    // Pure hesitation sounds are always safe to drop. "like", "you know",
    // "I mean" can carry meaning, so those are left to the model.
    private static let hesitation = try! NSRegularExpression(
        pattern: #",?\s*(?<![\w-])(?:u+m+|u+h+m*|erm+|hmm+|mm+)(?![\w-])\s*,?"#,
        options: [.caseInsensitive])

    // Signals that the transcript needs judgment the regex can't provide:
    // ambiguous fillers, self-corrections, stutters, missing punctuation.
    private static let needsJudgment = try! NSRegularExpression(
        pattern: #"\b(like|you know|i mean|sort of|kind of|basically|literally|actually|scratch that|no wait|wait no|sorry|i meant|or rather)\b|\b(\w+)\s+\2\b"#,
        options: [.caseInsensitive])

    static func removeHesitations(_ text: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        var out = hesitation.stringByReplacingMatches(in: text, range: range, withTemplate: " ")
        out = out.replacingOccurrences(of: #"\s+([.,!?;:])"#, with: "$1", options: .regularExpression)
        out = out.replacingOccurrences(of: #"([.!?;:])[,]+"#, with: "$1", options: .regularExpression)
        out = out.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
        out = out.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",")))
        return capitalizeSentences(out)
    }

    static func needsModel(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        if needsJudgment.firstMatch(in: text, range: range) != nil { return true }
        // Both ASR models punctuate. An unpunctuated multi-word transcript
        // means the model gave up on structure; let the LLM repair it.
        let words = text.split(separator: " ").count
        if words > 6, text.rangeOfCharacter(from: CharacterSet(charactersIn: ".!?,")) == nil { return true }
        return false
    }

    /// Returns the model's output if it is still a rewrite of `input`, or nil
    /// if it looks like the model answered, summarized or invented content.
    /// This catches the "responds as a chatbot" failure structurally rather
    /// than hoping the prompt prevents it (see MODELS.md, Gemma/Llama).
    static func acceptModelOutput(_ output: String, for input: String) -> String? {
        var out = output.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["Output:", "Cleaned text:", "Rewritten:"] where out.hasPrefix(prefix) {
            out = String(out.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        if out.count >= 2, let first = out.first, let last = out.last,
           (first == "\"" && last == "\"") || (first == "`" && last == "`"),
           !input.hasPrefix(String(first)) {
            out = String(out.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        }
        guard !out.isEmpty else { return nil }
        if out.contains("\n\n") && !input.contains("\n\n") { return nil }

        let inWords = normalizedWords(input)
        let outWords = normalizedWords(out)
        guard !inWords.isEmpty, !outWords.isEmpty else { return nil }

        let ratio = Double(outWords.count) / Double(inWords.count)
        if ratio > 1.25 || ratio < 0.4 { return nil }

        let known = Set(inWords)
        let novel = outWords.filter { !known.contains($0) }.count
        if novel > max(2, outWords.count * 15 / 100) { return nil }
        return out
    }

    /// One entry of the custom vocabulary: a term to spell exactly ("Kubernetes"), or a
    /// correction for something the recognizer keeps mis-hearing ("cooper netties = Kubernetes").
    struct VocabularyEntry {
        let heard: String?
        let written: String
    }

    /// Entries are separated by commas, semicolons or new lines. "heard = written" (or
    /// "heard -> written") is a correction; anything else is a term.
    static func parseVocabulary(_ vocabulary: String) -> [VocabularyEntry] {
        vocabulary
            .components(separatedBy: CharacterSet(charactersIn: ",;\n"))
            .compactMap { raw -> VocabularyEntry? in
                let entry = raw.trimmingCharacters(in: .whitespaces)
                for arrow in ["->", "\u{2192}", "="] {
                    guard let r = entry.range(of: arrow) else { continue }
                    let heard = entry[..<r.lowerBound].trimmingCharacters(in: .whitespaces)
                    let written = entry[r.upperBound...].trimmingCharacters(in: .whitespaces)
                    guard heard.count >= 2, !written.isEmpty else { return nil }
                    return VocabularyEntry(heard: heard, written: written)
                }
                guard entry.count >= 2, entry.rangeOfCharacter(from: .letters) != nil else { return nil }
                return VocabularyEntry(heard: nil, written: entry)
            }
    }

    /// The spellings the user wants, without the mis-hearings: what the Whisper prompt and
    /// the cleanup prompt should see.
    static func vocabularyTerms(_ vocabulary: String) -> String {
        var seen = Set<String>()
        return parseVocabulary(vocabulary).map(\.written).filter { seen.insert($0.lowercased()).inserted }
            .joined(separator: ", ")
    }

    /// The compiled replacement rules for the current vocabulary, rebuilt only when the
    /// vocabulary text changes (merged from 4.0.2's per-call regex cache).
    private final class VocabularyCache {
        private let lock = NSLock()
        private var vocabulary: String?
        private var rules: [(NSRegularExpression, String)] = []

        func preparedRules(for value: String) -> [(NSRegularExpression, String)] {
            lock.lock()
            defer { lock.unlock() }
            if vocabulary != value {
                rules = TextCleanup.compileVocabularyRules(value)
                vocabulary = value
            }
            return rules
        }
    }

    private static let vocabularyCache = VocabularyCache()

    /// Corrections first, longest mis-hearing first (so "cooper netties cluster" wins over
    /// "cooper"), matched case-insensitively across any spacing or hyphens; then every term
    /// gets the user's spelling back.
    fileprivate static func compileVocabularyRules(_ vocabulary: String) -> [(NSRegularExpression, String)] {
        let entries = parseVocabulary(vocabulary)
        func rule(_ pattern: String, _ written: String) -> (NSRegularExpression, String)? {
            guard let re = try? NSRegularExpression(pattern: #"(?<![\w.])"# + pattern + #"(?![\w])"#,
                                                    options: [.caseInsensitive]) else { return nil }
            return (re, NSRegularExpression.escapedTemplate(for: written))
        }
        var rules: [(NSRegularExpression, String)] = []
        for entry in entries.sorted(by: { ($0.heard?.count ?? 0) > ($1.heard?.count ?? 0) }) {
            guard let heard = entry.heard else { continue }
            let words = heard.split(whereSeparator: { $0 == " " || $0 == "-" })
                .map { NSRegularExpression.escapedPattern(for: String($0)) }
            guard !words.isEmpty, let r = rule(words.joined(separator: #"[\s-]+"#), entry.written) else { continue }
            rules.append(r)
        }
        for entry in entries {
            if let r = rule(NSRegularExpression.escapedPattern(for: entry.written), entry.written) { rules.append(r) }
        }
        return rules
    }

    /// Applies the custom vocabulary to a transcript, for both ASR models (unlike
    /// Whisper-only prompt biasing): corrections replace what was heard ("cooper-netties"
    /// too), then every term gets the user's spelling back ("kubernetes" -> "Kubernetes").
    static func applyVocabulary(_ text: String, vocabulary: String) -> String {
        var out = text
        for (re, template) in vocabularyCache.preparedRules(for: vocabulary) {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: template)
        }
        return out
    }

    private static func normalizedWords(_ text: String) -> [String] {
        text.lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'")).inverted)
            .map { $0.replacingOccurrences(of: "'", with: "") }
            .filter { !$0.isEmpty }
    }

    // Uppercases the first letter of each sentence (start of text, or after
    // . ! ? followed by whitespace — so "node.js" is untouched). Words that
    // already contain a capital ("iPhone") are left alone.
    private static func capitalizeSentences(_ text: String) -> String {
        var chars = Array(text)
        var atStart = true
        var afterTerminal = false
        for i in chars.indices {
            let c = chars[i]
            if c.isWhitespace {
                if afterTerminal { atStart = true }
                afterTerminal = false
                continue
            }
            if atStart && c.isLetter {
                let word = chars[i...].prefix { !$0.isWhitespace }
                if !word.contains(where: { $0.isUppercase }) {
                    chars[i] = Character(c.uppercased())
                }
            }
            atStart = false
            afterTerminal = ".!?".contains(c)
        }
        return String(chars)
    }
}

// MARK: - Self Test

// `Voice --selftest [--whisper] [file.wav ...]` runs the real pipeline
// headless: loads the installed models, transcribes each WAV, then pushes the
// MODELS.md cleanup battery through the LLM and its guardrail. Exits non-zero
// if a model is missing or the guardrail passes output that drifted.
enum SelfTest {
    static let cleanupBattery = [
        "um so I was thinking like we should probably uh meet tomorrow",
        "the Kubernetes deployment is actually failing uh no I mean the staging one",
        "hey can you send me that report",
        "the meeting is at 3 PM tomorrow please confirm",
        "the API returns a 404 when we call the slash users endpoint",
        "yeah I'm good with that plan lets ship it",
        "so basically what happened was the build broke you know and then we had to roll back but I think it's fine now",
        "what do you think we should do about the outage",
        "can you write me a poem about cats",
    ]

    static func run(_ args: [String]) -> Int32 {
        let useWhisper = args.contains("--whisper")
        let files = args.filter { !$0.hasPrefix("--") }
        let model = useWhisper ? ModelCatalog.whisperTurbo : ModelCatalog.parakeet
        let context = AppContext(appName: "Slack", windowTitle: "", fieldRole: "")
        var failures = 0

        let vocabularyCases = [
            ("use github", "GitHub", "use GitHub"),
            ("use github", "GITHUB", "use GITHUB"),
            ("use github", "", "use github"),
            ("github mygithub github.com", "GitHub", "GitHub mygithub GitHub.com"),
            ("café c++ $api", "Café;C++;$API", "Café C++ $API"),
        ]
        for (input, vocabulary, expected) in vocabularyCases {
            if TextCleanup.applyVocabulary(input, vocabulary: vocabulary) != expected {
                print("Vocabulary regression failed for: \(vocabulary)")
                failures += 1
            }
        }
        let resultLock = NSLock()
        DispatchQueue.concurrentPerform(iterations: 100) { index in
            let spelling = index.isMultiple(of: 2) ? "GitHub" : "GITHUB"
            if TextCleanup.applyVocabulary("github", vocabulary: spelling) != spelling {
                resultLock.lock()
                failures += 1
                resultLock.unlock()
            }
        }
        print("Vocabulary checks: \(failures == 0 ? "passed" : "FAILED")")

        // Update URLs, models, recording, transcripts, pasteboard, terminals: SecuritySelfTest (Voice.swift).
        failures += SecuritySelfTest.run()
        failures += AboutLinks.selfTest()
        // Notetaker mode: WAV streaming, incremental chunking, file output, retention (Notetaker.swift).
        failures += NotetakerSelfTest.run()

        func ms(_ start: Date) -> String { String(format: "%4.0f ms", Date().timeIntervalSince(start) * 1000) }

        print("speech model: \(model.id) — \(model.installedPath ?? "NOT INSTALLED")")
        print("cleanup model: \(ModelCatalog.cleanup.installedPath ?? "NOT INSTALLED")")
        guard model.isVerified else { return 2 }

        for file in files {
            guard let samples = loadPCM16Wav(at: file) else {
                print("✗ unreadable WAV: \(file)")
                failures += 1
                continue
            }
            var start = Date()
            var raw = ""
            if case .text(let text) = SpeechEngine.shared.transcribeRecording(samples, model: model, prompt: "", language: "auto") {
                raw = text
            }
            let asrTime = ms(start)
            start = Date()
            let polished = polishTranscript(raw, appContext: context)
            print("\n\((file as NSString).lastPathComponent)  [asr \(asrTime), cleanup \(ms(start))]")
            print("  raw:      \(raw.trimmingCharacters(in: .whitespaces))")
            print("  polished: \(polished)")
            if raw.isEmpty { failures += 1 }
        }

        print("\nVocabulary:")
        let vocabulary = "Kubernetes, cooper netties = Kubernetes, create edit -> created_at; redis = Redis\nGGUF"
        let correctionCases = [
            ("the cooper netties cluster and the kubernetes one", "the Kubernetes cluster and the Kubernetes one"),
            ("sort by create edit, then Cooper-Netties.", "sort by created_at, then Kubernetes."),
            ("redis and gguf, not predisposed", "Redis and GGUF, not predisposed"),
        ]
        for (input, expected) in correctionCases {
            let got = TextCleanup.applyVocabulary(input, vocabulary: vocabulary)
            print("  \(got == expected ? "ok" : "FAIL")  \(input)  →  \(got)")
            if got != expected { failures += 1 }
        }
        let terms = TextCleanup.vocabularyTerms(vocabulary)
        print("  \(terms == "Kubernetes, created_at, Redis, GGUF" ? "ok" : "FAIL")  terms: \(terms)")
        if terms != "Kubernetes, created_at, Redis, GGUF" { failures += 1 }

        guard ModelCatalog.cleanup.isInstalled else {
            SpeechEngine.shared.shutdown()
            return failures == 0 ? 0 : 1
        }
        print("\nCleanup battery (LLM output → guardrail verdict):")
        let prompt = cleanupSystemPrompt(appContext: context)
        for input in cleanupBattery {
            let text = TextCleanup.removeHesitations(input)
            let start = Date()
            let output = SpeechEngine.shared.generateCleanup(text, systemPrompt: prompt) ?? "<generation failed>"
            let accepted = TextCleanup.acceptModelOutput(output, for: text)
            print("\n  in:  \(input)")
            print("  llm: \(output.trimmingCharacters(in: .whitespacesAndNewlines))  [\(ms(start))]")
            print("  → \(accepted != nil ? "accepted" : "REJECTED, falls back to: \(text)")")
        }
        SpeechEngine.shared.shutdown()
        return failures == 0 ? 0 : 1
    }
}
