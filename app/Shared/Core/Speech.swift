import AVFoundation
import Foundation
import Observation
import Speech

/// Talk to the agent with on-device recognition. The transcript lands in the input; `finish()` returns
/// it so the caller can show it for a moment before sending (and let the user cancel).
///
/// Speech and audio call back on their own threads. Every closure handed to them is made in a
/// `nonisolated` function: one written inside a main-actor method is taken to be main-actor code, and
/// Swift 6 stops the app when it then runs on the audio thread.
@Observable @MainActor
final class SpeechInput {
    var listening = false
    var transcript = ""
    var error: String?

    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let recognizer = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    /// The mic was pressed and permission is being asked: `finish()` before it comes calls it off.
    private var starting = false
    private var tapped = false

    /// Starting, or listening.
    var active: Bool { starting || listening }

    func start() {
        guard !active else { return }
        transcript = ""
        error = nil
        starting = true
        Task {
            let allowed = await Self.askPermissions()
            guard starting else { return }
            starting = false
            if let refusal = allowed { error = refusal; return }
            begin()
        }
    }

    /// Nil when the app may listen and transcribe, else what to tell the user.
    private nonisolated static func askPermissions() async -> String? {
        let speech = await withCheckedContinuation { (c: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
        }
        guard speech == .authorized else { return "Speech recognition is not allowed. Turn it on for Traces in Settings ▸ Privacy." }
        guard await AVCaptureDevice.requestAccess(for: .audio) else { return "The microphone is not allowed. Turn it on for Traces in Settings ▸ Privacy." }
        return nil
    }

    private func begin() {
        guard let recognizer, recognizer.isAvailable else { error = "Speech recognition is unavailable."; return }
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            self.error = "The microphone couldn't be started: \(error.localizedDescription)"
            return
        }
        #endif
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        // No microphone (or none the app may use) gives a format with no channels; a tap on it throws
        // an Objective-C exception, which ends the app.
        guard format.sampleRate > 0, format.channelCount > 0 else { error = "No microphone is available."; return }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        request = req
        if tapped { input.removeTap(onBus: 0) }
        Self.tap(input, format: format, into: req)
        tapped = true
        engine.prepare()
        do { try engine.start() } catch {
            stopAudio()
            self.error = "The microphone couldn't be started: \(error.localizedDescription)"
            return
        }
        listening = true
        task = Self.recognize(recognizer, req) { [weak self] text in
            Task { @MainActor in
                guard let self, self.listening else { return }
                self.transcript = text
            }
        }
    }

    /// The audio thread feeds the request.
    private nonisolated static func tap(_ input: AVAudioInputNode, format: AVAudioFormat, into request: SFSpeechAudioBufferRecognitionRequest) {
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in request.append(buffer) }
    }

    private nonisolated static func recognize(_ recognizer: SFSpeechRecognizer, _ request: SFSpeechAudioBufferRecognitionRequest,
                                              heard: @escaping @Sendable (String) -> Void) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, _ in
            if let text = result?.bestTranscription.formattedString { heard(text) }
        }
    }

    private func stopAudio() {
        if engine.isRunning { engine.stop() }
        if tapped { engine.inputNode.removeTap(onBus: 0); tapped = false }
        request?.endAudio()
        request = nil
        task?.finish()
        task = nil
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    func finish() -> String {
        starting = false
        guard listening else { return "" }
        stopAudio()
        listening = false
        return transcript
    }
}
