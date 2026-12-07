import Foundation
import Darwin

@inline(__always)
nonisolated private func mkvClampedDiff(_ total: UInt64, _ offset: UInt64) -> UInt64 {
    let (result, overflow) = total.subtractingReportingOverflow(offset)
    return overflow ? 0 : result
}

@inline(__always)
nonisolated private func mkvCheckedAdd(_ a: UInt64, _ b: UInt64) -> UInt64? {
    let (result, overflow) = a.addingReportingOverflow(b)
    return overflow ? nil : result
}

@inline(__always)
nonisolated private func mkvSafeInt(_ value: UInt64) -> Int? {
    value <= UInt64(Int.max) ? Int(value) : nil
}

@inline(__always)
nonisolated private func mkvLength(_ value: UInt64, available: Int) -> Int? {
    guard available >= 0, value <= UInt64(available) else { return nil }
    return Int(value)
}

/// Pure Swift 6 zero-dependency streaming Matroska (.mkv) and WebM (.webm) demuxer.
nonisolated public final class MatroskaDemuxer: @unchecked Sendable, MediaDemuxer {
    public let fileURL: URL
    private var fileDescriptor: Int32 = -1
    public let fileSize: UInt64

    private(set) var segmentTitle: String?
    public private(set) var docType: String = ""
    public private(set) var duration: Double = 0.0
    public private(set) var timestampScale: UInt64 = 1_000_000 // Default 1ms in nanoseconds
    public var timestampScaleSeconds: Double {
        Double(timestampScale) / 1_000_000_000.0
    }
    public private(set) var tracks: [UInt64: DemuxedTrack] = [:]
    public private(set) var cuePoints: [CuePointEntry] = []

    public struct Chapter: Sendable {
        public let title: String?
        public let startTime: Double
    }

    public private(set) var chapters: [Chapter] = []

    public var videoTracks: [DemuxedTrack] {
        tracks.values
            .filter { $0.isVideo }
            .sorted { (t1, t2) -> Bool in
                let t1IsCover = t1.codecID.contains("JPEG") || t1.codecID.contains("PNG") || (t1.pixelWidth > 0 && t1.pixelWidth <= 320 && t1.pixelHeight <= 240)
                let t2IsCover = t2.codecID.contains("JPEG") || t2.codecID.contains("PNG") || (t2.pixelWidth > 0 && t2.pixelWidth <= 320 && t2.pixelHeight <= 240)
                if t1IsCover != t2IsCover {
                    return !t1IsCover
                }
                return (t1.pixelWidth * t1.pixelHeight) > (t2.pixelWidth * t2.pixelHeight)
            }
    }
    public var audioTracks: [DemuxedTrack] {
        tracks.values.filter { $0.isAudio }.sorted { $0.trackNumber < $1.trackNumber }
    }
    public var subtitleTracks: [DemuxedTrack] {
        tracks.values.filter { $0.isSubtitle }
    }

    public struct ClusterIndexEntry: Sendable, Comparable {
        public let timeSeconds: Double
        public let offset: UInt64
        
        public init(timeSeconds: Double, offset: UInt64) {
            self.timeSeconds = timeSeconds
            self.offset = offset
        }

        public static func < (lhs: ClusterIndexEntry, rhs: ClusterIndexEntry) -> Bool {
            lhs.timeSeconds < rhs.timeSeconds
        }
    }

    private var segmentDataOffset: UInt64 = 0
    private var segmentEndOffset: UInt64 = 0
    private var didReadChapters = false
    private var firstClusterOffset: UInt64? = nil
    private var currentClusterTimestamp: Int64 = 0
    private var currentOffset: UInt64 = 0
    private var activeClusterOffset: UInt64 = 0
    private static let maximumReadSize = 64 * 1024 * 1024
    private let readBufferCapacity: Int = 1024 * 1024 // 1 MB chunk buffer
    private var buffer = Data()
    private var bufferFileOffset: UInt64 = 0
    private let ioLock = NSLock()
    private var cachedClusters: [ClusterIndexEntry] = []
    private var backgroundIndexTask: Task<Void, Never>?
    private let clusterLock = NSLock()

    public static let burstChunkSize: Int = 16 * 1024 * 1024 // 16MB burst chunk (16MB - 32MB)
    public private(set) var burstPrefetchCount: Int = 0
    private var lastBurstPrefetchOffset: UInt64 = UInt64.max
    public private(set) var mappedRegion: MappedFileRegion?

    /// Advises kernel to burst-read 16MB-32MB chunks via MADV_WILLNEED into physical page cache
    /// so the NVMe PCIe storage controller can quickly return to ASPM L1.2 low-power sleep.
    @discardableResult
    public func adviseBurstPrefetch(offset: UInt64, length: Int = MatroskaDemuxer.burstChunkSize) -> Bool {
        guard let region = mappedRegion else { return false }
        let success = region.adviseBurst(offset: offset, length: length)
        if success {
            burstPrefetchCount += 1
            lastBurstPrefetchOffset = offset
        }
        return success
    }

    public func recordCluster(timeSeconds: Double, offset: UInt64) {
        clusterLock.lock()
        defer { clusterLock.unlock() }
        if let idx = cachedClusters.firstIndex(where: { $0.offset == offset }) {
            if cachedClusters[idx].timeSeconds <= 0 && timeSeconds > 0 {
                cachedClusters[idx] = ClusterIndexEntry(timeSeconds: timeSeconds, offset: offset)
                cachedClusters.sort()
            }
            return
        }
        cachedClusters.append(ClusterIndexEntry(timeSeconds: timeSeconds, offset: offset))
        cachedClusters.sort()
    }

    public var cachedClusterCount: Int {
        clusterLock.lock()
        defer { clusterLock.unlock() }
        return cachedClusters.count
    }

    public func findClosestCachedCluster(targetSeconds: Double) -> ClusterIndexEntry? {
        clusterLock.lock()
        defer { clusterLock.unlock() }
        guard !cachedClusters.isEmpty else { return nil }
        var low = 0
        var high = cachedClusters.count - 1
        var best: ClusterIndexEntry? = nil
        while low <= high {
            let mid = (low + high) / 2
            if cachedClusters[mid].timeSeconds <= targetSeconds {
                best = cachedClusters[mid]
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return best
    }

    public func highestCachedClusterTime() -> Double {
        clusterLock.lock()
        defer { clusterLock.unlock() }
        return cachedClusters.last?.timeSeconds ?? 0.0
    }

    public func readClusterTimestamp(at payloadOffset: UInt64) -> Double? {
        guard fileDescriptor >= 0 else { return nil }
        var clusterHead = Data(count: 64)
        let chRead = clusterHead.withUnsafeMutableBytes { ptr -> Int in
            guard let base = ptr.baseAddress else { return 0 }
            return pread(fileDescriptor, base, 64, off_t(payloadOffset))
        }
        guard chRead >= 4 else { return nil }
        let scale = self.timestampScaleSeconds
        return clusterHead.withUnsafeBytes { raw in
            var innerOff = 0
            while innerOff < chRead {
                guard let childId = EBMLVint.parseElementID(from: raw, offset: innerOff),
                      let childSz = EBMLVint.parseDataSize(from: raw, offset: innerOff + childId.length) else { break }
                let childPayloadOff = innerOff + childId.length + childSz.length
                if EBMLID(rawValue: childId.value) == .timestamp {
                    if let childLen = mkvSafeInt(childSz.value),
                       childLen <= chRead - childPayloadOff,
                       let tsInt = EBMLVint.parseUInt(from: raw, offset: childPayloadOff, length: childLen) {
                        return Double(tsInt) * scale
                    }
                    break
                }
                innerOff = childPayloadOff + (mkvSafeInt(childSz.value) ?? 1)
            }
            return nil
        }
    }

    private func startIndexingUnindexedClusters() {
        guard cuePoints.isEmpty, backgroundIndexTask == nil, fileSize > 0 else { return }
        let fd = self.fileDescriptor
        let segOffset = self.firstClusterOffset ?? self.segmentDataOffset
        let size = self.fileSize
        let scale = self.timestampScaleSeconds

        backgroundIndexTask = Task.detached(priority: .utility) { [weak self] in
            var offset = segOffset

            while offset < size && !Task.isCancelled {
                var headerBuffer = Data(count: 16)
                let bytesRead = headerBuffer.withUnsafeMutableBytes { ptr -> Int in
                    guard let base = ptr.baseAddress else { return 0 }
                    return pread(fd, base, 16, off_t(offset))
                }
                guard bytesRead >= 4 else { break }

                let (elemID, totalHeaderLen, payloadSize): (EBMLID, Int, UInt64) = headerBuffer.withUnsafeBytes { rawPtr in
                    guard let idVint = EBMLVint.parseElementID(from: rawPtr, offset: 0),
                          let sizeVint = EBMLVint.parseDataSize(from: rawPtr, offset: idVint.length) else {
                        return (.void, 0, 0)
                    }
                    let id = EBMLID(rawValue: idVint.value) ?? .void
                    return (id, idVint.length + sizeVint.length, sizeVint.value)
                }

                if totalHeaderLen == 0 {
                    offset += 1
                    continue
                }

                if elemID == .cluster {
                    let clusterStart = offset
                    let payloadOffset = mkvCheckedAdd(offset, UInt64(totalHeaderLen)) ?? size
                    var clusterHead = Data(count: 64)
                    let chRead = clusterHead.withUnsafeMutableBytes { ptr -> Int in
                        guard let base = ptr.baseAddress else { return 0 }
                        return pread(fd, base, 64, off_t(payloadOffset))
                    }
                    var clusterTimeSecs: Double = 0.0
                    if chRead >= 4 {
                        clusterHead.withUnsafeBytes { raw in
                            var innerOff = 0
                            while innerOff < chRead {
                                guard let childId = EBMLVint.parseElementID(from: raw, offset: innerOff),
                                      let childSz = EBMLVint.parseDataSize(from: raw, offset: innerOff + childId.length) else { break }
                                let childPayloadOff = innerOff + childId.length + childSz.length
                                if EBMLID(rawValue: childId.value) == .timestamp {
                                    if let childLen = mkvSafeInt(childSz.value),
                                       childLen <= chRead - childPayloadOff,
                                       let tsInt = EBMLVint.parseUInt(from: raw, offset: childPayloadOff, length: childLen) {
                                        clusterTimeSecs = Double(tsInt) * scale
                                    }
                                    break
                                }
                                innerOff = childPayloadOff + (mkvSafeInt(childSz.value) ?? 1)
                            }
                        }
                    }
                    self?.recordCluster(timeSeconds: clusterTimeSecs, offset: clusterStart)
                    
                    if payloadSize > 0,
                       let next = mkvCheckedAdd(payloadOffset, payloadSize),
                       next < size {
                        offset = next
                    } else {
                        offset = mkvCheckedAdd(payloadOffset, 1) ?? size
                    }
                } else if payloadSize > 0,
                  let headerEnd = mkvCheckedAdd(offset, UInt64(totalHeaderLen)),
                  let next = mkvCheckedAdd(headerEnd, payloadSize),
                  next <= size {
                    // Safely jump over standard top-level master elements (Info, Tracks, Tags, Void, etc.)
                    offset = next
                } else {
                    offset += 1
                }
                
                await Task.yield()
            }
        }
    }

    public init(url: URL) throws {
        self.fileURL = url
        let fd = url.withUnsafeFileSystemRepresentation { pathPtr -> Int32 in
            guard let pathPtr = pathPtr else { return -1 }
            return open(pathPtr, O_RDONLY)
        }
        guard fd >= 0 else {
            throw DemuxerError.invalidEBMLHeader
        }
        self.fileDescriptor = fd
        var st = stat()
        if fstat(fd, &st) == 0 {
            self.fileSize = UInt64(st.st_size)
        } else {
            let attr = try? FileManager.default.attributesOfItem(atPath: url.path)
            self.fileSize = (attr?[.size] as? UInt64) ?? 0
        }

        if self.fileSize > 0 {
            self.mappedRegion = MappedFileRegion(fd: fd, size: self.fileSize)
        }

        do {
            try parseMetadata()
        } catch {
            self.mappedRegion = nil
            Darwin.close(fd)
            self.fileDescriptor = -1
            throw error
        }
    }

    public func close() {
        backgroundIndexTask?.cancel()
        backgroundIndexTask = nil
        ioLock.lock()
        defer { ioLock.unlock() }
        self.mappedRegion = nil
        if fileDescriptor >= 0 {
            Darwin.close(fileDescriptor)
            fileDescriptor = -1
        }
        buffer = Data()
        bufferFileOffset = 0
    }

    deinit {
        close()
    }

    // MARK: - Metadata Ingestion
    private func parseMetadata() throws {
        guard let ebmlElement = readElement(at: 0), ebmlElement.id == .ebml else {
            throw DemuxerError.invalidEBMLHeader
        }

        // Parse EBML Header
        let ebmlPayload = try readBytes(offset: ebmlElement.payloadOffset, length: Int(ebmlElement.payloadSize))
        parseEBMLHeader(data: ebmlPayload)

        // Find Segment Element
        let searchOffset = ebmlElement.payloadOffset + ebmlElement.payloadSize
        guard let segmentElement = readElement(at: searchOffset), segmentElement.id == .segment else {
            throw DemuxerError.segmentNotFound
        }

        self.segmentDataOffset = segmentElement.payloadOffset
        self.segmentEndOffset = segmentDataOffset + min(segmentElement.payloadSize, fileSize - segmentDataOffset)
        self.currentOffset = segmentDataOffset

        // Scan primary master elements under Segment (SeekHead, Info, Tracks, Cues, Chapters)
        var offset = segmentDataOffset
        self.firstClusterOffset = nil
        let scanLimit = min(segmentEndOffset, mkvCheckedAdd(segmentDataOffset, 50 * 1024 * 1024) ?? segmentEndOffset) // Read first 50MB for headers

        while offset < scanLimit {
            guard let elem = readElement(at: offset) else { break }

            switch elem.id {
            case .seekHead:
                if let payload = try? readBytes(offset: elem.payloadOffset, length: Int(elem.payloadSize)) {
                    parseSeekHead(data: payload)
                }
            case .info:
                if let payload = try? readBytes(offset: elem.payloadOffset, length: Int(elem.payloadSize)) {
                    parseInfo(data: payload)
                }
            case .tracks:
                if let payload = try? readBytes(offset: elem.payloadOffset, length: Int(elem.payloadSize)) {
                    parseTracks(data: payload)
                }
            case .cues:
                if let payload = try? readBytes(offset: elem.payloadOffset, length: Int(elem.payloadSize)) {
                    parseCues(data: payload)
                }
            case .chapters:
                loadChapters(from: elem)
            case .cluster:
                if firstClusterOffset == nil {
                    firstClusterOffset = offset
                }
                // Once we find tracks, info, and first cluster, we can stop sequential header scanning
                if !tracks.isEmpty && duration > 0 {
                    offset = scanLimit // Break out of top-level scan
                    continue
                }
            default:
                break
            }

            offset = elem.payloadOffset + elem.payloadSize
        }

        // If cues haven't been discovered yet, scan file tail (where muxers place Cues)
        if cuePoints.isEmpty {
            scanForCuesAtTail()
        }

        // Sort cue points for O(log N) binary search seeks
        cuePoints.sort()

        // Set playback start to first cluster
        if firstClusterOffset == nil {
            firstClusterOffset = resyncToCluster(from: segmentDataOffset)
        }
        self.currentOffset = firstClusterOffset ?? segmentDataOffset
        if let firstClust = firstClusterOffset {
            recordCluster(timeSeconds: 0.0, offset: firstClust)
        }
        if cuePoints.isEmpty {
            startIndexingUnindexedClusters()
        }
    }

    // MARK: - Element Reading Helper
    private struct ElementHeader {
        let id: EBMLID
        let rawID: UInt64
        let payloadOffset: UInt64
        let payloadSize: UInt64
        let totalHeaderSize: Int
    }

    private func readElement(at offset: UInt64) -> ElementHeader? {
        guard offset < fileSize else { return nil }
        guard let headerData = try? readBytes(offset: offset, length: Int(min(16, fileSize - offset))), !headerData.isEmpty else { return nil }

        return headerData.withUnsafeBytes { rawPtr -> ElementHeader? in
            guard let idVint = EBMLVint.parseElementID(from: rawPtr, offset: 0) else { return nil }
            guard let sizeVint = EBMLVint.parseDataSize(from: rawPtr, offset: idVint.length) else { return nil }

            let totalHeaderLen = idVint.length + sizeVint.length
            let payloadOffset = offset + UInt64(totalHeaderLen)
            let remaining = fileSize - payloadOffset
            let payloadSize = sizeVint.isUnknownSize ? remaining : sizeVint.value
            guard payloadSize <= remaining else { return nil }
            let ebmlID = EBMLID(rawValue: idVint.value) ?? .void

            return ElementHeader(
                id: ebmlID,
                rawID: idVint.value,
                payloadOffset: payloadOffset,
                payloadSize: payloadSize,
                totalHeaderSize: totalHeaderLen
            )
        }
    }

    // MARK: - Header & Info Parsers
    private func parseEBMLHeader(data: Data) {
        data.withUnsafeBytes { raw in
            var cursor = 0
            while cursor < raw.count {
                guard let idVint = EBMLVint.parseElementID(from: raw, offset: cursor) else { break }
                cursor += idVint.length
                guard let sizeVint = EBMLVint.parseDataSize(from: raw, offset: cursor) else { break }
                cursor += sizeVint.length
                guard let elemLen = mkvLength(sizeVint.value, available: raw.count - cursor) else { break }

                if idVint.value == EBMLID.docType.rawValue {
                    self.docType = EBMLVint.parseString(from: raw, offset: cursor, length: elemLen) ?? ""
                }
                cursor += elemLen
            }
        }
    }

    private func parseInfo(data: Data) {
        data.withUnsafeBytes { raw in
            var cursor = 0
            while cursor < raw.count {
                guard let idVint = EBMLVint.parseElementID(from: raw, offset: cursor) else { break }
                cursor += idVint.length
                guard let sizeVint = EBMLVint.parseDataSize(from: raw, offset: cursor) else { break }
                cursor += sizeVint.length
                guard let elemLen = mkvLength(sizeVint.value, available: raw.count - cursor) else { break }

                switch idVint.value {
                case EBMLID.timestampScale.rawValue:
                    self.timestampScale = EBMLVint.parseUInt(from: raw, offset: cursor, length: elemLen) ?? 1_000_000
                case EBMLID.duration.rawValue:
                    if let d = EBMLVint.parseFloat(from: raw, offset: cursor, length: elemLen) {
                        // Duration in EBML is in timestampScale units
                        self.duration = (d * Double(timestampScale)) / 1_000_000_000.0
                    }
                case EBMLID.title.rawValue where segmentTitle == nil && elemLen <= 4096:
                    if let value = String(bytes: raw[cursor..<(cursor + elemLen)], encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                        segmentTitle = value
                    }
                default:
                    break
                }
                cursor += elemLen
            }
        }
    }

    private func parseSeekHead(data: Data) {
        data.withUnsafeBytes { raw in
            var cursor = 0
            while cursor < raw.count {
                guard let idVint = EBMLVint.parseElementID(from: raw, offset: cursor) else { break }
                cursor += idVint.length
                guard let sizeVint = EBMLVint.parseDataSize(from: raw, offset: cursor) else { break }
                cursor += sizeVint.length
                guard let elemLen = mkvLength(sizeVint.value, available: raw.count - cursor) else { break }

                if idVint.value == EBMLID.seek.rawValue {
                    parseSingleSeek(raw: raw, offset: cursor, length: elemLen)
                }
                cursor += elemLen
            }
        }
    }

    private func parseSingleSeek(raw: UnsafeRawBufferPointer, offset: Int, length: Int) {
        var cursor = offset
        let limit = offset + length
        var seekID: UInt64 = 0
        var seekPos: UInt64 = 0

        while cursor < limit {
            guard let idVint = EBMLVint.parseElementID(from: raw, offset: cursor) else { break }
            cursor += idVint.length
            guard let sizeVint = EBMLVint.parseDataSize(from: raw, offset: cursor) else { break }
            cursor += sizeVint.length
            guard let elemLen = mkvLength(sizeVint.value, available: raw.count - cursor) else { break }

            if idVint.value == EBMLID.seekID.rawValue {
                seekID = EBMLVint.parseUInt(from: raw, offset: cursor, length: elemLen) ?? 0
            } else if idVint.value == EBMLID.seekPosition.rawValue {
                seekPos = EBMLVint.parseUInt(from: raw, offset: cursor, length: elemLen) ?? 0
            }
            cursor += elemLen
        }

        // 1. Secondary SeekHead (e.g. pointing to Cues at the end of the file)
        if seekID == EBMLID.seekHead.rawValue {
            let shOffset = segmentDataOffset + seekPos
            if let elem = readElement(at: shOffset), elem.id == .seekHead {
                if let payload = try? readBytes(offset: elem.payloadOffset, length: Int(elem.payloadSize)) {
                    parseSeekHead(data: payload)
                }
            } else if let elem = readElement(at: seekPos), elem.id == .seekHead {
                if let payload = try? readBytes(offset: elem.payloadOffset, length: Int(elem.payloadSize)) {
                    parseSeekHead(data: payload)
                }
            }
        }

        if seekID == EBMLID.chapters.rawValue, !didReadChapters,
           let offset = mkvCheckedAdd(segmentDataOffset, seekPos),
           offset < segmentEndOffset,
           let elem = readElement(at: offset), elem.id == .chapters {
            loadChapters(from: elem)
        }

        // 2. If Seek points to Cues, parse them on demand
        if seekID == EBMLID.cues.rawValue && cuePoints.isEmpty {
            let cuesAbsoluteOffset = segmentDataOffset + seekPos
            if let elem = readElement(at: cuesAbsoluteOffset), elem.id == .cues {
                if let payload = try? readBytes(offset: elem.payloadOffset, length: Int(elem.payloadSize)) {
                    parseCues(data: payload)
                }
            } else if let elem = readElement(at: seekPos), elem.id == .cues {
                if let payload = try? readBytes(offset: elem.payloadOffset, length: Int(elem.payloadSize)) {
                    parseCues(data: payload)
                }
            }
        }
    }

    // MARK: - Chapters Parser

    private func loadChapters(from element: ElementHeader) {
        // Keep file-open work bounded even when metadata advertises an oversized payload.
        guard !didReadChapters,
              element.payloadOffset <= segmentEndOffset,
              element.payloadSize <= segmentEndOffset - element.payloadOffset,
              element.payloadSize <= 1024 * 1024,
              let data = try? readBytes(offset: element.payloadOffset, length: Int(element.payloadSize)) else {
            return
        }

        didReadChapters = true
        chapters = data.withUnsafeBytes { raw in
            let preferredLanguages = Locale.preferredLanguages.map { Locale.Language(identifier: $0) }
            var selected: [Chapter]?
            for (id, entry) in Self.chapterElements(in: raw, range: 0..<raw.count) where id == .editionEntry {
                let fields = Self.chapterElements(in: raw, range: entry)
                func flag(_ flagID: EBMLID) -> Bool {
                    guard let range = fields.first(where: { $0.id == flagID })?.range else { return false }
                    return EBMLVint.parseUInt(from: raw, offset: range.lowerBound, length: range.count) == 1
                }
                // A normal seek uses the segment's time axis. Ordered editions have their own timeline.
                guard !flag(.editionFlagOrdered), !flag(.editionFlagHidden) else { continue }
                let isDefault = flag(.editionFlagDefault)
                guard selected == nil || isDefault else { continue }
                var edition: [Chapter] = []
                for (id, atom) in fields where id == .chapterAtom {
                    Self.appendChapterAtom(in: raw, range: atom, depth: 0,
                                           preferredLanguages: preferredLanguages, chapters: &edition)
                }
                selected = edition
                if isDefault { break }
            }
            return (selected ?? []).sorted { $0.startTime < $1.startTime }
        }
    }

    private static func appendChapterAtom(in raw: UnsafeRawBufferPointer, range: Range<Int>, depth: Int,
                                          preferredLanguages: [Locale.Language], chapters: inout [Chapter]) {
        guard depth < 16, chapters.count < 4096 else { return }
        let fields = chapterElements(in: raw, range: range)
        var start: UInt64?
        var isHidden = false
        var isEnabled = true
        var title: String?
        var titleRank = Int.max

        for (id, payload) in fields {
            switch id {
            case .chapterTimeStart:
                start = EBMLVint.parseUInt(from: raw, offset: payload.lowerBound, length: payload.count)
            case .chapterFlagHidden:
                isHidden = EBMLVint.parseUInt(from: raw, offset: payload.lowerBound, length: payload.count) == 1
            case .chapterFlagEnabled:
                isEnabled = EBMLVint.parseUInt(from: raw, offset: payload.lowerBound, length: payload.count) != 0
            case .chapterSegmentUUID:
                return
            case .chapterDisplay:
                var displayTitle: String?
                var legacyLanguages: [Locale.Language] = []
                var languages: [Locale.Language] = []
                for (displayID, value) in chapterElements(in: raw, range: payload) {
                    switch displayID {
                    case .chapString:
                        if value.count <= 4096 {
                            displayTitle = EBMLVint.parseString(from: raw, offset: value.lowerBound, length: value.count)
                        }
                    case .chapLanguage, .chapLanguageBCP47:
                        guard value.count <= 128,
                              let code = EBMLVint.parseString(from: raw, offset: value.lowerBound, length: value.count) else { continue }
                        let language = Locale.Language(identifier: code)
                        if displayID == .chapLanguageBCP47 {
                            languages.append(language)
                        } else {
                            legacyLanguages.append(language)
                        }
                    default:
                        break
                    }
                }
                guard let displayTitle, !displayTitle.isEmpty else { continue }
                if languages.isEmpty {
                    languages = legacyLanguages.isEmpty ? [Locale.Language(identifier: "en")] : legacyLanguages
                }
                let rank = preferredLanguages.firstIndex { preferred in
                    languages.contains { $0.languageCode == preferred.languageCode }
                } ?? preferredLanguages.count
                if rank < titleRank {
                    title = displayTitle
                    titleRank = rank
                }
            default:
                break
            }
        }

        guard isEnabled else { return }
        if !isHidden, let start {
            // ChapterTimeStart uses nanoseconds directly, independent of Segment TimestampScale.
            chapters.append(Chapter(title: title, startTime: Double(start) / 1_000_000_000))
        }
        for (id, child) in fields where id == .chapterAtom {
            appendChapterAtom(in: raw, range: child, depth: depth + 1,
                              preferredLanguages: preferredLanguages, chapters: &chapters)
        }
    }

    private static func chapterElements(in raw: UnsafeRawBufferPointer, range: Range<Int>) -> [(id: EBMLID, range: Range<Int>)] {
        var cursor = range.lowerBound
        var elements: [(EBMLID, Range<Int>)] = []
        while cursor < range.upperBound {
            guard let id = EBMLVint.parseElementID(from: raw, offset: cursor),
                  id.length < range.upperBound - cursor else { break }
            cursor += id.length
            guard let size = EBMLVint.parseDataSize(from: raw, offset: cursor),
                  !size.isUnknownSize, size.length <= range.upperBound - cursor else { break }
            cursor += size.length
            guard let length = mkvLength(size.value, available: range.upperBound - cursor) else { break }
            if let identifier = EBMLID(rawValue: id.value) {
                elements.append((identifier, cursor..<(cursor + length)))
            }
            cursor += length
        }
        return elements
    }

    // MARK: - Tracks Parser
    private func parseTracks(data: Data) {
        data.withUnsafeBytes { raw in
            var cursor = 0
            while cursor < raw.count {
                guard let idVint = EBMLVint.parseElementID(from: raw, offset: cursor) else { break }
                cursor += idVint.length
                guard let sizeVint = EBMLVint.parseDataSize(from: raw, offset: cursor) else { break }
                cursor += sizeVint.length
                guard let elemLen = mkvLength(sizeVint.value, available: raw.count - cursor) else { break }

                if idVint.value == EBMLID.trackEntry.rawValue {
                    if let track = parseTrackEntry(raw: raw, offset: cursor, length: elemLen) {
                        self.tracks[track.trackNumber] = track
                    }
                }
                cursor += elemLen
            }
        }
    }

    private func parseTrackEntry(raw: UnsafeRawBufferPointer, offset: Int, length: Int) -> DemuxedTrack? {
        var cursor = offset
        let limit = offset + length

        var trackNumber: UInt64 = 0
        var trackUID: UInt64 = 0
        var trackType: DemuxedTrackType = .unknown
        var codecID: String = ""
        var codecPrivate: Data? = nil
        var defaultDurationNs: UInt64? = nil
        var codecDelayNs: UInt64 = 0
        var seekPreRollNs: UInt64 = 0
        var name: String? = nil
        var language: String? = nil
        var isDefault: Bool = true
        var isForced: Bool = false

        var pixelWidth = 0
        var pixelHeight = 0
        var displayWidth = 0
        var displayHeight = 0
        var bitsPerChannel = 8
        var colorPrimaries: UInt64? = nil
        var transferCharacteristics: UInt64? = nil
        var matrixCoefficients: UInt64? = nil

        var sampleRate: Double = 0.0
        var channels: Int = 0
        var bitDepth: Int = 16

        while cursor < limit {
            guard let idVint = EBMLVint.parseElementID(from: raw, offset: cursor) else { break }
            cursor += idVint.length
            guard let sizeVint = EBMLVint.parseDataSize(from: raw, offset: cursor) else { break }
            cursor += sizeVint.length
            guard let elemLen = mkvLength(sizeVint.value, available: raw.count - cursor) else { break }

            switch idVint.value {
            case EBMLID.trackNumber.rawValue:
                trackNumber = EBMLVint.parseUInt(from: raw, offset: cursor, length: elemLen) ?? 0
            case EBMLID.trackUID.rawValue:
                trackUID = EBMLVint.parseUInt(from: raw, offset: cursor, length: elemLen) ?? 0
            case EBMLID.trackType.rawValue:
                let rawType = EBMLVint.parseUInt(from: raw, offset: cursor, length: elemLen) ?? 0
                trackType = DemuxedTrackType(rawValue: rawType) ?? .unknown
            case EBMLID.codecID.rawValue:
                codecID = EBMLVint.parseString(from: raw, offset: cursor, length: elemLen) ?? ""
            case EBMLID.codecPrivate.rawValue:
                codecPrivate = Data(bytes: raw.baseAddress!.advanced(by: cursor), count: elemLen)
            case EBMLID.defaultDuration.rawValue:
                defaultDurationNs = EBMLVint.parseUInt(from: raw, offset: cursor, length: elemLen)
            case EBMLID.codecDelay.rawValue:
                codecDelayNs = EBMLVint.parseUInt(from: raw, offset: cursor, length: elemLen) ?? 0
            case EBMLID.seekPreRoll.rawValue:
                seekPreRollNs = EBMLVint.parseUInt(from: raw, offset: cursor, length: elemLen) ?? 0
            case EBMLID.name.rawValue:
                name = EBMLVint.parseString(from: raw, offset: cursor, length: elemLen)
            case EBMLID.language.rawValue:
                let lang = EBMLVint.parseString(from: raw, offset: cursor, length: elemLen)
                if language == nil || language == "und" {
                    language = lang
                }
            case EBMLID.languageBCP47.rawValue:
                let bcp47 = EBMLVint.parseString(from: raw, offset: cursor, length: elemLen)
                if let bcp47, !bcp47.isEmpty {
                    language = bcp47
                }
            case EBMLID.flagDefault.rawValue:
                let flag = EBMLVint.parseUInt(from: raw, offset: cursor, length: elemLen) ?? 1
                isDefault = (flag != 0)
            case EBMLID.flagForced.rawValue:
                let flag = EBMLVint.parseUInt(from: raw, offset: cursor, length: elemLen) ?? 0
                isForced = (flag != 0)

            // Video sub-element
            case EBMLID.video.rawValue:
                parseVideoDetails(raw: raw, offset: cursor, length: elemLen,
                                  width: &pixelWidth, height: &pixelHeight,
                                  dispWidth: &displayWidth, dispHeight: &displayHeight,
                                  bpc: &bitsPerChannel, primaries: &colorPrimaries,
                                  transfer: &transferCharacteristics, matrix: &matrixCoefficients)

            // Audio sub-element
            case EBMLID.audio.rawValue:
                parseAudioDetails(raw: raw, offset: cursor, length: elemLen,
                                  rate: &sampleRate, ch: &channels, depth: &bitDepth)

            default:
                break
            }
            cursor += elemLen
        }

        guard trackNumber > 0, !codecID.isEmpty else { return nil }

        return DemuxedTrack(
            trackNumber: trackNumber,
            trackUID: trackUID,
            type: trackType,
            codecID: codecID,
            codecPrivate: codecPrivate,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            displayWidth: displayWidth,
            displayHeight: displayHeight,
            defaultDurationNs: defaultDurationNs,
            bitsPerChannel: bitsPerChannel,
            colorPrimaries: colorPrimaries,
            transferCharacteristics: transferCharacteristics,
            matrixCoefficients: matrixCoefficients,
            sampleRate: sampleRate,
            channels: channels,
            bitDepth: bitDepth,
            codecDelayNs: codecDelayNs,
            seekPreRollNs: seekPreRollNs,
            name: name,
            language: language,
            isDefault: isDefault,
            isForced: isForced
        )
    }

    private func parseVideoDetails(raw: UnsafeRawBufferPointer, offset: Int, length: Int,
                                   width: inout Int, height: inout Int,
                                   dispWidth: inout Int, dispHeight: inout Int,
                                   bpc: inout Int,
                                   primaries: inout UInt64?,
                                   transfer: inout UInt64?,
                                   matrix: inout UInt64?) {
        var cursor = offset
        let limit = offset + length
        while cursor < limit {
            guard let idVint = EBMLVint.parseElementID(from: raw, offset: cursor) else { break }
            cursor += idVint.length
            guard let sizeVint = EBMLVint.parseDataSize(from: raw, offset: cursor) else { break }
            cursor += sizeVint.length
            guard let elemLen = mkvLength(sizeVint.value, available: raw.count - cursor) else { break }

            switch idVint.value {
            case EBMLID.pixelWidth.rawValue:
                width = Int(EBMLVint.parseUInt(from: raw, offset: cursor, length: elemLen) ?? 0)
            case EBMLID.pixelHeight.rawValue:
                height = Int(EBMLVint.parseUInt(from: raw, offset: cursor, length: elemLen) ?? 0)
            case EBMLID.displayWidth.rawValue:
                dispWidth = Int(EBMLVint.parseUInt(from: raw, offset: cursor, length: elemLen) ?? 0)
            case EBMLID.displayHeight.rawValue:
                dispHeight = Int(EBMLVint.parseUInt(from: raw, offset: cursor, length: elemLen) ?? 0)
            case EBMLID.bitsPerChannel.rawValue:
                bpc = Int(EBMLVint.parseUInt(from: raw, offset: cursor, length: elemLen) ?? 8)
            case EBMLID.colour.rawValue:
                // Parse nested Colour element
                parseColourElement(raw: raw, offset: cursor, length: elemLen, primaries: &primaries, transfer: &transfer, matrix: &matrix)
            default:
                break
            }
            cursor += elemLen
        }
    }

    private func parseColourElement(raw: UnsafeRawBufferPointer, offset: Int, length: Int,
                                    primaries: inout UInt64?, transfer: inout UInt64?, matrix: inout UInt64?) {
        var cursor = offset
        let limit = offset + length
        while cursor < limit {
            guard let idVint = EBMLVint.parseElementID(from: raw, offset: cursor) else { break }
            cursor += idVint.length
            guard let sizeVint = EBMLVint.parseDataSize(from: raw, offset: cursor) else { break }
            cursor += sizeVint.length
            guard let elemLen = mkvLength(sizeVint.value, available: raw.count - cursor) else { break }

            switch idVint.value {
            case EBMLID.primaries.rawValue:
                primaries = EBMLVint.parseUInt(from: raw, offset: cursor, length: elemLen)
            case EBMLID.transferCharacteristics.rawValue:
                transfer = EBMLVint.parseUInt(from: raw, offset: cursor, length: elemLen)
            case EBMLID.matrixCoefficients.rawValue:
                matrix = EBMLVint.parseUInt(from: raw, offset: cursor, length: elemLen)
            default:
                break
            }
            cursor += elemLen
        }
    }

    private func parseAudioDetails(raw: UnsafeRawBufferPointer, offset: Int, length: Int,
                                   rate: inout Double, ch: inout Int, depth: inout Int) {
        var cursor = offset
        let limit = offset + length
        while cursor < limit {
            guard let idVint = EBMLVint.parseElementID(from: raw, offset: cursor) else { break }
            cursor += idVint.length
            guard let sizeVint = EBMLVint.parseDataSize(from: raw, offset: cursor) else { break }
            cursor += sizeVint.length
            guard let elemLen = mkvLength(sizeVint.value, available: raw.count - cursor) else { break }

            switch idVint.value {
            case EBMLID.samplingFrequency.rawValue, EBMLID.outputSamplingFrequency.rawValue:
                rate = EBMLVint.parseFloat(from: raw, offset: cursor, length: elemLen) ?? 0.0
            case EBMLID.channels.rawValue:
                ch = Int(EBMLVint.parseUInt(from: raw, offset: cursor, length: elemLen) ?? 2)
            case EBMLID.bitDepth.rawValue:
                depth = Int(EBMLVint.parseUInt(from: raw, offset: cursor, length: elemLen) ?? 16)
            default:
                break
            }
            cursor += elemLen
        }
    }

    // MARK: - Cues Parser
    private func parseCues(data: Data) {
        data.withUnsafeBytes { raw in
            var cursor = 0
            while cursor < raw.count {
                guard let idVint = EBMLVint.parseElementID(from: raw, offset: cursor) else { break }
                cursor += idVint.length
                guard let sizeVint = EBMLVint.parseDataSize(from: raw, offset: cursor) else { break }
                cursor += sizeVint.length
                guard let elemLen = mkvLength(sizeVint.value, available: raw.count - cursor) else { break }

                if idVint.value == EBMLID.cuePoint.rawValue {
                    let entries = parseCuePoints(raw: raw, offset: cursor, length: elemLen)
                    self.cuePoints.append(contentsOf: entries)
                }
                cursor += elemLen
            }
        }
    }

    private func parseCuePoints(raw: UnsafeRawBufferPointer, offset: Int, length: Int) -> [CuePointEntry] {
        var cursor = offset
        let limit = min(raw.count, offset + length)
        var cueTime: UInt64 = 0
        var entries: [CuePointEntry] = []

        while cursor < limit {
            guard let idVint = EBMLVint.parseElementID(from: raw, offset: cursor) else { break }
            cursor += idVint.length
            guard let sizeVint = EBMLVint.parseDataSize(from: raw, offset: cursor) else { break }
            cursor += sizeVint.length
            guard let elemLen = mkvLength(sizeVint.value, available: raw.count - cursor) else { break }

            if idVint.value == EBMLID.cueTime.rawValue {
                cueTime = EBMLVint.parseUInt(from: raw, offset: cursor, length: elemLen) ?? 0
            } else if idVint.value == EBMLID.cueTrackPositions.rawValue {
                // Parse nested CueTrackPositions
                var subCursor = cursor
                let subLimit = min(raw.count, cursor + elemLen)
                var trackNum: UInt64 = 1
                var clusterPos: UInt64 = 0

                while subCursor < subLimit {
                    guard let subId = EBMLVint.parseElementID(from: raw, offset: subCursor) else { break }
                    subCursor += subId.length
                    guard let subSize = EBMLVint.parseDataSize(from: raw, offset: subCursor) else { break }
                    subCursor += subSize.length
                    let subLen = Int(subSize.value)

                    if subId.value == EBMLID.cueTrack.rawValue {
                        trackNum = EBMLVint.parseUInt(from: raw, offset: subCursor, length: subLen) ?? 1
                    } else if subId.value == EBMLID.cueClusterPosition.rawValue {
                        clusterPos = EBMLVint.parseUInt(from: raw, offset: subCursor, length: subLen) ?? 0
                    }
                    subCursor += subLen
                }

                if clusterPos > 0 {
                    let timeInSeconds = (Double(cueTime) * Double(timestampScale)) / 1_000_000_000.0
                    entries.append(CuePointEntry(timeSeconds: timeInSeconds, clusterPosition: clusterPos, trackNumber: trackNum))
                }
            }
            cursor += elemLen
        }

        return entries
    }

    /// Scans the tail of the file for the Cues element (standard in MKV files muxed on the fly).
    private func scanForCuesAtTail() {
        guard cuePoints.isEmpty, fileSize > segmentDataOffset else { return }
        let tailSpan: UInt64 = min(mkvClampedDiff(fileSize, segmentDataOffset), 48 * 1024 * 1024)
        let tailStart = fileSize - tailSpan

        var searchOffset = tailStart
        let chunkSize = 512 * 1024

        while searchOffset < fileSize {
            let toRead = min(chunkSize, Int(mkvClampedDiff(fileSize, searchOffset)))
            guard let data = try? readBytes(offset: searchOffset, length: toRead), data.count >= 4 else { break }

            let match = data.withUnsafeBytes { raw -> Int? in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
                let count = raw.count
                for i in 0..<(count - 3) {
                    if base[i] == 0x1C && base[i + 1] == 0x53 && base[i + 2] == 0xBB && base[i + 3] == 0x6B {
                        return i
                    }
                }
                return nil
            }

            if let idx = match {
                let candidateOffset = searchOffset + UInt64(idx)
                if let elem = readElement(at: candidateOffset), elem.id == .cues {
                    if let payload = try? readBytes(offset: elem.payloadOffset, length: Int(elem.payloadSize)) {
                        parseCues(data: payload)
                        if !cuePoints.isEmpty {
                            return
                        }
                    }
                }
                searchOffset = candidateOffset + 4
            } else {
                searchOffset += UInt64(max(1, toRead - 3))
            }
        }
    }

    private var pendingPackets: [DemuxedPacket] = []

    // MARK: - Streaming Packet Generator
    /// Reads the next media packet from the stream. Returns nil when end of file is reached.
    public func nextPacket() throws -> DemuxedPacket? {
        return try autoreleasepool { () -> DemuxedPacket? in
            ioLock.lock()
            defer { ioLock.unlock() }

            if !pendingPackets.isEmpty {
                return pendingPackets.removeFirst()
            }

            while currentOffset < fileSize {
                // Race-to-sleep burst storage I/O optimization: advise next 16MB-32MB chunk into page cache
                if currentOffset < lastBurstPrefetchOffset ||
                   currentOffset >= lastBurstPrefetchOffset + UInt64(Self.burstChunkSize) / 2 {
                    adviseBurstPrefetch(offset: currentOffset, length: Self.burstChunkSize)
                }

                guard let elem = readElement(at: currentOffset) else {
                    // A failed read at or past the declared size is genuine EOF.
                    if currentOffset >= fileSize {
                        return nil
                    }
                    // Before EOF, a short read is a transient I/O failure (common on
                    // SMB/AFP/NFS volumes). Try to resynchronise to the next cluster;
                    // if that is not possible, surface a recoverable error instead of
                    // poisoning `currentOffset` and declaring permanent EOF.
                    if let nextCluster = resyncToCluster(from: currentOffset) {
                        currentOffset = nextCluster
                        continue
                    }
                    throw DemuxerError.temporaryReadFailure
                }

                switch elem.id {
                case .cluster:
                    // Enter Cluster payload to read cluster timestamp and blocks
                    activeClusterOffset = elem.payloadOffset - UInt64(elem.totalHeaderSize)
                    currentOffset = elem.payloadOffset
                    continue

                case .timestamp:
                    // Cluster timestamp
                    let tsData = try readBytes(offset: elem.payloadOffset, length: Int(elem.payloadSize))
                    tsData.withUnsafeBytes { raw in
                        self.currentClusterTimestamp = EBMLVint.parseUInt(from: raw, offset: 0, length: Int(elem.payloadSize)).flatMap(Int64.init(exactly:)) ?? 0
                    }
                    let clusterSecs = Double(self.currentClusterTimestamp) * self.timestampScaleSeconds
                    recordCluster(timeSeconds: clusterSecs, offset: activeClusterOffset)
                    currentOffset = elem.payloadOffset + elem.payloadSize
                    continue

                case .simpleBlock, .block:
                    // Elementary media block
                    let blockData = try readBytes(offset: elem.payloadOffset, length: Int(elem.payloadSize))
                    let pkts = parseBlock(data: blockData, isSimpleBlock: (elem.id == .simpleBlock), fileOffset: elem.payloadOffset)
                    currentOffset = elem.payloadOffset + elem.payloadSize
                    if !pkts.isEmpty {
                        if pkts.count > 1 {
                            pendingPackets.append(contentsOf: pkts.dropFirst())
                        }
                        return pkts.first
                    }

                case .blockGroup:
                    let bgData = try readBytes(offset: elem.payloadOffset, length: Int(elem.payloadSize))
                    let pkts = parseBlockGroup(data: bgData, fileOffset: elem.payloadOffset)
                    currentOffset = elem.payloadOffset + elem.payloadSize
                    if !pkts.isEmpty {
                        if pkts.count > 1 {
                            pendingPackets.append(contentsOf: pkts.dropFirst())
                        }
                        return pkts.first
                    }

                default:
                    // Skip non-media elements (prevSize, position, padding)
                    currentOffset = elem.payloadOffset + elem.payloadSize
                }
            }

            return nil
        }
    }

    /// Reads a chunk of packets in a single high-efficiency demuxing batch.
    public func nextPacketChunk(maxPackets: Int = 32) throws -> [DemuxedPacket] {
        var chunk: [DemuxedPacket] = []
        chunk.reserveCapacity(maxPackets)
        for _ in 0..<maxPackets {
            guard let packet = try nextPacket() else { break }
            chunk.append(packet)
        }
        return chunk
    }

    private func parseBlockGroup(data: Data, fileOffset: UInt64, clusterTimestamp: Int64? = nil) -> [DemuxedPacket] {
        return data.withUnsafeBytes { raw -> [DemuxedPacket] in
            var cursor = 0
            var blockData: Data? = nil
            var hasReferenceBlock = false
            var blockDuration: UInt64? = nil
            var discardPaddingNs: Int64 = 0

            while cursor < raw.count {
                guard let idVint = EBMLVint.parseElementID(from: raw, offset: cursor) else { break }
                cursor += idVint.length
                guard let sizeVint = EBMLVint.parseDataSize(from: raw, offset: cursor) else { break }
                cursor += sizeVint.length
                guard let elemLen = mkvLength(sizeVint.value, available: raw.count - cursor) else { break }

                if idVint.value == EBMLID.block.rawValue {
                    blockData = Data(bytes: raw.baseAddress!.advanced(by: cursor), count: elemLen)
                } else if idVint.value == EBMLID.referenceBlock.rawValue {
                    hasReferenceBlock = true
                } else if idVint.value == EBMLID.blockDuration.rawValue {
                    blockDuration = EBMLVint.parseUInt(from: raw, offset: cursor, length: elemLen)
                } else if idVint.value == EBMLID.discardPadding.rawValue {
                    discardPaddingNs = EBMLVint.parseInt(from: raw, offset: cursor, length: elemLen) ?? 0
                }
                cursor += elemLen
            }

            guard let bData = blockData else { return [] }
            let isKeyframe = !hasReferenceBlock
            var pkts = parseBlock(data: bData, isSimpleBlock: false, fileOffset: fileOffset, explicitKeyframe: isKeyframe, clusterTimestamp: clusterTimestamp)
            if let trackNumber = pkts.first?.trackNumber, tracks[trackNumber]?.isOpus == true {
                // DiscardPadding covers the entire block, including all laces.
                let padding = Double(discardPaddingNs) / 1_000_000_000
                var remaining = abs(padding)
                let indices = padding < 0 ? Array(pkts.indices) : Array(pkts.indices.reversed())
                for index in indices where remaining > 0 {
                    let packet = pkts[index]
                    let trim = min(remaining, packet.duration ?? 0)
                    remaining -= trim
                    pkts[index] = DemuxedPacket(
                        trackNumber: packet.trackNumber, pts: packet.pts, dts: packet.dts,
                        duration: packet.duration, isKeyframe: packet.isKeyframe,
                        isDiscardable: packet.isDiscardable, data: packet.data, fileOffset: packet.fileOffset,
                        leadingAudioTrim: padding < 0 ? trim : 0, trailingAudioTrim: padding > 0 ? trim : 0
                    )
                }
                return pkts
            }
            if let dur = blockDuration {
                let durSecs = (Double(dur) * Double(timestampScale)) / 1_000_000_000.0
                pkts = pkts.map { p in
                    DemuxedPacket(
                        trackNumber: p.trackNumber,
                        pts: p.pts,
                        dts: p.dts,
                        duration: durSecs,
                        isKeyframe: p.isKeyframe,
                        isDiscardable: p.isDiscardable,
                        data: p.data,
                        fileOffset: p.fileOffset
                    )
                }
            }
            return pkts
        }
    }

    private func parseBlock(data: Data, isSimpleBlock: Bool, fileOffset: UInt64, explicitKeyframe: Bool? = nil, clusterTimestamp: Int64? = nil) -> [DemuxedPacket] {
        return data.withUnsafeBytes { raw -> [DemuxedPacket] in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return [] }
            var cursor = 0
            guard let trackVint = EBMLVint.parseDataSize(from: raw, offset: cursor) else { return [] }
            cursor += trackVint.length

            // Relative timecode (2 bytes signed Int16 big endian)
            guard cursor + 2 <= raw.count else { return [] }
            let relTime = Int16(bitPattern: (UInt16(base[cursor]) << 8) | UInt16(base[cursor + 1]))
            cursor += 2

            // Flags (1 byte)
            guard cursor < raw.count else { return [] }
            let flags = base[cursor]
            cursor += 1

            let isKeyframe: Bool
            if let explicit = explicitKeyframe {
                isKeyframe = explicit
            } else {
                isKeyframe = isSimpleBlock ? ((flags & 0x80) != 0) : true
            }
            let isDiscardable = (flags & 0x01) != 0

            // Absolute PTS in seconds
            let clusterTs = clusterTimestamp ?? currentClusterTimestamp
            let (absTimeTicks, overflow) = clusterTs.addingReportingOverflow(Int64(relTime))
            guard !overflow else { return [] }
            let basePts = (Double(absTimeTicks) * Double(timestampScale)) / 1_000_000_000.0

            let lacing = (flags & 0x06) >> 1
            var frameSizes: [Int] = []

            if lacing == 0 {
                // No lacing: single frame
                frameSizes.append(mkvClampedDiff(UInt64(raw.count), UInt64(cursor)) > 0 ? raw.count - cursor : 0)
            } else {
                guard cursor < raw.count else { return [] }
                let numFrames = Int(base[cursor]) + 1
                cursor += 1

                if lacing == 1 {
                    // Xiph lacing
                    var sum = 0
                    for _ in 0..<(numFrames - 1) {
                        var size = 0
                        while cursor < raw.count {
                            let b = base[cursor]
                            cursor += 1
                            size += Int(b)
                            if b < 255 { break }
                        }
                        frameSizes.append(size)
                        sum += size
                    }
                    let last = mkvClampedDiff(UInt64(raw.count - cursor), UInt64(sum))
                    if last > 0 { frameSizes.append(Int(min(last, UInt64(Int.max)))) }
                } else if lacing == 2 {
                    // Fixed-size lacing
                    let remaining = raw.count - cursor
                    let size = remaining / numFrames
                    for _ in 0..<numFrames {
                        frameSizes.append(size)
                    }
                } else if lacing == 3 {
                    // EBML lacing: first size is a data-size VINT, subsequent
                    // values are signed differences encoded as data-size VINTs
                    // with a 2^(7n-1)-1 bias around the previous frame size.
                    var sum: Int64 = 0
                    var prevSize: Int64 = 0
                    for i in 0..<(numFrames - 1) {
                        guard let vint = EBMLVint.parseDataSize(from: raw, offset: cursor),
                              !vint.isUnknownSize,
                              let v = mkvSafeInt(vint.value) else { break }
                        cursor += vint.length
                        let newSize: Int64
                        if i == 0 {
                            newSize = Int64(v)
                        } else {
                            guard vint.length <= 8 else { break }
                            let bias = (Int64(1) << (7 * vint.length - 1)) - 1
                            let (result, overflow) = prevSize.addingReportingOverflow(Int64(v) - bias)
                            guard !overflow else { break }
                            newSize = result
                        }
                        guard newSize >= 0, newSize <= Int64(raw.count) else { break }
                        prevSize = newSize
                        frameSizes.append(Int(newSize))
                        let (newSum, sumOverflow) = sum.addingReportingOverflow(newSize)
                        guard !sumOverflow else { break }
                        sum = newSum
                    }
                    let last = mkvClampedDiff(UInt64(raw.count - cursor), UInt64(max(0, sum)))
                    if last > 0 { frameSizes.append(Int(min(last, UInt64(Int.max)))) }
                }
            }

            var packets: [DemuxedPacket] = []
            var offsetInPayload = cursor
            let trackNumber = trackVint.value
            let trackInfo = tracks[trackNumber]
            let defaultDuration = trackInfo?.defaultDurationNs.map { Double($0) / 1_000_000_000 }
            let legacyAudioDuration = trackInfo.flatMap { track in
                track.isAudio && track.sampleRate > 0 ? 1536.0 / track.sampleRate : nil
            }
            var pts = basePts

            for size in frameSizes {
                guard offsetInPayload + size <= raw.count, size > 0 else { break }
                let frameData = Data(bytes: base + offsetInPayload, count: size)
                let duration = trackInfo?.isOpus == true
                    ? Self.opusPacketDuration(frameData) : (defaultDuration ?? legacyAudioDuration)
                if trackInfo?.isOpus == true, duration == nil { return [] }
                packets.append(
                    DemuxedPacket(
                        trackNumber: trackNumber,
                        pts: pts,
                        dts: pts,
                        duration: duration,
                        isKeyframe: isKeyframe,
                        isDiscardable: isDiscardable,
                        data: frameData,
                        fileOffset: fileOffset
                    )
                )
                pts += duration ?? 0
                offsetInPayload += size
            }

            return packets
        }
    }

    // RFC 6716 packet TOC. Durations are derived independently of output sample rate.
    nonisolated static func opusPacketDuration(_ packet: Data) -> Double? {
        guard let toc = packet.first else { return nil }
        let configuration = Int(toc >> 3)
        let frameDuration: Double
        switch configuration {
        case 0..<12: frameDuration = [10.0, 20, 40, 60][configuration % 4]
        case 12..<16: frameDuration = [10.0, 20][configuration % 2]
        default: frameDuration = [2.5, 5.0, 10, 20][configuration % 4]
        }
        let frameCount: Int
        switch toc & 3 {
        case 0: frameCount = 1
        case 1, 2: frameCount = 2
        default:
            guard packet.count >= 2 else { return nil }
            frameCount = Int(packet[packet.index(after: packet.startIndex)] & 0x3f)
        }
        let milliseconds = frameDuration * Double(frameCount)
        guard milliseconds > 0, milliseconds <= 120 else { return nil }
        return milliseconds / 1000
    }

    // MARK: - Fast Seeking
    /// Instantaneous O(log N) seek to target timestamp in seconds.
    public func seek(to targetSeconds: Double) {
        seek(to: targetSeconds, audioTrackNumber: nil)
    }

    func seek(to targetSeconds: Double, audioTrackNumber: UInt64?) {
        ioLock.lock()
        defer { ioLock.unlock() }

        guard targetSeconds.isFinite else { return }
        let audibleTarget = max(0, min(targetSeconds, duration > 0 ? duration : targetSeconds))
        let audio = audioTrackNumber.flatMap { tracks[$0] }
        let needsPreroll = audio?.isOpus == true && (audio?.seekPreRollNs ?? 0) > 0
        let preroll = Double(audio?.seekPreRollNs ?? 0) / 1_000_000_000
        let codecDelay = Double(audio?.codecDelayNs ?? 0) / 1_000_000_000
        let clampedTarget = needsPreroll ? max(0, min(audibleTarget, audibleTarget + codecDelay - preroll)) : audibleTarget

        // Prefer video track cue points so seek lands on video keyframe cluster
        let targetTrackNumber = videoTracks.first?.trackNumber
        let relevantCues: [CuePointEntry]
        if let targetTrack = targetTrackNumber {
            let matched = cuePoints.filter { $0.trackNumber == targetTrack }
            relevantCues = matched.isEmpty ? cuePoints : matched
        } else {
            relevantCues = cuePoints
        }

        if clampedTarget <= 0.05 || (relevantCues.first != nil && clampedTarget < relevantCues[0].timeSeconds) {
            self.currentOffset = firstClusterOffset ?? segmentDataOffset
        } else if !relevantCues.isEmpty {
            // Binary search for closest cue point <= target
            var low = 0
            var high = relevantCues.count - 1
            var bestIndex = 0

            while low <= high {
                let mid = (low + high) / 2
                if relevantCues[mid].timeSeconds <= clampedTarget {
                    bestIndex = mid
                    low = mid + 1
                } else {
                    high = mid - 1
                }
            }

            let cue = relevantCues[bestIndex]
            let offsetA = mkvCheckedAdd(segmentDataOffset, cue.clusterPosition) ?? fileSize
            let offsetB = cue.clusterPosition
            if let elem = readElement(at: offsetA), elem.id == .cluster {
                self.currentOffset = offsetA
            } else if let elem = readElement(at: offsetB), elem.id == .cluster {
                self.currentOffset = offsetB
            } else if let resynced = resyncToCluster(from: offsetA, maxScanBytes: 15 * 1024 * 1024) {
                self.currentOffset = resynced
            } else {
                self.currentOffset = offsetA
            }
        } else {
            // Fallback for unindexed MKV:
            // If the target is within or near the indexed cluster range, use cached index binary search.
            let maxCachedTime = highestCachedClusterTime()
            if clampedTarget <= (maxCachedTime + 5.0), let cached = findClosestCachedCluster(targetSeconds: clampedTarget) {
                self.currentOffset = cached.offset
            } else {
                // If seeking beyond indexed range, estimate cluster position via ratio and resynchronize
                let ratio = duration > 0 ? (clampedTarget / duration) : 0.0
                let estimatedOffset = mkvCheckedAdd(segmentDataOffset, UInt64(Double(mkvClampedDiff(fileSize, segmentDataOffset)) * ratio)) ?? segmentDataOffset
                if let resynced = resyncToCluster(from: estimatedOffset, maxScanBytes: 64 * 1024 * 1024) {
                    self.currentOffset = resynced
                    let parsedTS: Double
                    if let elem = readElement(at: resynced), elem.id == .cluster {
                        parsedTS = readClusterTimestamp(at: elem.payloadOffset) ?? clampedTarget
                    } else {
                        parsedTS = clampedTarget
                    }
                    recordCluster(timeSeconds: parsedTS, offset: resynced)
                    if needsPreroll && parsedTS > clampedTarget {
                        self.currentOffset = findClosestCachedCluster(targetSeconds: clampedTarget)?.offset
                            ?? firstClusterOffset ?? segmentDataOffset
                    }
                } else if let cached = findClosestCachedCluster(targetSeconds: clampedTarget) {
                    self.currentOffset = cached.offset
                } else {
                    self.currentOffset = firstClusterOffset ?? segmentDataOffset
                }
            }
        }

        // Invalidate read buffer cache and pending laced packets
        pendingPackets.removeAll()
        buffer = Data()
        bufferFileOffset = 0

        // Race-to-sleep burst storage I/O optimization: advise keyframe cluster into page cache
        adviseBurstPrefetch(offset: self.currentOffset, length: Self.burstChunkSize)
    }

    /// Scans forward from an offset to locate the 4-byte Matroska cluster element signature (0x1F43B675).
    public func resyncToCluster(from startOffset: UInt64, maxScanBytes: Int = 64 * 1024 * 1024) -> UInt64? {
        let scanLimit = min(fileSize, mkvCheckedAdd(startOffset, UInt64(maxScanBytes)) ?? fileSize)
        var searchOffset = startOffset
        let chunkSize = 64 * 1024

        while searchOffset < scanLimit {
            let bytesToRead = min(chunkSize, Int(scanLimit - searchOffset))
            guard let data = try? readBytes(offset: searchOffset, length: bytesToRead), data.count >= 4 else {
                break
            }

            let match = data.withUnsafeBytes { raw -> Int? in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
                let count = raw.count
                for i in 0..<(count - 3) {
                    if base[i] == 0x1F && base[i + 1] == 0x43 && base[i + 2] == 0xB6 && base[i + 3] == 0x75 {
                        return i
                    }
                }
                return nil
            }

            if let offsetInChunk = match {
                let candidateOffset = searchOffset + UInt64(offsetInChunk)
                if let elem = readElement(at: candidateOffset), elem.id == .cluster {
                    return candidateOffset
                }
                searchOffset = candidateOffset + 4
            } else {
                searchOffset += UInt64(max(1, bytesToRead - 3))
            }
        }
        return nil
    }

    // MARK: - POSIX Direct I/O Engine
    private func readPOSIX(fd: Int32, offset: UInt64, length: Int) -> Data {
        guard length > 0, fd >= 0 else { return Data() }
        return autoreleasepool {
            var result = Data(count: length)
            let bytesRead = result.withUnsafeMutableBytes { (rawPtr: UnsafeMutableRawBufferPointer) -> Int in
                guard let base = rawPtr.baseAddress else { return 0 }
                var total = 0
                while total < length {
                    let n = pread(fd, base + total, length - total, off_t(offset + UInt64(total)))
                    if n < 0 {
                        if errno == EINTR { continue }
                        break
                    }
                    if n == 0 { break }
                    total += n
                }
                return total
            }
            if bytesRead < length {
                return result.prefix(bytesRead)
            }
            return result
        }
    }

    // MARK: - Buffered I/O Engine
    private func readBytes(offset: UInt64, length: Int) throws -> Data {
        try autoreleasepool {
            guard length > 0 else { return Data() }
            guard length <= Self.maximumReadSize else { throw DemuxerError.readLimitExceeded }
            guard let end = mkvCheckedAdd(offset, UInt64(length)), end <= fileSize else {
                throw DemuxerError.temporaryReadFailure
            }

            if length >= Self.burstChunkSize {
                adviseBurstPrefetch(offset: offset, length: length)
            }

            // Use owned bytes for parsing and decoding. Memory-mapped pages
            // can fault if the open file is truncated after a read returns.
            if offset >= bufferFileOffset,
               let bufferEnd = mkvCheckedAdd(bufferFileOffset, UInt64(buffer.count)), end <= bufferEnd {
                let localOffset = Int(offset - bufferFileOffset)
                return buffer.subdata(in: localOffset..<(localOffset + length))
            }

            let windowLength = length <= readBufferCapacity
                ? Int(min(UInt64(readBufferCapacity), fileSize - offset)) : length
            let chunk = readPOSIX(fd: fileDescriptor, offset: offset, length: windowLength)
            guard chunk.count >= length else { throw DemuxerError.temporaryReadFailure }
            if length <= readBufferCapacity {
                buffer = chunk
                bufferFileOffset = offset
            }
            return chunk.prefix(length)
        }
    }

    // MARK: - Subtitle Cue Extraction
    /// High-performance single-pass extractor for all embedded text subtitle tracks.
    /// Skips large video/audio payload reads to avoid memory pressure and disk thrashing.
    public func extractAllSubtitleCues() -> [UInt64: [SubtitleCue]] {
        let targetTrackNumbers = Set(subtitleTracks.map { $0.trackNumber })
        guard !targetTrackNumbers.isEmpty, fileDescriptor >= 0 else { return [:] }

        var result: [UInt64: [SubtitleCue]] = [:]
        for tNum in targetTrackNumbers {
            result[tNum] = []
        }

        var offset = firstClusterOffset ?? segmentDataOffset
        var clusterTime: Int64 = 0
        let limit = fileSize
        let fd = self.fileDescriptor

        var readBuffer = Data()
        var readBufferOffset: UInt64 = 0
        let bufferChunkSize = 128 * 1024 // 128 KB chunk buffer

        func readBuffered(offset: UInt64, length: Int) -> Data? {
            guard length > 0, length <= Self.maximumReadSize,
                  let end = mkvCheckedAdd(offset, UInt64(length)), end <= limit else { return nil }
            if offset >= readBufferOffset,
               let end = mkvCheckedAdd(offset, UInt64(length)),
               let bufferEnd = mkvCheckedAdd(readBufferOffset, UInt64(readBuffer.count)),
               end <= bufferEnd {
                let start = Int(offset - readBufferOffset)
                return readBuffer.subdata(in: start..<(start + length))
            }
            let toRead = max(length, bufferChunkSize)
            let actualToRead = min(toRead, Int(limit - offset))
            let newChunk = readPOSIX(fd: fd, offset: offset, length: actualToRead)
            guard newChunk.count >= length else { return nil }
            readBuffer = newChunk
            readBufferOffset = offset
            return newChunk.prefix(length)
        }

        while offset < limit {
            guard offset < fileSize else { break }
            let shouldContinue: Bool = autoreleasepool {
                guard let headerData = readBuffered(offset: offset, length: 16), !headerData.isEmpty else { return false }
                guard let elem = parseElementHeader(data: headerData, baseOffset: offset) else { return false }

                if elem.id == .cluster {
                    offset = elem.payloadOffset
                    return true
                } else if elem.id == .timestamp {
                    if let tsData = readBuffered(offset: elem.payloadOffset, length: Int(elem.payloadSize)) {
                        tsData.withUnsafeBytes { raw in
                            clusterTime = EBMLVint.parseUInt(from: raw, offset: 0, length: Int(elem.payloadSize)).flatMap(Int64.init(exactly:)) ?? 0
                        }
                    }
                } else if elem.id == .simpleBlock || elem.id == .block {
                    // Read only the first 8 bytes of the block to inspect track number
                    if let headerBytes = readBuffered(offset: elem.payloadOffset, length: min(8, Int(elem.payloadSize))),
                       let trackVint = headerBytes.withUnsafeBytes({ EBMLVint.parseDataSize(from: $0, offset: 0) }) {
                        if !targetTrackNumbers.contains(trackVint.value) {
                            // Skip video / audio payload without reading it from disk
                            offset = elem.payloadOffset + elem.payloadSize
                            return true
                        }
                    }

                    // Subtitle block matched - read payload and parse
                    if let blkData = readBuffered(offset: elem.payloadOffset, length: Int(elem.payloadSize)) {
                        let packets = parseBlock(data: blkData, isSimpleBlock: (elem.id == .simpleBlock), fileOffset: elem.payloadOffset, clusterTimestamp: clusterTime)
                        for pkt in packets where targetTrackNumbers.contains(pkt.trackNumber) {
                            if let text = String(data: pkt.data, encoding: .utf8) {
                                let clean = SubtitleParser.cleanSubtitleCueText(text)
                                if !clean.isEmpty {
                                    let dur = (pkt.duration ?? 0) > 0 ? (pkt.duration ?? 0) : 3.0
                                    result[pkt.trackNumber, default: []].append(SubtitleCue(startTime: pkt.pts, endTime: pkt.pts + dur, text: clean))
                                }
                            }
                        }
                    }
                } else if elem.id == .blockGroup {
                    if let bgData = readBuffered(offset: elem.payloadOffset, length: min(64, Int(elem.payloadSize))) {
                        let hasSubtitleTrack = bgData.withUnsafeBytes { raw -> Bool in
                            var cursor = 0
                            while cursor < raw.count {
                                guard let idVint = EBMLVint.parseElementID(from: raw, offset: cursor) else { break }
                                cursor += idVint.length
                                guard let sizeVint = EBMLVint.parseDataSize(from: raw, offset: cursor) else { break }
                                cursor += sizeVint.length
                                if idVint.value == EBMLID.block.rawValue {
                                    guard let trackVint = EBMLVint.parseDataSize(from: raw, offset: cursor) else { break }
                                    return targetTrackNumbers.contains(trackVint.value)
                                }
                                cursor += mkvSafeInt(sizeVint.value) ?? 1
                            }
                            return false
                        }
                        if hasSubtitleTrack, let fullBgData = readBuffered(offset: elem.payloadOffset, length: Int(elem.payloadSize)) {
                            let packets = parseBlockGroup(data: fullBgData, fileOffset: elem.payloadOffset, clusterTimestamp: clusterTime)
                            for pkt in packets where targetTrackNumbers.contains(pkt.trackNumber) {
                                if let text = String(data: pkt.data, encoding: .utf8) {
                                    let clean = SubtitleParser.cleanSubtitleCueText(text)
                                    if !clean.isEmpty {
                                        let dur = (pkt.duration ?? 0) > 0 ? (pkt.duration ?? 0) : 3.0
                                        result[pkt.trackNumber, default: []].append(SubtitleCue(startTime: pkt.pts, endTime: pkt.pts + dur, text: clean))
                                    }
                                }
                            }
                        }
                    }
                }

                offset = elem.payloadOffset + elem.payloadSize
                return true
            }
            if !shouldContinue { break }
        }

        var sortedResult: [UInt64: [SubtitleCue]] = [:]
        for (k, v) in result {
            sortedResult[k] = v.sorted { $0.startTime < $1.startTime }
        }
        return sortedResult
    }

    /// Extracts all subtitle cues for an embedded text-based subtitle track without altering current playback position.
    public func extractSubtitleCues(for targetTrackNumber: UInt64) -> [SubtitleCue] {
        return extractAllSubtitleCues()[targetTrackNumber] ?? []
    }

    private func parseElementHeader(data: Data, baseOffset: UInt64) -> ElementHeader? {
        data.withUnsafeBytes { rawPtr -> ElementHeader? in
            guard let idVint = EBMLVint.parseElementID(from: rawPtr, offset: 0) else { return nil }
            guard let sizeVint = EBMLVint.parseDataSize(from: rawPtr, offset: idVint.length) else { return nil }

            let totalHeaderLen = idVint.length + sizeVint.length
            let payloadOffset = baseOffset + UInt64(totalHeaderLen)
            let ebmlID = EBMLID(rawValue: idVint.value) ?? .void

            return ElementHeader(
                id: ebmlID,
                rawID: idVint.value,
                payloadOffset: payloadOffset,
                payloadSize: sizeVint.isUnknownSize ? mkvClampedDiff(fileSize, payloadOffset) : sizeVint.value,
                totalHeaderSize: totalHeaderLen
            )
        }
    }
}

nonisolated public enum DemuxerError: Error {
    case invalidEBMLHeader
    case segmentNotFound
    case elementNotFound
    /// A read failed before the end of file was reached (e.g. a transient
    /// network-volume error). Callers should retry rather than treat this as
    /// a permanent end of stream.
    case temporaryReadFailure
    case readLimitExceeded
}
