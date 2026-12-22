import Foundation
import AVFAudio
import JellyampCore

/// One playback chain: AVAudioPlayerNode → 10-band AVAudioUnitEQ → main mixer.
/// `AudioEnginePlayer` alternates two of these for crossfades.
final class TrackSchedulerNode {
    let player = AVAudioPlayerNode()
    let eq = AVAudioUnitEQ(numberOfBands: 10)

    func attach(to engine: AVAudioEngine) {
        engine.attach(player)
        engine.attach(eq)
        engine.connect(player, to: eq, format: nil)
        engine.connect(eq, to: engine.mainMixerNode, format: nil)
    }

    func apply(preset: EQPreset) {
        for (index, band) in preset.bands.prefix(eq.bands.count).enumerated() {
            let eqBand = eq.bands[index]
            eqBand.filterType = .parametric
            eqBand.frequency = Float(band.frequency)
            eqBand.gain = Float(band.gainDB)
            eqBand.bandwidth = Float(band.bandwidth)
            eqBand.bypass = false
        }
    }
}
