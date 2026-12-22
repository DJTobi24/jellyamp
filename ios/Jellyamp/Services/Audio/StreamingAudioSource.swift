import Accelerate
import AudioToolbox
import AVFoundation
import Foundation
import JellyampCore
import OSLog

/// One track on its way to a player node: decodes ahead (`PCMProducer`),
/// keeps about three seconds scheduled and says when it runs dry or ends.
///
/// `open` only succeeds once the first buffer of real audio is decoded. A
/// file whose header can be read but whose content cannot is therefore an
/// error the player can react to, not a track that "plays" in silence.
///
/// `@unchecked Sendable`: mutable state is confined to `queue`.
final class StreamingAudioSource: @unchecked Sendable {
    enum End: Equatable, Sendable {
        /// Everything has been played.
        case finished
        /// The rest of the track could not be fetched or decoded.
        case interrupted(PlaybackFailure)
    }

    enum Input: Sendable {
        case file(URL)
        /// The original file on the server; can be read in ranges.
        case original(URL, headers: [String: String])
        /// Encoded while it is sent; starts where its URL says.
        case transcode(URL, headers: [String: String])
    }

    let duration: TimeInterval

    private let format: AVAudioFormat
    private let queue: DispatchQueue
    private let producer: PCMProducer
    private let log = Logger(subsystem: "dev.djtobi.Jellyamp", category: "Streaming")

    private var opening: CheckedContinuation<PlaybackFailure?, Never>?
    private var openedBuffer: AVAudioPCMBuffer?
    private var lastProgress = DispatchTime.now()
    private var stopped = false

    private weak var node: AVAudioPlayerNode?
    private var onEnd: (@Sendable (End) -> Void)?
    private var onStarving: (@Sendable (Bool) -> Void)?
    private var isStarving = false
    private var end: End?
    private var pendingFrames: AVAudioFrameCount = 0
    private let targetFrames: AVAudioFrameCount
    /// Enough to start again after running dry.
    private let resumeFrames: AVAudioFrameCount

    /// When a buffer counts as played. Offline rendering (audio-probe) has no
    /// output device and never reports `.dataPlayedBack`.
    static var playedCallback: AVAudioPlayerNodeCompletionCallbackType = .dataPlayedBack

    private var silenceGate: SilenceGate?
    private let skippedLock = NSLock()
    private var skippedSecondsStorage: TimeInterval = 0
    private var scheduledSecondsStorage: TimeInterval = 0

    /// Without a single byte or buffer for this long, opening is given up.
    private static let openTimeout: TimeInterval = 20

    /// Audio dropped by silence compression so far. The player node's clock
    /// only counts what was scheduled, so the engine adds this to show the
    /// position in the file. Safe to read from any thread.
    var skippedSeconds: TimeInterval {
        skippedLock.lock()
        defer { skippedLock.unlock() }
        return skippedSecondsStorage
    }

    /// Audio handed to the node so far. Safe to read from any thread.
    var scheduledSeconds: TimeInterval {
        skippedLock.lock()
        defer { skippedLock.unlock() }
        return scheduledSecondsStorage
    }

    private init(input: Input, startTime: TimeInterval, duration: TimeInterval, fileTypeHint: AudioFileTypeID,
                 outputFormat: AVAudioFormat, silenceGate: SilenceGate?) {
        let queue = DispatchQueue(label: "dev.djtobi.Jellyamp.source", qos: .userInitiated)
        self.queue = queue
        self.duration = duration
        self.format = outputFormat
        self.silenceGate = silenceGate
        self.targetFrames = AVAudioFrameCount(outputFormat.sampleRate * 3)
        self.resumeFrames = AVAudioFrameCount(outputFormat.sampleRate * 1.5)
        switch input {
        case .file(let url):
            producer = FilePCMProducer(url: url, startTime: startTime, outputFormat: outputFormat)
        case .original(let url, let headers):
            producer = NetworkPCMProducer(url: url, headers: headers, isOriginalFile: true, startTime: startTime, duration: duration,
                                          fileTypeHint: fileTypeHint, outputFormat: outputFormat, queue: queue)
        case .transcode(let url, let headers):
            producer = NetworkPCMProducer(url: url, headers: headers, isOriginalFile: false, startTime: 0, duration: duration,
                                          fileTypeHint: fileTypeHint, outputFormat: outputFormat, queue: queue)
        }
    }

    /// Opens a track and decodes its first buffer.
    ///
    /// - Parameter silenceGate: when set, buffers it rejects (long stretches
    ///   of pure silence) are dropped instead of scheduled.
    static func open(_ input: Input, startTime: TimeInterval = 0, duration: TimeInterval, fileTypeHint: AudioFileTypeID = 0,
                     outputFormat: AVAudioFormat, silenceGate: SilenceGate? = nil) async -> Result<StreamingAudioSource, PlaybackFailure> {
        let source = StreamingAudioSource(input: input, startTime: startTime, duration: duration, fileTypeHint: fileTypeHint,
                                          outputFormat: outputFormat, silenceGate: silenceGate)
        if let failure = await source.waitForFirstBuffer() {
            source.stop()
            return .failure(failure)
        }
        return .success(source)
    }

    private func waitForFirstBuffer() async -> PlaybackFailure? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                self.opening = continuation
                self.producer.onProgress = { [weak self] in
                    self?.lastProgress = .now()
                    self?.pump()
                }
                self.lastProgress = .now()
                self.producer.start()
                self.watchOpening()
            }
        }
    }

    private func watchOpening() {
        guard opening != nil else { return }
        let quiet = Double(DispatchTime.now().uptimeNanoseconds - lastProgress.uptimeNanoseconds) / 1_000_000_000
        if quiet >= Self.openTimeout {
            log.error("no audio after \(quiet, privacy: .public) s of silence from the server")
            opened(.serverUnreachable)
            return
        }
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.watchOpening() }
    }

    private func opened(_ failure: PlaybackFailure?) {
        let continuation = opening
        opening = nil
        continuation?.resume(returning: failure)
    }

    // MARK: - Decode and schedule

    private func pump() {
        guard !stopped else { return }
        guard let node else {
            // Still opening, or waiting for `beginScheduling`.
            guard opening != nil, openedBuffer == nil else { return }
            switch producer.nextBuffer() {
            case .buffer(let buffer):
                openedBuffer = buffer
                opened(nil)
            case .needsData: break
            case .finished: opened(.unsupportedFormat)
            case .failed(let failure): opened(failure)
            }
            return
        }
        decoding: while end == nil, pendingFrames < targetFrames {
            let buffer: AVAudioPCMBuffer
            if let first = openedBuffer {
                openedBuffer = nil
                buffer = first
            } else {
                switch producer.nextBuffer() {
                case .buffer(let next): buffer = next
                case .needsData: break decoding
                case .finished: end = .finished; break decoding
                case .failed(let failure): end = .interrupted(failure); break decoding
                }
            }
            if silenceGate == nil || passesSilenceGate(buffer) { schedule(buffer, on: node) }
        }
        if let end, pendingFrames == 0 {
            let callback = onEnd
            onEnd = nil
            onStarving = nil
            callback?(end)
            return
        }
        updateStarving()
    }

    private func schedule(_ buffer: AVAudioPCMBuffer, on node: AVAudioPlayerNode) {
        let frames = buffer.frameLength
        pendingFrames += frames
        skippedLock.lock()
        scheduledSecondsStorage += Double(frames) / format.sampleRate
        skippedLock.unlock()
        node.scheduleBuffer(buffer, completionCallbackType: Self.playedCallback) { [weak self] _ in
            self?.queue.async {
                guard let self, !self.stopped else { return }
                self.pendingFrames -= min(frames, self.pendingFrames)
                self.pump()
            }
        }
    }

    /// A node that has nothing to play keeps its clock running, so the
    /// player has to pause it until there is audio again.
    private func updateStarving() {
        if !isStarving, pendingFrames == 0 {
            isStarving = true
            log.info("ran dry, buffering")
            onStarving?(true)
        } else if isStarving, pendingFrames >= resumeFrames || end != nil {
            isStarving = false
            onStarving?(false)
        }
    }

    /// Silence compression: asks the gate whether this fully decoded buffer
    /// should play. Only whole buffers are dropped (never spliced), and the
    /// dropped time is published for the engine's clock.
    private func passesSilenceGate(_ buffer: AVAudioPCMBuffer) -> Bool {
        guard var gate = silenceGate, buffer.frameLength > 0, format.sampleRate > 0 else { return true }
        // Unknown sample layout → treat as audible rather than risk dropping music.
        var peak: Float = 1
        if let channels = buffer.floatChannelData {
            peak = 0
            for channel in 0..<Int(format.channelCount) {
                var channelPeak: Float = 0
                vDSP_maxmgv(channels[channel], 1, &channelPeak, vDSP_Length(buffer.frameLength))
                peak = max(peak, channelPeak)
            }
        }
        let keep = gate.shouldSchedule(peak: peak, duration: Double(buffer.frameLength) / format.sampleRate)
        silenceGate = gate
        if !keep {
            skippedLock.lock()
            skippedSecondsStorage = gate.skippedDuration
            skippedLock.unlock()
        }
        return keep
    }

    // MARK: - Control

    /// - Parameters:
    ///   - onStarving: true when the node has run out of audio although the
    ///     track goes on, false when there is enough again.
    ///   - onEnd: called once, after the last buffer has been played.
    ///   Both arrive on a background queue.
    func beginScheduling(on node: AVAudioPlayerNode, onStarving: @escaping @Sendable (Bool) -> Void = { _ in },
                         onEnd: @escaping @Sendable (End) -> Void) {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.node = node
            self.onStarving = onStarving
            self.onEnd = onEnd
            self.pump()
        }
    }

    func stop() {
        // Strong on purpose: the producer must be shut down even when this
        // was the last use of the source.
        queue.async {
            guard !self.stopped else { return }
            self.stopped = true
            self.onEnd = nil
            self.onStarving = nil
            self.openedBuffer = nil
            self.producer.stop()
            self.opened(.unknown)
        }
    }
}
