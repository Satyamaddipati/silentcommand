import AVFoundation
import Foundation
import Speech

/// Transcribes spoken reference takes so the label can be checked. Recording never depends on it.
protocol Transcriber: Sendable {
    var name: String { get }
    func check() throws
    func transcribe(_ audio: URL) throws -> String
}

enum Transcribers {
    /// Prefers a local Whistle install and otherwise uses Apple's speech recognizer.
    static func preferred() async throws -> any Transcriber {
        if let whistle = try? WhistleRuntime.installed() {
            if (try? await Task.detached(priority: .userInitiated) { try whistle.check() }.value) != nil {
                return whistle
            }
        }
        let speech = AppleSpeech()
        try await speech.authorize()
        try speech.check()
        return speech
    }
}

struct AppleSpeech: Transcriber {
    private let locale = Locale(identifier: "en-US")

    var name: String {
        SFSpeechRecognizer(locale: locale)?.supportsOnDeviceRecognition == true
            ? "Apple Speech · on device" : "Apple Speech"
    }

    func authorize() async throws {
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard status == .authorized else {
            throw PrototypeError.message("Transcripts are off. Allow Speech Recognition in System Settings → Privacy & Security to check spoken takes.")
        }
    }

    func check() throws {
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw PrototypeError.message("Speech recognition is unavailable. Spoken takes still record without transcripts.")
        }
    }

    func transcribe(_ audio: URL) throws -> String {
        guard let recognizer = SFSpeechRecognizer(locale: locale) else {
            throw PrototypeError.message("Speech recognition is unavailable.")
        }
        let request = SFSpeechURLRecognitionRequest(url: audio)
        request.shouldReportPartialResults = false
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        request.contextualStrings = []
        let done = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var outcome: Result<String, Error>?
        let task = recognizer.recognitionTask(with: request) { result, error in
            lock.lock()
            defer { lock.unlock() }
            guard outcome == nil else { return }
            if let result, result.isFinal {
                outcome = .success(result.bestTranscription.formattedString)
            } else if let error {
                // "No speech detected" is reported as an error; treat it as an empty transcript.
                let nsError = error as NSError
                outcome = nsError.domain == "kAFAssistantErrorDomain" && nsError.code == 1110
                    ? .success("") : .failure(error)
            } else { return }
            done.signal()
        }
        guard done.wait(timeout: .now() + 25) == .success else {
            task.cancel()
            throw PrototypeError.message("Speech recognition timed out.")
        }
        lock.lock()
        defer { lock.unlock() }
        return try outcome!.get().trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct WhistleRuntime: Transcriber {
    var name: String { "Whistle · local" }

    let python: URL
    let weights: URL
    let script: URL

    static func installed() throws -> Self {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let state = home.appendingPathComponent("dev/memo-agent/state", isDirectory: true)
        let env = ProcessInfo.processInfo.environment
        let python = (env["SILENT_COMMAND_WHISTLE_PYTHON"] ?? env["SILENT_DICTATION_WHISTLE_PYTHON"]).map { URL(fileURLWithPath: $0) }
            ?? state.appendingPathComponent("cactus-runtime/bin/python")
        let weights = (env["SILENT_COMMAND_WHISTLE_WEIGHTS"] ?? env["SILENT_DICTATION_WHISTLE_WEIGHTS"]).map { URL(fileURLWithPath: $0) }
            ?? state.appendingPathComponent("models/whistle/whistle.cact")
        guard FileManager.default.isExecutableFile(atPath: python.path),
              FileManager.default.isReadableFile(atPath: weights.path),
              let script = Bundle.main.url(forResource: "whistle", withExtension: "py") else {
            throw PrototypeError.message("Local Whistle runtime or weights could not be found.")
        }
        return Self(python: python, weights: weights, script: script)
    }

    func check() throws {
        let reply = try run(audio: nil)
        guard reply.ready == true else { throw PrototypeError.message("Whistle did not report ready.") }
    }

    func transcribe(_ audio: URL) throws -> String {
        let reply = try run(audio: audio)
        guard let text = reply.text else { throw PrototypeError.message("Whistle returned no transcript field.") }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct Reply: Decodable {
        var ready: Bool?
        var text: String?
    }

    private func run(audio: URL?) throws -> Reply {
        let process = Process()
        process.executableURL = python
        process.arguments = [script.path, weights.path] + (audio.map { [$0.path] } ?? [])
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 25, execute: timeout)
        defer { timeout.cancel() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
        if process.terminationStatus == 0,
           let reply = lines.reversed().lazy.compactMap({ try? JSONDecoder().decode(Reply.self, from: Data($0.utf8)) }).first {
            return reply
        }
        let detail = lines.last.map(String.init) ?? "Process exited with status \(process.terminationStatus)."
        throw PrototypeError.message("Whistle failed. \(detail)")
    }
}

func startMicrophone(at url: URL) throws -> AVAudioRecorder {
    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: 16_000,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsFloatKey: false
    ]
    let recorder = try AVAudioRecorder(url: url, settings: settings)
    guard recorder.prepareToRecord(), recorder.record() else {
        throw PrototypeError.message("The microphone could not start. Check the default input in Sound settings.")
    }
    return recorder
}

func ensureAudioRecorded(at url: URL) throws {
    let file = try AVAudioFile(forReading: url)
    guard file.length >= 1600, file.fileFormat.sampleRate == 16_000, file.fileFormat.channelCount == 1 else {
        throw PrototypeError.message("The microphone did not save usable 16 kHz audio. Try the spoken take again.")
    }
}
