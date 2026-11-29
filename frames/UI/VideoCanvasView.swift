import SwiftUI
import AVFoundation
import AVKit
import AppKit
import IOKit.pwr_mgt

public struct VideoCanvasView: NSViewRepresentable {
    public let player: AVPlayer
    private let allowsSystemPictureInPicture: Bool
    public var onSingleClick: () -> Void
    public var onDoubleClick: () -> Void

    public init(
        player: AVPlayer,
        allowsSystemPictureInPicture: Bool = false,
        onSingleClick: @escaping () -> Void = {},
        onDoubleClick: @escaping () -> Void = {}
    ) {
        self.player = player
        self.allowsSystemPictureInPicture = allowsSystemPictureInPicture
        self.onSingleClick = onSingleClick
        self.onDoubleClick = onDoubleClick
    }

    public func makeNSView(context: Context) -> PlayerContainerNSView {
        let view = PlayerContainerNSView()
        view.setPlayer(player)
        if allowsSystemPictureInPicture { view.enableSystemPictureInPicture() }
        view.onSingleClick = onSingleClick
        view.onDoubleClick = onDoubleClick
        return view
    }

    public func updateNSView(_ nsView: PlayerContainerNSView, context: Context) {
        nsView.setPlayer(player)
        nsView.onSingleClick = onSingleClick
        nsView.onDoubleClick = onDoubleClick
    }
}

public final class PlayerContainerNSView: NSView {
    public let playerLayer = AVPlayerLayer()
    public var onSingleClick: (() -> Void)?
    public var onDoubleClick: (() -> Void)?

    private var clickTimer: Timer?
    private let displaySleep = PlaybackDisplaySleepAssertion()
    private var playbackObservation: NSKeyValueObservation?
    private var displayReadyObservation: NSKeyValueObservation?
    private(set) var systemPictureInPictureController: AVPictureInPictureController?

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupLayer()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupLayer()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func setPlayer(_ player: AVPlayer) {
        guard playerLayer.player !== player else { return }
        playerLayer.player = player
        // The same visibility policy owns idle-display sleep for both presenters.
        player.preventsDisplaySleepDuringVideoPlayback = false
        playbackObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in self?.updateDisplaySleep() }
        }
        displayReadyObservation = playerLayer.observe(\.isReadyForDisplay, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in self?.updateDisplaySleep() }
        }
        updateDisplaySleep()
    }

    func enableSystemPictureInPicture() {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        systemPictureInPictureController = AVPictureInPictureController(playerLayer: playerLayer)
        PictureInPictureManager.shared.registerVideoCanvas(self)
    }

    @objc private func windowOcclusionDidChange(_ notification: Notification) {
        updateDisplaySleep()
    }

    private func updateDisplaySleep() {
        displaySleep.setActive(
            isVideoPresentationVisible && playerLayer.isReadyForDisplay
                && playerLayer.player?.timeControlStatus == .playing
        )
    }

    private func setupLayer() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor

        playerLayer.videoGravity = .resizeAspect
        playerLayer.needsDisplayOnBoundsChange = true
        layer?.addSublayer(playerLayer)
    }

    public override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        if let window = window {
            playerLayer.contentsScale = window.backingScaleFactor
        }
        CATransaction.commit()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        if let window {
            playerLayer.contentsScale = window.backingScaleFactor
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowOcclusionDidChange(_:)),
                name: NSWindow.didChangeOcclusionStateNotification, object: window
            )
        }
        updateDisplaySleep()
    }

    public override func viewDidHide() {
        super.viewDidHide()
        updateDisplaySleep()
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        updateDisplaySleep()
    }

    public override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            clickTimer?.invalidate()
            clickTimer = nil
            onDoubleClick?()
        } else if event.clickCount == 1 {
            clickTimer?.invalidate()
            clickTimer = Timer.scheduledTimer(withTimeInterval: 0.22, repeats: false) { [weak self] _ in
                self?.onSingleClick?()
            }
        }
    }
}

extension NSView {
    var isVideoPresentationVisible: Bool {
        !isHiddenOrHasHiddenAncestor && window?.occlusionState.contains(.visible) == true
    }
}

/// Prevents automatic display sleep while a playable video has a visible consumer.
final class PlaybackDisplaySleepAssertion {
    private var id: IOPMAssertionID = 0
    private var requested = false

    func setActive(_ active: Bool) {
        guard active != requested else { return }
        requested = active
        if active {
            playbackSignposter.emitEvent("Visible Video Playback Started")
            var assertion: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Frames visible video playback" as CFString,
                &assertion
            )
            if result == kIOReturnSuccess {
                id = assertion
            }
        } else {
            playbackSignposter.emitEvent("Visible Video Playback Stopped")
            if id != 0 {
                IOPMAssertionRelease(id)
                id = 0
            }
        }
    }

    deinit {
        if id != 0 { IOPMAssertionRelease(id) }
    }
}
