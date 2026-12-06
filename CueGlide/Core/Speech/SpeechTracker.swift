import Foundation
import Speech
import AVFoundation
import Observation
import os

/// iOS 17 compatible on-device speech tracking using SFSpeechRecognizer.
@MainActor
@Observable
final class SpeechTracker {
    enum TrackingState: Equatable {
        case idle, preparing, listening
        case unavailable(String)
        var isActive: Bool { self == .listening || self == .preparing }
    }

    private(set) var state: TrackingState = .idle
    private(set) var latestTranscript = ""
    private(set) var matchedToken = 0
    @ObservationIgnored var onAdvance: ((Int) -> Void)?
    @ObservationIgnored private var recognizer: SFSpeechRecognizer?
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var recognitionTask: SFSpeechRecognitionTask?
    @ObservationIgnored private var capture: SpeechAudioCapture?
    @ObservationIgnored private var externalTask: Task<Void, Never>?
    @ObservationIgnored private let log = Logger(subsystem: "com.symi.cueglide", category: "SpeechTracker")
    @ObservationIgnored private var transcriptCount = 0
    @ObservationIgnored private var aligner: ScriptAligner?
    @ObservationIgnored private var anchorToken = 0
    @ObservationIgnored private var pendingJumpToken: Int?
    @ObservationIgnored private var localeIdentifier = ""

    func prepare(tokenized: TokenizedScript, localeIdentifier: String) {
        aligner = ScriptAligner(tokenized: tokenized)
        self.localeIdentifier = localeIdentifier
    }

    func resync(to token: Int) {
        anchorToken = token
        matchedToken = token
        pendingJumpToken = nil
    }

    func start(externalAudio: ((AudioFormatSpec, AsyncStream<AudioChunk>.Continuation) -> Void)? = nil) async {
        guard state != .listening, state != .preparing else { return }
        guard let aligner, !aligner.isEmpty else {
            state = .unavailable("台本内容为空，无法跟读")
            return
        }
        state = .preparing
        latestTranscript = ""
        pendingJumpToken = nil
        transcriptCount = 0

        do {
            guard await Self.requestRecordPermission() else { throw TrackerError.microphoneDenied }
            guard await Self.requestSpeechAuthorization() == .authorized else { throw TrackerError.speechDenied }

            let trimmed = localeIdentifier.trimmingCharacters(in: .whitespaces)
            let locale = trimmed.isEmpty ? Locale.current : Locale(identifier: trimmed)
            guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
                throw TrackerError.recognizerUnavailable
            }
            guard recognizer.supportsOnDeviceRecognition else { throw TrackerError.onDeviceUnavailable }
            self.recognizer = recognizer

            guard let audioFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false) else {
                throw TrackerError.audioFormatUnavailable
            }
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.requiresOnDeviceRecognition = true
            self.request = request

            recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
                if let result {
                    let transcript = result.bestTranscription.formattedString
                    Task { @MainActor [weak self] in
                        guard let self, self.state.isActive else { return }
                        self.handle(transcript: transcript)
                    }
                } else if let error {
                    Task { @MainActor [weak self] in
                        guard let self, self.state.isActive else { return }
                        self.log.error("语音识别结束：\(error.localizedDescription, privacy: .public)")
                        self.state = .unavailable(error.localizedDescription)
                        await self.stopAudioOnly()
                    }
                }
            }

            let (chunks, chunkContinuation) = AsyncStream.makeStream(of: AudioChunk.self)
            if let externalAudio {
                externalAudio(AudioFormatSpec(audioFormat), chunkContinuation)
                startExternalPump(chunks)
            } else {
                let capture = SpeechAudioCapture()
                try await capture.start(targetFormat: audioFormat, continuation: chunkContinuation)
                self.capture = capture
            }
            state = .listening
            log.info("iOS 17 SpeechRecognizer 已启动，语言：\(locale.identifier, privacy: .public)")
        } catch {
            log.error("语音跟读启动失败：\(error.localizedDescription, privacy: .public)")
            await teardown()
            state = .unavailable(error.localizedDescription)
        }
    }

    func stop() async {
        await teardown()
        state = .idle
    }

    private nonisolated static func requestRecordPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    private nonisolated static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    private func startExternalPump(_ chunks: AsyncStream<AudioChunk>) {
        externalTask?.cancel()
        externalTask = Task { @MainActor [weak self] in
            for await chunk in chunks {
                guard !Task.isCancelled else { return }
                self?.request?.append(chunk.buffer)
            }
        }
    }

    private func handle(transcript: String) {
        guard let aligner else { return }
        transcriptCount += 1
        latestTranscript = transcript
        if transcriptCount % 10 == 1 {
            log.info("识别文本：\(transcript.suffix(32), privacy: .public)")
        }
        let normalized = ScriptTokenizer.normalize(transcript)
        guard !normalized.isEmpty,
              let match = aligner.align(spoken: normalized, currentToken: anchorToken) else { return }

        if abs(match.distance) > 24 {
            if let pending = pendingJumpToken, abs(pending - match.tokenIndex) <= 8 {
                pendingJumpToken = nil
                commit(token: match.tokenIndex)
            } else {
                pendingJumpToken = match.tokenIndex
            }
            return
        }
        pendingJumpToken = nil
        commit(token: match.tokenIndex)
    }

    private func commit(token: Int) {
        guard token != matchedToken else { return }
        matchedToken = token
        anchorToken = token
        onAdvance?(token)
    }

    private func stopAudioOnly() async {
        externalTask?.cancel()
        externalTask = nil
        await capture?.stop()
        capture = nil
    }

    private func teardown() async {
        externalTask?.cancel()
        externalTask = nil
        await capture?.stop()
        capture = nil
        request?.endAudio()
        recognitionTask?.cancel()
        recognitionTask = nil
        request = nil
        recognizer = nil
    }

    enum TrackerError: LocalizedError {
        case microphoneDenied, speechDenied, recognizerUnavailable, onDeviceUnavailable, audioFormatUnavailable
        var errorDescription: String? {
            switch self {
            case .microphoneDenied: "没有麦克风权限。到系统设置里允许 CueGlide 使用麦克风再试。"
            case .speechDenied: "没有语音识别权限。到系统设置里允许 CueGlide 使用语音识别再试。"
            case .recognizerUnavailable: "当前语言的语音识别服务暂不可用。"
            case .onDeviceUnavailable: "当前语言不支持离线语音识别，请在设置中更换识别语言。"
            case .audioFormatUnavailable: "无法准备语音识别音频格式。"
            }
        }
    }
}
