import Foundation

/// A single logical Ogg Opus stream. Container timestamps use Opus's fixed 48 kHz clock.
nonisolated final class OggOpusDemuxer: MediaDemuxer, @unchecked Sendable {
    let fileSize: UInt64
    let duration: Double
    struct Comments {
        var title: String?
        var language: String?
        var artist: String?
        var album: String?
    }

    let comments: Comments
    let audioTracks: [DemuxedTrack]
    let videoTracks: [DemuxedTrack] = []
    let subtitleTracks: [DemuxedTrack] = []

    private static let sampleRate = 48_000.0
    private static let preroll = UInt64(3_840)
    private static let maximumPageSize = 27 + 255 + 255 * 255
    private static let maximumAudioPacketSize = 64 * 1024
    private static let maximumCommentSize = 16 * 1024 * 1024
    private static let capturePattern = Data("OggS".utf8)
    private static let crcTable: [UInt32] = (0..<256).map { value in
        var bits = UInt32(value) << 24
        for _ in 0..<8 {
            bits = (bits << 1) ^ (bits & 0x8000_0000 == 0 ? 0 : 0x04C1_1DB7)
        }
        return bits
    }

    private struct Anchor {
        let offset: UInt64
        let sequence: UInt32
        let position: UInt64
    }

    private struct Page {
        let offset: UInt64
        let end: UInt64
        let flags: UInt8
        let granule: UInt64
        let serial: UInt32
        let sequence: UInt32
        let laces: Data
        let body: Data

        var isContinuation: Bool { flags & 1 != 0 }
        var isBeginning: Bool { flags & 2 != 0 }
        var isEnd: Bool { flags & 4 != 0 }
        var endsWithContinuation: Bool { laces.last == 255 }
    }

    private final class FileWindow {
        private static let capacity = 128 * 1024
        let length: UInt64
        private let handle: FileHandle
        private var start: UInt64 = 0
        private var bytes = Data()

        init(url: URL) throws {
            handle = try FileHandle(forReadingFrom: url)
            length = try handle.seekToEnd()
        }

        func read(at offset: UInt64, count: Int) throws -> Data {
            guard offset <= length, count >= 0, UInt64(count) <= length - offset,
                  count <= Self.capacity else { throw OggOpusError.page }
            if count == 0 { return Data() }
            if offset < start || offset - start + UInt64(count) > UInt64(bytes.count) {
                try handle.seek(toOffset: offset)
                let readCount = Int(min(UInt64(Self.capacity), length - offset))
                var window = try handle.read(upToCount: readCount) ?? Data()
                // A short read can make progress without reaching the end of
                // the file. Complete just the requested bytes before retrying.
                while window.count < count {
                    guard let more = try handle.read(upToCount: count - window.count), !more.isEmpty else {
                        throw OggOpusError.page
                    }
                    window.append(more)
                }
                start = offset
                bytes = window
            }
            let index = Int(offset - start)
            return Data(bytes[index..<(index + count)])
        }

        func close() {
            try? handle.close()
            bytes = Data()
        }
    }

    private struct PacketAssembly {
        var partial = Data()

        mutating func take(from page: Page, limit: Int) throws -> [Data] {
            guard page.isContinuation == !partial.isEmpty else { throw OggOpusError.page }
            var bytesRead = 0
            var completed: [Data] = []
            for lace in page.laces {
                let length = Int(lace)
                guard length <= limit - partial.count else { throw OggOpusError.packet }
                partial.append(page.body[bytesRead..<(bytesRead + length)])
                bytesRead += length
                if lace < 255 {
                    completed.append(partial)
                    partial = Data()
                }
            }
            return completed
        }
    }

    private let lock = NSLock()
    private let source: FileWindow
    private let serial: UInt32
    private let origin: UInt64
    private let preSkip: UInt64
    private let terminalPageOffset: UInt64
    private let firstAudio: Anchor
    private var cursor: Anchor
    private var latestAnchor: Anchor
    private var assembly = PacketAssembly()
    private var pending: ArraySlice<DemuxedPacket> = []
    private var closed = false

    init(url: URL) throws {
        let source = try FileWindow(url: url)
        let length = source.length
        let identification = try Self.readPage(source, offset: 0, fileSize: length)
        guard identification.flags == 2, identification.sequence == 0, identification.granule == 0,
              !identification.endsWithContinuation else { throw OggOpusError.header }

        var headers = PacketAssembly()
        let head = try headers.take(from: identification, limit: 4_096)
        guard head.count == 1, head[0].count >= 19, head[0].prefix(8) == Data("OpusHead".utf8),
              (1...15).contains(head[0][8]) else { throw OggOpusError.header }
        let channels = Int(head[0][9])
        switch head[0][18] {
        case 0:
            guard (1...2).contains(channels) else { throw OggOpusError.configuration }
        case 1:
            guard (1...8).contains(channels), head[0].count >= 21 + channels else {
                throw OggOpusError.configuration
            }
            let streams = Int(head[0][19])
            let coupled = Int(head[0][20])
            let codedChannels = streams + coupled
            guard streams > 0, coupled <= streams, codedChannels <= 255,
                  head[0][21..<(21 + channels)].allSatisfy({ $0 == 255 || Int($0) < codedChannels }) else {
                throw OggOpusError.configuration
            }
        default:
            throw OggOpusError.configuration
        }
        let preSkip = UInt64(head[0][10]) | UInt64(head[0][11]) << 8
        let serial = identification.serial

        var offset = identification.end
        var sequence: UInt32 = 1
        let comments: Comments
        while true {
            let page = try Self.readPage(source, offset: offset, fileSize: length)
            guard page.serial == serial, page.sequence == sequence, !page.isBeginning, !page.isEnd else {
                throw OggOpusError.stream
            }
            offset = page.end
            sequence &+= 1
            let tags = try headers.take(from: page, limit: Self.maximumCommentSize)
            if tags.isEmpty {
                guard page.granule == .max else { throw OggOpusError.header }
                continue
            }
            guard tags.count == 1, headers.partial.isEmpty, page.granule == 0 else {
                throw OggOpusError.header
            }
            comments = try Self.readTrackComments(tags[0])
            break
        }

        var initialAudio = PacketAssembly()
        var scanOffset = offset
        var scanSequence = sequence
        let origin: UInt64
        while true {
            let page = try Self.readPage(source, offset: scanOffset, fileSize: length)
            guard page.serial == serial, page.sequence == scanSequence, !page.isBeginning else {
                throw OggOpusError.stream
            }
            let packets = try initialAudio.take(from: page, limit: Self.maximumAudioPacketSize)
            if !packets.isEmpty {
                let frames = try packets.reduce(UInt64(0)) { try $0 + Self.packetFrames($1) }
                guard page.granule < UInt64(Int64.max), page.isEnd || page.granule >= frames else {
                    throw OggOpusError.granule
                }
                origin = page.granule >= frames ? page.granule - frames : 0
                break
            }
            guard page.granule == .max, !page.isEnd else { throw OggOpusError.granule }
            scanOffset = page.end
            scanSequence &+= 1
        }

        let tailOffset = length - min(length, UInt64(Self.maximumPageSize))
        guard let last = try Self.findPage(source, from: tailOffset, fileSize: length, matching: {
            $0.end == length && $0.isEnd
        }), last.serial == serial else { throw OggOpusError.stream }
        guard last.granule < UInt64(Int64.max), last.granule >= origin,
              last.granule - origin >= preSkip else { throw OggOpusError.granule }

        let first = Anchor(offset: offset, sequence: sequence, position: origin)
        self.fileSize = length
        self.duration = Double(last.granule - origin - preSkip) / Self.sampleRate
        self.source = source
        self.serial = serial
        self.origin = origin
        self.preSkip = preSkip
        self.terminalPageOffset = last.offset
        self.firstAudio = first
        self.cursor = first
        self.latestAnchor = first
        self.comments = comments
        self.audioTracks = [DemuxedTrack(
            trackNumber: 1, trackUID: UInt64(serial), type: .audio, codecID: "A_OPUS",
            codecPrivate: head[0], sampleRate: Self.sampleRate, channels: channels,
            codecDelayNs: preSkip * 1_000_000_000 / 48_000,
            seekPreRollNs: 80_000_000, name: comments.title, language: comments.language, isDefault: true
        )]
    }

    func seek(to targetSeconds: Double) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, targetSeconds.isFinite else { return }

        let targetFrame = min(Double(Int64.max / 2), max(0, min(duration, targetSeconds)) * Self.sampleRate)
        let codedTarget = origin + preSkip + UInt64(targetFrame.rounded(.down))
        let prerollStart = codedTarget - min(codedTarget, Self.preroll)
        var anchor = latestAnchor.position <= prerollStart ? latestAnchor : firstAudio
        if prerollStart > firstAudio.position {
            var upper = terminalPageOffset
            // A probe only needs the next complete page. A page that ends with a
            // partial packet cannot become a restart point.
            for _ in 0..<32 {
                guard upper > anchor.offset else { break }
                let midpoint = anchor.offset + (upper - anchor.offset) / 2
                guard let page = try? Self.findPage(source, from: midpoint, fileSize: fileSize, before: upper, matching: {
                    $0.serial == self.serial && !$0.isBeginning && !$0.isEnd
                        && !$0.endsWithContinuation && $0.granule < UInt64(Int64.max)
                }) else {
                    upper = midpoint
                    continue
                }
                if page.granule >= anchor.position, page.granule <= prerollStart {
                    anchor = Anchor(offset: page.end, sequence: page.sequence &+ 1, position: page.granule)
                } else {
                    upper = midpoint
                }
            }
        }
        cursor = anchor
        assembly = PacketAssembly()
        pending = []
    }

    func nextPacket() throws -> DemuxedPacket? {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return nil }
        while pending.isEmpty, cursor.offset < fileSize {
            let page = try Self.readPage(source, offset: cursor.offset, fileSize: fileSize)
            guard page.serial == serial, page.sequence == cursor.sequence, !page.isBeginning,
                  page.isEnd == (page.offset == terminalPageOffset) else { throw OggOpusError.stream }

            var nextAssembly = assembly
            let packets = try nextAssembly.take(from: page, limit: Self.maximumAudioPacketSize)
            var position = cursor.position
            if packets.isEmpty {
                guard page.granule == .max, !page.isEnd else { throw OggOpusError.granule }
            } else {
                let frames = try packets.map(Self.packetFrames)
                let decodedEnd = position + frames.reduce(0, +)
                guard decodedEnd <= UInt64(Int64.max), page.granule >= position,
                      page.isEnd ? (page.granule <= decodedEnd && nextAssembly.partial.isEmpty)
                          : page.granule == decodedEnd else { throw OggOpusError.granule }

                var output: [DemuxedPacket] = []
                output.reserveCapacity(packets.count)
                for (data, count) in zip(packets, frames) {
                    let end = position + count
                    let trim = end - min(end, max(position, page.granule))
                    let pts = Double(position - origin) / Self.sampleRate
                    output.append(DemuxedPacket(
                        trackNumber: 1, pts: pts, dts: pts, duration: Double(count) / Self.sampleRate,
                        isKeyframe: true, data: data, fileOffset: page.offset,
                        trailingAudioTrim: Double(trim) / Self.sampleRate
                    ))
                    position = end
                }
                pending = output[...]
            }
            cursor = Anchor(offset: page.end, sequence: page.sequence &+ 1, position: position)
            assembly = nextAssembly
            if assembly.partial.isEmpty, !page.isEnd, position >= latestAnchor.position {
                latestAnchor = cursor
            }
        }
        return pending.popFirst()
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        source.close()
        pending = []
        assembly = PacketAssembly()
    }

    static func readTrackComments(_ data: Data) throws -> Comments {
        guard data.count >= 16, data.prefix(8) == Data("OpusTags".utf8) else { throw OggOpusError.header }
        let vendorSize = Int(littleEndian(data, start: 8, count: 4))
        guard vendorSize <= data.count - 16 else { throw OggOpusError.header }
        var cursor = 12 + vendorSize
        let commentCount = Int(littleEndian(data, start: cursor, count: 4))
        cursor += 4
        guard commentCount <= (data.count - cursor) / 4 else { throw OggOpusError.header }
        var comments = Comments()
        for _ in 0..<commentCount {
            guard data.count - cursor >= 4 else { throw OggOpusError.header }
            let size = Int(littleEndian(data, start: cursor, count: 4))
            cursor += 4
            guard size <= data.count - cursor else { throw OggOpusError.header }
            let end = cursor + size
            defer { cursor = end }
            guard size <= 4_096,
                  let field = String(bytes: data[cursor..<end], encoding: .utf8),
                  let separator = field.firstIndex(of: "=") else { continue }
            let value = field[field.index(after: separator)...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            switch field[..<separator].uppercased() {
            case "TITLE" where comments.title == nil: comments.title = value
            case "LANGUAGE" where comments.language == nil: comments.language = value
            case "ARTIST" where comments.artist == nil: comments.artist = value
            case "ALBUM" where comments.album == nil: comments.album = value
            default: break
            }
        }
        return comments
    }

    // Ogg FLAC maps granule positions to PCM sample counts. Inspect only
    // the identification and terminal pages of a single logical stream.
    static func flacPlaybackEnd(at url: URL) throws -> (samples: Int64, rate: Int32)? {
        let source = try FileWindow(url: url)
        defer { source.close() }
        let length = source.length
        let first = try readPage(source, offset: 0, fileSize: length)
        let header: [UInt8] = [0x7f, 0x46, 0x4c, 0x41, 0x43, 1, 0]
        guard first.isBeginning, !first.isContinuation, first.sequence == 0,
              first.laces == Data([51]), first.body.starts(with: header),
              first.body[9..<13] == Data("fLaC".utf8),
              first.body[13] & 0x7f == 0,
              first.body[14..<17] == Data([0, 0, 34]) else { return nil }

        let streamInfo = first.body[27..<35].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        let rate = Int32(streamInfo >> 44)
        let declaredSamples = streamInfo & 0xF_FFFF_FFFF
        let tailOffset = length - min(length, UInt64(maximumPageSize))
        guard rate > 0, let last = try findPage(source, from: tailOffset, fileSize: length, matching: {
            $0.isEnd && $0.end == length && $0.serial == first.serial
        }), last.granule > 0, last.granule <= 0xF_FFFF_FFFF,
              declaredSamples == 0 || declaredSamples == last.granule else { return nil }
        return (Int64(last.granule), rate)
    }

    private static func packetFrames(_ packet: Data) throws -> UInt64 {
        guard let seconds = MatroskaDemuxer.opusPacketDuration(packet) else { throw OggOpusError.packet }
        return UInt64((seconds * sampleRate).rounded())
    }

    private static func findPage(
        _ source: FileWindow, from start: UInt64, fileSize: UInt64, before end: UInt64? = nil,
        matching: (Page) -> Bool
    ) throws -> Page? {
        let upper = end ?? fileSize
        guard upper > start else { return nil }
        let scanLength = Int(min(upper - start, UInt64(maximumPageSize * 2)))
        let bytes = try source.read(at: start, count: scanLength)
        var cursor = bytes.startIndex
        while let found = bytes.range(of: capturePattern, in: cursor..<bytes.endIndex) {
            let offset = start + UInt64(found.lowerBound)
            if let page = try? readPage(source, offset: offset, fileSize: fileSize), matching(page) {
                return page
            }
            cursor = found.upperBound
        }
        return nil
    }

    private static func readPage(_ source: FileWindow, offset: UInt64, fileSize: UInt64) throws -> Page {
        guard offset <= fileSize, fileSize - offset >= 27 else { throw OggOpusError.page }
        let header = try source.read(at: offset, count: 27)
        guard header.prefix(4) == capturePattern, header[4] == 0, header[5] & 0xF8 == 0 else {
            throw OggOpusError.page
        }
        let laceCount = Int(header[26])
        guard laceCount > 0, fileSize - offset >= UInt64(27 + laceCount) else { throw OggOpusError.page }
        let laces = try source.read(at: offset + 27, count: laceCount)
        let payloadSize = laces.reduce(0) { $0 + Int($1) }
        let pageSize = UInt64(27 + laceCount + payloadSize)
        guard pageSize <= fileSize - offset else { throw OggOpusError.page }
        let body = try source.read(at: offset + 27 + UInt64(laceCount), count: payloadSize)
        var crc: UInt32 = 0
        for (index, byte) in header.enumerated() {
            crc = updateCRC(crc, byte: (22...25).contains(index) ? 0 : byte)
        }
        for byte in laces { crc = updateCRC(crc, byte: byte) }
        for byte in body { crc = updateCRC(crc, byte: byte) }
        guard crc == littleEndian(header, start: 22, count: 4) else { throw OggOpusError.checksum }
        return Page(
            offset: offset, end: offset + pageSize, flags: header[5],
            granule: littleEndian(header, start: 6, count: 8),
            serial: UInt32(littleEndian(header, start: 14, count: 4)),
            sequence: UInt32(littleEndian(header, start: 18, count: 4)), laces: laces, body: body
        )
    }

    private static func littleEndian(_ bytes: Data, start: Int, count: Int) -> UInt64 {
        (0..<count).reduce(UInt64(0)) { $0 | UInt64(bytes[start + $1]) << (8 * $1) }
    }

    private static func updateCRC(_ crc: UInt32, byte: UInt8) -> UInt32 {
        (crc << 8) ^ crcTable[Int((crc >> 24) ^ UInt32(byte))]
    }
}

private enum OggOpusError: LocalizedError {
    case header, configuration, page, packet, stream, granule, checksum

    var errorDescription: String? {
        switch self {
        case .header: return "This Ogg file has an invalid or unsupported Opus header."
        case .configuration: return "This Ogg Opus file has an invalid or unsupported channel mapping."
        case .page, .packet, .granule, .checksum: return "This Ogg Opus stream is incomplete or damaged."
        case .stream: return "Frames requires one complete Ogg Opus stream. This file is incomplete or uses chained or multiplexed streams."
        }
    }
}
