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

    /// Renders until `isDone` or `seconds` of audio, pacing itself so that
    /// the decoder (its own queue, network) can keep up.
    func render(seconds: Double, until isDone: () -> Bool) throws {
        let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096)!
        while Double(left.count) / 44_100 < seconds, !isDone() {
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

    /// Audible time = blocks louder than -46 dBFS; frequency from zero
    /// crossings over the audible part.
    init(_ rig: Rig) {
        func audible(_ samples: [Float]) -> [Float] {
            var kept: [Float] = []
            var index = 0
            while index < samples.count {
                let block = samples[index..<min(index + 1024, samples.count)]
                if (block.map(abs).max() ?? 0) > 0.005 { kept.append(contentsOf: block) }
                index += 1024
            }
            return kept
        }
        func frequency(_ samples: [Float]) -> Double {
            guard samples.count > 4410 else { return 0 }
            var crossings = 0
            for index in 1..<samples.count where samples[index - 1] < 0 && samples[index] >= 0 { crossings += 1 }
            return Double(crossings) / (Double(samples.count) / 44_100)
        }
        let l = audible(rig.left), r = audible(rig.right)
        audibleSeconds = Double(l.count) / 44_100
        peak = rig.left.map(abs).max() ?? 0
        leftHz = frequency(l)
        rightHz = frequency(r)
    }

    var text: String {
        String(format: "%.2f s audible, peak %.2f, L %.0f Hz, R %.0f Hz", audibleSeconds, peak, leftHz, rightHz)
    }
}
