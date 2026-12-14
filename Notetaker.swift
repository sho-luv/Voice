// Voice — local speech-to-text for macOS
// Copyright (C) 2026 Enfrosec LLC (dba Faraday Soft)
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

// MARK: - Notetaker mode
//
// A passive, long-running capture for meetings. Unlike push-to-talk / hands-free
// dictation, Notetaker NEVER injects text into the focused app: it writes the
// audio and the transcript to files and nothing else, so the user can keep
// working while it records.
//
// Why a separate path from the dictation pipeline (AppDelegate, RecordingBuffer):
// - Meetings run an hour or more. RecordingBuffer holds everything in RAM and the
//   dictation path only transcribes once, on stop — unworkable at that length and
//   a total loss if the app crashes or quits mid-meeting.
// - Notetaker therefore STREAMS audio to a WAV on disk as it records (WavFileWriter,
//   constant memory) and transcribes INCREMENTALLY: every ~30 s it cuts the buffered
//   audio at the quietest nearby point, transcribes that slice, and appends the text
//   to the transcript file. A crash loses at most the last partial window.
// - It owns its own AudioCapture and touches none of the dictation state machine
//   (appState, audioCapture, recording), so hold-fn behaviour is unchanged and the
//   two can run at the same time.
//
// Accessibility is not needed (nothing is injected); only the microphone is.

/// Streams 16 kHz mono Int16 PCM to a `.wav` on disk, patching the RIFF/data sizes
/// on `finish()`. Owner-only from the first byte, opened `O_NOFOLLOW` — the same
/// handling `Settings.saveTranscript` uses for text, so a meeting's audio can't be
/// read or swapped by another process.
final class WavFileWriter {
    private let lock = NSLock()
    private var fd: Int32
    private var dataBytes: UInt64 = 0
    private let sampleRate: UInt32

    init?(path: String, sampleRate: UInt32 = UInt32(AudioCapture.sampleRate)) {
        self.sampleRate = sampleRate
        fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            NSLog("Voice: notetaker could not open WAV %@ (errno %d)", path, errno)
            return nil
        }
        fchmod(fd, 0o600)
        // 44-byte placeholder header; sizes are patched in finish().
        let header = WavFileWriter.header(dataBytes: 0, sampleRate: sampleRate)
        _ = header.withUnsafeBytes { ptr in write(fd, ptr.baseAddress, ptr.count) }
    }

    /// Appends one buffer of samples. Called on the capture queue.
    func append(_ frames: UnsafePointer<Int16>, count: Int) {
        guard count > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        guard fd >= 0 else { return }
        let byteCount = count * 2
        // Int16 is host-endian (little-endian on arm64 and x86_64), which is also
        // WAV's byte order, so the raw bytes go straight out.
        _ = UnsafeRawPointer(frames).withMemoryRebound(to: UInt8.self, capacity: byteCount) { p in
            write(fd, p, byteCount)
        }
        dataBytes += UInt64(byteCount)
    }

    /// Patches the header with the real sizes and closes the file. Safe to call twice.
    func finish() {
        lock.lock(); defer { lock.unlock() }
        guard fd >= 0 else { return }
        let total = min(dataBytes, UInt64(UInt32.max) - 44)
        patch(offset: 4, value: UInt32(36 + total))   // RIFF chunk size
        patch(offset: 40, value: UInt32(total))        // data chunk size
        close(fd)
        fd = -1
    }

    private func patch(offset: off_t, value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { ptr in _ = pwrite(fd, ptr.baseAddress, 4, offset) }
    }

    /// A canonical 44-byte PCM16 mono WAV header.
    static func header(dataBytes: UInt32, sampleRate: UInt32) -> Data {
        var d = Data(capacity: 44)
        func str(_ s: String) { d.append(contentsOf: s.utf8) }
        func u32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { d.append(contentsOf: $0) } }
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        str("RIFF"); u32(36 + dataBytes); str("WAVE")
        str("fmt "); u32(16); u16(1); u16(channels); u32(sampleRate); u32(byteRate); u16(blockAlign); u16(bitsPerSample)
        str("data"); u32(dataBytes)
        return d
    }
}

/// Appends UTF-8 text to a transcript `.txt` as the session runs, so the file on
/// disk grows with the meeting instead of appearing only at the end. Owner-only,
/// `O_NOFOLLOW`, same as the dictation transcript writer.
final class NotetakerTranscriptWriter {
    private let lock = NSLock()
    private var fd: Int32
    private var wroteAny = false

    init?(path: String) {
        fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            NSLog("Voice: notetaker could not open transcript %@ (errno %d)", path, errno)
            return nil
        }
        fchmod(fd, 0o600)
    }

    /// Appends one chunk of transcript. Chunks are joined with a single space so the
    /// file reads as one running transcript. Empty chunks are ignored.
    func append(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        guard fd >= 0 else { return }
        let piece = wroteAny ? " " + trimmed : trimmed
        if let data = piece.data(using: .utf8) {
            _ = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        }
        wroteAny = true
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        guard fd >= 0 else { return }
        // A trailing newline so the file ends cleanly if something appends later.
        if wroteAny { _ = "\n".withCString { write(fd, $0, 1) } }
        Darwin.close(fd)
        fd = -1
    }
}

/// A passive meeting recorder: streams audio to disk and transcribes it incrementally.
final class NotetakerSession {
    struct Paths {
        let folder: String
        let wav: String
        let transcript: String
        let stem: String
    }

    // Tuning. A ~30 s window keeps each incremental decode short while giving the
    // recognizer enough context; the cut is snapped into the quietest 200 ms found in
    // the last 4 s, so a window boundary rarely lands inside a word.
    static let flushWindowSamples = Int(AudioCapture.sampleRate) * 30
    static let searchSpanSamples = Int(AudioCapture.sampleRate) * 4
    static let silenceWindowSamples = Int(Double(AudioCapture.sampleRate) * 0.2)
    static let minFlushSamples = Int(AudioCapture.sampleRate) * 5

    private let lock = NSLock()
    private var pending: [Int16] = []
    private var flushing = false
    private var capture: AudioCapture?
    private var writer: WavFileWriter?
    private var transcriptWriter: NotetakerTranscriptWriter?
    private var paths: Paths?
    private var transcribe: (([Float]) -> String?)?
    private let work = DispatchQueue(label: "net.sholuv.voice.notetaker.transcribe", qos: .utility)

    /// True while a meeting is being recorded. Read on the main thread.
    private(set) var isRecording = false

    /// Called on the main thread whenever `isRecording` flips, so the menu bar can refresh.
    var onStateChange: (() -> Void)?

    /// AI NOTES SEAM (v1 ships no summary; see the task decision).
    /// Set this to post-process a finished session — e.g. run the transcript through
    /// `SpeechEngine.generateCleanup` / a local llama notes prompt and write
    /// `<stem>-notes.txt` beside the raw transcript. It runs once, on the work queue,
    /// after the transcript file is closed and the audio is finalized. Leaving it nil
    /// keeps v1 to a raw transcript with no llama involvement.
    var onSessionFinished: ((Paths) -> Void)?

    /// Builds the per-session folder and file names under `directory` (a "Notetaker"
    /// location; see `Settings.notetakerDirectory`). All three share a timestamp stem.
    static func makePaths(in directory: String, now: Date = Date()) -> Paths {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let stem = "notetaker_" + formatter.string(from: now)
        let folder = (directory as NSString).appendingPathComponent(stem)
        return Paths(folder: folder,
                     wav: (folder as NSString).appendingPathComponent(stem + ".wav"),
                     transcript: (folder as NSString).appendingPathComponent(stem + ".txt"),
                     stem: stem)
    }

    /// Starts a recording. `transcribe` turns a slice of 16 kHz mono float samples into
    /// text (nil when there is no speech or the recognizer failed); the production caller
    /// wires it to `SpeechEngine`. `completion` runs on the main thread: nil on success,
    /// otherwise a user-facing message (the mic failed to start).
    func start(deviceUID: String, directory: String,
               transcribe: @escaping ([Float]) -> String?,
               completion: @escaping (String?) -> Void) {
        guard !isRecording else { completion(nil); return }

        let paths = NotetakerSession.makePaths(in: directory)
        let fm = FileManager.default
        try? fm.createDirectory(atPath: paths.folder, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        guard let writer = WavFileWriter(path: paths.wav),
              let transcriptWriter = NotetakerTranscriptWriter(path: paths.transcript) else {
            writer?.finish()
            completion("Could not create the Notetaker files")
            return
        }

        self.paths = paths
        self.writer = writer
        self.transcriptWriter = transcriptWriter
        self.transcribe = transcribe
        lock.lock(); pending.removeAll(keepingCapacity: true); flushing = false; lock.unlock()

        let capture = AudioCapture(deviceUID: deviceUID)
        self.capture = capture
        capture.start(onBuffer: { [weak self] samples, count in
            self?.handle(samples, count: count)
        }, completion: { [weak self] error in
            guard let self = self else { return }
            if let error = error {
                NSLog("Voice: notetaker capture failed to start: %@", error)
                // Nothing was recorded; tear the empty session down.
                self.capture = nil
                self.writer?.finish(); self.writer = nil
                self.transcriptWriter?.close(); self.transcriptWriter = nil
                try? FileManager.default.removeItem(atPath: paths.folder)
                self.paths = nil
                self.transcribe = nil
                completion(error)
                return
            }
            self.isRecording = true
            self.onStateChange?()
            NSLog("Voice: notetaker recording to %@", paths.folder)
            completion(nil)
        })
    }

    /// Stops recording, flushes the final audio, finalizes both files, and calls
    /// `completion` on the main thread with the session's paths (nil if it never started).
    func stop(completion: @escaping (Paths?) -> Void) {
        guard isRecording || capture != nil else { completion(nil); return }
        isRecording = false
        onStateChange?()
        let capture = self.capture
        self.capture = nil
        let finishUp: () -> Void = { [weak self] in
            guard let self = self else { completion(nil); return }
            let paths = self.paths
            // Transcribe whatever audio is left after the last window, then close the files.
            self.work.async {
                self.flush(final: true)
                self.writer?.finish(); self.writer = nil
                self.transcriptWriter?.close(); self.transcriptWriter = nil
                self.transcribe = nil
                self.lock.lock(); self.pending.removeAll(); self.lock.unlock()
                if let paths = paths { self.onSessionFinished?(paths) }
                self.paths = nil
                DispatchQueue.main.async { completion(paths) }
            }
        }
        if let capture = capture {
            capture.stop(completion: finishUp)
        } else {
            finishUp()
        }
    }

    /// Best-effort finalize for process exit. Stops the mic and closes both files so the
    /// WAV header is patched and the transcript is flushed to disk. It does NOT run a final
    /// ASR pass (that could block on a model load during teardown), so the transcript may be
    /// missing the last partial (<30 s) window; the audio file is always complete. The
    /// writers' close/finish are idempotent and internally locked, so a late capture buffer
    /// is a harmless no-op.
    func finalizeForQuit() {
        guard isRecording || capture != nil else { return }
        isRecording = false
        capture?.stop(completion: nil)
        capture = nil
        work.sync {
            self.writer?.finish()
            self.transcriptWriter?.close()
        }
    }

    /// Self-test hook: drive a full session without a microphone. Opens the files, feeds
    /// `chunks` through the same `handle()`/`flush()` path the live capture uses (so the
    /// incremental windowing and append logic are the ones exercised), then finalizes.
    /// Returns the session paths. Used only by NotetakerSelfTest.
    func runHeadlessForTest(directory: String, chunks: [[Int16]],
                            transcribe: @escaping ([Float]) -> String?) -> Paths? {
        let paths = NotetakerSession.makePaths(in: directory)
        try? FileManager.default.createDirectory(atPath: paths.folder, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        guard let writer = WavFileWriter(path: paths.wav),
              let transcriptWriter = NotetakerTranscriptWriter(path: paths.transcript) else { return nil }
        self.paths = paths
        self.writer = writer
        self.transcriptWriter = transcriptWriter
        self.transcribe = transcribe
        lock.lock(); pending.removeAll(); flushing = false; lock.unlock()
        isRecording = true

        for chunk in chunks {
            chunk.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress { handle(base, count: buf.count) }
            }
        }
        work.sync {}                    // let any triggered non-final flushes finish
        work.sync { self.flush(final: true) }
        writer.finish()
        transcriptWriter.close()
        isRecording = false
        return paths
    }

    // MARK: Private

    /// Capture-queue callback: persist the audio and buffer it for transcription.
    private func handle(_ samples: UnsafePointer<Int16>, count: Int) {
        writer?.append(samples, count: count)
        var shouldFlush = false
        lock.lock()
        pending.append(contentsOf: UnsafeBufferPointer(start: samples, count: count))
        if pending.count >= NotetakerSession.flushWindowSamples && !flushing {
            flushing = true
            shouldFlush = true
        }
        lock.unlock()
        if shouldFlush {
            work.async { [weak self] in self?.flush(final: false) }
        }
    }

    /// Transcribes buffered audio and appends the text. For a non-final flush it keeps a
    /// short trailing tail (after the chosen cut) so the next window resumes mid-silence;
    /// a final flush consumes everything. Runs on the serial `work` queue, so flushes
    /// never overlap.
    private func flush(final: Bool) {
        lock.lock()
        let snapshot = pending
        lock.unlock()

        defer { lock.lock(); flushing = false; lock.unlock() }

        guard !snapshot.isEmpty else { return }
        let cut = final ? snapshot.count : NotetakerSession.cutPoint(in: snapshot)
        guard cut > 0, final || cut >= NotetakerSession.minFlushSamples else { return }

        let slice = Array(snapshot[0..<cut])
        lock.lock()
        pending.removeFirst(min(cut, pending.count))
        lock.unlock()

        let floats = slice.map { Float($0) / 32768.0 }
        if let text = transcribe?(floats), !text.isEmpty {
            transcriptWriter?.append(text)
        }
    }

    /// The sample index to cut at: the middle of the quietest 200 ms window found in the
    /// last `searchSpanSamples` of `buf`. Deterministic and self-contained (it does not
    /// need the VAD model), so it is unit-tested directly. Falls back to the end of the
    /// buffer when it is too short to search.
    static func cutPoint(in buf: [Int16]) -> Int {
        let n = buf.count
        let spanStart = max(0, n - searchSpanSamples)
        guard n - spanStart > silenceWindowSamples else { return n }
        var bestCut = n
        var bestEnergy = Float.greatestFiniteMagnitude
        let step = max(1, silenceWindowSamples / 2)
        var i = spanStart
        while i + silenceWindowSamples <= n {
            var sum: Float = 0
            var j = i
            while j < i + silenceWindowSamples {
                let s = Float(buf[j]) / 32768.0
                sum += s * s
                j += 4   // every 4th sample is enough to rank windows and is 4x cheaper
            }
            if sum < bestEnergy {
                bestEnergy = sum
                bestCut = i + silenceWindowSamples / 2
            }
            i += step
        }
        return bestCut
    }
}

// MARK: - Notetaker self-test

/// Headless checks for Notetaker, run by `Voice --selftest` (no mic, no models needed).
/// Verifies the WAV writer round-trips, the cut-point finder lands in a silence, a full
/// session writes BOTH an audio file and a transcript file with the chunk text appended,
/// that the session path never touches the text injector, and that retention removes whole
/// session folders (audio + transcript together) by age while leaving others alone.
enum NotetakerSelfTest {
    static func run() -> Int {
        var failures = 0
        func check(_ name: String, _ ok: Bool) {
            print("  \(ok ? "ok  " : "FAIL") \(name)")
            if !ok { failures += 1 }
        }
        print("\nNotetaker checks:")

        let fm = FileManager.default
        var template = Array((NSTemporaryDirectory() + "voice-notetaker-XXXXXX").utf8CString)
        guard let made = mkdtemp(&template) else {
            print("  FAIL could not create a scratch folder")
            return 1
        }
        let scratch = String(cString: made)
        defer { try? fm.removeItem(atPath: scratch) }

        // 1. WAV writer round-trips through loadPCM16Wav.
        let wavPath = scratch + "/rt.wav"
        if let w = WavFileWriter(path: wavPath) {
            let frames: [Int16] = [0, 16384, -32768, 32767, 8192, -8192]
            frames.withUnsafeBufferPointer { w.append($0.baseAddress!, count: $0.count) }
            frames.withUnsafeBufferPointer { w.append($0.baseAddress!, count: 2) }   // 8 samples total
            w.finish()
            let back = loadPCM16Wav(at: wavPath) ?? []
            check("WAV writer round-trips 8 samples", back.count == 8
                  && abs(back[1] - 0.5) < 1e-4 && abs(back[2] + 1.0) < 1e-4 && abs(back[4] - 0.25) < 1e-4)
            // Owner-only, like every other file Voice writes.
            let perms = (try? fm.attributesOfItem(atPath: wavPath))?[.posixPermissions] as? NSNumber
            check("WAV is owner-only (0600)", perms?.int16Value == 0o600)
        } else {
            check("WAV writer opened", false)
        }

        // 2. Cut-point lands inside an injected silence in the last 4 s.
        let sr = Int(AudioCapture.sampleRate)
        var buf = [Int16](repeating: 9000, count: sr * 6)      // 6 s, loud throughout
        let quietStart = sr * 5                                 // 5.0 s .. 5.3 s is silent
        let quietEnd = quietStart + Int(Double(sr) * 0.3)
        for k in quietStart..<quietEnd { buf[k] = 0 }
        let cut = NotetakerSession.cutPoint(in: buf)
        check("cut-point falls inside the silence", cut >= quietStart && cut <= quietEnd)

        // 3. A full session writes both files, with the chunk transcripts appended in order,
        //    and never calls the injector (the session has no injector reference by design —
        //    this exercises the transcribe→file sink end to end).
        let session = NotetakerSession()
        // 35 s of audio → one non-final flush (leaves a tail) + the final flush = 2 chunks.
        let longChunk = [Int16](repeating: 1200, count: sr * 35)
        var calls = 0
        let paths = session.runHeadlessForTest(directory: scratch, chunks: [longChunk]) { _ in
            calls += 1
            return "chunk\(calls)"
        }
        if let paths = paths {
            let audioOK = fm.fileExists(atPath: paths.wav)
            let txtOK = fm.fileExists(atPath: paths.transcript)
            check("session wrote an audio file", audioOK)
            check("session wrote a transcript file", txtOK)
            let samples = loadPCM16Wav(at: paths.wav) ?? []
            check("audio holds the whole session", samples.count == sr * 35)
            let text = (try? String(contentsOfFile: paths.transcript, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            check("transcript appended chunks in order", text == "chunk1 chunk2")
            check("incremental flush produced >1 chunk", calls >= 2)
        } else {
            check("session produced paths", false)
        }

        // 4. Retention deletes whole session folders by age, nothing else.
        let store = scratch + "/Notetaker"
        try? fm.createDirectory(atPath: store, withIntermediateDirectories: true)
        func makeSession(_ name: String, age: TimeInterval) {
            let folder = store + "/" + name
            try? fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
            fm.createFile(atPath: folder + "/\(name).wav", contents: Data("a".utf8))
            fm.createFile(atPath: folder + "/\(name).txt", contents: Data("b".utf8))
            let when = Date().addingTimeInterval(-age)
            try? fm.setAttributes([.modificationDate: when], ofItemAtPath: folder)
        }
        makeSession("notetaker_2026-01-01_00-00-00", age: 40 * 86_400)
        makeSession("notetaker_2026-12-10_00-00-00", age: 1 * 86_400)
        let keep = store + "/keep-me"
        try? fm.createDirectory(atPath: keep, withIntermediateDirectories: true)
        try? fm.setAttributes([.modificationDate: Date().addingTimeInterval(-40 * 86_400)], ofItemAtPath: keep)
        check("notetaker name pattern", Settings.isNotetakerSessionName("notetaker_2026-01-01_00-00-00")
              && !Settings.isNotetakerSessionName("keep-me")
              && !Settings.isNotetakerSessionName("notetaker_bad"))
        check("retention 0 deletes nothing", Settings.pruneNotetakerSessions(in: store, olderThanDays: 0) == 0)
        let removed = Settings.pruneNotetakerSessions(in: store, olderThanDays: 30)
        check("retention 30 deletes only the old session (with its audio)",
              removed == 1
              && !fm.fileExists(atPath: store + "/notetaker_2026-01-01_00-00-00")
              && fm.fileExists(atPath: store + "/notetaker_2026-12-10_00-00-00")
              && fm.fileExists(atPath: keep))

        print("Notetaker checks: \(failures == 0 ? "passed" : "FAILED (\(failures))")")
        return failures
    }
}
