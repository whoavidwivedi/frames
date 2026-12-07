import Foundation
import AVFoundation
import Combine
import CoreMedia
import CoreVideo
import ImageIO
import MediaPlayer
import SwiftUI
import VideoToolbox

struct AudioNowPlayingMetadata: Equatable {
    var title: String?
    var artist: String?
    var album: String?
    var artwork: MPMediaItemArtwork?
}

// MARK: - Isolated High-Frequency Playback Clock Store
/// Decouples high-frequency presentation clock updates from VideoPlayerEngine
/// to isolate main-thread SwiftUI view invalidations from top-level UI hierarchies.
@MainActor
@Observable
public final class PlaybackClockStore {
    public var currentTime: Double = 0.0
    public var duration: Double = 0.0
    public var isPlaying: Bool = false
    public var isScrubbing: Bool = false

    public init(currentTime: Double = 0.0, duration: Double = 0.0, isPlaying: Bool = false, isScrubbing: Bool = false) {
        self.currentTime = currentTime
        self.duration = duration
        self.isPlaying = isPlaying
        self.isScrubbing = isScrubbing
    }

    public func update(currentTime: Double) {
        if abs(self.currentTime - currentTime) >= 0.001 {
            self.currentTime = currentTime
        }
    }

    public var formattedCurrentTime: String {
        TimeFormatting.format(seconds: currentTime)
    }

    public var formattedDuration: String {
        TimeFormatting.format(seconds: duration)
    }
}

@MainActor
@Observable
public final class VideoPlayerEngine {
    // MARK: - Core Playback State
    public let clockStore = PlaybackClockStore()
    public private(set) var player: AVPlayer = AVPlayer()
    public private(set) var currentURL: URL?
    public var isPlaying: Bool = false {
        didSet {
            clockStore.isPlaying = isPlaying
        }
    }
    public var isBuffering: Bool = false
    public var hasEnded: Bool = false
    public var onPlaybackEnded: (() -> Void)?

    @ObservationIgnored
    private var _currentTime: Double = 0.0
    private(set) var playbackPositionRevision: UInt64 = 0

    public var currentTime: Double {
        get {
            _currentTime
        }
        set {
            let positionChangedWhilePaused = !isPlaying && _currentTime != newValue
            _currentTime = newValue
            clockStore.update(currentTime: newValue)
            if positionChangedWhilePaused { playbackPositionRevision &+= 1 }
        }
    }

    @ObservationIgnored
    public var lastSyncTime: Double = 0.0
    @ObservationIgnored
    public var lastSyncDate: Date = Date()
    public var duration: Double = 0.0 {
        didSet {
            clockStore.duration = duration
        }
    }
    public var volume: Float = 1.0 {
        didSet {
            let clamped = min(max(volume, 0.0), 1.0)
            player.volume = isMuted ? 0.0 : clamped
            if isNativePipelineActive {
                nativePipeline.setVolume(isMuted ? 0.0 : clamped)
            }
            volumeHUDToken &+= 1
        }
    }
    public var isMuted: Bool = false {
        didSet {
            player.isMuted = isMuted
            let clamped = isMuted ? 0.0 : min(max(volume, 0.0), 1.0)
            player.volume = clamped
            if isNativePipelineActive {
                nativePipeline.setVolume(clamped)
            }
            volumeHUDToken &+= 1
        }
    }
    /// Bumped on every volume or mute change so the transient top-right readout can re-show.
    public var volumeHUDToken: Int = 0
    /// Bumped on every skip so the transient skip readout can re-show.
    public var skipHUDToken: Int = 0
    /// Bumped when the user asks to see watched/total time.
    public var timeHUDToken: Int = 0
    /// Signed delta (seconds) of the most recent skip, for the transient readout.
    public var lastSkipDelta: Double = 0
    var presentationFrameRate: Float {
        let sourceRate = metadata.frameRate > 0 ? metadata.frameRate : 60
        return sourceRate * max(0.25, min(playbackRate, 4))
    }

    public var playbackRate: Float = 1.0 {
        didSet {
            guard oldValue != playbackRate else { return }
            let clamped = max(0.25, min(playbackRate, 4.0))
            player.defaultRate = clamped
            if isPlaying && !isNativePipelineActive {
                player.rate = clamped
            }
            lastSyncTime = currentTime
            lastSyncDate = Date()
            displayTime = currentTime
            if isNativePipelineActive {
                nativePipeline.setPlaybackRate(clamped)
            }
        }
    }
    // MARK: - Metadata & Hardware
    public var metadata: VideoMetadata = VideoMetadata()
    private(set) var audioNowPlayingMetadata = AudioNowPlayingMetadata()

    struct Chapter: Identifiable {
        let id: Int
        let title: String
        let startTime: Double
    }

    private(set) var chapters: [Chapter] = []

    // MARK: - Audio & Subtitle Tracks
    public var availableAudioTracks: [AudioTrack] = []
    public var selectedAudioTrack: AudioTrack?

    public var availableSubtitleTracks: [SubtitleTrack] = [SubtitleTrack.off]
    @ObservationIgnored private var subtitlePrefixEndTimes: [Double]?
    public var selectedSubtitleTrack: SubtitleTrack = SubtitleTrack.off {
        didSet { subtitlePrefixEndTimes = nil }
    }
    public var activeSubtitleText: String = ""
    public var subtitleDelay: Double = 0.0 // in seconds
    public var subtitleFontSize: CGFloat = CGFloat(SettingsManager.shared.subtitleFontSize) {
        didSet {
            SettingsManager.shared.subtitleFontSize = Double(subtitleFontSize)
        }
    }

    // MARK: - UI Interaction State
    @ObservationIgnored var timelineHasKeyboardFocus = false
    public var isScrubbing: Bool = false {
        didSet {
            clockStore.isScrubbing = isScrubbing
        }
    }
    public var controlsVisible: Bool = true
    public var isFullscreen: Bool = false
    public var activeInspectorSheet: InspectorSheet? = nil

    /// The system layer's displayed frame when available, with the renderer's
    /// retained picture as the fallback for Metal or a detached surface.
    public var currentFrameBuffer: CVPixelBuffer? {
        guard isNativePipelineActive else { return nil }
        return nativePipeline.displayedFrameBuffer ?? nativePipeline.renderer?.currentBuffer
    }

    func captureSnapshot() async {
        guard let url = currentURL else { return }
        let generation = loadGeneration
        let title = url.deletingPathExtension().lastPathComponent
        do {
            let metadata: FrameCaptureEngine.SnapshotMetadata
            if isNativePipelineActive {
                let frame = currentFrameBuffer
                let frameTime = frame.flatMap {
                    CVBufferCopyAttachment($0, "FramesPTS" as CFString, nil) as? NSNumber
                }?.doubleValue
                metadata = try FrameCaptureEngine.shared.saveFrame(
                    pixelBuffer: frame, videoTitle: title,
                    timestampSeconds: frameTime.flatMap { $0.isFinite ? $0 : nil } ?? currentTime
                )
            } else {
                guard let item = player.currentItem, item.status == .readyToPlay else {
                    throw FrameCaptureEngine.CaptureError.frameUnavailable
                }
                let requestedTime = item.currentTime()
                guard requestedTime.isNumeric else { throw FrameCaptureEngine.CaptureError.frameUnavailable }
                let generator = AVAssetImageGenerator(asset: item.asset)
                generator.appliesPreferredTrackTransform = true
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = .zero
                let (image, actualTime) = try await generator.image(at: requestedTime)
                guard loadGeneration == generation, player.currentItem === item else { return }
                metadata = try FrameCaptureEngine.shared.saveImage(
                    image, videoTitle: title, timestampSeconds: actualTime.seconds
                )
            }
            NotificationCenter.default.post(
                name: Notification.Name("FramesSnapshotCapturedNotification"), object: metadata
            )
        } catch {
            guard loadGeneration == generation else { return }
            NotificationCenter.default.post(name: .snapshotFailedNotification, object: error.localizedDescription)
        }
    }

    // MARK: - Native Metal & Demuxer Pipeline (Zero-Copy Apple Silicon)
    public let nativePipeline = PlaybackPipeline()
    public private(set) var isNativePipelineActive: Bool = false
    public private(set) var isAudioOnly = false
    public private(set) var playbackError: String?
    private struct InterruptedRead {
        let container: PlaybackPipeline.ContainerType
        let position: Double
        let audioTrackNumber: UInt64?
        let subtitle: SubtitleTrack
    }
    private var interruptedRead: InterruptedRead?
    var canRetryInterruptedRead: Bool { interruptedRead != nil && playbackError != nil }

    public enum InspectorSheet: String, Identifiable {
        case subtitles
        case audio
        case speed
        case stats

        public var id: String { rawValue }
    }

    // MARK: - Private Observers
    private var timeObserverToken: Any?
    private var statusObserver: NSKeyValueObservation?
    private var timeControlStatusObserver: NSKeyValueObservation?
    private var itemDidPlayToEndObserver: NSObjectProtocol?
    private var itemFailedToPlayObserver: NSObjectProtocol?
    private var bufferingTimer: Timer?
    private let securityBox = SecurityScopedBox()
    private(set) var loadGeneration: UInt = 0
    private var seekGeneration: UInt = 0
    private var pendingInitialSeekTime: Double?
    @ObservationIgnored private let workspaceNotifications = NSWorkspace.shared.notificationCenter
    @ObservationIgnored private var workspaceLifecycleObservers: [NSObjectProtocol] = []
    private var systemSleeping = false
    private var sleepResumeGeneration: UInt?

    private func updateBufferingStatus(_ isWaiting: Bool) {
        bufferingTimer?.invalidate()
        bufferingTimer = nil

        if isWaiting {
            // Debounce buffering indicator by 350ms so local file transitions and seeks never flash
            bufferingTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self = self, self.isPlaying else { return }
                    self.isBuffering = true
                }
            }
        } else {
            self.isBuffering = false
        }
    }

    public init() {
        self.subtitleFontSize = CGFloat(SettingsManager.shared.subtitleFontSize)
        setupTimeObserver()
        let sleepObserver = workspaceNotifications.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.suspendPlaybackForSystemSleep() }
        }
        let wakeObserver = workspaceNotifications.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.resumePlaybackAfterSystemWake() }
        }
        workspaceLifecycleObservers = [sleepObserver, wakeObserver]
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self = self, let url = self.currentURL, !url.path.isEmpty, self.duration > 0 else { return }
                let progress = self.hasEnded ? 1.0 : (self.currentTime / self.duration)
                LibraryManager.shared.recordPlayback(url: url, duration: self.duration, progress: progress)
            }
        }
    }

    deinit {
        workspaceLifecycleObservers.forEach(workspaceNotifications.removeObserver)
    }

    // MARK: - System Sleep

    func suspendPlaybackForSystemSleep() {
        guard !systemSleeping else { return }
        systemSleeping = true
        guard currentURL != nil, !hasEnded, playbackError == nil else { return }
        let shouldResume = pendingPlaybackIntent ?? (
            isPlaying || player.rate > 0 || player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        )
        guard shouldResume else { return }
        pause()
        if !isNativePipelineActive, player.currentItem?.status == .readyToPlay {
            let position = player.currentTime().seconds
            if position.isFinite {
                currentTime = position
                lastSyncTime = position
                displayTime = position
            }
        }
        isScrubbing = false
        seekGeneration &+= 1
        activeChaseSeek = nil
        player.currentItem?.cancelPendingSeeks()
        sleepResumeGeneration = loadGeneration
    }

    func resumePlaybackAfterSystemWake() {
        guard systemSleeping else { return }
        systemSleeping = false
        let resumeGeneration = sleepResumeGeneration
        sleepResumeGeneration = nil
        guard resumeGeneration == loadGeneration, currentURL != nil,
              !hasEnded, playbackError == nil else { return }
        if pendingPlaybackIntent == nil, duration > 0 {
            seek(to: currentTime, exact: true)
        }
        play()
    }

    // MARK: - Media Lifecycle
    public func unloadMedia() {
        PictureInPictureManager.shared.exitIfOwned(by: self)
        interruptedRead = nil
        sleepResumeGeneration = nil
        pendingPlaybackIntent = nil
        if let url = currentURL, !url.path.isEmpty, duration > 0 {
            let progress = hasEnded ? 1.0 : (currentTime / duration)
            LibraryManager.shared.recordPlayback(url: url, duration: duration, progress: progress)
        }

        loadGeneration &+= 1
        seekGeneration &+= 1
        activeChaseSeek = nil
        chaseTime = .zero
        clearPlayerItemObservers()

        // Switch the UI to the dashboard first. VideoToolbox invalidation and demuxer
        // teardown are handed to a background task so closing never blocks the main thread.
        let pipelineToStop = isNativePipelineActive
        isNativePipelineActive = false

        player.pause()
        player.replaceCurrentItem(with: nil)
        securityBox.url = nil

        currentURL = nil
        pendingInitialSeekTime = nil
        currentTime = 0.0
        lastSyncTime = 0.0
        lastSyncDate = Date()
        displayTime = 0.0
        duration = 0.0
        isPlaying = false
        isBuffering = false
        hasEnded = false
        isScrubbing = false
        playbackError = nil
        activeSubtitleText = ""
        availableSubtitleTracks = [SubtitleTrack.off]
        selectedSubtitleTrack = SubtitleTrack.off
        chapters = []
        availableAudioTracks = []
        selectedAudioTrack = nil
        audioTrackSelectionError = nil
        isAudioOnly = false
        metadata = VideoMetadata()
        audioNowPlayingMetadata = AudioNowPlayingMetadata()
        nativePipeline.renderer?.preferredAspectRatio = nil
        activeInspectorSheet = nil
        updateBufferingStatus(false)

        if pipelineToStop {
            nativePipeline.stopDeferringHeavyTeardown()
            nativePipeline.releaseRenderer()
        }
    }

    // MARK: - Loading Media
    public func loadMedia(from url: URL, initialSeekTime: Double? = nil, autoPlay: Bool = true) {
        guard !url.path.isEmpty else {
            unloadMedia()
            return
        }

        PictureInPictureManager.shared.exitIfOwned(by: self)
        interruptedRead = nil
        playbackSignposter.emitEvent("Open Requested")
        pendingPlaybackIntent = autoPlay && !systemSleeping
        loadGeneration &+= 1
        let generation = loadGeneration
        sleepResumeGeneration = systemSleeping && autoPlay ? generation : nil
        clearPlayerItemObservers()
        seekGeneration &+= 1
        activeChaseSeek = nil
        chaseTime = .zero
        isScrubbing = false
        player.pause()
        player.replaceCurrentItem(with: nil)
        isPlaying = false
        isAudioOnly = false
        metadata = VideoMetadata()
        audioNowPlayingMetadata = AudioNowPlayingMetadata()
        nativePipeline.renderer?.preferredAspectRatio = nil

        if isNativePipelineActive {
            nativePipeline.stopDeferringHeavyTeardown()
            nativePipeline.releaseRenderer()
            isNativePipelineActive = false
        }

        if url.startAccessingSecurityScopedResource() {
            securityBox.url = url
        } else {
            securityBox.url = nil
        }

        self.currentURL = url
        let initialSeekTime = initialSeekTime.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.pendingInitialSeekTime = initialSeekTime
        let startSecs = initialSeekTime ?? 0.0
        self.currentTime = startSecs
        self.lastSyncTime = startSecs
        self.lastSyncDate = Date()
        self.duration = 0.0
        self.hasEnded = false
        self.updateBufferingStatus(false)
        self.activeSubtitleText = ""
        self.availableSubtitleTracks = [SubtitleTrack.off]
        self.selectedSubtitleTrack = SubtitleTrack.off
        chapters = []
        self.availableAudioTracks = []
        self.selectedAudioTrack = nil
        self.audioTrackSelectionError = nil
        self.playbackError = nil

        Task { [weak self] in
            let (isDirectory, containerType) = await Task.detached(priority: .userInitiated) {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let isDirectory = url.isFileURL && url.pathExtension.lowercased() != "movpkg"
                    && (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                return (isDirectory, isDirectory ? .unknown : PlaybackPipeline.probeContainerType(at: url))
            }.value
            guard let self, loadGeneration == generation else { return }
            if isDirectory {
                unloadMedia()
                return
            }

            let audioAsset: AVURLAsset?
            if containerType == .mp4, ["m4a", "m4b"].contains(url.pathExtension.lowercased()) {
                let candidate = AVURLAsset(url: url)
                if let tracks = try? await candidate.load(.tracks),
                   tracks.contains(where: { $0.mediaType == .audio }),
                   !tracks.contains(where: { $0.mediaType == .video }) {
                    audioAsset = candidate
                } else {
                    audioAsset = nil
                }
            } else {
                audioAsset = nil
            }
            guard loadGeneration == generation else { return }
            let shouldPlay = pendingPlaybackIntent ?? autoPlay
            // Allow matched measurements of the system and native players
            // against the same ISO media file and the same app build.
            let measureSystemPlayer = containerType == .mp4
                && ProcessInfo.processInfo.environment["FRAMES_EXPERIMENT_SYSTEM_PLAYER"] == "1"
            if containerType != .unknown && !measureSystemPlayer && audioAsset == nil {
                startNativePipeline(url: url, autoPlay: shouldPlay, containerType: containerType)
            } else {
                pendingPlaybackIntent = nil
                isPlaying = false
                isAudioOnly = audioAsset != nil
                loadAVPlayerPipeline(url: url, initialSeekTime: pendingInitialSeekTime,
                                     generation: generation, autoPlay: shouldPlay, inspectedAsset: audioAsset)
            }
        }
    }

    /// Secondary fallback pipeline leveraging AVFoundation for streaming protocols
    /// and formats outside of Frames' native binary demuxer suite.
    private func loadAVPlayerPipeline(url: URL, initialSeekTime: Double?, generation: UInt, autoPlay: Bool, nativeError: String? = nil, inspectedAsset: AVURLAsset? = nil,
                                      videoOnlyRecoveryContainer: PlaybackPipeline.ContainerType? = nil,
                                      playbackEnd: CMTime? = nil) {
        playbackSignposter.emitEvent("System Player Selected")
        self.isNativePipelineActive = false

        // FLAC can end in a partial block. The default AVPlayerItem duration
        // can round that block up even when the asset knows the sample count.
        let preciseFLAC = url.isFileURL && url.pathExtension.lowercased() == "flac"
        let asset = inspectedAsset ?? AVURLAsset(
            url: url,
            options: preciseFLAC ? [AVURLAssetPreferPreciseDurationAndTimingKey: true] : nil
        )
        let playerItem = AVPlayerItem(asset: asset)
        if let playbackEnd {
            playerItem.forwardPlaybackEndTime = playbackEnd
            duration = playbackEnd.seconds
        }

        // Apple Silicon low-latency audio/video configuration with broad time-pitch scaling
        playerItem.audioTimePitchAlgorithm = .spectral
        playerItem.allowedAudioSpatializationFormats = SettingsManager.shared.spatialAudioEnabled
            ? .multichannel
            : []

        pendingInitialSeekTime = initialSeekTime
        systemPlaybackRequested = autoPlay
        observePlayerItem(playerItem, generation: generation, nativeError: nativeError, videoOnlyRecoveryContainer: videoOnlyRecoveryContainer)
        player.replaceCurrentItem(with: playerItem)
        player.defaultRate = playbackRate
        player.volume = volume
        player.isMuted = isMuted

        if autoPlay {
            play()
        }

        Task { [weak self] in
            guard let self else { return }
            await self.extractMetadata(from: asset, url: url, generation: generation)
            await self.extractTracks(from: playerItem, generation: generation)
            guard self.loadGeneration == generation, self.currentURL == url else { return }
            self.checkForExternalSubtitles(videoURL: url)
            await self.loadChapters(from: asset, generation: generation)
            if self.isAudioOnly {
                await self.loadAudioNowPlayingMetadata(from: asset, item: playerItem, generation: generation)
            }
        }
    }

    // MARK: - Playback Controls
    private var pendingPlaybackIntent: Bool?
    private var systemPlaybackRequested = false
    private var activeChaseSeek: UUID?
    private var chaseTime: CMTime = .zero
    @ObservationIgnored
    private var displayTime: Double = 0.0

    public func play() {
        if systemSleeping {
            if currentURL != nil { sleepResumeGeneration = loadGeneration }
            return
        }
        if canRetryInterruptedRead {
            retryInterruptedRead()
            return
        }
        if pendingPlaybackIntent != nil {
            pendingPlaybackIntent = true
            isPlaying = true
            return
        }
        if hasEnded || (currentTime >= duration && duration > 0) {
            hasEnded = false
            // An exact seek re-anchors the audio engine too. A non-exact (scrub)
            // seek leaves audio at EOF, producing silence after replay.
            seek(to: 0, exact: true)
        }
        lastSyncTime = currentTime
        lastSyncDate = Date()
        displayTime = currentTime
        if isNativePipelineActive {
            nativePipeline.setPlaybackRate(playbackRate)
            nativePipeline.play()
        } else {
            systemPlaybackRequested = true
            player.defaultRate = playbackRate
            player.rate = playbackRate
        }
        isPlaying = true
    }

    public func pause() {
        sleepResumeGeneration = nil
        if pendingPlaybackIntent != nil {
            pendingPlaybackIntent = false
            isPlaying = false
            return
        }
        currentTime = currentInterpolatedTime()
        lastSyncTime = currentTime
        lastSyncDate = Date()
        displayTime = currentTime
        if isNativePipelineActive {
            nativePipeline.pause()
            currentTime = nativePipeline.currentTime
            lastSyncTime = currentTime
            displayTime = currentTime
        } else {
            systemPlaybackRequested = false
            player.pause()
        }
        isPlaying = false
        if let url = currentURL, !url.path.isEmpty, duration > 0 {
            let progress = currentTime / duration
            LibraryManager.shared.recordPlayback(url: url, duration: duration, progress: progress)
        }
    }

    public func replay() {
        hasEnded = false
        seek(to: 0, exact: true)
        play()
    }

    public func markPlaybackEnded() {
        guard !hasEnded else { return }
        isPlaying = false
        hasEnded = true
        currentTime = duration > 0 ? duration : currentTime
        controlsVisible = true
        updateBufferingStatus(false)
        NSCursor.setHiddenUntilMouseMoves(false)
        if let url = currentURL, !url.path.isEmpty {
            LibraryManager.shared.recordPlayback(url: url, duration: duration, progress: 1.0)
        }
        onPlaybackEnded?()
    }

    public func togglePlayPause() {
        if hasEnded {
            replay()
        } else if isPlaying {
            pause()
        } else {
            play()
        }
    }

    public func currentInterpolatedTime(at date: Date = Date()) -> Double {
        guard duration > 0 else { return currentTime }
        if isScrubbing {
            return currentTime
        }
        if isPlaying && !isBuffering {
            let elapsed = date.timeIntervalSince(lastSyncDate) * Double(playbackRate)
            let estimated = lastSyncTime + elapsed
            if estimated >= displayTime {
                displayTime = min(duration, estimated)
            } else if abs(estimated - displayTime) > 0.3 {
                displayTime = estimated
            }
            return displayTime
        }
        displayTime = currentTime
        return currentTime
    }

    /// Ends a scrub gesture. The native pipeline resumes from the already
    /// displayed frame instead of seeking twice (which caused a visible restart).
    public func endScrubbing() {
        isScrubbing = false
        if isNativePipelineActive {
            nativePipeline.endScrubbing()
        }
    }

    public func seek(to seconds: Double, exact: Bool = false) {
        // Guard against NaN, positive infinity, and negative infinity
        guard seconds.isFinite else { return }

        // If no media is loaded and native pipeline is inactive, clamp to zero and exit
        guard currentURL != nil || isNativePipelineActive else {
            currentTime = 0.0
            lastSyncTime = 0.0
            lastSyncDate = Date()
            displayTime = 0.0
            return
        }

        hasEnded = false
        let effectiveDuration = duration > 0 ? duration : (metadata.duration > 0 ? metadata.duration : 0.0)
        let clamped = effectiveDuration > 0 ? max(0.0, min(seconds, effectiveDuration)) : max(0.0, seconds)
        currentTime = clamped
        lastSyncTime = clamped
        lastSyncDate = Date()
        displayTime = clamped
        updateActiveSubtitle(at: clamped)
        if isPlaying { playbackPositionRevision &+= 1 }

        if pendingPlaybackIntent != nil || (!isNativePipelineActive && player.currentItem?.status == .unknown) {
            pendingInitialSeekTime = clamped
            return
        }

        if isNativePipelineActive {
            nativePipeline.seek(to: clamped, isScrubbing: !exact)
            return
        }

        let targetTime = CMTime(seconds: clamped, preferredTimescale: 600)
        guard targetTime.isValid else { return }
        chaseTime = targetTime
        seekGeneration &+= 1
        let currentSeekGen = seekGeneration
        let currentLoadGen = loadGeneration

        if exact {
            activeChaseSeek = nil
            player.seek(to: targetTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    guard finished,
                          self.seekGeneration == currentSeekGen,
                          self.loadGeneration == currentLoadGen,
                          self.currentURL != nil,
                          self.player.currentItem != nil else { return }
                    let finalTime = self.duration > 0 ? min(clamped, self.duration) : clamped
                    self.currentTime = finalTime
                    self.lastSyncTime = finalTime
                    self.lastSyncDate = Date()
                    self.displayTime = finalTime
                }
            }
        } else {
            guard activeChaseSeek == nil else { return }
            performChaseSeek()
        }
    }

    private func performChaseSeek() {
        guard currentURL != nil, player.currentItem != nil else {
            activeChaseSeek = nil
            return
        }
        let request = UUID()
        activeChaseSeek = request
        let seekTarget = chaseTime
        let currentLoadGen = loadGeneration
        let tolerance = CMTime(seconds: 0.1, preferredTimescale: 600)

        player.seek(to: seekTarget, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                guard self.loadGeneration == currentLoadGen,
                      self.activeChaseSeek == request else { return }
                self.activeChaseSeek = nil
                if finished && CMTimeCompare(seekTarget, self.chaseTime) != 0 {
                    self.performChaseSeek()
                }
            }
        }
    }

    public func skip(seconds: Double) {
        seek(to: currentTime + seconds, exact: true)
    }

    public func stepFrame(forward: Bool) {
        guard currentURL != nil, !isAudioOnly else { return }
        pause()
        if isNativePipelineActive {
            nativePipeline.stepFrame(forward: forward)
        } else {
            player.currentItem?.step(byCount: forward ? 1 : -1)
        }
    }

    public func toggleMute() {
        isMuted.toggle()
    }

    public func setVolumeDelta(_ delta: Float) {
        let newVol = min(max(volume + delta, 0.0), 1.0)
        volume = newVol
        if isMuted && newVol > 0 {
            isMuted = false
        }
    }

    // MARK: - Subtitles Management
    public func selectSubtitleTrack(_ track: SubtitleTrack) {
        var targetTrack = track
        if let idx = availableSubtitleTracks.firstIndex(where: { $0.id == track.id }) {
            targetTrack = availableSubtitleTracks[idx]
        }
        selectedSubtitleTrack = targetTrack
        // Never show stale text from the previously selected track while cues load.
        activeSubtitleText = ""

        if isNativePipelineActive {
            if track.id == SubtitleTrack.off.id {
                nativePipeline.selectSubtitleTrack(trackNumber: nil)
            } else {
                // Cues are streamed on-the-fly and preserved in memory without full-file scanning.
                nativePipeline.selectSubtitleTrack(trackNumber: track.trackNumber)
                updateActiveSubtitle(at: currentTime)
            }
            return
        }

        guard let item = player.currentItem else { return }

        Task {
            if let group = try? await item.asset.loadMediaSelectionGroup(for: .legible),
               player.currentItem === item, selectedSubtitleTrack.id == track.id {
                if let avOption = track.avOption {
                    item.select(avOption, in: group)
                } else {
                    item.select(nil, in: group)
                }
            }
        }

        updateActiveSubtitle(at: currentTime)
    }

    public func loadExternalSubtitleFile(from url: URL) {
        let generation = loadGeneration
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try Self.readExternalSubtitleFile(from: url) }
            }.value
            guard let self, self.loadGeneration == generation else { return }
            switch result {
            case .success(let track): self.addExternalSubtitleTrack(track)
            case .failure(let error): print("Failed to read subtitle file: \(error.localizedDescription)")
            }
        }
    }

    nonisolated static func readExternalSubtitleFile(from url: URL) throws -> SubtitleTrack {
        let didStart = url.startAccessingSecurityScopedResource()
        defer {
            if didStart { url.stopAccessingSecurityScopedResource() }
        }

        let content = try String(contentsOf: url, encoding: .utf8)
        let cues = SubtitleParser.parse(content: content)
        guard !cues.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        return SubtitleTrack(
            id: UUID().uuidString,
            title: url.deletingPathExtension().lastPathComponent + " (External)",
            languageCode: "ext",
            isExternal: true,
            cues: cues
        )
    }

    func addExternalSubtitleTrack(_ track: SubtitleTrack) {
        availableSubtitleTracks.append(track)
        selectSubtitleTrack(track)
    }

    private func checkForExternalSubtitles(videoURL: URL) {
        guard !availableSubtitleTracks.contains(where: \.isExternal) else { return }
        let generation = loadGeneration
        Task { [weak self] in
            let foundTrack = await Task.detached(priority: .utility) { () -> SubtitleTrack? in
                let base = videoURL.deletingPathExtension()
                for ext in SubtitleParser.sidecarExtensions {
                    if let track = try? Self.readExternalSubtitleFile(from: base.appendingPathExtension(ext)) {
                        return track
                    }
                }
                return nil
            }.value
            guard let self, let foundTrack, self.loadGeneration == generation,
                  !self.availableSubtitleTracks.contains(where: \.isExternal) else { return }
            self.addExternalSubtitleTrack(foundTrack)
        }
    }

    public func updateActiveSubtitle(at time: Double) {
        guard selectedSubtitleTrack.id != SubtitleTrack.off.id else {
            if !activeSubtitleText.isEmpty {
                activeSubtitleText = ""
            }
            return
        }

        if !selectedSubtitleTrack.cues.isEmpty {
            let adjustedTime = time - subtitleDelay
            // Cues are stored in startTime order; binary search for the active cue.
            let cues = selectedSubtitleTrack.cues
            var lo = 0, hi = cues.count - 1, found = -1
            while lo <= hi {
                let mid = (lo + hi) >> 1
                if adjustedTime >= cues[mid].startTime {
                    found = mid
                    lo = mid + 1
                } else {
                    hi = mid - 1
                }
            }
            // Cached prefix maxima let ordinary gaps skip all expired cues.
            if subtitlePrefixEndTimes == nil {
                var end = -Double.infinity
                subtitlePrefixEndTimes = cues.map { cue in
                    end = max(end, cue.endTime)
                    return end
                }
            }
            var activeLines: [String] = []
            if let endTimes = subtitlePrefixEndTimes {
                while found >= 0 && endTimes[found] >= adjustedTime {
                    if cues[found].endTime >= adjustedTime {
                        activeLines.append(cues[found].text)
                    }
                    found -= 1
                }
            }
            let newText = activeLines.reversed().joined(separator: "\n")
            if activeSubtitleText != newText {
                activeSubtitleText = newText
            }
        } else if !activeSubtitleText.isEmpty {
            activeSubtitleText = ""
        }
    }

    // MARK: - Audio Tracks Management
    public private(set) var audioTrackSelectionError: String?

    var videoOnlyPlaybackNotice: String? {
        guard isNativePipelineActive, !isAudioOnly, selectedAudioTrack == nil,
              !availableAudioTracks.isEmpty else { return nil }
        return audioTrackSelectionError
    }

    public func selectAudioTrack(_ track: AudioTrack) {
        audioTrackSelectionError = nil

        if isNativePipelineActive {
            if let trackNumber = track.trackNumber {
                nativePipeline.onAudioTrackSelection = { [weak self] number, succeeded in
                    guard let self, self.isNativePipelineActive,
                          let candidate = self.availableAudioTracks.first(where: { $0.trackNumber == number }) else { return }
                    if succeeded {
                        self.selectedAudioTrack = candidate
                        if self.isAudioOnly { self.metadata.codec = candidate.formatDescription }
                    } else if self.selectedAudioTrack == nil {
                        self.audioTrackSelectionError = "Frames couldn’t decode \(candidate.title). Playing video without sound."
                    } else {
                        self.audioTrackSelectionError = "Frames couldn’t decode \(candidate.title). The previous track is still selected."
                    }
                }
                nativePipeline.selectAudioTrack(trackNumber: trackNumber)
            }
            return
        }

        selectedAudioTrack = track
        guard let item = player.currentItem else { return }

        if let option = track.avOption {
            Task {
                if let group = try? await item.asset.loadMediaSelectionGroup(for: .audible) {
                    item.select(option, in: group)
                }
            }
        } else if let trackNumber = track.trackNumber {
            for itemTrack in item.tracks where itemTrack.assetTrack?.mediaType == .audio {
                if UInt64(itemTrack.assetTrack?.trackID ?? 0) == trackNumber {
                    itemTrack.isEnabled = true
                } else {
                    itemTrack.isEnabled = false
                }
            }
        }
    }

    /// Selects the preferred audio track matching SettingsManager.shared.defaultAudioLanguage
    public func findPreferredAudioTrack(in tracks: [AudioTrack]) -> AudioTrack? {
        guard !tracks.isEmpty else { return nil }
        let pref = SettingsManager.shared.defaultAudioLanguage
        if pref == "System" {
            let sysLang = Locale.current.language.languageCode?.identifier ?? "en"
            let sysName = LanguageHelper.displayName(for: sysLang).lowercased()
            return tracks.first { track in
                let langName = LanguageHelper.displayName(for: track.languageCode).lowercased()
                return langName == sysName || track.languageCode?.lowercased() == sysLang
            }
        } else if pref == "Original" {
            return tracks.first
        } else {
            let prefLower = pref.lowercased()
            return tracks.first { track in
                let langName = LanguageHelper.displayName(for: track.languageCode).lowercased()
                return langName == prefLower ||
                       (track.languageCode?.lowercased() == prefLower) ||
                       track.title.lowercased().contains(prefLower)
            }
        }
    }

    // MARK: - Internal Observers & Engine Logic
    private var lastRecordedProgressTime: CFAbsoluteTime = 0

    private func throttledRecordProgress() {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastRecordedProgressTime >= 5.0, let url = currentURL, !url.path.isEmpty, duration > 0 else { return }
        lastRecordedProgressTime = now
        let progress = currentTime / duration
        LibraryManager.shared.recordPlayback(url: url, duration: duration, progress: progress)
    }

    private func setupTimeObserver() {
        let interval = CMTime(seconds: 0.05, preferredTimescale: 600)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self = self,
                      !self.isScrubbing,
                      self.currentURL != nil,
                      self.player.currentItem != nil else { return }
                let secs = time.seconds
                if !secs.isNaN && !secs.isInfinite {
                    self.currentTime = secs
                    self.lastSyncTime = secs
                    self.lastSyncDate = Date()
                    self.updateActiveSubtitle(at: secs)
                    self.throttledRecordProgress()
                }
            }
        }
    }

    private func observePlayerItem(_ item: AVPlayerItem, generation: UInt, nativeError: String?, videoOnlyRecoveryContainer: PlaybackPipeline.ContainerType?) {
        clearPlayerItemObservers()

        statusObserver = item.observe(\.status, options: [.new]) { [weak self] playerItem, _ in
            Task { @MainActor [weak self] in
                guard let self, self.loadGeneration == generation, self.player.currentItem === playerItem else { return }
                if playerItem.status == .readyToPlay {
                    self.interruptedRead = nil
                    let d = playerItem.forwardPlaybackEndTime.isNumeric
                        ? playerItem.forwardPlaybackEndTime.seconds : playerItem.duration.seconds
                    if !d.isNaN && !d.isInfinite && d > 0 {
                        self.duration = d
                        if self.currentTime > d {
                            self.currentTime = d
                            self.lastSyncTime = d
                            self.lastSyncDate = Date()
                            self.displayTime = d
                        }
                    }
                    if self.isPlaying {
                        self.player.defaultRate = self.playbackRate
                        self.player.rate = self.playbackRate
                    }
                    if let seekTime = self.pendingInitialSeekTime {
                        self.pendingInitialSeekTime = nil
                        self.seek(to: seekTime, exact: true)
                    }
                } else if playerItem.status == .failed {
                    self.reportSystemPlaybackFailure(playerItem.error, nativeError: nativeError, videoOnlyRecoveryContainer: videoOnlyRecoveryContainer)
                }
            }
        }

        timeControlStatusObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            Task { @MainActor [weak self] in
                // A queued AVPlayer notification must not overwrite the state of
                // the native pipeline that took over from AVFoundation.
                guard let self, self.loadGeneration == generation, self.player.currentItem === item, item.status != .failed else { return }
                self.isPlaying = (p.timeControlStatus == .playing)
                self.updateBufferingStatus(p.timeControlStatus == .waitingToPlayAtSpecifiedRate)
            }
        }

        itemFailedToPlayObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] notification in
            let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
            Task { @MainActor [weak self] in
                guard let self, self.loadGeneration == generation, self.player.currentItem === item else { return }
                self.reportSystemPlaybackFailure(error ?? item.error, nativeError: nativeError, videoOnlyRecoveryContainer: videoOnlyRecoveryContainer)
            }
        }

        itemDidPlayToEndObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.loadGeneration == generation, self.player.currentItem === item else { return }
                self.markPlaybackEnded()
            }
        }
    }

    private func reportSystemPlaybackFailure(_ error: Error?, nativeError: String?, videoOnlyRecoveryContainer: PlaybackPipeline.ContainerType?) {
        if let container = videoOnlyRecoveryContainer, !hasEnded, let url = currentURL {
            pendingInitialSeekTime = pendingInitialSeekTime ?? currentTime
            startNativePipeline(url: url, autoPlay: systemPlaybackRequested && !systemSleeping,
                                containerType: container, recoveringVideoOnly: true)
            return
        }
        player.pause()
        updateBufferingStatus(false)
        isPlaying = false
        playbackError = nativeError ?? error?.localizedDescription ?? "macOS cannot decode this media on this Mac."
    }

    private func clearPlayerItemObservers() {
        bufferingTimer?.invalidate()
        bufferingTimer = nil
        statusObserver?.invalidate()
        statusObserver = nil
        timeControlStatusObserver?.invalidate()
        timeControlStatusObserver = nil
        if let endObserver = itemDidPlayToEndObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        itemDidPlayToEndObserver = nil
        if let failureObserver = itemFailedToPlayObserver {
            NotificationCenter.default.removeObserver(failureObserver)
        }
        itemFailedToPlayObserver = nil
    }

    public func canUseNativePipeline(for url: URL) -> Bool {
        return PlaybackPipeline.isSupportedContainer(at: url)
    }

    @available(*, deprecated, renamed: "canUseNativePipeline")
    public func canUseNativeMatroskaPipeline(for url: URL) -> Bool {
        return canUseNativePipeline(for: url)
    }

    func retryInterruptedRead() {
        guard canRetryInterruptedRead, let retry = interruptedRead, let url = currentURL else { return }
        pendingInitialSeekTime = retry.position
        startNativePipeline(url: url, autoPlay: true, containerType: retry.container, retry: retry)
    }

    /// Launches the zero-copy Apple Silicon native pipeline (Metal + VideoToolbox).
    /// If the native demuxer or hardware decoder rejects the stream, it gracefully
    /// falls back to AVFoundation without interrupting user playback.
    private func startNativePipeline(url: URL, autoPlay: Bool, containerType: PlaybackPipeline.ContainerType,
                                     retry: InterruptedRead? = nil, recoveringVideoOnly: Bool = false) {
        loadGeneration &+= 1
        let generation = loadGeneration
        clearPlayerItemObservers()
        isScrubbing = false
        player.pause()
        player.replaceCurrentItem(with: nil)
        isNativePipelineActive = true
        isPlaying = false
        isBuffering = false
        playbackError = nil
        isScrubbing = false

        metadata.title = url.deletingPathExtension().lastPathComponent
        metadata.container = url.pathExtension.uppercased()
        pendingPlaybackIntent = autoPlay
        isPlaying = autoPlay

        Task { [weak self] in
            guard let self, loadGeneration == generation, currentURL == url else { return }
            let success = await nativePipeline.load(url: url, containerType: containerType,
                                                   preferredAudioTrackNumber: retry?.audioTrackNumber,
                                                   allowVideoOnly: recoveringVideoOnly)
            guard loadGeneration == generation, currentURL == url else {
                // A newer load (or unload) owns the pipeline now; do not touch
                // nativePipeline here or we corrupt its load token / subsystems.
                return
            }

            let playbackEnd: CMTime?
            if !success, containerType == .ogg, url.isFileURL {
                playbackEnd = await Task.detached(priority: .userInitiated) {
                    guard let end = try? OggOpusDemuxer.flacPlaybackEnd(at: url) else { return nil as CMTime? }
                    return CMTime(value: end.samples, timescale: end.rate)
                }.value
                guard loadGeneration == generation, currentURL == url else { return }
            } else {
                playbackEnd = nil
            }

            let initialSeekTime = pendingInitialSeekTime
            pendingInitialSeekTime = nil
            let autoPlay = pendingPlaybackIntent ?? autoPlay
            pendingPlaybackIntent = nil
            isPlaying = false

            guard success else {
                // Milestone 2 Fallback: Gracefully fall back to AVFoundation
                // if the native demuxer encounters an unsupported track layout or codec.
                let reason: String?
                if case .error(let message) = self.nativePipeline.state { reason = message } else { reason = nil }
                let recoveryContainer = self.nativePipeline.canRecoverVideoOnly ? containerType : nil
                self.nativePipeline.stopDeferringHeavyTeardown()
                self.nativePipeline.releaseRenderer()
                self.isNativePipelineActive = false
                if recoveringVideoOnly {
                    self.reportSystemPlaybackFailure(nil, nativeError: reason, videoOnlyRecoveryContainer: nil)
                    return
                }
                self.loadAVPlayerPipeline(url: url, initialSeekTime: initialSeekTime, generation: generation,
                                          autoPlay: autoPlay, nativeError: reason, videoOnlyRecoveryContainer: recoveryContainer, playbackEnd: playbackEnd)
                return
            }

            interruptedRead = nil
            playbackSignposter.emitEvent("Native Player Ready")
            isAudioOnly = nativePipeline.selectedVideoTrack == nil
            duration = nativePipeline.duration
            metadata.duration = nativePipeline.duration
            nativePipeline.setVolume(isMuted ? 0.0 : volume)
            nativePipeline.setPlaybackRate(playbackRate)

            // Extract audio tracks from native demuxer
            var audios: [AudioTrack] = []
            for t in self.nativePipeline.demuxedAudioTracks {
                let langCode = t.language
                let channelStr = LanguageHelper.channelDescription(channels: t.channels)
                let codecStr = LanguageHelper.audioCodecDescription(codecID: t.codecID)
                let title = LanguageHelper.formattedTrackTitle(displayName: t.name, language: langCode, details: channelStr)
                audios.append(AudioTrack(
                    id: "native_audio_\(t.trackNumber)",
                    title: title,
                    languageCode: langCode,
                    channelLayout: channelStr,
                    formatDescription: codecStr,
                    avOption: nil,
                    trackNumber: t.trackNumber
                ))
            }
            self.availableAudioTracks = audios
            self.selectedAudioTrack = audios.first { $0.trackNumber == self.nativePipeline.activeAudioTrackNumber }
            if recoveringVideoOnly, self.selectedAudioTrack == nil, !audios.isEmpty {
                self.audioTrackSelectionError = "Frames couldn’t decode this file’s audio. Playing video without sound."
            } else if let selected = self.selectedAudioTrack,
               let preferred = audios.first(where: { $0.trackNumber == self.nativePipeline.preferredAudioTrackNumber }),
               preferred.id != selected.id {
                self.audioTrackSelectionError = "Frames couldn’t decode \(preferred.title). Playing \(selected.title) instead."
            }

            if isAudioOnly, let selectedAudioTrack {
                metadata.codec = selectedAudioTrack.formatDescription
                metadata.decoderImplementationName = "Core Audio"
                if let ogg = nativePipeline.demuxer as? OggOpusDemuxer {
                    let tags = ogg.comments
                    if let title = tags.title { metadata.title = title }
                    audioNowPlayingMetadata = AudioNowPlayingMetadata(title: tags.title, artist: tags.artist, album: tags.album)
                } else if let matroska = nativePipeline.demuxer as? MatroskaDemuxer, let title = matroska.segmentTitle {
                    audioNowPlayingMetadata = AudioNowPlayingMetadata(title: title)
                }
            }

            // Extract subtitle tracks from native demuxer
            var subs: [SubtitleTrack] = [SubtitleTrack.off]
            for t in self.nativePipeline.demuxedSubtitleTracks {
                let langCode = t.language
                let title = LanguageHelper.formattedTrackTitle(displayName: t.name, language: langCode)
                subs.append(SubtitleTrack(
                    id: "native_sub_\(t.trackNumber)",
                    title: title,
                    languageCode: langCode,
                    isExternal: false,
                    cues: [],
                    avOption: nil,
                    trackNumber: t.trackNumber
                ))
            }
            let externalSelection = self.selectedSubtitleTrack.isExternal ? self.selectedSubtitleTrack : nil
            self.availableSubtitleTracks = subs + self.availableSubtitleTracks.filter(\.isExternal)
            self.selectedSubtitleTrack = externalSelection ?? SubtitleTrack.off
            if let subtitle = retry?.subtitle,
               let restored = availableSubtitleTracks.first(where: { $0.id == subtitle.id }) {
                selectSubtitleTrack(restored)
            }

            // Inspect video metadata from demuxer
            if let vTrack = self.nativePipeline.selectedVideoTrack {
                self.metadata.naturalSize = CGSize(width: vTrack.displayWidth, height: vTrack.displayHeight)
                if vTrack.displayWidth > 0 && vTrack.displayHeight > 0 {
                    self.nativePipeline.renderer?.preferredAspectRatio = Float(vTrack.displayWidth) / Float(vTrack.displayHeight)
                }
                if let fps = vTrack.estimatedFPS {
                    self.metadata.frameRate = Float(fps)
                }
                self.metadata.codec = vTrack.codecID
                self.metadata.isHDR = vTrack.isHDR
                if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    self.metadata.fileSize = Int64(size)
                    if self.duration > 0 {
                        self.metadata.bitrate = Double(Int64(size) * 8) / self.duration
                    }
                }
                self.metadata.isHardwareAccelerated = self.nativePipeline.isHardwareAccelerated
                self.metadata.decoderImplementationName = self.nativePipeline.decoderImplementationName
            }

            self.nativePipeline.onSubtitleCue = { [weak self] trackNumber, cue in
                guard let self, self.loadGeneration == generation,
                      let index = self.availableSubtitleTracks.firstIndex(where: { $0.trackNumber == trackNumber }) else { return }
                self.availableSubtitleTracks[index].insertCue(cue)
                if self.selectedSubtitleTrack.trackNumber == trackNumber {
                    self.selectedSubtitleTrack = self.availableSubtitleTracks[index]
                    self.updateActiveSubtitle(at: self.currentTime)
                }
            }

            nativePipeline.onStateChange = { [weak self] state in
                guard let self, self.loadGeneration == generation,
                      case .error(let message) = state else { return }
                self.isPlaying = false
                self.updateBufferingStatus(false)
                if let position = self.nativePipeline.interruptedReadPosition {
                    self.interruptedRead = InterruptedRead(container: containerType, position: position,
                                                           audioTrackNumber: self.selectedAudioTrack?.trackNumber,
                                                           subtitle: self.selectedSubtitleTrack)
                    self.currentTime = position
                    self.lastSyncTime = position
                    self.displayTime = position
                }
                self.playbackError = message
            }

            nativePipeline.onPlaybackEnded = { [weak self] in
                    self?.markPlaybackEnded()
                }
            nativePipeline.onTimeUpdate = { [weak self] pts in
                    guard let self, !self.isScrubbing else { return }
                    self.currentTime = pts
                    self.lastSyncTime = pts
                    self.lastSyncDate = Date()
                    self.updateActiveSubtitle(at: pts)
                    self.throttledRecordProgress()
                }
            if let initialSeekTime {
                seek(to: initialSeekTime, exact: true)
            }
            if autoPlay {
                play()
            }
            checkForExternalSubtitles(videoURL: url)
            if containerType == .mp4 {
                await loadChapters(from: AVURLAsset(url: url), generation: generation)
            } else if let matroska = nativePipeline.matroskaDemuxer {
                chapters = matroska.chapters.enumerated().map { index, chapter in
                    Chapter(id: index, title: chapter.title ?? "Chapter \(index + 1)", startTime: chapter.startTime)
                }
            }
        }
    }

    private func loadChapters(from asset: AVAsset, generation: UInt) async {
        guard let groups = try? await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: Locale.preferredLanguages) else { return }
        var chapters: [Chapter] = []
        for (index, group) in groups.enumerated() {
            guard loadGeneration == generation else { return }
            let startTime = group.timeRange.start.seconds
            guard startTime.isFinite, startTime >= 0 else { continue }
            let titleItem = AVMetadataItem.metadataItems(from: group.items, filteredByIdentifier: .commonIdentifierTitle).first
            let title = try? await (titleItem ?? group.items.first)?.load(.stringValue)
            chapters.append(Chapter(id: index, title: title ?? "Chapter \(index + 1)", startTime: startTime))
        }
        guard loadGeneration == generation else { return }
        self.chapters = chapters.sorted { $0.startTime < $1.startTime }
    }

    // MARK: - Metadata Extraction
    private func extractMetadata(from asset: AVURLAsset, url: URL, generation: UInt) async {
        var meta = VideoMetadata()
        meta.title = url.deletingPathExtension().lastPathComponent
        meta.container = url.pathExtension.uppercased()

        if url.isFileURL {
            let size = await Task.detached(priority: .utility) {
                try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
            }.value
            if let size { meta.fileSize = Int64(size) }
        }

        if let durationTime = try? await asset.load(.duration) {
            let secs = durationTime.seconds
            if !secs.isNaN && !secs.isInfinite && secs > 0 {
                meta.duration = secs
                if meta.fileSize > 0 && secs > 0 {
                    meta.bitrate = Double(meta.fileSize * 8) / secs
                }
            }
        }

        let tracks = try? await asset.load(.tracks)
        let audioOnly = tracks.map { tracks in
            tracks.contains { $0.mediaType == .audio } && !tracks.contains { $0.mediaType == .video }
        } ?? false
        if let videoTrack = tracks?.first(where: { $0.mediaType == .video }) {
            if let size = try? await videoTrack.load(.naturalSize) {
                meta.naturalSize = size
            }
            if let rate = try? await videoTrack.load(.nominalFrameRate) {
                meta.frameRate = rate
            }

            // Inspect video codec & Apple Silicon hardware acceleration
            if let formatDescriptions = try? await videoTrack.load(.formatDescriptions),
               let desc = formatDescriptions.first {
                let subType = CMFormatDescriptionGetMediaSubType(desc)
                let fourCC = subType.fourCCString
                meta.codec = friendlyCodecName(fourCC)

                // AVPlayer manages its decoder. Codec capabilities alone cannot identify the active session.
                meta.isHardwareAccelerated = false
                meta.decoderImplementationName = "AVFoundation (system managed)"
                meta.isHDR = VideoMetadata.usesHDRTransfer(desc)
                if let extensions = CMFormatDescriptionGetExtensions(desc) as? [String: Any] {
                    if let primaries = extensions[kCVImageBufferColorPrimariesKey as String] as? String {
                        meta.colorPrimaries = friendlyColorPrimaries(primaries)
                    }
                }
            }
        }

        guard loadGeneration == generation, currentURL == url else { return }
        isAudioOnly = audioOnly
        if audioOnly { PictureInPictureManager.shared.exitIfOwned(by: self) }
        if duration <= 0, meta.duration > 0 { duration = meta.duration }
        self.metadata = meta
    }

    private func loadAudioNowPlayingMetadata(from asset: AVURLAsset, item: AVPlayerItem, generation: UInt) async {
        guard loadGeneration == generation, player.currentItem === item,
              let tags = try? await asset.load(.commonMetadata) else { return }

        func text(_ identifier: AVMetadataIdentifier) async -> String? {
            guard let tag = AVMetadataItem.metadataItems(from: tags, filteredByIdentifier: identifier).first,
                  let value = try? await tag.load(.stringValue) else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        var metadata = AudioNowPlayingMetadata()
        metadata.title = await text(.commonIdentifierTitle)
        metadata.artist = await text(.commonIdentifierArtist)
        metadata.album = await text(.commonIdentifierAlbumName)
        if let tag = AVMetadataItem.metadataItems(from: tags, filteredByIdentifier: .commonIdentifierArtwork).first,
           let data = try? await tag.load(.dataValue), data.count <= 8 * 1024 * 1024 {
            let thumbnail = await Task.detached(priority: .utility) { () -> CGImage? in
                guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
                let options = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 512
                ] as CFDictionary
                return CGImageSourceCreateThumbnailAtIndex(source, 0, options)
            }.value
            if let thumbnail {
                let size = CGSize(width: thumbnail.width, height: thumbnail.height)
                metadata.artwork = MPMediaItemArtwork(boundsSize: size) { requestedSize in
                    NSImage(cgImage: thumbnail, size: requestedSize)
                }
            }
        }
        guard loadGeneration == generation, player.currentItem === item else { return }
        audioNowPlayingMetadata = metadata
    }

    private func systemAudioDetails(for track: AVAssetTrack) async -> (layout: String, codec: String) {
        guard let formats = try? await track.load(.formatDescriptions), let first = formats.first else {
            return ("", "")
        }
        let codec = CMFormatDescriptionGetMediaSubType(first)
        let channels = CMAudioFormatDescriptionGetStreamBasicDescription(first)?.pointee.mChannelsPerFrame ?? 0
        let consistentChannels = channels > 0 && formats.allSatisfy {
            CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee.mChannelsPerFrame == channels
        }
        let consistentCodec = codec != 0 && formats.allSatisfy { CMFormatDescriptionGetMediaSubType($0) == codec }
        return (
            consistentChannels ? LanguageHelper.channelDescription(channels: Int(channels)) : "",
            consistentCodec ? LanguageHelper.audioCodecDescription(codecID: codec.fourCCString) : ""
        )
    }

    private func extractTracks(from item: AVPlayerItem, generation: UInt) async {
        // Extract audible (audio) tracks
        var audios: [AudioTrack] = []
        var detectedSelectedAudio: AudioTrack? = nil

        if let audioGroup = try? await item.asset.loadMediaSelectionGroup(for: .audible) {
            let activeAudibleOption = item.currentMediaSelection.selectedMediaOption(in: audioGroup)
            // AVFoundation does not expose a track ID for a selection option.
            var singleStreamDetails = (layout: "", codec: "")
            if audioGroup.options.count == 1,
               let tracks = try? await item.asset.loadTracks(withMediaType: .audio),
               tracks.count == 1, let track = tracks.first {
                singleStreamDetails = await systemAudioDetails(for: track)
            }
            for (idx, option) in audioGroup.options.enumerated() {
                let displayName = option.displayName
                let lang = option.locale?.language.languageCode?.identifier ?? option.extendedLanguageTag ?? option.locale?.identifier
                
                let channelLayout = singleStreamDetails.layout
                let advertisedCodecs = Set(option.mediaSubTypes.map(\.uint32Value))
                var formatDesc = singleStreamDetails.codec
                if advertisedCodecs.count == 1, let codec = advertisedCodecs.first, codec != 0 {
                    formatDesc = LanguageHelper.audioCodecDescription(codecID: codec.fourCCString)
                }

                let trackTitle = LanguageHelper.formattedTrackTitle(
                    displayName: displayName,
                    language: lang,
                    details: channelLayout
                )

                let track = AudioTrack(
                    id: "av_audio_opt_\(idx)_\(displayName)_\(lang ?? "")",
                    title: trackTitle,
                    languageCode: lang,
                    channelLayout: channelLayout,
                    formatDescription: formatDesc,
                    avOption: option
                )
                audios.append(track)
                if activeAudibleOption == option {
                    detectedSelectedAudio = track
                }
            }
        }

        if audios.isEmpty, let tracks = try? await item.asset.loadTracks(withMediaType: .audio) {
            for (idx, track) in tracks.enumerated() {
                let extendedTag = try? await track.load(.extendedLanguageTag)
                let languageCode = try? await track.load(.languageCode)
                let lang = extendedTag ?? languageCode
                let (channelLayout, formatDesc) = await systemAudioDetails(for: track)
                let trackTitle = LanguageHelper.formattedTrackTitle(
                    displayName: "Track \(idx + 1)",
                    language: lang,
                    details: channelLayout
                )
                let audioTrack = AudioTrack(
                    id: "av_audio_track_\(track.trackID)_\(idx)",
                    title: trackTitle,
                    languageCode: lang,
                    channelLayout: channelLayout,
                    formatDescription: formatDesc,
                    avOption: nil,
                    trackNumber: UInt64(track.trackID)
                )
                audios.append(audioTrack)
            }
        }

        guard loadGeneration == generation, player.currentItem === item else { return }
        self.availableAudioTracks = audios
        if let preferred = audios.first(where: { $0.trackNumber == self.nativePipeline.activeAudioTrackNumber }) {
            self.selectedAudioTrack = preferred
            self.selectAudioTrack(preferred)
        } else {
            self.selectedAudioTrack = detectedSelectedAudio ?? audios.first
        }

        // Extract legible (subtitles) tracks
        var subs: [SubtitleTrack] = [SubtitleTrack.off]
        var detectedSelectedSub: SubtitleTrack? = nil

        if let subtitleGroup = try? await item.asset.loadMediaSelectionGroup(for: .legible) {
            let activeLegibleOption = item.currentMediaSelection.selectedMediaOption(in: subtitleGroup)
            for (idx, option) in subtitleGroup.options.enumerated() {
                let title = option.displayName
                let lang = option.locale?.language.languageCode?.identifier ?? option.extendedLanguageTag ?? option.locale?.identifier
                let displayTitle = LanguageHelper.formattedTrackTitle(displayName: title, language: lang)
                let track = SubtitleTrack(
                    id: "av_sub_opt_\(idx)_\(title)_\(lang ?? "")",
                    title: displayTitle,
                    languageCode: lang,
                    isExternal: false,
                    avOption: option
                )
                subs.append(track)
                if activeLegibleOption == option {
                    detectedSelectedSub = track
                }
            }
        }

        if subs.count <= 1, let tracks = try? await item.asset.loadTracks(withMediaType: .subtitle) {
            for (idx, track) in tracks.enumerated() {
                let extendedTag = try? await track.load(.extendedLanguageTag)
                let languageCode = try? await track.load(.languageCode)
                let lang = extendedTag ?? languageCode
                let title = LanguageHelper.formattedTrackTitle(displayName: "Subtitle \(idx + 1)", language: lang)
                subs.append(SubtitleTrack(
                    id: "av_sub_track_\(track.trackID)_\(idx)",
                    title: title,
                    languageCode: lang,
                    isExternal: false,
                    avOption: nil,
                    trackNumber: UInt64(track.trackID)
                ))
            }
        }

        guard loadGeneration == generation, player.currentItem === item else { return }
        let externalSelection = self.selectedSubtitleTrack.isExternal ? self.selectedSubtitleTrack : nil
        self.availableSubtitleTracks = subs + self.availableSubtitleTracks.filter(\.isExternal)
        if let externalSelection {
            self.selectSubtitleTrack(externalSelection)
        } else {
            self.selectedSubtitleTrack = detectedSelectedSub ?? SubtitleTrack.off
        }
    }

    private func friendlyCodecName(_ fourCC: String) -> String {
        switch fourCC.lowercased() {
        case "avc1", "h264": return "H.264 / AVC (Apple Silicon HW)"
        case "hvc1", "hev1": return "HEVC / H.265 (Apple Silicon HW)"
        case "dvh1", "dvhe": return "Dolby Vision HEVC (Apple Silicon HW)"
        case "apch", "apcn", "apcs", "apco", "ap4h", "ap4x":
            return AppleSiliconMetrics.shared.supportsHardwareProRes ? "Apple ProRes (Hardware ASIC)" : "Apple ProRes (Apple Silicon)"
        case "av01":
            return AppleSiliconMetrics.shared.supportsHardwareAV1Decode ? "AV1 (Apple Silicon HW ASIC)" : "AV1 (Apple Silicon Accelerated)"
        case "vp09": return "VP9 (Apple Silicon Accelerated)"
        default: return fourCC.uppercased()
        }
    }

    private func friendlyColorPrimaries(_ primaries: String) -> String {
        if primaries.contains("2020") {
            return "BT.2020 Wide Color (HDR)"
        } else if primaries.contains("P3") || primaries.contains("DCI") {
            return "Display P3 Wide Color"
        } else {
            return "BT.709 Standard Color"
        }
    }
}

// MARK: - Security Scoped Resource Box
private final class SecurityScopedBox: @unchecked Sendable {
    var url: URL? {
        didSet {
            oldValue?.stopAccessingSecurityScopedResource()
        }
    }

    deinit {
        url?.stopAccessingSecurityScopedResource()
    }
}

// MARK: - FourCC Helper
private extension FourCharCode {
    var fourCCString: String {
        let bytes: [CChar] = [
            CChar((self >> 24) & 0xff),
            CChar((self >> 16) & 0xff),
            CChar((self >> 8) & 0xff),
            CChar(self & 0xff),
            0
        ]
        return String(cString: bytes).trimmingCharacters(in: .whitespaces)
    }
}
