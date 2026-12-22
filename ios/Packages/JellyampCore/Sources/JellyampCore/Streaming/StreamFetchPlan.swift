import Foundation

/// Decides how a track's bytes are fetched: which range to ask for next, what
/// a response means, and when to try again. Pure logic; `StreamingAudioSource`
/// executes it with `URLSession`.
///
/// An original file is fetched in ranges of `chunkSize`. That gives three
/// things one long request cannot: the download pauses while enough audio is
/// buffered (no whole album side in memory), no idle connection is left for
/// the server or a proxy to kill, and a dropped connection continues at the
/// byte where it broke. A server that ignores `Range` (200 instead of 206) is
/// read to its end in one go.
public struct StreamFetchPlan: Equatable, Sendable {
    public enum Failure: Error, Equatable, Sendable {
        /// 401: the token was not accepted.
        case unauthorized
        /// 404 / 410.
        case notFound
        /// Any other HTTP status that is not audio.
        case server(status: Int)
        /// 200, but the body is a web page or JSON — a proxy or a login wall.
        case notAudio
        /// No connection, timeout, or the connection kept breaking.
        case unreachable
    }

    /// What to do with a response, before its body arrives.
    public enum ResponseAction: Equatable, Sendable {
        case accept
        /// Worth another try after the delay (502, 503, 504, 429, …).
        case retry(after: TimeInterval)
        case fail(Failure)
    }

    /// What to do when a request has ended.
    public enum CompletionAction: Equatable, Sendable {
        /// All bytes are there.
        case finished
        /// Ask for the next range as soon as there is room in the buffer.
        case requestNext
        case retry(after: TimeInterval)
        case fail(Failure)
    }

    public let usesRanges: Bool
    public let chunkSize: Int64
    public var maxAttempts: Int

    /// Offset of the next byte wanted.
    public private(set) var offset: Int64 = 0
    /// Size of the whole file, once a response told.
    public private(set) var totalSize: Int64?
    /// Failed attempts since the last byte arrived.
    public private(set) var failedAttempts = 0
    /// The server answered a range request with the whole file.
    public private(set) var serverIgnoresRanges = false
    /// Bytes at the start of the current body that were already delivered.
    private var bytesToSkip: Int64 = 0

    /// - Parameter usesRanges: false for a transcode, whose length is unknown
    ///   and which cannot be continued in the middle.
    public init(usesRanges: Bool, chunkSize: Int64 = 4 * 1024 * 1024, maxAttempts: Int = 5) {
        self.usesRanges = usesRanges
        self.chunkSize = max(1, chunkSize)
        self.maxAttempts = max(1, maxAttempts)
    }

    /// `Range` header for the next request; nil asks for everything.
    public var rangeHeader: String? {
        guard usesRanges else { return nil }
        return "bytes=\(offset)-\(offset + chunkSize - 1)"
    }

    /// Continue at another byte (a seek).
    public mutating func jump(to newOffset: Int64) {
        offset = max(0, newOffset)
        bytesToSkip = 0
        failedAttempts = 0
    }

    public mutating func received(status: Int, contentRange: String?, contentLength: Int64?, contentType: String?) -> ResponseAction {
        bytesToSkip = 0
        switch status {
        case 200, 206:
            if let contentType, Self.isDocument(contentType) { return .fail(.notAudio) }
            if status == 206 {
                if let total = Self.total(inContentRange: contentRange) { totalSize = total }
            } else {
                if usesRanges {
                    serverIgnoresRanges = true
                    bytesToSkip = offset
                }
                if let contentLength, contentLength > 0 { totalSize = contentLength }
            }
            return .accept
        case 416:
            // Asked past the end: everything has been read.
            if let total = Self.total(inContentRange: contentRange) { totalSize = total }
            else { totalSize = totalSize ?? offset }
            return .accept
        case 401:
            return .fail(.unauthorized)
        case 404, 410:
            return .fail(.notFound)
        case 408, 425, 429, 502, 503, 504:
            return nextAttempt().map(ResponseAction.retry(after:)) ?? .fail(.server(status: status))
        default:
            return .fail(.server(status: status))
        }
    }

    /// Body bytes arrived. Returns how many of them, from the front, were
    /// already delivered earlier and must be dropped.
    public mutating func received(bytes count: Int) -> Int {
        let skipped = min(bytesToSkip, Int64(count))
        bytesToSkip -= skipped
        offset += Int64(count) - skipped
        if Int64(count) > skipped { failedAttempts = 0 }
        return Int(skipped)
    }

    /// The request ended, with a transport error or without.
    public mutating func completed(withError hadError: Bool) -> CompletionAction {
        if let totalSize, offset >= totalSize { return .finished }
        if !hadError {
            // Without a known size the server's end of the body is the end.
            guard usesRanges, totalSize != nil else { return .finished }
            // The whole file was promised in one body and it ended early.
            if serverIgnoresRanges { return nextAttempt().map(CompletionAction.retry(after:)) ?? .fail(.unreachable) }
            return .requestNext
        }
        // A transcode that broke has no byte position to continue from; the
        // player restarts it at the time it had reached.
        guard usesRanges || offset == 0 else { return .fail(.unreachable) }
        return nextAttempt().map(CompletionAction.retry(after:)) ?? .fail(.unreachable)
    }

    private mutating func nextAttempt() -> TimeInterval? {
        failedAttempts += 1
        guard failedAttempts < maxAttempts else { return nil }
        return min(8, 0.5 * pow(2, Double(failedAttempts - 1)))
    }

    static func total(inContentRange header: String?) -> Int64? {
        guard let last = header?.split(separator: "/").last else { return nil }
        return Int64(last.trimmingCharacters(in: .whitespaces))
    }

    public static func isDocument(_ contentType: String) -> Bool {
        let type = contentType.lowercased()
        return type.hasPrefix("text/") || type.hasPrefix("application/json") || type.hasPrefix("application/xhtml")
            || type.hasPrefix("application/problem+json")
    }
}
