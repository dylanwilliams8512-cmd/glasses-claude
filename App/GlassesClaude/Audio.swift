import GlassesCore
import AVFoundation
import Foundation
import Speech
import UIKit

// Glasses mic (Bluetooth HFP) -> on-device speech recognition, and spoken answers back out.
// The mic is only held while listening, then released, because Meta's SDK drops still photos
// while the glasses mic is on HFP (issue #260) and HFP drops playback to mono voice quality.

enum AudioError: LocalizedError, UserFacingError {
    case micDenied, speechDenied, recognizerUnavailable

    var errorDescription: String? { userMessage }
    var userMessage: String {
        switch self {
        case .micDenied: return "Microphone access is off. Turn it on in Settings."
        case .speechDenied: return "Speech recognition is off. Turn it on in Settings."
        case .recognizerUnavailable: return "Speech recognition isn't available right now."
        }
    }
}

/// Records one spoken question and returns the transcript. Ends after ~1.5 s of quiet once
/// speech has started, after 4 s with no speech at all, or at 12 s.
final class GlassesQuestionListener: QuestionListening, @unchecked Sendable {
    func listenForQuestion() async throws -> String {
        try await Self.ensurePermissions()
        return try await MainActor.run { ListenSession() }.run()
    }

    private static func ensurePermissions() async throws {
        let mic = await AVAudioApplication.requestRecordPermission()
        guard mic else { throw AudioError.micDenied }
        let speech = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard speech == .authorized else { throw AudioError.speechDenied }
    }
}

@MainActor
private final class ListenSession {
    private let engine = AVAudioEngine()
    private let request = SFSpeechAudioBufferRecognitionRequest()
    private var task: SFSpeechRecognitionTask?
    private var transcript = ""
    private var lastChange = Date()
    private var heardSpeech = false

    func run() async throws -> String {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")), recognizer.isAvailable else {
            throw AudioError.recognizerUnavailable
        }
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothHFP])
        try audio.setActive(true)
        if let glasses = audio.availableInputs?.first(where: { $0.portType == .bluetoothHFP }) {
            try? audio.setPreferredInput(glasses)
        }
        defer {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            request.endAudio()
            task?.cancel()
            try? audio.setActive(false, options: .notifyOthersOnDeactivation)
        }

        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        let request = self.request
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }
        engine.prepare()
        try engine.start()

        task = recognizer.recognitionTask(with: request) { [weak self] result, _ in
            guard let text = result?.bestTranscription.formattedString else { return }
            Task { @MainActor in
                guard let self, text != self.transcript else { return }
                self.transcript = text
                self.lastChange = Date()
                self.heardSpeech = true
            }
        }

        let started = Date()
        while true {
            try await Task.sleep(for: .milliseconds(200))
            let now = Date()
            if heardSpeech, now.timeIntervalSince(lastChange) > 1.5 { break }
            if !heardSpeech, now.timeIntervalSince(started) > 4 { break }
            if now.timeIntervalSince(started) > 12 { break }
        }
        return transcript
    }
}

/// Speaks through whatever the phone is routed to (the glasses over Bluetooth A2DP when connected).
final class GlassesSpeaker: NSObject, AnswerSpeaking, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    private let synthesizer = AVSpeechSynthesizer()
    private var finished: CheckedContinuation<Void, Never>?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String, volume: Float) async throws {
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playback, mode: .spokenAudio, options: [.allowBluetoothA2DP])
        try audio.setActive(true)
        let utterance = AVSpeechUtterance(string: text)
        utterance.volume = volume
        await withCheckedContinuation { continuation in
            finished = continuation
            synthesizer.speak(utterance)
        }
        try? audio.setActive(false, options: .notifyOthersOnDeactivation)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        finished?.resume()
        finished = nil
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        finished?.resume()
        finished = nil
    }
}

/// Shrinks a photo before it goes over the network.
enum ImageShrinker {
    static func jpeg(_ data: Data, maxSide: CGFloat) -> Data? {
        guard let image = UIImage(data: data) else { return nil }
        let longSide = max(image.size.width, image.size.height)
        guard longSide > maxSide else { return image.jpegData(compressionQuality: 0.8) }
        let scale = maxSide / longSide
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        return resized.jpegData(compressionQuality: 0.8)
    }
}
