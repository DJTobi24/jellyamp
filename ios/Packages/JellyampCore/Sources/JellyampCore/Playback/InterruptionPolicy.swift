import Foundation

/// Decides whether music comes back after a call, Siri or an alarm.
///
/// The system promises neither one "ended" per "began" nor pairs that do not
/// overlap: a call can interrupt Siri, and some interruptions never end. So
/// the wish to resume is remembered over consecutive "began" events (during
/// the second one the music is already paused, by the first), and forgotten
/// as soon as playback runs again by other means.
public struct InterruptionPolicy: Equatable, Sendable {
    private var resumesAfterwards = false

    public init() {}

    /// - Parameter isPlaying: the player plays or is loading in order to play
    /// - Returns: whether the player has to be paused
    public mutating func began(isPlaying: Bool) -> Bool {
        if isPlaying { resumesAfterwards = true }
        return isPlaying
    }

    /// - Parameter shouldResume: the system's `shouldResume` option
    /// - Returns: whether the player should play again
    public mutating func ended(shouldResume: Bool) -> Bool {
        defer { resumesAfterwards = false }
        return shouldResume && resumesAfterwards
    }

    /// Playback runs (again): an interruption that never reported its end is
    /// over, and a later pause by the user must not be undone.
    public mutating func playbackStarted() {
        resumesAfterwards = false
    }
}
