import AVFoundation
import Foundation
import JellyampCore

/// What a producer has to offer right now.
enum PCMResult {
    case buffer(AVAudioPCMBuffer)
    /// Nothing decoded yet; the producer calls `onProgress` when to ask again.
    case needsData
    case finished
    case failed(PlaybackFailure)
}

/// Turns one track into PCM buffers in the engine's format. Everything runs
/// on the serial queue of the `StreamingAudioSource` that owns it.
protocol PCMProducer: AnyObject {
    /// Called (on the queue) whenever `nextBuffer` may have something new.
    var onProgress: (() -> Void)? { get set }
    func start()
    func nextBuffer() -> PCMResult
    func stop()
}

enum PCMFormat {
    /// Frames per decoded buffer (0.19 s at 44.1 kHz).
    static let framesPerBuffer: AVAudioFrameCount = 8192
}

/// Decodes a file on disk with `AVAudioFile`: every container iOS knows,
/// wherever its index is stored, with sample-accurate seeking.
final class FilePCMProducer: PCMProducer {
    var onProgress: (() -> Void)?

    private let url: URL
    private let startTime: TimeInterval
    private let outputFormat: AVAudioFormat
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var inputBuffer: AVAudioPCMBuffer?
    private var reachedEnd = false
    /// The file ended (or could not be read on) well before its length.
    private var isTruncated: Bool {
        guard let file else { return false }
        return Double(file.length - file.framePosition) > file.processingFormat.sampleRate
    }

    init(url: URL, startTime: TimeInterval, outputFormat: AVAudioFormat) {
        self.url = url
        self.startTime = startTime
        self.outputFormat = outputFormat
    }

    func start() {
        if let opened = try? AVAudioFile(forReading: url), opened.length > 0 {
            let format = opened.processingFormat
            if startTime > 0 {
                opened.framePosition = min(opened.length, AVAudioFramePosition(startTime * format.sampleRate))
            }
            if let converter = AVAudioConverter(from: format, to: outputFormat) {
                if format.channelCount == 1, outputFormat.channelCount == 2 {
                    converter.channelMap = [0, 0]   // a mono track belongs on both sides
                } else if format.channelCount > outputFormat.channelCount {
                    converter.downmix = true
                }
                self.converter = converter
                inputBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: PCMFormat.framesPerBuffer)
                file = opened
            }
        }
        onProgress?()
    }

    func nextBuffer() -> PCMResult {
        guard let file, let converter, let inputBuffer,
              let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: PCMFormat.framesPerBuffer)
        else { return .failed(.unsupportedFormat) }
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { [weak self] _, inputStatus in
            guard let self, !self.reachedEnd, file.framePosition < file.length else {
                inputStatus.pointee = .endOfStream
                return nil
            }
            do {
                try file.read(into: inputBuffer)
            } catch {
                self.reachedEnd = true
            }
            guard !self.reachedEnd, inputBuffer.frameLength > 0 else {
                self.reachedEnd = true
                inputStatus.pointee = .endOfStream
                return nil
            }
            inputStatus.pointee = .haveData
            return inputBuffer
        }
        if output.frameLength > 0 { return .buffer(output) }
        return status == .error || isTruncated ? .failed(.unsupportedFormat) : .finished
    }

    func stop() {
        file = nil
        converter = nil
        inputBuffer = nil
        onProgress = nil
    }
}
