//
//  AudioEngineBridge.swift
//  frames
//
//  Bit-perfect low-latency CoreAudio engine powered by AVAudioEngine,
//  AudioConverter, and hardware-coupled DAC sample clock synchronization.
//

import Foundation
import AVFoundation
import AudioToolbox

nonisolated struct ScheduledAudioBuffers {
    private(set) var generation: UInt64 = 0
    private(set) var count = 0

    mutating func register() -> UInt64 {
        count += 1
        return generation
    }

    @discardableResult
    mutating func complete(generation: UInt64) -> Bool {
        guard generation == self.generation, count > 0 else { return false }
        count -= 1
        return true
    }

    mutating func invalidate() {
        generation &+= 1
        count = 0
    }
}

nonisolated public final class AudioEngineBridge: @unchecked Sendable {
    
    // MARK: - Properties
    
    private let audioEngine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let timePitchNode = AVAudioUnitTimePitch()
    private let decoder: NativeAudioDecoder?
    private var playbackRate: Float = 1.0
    
    public let track: DemuxedTrack
    public let sampleRate: Double
    public let channels: Int
    
    public let outputFormat: AVAudioFormat
    private var isPlaying = false
    private var playbackRequested = false
    private var playbackGeneration = 0
    private let outputQueue = DispatchQueue(label: "frames.audio.output", qos: .userInitiated)
    private let lock = NSLock()
    // Completion handlers must not take `lock`: playerNode.stop() drains them while `lock` is held.
    private let counterLock = NSLock()
    
    // Hardware Master Clock State
    private var anchorSampleTime: AVAudioFramePosition = 0
    private var anchorPts: Double = 0
    private var lastReportedTime: Double = 0
    private var hasAnchored = false
    private var hasScheduledFirstBuffer = false
    private var minimumSeekPTS: Double = 0.0
    private var scheduledBuffers = ScheduledAudioBuffers()
    private var onNextBufferCompletion: (@Sendable () -> Void)?
    private var outputFailed = false
    private var lastScheduledPTS: Double = 0.0
    private var cachedMasterTime: Double = -1
    private var cachedMasterTimeDate: CFAbsoluteTime = 0
    private var configurationObserver: NSObjectProtocol?
    
    // MARK: - Lifecycle
    
    public convenience init?(track: DemuxedTrack, initialRate: Float = 1.0) {
        guard track.isAudio, let decoder = NativeAudioDecoder(track: track) else { return nil }
        self.init(track: track, outputFormat: decoder.outputFormat, decoder: decoder, initialRate: initialRate)
    }

    /// Opens a PCM sink for a track whose packets are decoded by the caller.
    public convenience init?(track: DemuxedTrack, outputFormat: AVAudioFormat, initialRate: Float = 1.0) {
        self.init(track: track, outputFormat: outputFormat, decoder: nil, initialRate: initialRate)
    }

    private init?(track: DemuxedTrack, outputFormat: AVAudioFormat,
                  decoder: NativeAudioDecoder?, initialRate: Float) {
        guard track.isAudio, outputFormat.sampleRate.isFinite,
              outputFormat.sampleRate > 0, outputFormat.channelCount > 0,
              outputFormat.commonFormat != .otherFormat else { return nil }
        self.track = track
        self.outputFormat = outputFormat
        self.sampleRate = outputFormat.sampleRate
        self.channels = Int(outputFormat.channelCount)
        self.decoder = decoder
        self.playbackRate = max(0.25, min(initialRate, 4.0))

        do {
            try setupAudioEngine()
        } catch {
            return nil
        }
    }

    deinit {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
        // The last owner can release the bridge on outputQueue itself.
        playerNode.stop()
        audioEngine.stop()
    }

    func observeOutputConfigurationChanges(_ handler: @escaping @Sendable (AudioEngineBridge) -> Void) {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: audioEngine, queue: nil
        ) { [weak self] _ in
            if let self { handler(self) }
        }
    }

    private func setupAudioEngine() throws {
        audioEngine.attach(playerNode)
        audioEngine.attach(timePitchNode)
        try audioEngine.connectNode(playerNode, to: timePitchNode, format: outputFormat)
        try audioEngine.connectNode(timePitchNode, to: audioEngine.mainMixerNode, format: outputFormat)
        playerNode.volume = 1.0
        timePitchNode.rate = playbackRate
        timePitchNode.pitch = 0.0
        timePitchNode.overlap = 8.0
        timePitchNode.bypass = (abs(playbackRate - 1.0) < 0.001)
        audioEngine.mainMixerNode.outputVolume = 1.0
        
        audioEngine.prepare()
    }
    
    // MARK: - Packet Processing & Decoding
    
    /// Translates an elementary demuxed packet into uncompressed PCM and schedules it for DAC playback.
    public func process(packet: DemuxedPacket) {
        autoreleasepool {
            guard let decoder, let pcm = decoder.decode(packet: packet),
                  let pts = decoder.presentationTime(for: packet, trimming: pcm) else { return }
            scheduleBuffer(pcm, pts: pts)
        }
    }
    
    private func startPlayerNode() {
        do {
            try playerNode.playAudio()
            isPlaying = true
        } catch {
            isPlaying = false
        }
    }
    
    // MARK: - Playback Controls
    
    public func play() {
        lock.lock()
        defer { lock.unlock() }

        guard !playbackRequested else { return }
        playbackRequested = true
        outputFailed = false
        playbackGeneration &+= 1
        let generation = playbackGeneration
        outputQueue.async { [weak self] in
            self?.startOutput(for: generation)
        }
    }

    private func startOutput(for generation: Int) {
        lock.lock()
        let isCurrent = playbackRequested && playbackGeneration == generation
        lock.unlock()
        guard isCurrent else { return }

        let wasRunning = audioEngine.isRunning
        do {
            if !wasRunning { try audioEngine.start() }
        } catch {
            lock.lock()
            if playbackGeneration == generation {
                playbackRequested = false
                outputFailed = true
            }
            lock.unlock()
            return
        }

        lock.lock()
        if playbackRequested && playbackGeneration == generation {
            startPlayerNode()
            if !isPlaying {
                playbackRequested = false
                outputFailed = true
            }
            lock.unlock()
        } else {
            // A pause/stop may have arrived while the device was starting.
            lock.unlock()
            if !wasRunning { audioEngine.pause() }
        }
    }

    public func pause() {
        lock.lock()
        defer { lock.unlock() }

        playbackRequested = false
        playbackGeneration &+= 1
        let generation = playbackGeneration
        if isPlaying {
            playerNode.pause()
            isPlaying = false
            anchorPts = lastReportedTime
            hasAnchored = false
            cachedMasterTimeDate = 0
        }
        outputQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let shouldPause = self.playbackGeneration == generation
            self.lock.unlock()
            if shouldPause { self.audioEngine.pause() }
        }
    }

    public func stop() {
        lock.lock()
        playbackRequested = false
        playbackGeneration &+= 1
        isPlaying = false
        // Enqueue before unlocking so a concurrent play queues behind the stop.
        let stopWork = DispatchWorkItem { [self] in
            lock.lock()
            defer { lock.unlock() }
            invalidateScheduledBuffers()
            playerNode.stop()
            audioEngine.stop()
            anchorPts = 0
            anchorSampleTime = 0
            lastReportedTime = 0
            hasAnchored = false
            hasScheduledFirstBuffer = false
            minimumSeekPTS = 0
            lastScheduledPTS = 0
            cachedMasterTimeDate = 0
        }
        outputQueue.async(execute: stopWork)
        lock.unlock()
    }

    public func setVolume(_ volume: Float) {
        playerNode.volume = max(0.0, min(volume, 1.0))
    }

    public var currentVolume: Float {
        return playerNode.volume
    }

    public func setPlaybackRate(_ rate: Float) {
        lock.lock()
        defer { lock.unlock() }
        let clamped = max(0.25, min(rate, 4.0))
        playbackRate = clamped
        timePitchNode.rate = clamped
        timePitchNode.pitch = 0.0
        timePitchNode.overlap = 8.0
        timePitchNode.bypass = (abs(clamped - 1.0) < 0.001)
        
        // Re-anchor clock cleanly to current playback time so future elapsed calculations scale from here
        if isPlaying,
           let nodeTime = playerNode.lastRenderTime,
           let playerTime = playerNode.playerTime(forNodeTime: nodeTime),
           playerTime.sampleRate > 0 {
            let current = calculateMasterTimeLocked(playerTime: playerTime)
            anchorPts = current
            anchorSampleTime = playerTime.sampleTime
            lastReportedTime = current
            hasAnchored = true
        } else {
            if lastReportedTime > 0 {
                anchorPts = lastReportedTime
            }
            anchorSampleTime = 0
            hasAnchored = false
        }
    }
    
    public func seek(to pts: Double) {
        lock.lock()
        defer { lock.unlock() }
        
        resetPlayerLocked(to: pts)
    }

    private func resetPlayerLocked(to pts: Double) {
        invalidateScheduledBuffers()
        playerNode.stop()
        decoder?.reset()
        timePitchNode.reset()
        timePitchNode.rate = playbackRate
        timePitchNode.pitch = 0.0
        timePitchNode.overlap = 8.0
        timePitchNode.bypass = (abs(playbackRate - 1.0) < 0.001)
        anchorPts = pts
        anchorSampleTime = 0
        lastReportedTime = pts
        lastScheduledPTS = pts
        hasAnchored = false
        hasScheduledFirstBuffer = false
        minimumSeekPTS = max(0, track.isOpus && track.seekPreRollNs > 0 ? pts : pts - 0.035)
        cachedMasterTimeDate = 0
        
        if isPlaying {
            startPlayerNode()
        }
    }
    
    private func invalidateScheduledBuffers() {
        counterLock.lock()
        scheduledBuffers.invalidate()
        let wake = onNextBufferCompletion
        onNextBufferCompletion = nil
        counterLock.unlock()
        wake?()
    }

    func notifyOnNextBufferCompletion(_ wake: @escaping @Sendable () -> Void) {
        counterLock.lock()
        defer { counterLock.unlock() }
        onNextBufferCompletion = wake
    }

    // MARK: - Buffer Scheduling
    
    static func trimPreroll(_ pcm: AVAudioPCMBuffer, pts: Double, minimumPTS: Double) -> Double? {
        let rate = pcm.format.sampleRate
        let frames = Int(pcm.frameLength)
        let offset = (minimumPTS - pts) * rate
        if offset <= 0 { return pts }
        // Quantize tiny floating-point errors before moving to the next sample.
        let trim = (offset - 1e-8).rounded(.up)
        guard trim.isFinite, trim < Double(frames), let channels = pcm.floatChannelData else { return nil }
        let firstFrame = max(0, Int(trim))
        let remaining = frames - firstFrame
        for channel in 0..<Int(pcm.format.channelCount) {
            memmove(channels[channel], channels[channel] + firstFrame, remaining * MemoryLayout<Float>.stride)
        }
        pcm.frameLength = AVAudioFrameCount(remaining)
        return max(minimumPTS, pts + Double(firstFrame) / rate)
    }

    /// Uses the negotiated PCM format (including channel layout) and first-sample PTS.
    public func scheduleBuffer(_ pcmBuffer: AVAudioPCMBuffer, pts presentationTime: Double, discontinuity: Bool = false) {
        var pts = presentationTime
        guard pts.isFinite, pcmBuffer.frameLength > 0, pcmBuffer.format == outputFormat else { return }
        lock.lock()
        guard !outputFailed else {
            lock.unlock()
            return
        }
        if discontinuity { resetPlayerLocked(to: pts) }
        // Guard against pre-seek audio packets from earlier in the cluster
        if pts < minimumSeekPTS {
            guard track.isOpus, track.seekPreRollNs > 0,
                  let trimmedPTS = Self.trimPreroll(pcmBuffer, pts: pts, minimumPTS: minimumSeekPTS) else {
                lock.unlock()
                return
            }
            pts = trimmedPTS
        }
        if !hasScheduledFirstBuffer {
            anchorPts = pts
            lastReportedTime = pts
            hasScheduledFirstBuffer = true
            hasAnchored = false
        }
        counterLock.lock()
        let generation = scheduledBuffers.register()
        counterLock.unlock()
        let bufDur = pcmBuffer.format.sampleRate > 0 ? (Double(pcmBuffer.frameLength) / pcmBuffer.format.sampleRate) : 0.0
        lastScheduledPTS = max(lastScheduledPTS, pts + bufDur)

        // Keep scheduling serialized with stop()/seek() and track in-flight buffers
        playerNode.scheduleBuffer(pcmBuffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            guard let self = self else { return }
            self.counterLock.lock()
            let completed = self.scheduledBuffers.complete(generation: generation)
            let wake = completed ? self.onNextBufferCompletion : nil
            if completed { self.onNextBufferCompletion = nil }
            self.counterLock.unlock()
            wake?()
        }
        lock.unlock()
    }

    var schedulingGeneration: UInt64 {
        counterLock.lock()
        defer { counterLock.unlock() }
        return scheduledBuffers.generation
    }

    func hasPendingPlayback(at mediaTime: Double) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        counterLock.lock()
        defer { counterLock.unlock() }
        // Some devices never report the final played-back completion after
        // underrun. Give the output a grace period past its scheduled tail.
        return !outputFailed && scheduledBuffers.count > 0 && mediaTime < lastScheduledPTS + 1
    }

    /// Throttling predicate to prevent runaway audio decoding and excessive memory footprint.
    public var hasBufferHeadroom: Bool {
        lock.lock()
        let current = isPlaying ? (lastReportedTime > 0 ? lastReportedTime : anchorPts) : anchorPts
        let scheduled = lastScheduledPTS
        let failed = outputFailed
        let rateScale = Double(playbackRate)
        counterLock.lock()
        let count = scheduledBuffers.count
        counterLock.unlock()
        lock.unlock()
        let targetAhead = max(1.5, 1.5 * rateScale)
        let minBuffers = max(4, Int(ceil(4.0 * rateScale)))
        return failed || scheduled < (current + targetAhead) || count < minBuffers
    }
    
    // MARK: - Master Clock Synchronization

    private func calculateMasterTimeLocked(playerTime: AVAudioTime) -> Double {
        if !hasAnchored {
            anchorSampleTime = playerTime.sampleTime
            hasAnchored = true
        }
        let elapsedSamples = max(0, playerTime.sampleTime - anchorSampleTime)
        let elapsedSeconds = Double(elapsedSamples) / playerTime.sampleRate
        let current = max(0.0, anchorPts + elapsedSeconds)
        return current
    }
    
    /// Returns the true monotonic nanosecond-accurate hardware clock time (in seconds).
    public var currentMasterTime: Double {
        lock.lock()
        defer { lock.unlock() }

        let now = ProcessInfo.processInfo.systemUptime
        if now - cachedMasterTimeDate < 0.008 {
            return cachedMasterTime
        }

        guard isPlaying else {
            cachedMasterTime = lastReportedTime
            cachedMasterTimeDate = now
            return lastReportedTime
        }
        
        if let nodeTime = playerNode.lastRenderTime,
           let playerTime = playerNode.playerTime(forNodeTime: nodeTime),
           playerTime.sampleRate > 0 {
            let current = calculateMasterTimeLocked(playerTime: playerTime)
            lastReportedTime = current
            cachedMasterTime = current
            cachedMasterTimeDate = now
            return current
        }
        
        // No render clock yet (device switch / unsupported stream). Report invalid
        // so the pipeline falls back to wall-clock timing instead of freezing.
        cachedMasterTime = -1
        cachedMasterTimeDate = now
        return -1
    }
}
