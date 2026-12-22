import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Why a track does not play, precise enough to tell the user what to do
/// about it. The audio engine maps whatever went wrong (HTTP status,
/// `URLError`, a file the decoder rejects) onto one of these; the player UI
/// shows `message` and offers to try again.
public enum PlaybackFailure: Error, Equatable, Sendable {
    /// The server refused the token (401).
    case unauthorized
    /// The server has no such file any more (404, 410).
    case notFound
    /// No connection to the server at all: offline, DNS, TLS, timeout.
    case serverUnreachable
    /// Any other HTTP error status.
    case serverError(Int)
    /// The bytes arrived but are not audio this device can decode.
    case unsupportedFormat
    /// The audio engine or session could not be started (e.g. a phone call).
    case audioOutputUnavailable
    case unknown

    /// Localized sentence for the player, the banner and the CarPlay alert.
    public var message: String {
        let strings = CoreStrings.current
        switch self {
        case .unauthorized: return strings.playbackUnauthorized
        case .notFound: return strings.playbackNotFound
        case .serverUnreachable: return strings.playbackServerUnreachable
        case .serverError(let status): return strings.playbackServerError(status)
        case .unsupportedFormat: return strings.playbackUnsupportedFormat
        case .audioOutputUnavailable: return strings.playbackAudioOutputUnavailable
        case .unknown: return strings.playbackUnknownFailure
        }
    }

    /// The failure an HTTP status of a stream response means; nil for 2xx.
    public init?(httpStatus status: Int) {
        switch status {
        case 200..<300: return nil
        case 401: self = .unauthorized
        case 404, 410: self = .notFound
        default: self = .serverError(status)
        }
    }

    /// Maps a thrown error. Everything `URLSession` reports is a transport
    /// problem, because an HTTP error status is not an error to it.
    public init(_ error: Error) {
        if let failure = error as? PlaybackFailure {
            self = failure
        } else if error is URLError || (error as NSError).domain == NSURLErrorDomain {
            self = .serverUnreachable
        } else {
            self = .unknown
        }
    }

    /// The next track would fail the same way, so skipping ahead only moves
    /// the user away from what they wanted to hear.
    public var affectsEveryTrack: Bool {
        switch self {
        case .unauthorized, .audioOutputUnavailable: return true
        // Unreachable: the next track may be a download.
        case .serverUnreachable, .notFound, .serverError, .unsupportedFormat, .unknown: return false
        }
    }
}

public extension TrackFailurePolicy {
    /// Like `recordFailure()`, but stops at once when skipping cannot help.
    mutating func record(_ failure: PlaybackFailure) -> Action {
        if failure.affectsEveryTrack {
            recordSuccess()   // the next attempt starts with a full budget
            return .giveUp
        }
        return recordFailure()
    }
}

/// Recognises a response that is not audio although its HTTP status says all
/// is well: a sign-in page of a reverse proxy or captive portal, a JSON error
/// document, an empty body. Such bytes must neither be decoded nor kept as a
/// download.
///
/// Only what is certainly wrong is rejected. Audio in a format this check
/// does not know passes, the decoder has the last word.
public enum AudioPayload {
    /// How many bytes from the start of the body `isPlausible` wants to see.
    public static let headLength = 64

    /// - Parameters:
    ///   - head: the first bytes of the body (`headLength` are enough)
    ///   - contentType: the `Content-Type` header, when there is one
    public static func isPlausible(head: Data, contentType: String? = nil) -> Bool {
        guard !head.isEmpty else { return false }
        if let contentType {
            let type = contentType.lowercased()
                .split(separator: ";").first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            if rejectedContentTypes.contains(type) { return false }
        }
        return !looksLikeMarkup(head)
    }

    private static let rejectedContentTypes: Set<String> = [
        "text/html", "application/xhtml+xml", "application/json", "application/problem+json",
        "text/json", "text/xml", "application/xml",
    ]

    /// HTML, XML or JSON. No audio container starts with "<", "{" or "[",
    /// not even after a byte-order mark or whitespace; requiring printable
    /// text behind it keeps raw frames that happen to begin with such a byte.
    private static func looksLikeMarkup(_ head: Data) -> Bool {
        var bytes = Array(head.prefix(headLength))
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes.removeFirst(3) }
        let text = bytes.drop { $0 == 0x20 || (0x09...0x0D).contains($0) }
        guard let first = text.first, first == UInt8(ascii: "<") || first == UInt8(ascii: "{") || first == UInt8(ascii: "[")
        else { return false }
        return text.allSatisfy { $0 >= 0x20 && $0 != 0x7F || (0x09...0x0D).contains($0) }
    }
}
