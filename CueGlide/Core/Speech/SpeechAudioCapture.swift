import AVFoundation
import os

/// iOS 17 microphone capture feeding the legacy Speech framework.
@MainActor
final class SpeechAudioCapture {
    enum CaptureError: LocalizedError {
        case micUnavailable
        var errorDescription: String? { "当前没有可用的麦克风输入。" }
    }

    private let engine = AVAudioEngine()
    private var tapInstalled = false
    private let log = Logger(subsystem: "com.symi.cueglide", category: "SpeechAudioCapture")

    func start(
        targetFormat: AVAudioFormat,
        continuation: AsyncStream<AudioChunk>.Continuation
    ) async throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement, options: [])
        try session.setActive(true)

        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw CaptureError.micUnavailable
        }
        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw CaptureError.micUnavailable
        }
        converter.primeMethod = .none

        Self.installTap(
            on: input,
            format: inputFormat,
            converter: converter,
            targetFormat: targetFormat,
            continuation: continuation
        )
        tapInstalled = true
        engine.prepare()
        do {
            try engine.start()
        } catch {
            await stop()
            throw error
        }
        log.info("iOS 17 麦克风采集已启动：\(inputFormat.sampleRate, privacy: .public)Hz")
    }

    func stop() async {
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if engine.isRunning { engine.stop() }
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    private nonisolated static func installTap(
        on input: AVAudioNode,
        format: AVAudioFormat,
        converter: AVAudioConverter,
        targetFormat: AVAudioFormat,
        continuation: AsyncStream<AudioChunk>.Continuation
    ) {
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
            guard let output = convert(buffer, using: converter, to: targetFormat),
                  output.frameLength > 0 else { return }
            continuation.yield(AudioChunk(buffer: output, startTime: .zero))
        }
    }

    private nonisolated static func convert(
        _ buffer: AVAudioPCMBuffer,
        using converter: AVAudioConverter,
        to format: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            return nil
        }
        var supplied = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, output.frameLength > 0 else { return nil }
        return output
    }
}
