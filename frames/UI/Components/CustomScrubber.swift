import SwiftUI

public struct CustomScrubber: View {
    @Bindable var engine: VideoPlayerEngine

    @FocusState private var hasKeyboardFocus: Bool
    private let onFocusChange: (Bool) -> Void

    @State private var scrubProgress: Double?
    @State private var wasPlayingBeforeScrub = false
    @State private var scrubGeneration: UInt?

    public init(engine: VideoPlayerEngine, onFocusChange: @escaping (Bool) -> Void = { _ in }) {
        self.engine = engine
        self.onFocusChange = onFocusChange
    }

    public var body: some View {
        let clock = engine.clockStore
        let duration = clock.duration
        let canSeek = duration.isFinite && duration > 0
        let position = canSeek && clock.currentTime.isFinite ? min(max(clock.currentTime / duration, 0), 1) : 0
        let progress = scrubGeneration == engine.loadGeneration ? scrubProgress ?? position : position

        Slider(
            value: Binding(
                get: { progress },
                set: { newValue in
                    guard canSeek else { return }
                    let isDragging = scrubProgress != nil
                    if isDragging {
                        guard scrubGeneration == engine.loadGeneration else { return }
                        scrubProgress = newValue
                    }
                    engine.seek(to: newValue * duration, exact: !isDragging)
                }
            ),
            in: 0...1,
            onEditingChanged: { editing in
                if editing {
                    guard canSeek else { return }
                    scrubGeneration = engine.loadGeneration
                    scrubProgress = position
                    wasPlayingBeforeScrub = engine.isPlaying
                    if wasPlayingBeforeScrub { engine.pause() }
                    engine.isScrubbing = true
                } else if let target = scrubProgress {
                    let matchesCurrentFile = scrubGeneration == engine.loadGeneration
                    scrubProgress = nil
                    scrubGeneration = nil
                    guard matchesCurrentFile, canSeek else { return }
                    engine.seek(to: target * duration, exact: true)
                    engine.endScrubbing()
                    if wasPlayingBeforeScrub { engine.play() }
                }
            }
        )
        .focused($hasKeyboardFocus)
        .onChange(of: hasKeyboardFocus) { _, focused in
            engine.timelineHasKeyboardFocus = focused
            onFocusChange(focused)
        }
        .onDisappear {
            if hasKeyboardFocus {
                engine.timelineHasKeyboardFocus = false
                onFocusChange(false)
            }
        }
        .pointingHand()
        .controlSize(.small)
        .disabled(!canSeek)
        .accessibilityLabel("Playback position")
        .accessibilityValue("\(TimeFormatting.format(seconds: progress * duration)) of \(TimeFormatting.format(seconds: duration))")
    }
}
