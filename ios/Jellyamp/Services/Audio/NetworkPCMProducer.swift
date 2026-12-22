import AudioToolbox
import AVFoundation
import Foundation
import JellyampCore
import OSLog

/// Decodes a track while it downloads: bytes (`StreamFetchPlan` +
/// `URLSession`) → `AudioFileStream` → `AudioConverter` → PCM.
///
/// `@unchecked Sendable`: confined to `queue`, which is also the queue the
/// URLSession delivers on.
final class NetworkPCMProducer: NSObject, PCMProducer, @unchecked Sendable {
    var onProgress: (() -> Void)?

    private let url: URL
    private let headers: [String: String]
    private let duration: TimeInterval
    private let outputFormat: AVAudioFormat
    private let queue: DispatchQueue
    private let log = Logger(subsystem: "dev.djtobi.Jellyamp", category: "Streaming")

    // Fetching
    private var plan: StreamFetchPlan
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var rejection: StreamFetchPlan.ResponseAction?
    private var isSuspended = false
    private var nextRequestIsDue = false
    private var allBytesRead = false
    private var stopped = false
    private var failure: PlaybackFailure?

    // Parsing
    private var fileTypeHint: AudioFileTypeID
    private var streamID: AudioFileStreamID?
    private var isReady = false
    private var formatIsUnsupported = false
    private var discontinuity = false
    private var parseErrors = 0
    /// Everything received before the format was known, to start over
    /// without the type hint when the hint turns out to be wrong.
    private var headerBytes = Data()
    private var seekTime: TimeInterval?
    /// Set after a seek in uncompressed audio: the bytes are the samples and
    /// need no parser (which does not find its way back into WAV or AIFF).
    /// Holds how many are left before whatever follows the audio in the file.
    private var rawBytesLeft: Int64?
    private var partialRawPacket = Data()
    /// The end of what was parsed and the last packet found in it, to find
    /// the FLAC frame the parser keeps to itself (`recoverLastFLACFrame`).
    private var recentBytes = Data()
    private var lastPacketBytes = Data()

    // Decoding
    private struct Packet {
        let bytes: Data
        /// nil for formats with constant packets (PCM).
        let description: AudioStreamPacketDescription?
        let packetCount: UInt32
    }
    private var packets: [Packet] = []
    private var firstPacket = 0
    private var bufferedBytes = 0
    private var converter: AudioConverterRef?
    private var sourceFormat = AudioStreamBasicDescription()
    private var decodeErrors = 0
    // Input handed to the converter must outlive the callback, until the
    // next one.
    private var inputBytes: UnsafeMutableRawPointer?
    private let inputDescription = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)

    /// Compressed bytes kept ahead: minutes of FLAC, an album side of MP3.
    private static let bufferLimit = 8 * 1024 * 1024
    /// A transcode is one response that can only be slowed down, not split.
    private static let suspendLimit = 24 * 1024 * 1024
    private static let headerLimit = 16 * 1024 * 1024
    /// More than two of the largest FLAC frames in practice.
    private static let recentLimit = 256 * 1024

    /// - Parameters:
    ///   - isOriginalFile: the bytes are a file that can be read in ranges;
    ///     false for a transcode that is encoded while it is sent.
    ///   - startTime: where to start in an original file. A transcode is
    ///     requested with its start position in the URL instead.
    init(url: URL, headers: [String: String], isOriginalFile: Bool, startTime: TimeInterval, duration: TimeInterval,
         fileTypeHint: AudioFileTypeID, outputFormat: AVAudioFormat, queue: DispatchQueue) {
        self.url = url
        self.headers = headers
        self.duration = duration
        self.fileTypeHint = fileTypeHint
        self.outputFormat = outputFormat
        self.queue = queue
        self.plan = StreamFetchPlan(usesRanges: isOriginalFile)
        self.seekTime = isOriginalFile && startTime > 0 ? startTime : nil
        super.init()
    }

    deinit {
        inputBytes?.deallocate()
        inputDescription.deallocate()
        if let converter { AudioConverterDispose(converter) }
        if let streamID { AudioFileStreamClose(streamID) }
    }

    func start() {
        guard openParser() else { fail(.unsupportedFormat); return }
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 15
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        let operations = OperationQueue()
        operations.maxConcurrentOperationCount = 1
        operations.underlyingQueue = queue
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: operations)
        request()
    }

    func stop() {
        stopped = true
        onProgress = nil
        task?.cancel()
        task = nil
        session?.invalidateAndCancel()
        session = nil
        packets.removeAll()
        firstPacket = 0
        headerBytes = Data()
        if let converter { AudioConverterDispose(converter) }
        converter = nil
        if let streamID { AudioFileStreamClose(streamID) }
        streamID = nil
    }

    private func fail(_ reason: PlaybackFailure) {
        guard failure == nil, !stopped else { return }
        failure = reason
        log.error("stream failed: \(String(describing: reason), privacy: .public)")
        task?.cancel()
        task = nil
        onProgress?()
    }

    // MARK: - Fetching

    private func request() {
        guard !stopped, failure == nil, let session else { return }
        nextRequestIsDue = false
        rejection = nil
        isSuspended = false
        var request = URLRequest(url: url)
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let range = plan.rangeHeader { request.setValue(range, forHTTPHeaderField: "Range") }
        let task = session.dataTask(with: request)
        self.task = task
        task.resume()
    }

    private func requestAgain(after delay: TimeInterval) {
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.task == nil else { return }
            self.request()
        }
    }

    /// Room in the buffer again: carry on downloading.
    private func fetchMoreIfThereIsRoom() {
        if nextRequestIsDue, bufferedBytes < Self.bufferLimit { request() }
        if isSuspended, bufferedBytes < Self.suspendLimit / 2 {
            isSuspended = false
            task?.resume()
        }
    }

    // MARK: - Parsing

    private func openParser() -> Bool {
        if let streamID { AudioFileStreamClose(streamID) }
        streamID = nil
        let context = Unmanaged.passUnretained(self).toOpaque()
        return AudioFileStreamOpen(context, propertyCallback, packetsCallback, fileTypeHint, &streamID) == noErr
    }

    private func consume(_ data: Data) {
        guard !data.isEmpty, failure == nil else { return }
        if rawBytesLeft != nil { consumeRaw(data); return }
        if !isReady {
            headerBytes.append(data)
            guard headerBytes.count <= Self.headerLimit else { fail(.unsupportedFormat); return }
        }
        let status = parse(data)
        if formatIsUnsupported { fail(.unsupportedFormat); return }
        if status != noErr {
            if isReady {
                // Damaged bytes in the middle: skip to the next good frame.
                discontinuity = true
                parseErrors += 1
                if parseErrors > 50 { fail(.unsupportedFormat) }
            } else if fileTypeHint != 0 {
                // The container name was wrong; let the bytes speak.
                fileTypeHint = 0
                guard openParser(), parse(headerBytes) == noErr else { fail(.unsupportedFormat); return }
            } else {
                fail(.unsupportedFormat)
            }
        }
        if isReady {
            headerBytes = Data()
            if sourceFormat.mFormatID == kAudioFormatFLAC {
                recentBytes.append(data)
                if recentBytes.count > Self.recentLimit { recentBytes = Data(recentBytes.suffix(Self.recentLimit)) }
            }
            if let time = seekTime {
                seekTime = nil
                continueReading(at: time)
            }
        }
    }

    private func parse(_ data: Data) -> OSStatus {
        guard let streamID else { return kAudioFileStreamError_NotOptimized }
        let flags: AudioFileStreamParseFlags = discontinuity ? .discontinuity : []
        discontinuity = false
        return data.withUnsafeBytes { AudioFileStreamParseBytes(streamID, UInt32(data.count), $0.baseAddress, flags) }
    }

    /// The header is known: jump to the packet that plays at `time`.
    private func continueReading(at time: TimeInterval) {
        guard let streamID else { return }
        packets.removeAll()
        firstPacket = 0
        bufferedBytes = 0
        let dataOffset: Int64 = property(kAudioFileStreamProperty_DataOffset) ?? 0
        recentBytes = Data()
        lastPacketBytes = Data()
        var target: Int64?
        if sourceFormat.mFormatID == kAudioFormatLinearPCM, sourceFormat.mBytesPerPacket > 0 {
            let byteOffset = Int64(time * sourceFormat.mSampleRate) * Int64(sourceFormat.mBytesPerPacket)
            let size: UInt64 = property(kAudioFileStreamProperty_AudioDataByteCount) ?? 0
            rawBytesLeft = size > 0 ? max(0, Int64(clamping: size) - byteOffset) : .max
            target = dataOffset + byteOffset
        } else if sourceFormat.mFramesPerPacket > 0 {
            var byteOffset: Int64 = 0
            var flags = AudioFileStreamSeekFlags()
            let packet = Int64(time * sourceFormat.mSampleRate / Double(sourceFormat.mFramesPerPacket))
            if AudioFileStreamSeek(streamID, packet, &byteOffset, &flags) == noErr, !flags.contains(.offsetIsEstimated) {
                target = dataOffset + byteOffset
            }
        }
        if target == nil, let size = plan.totalSize, duration > 0 {
            // No packet table: the bitrate decides, the parser finds the frame.
            target = dataOffset + Int64(Double(size - dataOffset) * min(1, time / duration))
        }
        guard let target else { fail(.unsupportedFormat); return }
        task?.cancel()
        task = nil
        allBytesRead = false
        discontinuity = true
        plan.jump(to: target)
        request()
    }

    private func consumeRaw(_ data: Data) {
        guard let left = rawBytesLeft else { return }
        let audio = data.prefix(Int(clamping: min(left, Int64(data.count))))
        rawBytesLeft = left - Int64(audio.count)
        partialRawPacket.append(audio)
        let packetSize = Int(sourceFormat.mBytesPerPacket)
        let whole = partialRawPacket.count / packetSize * packetSize
        guard whole > 0 else { return }
        partialRawPacket.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            handlePackets(count: UInt32(whole / packetSize), byteCount: UInt32(whole), bytes: base, descriptions: nil)
        }
        partialRawPacket = Data(partialRawPacket.dropFirst(whole))
    }

    /// `AudioFileStream` recognises the end of a FLAC frame by the start of
    /// the next one and never hands out the last frame of a file (0.09 s,
    /// audible where an album runs from one track into the next). It is
    /// whatever follows the last packet.
    private func recoverLastFLACFrame() {
        guard sourceFormat.mFormatID == kAudioFormatFLAC, !lastPacketBytes.isEmpty,
              let last = recentBytes.range(of: lastPacketBytes, options: .backwards) else { return }
        let frame = Data(recentBytes[last.upperBound...])
        guard frame.count > 4, frame.starts(with: [0xFF]) else { return }
        append(Packet(bytes: frame, description: AudioStreamPacketDescription(
            mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(frame.count)), packetCount: 1))
    }

    private func property<T: FixedWidthInteger>(_ id: AudioFileStreamPropertyID) -> T? {
        guard let streamID else { return nil }
        var value: T = 0
        var size = UInt32(MemoryLayout<T>.size)
        return AudioFileStreamGetProperty(streamID, id, &size, &value) == noErr ? value : nil
    }

    fileprivate func handleProperty(_ id: AudioFileStreamPropertyID) {
        guard id == kAudioFileStreamProperty_ReadyToProducePackets, !isReady else { return }
        isReady = makeConverter()
        formatIsUnsupported = !isReady
        if isReady {
            plan.maxAttempts = 9    // playing now: ride out about half a minute without a connection
            log.info("format: \(self.sourceFormat.mSampleRate, privacy: .public) Hz, \(self.sourceFormat.mChannelsPerFrame, privacy: .public) ch, id \(self.sourceFormat.mFormatID, privacy: .public)")
        }
    }

    // MARK: - Decoder set-up

    private func makeConverter() -> Bool {
        guard let streamID else { return false }
        // HE-AAC lists several descriptions of the same data, richest first;
        // the plain data format would decode it at half the sample rate.
        var candidates: [AudioStreamBasicDescription] = []
        var listSize: UInt32 = 0
        if AudioFileStreamGetPropertyInfo(streamID, kAudioFileStreamProperty_FormatList, &listSize, nil) == noErr, listSize > 0 {
            var list = [AudioFormatListItem](repeating: AudioFormatListItem(), count: Int(listSize) / MemoryLayout<AudioFormatListItem>.stride)
            if AudioFileStreamGetProperty(streamID, kAudioFileStreamProperty_FormatList, &listSize, &list) == noErr {
                candidates = list.map(\.mASBD)
            }
        }
        var plain = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        if AudioFileStreamGetProperty(streamID, kAudioFileStreamProperty_DataFormat, &size, &plain) == noErr { candidates.append(plain) }

        var destination = outputFormat.streamDescription.pointee
        for var candidate in candidates where candidate.mSampleRate > 0 {
            var created: AudioConverterRef?
            guard AudioConverterNew(&candidate, &destination, &created) == noErr, let created else { continue }
            sourceFormat = candidate
            converter = created
            configure(created)
            return true
        }
        return false
    }

    private func configure(_ converter: AudioConverterRef) {
        guard let streamID else { return }
        // The decoder configuration stored in the file ("magic cookie"). ALAC
        // cannot be decoded without it; AAC and FLAC in some files neither.
        var size: UInt32 = 0
        if AudioFileStreamGetPropertyInfo(streamID, kAudioFileStreamProperty_MagicCookieData, &size, nil) == noErr, size > 0 {
            var cookie = [UInt8](repeating: 0, count: Int(size))
            if AudioFileStreamGetProperty(streamID, kAudioFileStreamProperty_MagicCookieData, &size, &cookie) == noErr {
                let status = AudioConverterSetProperty(converter, kAudioConverterDecompressionMagicCookie, size, cookie)
                if status != noErr { log.error("decoder rejected the magic cookie: \(status, privacy: .public)") }
            }
        }
        if sourceFormat.mChannelsPerFrame == 1, outputFormat.channelCount == 2 {
            var map: [Int32] = [0, 0]   // a mono track belongs on both sides
            AudioConverterSetProperty(converter, kAudioConverterChannelMap, UInt32(MemoryLayout<Int32>.size * 2), &map)
        } else if sourceFormat.mChannelsPerFrame > outputFormat.channelCount {
            var downmix: UInt32 = 1
            AudioConverterSetProperty(converter, kAudioConverterPropertyPerformDownmix, UInt32(MemoryLayout<UInt32>.size), &downmix)
        }
    }

    // MARK: - Packets

    fileprivate func handlePackets(count: UInt32, byteCount: UInt32, bytes: UnsafeRawPointer,
                                   descriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?) {
        guard seekTime == nil else { return }   // the header chunk of a seek; not where we want to play
        if let descriptions {
            for index in 0..<Int(count) {
                let description = descriptions[index]
                guard description.mDataByteSize > 0 else { continue }
                append(Packet(bytes: Data(bytes: bytes + Int(description.mStartOffset), count: Int(description.mDataByteSize)),
                              description: description, packetCount: 1))
            }
            if sourceFormat.mFormatID == kAudioFormatFLAC, let last = packets.last { lastPacketBytes = last.bytes }
        } else {
            // Constant packets (WAV, AIFF): hand them on in blocks.
            let packetSize = max(1, Int(sourceFormat.mBytesPerPacket))
            let blockSize = packetSize * 4096
            var offset = 0
            while offset + packetSize <= Int(byteCount) {
                let length = min(blockSize, (Int(byteCount) - offset) / packetSize * packetSize)
                append(Packet(bytes: Data(bytes: bytes + offset, count: length), description: nil,
                              packetCount: UInt32(length / packetSize)))
                offset += length
            }
        }
    }

    private func append(_ packet: Packet) {
        packets.append(packet)
        bufferedBytes += packet.bytes.count
    }

    private func takePacket() -> Packet? {
        guard firstPacket < packets.count else { return nil }
        let packet = packets[firstPacket]
        firstPacket += 1
        bufferedBytes -= packet.bytes.count
        if firstPacket > 512, firstPacket * 2 > packets.count {
            packets.removeFirst(firstPacket)
            firstPacket = 0
        }
        return packet
    }

    // MARK: - Decoding

    func nextBuffer() -> PCMResult {
        while !stopped {
            guard let converter else {
                if let failure { return .failed(failure) }
                return allBytesRead ? .failed(.unsupportedFormat) : .needsData
            }
            // What has already arrived still plays when the download failed.
            if firstPacket >= packets.count, !allBytesRead {
                if let failure { return .failed(failure) }
                return .needsData
            }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: PCMFormat.framesPerBuffer) else {
                return .failed(.unknown)
            }
            // An empty buffer tells the converter there is no room at all.
            buffer.frameLength = buffer.frameCapacity
            var frames = buffer.frameCapacity
            let context = Unmanaged.passUnretained(self).toOpaque()
            let status = AudioConverterFillComplexBuffer(converter, converterInputCallback, context, &frames,
                                                         buffer.mutableAudioBufferList, nil)
            fetchMoreIfThereIsRoom()
            if frames > 0 {
                decodeErrors = 0
                buffer.frameLength = frames
                return .buffer(buffer)
            }
            if status == noErr { return .finished }
            if status == needsMoreInput { continue }
            // A packet the decoder refuses is dropped; a file it refuses
            // altogether must not go on as silence.
            decodeErrors += 1
            if decodeErrors > 30 {
                log.error("decoder error \(status, privacy: .public)")
                return .failed(.unsupportedFormat)
            }
            AudioConverterReset(converter)
        }
        return .finished
    }

    fileprivate func provideInput(packetCount: UnsafeMutablePointer<UInt32>, data: UnsafeMutablePointer<AudioBufferList>,
                                  descriptions: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?) -> OSStatus {
        guard let packet = takePacket() else {
            packetCount.pointee = 0
            // No error at the real end: the converter then hands out the
            // last frames it still holds.
            return allBytesRead ? noErr : needsMoreInput
        }
        let count = packet.bytes.count
        inputBytes?.deallocate()
        let bytes = UnsafeMutableRawPointer.allocate(byteCount: count, alignment: 16)
        packet.bytes.copyBytes(to: UnsafeMutableRawBufferPointer(start: bytes, count: count))
        inputBytes = bytes
        data.pointee.mNumberBuffers = 1
        data.pointee.mBuffers = AudioBuffer(mNumberChannels: sourceFormat.mChannelsPerFrame, mDataByteSize: UInt32(count), mData: bytes)
        packetCount.pointee = packet.packetCount
        if let description = packet.description {
            inputDescription.pointee = AudioStreamPacketDescription(
                mStartOffset: 0, mVariableFramesInPacket: description.mVariableFramesInPacket, mDataByteSize: UInt32(count))
            descriptions?.pointee = inputDescription
        }
        return noErr
    }
}

// MARK: - URLSession (delivers on `queue`)

extension NetworkPCMProducer: URLSessionDataDelegate {
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard dataTask === task, let http = response as? HTTPURLResponse else { completionHandler(.cancel); return }
        let action = plan.received(
            status: http.statusCode,
            contentRange: http.value(forHTTPHeaderField: "Content-Range"),
            contentLength: http.expectedContentLength,
            contentType: http.value(forHTTPHeaderField: "Content-Type")
        )
        if action == .accept { completionHandler(.allow); return }
        log.error("stream response: HTTP \(http.statusCode, privacy: .public)")
        rejection = action
        completionHandler(.cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard dataTask === task, !stopped else { return }
        let repeated = plan.received(bytes: data.count)
        consume(repeated > 0 ? Data(data.dropFirst(repeated)) : data)
        if !plan.usesRanges || plan.serverIgnoresRanges, !isSuspended, bufferedBytes > Self.suspendLimit {
            isSuspended = true
            dataTask.suspend()
        }
        onProgress?()
    }

    func urlSession(_ session: URLSession, task finished: URLSessionTask, didCompleteWithError error: Error?) {
        guard finished === task, !stopped else { return }
        task = nil
        if let rejection {
            self.rejection = nil
            switch rejection {
            case .accept: break
            case .retry(let delay): requestAgain(after: delay)
            case .fail(let reason): fail(PlaybackFailure(reason))
            }
            return
        }
        switch plan.completed(withError: error != nil) {
        case .finished:
            if !allBytesRead { recoverLastFLACFrame() }
            allBytesRead = true
            onProgress?()
        case .requestNext:
            nextRequestIsDue = true
            fetchMoreIfThereIsRoom()
        case .retry(let delay):
            log.info("connection lost at byte \(self.plan.offset, privacy: .public), again in \(delay, privacy: .public) s")
            requestAgain(after: delay)
        case .fail(let reason):
            fail(PlaybackFailure(reason))
        }
    }
}

extension PlaybackFailure {
    init(_ reason: StreamFetchPlan.Failure) {
        switch reason {
        case .unauthorized: self = .unauthorized
        case .notFound: self = .notFound
        case .server(let status): self = .serverError(status)
        case .notAudio, .unreachable: self = .serverUnreachable
        }
    }
}

/// Returned by the input callback while more bytes are on their way.
private let needsMoreInput: OSStatus = -1

// MARK: - C callbacks

private func propertyCallback(_ context: UnsafeMutableRawPointer, _ stream: AudioFileStreamID, _ id: AudioFileStreamPropertyID,
                              _ flags: UnsafeMutablePointer<AudioFileStreamPropertyFlags>) {
    Unmanaged<NetworkPCMProducer>.fromOpaque(context).takeUnretainedValue().handleProperty(id)
}

private func packetsCallback(_ context: UnsafeMutableRawPointer, _ byteCount: UInt32, _ packetCount: UInt32, _ bytes: UnsafeRawPointer,
                             _ descriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?) {
    Unmanaged<NetworkPCMProducer>.fromOpaque(context).takeUnretainedValue()
        .handlePackets(count: packetCount, byteCount: byteCount, bytes: bytes, descriptions: descriptions)
}

private func converterInputCallback(_ converter: AudioConverterRef, _ packetCount: UnsafeMutablePointer<UInt32>,
                                    _ data: UnsafeMutablePointer<AudioBufferList>,
                                    _ descriptions: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?,
                                    _ context: UnsafeMutableRawPointer?) -> OSStatus {
    guard let context else { packetCount.pointee = 0; return needsMoreInput }
    return Unmanaged<NetworkPCMProducer>.fromOpaque(context).takeUnretainedValue()
        .provideInput(packetCount: packetCount, data: data, descriptions: descriptions)
}
