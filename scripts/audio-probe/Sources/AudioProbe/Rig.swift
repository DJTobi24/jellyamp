import AVFoundation
import Foundation

/// A real `AVAudioEngine` with a player node, rendered offline: what comes
/// out of the mixer is measured instead of sent to a loudspeaker, so this
/// works on a machine without any audio device.
final class Rig {
    static let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
    let engine = AVAudioEngine()
    let node = AVAudioPlayerNode()
    private(set) var left: [Float] = []
    private(set) var right: [Float] = []

    init() throws {
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: Self.format)
        try engine.enableManualRenderingMode(.offline, format: Self.format, maximumFrameCount: 4096)
        try engine.start()
        node.play()
    }

    /// Renders until `isDone`, at most for `seconds` of real time, pacing
    /// itself (about eight times real time) so that the decoder (its own
    /// queue, network) can keep up.
    func render(atMost seconds: Double, until isDone: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(seconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096)!
        while Date() < deadline, !isDone() {
            guard try engine.renderOffline(4096, to: buffer) == .success, let data = buffer.floatChannelData else { continue }
            left.append(contentsOf: UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength)))
            right.append(contentsOf: UnsafeBufferPointer(start: data[1], count: Int(buffer.frameLength)))
            Thread.sleep(forTimeInterval: 0.012)
        }
    }

    func stop() {
        node.stop()
        engine.stop()
    }
}

struct Measurement {
    var audibleSeconds: Double
    var peak: Float
    var leftHz: Double
    var rightHz: Double

    /// Audible time = blocks louder than -46 dBFS, less every stretch of
    /// silence in them (32 samples; the tone never stays near zero that
    /// long): the pause while a source runs dry is not audio, and half a
    /// block of it at each edge used to read as a pitch 1 to 6 Hz too low.
    /// Missing audio shows in the time. Frequency = full waves between the
    /// first and the last one. A wave counts once it swings past
    /// ±0.05: noise around zero (MP3 encoder padding) is not a wave.
    init(_ rig: Rig) {
        func audible(_ samples: [Float]) -> [Float] {
            var kept: [Float] = []
            var index = 0
            while index < samples.count {
                let block = samples[index..<min(index + 1024, samples.count)]
                if (block.map(abs).max() ?? 0) > 0.005 { kept.append(contentsOf: block) }
                index += 1024
            }
            return withoutSilence(kept)
        }
        func withoutSilence(_ samples: [Float]) -> [Float] {
            var kept: [Float] = []
            var silence: [Float] = []
            for sample in samples {
                if abs(sample) < 0.0005 { silence.append(sample); continue }
                if silence.count < 32 { kept.append(contentsOf: silence) }
                silence.removeAll(keepingCapacity: true)
                kept.append(sample)
            }
            return kept
        }
        func frequency(_ samples: [Float]) -> Double {
            var starts: [Int] = []
            var armed = false
            for (index, sample) in samples.enumerated() {
                if sample < -0.05 { armed = true } else if armed, sample > 0.05 { starts.append(index); armed = false }
            }
            guard starts.count > 100, let first = starts.first, let last = starts.last else { return 0 }
            return Double(starts.count - 1) / (Double(last - first) / 44_100)
        }
        let l = audible(rig.left), r = audible(rig.right)
        audibleSeconds = Double(l.count) / 44_100
        peak = rig.left.map(abs).max() ?? 0
        leftHz = frequency(l)
        rightHz = frequency(r)
    }

    var text: String {
        String(format: "%.3f s audible, peak %.2f, L %.0f Hz, R %.0f Hz", audibleSeconds, peak, leftHz, rightHz)
    }
}
