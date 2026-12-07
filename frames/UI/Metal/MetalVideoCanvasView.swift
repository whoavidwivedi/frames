//
//  MetalVideoCanvasView.swift
//  frames
//
//  Zero-copy Metal 3 HDR Presentation Canvas with 120Hz ProMotion
//  display link synchronization and dynamic Extended Dynamic Range (EDR).
//

import SwiftUI
import AppKit
import Metal
import QuartzCore
import CoreVideo
import CoreMedia
import AVFoundation
import IOKit.ps

// MARK: - Zero-Copy CMSampleBuffer Factory

public enum SampleBufferFactory {
    private static func extractDouble(from pixelBuffer: CVPixelBuffer, key: String) -> Double? {
        (CVBufferCopyAttachment(pixelBuffer, key as CFString, nil) as? NSNumber)?.doubleValue
    }

    /// Zero-copy wraps a decoded CVPixelBuffer into a hardware-scannable CMSampleBuffer.
    public static func makeSampleBuffer(
        from pixelBuffer: CVPixelBuffer,
        presentationTimeStamp: CMTime = .invalid,
        duration: CMTime = .invalid,
        displayImmediately: Bool = true,
        reusing cachedFormatDescription: CMVideoFormatDescription? = nil
    ) -> CMSampleBuffer? {
        let format: CMVideoFormatDescription
        if let cachedFormatDescription,
           CMVideoFormatDescriptionMatchesImageBuffer(cachedFormatDescription, imageBuffer: pixelBuffer) {
            format = cachedFormatDescription
        } else {
            var description: CMVideoFormatDescription?
            let status = CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescriptionOut: &description
            )
            guard status == noErr, let description else { return nil }
            format = description
        }

        let pts: CMTime
        if presentationTimeStamp.isNumeric {
            pts = presentationTimeStamp
        } else if let seconds = extractDouble(from: pixelBuffer, key: "FramesPTS"), seconds.isFinite {
            pts = CMTime(seconds: seconds, preferredTimescale: 60_000)
        } else if displayImmediately {
            pts = .zero
        } else {
            return nil
        }
        guard pts.isNumeric else { return nil }

        let frameDuration: CMTime
        if duration.isNumeric && duration > .zero {
            frameDuration = duration
        } else if let seconds = extractDouble(from: pixelBuffer, key: "FramesDuration"),
                  seconds.isFinite && seconds > 0 {
            frameDuration = CMTime(seconds: seconds, preferredTimescale: 60_000)
        } else {
            frameDuration = displayImmediately ? CMTime(value: 1, timescale: 60) : .invalid
        }

        var timingInfo = CMSampleTimingInfo(
            duration: frameDuration,
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )

        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: format,
            sampleTiming: &timingInfo,
            sampleBufferOut: &sampleBuffer
        )

        guard status == noErr, let sample = sampleBuffer else {
            return nil
        }

        if displayImmediately {
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
               CFArrayGetCount(attachments) > 0 {
                let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
                CFDictionarySetValue(
                    dict,
                    Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                    Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
                )
            }
        }

        return sample
    }
}

public final class NativeMetalView: NSView {
    
    // MARK: - Properties
    
    public let renderer: MetalVideoRenderer?
    public private(set) var metalLayer: CAMetalLayer?
    public private(set) var sampleBufferDisplayLayer: AVSampleBufferDisplayLayer?
    private static let plainSystemLayerExperiment =
        ProcessInfo.processInfo.environment["FRAMES_EXPERIMENT_PLAIN_VIDEO_LAYER"] == "1"
    private let usesTimedSystemLayer: Bool
    private let usesPlainSystemLayer: Bool
    private let displaySynchronizer = AVSampleBufferRenderSynchronizer()
    private var displayReceiver: AVSampleBufferVideoRenderer.Receiver?
    private var displayEnqueueTask: Task<Void, Never>?
    private var displayFlushTask: Task<Void, Never>?
    private var removeDisplayedImageOnFlush = false
    private var redrawAfterEnqueue = false
    private var formatDescription: CMVideoFormatDescription?
    private var lastEnqueuedBuffer: CVPixelBuffer?
    private var displayLink: CADisplayLink?
    private let displaySleep = PlaybackDisplaySleepAssertion()
    private var settingsObserver: AnyObject?
    private var powerSource: CFRunLoopSource?
    public private(set) var needsRender = true
    private var isPlaying = false
    private var videoFrameRate: Float = 60.0
    
    public var onFrameRequested: (@MainActor () -> CVPixelBuffer?)?

    /// Active video frame buffer synchronized across both presentation engines
    public var currentBuffer: CVPixelBuffer? {
        return renderer?.currentBuffer ?? lastEnqueuedBuffer
    }
    
    // MARK: - Init
    
    public convenience init(renderer: MetalVideoRenderer?) {
        self.init(renderer: renderer, usesPlainSystemLayer: Self.plainSystemLayerExperiment)
    }

    init(
        renderer: MetalVideoRenderer?,
        usesPlainSystemLayer: Bool,
        usesTimedSystemLayer: Bool = ProcessInfo.processInfo.environment["FRAMES_EXPERIMENT_TIMED_VIDEO_LAYER"] == "1"
    ) {
        self.renderer = renderer
        self.usesPlainSystemLayer = usesPlainSystemLayer
        self.usesTimedSystemLayer = usesTimedSystemLayer
        super.init(frame: .zero)
        self.wantsLayer = true
        setupMetalLayer()
        registerSettingsObserver()
    }
    
    required init?(coder: NSCoder) {
        self.renderer = MetalVideoRenderer()
        self.usesTimedSystemLayer = false
        self.usesPlainSystemLayer = Self.plainSystemLayerExperiment
        super.init(coder: coder)
        self.wantsLayer = true
        setupMetalLayer()
        registerSettingsObserver()
    }
    
    deinit {
        stopDisplayLink()
        NotificationCenter.default.removeObserver(self)
        if let obs = settingsObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }
    
    private func registerSettingsObserver() {
        settingsObserver = NotificationCenter.default.addObserver(
            forName: SettingsManager.presentationEngineDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.applySettings()
        }
    }
    
    // MARK: - Setup
    
    private func setupMetalLayer() {
        guard let renderer = renderer else { return }
        
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.pixelFormat = .rgba16Float
        // Dynamic Range & Color Space configuration matching SettingsManager
        let hdrMode = SettingsManager.shared.hdrToneMapping
        if hdrMode == .sdrOnly {
            layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
            layer.wantsExtendedDynamicRangeContent = false
        } else {
            layer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
            layer.wantsExtendedDynamicRangeContent = true
        }
        layer.presentsWithTransaction = false
        layer.framebufferOnly = true
        layer.allowsNextDrawableTimeout = true
        layer.isOpaque = true
        
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        layer.frame = bounds
        layer.contentsScale = scale
        layer.drawableSize = convertToBacking(bounds).size
        
        if usesPlainSystemLayer {
            playbackSignposter.emitEvent("Plain System Presenter Host Active")
            let host = CALayer()
            host.backgroundColor = CGColor(gray: 0, alpha: 1)
            host.isOpaque = true
            self.layer = host
        } else {
            self.layer = layer
        }
        self.metalLayer = layer
        self.canDrawSubviewsIntoLayer = false

        // System video presentation layer.
        let sbdl = AVSampleBufferDisplayLayer()
        sbdl.preventsDisplaySleepDuringVideoPlayback = false
        sbdl.videoGravity = .resizeAspect
        sbdl.isOpaque = true
        sbdl.frame = bounds
        sbdl.contentsScale = scale
        if !usesPlainSystemLayer { layer.addSublayer(sbdl) }
        self.sampleBufferDisplayLayer = sbdl
        displayReceiver = displaySynchronizer.sampleBufferReceiver(adding: sbdl.sampleBufferRenderer)
        displaySynchronizer.delaysRateChangeUntilHasSufficientMediaData = false
        displaySynchronizer.setRate(1, time: .zero)
        
        updatePresentationEngineLayers()
        
        // Single-frame listener for seeks / paused scrubbing updates
        renderer.onFrameAvailable = { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                // Avoid redundant rendering if display link is already actively ticking
                if self.renderer?.currentBuffer == nil {
                    self.lastEnqueuedBuffer = nil
                    self.redrawAfterEnqueue = false
                    self.displaySleep.setActive(false)
                    self.formatDescription = nil
                    self.flushDirectDisplay(removingDisplayedImage: true)
                }
                if !self.isPlaying {
                    self.needsRender = true
                    self.renderNow()
                }
            }
        }
    }

    private func updatePresentationEngineLayers() {
        let isDirect = (SettingsManager.shared.effectivePresentationEngine == .directHardwareScanout)
        sampleBufferDisplayLayer?.isHidden = !isDirect
        guard usesPlainSystemLayer, let host = layer,
              let systemLayer = sampleBufferDisplayLayer, let metalLayer else { return }

        // Keep the inactive presenter detached so the experiment isolates layer
        // composition without changing timing, decode, or frame selection.
        let activeLayer: CALayer = isDirect ? systemLayer : metalLayer
        let inactiveLayer: CALayer = isDirect ? metalLayer : systemLayer
        guard activeLayer.superlayer !== host else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        inactiveLayer.removeFromSuperlayer()
        host.addSublayer(activeLayer)
        CATransaction.commit()
    }

    public override var isOpaque: Bool {
        return true
    }

    public private(set) var isDecoupledFullscreen: Bool = false

    /// Decouples transparent overlay views and subview compositing in fullscreen mode
    /// to grant macOS WindowServer direct hardware plane scanout promotion.
    public func decoupleOverlaysForFullscreen(_ decouple: Bool) {
        guard decouple != isDecoupledFullscreen else { return }
        self.isDecoupledFullscreen = decouple
        if let layer = metalLayer {
            layer.isOpaque = true
        }
        if let sbdl = sampleBufferDisplayLayer {
            sbdl.isOpaque = true
        }
        if decouple {
            self.canDrawSubviewsIntoLayer = false
        }
    }
    
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeScreenNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowScreenDidChange(_:)),
                name: NSWindow.didChangeScreenNotification, object: window
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowOcclusionDidChange(_:)),
                name: NSWindow.didChangeOcclusionStateNotification, object: window
            )
        }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        metalLayer?.frame = bounds
        metalLayer?.contentsScale = scale
        let backingSize = convertToBacking(bounds).size
        if backingSize.width > 0 && backingSize.height > 0 {
            metalLayer?.drawableSize = backingSize
        }
        sampleBufferDisplayLayer?.frame = bounds
        sampleBufferDisplayLayer?.contentsScale = scale
        if window != nil {
            startDisplayLink()
            updateFrameRateCadence()
        } else {
            stopDisplayLink()
        }
        presentationVisibilityDidChange()
    }
    
    public override func viewDidHide() {
        super.viewDidHide()
        presentationVisibilityDidChange()
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        presentationVisibilityDidChange()
    }

    @objc private func windowOcclusionDidChange(_ notification: Notification) {
        presentationVisibilityDidChange()
    }

    @objc private func windowScreenDidChange(_ notification: Notification) {
        updateFrameRateCadence()
    }

    weak var playbackPipeline: PlaybackPipeline? {
        didSet {
            NotificationCenter.default.removeObserver(self, name: PlaybackPipeline.presentationSeekNotification, object: nil)
            if playbackPipeline != nil {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(playbackDidSeek(_:)),
                    name: PlaybackPipeline.presentationSeekNotification, object: nil
                )
            }
        }
    }

    @objc private func playbackDidSeek(_ notification: Notification) {
        guard let source = notification.object as? PlaybackPipeline, source === playbackPipeline,
              sampleBufferDisplayLayer?.isHidden == false else { return }
        lastEnqueuedBuffer = nil
        redrawAfterEnqueue = false
        needsRender = false
        flushDirectDisplay(removingDisplayedImage: true)
    }

    func detachPlaybackPipeline() {
        playbackPipeline?.setVideoSurface(ObjectIdentifier(self), visible: false)
        playbackPipeline = nil
    }

    private func presentationVisibilityDidChange() {
        let visible = isVideoPresentationVisible
        playbackPipeline?.setVideoSurface(ObjectIdentifier(self), visible: visible) { [weak self] in
            guard let display = self?.sampleBufferDisplayLayer, !display.isHidden else { return nil }
            return display.sampleBufferRenderer.displayedPixelBuffer()
        }
        displayLink?.isPaused = !isPlaying || (!visible && playbackPipeline != nil)
        displaySleep.setActive(isPlaying && visible && currentBuffer != nil)
        if !visible { needsRender = true }
        if visible && !isPlaying && needsRender {
            renderNow()
        }
    }

    public override func layout() {
        super.layout()
        updateLayerGeometry()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateLayerGeometry()
    }

    private func updateLayerGeometry() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        if let metalLayer = metalLayer {
            metalLayer.frame = bounds
            metalLayer.contentsScale = scale
            let backingSize = convertToBacking(bounds).size
            if backingSize.width > 0 && backingSize.height > 0 {
                metalLayer.drawableSize = backingSize
            }
        }
        if let sbdl = sampleBufferDisplayLayer {
            sbdl.frame = bounds
            sbdl.contentsScale = scale
        }
        CATransaction.commit()
        needsRender = true
        if !isPlaying && currentBuffer != nil && bounds.width > 0 && bounds.height > 0 {
            renderNow()
        }
    }
    
    // MARK: - Display Link Pacing & Dynamic Frame Rate Cadence
    
    public func setPlaybackState(isPlaying: Bool, frameRate: Float) {
        let fps = frameRate.isFinite && frameRate > 0 ? frameRate : 60
        guard isPlaying != self.isPlaying || fps != videoFrameRate else { return }
        let playbackChanged = isPlaying != self.isPlaying
        self.isPlaying = isPlaying
        videoFrameRate = fps
        if playbackChanged && usesTimedSystemLayer && sampleBufferDisplayLayer?.isHidden == false {
            displaySynchronizer.setRate(isPlaying ? 1 : 0, time: .invalid)
            if !isPlaying {
                // Discard scheduled work, then present the retained frame once
                // using the paused path. This also preserves the final frame at EOF.
                redrawAfterEnqueue = currentBuffer != nil
                flushDirectDisplay()
            }
        }
        if playbackChanged && !isPlaying && !usesTimedSystemLayer && currentBuffer != nil {
            renderNow()
        }
        if isPlaying { updateFrameRateCadence() }
        presentationVisibilityDidChange()
    }

    private func updateFrameRateCadence() {
        guard let link = displayLink else { return }
        let settings = SettingsManager.shared
        let screenRate = window?.screen?.maximumFramesPerSecond ?? NSScreen.main?.maximumFramesPerSecond ?? 60
        link.preferredFrameRateRange = Self.presentationCadence(
            framesPerSecond: videoFrameRate, displayMaximum: Float(screenRate),
            proMotionSync: settings.proMotionSyncEnabled,
            conserveBattery: settings.batterySaverGuardEnabled && settings.isBatteryBelowTwentyPercent
        )
    }

    static func presentationCadence(framesPerSecond: Float, displayMaximum: Float,
                                    proMotionSync: Bool, conserveBattery: Bool) -> CAFrameRateRange {
        let displayRate = displayMaximum.isFinite && displayMaximum > 0 ? displayMaximum : 60
        let ceiling = proMotionSync ? displayRate : min(60, displayRate)
        let sourceRate = framesPerSecond.isFinite && framesPerSecond > 0 ? framesPerSecond : 60
        let needed = min(ceiling, sourceRate.rounded(.up))

        if conserveBattery {
            // Select a divisor of the display refresh rate so a 60 Hz panel
            // can use 30 Hz for film without limiting a 120 fps stream to 60.
            let minimum = max(needed, min(20, ceiling))
            let divisor = max(1, (displayRate / minimum).rounded(.down))
            let preferred = min(ceiling, displayRate / divisor)
            return CAFrameRateRange(minimum: preferred, maximum: preferred, preferred: preferred)
        }

        var preferred = min(ceiling, 60)
        if proMotionSync, (23..<25).contains(sourceRate), displayRate >= 96 {
            preferred = 48
        } else if needed > preferred {
            preferred = ceiling
        }
        let minimum = min(preferred, max(needed, min(24, ceiling)))
        let maximum = max(preferred, min(ceiling, 60))
        return CAFrameRateRange(minimum: minimum, maximum: maximum, preferred: preferred)
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let link = self.displayLink(target: self, selector: #selector(displayLinkDidFire(_:)))
        self.displayLink = link
        let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            // Installed on the main run loop and invalidated before the view detaches.
            MainActor.assumeIsolated {
                Unmanaged<NativeMetalView>.fromOpaque(context).takeUnretainedValue().updateFrameRateCadence()
            }
        }, Unmanaged.passUnretained(self).toOpaque())?.takeRetainedValue()
        if let source {
            powerSource = source
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }
        updateFrameRateCadence()
        link.add(to: .main, forMode: .common)
        // Keep CADisplayLink paused when not playing to eliminate idle CPU/GPU consumption
        link.isPaused = !isPlaying
    }
    
    public func applySettings() {
        let settings = SettingsManager.shared
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        if let layer = metalLayer {
            layer.frame = bounds
            layer.contentsScale = scale
            layer.drawableSize = convertToBacking(bounds).size
            layer.isOpaque = true
            let hdrMode = settings.hdrToneMapping
            if hdrMode == .sdrOnly {
                layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
                layer.wantsExtendedDynamicRangeContent = false
            } else {
                layer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
                layer.wantsExtendedDynamicRangeContent = true
            }
        }
        if let sbdl = sampleBufferDisplayLayer {
            sbdl.isOpaque = true
            sbdl.videoGravity = .resizeAspect
            sbdl.frame = bounds
            sbdl.contentsScale = scale
        }
        updatePresentationEngineLayers()
        if sampleBufferDisplayLayer?.isHidden == true {
            flushDirectDisplay()
        }
        updateFrameRateCadence()
        needsRender = true
        // While playing, the display link presents the next frame with the new settings.
        // Rendering here as well would re-enqueue the current frame off-cadence.
        if !isPlaying {
            renderNow()
        }
    }
    
    private func stopDisplayLink() {
        if let powerSource {
            CFRunLoopSourceInvalidate(powerSource)
            self.powerSource = nil
        }
        displayLink?.invalidate()
        displayLink = nil
    }
    
    @objc private func displayLinkDidFire(_ sender: CADisplayLink) {
        let nextBuffer = onFrameRequested?()
        guard nextBuffer != nil || needsRender else { return }
        // Keep the playback clock and decoder draining while the window is covered.
        // Retain the latest frame so restoring visibility can redraw immediately.
        guard isVideoPresentationVisible else {
            if let nextBuffer { renderer?.setBufferForDisplay(nextBuffer) }
            needsRender = true
            return
        }
        let buffer = nextBuffer ?? currentBuffer
        displaySleep.setActive(isPlaying && buffer != nil)
        needsRender = false
        if sampleBufferDisplayLayer?.isHidden == false {
            if let buffer { presentDirectHardwareBuffer(buffer) }
        } else if let renderer, let layer = metalLayer {
            if let nextBuffer { renderer.setBufferForDisplay(nextBuffer) }
            renderer.render(to: layer)
        }
    }

    /// Redraws a paused frame after a seek, resize, or presentation setting change.
    public func renderNow() {
        guard window == nil || isVideoPresentationVisible else {
            needsRender = true
            return
        }
        needsRender = false
        if sampleBufferDisplayLayer?.isHidden == false {
            if let buffer = currentBuffer { presentDirectHardwareBuffer(buffer) }
        } else if let renderer, let layer = metalLayer {
            renderer.render(to: layer)
        }
    }

    public func presentDirectHardwareBuffer(_ buffer: CVPixelBuffer) {
        lastEnqueuedBuffer = buffer
        renderer?.setBufferForDisplay(buffer)
        guard let receiver = displayReceiver else { return }
        // Hold only the newest frame while the receiver is busy. Submit it when
        // the receiver is free, even if playback pauses or reaches EOF meanwhile.
        guard displayEnqueueTask == nil, displayFlushTask == nil else {
            redrawAfterEnqueue = true
            return
        }
        redrawAfterEnqueue = false
        let scheduledPTS: CMTime
        if usesTimedSystemLayer, isPlaying, let playbackPipeline,
           let pts = (CVBufferCopyAttachment(buffer, "FramesPTS" as CFString, nil) as? NSNumber)?.doubleValue,
           pts.isFinite {
            let delay = playbackPipeline.presentationDelay(forPTS: pts)
            scheduledPTS = displaySynchronizer.currentTime() + CMTime(seconds: delay, preferredTimescale: 60_000)
        } else {
            scheduledPTS = .invalid
        }
        guard let sample = SampleBufferFactory.makeSampleBuffer(
            from: buffer, presentationTimeStamp: scheduledPTS, displayImmediately: !scheduledPTS.isNumeric,
            reusing: formatDescription
        ) else { return }
        formatDescription = CMSampleBufferGetFormatDescription(sample)
        let ready = CMReadySampleBuffer<CMSampleBuffer.DynamicContent>(unsafeBuffer: sample)
        displayEnqueueTask = Task { [weak self] in
            let result = Task.isCancelled ? nil : try? await receiver.enqueue(ready)
            guard let self else { return }
            self.displayEnqueueTask = nil
            if case .cancelledDueToFlushRequiredToResume? = result {
                if self.displayFlushTask == nil {
                    self.flushDirectDisplay()
                }
                return
            }
            if self.redrawAfterEnqueue, self.displayFlushTask == nil {
                self.redrawAfterEnqueue = false
                if self.sampleBufferDisplayLayer?.isHidden == false { self.renderNow() }
            }
        }
    }

    func flushDirectDisplay(removingDisplayedImage: Bool = false) {
        guard let receiver = displayReceiver else { return }
        removeDisplayedImageOnFlush = removeDisplayedImageOnFlush || removingDisplayedImage
        guard displayFlushTask == nil else { return }
        let pendingEnqueue = displayEnqueueTask
        pendingEnqueue?.cancel()
        displayFlushTask = Task { [weak self] in
            guard let self else { return }
            if let pendingEnqueue {
                // A flush releases a sender waiting for receiver readiness.
                // Flush again after that sender exits to discard any frame it
                // committed while the first flush was starting.
                await receiver.flush(removingDisplayedImage: self.removeDisplayedImageOnFlush)
                await pendingEnqueue.value
            }
            repeat {
                let removeImage = self.removeDisplayedImageOnFlush
                self.removeDisplayedImageOnFlush = false
                await receiver.flush(removingDisplayedImage: removeImage)
            } while self.removeDisplayedImageOnFlush
            self.displayFlushTask = nil
            if self.redrawAfterEnqueue {
                self.redrawAfterEnqueue = false
                if self.sampleBufferDisplayLayer?.isHidden == false { self.renderNow() }
            }
        }
    }
}

public typealias VideoPresentationCanvasView = MetalVideoCanvasView

// MARK: - SwiftUI Representable

public struct MetalVideoCanvasView: NSViewRepresentable {
    public let renderer: MetalVideoRenderer?
    public var isPlaying: Bool = true
    public var videoFrameRate: Float = 60.0
    public var isDecoupledFullscreen: Bool = false
    var playbackPipeline: PlaybackPipeline?
    public var onFrameRequested: (@MainActor () -> CVPixelBuffer?)?
    
    public init(
        renderer: MetalVideoRenderer?,
        isPlaying: Bool = true,
        videoFrameRate: Float = 60.0,
        isDecoupledFullscreen: Bool = false,
        playbackPipeline: PlaybackPipeline? = nil,
        onFrameRequested: (@MainActor () -> CVPixelBuffer?)? = nil
    ) {
        self.renderer = renderer
        self.isPlaying = isPlaying
        self.videoFrameRate = videoFrameRate
        self.isDecoupledFullscreen = isDecoupledFullscreen
        self.playbackPipeline = playbackPipeline
        self.onFrameRequested = onFrameRequested
    }
    
    public func makeNSView(context: Context) -> NativeMetalView {
        let view = NativeMetalView(renderer: renderer)
        view.playbackPipeline = playbackPipeline
        view.onFrameRequested = onFrameRequested
        view.setPlaybackState(isPlaying: isPlaying, frameRate: videoFrameRate)
        view.decoupleOverlaysForFullscreen(isDecoupledFullscreen)
        return view
    }
    
    public static func dismantleNSView(_ nsView: NativeMetalView, coordinator: ()) {
        nsView.detachPlaybackPipeline()
    }

    public func updateNSView(_ nsView: NativeMetalView, context: Context) {
        nsView.onFrameRequested = onFrameRequested
        nsView.setPlaybackState(isPlaying: isPlaying, frameRate: videoFrameRate)
        nsView.decoupleOverlaysForFullscreen(isDecoupledFullscreen)
        // Settings changes arrive through presentationEngineDidChangeNotification. Reapplying
        // the full layer configuration (and re-rendering) on every SwiftUI update caused
        // redundant drawable work and off-cadence frame enqueues during playback.
    }
}
