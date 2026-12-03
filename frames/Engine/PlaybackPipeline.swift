//
//  PlaybackPipeline.swift
//  frames
//
//  Ultra-high performance native media playback orchestrator coordinating
//  Matroska demuxing, VideoToolbox ASIC decoding, CoreAudio DAC timing,
//  and Metal 3 HDR presentation with zero memory copies.
//

import Foundation
import CoreMedia
import CoreVideo
import QuartzCore
import Combine
import os
import os.lock

nonisolated let playbackSignposter = OSSignposter(subsystem: "whoavidwivedi.frames", category: "Playback")

// MARK: - Lock-Free Cache-Aligned SPSC Frame Queue (128-byte Apple Silicon Cache Lines)

nonisolated public final class FrameQueue: @unchecked Sendable {
    // Apple Silicon M-series L1/L2 cache line size is 128 bytes
    private static let cacheLineSize = 128
    private static let ringCapacity = 256
    private static let ringMask = 255
    
    // Aligned ring buffer storage (256 slots)
    private let rawStorage: UnsafeMutableRawPointer
    private let storage: UnsafeMutablePointer<VideoToolboxDecoder.DecodedVideoFrame?>
    
    // Separate 128-byte cache lines for Producer and Consumer to eliminate false sharing:
    // Offset 0..<128:   PRODUCER CACHE LINE (head: UInt64, lastPTS: Double, cachedTail: UInt64)
    // Offset 128..<256: CONSUMER CACHE LINE (tail: UInt64, cachedHead: UInt64)
    private let rawControl: UnsafeMutableRawPointer
    private let producerHead: UnsafeMutablePointer<UInt64>
    private let producerLastPTS: UnsafeMutablePointer<Double>
    private let producerCachedTail: UnsafeMutablePointer<UInt64>
    
    private let consumerTail: UnsafeMutablePointer<UInt64>
    private let consumerCachedHead: UnsafeMutablePointer<UInt64>
    
    private var queueLock = os_unfair_lock()
    private var configLock = os_unfair_lock()
    private var baseMaxCount: Int
    private var customMaxCount: Int? = nil
    private var _nominalFrameDuration: Double = 1.0 / 30.0
    private var minimumAcceptedPTS = -Double.infinity
    private var largestSurfaceBytes = 0
    private static let decodedOutputBudgetBytes = 128 * 1024 * 1024
    private static let minimumOutputHeadroom = 4
    
    public var onHeadroomAvailable: (@Sendable () -> Void)?
    
    public var maxCount: Int {
        os_unfair_lock_lock(&configLock)
        defer { os_unfair_lock_unlock(&configLock) }
        return dynamicCapacityLocked
    }
    
    private var dynamicCapacityLocked: Int {
        if let custom = customMaxCount {
            return custom
        }
        // Dynamic temporal headroom scaling:
        // 120fps (duration <= 0.009s): scale to 48 frames (~400ms buffer)
        // 60fps (duration <= 0.018s): scale to 32 frames (~530ms buffer)
        // <= 30fps: baseMaxCount (default 18, ~600ms buffer)
        if _nominalFrameDuration <= 0.009 {
            return max(baseMaxCount, 48)
        } else if _nominalFrameDuration <= 0.018 {
            return max(baseMaxCount, 32)
        } else {
            return baseMaxCount
        }
    }
    
    public var nominalFrameDuration: Double {
        os_unfair_lock_lock(&configLock)
        defer { os_unfair_lock_unlock(&configLock) }
        return _nominalFrameDuration
    }
    
    public init(maxCount: Int = 18, nominalFrameDuration: Double = 1.0 / 30.0) {
        self.baseMaxCount = maxCount
        self._nominalFrameDuration = max(0.001, nominalFrameDuration)
        
        var sPtr: UnsafeMutableRawPointer? = nil
        let stride = MemoryLayout<VideoToolboxDecoder.DecodedVideoFrame?>.stride
        posix_memalign(&sPtr, Self.cacheLineSize, Self.ringCapacity * stride)
        self.rawStorage = sPtr!
        self.storage = rawStorage.bindMemory(to: VideoToolboxDecoder.DecodedVideoFrame?.self, capacity: Self.ringCapacity)
        self.storage.initialize(repeating: nil, count: Self.ringCapacity)
        
        var cPtr: UnsafeMutableRawPointer? = nil
        posix_memalign(&cPtr, Self.cacheLineSize, 256)
        self.rawControl = cPtr!
        
        // Cache Line 0 (Producer: bytes 0..<128)
        self.producerHead = rawControl.advanced(by: 0).bindMemory(to: UInt64.self, capacity: 1)
        self.producerHead.initialize(to: 0)
        self.producerLastPTS = rawControl.advanced(by: 8).bindMemory(to: Double.self, capacity: 1)
        self.producerLastPTS.initialize(to: 0.0)
        self.producerCachedTail = rawControl.advanced(by: 16).bindMemory(to: UInt64.self, capacity: 1)
        self.producerCachedTail.initialize(to: 0)
        
        // Cache Line 1 (Consumer: bytes 128..<256)
        self.consumerTail = rawControl.advanced(by: 128).bindMemory(to: UInt64.self, capacity: 1)
        self.consumerTail.initialize(to: 0)
        self.consumerCachedHead = rawControl.advanced(by: 136).bindMemory(to: UInt64.self, capacity: 1)
        self.consumerCachedHead.initialize(to: 0)
    }
    
    deinit {
        removeAll()
        storage.deinitialize(count: Self.ringCapacity)
        free(rawStorage)
        free(rawControl)
    }
    
    public var count: Int {
        os_unfair_lock_lock(&queueLock)
        defer { os_unfair_lock_unlock(&queueLock) }
        let head = producerHead.pointee
        let tail = consumerTail.pointee
        return head >= tail ? Int(head - tail) : 0
    }
    
    /// The feeder defers compressed packets at this threshold. Decoder callbacks
    /// can still complete, preserving reorder and avoiding output drops.
    var isAtFeederLimit: Bool {
        let countLimit = maxCount
        os_unfair_lock_lock(&queueLock)
        defer { os_unfair_lock_unlock(&queueLock) }
        return producerHead.pointee - consumerTail.pointee >= UInt64(feederLimit(countLimit))
    }

    private func feederLimit(_ countLimit: Int) -> Int {
        guard largestSurfaceBytes > 0 else { return max(1, countLimit) }
        let budgetLimit = Self.decodedOutputBudgetBytes / largestSurfaceBytes
        return max(1, min(countLimit, max(Self.minimumOutputHeadroom, budgetLimit)))
    }

    public func setNominalFrameDuration(_ duration: Double) {
        os_unfair_lock_lock(&configLock)
        defer { os_unfair_lock_unlock(&configLock) }
        if duration > 0.001 {
            self._nominalFrameDuration = duration
        }
    }
    
    public func setMaxCount(_ newMax: Int) {
        os_unfair_lock_lock(&configLock)
        defer { os_unfair_lock_unlock(&configLock) }
        if newMax > 0 {
            self.customMaxCount = newMax
        }
    }
    
    public func configureBuffering(isNetworkOrNAS: Bool, bitrate: Double = 0) {
        os_unfair_lock_lock(&configLock)
        defer { os_unfair_lock_unlock(&configLock) }
        if isNetworkOrNAS || bitrate > 30_000_000 {
            if _nominalFrameDuration <= 0.009 {
                self.customMaxCount = 64
            } else if _nominalFrameDuration <= 0.018 {
                self.customMaxCount = 48
            } else {
                self.customMaxCount = 32
            }
        } else {
            self.customMaxCount = nil
        }
    }
    
    public func enqueue(_ frame: VideoToolboxDecoder.DecodedVideoFrame) {
        os_unfair_lock_lock(&configLock)
        let minPTS = minimumAcceptedPTS
        let nominal = _nominalFrameDuration
        os_unfair_lock_unlock(&configLock)
        
        guard frame.pts >= minPTS else { return }
        
        os_unfair_lock_lock(&queueLock)
        defer { os_unfair_lock_unlock(&queueLock) }
        
        let head = producerHead.pointee
        let tail = consumerTail.pointee
        
        // Dynamically track nominal frame duration if reported by frame
        if frame.duration > 0.001 && abs(nominal - (1.0 / 30.0)) < 0.0001 {
            os_unfair_lock_lock(&configLock)
            _nominalFrameDuration = frame.duration
            os_unfair_lock_unlock(&configLock)
        }
        producerLastPTS.pointee = frame.pts
        
        // Handle buffer full condition without mutating consumer state
        if head >= tail + UInt64(Self.ringCapacity) {
            // Buffer is completely full (256 slots). Drop incoming frame to preserve saturation safety.
            return
        }
        
        // PTS monotonic insertion: maintain queue strictly sorted by presentation timestamp (PTS)
        // to cleanly handle out-of-order decode order (B-frames) emitted by VideoToolbox.
        var insertIndex = head
        while insertIndex > tail {
            let prevSlot = Int((insertIndex - 1) & UInt64(Self.ringMask))
            guard let prevFrame = storage[prevSlot] else { break }
            if prevFrame.pts > frame.pts {
                let targetSlot = Int(insertIndex & UInt64(Self.ringMask))
                storage[targetSlot] = prevFrame
                insertIndex -= 1
            } else {
                break
            }
        }
        
        let slot = Int(insertIndex & UInt64(Self.ringMask))
        storage[slot] = frame
        largestSurfaceBytes = max(largestSurfaceBytes, CVPixelBufferGetDataSize(frame.pixelBuffer))
        
        // In sorted display order, derive accurate frame cadence from adjacent frames
        if frame.duration <= 0.001 && abs(nominal - (1.0 / 30.0)) < 0.0001 {
            if insertIndex > tail {
                let prevSlot = Int((insertIndex - 1) & UInt64(Self.ringMask))
                if let prev = storage[prevSlot] {
                    let delta = frame.pts - prev.pts
                    if delta > 0.005 && delta < 0.25 {
                        os_unfair_lock_lock(&configLock)
                        _nominalFrameDuration = delta
                        os_unfair_lock_unlock(&configLock)
                    }
                }
            } else if insertIndex < head {
                let nextSlot = Int((insertIndex + 1) & UInt64(Self.ringMask))
                if let next = storage[nextSlot] {
                    let delta = next.pts - frame.pts
                    if delta > 0.005 && delta < 0.25 {
                        os_unfair_lock_lock(&configLock)
                        _nominalFrameDuration = delta
                        os_unfair_lock_unlock(&configLock)
                    }
                }
            }
        }
        
        // Release barrier: ensure frame data is visible before publishing new head cursor
        OSMemoryBarrier()
        producerHead.pointee = head + 1
    }
    
    public func firstFrame() -> CVPixelBuffer? {
        os_unfair_lock_lock(&queueLock)
        defer { os_unfair_lock_unlock(&queueLock) }
        let tail = consumerTail.pointee
        let head = producerHead.pointee
        guard head > tail else { return nil }
        let slot = Int(tail & UInt64(Self.ringMask))
        return storage[slot]?.pixelBuffer
    }
    
    public func frameClosest(to targetPTS: Double) -> (buffer: CVPixelBuffer, pts: Double)? {
        os_unfair_lock_lock(&queueLock)
        defer { os_unfair_lock_unlock(&queueLock) }
        let tail = consumerTail.pointee
        let head = producerHead.pointee
        guard head > tail else { return nil }
        
        var bestFrame: VideoToolboxDecoder.DecodedVideoFrame? = nil
        var bestDiff = Double.infinity
        
        var curr = tail
        while curr < head {
            let slot = Int(curr & UInt64(Self.ringMask))
            if let f = storage[slot] {
                let diff = abs(f.pts - targetPTS)
                if diff < bestDiff {
                    bestDiff = diff
                    bestFrame = f
                }
            }
            curr += 1
        }
        
        if let matched = bestFrame {
            return (matched.pixelBuffer, matched.pts)
        }
        return nil
    }
    
    public func dequeueNext(forMasterClock masterClock: Double, frameDuration: Double? = nil) -> (buffer: CVPixelBuffer, pts: Double)? {
        os_unfair_lock_lock(&configLock)
        let nominal = _nominalFrameDuration
        os_unfair_lock_unlock(&configLock)
        
        let duration = (frameDuration ?? nominal) > 0.001 ? (frameDuration ?? nominal) : (1.0 / 30.0)
        let lagThreshold = max(0.033, 2.0 * duration)
        
        var result: (buffer: CVPixelBuffer, pts: Double)? = nil
        
        let countLimit = maxCount

        os_unfair_lock_lock(&queueLock)
        
        var tail = consumerTail.pointee
        let head = producerHead.pointee
        // Only signal when this dequeue relieves saturation. Signaling on every
        // frame made the feeder wake, find no work and spin on the semaphore.
        let initialTail = tail
        let wasFull = (head - tail) >= UInt64(feederLimit(countLimit))
        
        if head > tail {
            // Discard stale frames lagging behind masterClock by dynamic frame-rate-aware threshold.
            // Since queue is strictly sorted by PTS, we can prune stale frames from the head of the queue.
            var dropped = false
            while (head > tail) && ((head - tail) > 1) {
                let slot = Int(tail & UInt64(Self.ringMask))
                guard let candidate = storage[slot] else { break }
                if candidate.pts < masterClock - lagThreshold {
                    storage[slot] = nil
                    tail += 1
                    dropped = true
                } else {
                    break
                }
            }
            
            if dropped {
                OSMemoryBarrier()
                consumerTail.pointee = tail
            }
            
            if head > tail {
                let slot = Int(tail & UInt64(Self.ringMask))
                if let candidate = storage[slot] {
                    // Deliver frame if due within dynamic display cadence window
                    let deliveryTolerance = min(0.020, max(0.005, duration * 0.75))
                    if candidate.pts <= masterClock + deliveryTolerance {
                        storage[slot] = nil
                        OSMemoryBarrier()
                        consumerTail.pointee = tail + 1
                        result = (candidate.pixelBuffer, candidate.pts)
                    }
                }
            }
        }
        
        let finalTail = consumerTail.pointee
        let releasedHeadroom = finalTail > initialTail && head - finalTail < UInt64(feederLimit(countLimit))
        os_unfair_lock_unlock(&queueLock)
        
        if wasFull && releasedHeadroom, let cb = onHeadroomAvailable {
            cb()
        }
        
        return result
    }
    
    public func removeAll() {
        var headroomCallback: (@Sendable () -> Void)? = nil
        os_unfair_lock_lock(&queueLock)
        let head = producerHead.pointee
        var curr = consumerTail.pointee
        while curr < head {
            let slot = Int(curr & UInt64(Self.ringMask))
            storage[slot] = nil
            curr += 1
        }
        OSMemoryBarrier()
        consumerTail.pointee = head
        consumerCachedHead.pointee = head
        producerCachedTail.pointee = head
        producerLastPTS.pointee = -1.0
        largestSurfaceBytes = 0
        headroomCallback = onHeadroomAvailable
        os_unfair_lock_unlock(&queueLock)
        
        headroomCallback?()
    }

    public func reset(forSeek target: Double) {
        os_unfair_lock_lock(&configLock)
        minimumAcceptedPTS = target > 0.0 ? max(0.0, target - 0.25) : -Double.infinity
        os_unfair_lock_unlock(&configLock)
        removeAll()
    }
}



// MARK: - Thread-Safe Seek Generation Token

nonisolated private final class SeekToken: @unchecked Sendable {
    private var lock = os_unfair_lock()
    private var gen: Int = 0
    
    func next() -> Int {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        gen &+= 1
        return gen
    }
    
    func isCurrent(_ expected: Int) -> Bool {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return gen == expected
    }
}

// MARK: - Thread-Safe Active Media Routing

nonisolated private final class ActiveMediaRouting: @unchecked Sendable {
    private var lock = os_unfair_lock()
    private var _audioEngine: AudioEngineBridge?
    private var _activeAudioTrackNumber: UInt64?
    private var _activeSubtitleTrackNumber: UInt64?
    private var progressAnchor = (mediaTime: 0.0, hostTime: 0.0, rate: Float(1))

    func updateAudio(engine: AudioEngineBridge?, trackNumber: UInt64?) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        _audioEngine = engine
        _activeAudioTrackNumber = trackNumber
    }

    func updateSubtitle(trackNumber: UInt64?) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        _activeSubtitleTrackNumber = trackNumber
    }

    func setProgressAnchor(mediaTime: Double, hostTime: Double, rate: Float) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        progressAnchor = (mediaTime, hostTime, rate)
    }

    func estimatedMediaTime(at hostTime: Double) -> Double {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return progressAnchor.mediaTime + (hostTime - progressAnchor.hostTime) * Double(progressAnchor.rate)
    }

    var currentAudioEngine: AudioEngineBridge? {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return _audioEngine
    }

    var activeAudioTrackNumber: UInt64? {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return _activeAudioTrackNumber
    }

    var activeSubtitleTrackNumber: UInt64? {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return _activeSubtitleTrackNumber
    }
}

// MARK: - POSIX Thread QoS Configuration

@inline(__always)
public func pthread_set_qos_class_np(_ thread: pthread_t, _ qosClass: qos_class_t, _ relativePriority: Int32 = 0) -> Int32 {
    return pthread_set_qos_class_self_np(qosClass, relativePriority)
}

// MARK: - Scrub Cache Population Gate

/// Controls whether decoded frames are retained in the scrub cache. The cache
/// is only useful while seeking/scrubbing; keeping it populated during normal
/// playback pinned hundreds of megabytes of IOSurface-backed memory.
nonisolated public final class ScrubCacheGate: @unchecked Sendable {
    private var enabled = false
    private let lock = NSLock()

    public var isEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return enabled
    }

    public func setEnabled(_ value: Bool) {
        lock.lock()
        enabled = value
        lock.unlock()
    }
}

/// Serializes decoder frame delivery with the frame stores it feeds. Closing the
/// gate waits for any callback already writing to the queue/cache, so clearing
/// those stores cannot be followed by a stale frame from the previous decoder.
nonisolated public final class DecoderFrameHandlerGate: @unchecked Sendable {
    private var isOpen = true
    private let lock = NSLock()

    public init() {}

    public func performIfOpen(_ work: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard isOpen else { return }
        work()
    }

    public func close() {
        lock.lock()
        isOpen = false
        lock.unlock()
    }
}

// MARK: - Dedicated E-Core Feeder Thread Controller

nonisolated public final class FeederTaskController: @unchecked Sendable {
    private var _isCancelled: Bool = false
    private var cancelLock = os_unfair_lock()
    private let semaphore = DispatchSemaphore(value: 0)
    public let generation: Int
    
    init(generation: Int) {
        self.generation = generation
    }
    
    var isCancelled: Bool {
        os_unfair_lock_lock(&cancelLock)
        defer { os_unfair_lock_unlock(&cancelLock) }
        return _isCancelled
    }
    
    func cancel() {
        os_unfair_lock_lock(&cancelLock)
        _isCancelled = true
        os_unfair_lock_unlock(&cancelLock)
        semaphore.signal()
    }
    
    func signalHeadroom() {
        semaphore.signal()
    }
    
    func waitForHeadroom(timeoutMs: Int = 50) {
        guard !isCancelled else { return }
        // A dequeue may signal between the feeder's saturation check and this
        // wait. Consume that signal before coalescing redundant wakeups.
        if semaphore.wait(timeout: .now() + .milliseconds(timeoutMs)) == .success {
            while semaphore.wait(timeout: .now()) == .success {}
        }
    }
}

// MARK: - Playback Pipeline

@MainActor
public final class PlaybackPipeline: ObservableObject {
    
    // MARK: - State
    
    public enum PlaybackState: Sendable, Equatable {
        case idle
        case loading
        case playing
        case paused
        case stopped
        case error(String)
    }
    
    // MARK: - Published Properties
    
    @Published public private(set) var state: PlaybackState = .idle
    @Published public private(set) var currentURL: URL?
    @Published public private(set) var duration: Double = 0.0
    @Published public private(set) var currentTime: Double = 0.0
    @Published public private(set) var playbackRate: Float = 1.0
    
    // Engine Subsystems
    public private(set) var demuxer: (any MediaDemuxer)?
    public var matroskaDemuxer: MatroskaDemuxer? { demuxer as? MatroskaDemuxer }
    public var mp4Demuxer: MP4Demuxer? { demuxer as? MP4Demuxer }
    private var videoDecoder: VideoToolboxDecoder?
    private var decoderFrameHandlerGate: DecoderFrameHandlerGate?
    private var audioEngine: AudioEngineBridge?
    public private(set) var renderer: MetalVideoRenderer?

    // Multi-Track Audio & Subtitle State
    private let routing = ActiveMediaRouting()
    public var demuxedAudioTracks: [DemuxedTrack] {
        demuxer?.audioTracks ?? []
    }
    public var demuxedSubtitleTracks: [DemuxedTrack] {
        demuxer?.subtitleTracks ?? []
    }
    public var isHardwareAccelerated: Bool {
        videoDecoder?.isHardwareAccelerated ?? false
    }
    public var decoderImplementationName: String {
        videoDecoder?.decoderImplementationName ?? "VideoToolbox"
    }
    @Published public private(set) var activeAudioTrackNumber: UInt64?
    @Published public private(set) var activeSubtitleTrackNumber: UInt64?
    public var onSubtitleCue: (@MainActor @Sendable (UInt64, SubtitleCue) -> Void)?

    public var selectedVideoTrack: DemuxedTrack? { videoDecoder?.track }

    public enum ContainerType: Sendable {
        case matroska, mp4, ivf, avi, unknown
    }

    public nonisolated static func probeContainerType(at url: URL) -> ContainerType {
        guard url.isFileURL else { return .unknown }
        // Existing regular files are identified by their header. Check the file
        // type first to avoid blocking on FIFOs or devices dropped on the app.
        if let values = try? url.resourceValues(forKeys: [.isRegularFileKey]) {
            guard values.isRegularFile == true else { return .unknown }
            switch url.path.withCString({ frames_probe_container_type($0) }) {
            case 0: return .matroska
            case 1: return .mp4
            case 2: return .ivf
            case 3: return .avi
            default: break
            }
        }
        switch url.pathExtension.lowercased() {
        case "mkv", "webm", "mka": return .matroska
        case "mp4", "mov", "m4v", "m4a", "m4b", "3gp", "3g2": return .mp4
        case "ivf": return .ivf
        case "avi": return .avi
        default: return .unknown
        }
    }

    public static func isSupportedContainer(at url: URL) -> Bool {
        probeContainerType(at: url) != .unknown
    }

    // Decoded Frame Ring Buffer & Scrub Frame Cache
    public let frameQueue = FrameQueue(maxCount: 18)
    private let scrubCache = ScrubFrameCache(maxCapacity: 24)
    private let scrubCacheGate = ScrubCacheGate()
    public let packetChunkBuffer = PacketChunkBuffer(maxCapacity: 256)
    private var lastReportedUIClock: Double = -1.0
    private var clockReportingTask: Task<Void, Never>?
    private var reportsVideoVisibility = false
    private var visibleVideoSurfaces: Set<ObjectIdentifier> = []
    public private(set) var nominalFrameDuration: Double = 1.0 / 30.0
    
    public var currentNominalFrameDuration: Double {
        nominalFrameDuration
    }
    public var scrubCacheCapacity: Int {
        scrubCache.maxCapacity
    }
    
    // Concurrency & Feeder Task
    private let seekToken = SeekToken()
    private let feederQueue = DispatchQueue(label: "com.frames.playback.feeder", qos: .utility)
    public private(set) var feederTask: FeederTaskController?
    public private(set) var scrubTask: Task<Void, Never>?
    private var scrubWakeup: AsyncStream<Void>.Continuation?
    private var pendingScrubTarget: Double? {
        didSet {
            if pendingScrubTarget != nil { scrubWakeup?.yield() }
        }
    }
    private var isScrubbingActive: Bool = false
    private var scrubGeneration = 0
    private var scrubResumeOnExit = false
    private var scrubResiduePending: Bool = false
    private var frameStepTask: Task<Void, Never>?
    private var pendingFrameSteps = 0
    private var needsSeekAfterFrameStep = false
    private var audioSwitchTask: Task<Void, Never>?
    private var pendingAudioTrackNumber: UInt64?
    private var loadToken: UInt64 = 0
    private var isPlaying = false
    private var playbackStartTime: CFTimeInterval = 0
    private var playbackStartPts: Double = 0
    private var lastAudioClock: Double = -1
    private var lastAudioClockDate: CFTimeInterval = 0
    private var audioClockStalled = false
    /// Which source produced the most recent playback time. Used to re-anchor
    /// the wall-clock fallback when switching sources so time never jumps by
    /// the accumulated drift between the DAC oscillator and CACurrentMediaTime.
    private var lastClockSourceIsAudio = false

    /// Serializes demuxer/decoder operations shared by the feeder, scrub worker
    /// and discrete seeks. The demuxers guard their own state, but VideoToolbox
    /// decode sessions must also be single-submission at a time.
    nonisolated private let mediaGate = NSLock()

    // Demuxer Stream End Tracking
    nonisolated private let demuxerEOF = OSAllocatedUnfairLock(initialState: false)
    nonisolated public var isDemuxerEOF: Bool {
        get { demuxerEOF.withLock { $0 } }
        set { demuxerEOF.withLock { $0 = newValue } }
    }
    
    // Callbacks
    public var onTimeUpdate: (@MainActor @Sendable (Double) -> Void)?
    public var onStateChange: (@MainActor @Sendable (PlaybackState) -> Void)?
    public var onPlaybackEnded: (@MainActor @Sendable () -> Void)?
    
    // MARK: - Lifecycle
    
    public init() {}

    func prepareRenderer() {
        if renderer == nil { renderer = MetalVideoRenderer() }
    }

    func releaseRenderer() {
        renderer = nil
    }
    
    deinit {
        feederTask?.cancel()
        scrubTask?.cancel()
        audioEngine?.stop()
        videoDecoder?.invalidate()
    }
    
    // MARK: - Load File

    public enum PlaybackLoadError: LocalizedError {
        case demuxFailed(Error)
        case decoderUnavailable(String)
        case unsupportedContainer
        case audioUnavailable
        case unsupportedPlaybackEdits

        public var errorDescription: String? {
            switch self {
            case .demuxFailed(let error):
                return "Failed to demux container: \(error.localizedDescription)"
            case .decoderUnavailable(let codecs):
                return "VideoToolbox could not open the video track (\(codecs)) on this Mac."
            case .unsupportedContainer:
                return "Frames could not identify the media container."
            case .unsupportedPlaybackEdits:
                return "This movie’s timeline edits require macOS playback support."
            case .audioUnavailable:
                return "Core Audio could not open an audio track in this file."
            }
        }
    }

    /// Demuxer + decoder + audio engine built off the main actor, then installed in one hop.
    public struct PreparedPlayback: @unchecked Sendable {
        let demuxer: any MediaDemuxer
        let decoder: VideoToolboxDecoder?
        let audioEngine: AudioEngineBridge?
        let audioTrackNumber: UInt64?
        let preferredAudioTrackNumber: UInt64?
    }

    private nonisolated static func openDemuxer(url: URL, containerType: ContainerType) throws -> any MediaDemuxer {
        do {
            switch containerType {
            case .mp4: return try MP4Demuxer(url: url)
            case .matroska: return try MatroskaDemuxer(url: url)
            case .avi: return try AVIDemuxer(url: url)
            case .ivf: return try IVFDemuxer(url: url)
            case .unknown: throw PlaybackLoadError.unsupportedContainer
            }
        } catch MP4DemuxerError.unsupportedPlaybackEdits {
            throw PlaybackLoadError.unsupportedPlaybackEdits
        } catch {
            throw PlaybackLoadError.demuxFailed(error)
        }
    }

    /// Opens the container, spins up VideoToolbox and CoreAudio. Blocking work, safe off-main.
    nonisolated static func prepare(url: URL, preferredAudioLanguage pref: String, playbackRate: Float, containerType: ContainerType? = nil) throws -> PreparedPlayback {
        let preparation = playbackSignposter.beginInterval("Prepare Native Playback")
        defer { playbackSignposter.endInterval("Prepare Native Playback", preparation) }
        let containerType = containerType ?? probeContainerType(at: url)
        let demuxer = try openDemuxer(url: url, containerType: containerType)

        let decoder = try demuxer.videoTracks.lazy.compactMap { track -> VideoToolboxDecoder? in
            guard let candidate = VideoToolboxDecoder(track: track) else { return nil }
            if candidate.hasSession { return candidate }
            // AVC/HEVC may carry parameter sets in-band. Validate a bounded
            // prefix and rewind before exposing this pipeline to the player.
            defer { demuxer.seek(to: 0) }
            var bytesRead = 0
            for _ in 0..<128 where bytesRead < 16 * 1024 * 1024 {
                guard let packet = try demuxer.nextPacket() else { break }
                bytesRead += packet.data.count
                if packet.trackNumber == track.trackNumber, candidate.bootstrap(from: packet) { return candidate }
            }
            return nil
        }.first
        if decoder == nil && !demuxer.videoTracks.isEmpty {
            let codecs = demuxer.videoTracks.map(\.codecID).joined(separator: ", ")
            demuxer.close()
            throw PlaybackLoadError.decoderUnavailable(codecs.isEmpty ? "no video track" : codecs)
        }

        let preferred = preferredAudioTrack(in: demuxer, pref: pref)
        let candidates = [preferred].compactMap { $0 } + demuxer.audioTracks.filter { $0.trackNumber != preferred?.trackNumber }
        let audioEngine = candidates.lazy.compactMap { AudioEngineBridge(track: $0, initialRate: playbackRate) }.first
        if audioEngine == nil && (decoder == nil || !candidates.isEmpty) {
            decoder?.invalidate()
            demuxer.close()
            throw PlaybackLoadError.audioUnavailable
        }
        return PreparedPlayback(
            demuxer: demuxer,
            decoder: decoder,
            audioEngine: audioEngine,
            audioTrackNumber: audioEngine?.track.trackNumber,
            preferredAudioTrackNumber: preferred?.trackNumber
        )
    }

    nonisolated static func preferredAudioTrack(in demuxer: any MediaDemuxer, pref: String) -> DemuxedTrack? {
        let fallback = { demuxer.audioTracks.first(where: { $0.isDefault }) ?? demuxer.audioTracks.first }
        if pref == "System" {
            let sysLang = Locale.current.language.languageCode?.identifier ?? "en"
            let sysName = LanguageHelper.displayName(for: sysLang).lowercased()
            return demuxer.audioTracks.first {
                let name = LanguageHelper.displayName(for: $0.language).lowercased()
                return name == sysName || $0.language?.lowercased() == sysLang
            } ?? fallback()
        } else if pref == "Original" {
            return fallback()
        } else {
            let prefLower = pref.lowercased()
            return demuxer.audioTracks.first {
                let name = LanguageHelper.displayName(for: $0.language).lowercased()
                return name == prefLower || $0.language?.lowercased() == prefLower || ($0.name?.lowercased().contains(prefLower) ?? false)
            } ?? fallback()
        }
    }

    /// Opens and prepares a media file asynchronously; heavy setup never runs on the main actor.
    private var reportedFirstFrameDelivery = false

    @discardableResult
    public func load(url: URL, containerType: ContainerType? = nil) async -> Bool {
        let pref = SettingsManager.shared.defaultAudioLanguage
        let rate = playbackRate
        stopDeferringHeavyTeardown()
        loadToken &+= 1
        let token = loadToken
        resetClockTracker()
        isDemuxerEOF = false
        reportedFirstFrameDelivery = false
        transition(to: .loading)
        currentURL = url

        do {
            let prepared = try await Task.detached(priority: .userInitiated) {
                try Self.prepare(url: url, preferredAudioLanguage: pref, playbackRate: rate, containerType: containerType)
            }.value
            guard token == loadToken else {
                let retired = PlaybackSubsystems(audioEngine: prepared.audioEngine,
                                                 videoDecoder: prepared.decoder,
                                                 demuxer: prepared.demuxer)
                Task.detached(priority: .utility) { retired.teardown() }
                return false
            }
            return install(prepared, url: url)
        } catch {
            guard token == loadToken else { return false }
            transition(to: .error(error.localizedDescription))
            return false
        }
    }

    /// Opens and prepares a media file synchronously (tests and callers that cannot await).
    @discardableResult
    public func loadSync(url: URL) -> Bool {
        let pref = SettingsManager.shared.defaultAudioLanguage
        stop()
        loadToken &+= 1
        resetClockTracker()
        self.isDemuxerEOF = false

        reportedFirstFrameDelivery = false
        transition(to: .loading)
        self.currentURL = url

        do {
            let prepared = try Self.prepare(url: url, preferredAudioLanguage: pref, playbackRate: playbackRate)
            return install(prepared, url: url)
        } catch {
            transition(to: .error(error.localizedDescription))
            return false
        }
    }

    private func install(_ prepared: PreparedPlayback, url: URL) -> Bool {
        if prepared.decoder != nil { prepareRenderer() } else { releaseRenderer() }
        let demuxer = prepared.demuxer

        // Defensive: callers normally stop first, but never let a previous
        // decoder write into the stores that are about to be cleared.
        decoderFrameHandlerGate?.close()
        let decoderGate = DecoderFrameHandlerGate()
        decoderFrameHandlerGate = decoderGate

        // A file load must not inherit decoded frames or seek indexes from the
        // previous file. `updateCapacity` / `setCapacity` early-return when the
        // new file has the same dimensions, so they cannot be relied on to reset
        // this state. Clear it explicitly before installing the new subsystems.
        feederTask?.cancel()
        feederTask = nil
        scrubTask?.cancel()
        scrubTask = nil
        scrubGeneration &+= 1
        frameQueue.reset(forSeek: 0)
        scrubCache.clear()
        scrubCacheGate.setEnabled(false)
        packetChunkBuffer.removeAll()
        renderer?.clearFrame()
        currentTime = 0
        isDemuxerEOF = false
        isScrubbingActive = false
        scrubResiduePending = false
        scrubResumeOnExit = false
        pendingScrubTarget = nil
        resetClockTracker()

        self.demuxer = demuxer
        self.duration = demuxer.duration
        self.videoDecoder = prepared.decoder

        // Resolution-aware scrub cache scaling
        if let decoder = prepared.decoder {
            let videoTrack = decoder.track
            let trackWidth = videoTrack.pixelWidth > 0 ? videoTrack.pixelWidth : videoTrack.displayWidth
            let trackHeight = videoTrack.pixelHeight > 0 ? videoTrack.pixelHeight : videoTrack.displayHeight
            if trackWidth > 0 && trackHeight > 0 {
                scrubCache.updateCapacity(forWidth: trackWidth, height: trackHeight)
            } else if let dims = decoder.videoDimensions, dims.width > 0, dims.height > 0 {
                scrubCache.updateCapacity(forWidth: dims.width, height: dims.height)
            }

            // Frame-rate aware nominal cadence configuration
            let nominalDuration: Double
            if let defaultDur = videoTrack.defaultDurationNs, defaultDur > 0 {
                nominalDuration = Double(defaultDur) / 1_000_000_000.0
            } else if let fps = videoTrack.estimatedFPS, fps > 0 {
                nominalDuration = 1.0 / fps
            } else {
                nominalDuration = 1.0 / 30.0
            }
            self.nominalFrameDuration = nominalDuration
            self.frameQueue.setNominalFrameDuration(nominalDuration)
        }

        let isNetworkOrNAS = url.path.hasPrefix("/Volumes/") || url.scheme == "smb" || url.scheme == "afp" || url.scheme == "nfs"
        let estBitrate = (demuxer.duration > 0 && demuxer.fileSize > 0) ? ((Double(demuxer.fileSize) * 8) / demuxer.duration) : 0.0
        self.frameQueue.configureBuffering(isNetworkOrNAS: isNetworkOrNAS, bitrate: estBitrate)
        self.packetChunkBuffer.setCapacity(isNetworkOrNAS || estBitrate > 30_000_000 ? 256 : 128)

        let q = self.frameQueue
        let cache = self.scrubCache
        let cacheGate = self.scrubCacheGate
        prepared.decoder?.setFrameHandler { frame in
            decoderGate.performIfOpen {
                if cacheGate.isEnabled {
                    cache.updateCapacity(forWidth: CVPixelBufferGetWidth(frame.pixelBuffer), height: CVPixelBufferGetHeight(frame.pixelBuffer))
                    cache.insert(buffer: frame.pixelBuffer, pts: frame.pts)
                }
                q.enqueue(frame)
            }
        }

        self.audioEngine = prepared.audioEngine
        self.activeAudioTrackNumber = prepared.audioTrackNumber
        self.preferredAudioTrackNumber = prepared.preferredAudioTrackNumber
        if let audio = prepared.audioEngine, let trackNumber = prepared.audioTrackNumber {
            routing.updateAudio(engine: audio, trackNumber: trackNumber)
        } else {
            routing.updateAudio(engine: nil, trackNumber: nil)
        }
        self.activeSubtitleTrackNumber = nil
        routing.updateSubtitle(trackNumber: nil)

        transition(to: .paused)
        return true
    }
    
    /// Stops a superseded audio engine without blocking the caller. Used when a
    /// track switch is canceled before the replacement can be installed.
    private nonisolated static func discardAudioEngine(_ engine: AudioEngineBridge?) {
        guard let engine else { return }
        Task.detached(priority: .utility) {
            engine.stop()
        }
    }

    // MARK: - Track Switching
    private(set) var preferredAudioTrackNumber: UInt64?

    var onAudioTrackSelection: ((UInt64, Bool) -> Void)?

    public func selectAudioTrack(trackNumber: UInt64) {
        guard let d = demuxer, let track = d.audioTracks.first(where: { $0.trackNumber == trackNumber }) else { return }

        // Switching back to the track that is still active cancels any in-flight switch.
        if activeAudioTrackNumber == trackNumber {
            pendingAudioTrackNumber = nil
            audioSwitchTask?.cancel()
            audioSwitchTask = nil
            return
        }
        guard pendingAudioTrackNumber != trackNumber else { return }

        let previousTrackNumber = activeAudioTrackNumber
        let previousVolume = audioEngine?.currentVolume ?? 1.0
        pendingAudioTrackNumber = trackNumber

        audioSwitchTask?.cancel()
        // AVAudioEngine setup/start can block for hundreds of milliseconds. Build the
        // replacement engine off the main thread and keep the old one playing until ready.
        audioSwitchTask = Task.detached(priority: .userInitiated) { [weak self] in
            let currentRate = await MainActor.run { [weak self] in self?.playbackRate ?? 1.0 }
            let newEngine = AudioEngineBridge(track: track, initialRate: currentRate)
            guard !Task.isCancelled else {
                Self.discardAudioEngine(newEngine)
                return
            }
            await MainActor.run { [weak self] in
                guard let self else {
                    Self.discardAudioEngine(newEngine)
                    return
                }
                guard self.pendingAudioTrackNumber == trackNumber else {
                    Self.discardAudioEngine(newEngine)
                    return
                }
                self.pendingAudioTrackNumber = nil
                guard let newEngine else {
                    self.activeAudioTrackNumber = previousTrackNumber
                    self.onAudioTrackSelection?(trackNumber, false)
                    return
                }

                newEngine.setVolume(previousVolume)
                let resumeTime = self.currentPlaybackTime()
                let oldEngine = self.audioEngine
                oldEngine?.pause()
                self.audioEngine = newEngine
                self.activeAudioTrackNumber = trackNumber
                self.routing.updateAudio(engine: newEngine, trackNumber: trackNumber)

                // The demuxer reads ahead of the audible position, so the replacement
                // engine would be fed packets from the future and re-anchor the master
                // clock forward (timeline jump). Re-seek so packets resume at the
                // position the listener is actually at; this also positions a switch
                // made while paused for the next play. seek() seeks the new engine too.
                self.seek(to: resumeTime)
                if self.isPlaying {
                    newEngine.play()
                }
                self.onAudioTrackSelection?(trackNumber, true)
                if let oldEngine {
                    Task.detached(priority: .utility) {
                        oldEngine.stop()
                    }
                }
            }
        }
    }

    public func selectSubtitleTrack(trackNumber: UInt64?) {
        self.activeSubtitleTrackNumber = trackNumber
        routing.updateSubtitle(trackNumber: trackNumber)
    }

    public func setPlaybackRate(_ rate: Float) {
        let clamped = max(0.25, min(rate, 4.0))
        let now = CACurrentMediaTime()
        let current = currentPlaybackTime()
        self.playbackRate = clamped
        routing.setProgressAnchor(mediaTime: current, hostTime: now, rate: clamped)
        self.playbackStartPts = current
        self.playbackStartTime = now
        resetClockTracker()
        audioEngine?.setPlaybackRate(clamped)
    }
    
    // MARK: - Playback Control
    
    public func play() {
        guard (state == .paused || state == .idle), let demuxer = demuxer else { return }
        cancelFrameStep()
        let resumeAfterStep = needsSeekAfterFrameStep
        needsSeekAfterFrameStep = false

        let gen = seekToken.next()
        self.isDemuxerEOF = false
        
        let wasScrubbing = isScrubbingActive || scrubResiduePending
        isScrubbingActive = false
        pendingScrubTarget = nil
        // A scrub worker may still own the demuxer for a few milliseconds. Let it
        // finish and hand off to the feeder instead of racing it.
        let scrubInFlight = scrubTask != nil
        scrubResumeOnExit = scrubInFlight
        scrubWakeup?.finish()
        scrubWakeup = nil
        
        if !scrubInFlight && wasScrubbing {
            frameQueue.reset(forSeek: currentTime)
            packetChunkBuffer.removeAll()
            scrubResiduePending = false
        }
        
        isPlaying = true
        scrubCacheGate.setEnabled(false)
        scrubCache.clear()
        playbackStartTime = CACurrentMediaTime()
        playbackStartPts = currentTime
        resetClockTracker()
        audioEngine?.setPlaybackRate(playbackRate)
        audioEngine?.play()
        transition(to: .playing)
        startClockReporting()
        
        if resumeAfterStep {
            seek(to: currentTime)
        } else if !scrubInFlight {
            startFeederTask(demuxer: demuxer, targetSeekTime: nil, generation: gen)
        }
    }
    
    public func pause() {
        guard case .playing = state else { return }
        
        let finalTime = currentPlaybackTime()
        isPlaying = false
        clockReportingTask?.cancel()
        clockReportingTask = nil
        isScrubbingActive = false
        pendingScrubTarget = nil
        scrubResumeOnExit = false
        scrubTask?.cancel()
        scrubTask = nil
        // Invalidate the cancelled worker so its exit callback cannot reset the
        // frame queue after a subsequent resume has already refilled it.
        scrubGeneration &+= 1
        currentTime = min(duration > 0 ? duration : Double.infinity, finalTime)
        audioEngine?.pause()
        feederTask?.cancel()
        feederTask = nil
        transition(to: .paused)
    }
    
    /// Cleanly terminates playback upon reaching stream EOF or container duration.
    public func markPlaybackEnded() {
        guard isPlaying else { return }
        self.isDemuxerEOF = true
        isPlaying = false
        clockReportingTask?.cancel()
        clockReportingTask = nil
        audioEngine?.pause()
        feederTask?.cancel()
        feederTask = nil
        transition(to: .paused)
        onPlaybackEnded?()
    }
    
    public func stop() {
        let subsystems = resetForStop()
        subsystems?.teardown()
    }

    /// Stops playback and tears down decoders/demuxer off the main thread so UI returns instantly.
    public func stopDeferringHeavyTeardown() {
        guard let subsystems = resetForStop() else { return }
        Task.detached(priority: .userInitiated) {
            subsystems.teardown()
        }
    }

    nonisolated private struct PlaybackSubsystems: Sendable {
        let audioEngine: AudioEngineBridge?
        let videoDecoder: VideoToolboxDecoder?
        let demuxer: (any MediaDemuxer)?

        func teardown() {
            let interval = playbackSignposter.beginInterval("Tear Down Native Playback")
            defer { playbackSignposter.endInterval("Tear Down Native Playback", interval) }
            audioEngine?.stop()
            videoDecoder?.invalidate()
            demuxer?.close()
        }
    }

    @discardableResult
    private func resetForStop() -> PlaybackSubsystems? {
        cancelFrameStep()
        needsSeekAfterFrameStep = false
        loadToken &+= 1
        isPlaying = false
        clockReportingTask?.cancel()
        clockReportingTask = nil
        self.isDemuxerEOF = false
        isScrubbingActive = false
        pendingScrubTarget = nil
        scrubResumeOnExit = false
        scrubTask?.cancel()
        scrubTask = nil
        audioSwitchTask?.cancel()
        audioSwitchTask = nil
        pendingAudioTrackNumber = nil
        feederTask?.cancel()
        feederTask = nil
        lastReportedUIClock = -1.0
        resetClockTracker()

        let subsystems = PlaybackSubsystems(audioEngine: audioEngine, videoDecoder: videoDecoder, demuxer: demuxer)
        routing.updateAudio(engine: nil, trackNumber: nil)
        activeAudioTrackNumber = nil
        preferredAudioTrackNumber = nil
        audioEngine = nil
        videoDecoder = nil
        demuxer = nil

        // Block until any in-flight frame callback has finished writing before
        // the shared stores are emptied for a new load.
        decoderFrameHandlerGate?.close()
        decoderFrameHandlerGate = nil

        frameQueue.removeAll()
        scrubCache.clear()
        packetChunkBuffer.removeAll()
        renderer?.clearFrame()
        currentTime = 0
        transition(to: .stopped)

        guard subsystems.audioEngine != nil || subsystems.videoDecoder != nil || subsystems.demuxer != nil else {
            return nil
        }
        return subsystems
    }
    
    func stepFrame(forward: Bool) {
        guard !isPlaying, currentURL != nil, selectedVideoTrack != nil else { return }
        pendingFrameSteps = max(-30, min(30, pendingFrameSteps + (forward ? 1 : -1)))
        startNextFrameStep()
    }

    private func startNextFrameStep() {
        guard frameStepTask == nil, pendingFrameSteps != 0,
              let url = currentURL, let track = selectedVideoTrack else { return }
        let forward = pendingFrameSteps > 0
        pendingFrameSteps += forward ? -1 : 1
        feederTask?.cancel()
        scrubTask?.cancel()
        _ = seekToken.next()
        let shownPTS = renderer?.currentBuffer.flatMap {
            CVBufferCopyAttachment($0, "FramesPTS" as CFString, nil) as? NSNumber
        }?.doubleValue
        let anchor = shownPTS ?? currentTime

        frameStepTask = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) {
                Self.findAdjacentFrame(url: url, track: track, anchor: anchor, forward: forward)
            }
            let frame = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, let self else { return }
            frameStepTask = nil
            guard !isPlaying, currentURL == url else { return }
            guard let frame else {
                pendingFrameSteps = 0
                return
            }
            renderer?.updateFrame(frame.pixelBuffer)
            currentTime = max(0, frame.pts)
            needsSeekAfterFrameStep = true
            onTimeUpdate?(currentTime)
            startNextFrameStep()
        }
    }

    private func cancelFrameStep() {
        frameStepTask?.cancel()
        frameStepTask = nil
        pendingFrameSteps = 0
    }

    // Only one candidate surface is retained. Decode order can differ from presentation order.
    private nonisolated static func findAdjacentFrame(
        url: URL, track: DemuxedTrack, anchor: Double, forward: Bool
    ) -> VideoToolboxDecoder.DecodedVideoFrame? {
        guard anchor.isFinite, let demuxer = try? openDemuxer(url: url, containerType: probeContainerType(at: url))
        else { return nil }
        defer { demuxer.close() }
        let starts = forward ? [anchor, max(0, anchor - 2)] : [max(0, anchor - 0.001), max(0, anchor - 2), max(0, anchor - 10)]
        for start in starts {
            guard !Task.isCancelled else { return nil }
            let best = OSAllocatedUnfairLock<VideoToolboxDecoder.DecodedVideoFrame?>(initialState: nil)
            guard let decoder = VideoToolboxDecoder(track: track, onFrame: { frame in
                guard frame.pts.isFinite, forward ? frame.pts > anchor : frame.pts < anchor else { return }
                best.withLock { candidate in
                    if let current = candidate, forward ? current.pts <= frame.pts : current.pts >= frame.pts { return }
                    candidate = frame
                }
            }) else { return nil }
            demuxer.seek(to: start)
            var laterKeyframes = 0
            var bytes = 0
            var completed = false
            var startedAtKeyframe = false
            for _ in 0..<1_024 {
                guard !Task.isCancelled, bytes < 64 * 1024 * 1024 else { break }
                let nextPacket: DemuxedPacket?
                do {
                    nextPacket = try demuxer.nextPacket()
                } catch {
                    break
                }
                guard let packet = nextPacket else {
                    completed = true
                    break
                }
                bytes += packet.data.count
                guard packet.trackNumber == track.trackNumber else { continue }
                if !startedAtKeyframe {
                    guard packet.isKeyframe else { continue }
                    // An approximate container seek can land after the anchor.
                    // Try an earlier location rather than jumping over unknown frames.
                    guard packet.pts <= anchor || anchor == 0 else { break }
                    startedAtKeyframe = true
                }
                if packet.isKeyframe && packet.pts > anchor {
                    laterKeyframes += 1
                    if laterKeyframes > 1 {
                        completed = true
                        break
                    }
                }
                if !decoder.hasSession && !decoder.bootstrap(from: packet) { continue }
                _ = decoder.decode(packet: packet)
                // Bound decoder output in flight even when a GOP spans many frames.
                decoder.waitForFrames()
            }
            decoder.waitForFrames()
            guard !Task.isCancelled else { return nil }
            if completed, let frame = best.withLock({ $0 }) { return frame }
        }
        return nil
    }

    static let presentationSeekNotification = Notification.Name("frames.nativePresentationSeek")

    /// Seeks to target timestamp with artifact-free GOP preroll decoding and scrub cache lookup.
    public func seek(to time: Double, isScrubbing: Bool = false) {
        cancelFrameStep()
        needsSeekAfterFrameStep = false
        guard let demuxer = demuxer else { return }
        
        let previewVideo = isScrubbing && videoDecoder != nil
        if !previewVideo || !isScrubbingActive {
            NotificationCenter.default.post(name: Self.presentationSeekNotification, object: self)
        }
        let gen = seekToken.next()
        self.isDemuxerEOF = false
        
        // Unconditionally cancel active feeder to eliminate concurrent demuxer reads during scrubbing or seek
        feederTask?.cancel()
        feederTask = nil
        
        if previewVideo {
            scrubCacheGate.setEnabled(true)
            let enteringScrub = !isScrubbingActive
            isScrubbingActive = true
            scrubResiduePending = true
            scrubResumeOnExit = false
            pendingScrubTarget = time
            currentTime = time
            onTimeUpdate?(time)

            // Re-anchor audio as soon as scrubbing begins. Leaving the audio
            // engine pinned to its pre-scrub position made a later replay silent
            // because every packet before `minimumSeekPTS` was discarded.
            if enteringScrub {
                audioEngine?.pause()
                audioEngine?.seek(to: time)
                resetClockTracker()
            }

            // 1. Instant scrub cache check: if frame was recently decoded, display immediately
            if let cached = scrubCache.getFrame(forTargetPTS: time, tolerance: 0.50) ?? scrubCache.nearestFrame(to: time) {
                renderer?.updateFrame(cached.buffer)
            }

            // 2. Continuous dedicated scrubbing loop (coalesces high-frequency slider drag events)
            if scrubTask == nil || scrubWakeup == nil {
                startScrubTask(demuxer: demuxer)
            }
            return
        }

        // Discrete timeline click or explicit seek. Cache population is only useful
        // for the paused single-frame preroll; enabling it for a live seek would make
        // the continuous feeder retain every decoded frame in the scrub cache.
        scrubCacheGate.setEnabled(!isPlaying)
        isScrubbingActive = false
        scrubResiduePending = false
        pendingScrubTarget = nil
        scrubResumeOnExit = false
        scrubTask?.cancel()
        scrubTask = nil
        scrubGeneration &+= 1

        frameQueue.reset(forSeek: time)
        packetChunkBuffer.removeAll()
        videoDecoder?.flush()
        audioEngine?.seek(to: time)
        
        // O(log N) binary search seek in Matroska index (prioritizing video keyframe cues)
        lastReportedUIClock = -1.0
        resetClockTracker()
        mediaGate.lock()
        demuxer.seek(to: time)
        mediaGate.unlock()
        playbackStartTime = CACurrentMediaTime()
        playbackStartPts = time
        currentTime = time
        onTimeUpdate?(time)

        if let cached = scrubCache.getFrame(forTargetPTS: time, tolerance: 0.35) {
            renderer?.updateFrame(cached.buffer)
        }
        
        // Immediately restart feeder loop (continuous if playing, precision GOP preroll if paused/scrubbing)
        if isPlaying {
            startFeederTask(demuxer: demuxer, generation: gen)
        } else if videoDecoder != nil {
            startFeederTask(demuxer: demuxer, targetSeekTime: time, generation: gen)
        }
    }

    /// Drives the scrub worker to an intermediate target during a programmatic
    /// skip so the video visibly traverses the skipped range.
    public func setScrubTarget(_ time: Double) {
        guard isScrubbingActive else { return }
        let clamped = duration > 0 ? max(0.0, min(time, duration)) : max(0.0, time)
        pendingScrubTarget = clamped
        currentTime = clamped
        onTimeUpdate?(clamped)
    }

    /// Ends a scrub gesture without seeking a second time. The scrub worker is
    /// already positioned at the displayed frame; playback hands off from there.
    public func endScrubbing() {
        guard isScrubbingActive || scrubTask != nil else { return }
        isScrubbingActive = false
        pendingScrubTarget = nil
        scrubResumeOnExit = true
        scrubWakeup?.finish()
        scrubWakeup = nil

        // Audio was paused before the gesture started; line it up with the frame on screen.
        audioEngine?.seek(to: currentTime)
        resetClockTracker()
        playbackStartTime = CACurrentMediaTime()
        playbackStartPts = currentTime

        if scrubTask == nil {
            scrubResumeOnExit = false
            frameQueue.reset(forSeek: currentTime)
            packetChunkBuffer.removeAll()
            scrubResiduePending = false
        }
    }

    private func scrubTaskDidExit(generation: Int) {
        guard generation == scrubGeneration else { return }
        scrubTask = nil
        scrubWakeup = nil
        scrubCacheGate.setEnabled(false)
        
        // Sanitize frame queue and packet chunk buffer immediately upon scrub task exit
        frameQueue.reset(forSeek: currentTime)
        packetChunkBuffer.removeAll()
        scrubResiduePending = false
        
        guard scrubResumeOnExit else { return }
        scrubResumeOnExit = false
        guard isPlaying, let demuxer = demuxer else { return }
        startFeederTask(demuxer: demuxer, targetSeekTime: nil, generation: seekToken.next())
    }

    // MARK: - Dedicated Scrubbing Worker (Ultra-Smooth Apple Silicon Native Scrub)

    private func startScrubTask(demuxer: any MediaDemuxer) {
        scrubTask?.cancel()
        scrubGeneration &+= 1
        let generation = scrubGeneration
        
        let decoder = self.videoDecoder
        let cache = self.scrubCache
        let renderer = self.renderer
        let mediaGate = self.mediaGate
        
        let (wakeups, wakeup) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        scrubWakeup = wakeup
        if pendingScrubTarget != nil { wakeup.yield() }

        scrubTask = Task.detached(priority: .userInitiated) { [weak self, weak demuxer] in
            guard let demuxer else { return }

            // Serialize every demux/decode call with the feeder so a cancelled
            // feeder cannot still be using the demuxer or VideoToolbox session.
            func withGate<T>(_ body: () throws -> T) rethrows -> T {
                mediaGate.lock()
                defer { mediaGate.unlock() }
                return try body()
            }

            for await _ in wakeups {
                guard !Task.isCancelled else { break }
                let target = await MainActor.run { [weak self] () -> Double? in
                    guard let self, self.isScrubbingActive, self.scrubGeneration == generation else { return nil }
                    let latest = self.pendingScrubTarget
                    self.pendingScrubTarget = nil
                    return latest
                }
                guard let targetPTS = target else { continue }

                // Jump directly to the nearest keyframe cluster in O(log N) time
                withGate { demuxer.seek(to: targetPTS) }
                
                guard let dec = decoder else { continue }
                
                var packetsRead = 0
                var foundKeyframe = false
                var keyframePTS: Double = targetPTS
                
                // Read until first keyframe in cluster
                while packetsRead < 45 && !Task.isCancelled {
                    let shouldBreak: Bool = autoreleasepool {
                        guard let packet = withGate({ try? demuxer.nextPacket() }) else { return true }
                        packetsRead += 1
                        
                        if packet.trackNumber == dec.track.trackNumber {
                            if packet.isKeyframe {
                                keyframePTS = packet.pts
                                withGate { _ = dec.decode(packet: packet, doNotOutput: false) }
                                foundKeyframe = true
                                return true
                            }
                        }
                        return false
                    }
                    if shouldBreak { break }
                }
                
                guard foundKeyframe, !Task.isCancelled else { continue }
                dec.waitForFrames()
                
                // A new drag position or exact seek may arrive while the decoder drains.
                // Validate and publish on the same actor that accepts those requests.
                let shouldRefine = await MainActor.run { [weak self, keyframePTS] in
                    guard let self, self.isScrubbingActive, self.scrubGeneration == generation,
                          self.pendingScrubTarget == nil else { return false }
                    if let matched = cache.getFrame(forTargetPTS: keyframePTS, tolerance: 1.0)
                        ?? cache.nearestFrame(to: targetPTS) {
                        renderer?.updateFrame(matched.buffer)
                    }
                    return targetPTS > keyframePTS + 0.04
                }
                if shouldRefine {
                    var refinedPackets = 0
                    while refinedPackets < 15 && !Task.isCancelled {
                        let hasInterrupted = await MainActor.run { [weak self] in
                            guard let self else { return true }
                            return !self.isScrubbingActive || self.scrubGeneration != generation || self.pendingScrubTarget != nil
                        }
                        if hasInterrupted { break }
                        let reachedEnd: Bool = autoreleasepool {
                            guard let packet = withGate({ try? demuxer.nextPacket() }) else { return true }
                            refinedPackets += 1
                            if packet.trackNumber == dec.track.trackNumber {
                                withGate { _ = dec.decode(packet: packet, doNotOutput: false) }
                                if packet.pts >= targetPTS + 0.08 { return true }
                            }
                            return false
                        }
                        if reachedEnd { break }
                    }
                    dec.waitForFrames()
                    await MainActor.run { [weak self] in
                        guard let self, self.isScrubbingActive, self.scrubGeneration == generation,
                              self.pendingScrubTarget == nil,
                              let matched = cache.getFrame(forTargetPTS: targetPTS, tolerance: 0.35) else { return }
                        renderer?.updateFrame(matched.buffer)
                    }
                }
                
                await Task.yield()
            }
            await MainActor.run { [weak self] in
                self?.scrubTaskDidExit(generation: generation)
            }
        }
    }
    
    public func setVolume(_ volume: Float) {
        audioEngine?.setVolume(volume)
    }
    
    // MARK: - Frame Delivery for CADisplayLink
    
    /// Called by the 120Hz CADisplayLink to acquire the current frame matching the display cadence.
    public func nextFrameForDisplay() -> CVPixelBuffer? {
        return autoreleasepool {
            let masterClock = isPlaying ? currentPlaybackTime() : currentTime

            guard let (frame, _) = frameQueue.dequeueNext(forMasterClock: masterClock, frameDuration: nominalFrameDuration) else {
                return nil
            }
            
            if !reportedFirstFrameDelivery {
                reportedFirstFrameDelivery = true
                let pixelFormat = CVPixelBufferGetPixelFormatType(frame)
                let surfaceBacked = CVPixelBufferGetIOSurface(frame) != nil
                playbackSignposter.emitEvent("First Native Frame Delivered",
                                             "pixelFormat=\(pixelFormat, privacy: .public) surfaceBacked=\(surfaceBacked, privacy: .public)")
            }
            return frame
        }
    }

    func setVideoSurface(_ id: ObjectIdentifier, visible: Bool) {
        reportsVideoVisibility = true
        if visible {
            visibleVideoSurfaces.insert(id)
        } else {
            visibleVideoSurfaces.remove(id)
        }
    }

    private func startClockReporting() {
        clockReportingTask?.cancel()
        clockReportingTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(50), tolerance: .milliseconds(8))
                } catch {
                    return
                }
                guard let self, self.isPlaying else { return }
                let time = self.currentPlaybackTime()
                if self.reportsVideoVisibility, self.visibleVideoSurfaces.isEmpty,
                   let (frame, _) = self.frameQueue.dequeueNext(forMasterClock: time,
                                                               frameDuration: self.nominalFrameDuration) {
                    self.renderer?.setBufferForDisplay(frame)
                }
                guard abs(time - self.lastReportedUIClock) >= 0.048 else { continue }
                self.lastReportedUIClock = time
                self.currentTime = time
                self.onTimeUpdate?(time)
            }
        }
    }

    func presentationDelay(forPTS pts: Double) -> Double {
        max(0, (pts - currentPlaybackTime()) / Double(playbackRate))
    }

    private func resetClockTracker() {
        lastAudioClock = -1
        lastAudioClockDate = 0
        audioClockStalled = false
        lastClockSourceIsAudio = false
    }

    /// Master clock synchronization: Audio Hardware DAC clock takes precedence, with high-precision monotonic clock fallback.
    private func currentPlaybackTime() -> Double {
        guard isPlaying else { return currentTime }

        let now = CACurrentMediaTime()
        let audioClock = routing.currentAudioEngine?.currentMasterTime ?? -1
        let audioUsable = audioClock > 0.05 && !audioClockStalled

        if audioUsable {
            // The DAC is the master. Adopting it directly is correct even when we
            // were previously on wall time; the wall anchor is only a fallback.
            lastClockSourceIsAudio = true
            if audioClock > lastAudioClock + 0.0005 || audioClock < lastAudioClock - 0.5 {
                // Normal advance, or a jump from a seek / engine swap.
                lastAudioClock = audioClock
                lastAudioClockDate = now
                return audioClock
            }
            if now - lastAudioClockDate > 0.25 {
                // The hardware clock stopped advancing. Latch the stall and hand
                // off to a wall clock anchored at the last valid DAC reading so
                // displayed time does not jump by accumulated oscillator drift.
                audioClockStalled = true
                lastClockSourceIsAudio = false
                playbackStartPts = lastAudioClock > 0 ? lastAudioClock : audioClock
                playbackStartTime = now
                return playbackStartPts
            }
            return audioClock
        }

        // Wall-clock fallback.
        if lastClockSourceIsAudio {
            // First frame after leaving the DAC clock (device switch, underrun,
            // stall): re-anchor so wall time continues from the last good sample
            // instead of a stale anchor frozen at the last play()/seek().
            lastClockSourceIsAudio = false
            let anchor = lastAudioClock > 0 ? lastAudioClock : (audioClock > 0.05 ? audioClock : currentTime)
            playbackStartPts = anchor
            playbackStartTime = now
        }
        return playbackStartPts + (now - playbackStartTime) * Double(playbackRate)
    }
    
    // MARK: - Dedicated Feeder Task
    
    private func startFeederTask(demuxer: any MediaDemuxer, targetSeekTime: Double? = nil, generation: Int) {
        feederTask?.cancel()
        
        let token = self.seekToken
        let decoder = self.videoDecoder
        let routing = self.routing
        let q = self.frameQueue
        let cache = self.scrubCache
        let packetBuffer = self.packetChunkBuffer
        let renderer = self.renderer
        let isSingleSeek = (targetSeekTime != nil)
        let targetPTS = targetSeekTime ?? 0.0
        let onSubCue = self.onSubtitleCue
        let mediaGate = self.mediaGate
        let currentURL = self.currentURL
        let isNetworkSource = currentURL?.path.hasPrefix("/Volumes/") == true
            || ["smb", "afp", "nfs"].contains(currentURL?.scheme?.lowercased() ?? "")
        
        let controller = FeederTaskController(generation: generation)
        self.feederTask = controller
        
        q.onHeadroomAvailable = { [weak controller] in
            controller?.signalHeadroom()
        }
        
        let demuxerEOF = self.demuxerEOF
        routing.setProgressAnchor(mediaTime: playbackStartPts, hostTime: playbackStartTime, rate: playbackRate)
        feederQueue.async { [weak self, weak demuxer] in
            _ = pthread_set_qos_class_np(pthread_self(), QOS_CLASS_UTILITY, 0)
            guard let demuxer = demuxer else { return }
            
            func isCurrentGen() -> Bool {
                return token.isCurrent(generation) && !controller.isCancelled
            }

            func withGate<T>(_ body: () throws -> T) rethrows -> T {
                mediaGate.lock()
                defer { mediaGate.unlock() }
                return try body()
            }
            
            // Mode A: Precision Seek Preroll (Decodes keyframe and intermediate frames up to target PTS)
            if isSingleSeek {
                var packetsRead = 0
                let maxPackets = 450
                var targetFrameFound = false
                var videoKeyframesDecoded = 0
                
                while isCurrentGen() && !targetFrameFound && packetsRead < maxPackets {
                    autoreleasepool {
                        guard let packet = withGate({ try? demuxer.nextPacket() }) else {
                            targetFrameFound = true
                            return
                        }
                        packetsRead += 1
                        
                        if let dec = decoder, packet.trackNumber == dec.track.trackNumber {
                            if packet.isKeyframe {
                                videoKeyframesDecoded += 1
                                packetBuffer.recordGOP(keyframePTS: packet.pts, fileOffset: packet.fileOffset)
                                if videoKeyframesDecoded > 1 {
                                    targetFrameFound = true
                                    return
                                }
                            }

                            // Decode frame normally so VideoToolbox ASIC populates reference frames and decoded image
                            withGate { _ = dec.decode(packet: packet, doNotOutput: false) }
                            
                            // Continue decoding until we pass the target PTS with sufficient margin to resolve any B-frame forward references
                            if packet.pts >= targetPTS + 0.12 {
                                targetFrameFound = true
                            }
                        } else if let subNum = routing.activeSubtitleTrackNumber, packet.trackNumber == subNum {
                            if let text = String(data: packet.data, encoding: .utf8) {
                                let clean = SubtitleParser.cleanSubtitleCueText(text)
                                if !clean.isEmpty {
                                    let dur = (packet.duration ?? 0) > 0 ? (packet.duration ?? 0) : 3.0
                                    let cue = SubtitleCue(startTime: packet.pts, endTime: packet.pts + dur, text: clean)
                                    if let onSubCue = onSubCue {
                                        Task { @MainActor in
                                            guard token.isCurrent(generation), !controller.isCancelled else { return }
                                            onSubCue(subNum, cue)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                
                guard isCurrentGen() else { return }
                decoder?.waitForFrames()
                
                Task { @MainActor in
                    // Decoder wait can overlap a later seek. Commit both cache and
                    // renderer updates on the same actor that changes the generation.
                    guard token.isCurrent(generation), !controller.isCancelled else { return }
                    if let matched = cache.getFrame(forTargetPTS: targetPTS, tolerance: 0.35) {
                        renderer?.updateFrame(matched.buffer)
                    } else if let candidate = q.frameClosest(to: targetPTS) {
                        cache.insert(buffer: candidate.buffer, pts: candidate.pts)
                        renderer?.updateFrame(candidate.buffer)
                    } else if let nearest = cache.nearestFrame(to: targetPTS) {
                        renderer?.updateFrame(nearest.buffer)
                    } else if let first = q.firstFrame() {
                        renderer?.updateFrame(first)
                    }
                }
                return
            }
            
            // Mode B: Continuous Streaming Playback with Chunked Packet Prefetching & Backpressure
            var consecutiveTransientErrors = 0
            let maxTransientRetries = isNetworkSource ? 10 : 3
            let transientRetryDelayMs = isNetworkSource ? 100 : 25
            var eofDrainCompleted = false
            var pendingAudioPacket: DemuxedPacket?

            // Queue occupancy reflects completed frames only. Limit outstanding
            // asynchronous submissions so a fast reader cannot outrun that budget.
            var submissionsSinceDrain = 0
            func submitVideo(_ packet: DemuxedPacket, to decoder: VideoToolboxDecoder) {
                withGate {
                    guard isCurrentGen() else { return }
                    if decoder.decode(packet: packet) {
                        submissionsSinceDrain += 1
                        if submissionsSinceDrain == 8 {
                            decoder.waitForFrames()
                            submissionsSinceDrain = 0
                        }
                    }
                }
            }

            while isCurrentGen() {
                let videoBuffered = q.isAtFeederLimit
                let activeAudio = routing.currentAudioEngine
                // Preserve compressed decode order if audio is interleaved
                // behind video. Dropping an older packet can lose a reference
                // frame, corrupting playback until the next keyframe.
                if videoBuffered && packetBuffer.isAtFeederLimit {
                    controller.waitForHeadroom(timeoutMs: 250)
                    continue
                }

                guard isCurrentGen() else { break }

                if let packet = pendingAudioPacket {
                    if let activeAudio, packet.trackNumber == routing.activeAudioTrackNumber {
                        if (decoder == nil || videoBuffered) && !activeAudio.hasBufferHeadroom {
                            activeAudio.notifyOnNextBufferCompletion { [weak controller] in
                                controller?.signalHeadroom()
                            }
                            if !activeAudio.hasBufferHeadroom {
                                // Periodic fallback for devices that stop reporting completions.
                                controller.waitForHeadroom(timeoutMs: 100)
                            }
                            continue
                        }
                        activeAudio.process(packet: packet)
                    }
                    pendingAudioPacket = nil
                    continue
                }

                var shouldSleepAfterEOF = false
                var readError: String?
                autoreleasepool {
                    // 1. Prioritize deferred video packets if video queue has headroom:
                    // If video has drained below maxCount, decode the next packet from packetBuffer
                    if !videoBuffered, let deferredPacket = packetBuffer.dequeue() {
                        if let dec = decoder {
                            submitVideo(deferredPacket, to: dec)
                        }
                        return
                    }

                    // 2. Read next packet from container. `nil` is a definitive end of
                    // stream; a thrown error is treated as transient and retried so a
                    // momentary network-volume read failure does not end playback.
                    do {
                        guard let packet = try withGate({ try demuxer.nextPacket() }) else {
                            demuxerEOF.withLock { $0 = true }
                            shouldSleepAfterEOF = true
                            return
                        }

                        // Route packet to hardware video decoder or native audio translation engine
                        let activeAudioNum = routing.activeAudioTrackNumber
                        let activeSubNum = routing.activeSubtitleTrackNumber

                        if let dec = decoder, packet.trackNumber == dec.track.trackNumber {
                            if packet.isKeyframe {
                                packetBuffer.recordGOP(keyframePTS: packet.pts, fileOffset: packet.fileOffset)
                            }
                            // Backpressure: If video is already buffered, defer video decode to prevent
                            // uncompressed CVPixelBuffer memory leak while waiting for audio packets.
                            if videoBuffered {
                                packetBuffer.enqueue(packet)
                            } else {
                                submitVideo(packet, to: dec)
                            }
                        } else if let a = activeAudio, packet.trackNumber == activeAudioNum {
                            // If video needs data, preserve progress through interleaved audio.
                            if (decoder == nil || videoBuffered) && !a.hasBufferHeadroom {
                                pendingAudioPacket = packet
                            } else {
                                a.process(packet: packet)
                            }
                        } else if let subNum = activeSubNum, packet.trackNumber == subNum {
                            if let text = String(data: packet.data, encoding: .utf8) {
                                let clean = SubtitleParser.cleanSubtitleCueText(text)
                                if !clean.isEmpty {
                                    let dur = (packet.duration ?? 0) > 0 ? (packet.duration ?? 0) : 3.0
                                    let cue = SubtitleCue(startTime: packet.pts, endTime: packet.pts + dur, text: clean)
                                    if let onSubCue = onSubCue {
                                        Task { @MainActor in
                                            guard token.isCurrent(generation), !controller.isCancelled else { return }
                                            onSubCue(subNum, cue)
                                        }
                                    }
                                }
                            }
                        }
                    } catch {
                        readError = error.localizedDescription
                    }
                }

                if let readError {
                    consecutiveTransientErrors += 1
                    if consecutiveTransientErrors <= maxTransientRetries {
                        controller.waitForHeadroom(timeoutMs: transientRetryDelayMs)
                        continue
                    }
                    Task { @MainActor [weak self] in
                        guard let self, token.isCurrent(generation), !controller.isCancelled else { return }
                        self.stopDeferringHeavyTeardown()
                        self.transition(to: .error("Frames couldn’t continue reading this file. \(readError)"))
                    }
                    break
                } else {
                    consecutiveTransientErrors = 0
                }

                if shouldSleepAfterEOF {
                    // VideoToolbox decoding is asynchronous. Drain in-flight frames
                    // once before deciding the frame queue is empty, otherwise the
                    // final frames of the file are dropped.
                    if packetBuffer.isEmpty && !eofDrainCompleted {
                        decoder?.waitForFrames()
                        eofDrainCompleted = true
                    }
                    if eofDrainCompleted && q.count == 0 {
                        let fallbackTime = routing.estimatedMediaTime(at: CACurrentMediaTime())
                        if activeAudio?.hasPendingPlayback(at: fallbackTime) != true {
                            Task { @MainActor [weak self] in
                                guard token.isCurrent(generation), !controller.isCancelled else { return }
                                self?.markPlaybackEnded()
                            }
                            break
                        }
                    }
                    controller.waitForHeadroom(timeoutMs: 30)
                }
            }
        }
    }
    
    private func transition(to newState: PlaybackState) {
        self.state = newState
        onStateChange?(newState)
    }
}
