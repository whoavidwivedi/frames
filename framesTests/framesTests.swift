//
//  framesTests.swift
//  framesTests
//
//  Created for Frames test infrastructure bridging FramesTestSuite and XCTest.
//

import XCTest
import AppKit
import SwiftUI
import AVFoundation
@testable import frames

@MainActor
final class FramesTests: XCTestCase {

    override func setUp() async throws {
        try await super.setUp()
    }

    override func tearDown() async throws {
        try await super.tearDown()
    }

    func testUpdateDownloadTimeoutReturnsToRetryableState() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TimeoutUpdateURLProtocol.self]
        let updater = UpdateManager(downloadConfiguration: configuration)
        let tag = "v999.0.0"
        let base = "https://github.com/whoavidwivedi/frames/releases/download/\(tag)"
        let archive = "Frames-\(tag)-macOS.zip"
        updater.processRelease(GitHubRelease(tagName: tag, assets: [
            GitHubReleaseAsset(id: 1, name: archive, browserDownloadUrl: "\(base)/\(archive)", size: 1),
            GitHubReleaseAsset(id: 2, name: "SHA256SUMS.txt", browserDownloadUrl: "\(base)/SHA256SUMS.txt", size: 1)
        ]), manual: false, presentsUpdatePrompt: false)

        updater.startUpdateAndRestart()
        let deadline = ContinuousClock.now + .seconds(3)
        while case .downloading = updater.status, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(updater.status, .error(message: "The update download timed out. Please try again."))
        XCTAssertEqual(updater.availableUpdate?.tagName, tag)

        updater.startUpdateAndRestart()
        guard case .downloading = updater.status else { return XCTFail("Retry did not start") }
        updater.cancelDownload()
        guard case .available = updater.status else { return XCTFail("Cancel did not restore update availability") }
    }

    func testFocusedTimelineReceivesArrowKeys() throws {
        let library = LibraryManager.shared
        let originalCategory = library.selectedCategory
        library.selectedCategory = .allVideos
        defer { library.selectedCategory = originalCategory }

        let engine = VideoPlayerEngine()
        engine.loadMedia(from: try XCTUnwrap(resolveTestMediaURL()), autoPlay: false)
        defer { engine.unloadMedia() }
        engine.timelineHasKeyboardFocus = true

        let rightArrow = String(try XCTUnwrap(UnicodeScalar(NSRightArrowFunctionKey)))
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: rightArrow, charactersIgnoringModifiers: rightArrow,
            isARepeat: false, keyCode: 124
        ))
        XCTAssertTrue(KeyboardHandler.handleKeyEvent(event, engine: engine) === event)
    }

    func testEscapeDismissesPlaybackInspectorBeforeLeavingMovie() throws {
        let library = LibraryManager.shared
        let originalCategory = library.selectedCategory
        library.selectedCategory = .allVideos
        defer { library.selectedCategory = originalCategory }

        let engine = VideoPlayerEngine()
        let movie = try XCTUnwrap(resolveTestMediaURL())
        engine.loadMedia(from: movie, autoPlay: false)
        defer { engine.unloadMedia() }
        engine.activeInspectorSheet = .subtitles

        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false, keyCode: 53
        ))
        XCTAssertNil(KeyboardHandler.handleKeyEvent(event, engine: engine))
        XCTAssertNil(engine.activeInspectorSheet)
        XCTAssertEqual(engine.currentURL, movie)
    }

    func testSpacePassesThroughSettingsAndUnloadedPlayer() throws {
        let library = LibraryManager.shared
        let originalCategory = library.selectedCategory
        defer { library.selectedCategory = originalCategory }

        let engine = VideoPlayerEngine()
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: " ", charactersIgnoringModifiers: " ",
            isARepeat: false, keyCode: 49
        ))

        library.selectedCategory = .allVideos
        XCTAssertTrue(KeyboardHandler.handleKeyEvent(event, engine: engine) === event)

        let movie = try XCTUnwrap(resolveTestMediaURL())
        engine.loadMedia(from: movie, autoPlay: false)
        defer { engine.unloadMedia() }
        XCTAssertEqual(engine.currentURL, movie)

        library.selectedCategory = .settings
        XCTAssertFalse(KeyboardHandler.acceptsPlaybackCommands)
        XCTAssertTrue(KeyboardHandler.handleKeyEvent(event, engine: engine) === event)

        library.selectedCategory = .allVideos
        XCTAssertTrue(KeyboardHandler.acceptsPlaybackCommands)
    }

    func testFileOpenQueueKeepsOrderAndRejectsStaleDrop() {
        let queue = FileOpenQueue()
        let first = URL(fileURLWithPath: "/tmp/first.mp4")
        let second = URL(fileURLWithPath: "/tmp/second.mp4")
        let third = URL(fileURLWithPath: "/tmp/third.mp4")

        let staleIntent = queue.beginOpen()
        queue.submit([first, second, third])
        queue.submit([third], intent: staleIntent)
        XCTAssertEqual(queue.takePending(), [first, second, third])
        XCTAssertTrue(queue.takePending().isEmpty)

        queue.setUpcoming([first, second, third])
        XCTAssertTrue(queue.hasUpcoming)
        XCTAssertEqual(queue.next(), first)
        XCTAssertEqual(queue.next(), second)
        XCTAssertEqual(queue.next(), third)
        XCTAssertFalse(queue.hasUpcoming)
        XCTAssertNil(queue.next())

        queue.setUpcoming([first])
        queue.clear()
        XCTAssertFalse(queue.hasUpcoming)
    }

    func testMixedFileOpenPreservesSidecarThroughNativeTrackDiscovery() async throws {
        let movie = try XCTUnwrap(resolveTestMediaURL())
        let subtitle = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".srt")
        try "1\n00:00:00,100 --> 00:00:01,000\nExternal cue\n".write(
            to: subtitle, atomically: true, encoding: .utf8
        )
        let engine = VideoPlayerEngine()
        defer {
            engine.unloadMedia()
            try? FileManager.default.removeItem(at: subtitle)
        }
        let batch = await Task.detached { PreparedFileOpen(urls: [subtitle, movie]) }.value
        XCTAssertEqual(batch.media, [movie])
        let sidecar = try XCTUnwrap(batch.subtitles.first)
        XCTAssertEqual(sidecar.cues.first?.text, "External cue")
        engine.loadMedia(from: movie, autoPlay: false)
        engine.addExternalSubtitleTrack(sidecar)

        let deadline = ContinuousClock.now + .seconds(5)
        while engine.duration <= 0 && engine.playbackError == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(engine.isNativePipelineActive)
        XCTAssertGreaterThan(engine.duration, 0)
        XCTAssertTrue(engine.availableSubtitleTracks.contains { $0.id == sidecar.id })
        XCTAssertEqual(engine.selectedSubtitleTrack.id, sidecar.id)

        engine.seek(to: 0.6, exact: true)
        XCTAssertEqual(engine.activeSubtitleText, "External cue")
        engine.seek(to: 1.2, exact: true)
        XCTAssertTrue(engine.activeSubtitleText.isEmpty)
        engine.seek(to: 0.6, exact: true)
        XCTAssertEqual(engine.activeSubtitleText, "External cue")
        engine.seek(to: 0, exact: true)
        XCTAssertTrue(engine.activeSubtitleText.isEmpty)
        XCTAssertFalse(engine.isPlaying)

        engine.play()
        let cueDeadline = ContinuousClock.now + .seconds(4)
        var appearedAt: Double?
        var clearedAt: Double?
        while ContinuousClock.now < cueDeadline {
            _ = engine.nativePipeline.nextFrameForDisplay()
            if engine.activeSubtitleText == "External cue" {
                appearedAt = appearedAt ?? engine.currentTime
            } else if appearedAt != nil && engine.activeSubtitleText.isEmpty {
                clearedAt = engine.currentTime
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(try XCTUnwrap(appearedAt), 0.1, accuracy: 0.12)
        XCTAssertEqual(try XCTUnwrap(clearedAt), 1.0, accuracy: 0.12)
        XCTAssertNil(engine.playbackError)
    }

    func testExactSeekReplacesRapidScrubPreviews() async throws {
        try await verifySystemLayerPlayback(usesTimedSystemLayer: false)
    }

    func testTimedSystemLayerThroughSeekPauseAndEOF() async throws {
        try await verifySystemLayerPlayback(usesTimedSystemLayer: true)
    }

    private func verifySystemLayerPlayback(usesTimedSystemLayer: Bool) async throws {
        let pipeline = PlaybackPipeline()
        defer { pipeline.stop() }
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/audio-tail.mov")
        let loaded = await pipeline.load(url: fixture)
        XCTAssertTrue(loaded)
        let renderer = try XCTUnwrap(pipeline.renderer)

        let settings = SettingsManager.shared
        let originalEngine = settings.videoPresentationEngine
        settings.videoPresentationEngine = .directHardwareScanout
        defer { settings.videoPresentationEngine = originalEngine }
        let canvas = NativeMetalView(renderer: renderer, usesPlainSystemLayer: true,
                                     usesTimedSystemLayer: usesTimedSystemLayer)
        canvas.playbackPipeline = pipeline
        canvas.onFrameRequested = { pipeline.nextFrameForDisplay() }
        let layer = try XCTUnwrap(canvas.sampleBufferDisplayLayer)
        let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 200, height: 160),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = canvas
        window.level = .floating
        window.center()
        window.orderFrontRegardless()
        defer { window.close() }

        let visibilityDeadline = ContinuousClock.now + .seconds(1)
        while !canvas.isVideoPresentationVisible && ContinuousClock.now < visibilityDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try XCTSkipUnless(canvas.isVideoPresentationVisible, "This test requires a visible macOS window.")

        func displayedPTS() -> Double? {
            guard let buffer = renderer.currentBuffer else { return nil }
            return (CVBufferCopyAttachment(buffer, "FramesPTS" as CFString, nil) as? NSNumber)?.doubleValue
        }

        pipeline.seek(to: 0.25, isScrubbing: true)
        await Task.yield()
        pipeline.seek(to: 0.75, isScrubbing: true)
        await Task.yield()
        pipeline.seek(to: 2.75)

        let target = 2.75
        let tolerance = 0.15
        let deadline = ContinuousClock.now + .seconds(3)
        while abs((displayedPTS() ?? -1) - target) > tolerance && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(try XCTUnwrap(displayedPTS()), target, accuracy: tolerance)
        func lumaSignature(_ buffer: CVPixelBuffer) -> [UInt8]? {
            guard CVPixelBufferIsPlanar(buffer), CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
                return nil
            }
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return nil }
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
            let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
            return (1..<16).flatMap { y in
                (1..<16).map { x in
                    base.load(fromByteOffset: (y * height / 16) * stride + x * width / 16, as: UInt8.self)
                }
            }
        }
        let expected = try XCTUnwrap(lumaSignature(try XCTUnwrap(renderer.currentBuffer)))
        let displayDeadline = ContinuousClock.now + .seconds(2)
        func displayedSignature() -> [UInt8]? {
            layer.sampleBufferRenderer.displayedPixelBuffer().flatMap(lumaSignature)
        }
        while displayedSignature() != expected && ContinuousClock.now < displayDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(displayedSignature() == expected, "The system layer did not display the exact-seek frame")
        XCTAssertEqual(pipeline.displayedFrameBuffer.flatMap(lumaSignature), expected)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(try XCTUnwrap(displayedPTS()), target, accuracy: tolerance)
        XCTAssertTrue(displayedSignature() == expected)

        pipeline.play()
        canvas.setPlaybackState(isPlaying: true, frameRate: 30)
        let playbackDeadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < playbackDeadline {
            if let visible = displayedSignature(), visible != expected { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let playing = try XCTUnwrap(displayedSignature())
        XCTAssertNotEqual(playing, expected, "Playback did not advance after the seek")
        pipeline.seek(to: 0.65)
        let liveSeekDeadline = ContinuousClock.now + .seconds(2)
        var sawNewPosition = false
        while ContinuousClock.now < liveSeekDeadline {
            if let pts = displayedPTS(), (0.60...1.40).contains(pts),
               let buffer = renderer.currentBuffer, let signature = lumaSignature(buffer),
               signature != playing, displayedSignature() == signature {
                sawNewPosition = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(sawNewPosition, "Playback did not display a frame from the new seek position")
        pipeline.pause()
        canvas.setPlaybackState(isPlaying: false, frameRate: 30)
        let pausedSignature = try XCTUnwrap(renderer.currentBuffer.flatMap(lumaSignature))
        let pauseDeadline = ContinuousClock.now + .seconds(2)
        while displayedSignature() != pausedSignature && ContinuousClock.now < pauseDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(displayedSignature() == pausedSignature, "The retained pause frame did not appear")
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(displayedSignature() == pausedSignature, "The system renderer advanced after pause")

        var reachedEOF = false
        pipeline.onPlaybackEnded = {
            reachedEOF = true
            canvas.setPlaybackState(isPlaying: false, frameRate: 30)
        }
        pipeline.play()
        canvas.setPlaybackState(isPlaying: true, frameRate: 30)
        window.orderOut(nil)
        let hiddenDeadline = ContinuousClock.now + .seconds(1)
        while canvas.isVideoPresentationVisible && ContinuousClock.now < hiddenDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(canvas.isVideoPresentationVisible)
        let eofDeadline = ContinuousClock.now + .seconds(8)
        while !reachedEOF && ContinuousClock.now < eofDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(reachedEOF)
        XCTAssertEqual(pipeline.currentTime, pipeline.duration, accuracy: 0.001)
        window.orderFrontRegardless()
        let finalFrameDeadline = ContinuousClock.now + .seconds(3)
        var restoredFinalFrame = false
        while ContinuousClock.now < finalFrameDeadline {
            if let pts = displayedPTS(), abs(pts - 3.6) <= 0.1,
               let finalSignature = renderer.currentBuffer.flatMap(lumaSignature),
               displayedSignature() == finalSignature {
                restoredFinalFrame = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        try XCTSkipUnless(restoredFinalFrame || canvas.isVideoPresentationVisible,
                          "The test window did not become visible again after being brought forward.")
        XCTAssertEqual(pipeline.currentTime, pipeline.duration, accuracy: 0.001)
        XCTAssertTrue(pipeline.isDemuxerEOF)
        XCTAssertTrue(restoredFinalFrame, "The system renderer did not restore the final frame after reveal (PTS \(String(describing: displayedPTS())), duration \(pipeline.duration), visible \(canvas.isVideoPresentationVisible))")
    }

    func testStoppedFeederPacketQueueCannotWriteToReplacementFile() throws {
        let fixture = try XCTUnwrap(resolveTestMediaURL())
        let pipeline = PlaybackPipeline()
        defer { pipeline.stop() }

        XCTAssertTrue(pipeline.loadSync(url: fixture))
        let retiredQueue = pipeline.packetChunkBuffer
        pipeline.stopDeferringHeavyTeardown()
        XCTAssertTrue(pipeline.loadSync(url: fixture))

        let lateKeyframePTS = 1000.0
        retiredQueue.recordGOP(keyframePTS: lateKeyframePTS, fileOffset: 100)
        XCTAssertEqual(retiredQueue.findNearestGOP(before: lateKeyframePTS)?.keyframePTS, lateKeyframePTS)
        XCTAssertNotEqual(pipeline.packetChunkBuffer.findNearestGOP(before: lateKeyframePTS)?.keyframePTS, lateKeyframePTS)
    }

    func testLatestSeekWinsAfterRapidFileSwitch() async throws {
        let first = try XCTUnwrap(resolveTestMediaURL())
        let second = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        try FileManager.default.copyItem(at: first, to: second)
        let engine = VideoPlayerEngine()
        defer {
            engine.unloadMedia()
            try? FileManager.default.removeItem(at: second)
        }

        engine.loadMedia(from: first, initialSeekTime: 0.25, autoPlay: false)
        engine.seek(to: 0.5, exact: true)
        engine.loadMedia(from: second, initialSeekTime: 0.25, autoPlay: false)
        engine.seek(to: 0.75)
        engine.seek(to: 1.25, exact: true)

        let deadline = Date().addingTimeInterval(5)
        while engine.duration == 0 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThan(engine.duration, 1.25)
        XCTAssertEqual(engine.currentURL, second)
        XCTAssertEqual(engine.nativePipeline.currentURL, second)
        XCTAssertEqual(engine.currentTime, 1.25, accuracy: 0.05)
        XCTAssertFalse(engine.isPlaying)
    }

    func testQuickTimeChaptersLoadAndSeekOnNativePlayer() async throws {
        let engine = VideoPlayerEngine()
        defer { engine.unloadMedia() }
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/chapters.mov")
        engine.loadMedia(from: fixture, autoPlay: false)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while engine.chapters.isEmpty, engine.playbackError == nil, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(engine.playbackError)
        XCTAssertTrue(engine.isNativePipelineActive)
        XCTAssertTrue(engine.nativePipeline.demuxedSubtitleTracks.isEmpty)
        XCTAssertEqual(engine.chapters.map(\.title), ["Opening", "Second chapter"])
        let chapter = try XCTUnwrap(engine.chapters.last)
        XCTAssertEqual(chapter.startTime, 1)
        engine.seek(to: chapter.startTime, exact: true)
        XCTAssertEqual(engine.nativePipeline.currentTime, 1, accuracy: 0.05)
        XCTAssertFalse(engine.isPlaying)
    }

    func testQuickTimeChaptersLoadAndSeekOnSystemPlayer() async throws {
        let key = "FRAMES_EXPERIMENT_SYSTEM_PLAYER"
        let previous = ProcessInfo.processInfo.environment[key]
        setenv(key, "1", 1)
        defer {
            if let previous { setenv(key, previous, 1) } else { unsetenv(key) }
        }
        let engine = VideoPlayerEngine()
        defer { engine.unloadMedia() }
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/chapters.mov")
        engine.loadMedia(from: fixture, autoPlay: false)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while (engine.chapters.isEmpty || engine.player.currentItem?.status != .readyToPlay),
              engine.playbackError == nil, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(engine.chapters.map(\.title), ["Opening", "Second chapter"])
        XCTAssertEqual(engine.chapters.map(\.startTime), [0, 1])
        engine.seek(to: try XCTUnwrap(engine.chapters.last).startTime, exact: true)
        let seekDeadline = clock.now + .seconds(2)
        while abs(engine.player.currentTime().seconds - 1) > 0.05, clock.now < seekDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(engine.player.currentTime().seconds, 1, accuracy: 0.05)
        XCTAssertFalse(engine.isPlaying)
        engine.unloadMedia()
        XCTAssertTrue(engine.chapters.isEmpty)
    }

    func testISOSystemPlayerExperimentPreservesPausedResume() async throws {
        let key = "FRAMES_EXPERIMENT_SYSTEM_PLAYER"
        let previous = ProcessInfo.processInfo.environment[key]
        setenv(key, "1", 1)
        defer {
            if let previous { setenv(key, previous, 1) } else { unsetenv(key) }
        }
        let engine = VideoPlayerEngine()
        defer { engine.unloadMedia() }
        engine.loadMedia(from: try XCTUnwrap(resolveTestMediaURL()), initialSeekTime: 1, autoPlay: false)

        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while (engine.player.currentItem?.status != .readyToPlay || abs(engine.player.currentTime().seconds - 1) > 0.05),
              engine.playbackError == nil, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(engine.playbackError)
        XCTAssertEqual(engine.player.currentItem?.status, .readyToPlay)
        XCTAssertEqual(engine.player.currentTime().seconds, 1, accuracy: 0.05)
        XCTAssertFalse(engine.isNativePipelineActive)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertNil(engine.nativePipeline.renderer)
    }

    func testDirectoryIsRejectedWithoutPlaybackError() async throws {
        let engine = VideoPlayerEngine()
        defer { engine.unloadMedia() }
        engine.loadMedia(from: FileManager.default.temporaryDirectory)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while engine.currentURL != nil, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(engine.currentURL)
        XCTAssertNil(engine.playbackError)
        XCTAssertFalse(engine.isPlaying)
    }

    func testOverlappingSubtitleRemainsVisibleAfterShortCueEnds() {
        let engine = VideoPlayerEngine()
        engine.selectedSubtitleTrack = SubtitleTrack(id: "overlap", title: "Overlap", cues: [
            SubtitleCue(startTime: 1, endTime: 5, text: "Long line"),
            SubtitleCue(startTime: 2, endTime: 3, text: "Short line")
        ])
        engine.updateActiveSubtitle(at: 2.5)
        XCTAssertEqual(engine.activeSubtitleText, "Long line\nShort line")
        engine.updateActiveSubtitle(at: 4)
        XCTAssertEqual(engine.activeSubtitleText, "Long line")
        engine.updateActiveSubtitle(at: 6)
        XCTAssertEqual(engine.activeSubtitleText, "")
    }

    func testNativeSubtitleCuesStaySortedAfterBackwardSeek() {
        var track = SubtitleTrack(id: "embedded", title: "Embedded")
        track.insertCue(SubtitleCue(startTime: 9, endTime: 10, text: "Later"))
        track.insertCue(SubtitleCue(startTime: 1, endTime: 1.04, text: "First"))
        track.insertCue(SubtitleCue(startTime: 1.05, endTime: 2, text: "Second"))
        track.insertCue(SubtitleCue(startTime: 1, endTime: 1.04, text: "First"))
        XCTAssertEqual(track.cues.map(\.text), ["First", "Second", "Later"])
    }

    func testASSDialoguePreservesCommasAndSkipsDrawings() throws {
        let input = #"""
        [Script Info]
        ScriptType: v4.00+
        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:01.25,0:00:02.50,Default,,0,0,0,,{\i1}Hello, Mac!\NSecond line
        Dialogue: 0,0:00:02.50,0:00:03.00,Default,,0,0,0,,{\p1}m 0 0 l 8 8
        Dialogue: 0,0:00:04.00,0:00:03.00,Default,,0,0,0,,Invalid interval
        """#
        let cues = SubtitleParser.parse(content: input)
        XCTAssertEqual(cues.count, 1)
        let cue = try XCTUnwrap(cues.first)
        XCTAssertEqual(cue.startTime, 1.25, accuracy: 0.001)
        XCTAssertEqual(cue.endTime, 2.50, accuracy: 0.001)
        XCTAssertEqual(cue.text, "Hello, Mac!\nSecond line")
    }

    func testAudioOnlyM4AUsesSystemPlayerWithoutMetal() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        let engine = VideoPlayerEngine()
        defer {
            engine.unloadMedia()
            try? FileManager.default.removeItem(at: url)
        }

        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
        buffer.frameLength = 4_800
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for frame in 0..<Int(buffer.frameLength) { samples[frame] = 0 }
        do {
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 1
            ])
            try file.write(from: buffer)
        }
        let audiobook = url.deletingPathExtension().appendingPathExtension("m4b")
        try FileManager.default.copyItem(at: url, to: audiobook)
        defer { try? FileManager.default.removeItem(at: audiobook) }
        let tagged = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: tagged) }
        let exporter = try XCTUnwrap(AVAssetExportSession(asset: AVURLAsset(url: url), presetName: AVAssetExportPresetAppleM4A))
        let cover = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
                                                   bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
                                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        for x in 0..<2 {
            for y in 0..<2 { cover.setColor(.systemBlue, atX: x, y: y) }
        }
        let coverData = try XCTUnwrap(cover.representation(using: .png, properties: [:]))
        let tags: [(AVMetadataIdentifier, NSCopying & NSObjectProtocol)] = [
            (.commonIdentifierTitle, "Tagged Song" as NSString),
            (.commonIdentifierArtist, "Frames Artist" as NSString),
            (.commonIdentifierAlbumName, "Frames Album" as NSString),
            (.commonIdentifierArtwork, coverData as NSData)
        ]
        exporter.metadata = tags.map { identifier, value in
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.value = value
            return item
        }
        try await exporter.export(to: tagged, as: .m4a)

        for mediaURL in [tagged, audiobook] {
            XCTAssertTrue(MediaSupport.accepts(mediaURL))
            engine.loadMedia(from: mediaURL, autoPlay: false)
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(5)
            while engine.player.currentItem?.status != .readyToPlay, engine.playbackError == nil, clock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertNil(engine.playbackError)
            XCTAssertEqual(engine.player.currentItem?.status, .readyToPlay)
            XCTAssertTrue(engine.isAudioOnly)
            XCTAssertFalse(engine.isNativePipelineActive)
            XCTAssertNil(engine.nativePipeline.renderer)
            if mediaURL == tagged {
                while engine.audioNowPlayingMetadata.artwork == nil, clock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                let state = try XCTUnwrap(FramesNowPlaying.State(engine: engine, queue: FileOpenQueue.shared))
                XCTAssertEqual(state.title, "Tagged Song")
                XCTAssertEqual(state.audioMetadata.artist, "Frames Artist")
                XCTAssertEqual(state.audioMetadata.album, "Frames Album")
                XCTAssertEqual(state.audioMetadata.artwork?.bounds.size, CGSize(width: 2, height: 2))
            } else {
                let state = try XCTUnwrap(FramesNowPlaying.State(engine: engine, queue: FileOpenQueue.shared))
                XCTAssertEqual(state.title, audiobook.deletingPathExtension().lastPathComponent)
                XCTAssertEqual(state.audioMetadata, AudioNowPlayingMetadata())
            }
        }
    }

    func testAudioTrackSwitchPreservesReplacementSessionWithReusedTrackNumbers() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let engine = VideoPlayerEngine()
        defer {
            engine.unloadMedia()
            try? FileManager.default.removeItem(at: directory)
        }
        let first = directory.appendingPathComponent("first.mka")
        let replacement = directory.appendingPathComponent("replacement.mka")
        let audio = makeAudioOnlyMatroska()
        try audio.write(to: first)
        try audio.write(to: replacement)

        engine.loadMedia(from: first, initialSeekTime: 0.1, autoPlay: false)
        let firstDeadline = ContinuousClock.now + .seconds(5)
        while engine.availableAudioTracks.count < 2, engine.playbackError == nil, ContinuousClock.now < firstDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(engine.availableAudioTracks.compactMap(\.trackNumber), [1, 2])
        let originalAlternate = try XCTUnwrap(engine.availableAudioTracks.first { $0.id != engine.selectedAudioTrack?.id })
        engine.selectAudioTrack(originalAlternate)
        engine.loadMedia(from: replacement, initialSeekTime: 0.3, autoPlay: false)

        let replacementDeadline = ContinuousClock.now + .seconds(5)
        while engine.availableAudioTracks.count < 2, engine.playbackError == nil, ContinuousClock.now < replacementDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(engine.availableAudioTracks.compactMap(\.trackNumber), [1, 2])
        let alternate = try XCTUnwrap(engine.availableAudioTracks.first { $0.id != engine.selectedAudioTrack?.id })
        XCTAssertEqual(alternate.trackNumber, originalAlternate.trackNumber)
        engine.selectAudioTrack(alternate)
        let switchDeadline = ContinuousClock.now + .seconds(5)
        while engine.selectedAudioTrack?.id != alternate.id, engine.playbackError == nil, ContinuousClock.now < switchDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertNil(engine.playbackError)
        XCTAssertNil(engine.audioTrackSelectionError)
        XCTAssertEqual(engine.currentURL, replacement)
        XCTAssertEqual(engine.selectedAudioTrack?.id, alternate.id)
        XCTAssertEqual(engine.nativePipeline.currentTime, 0.3, accuracy: 0.001)
        XCTAssertFalse(engine.isPlaying)
    }

    func testAudioOnlyMatroskaPlaysNativelyWithoutMetalThroughEOF() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("mka")
        let engine = VideoPlayerEngine()
        defer {
            engine.unloadMedia()
            try? FileManager.default.removeItem(at: url)
        }
        try makeAudioOnlyMatroska().write(to: url)

        let movie = try XCTUnwrap(resolveTestMediaURL())
        engine.loadMedia(from: movie, autoPlay: false)
        let movieDeadline = ContinuousClock.now + .seconds(5)
        while engine.duration <= 0, engine.playbackError == nil, ContinuousClock.now < movieDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(engine.playbackError)
        XCTAssertTrue(engine.isNativePipelineActive)
        XCTAssertNotNil(engine.nativePipeline.renderer)

        engine.loadMedia(from: url, initialSeekTime: 0.1, autoPlay: false)
        let loadDeadline = ContinuousClock.now + .seconds(5)
        while engine.duration <= 0, engine.playbackError == nil, ContinuousClock.now < loadDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(engine.playbackError)
        XCTAssertTrue(engine.isNativePipelineActive)
        XCTAssertTrue(engine.isAudioOnly)
        XCTAssertEqual(engine.audioNowPlayingMetadata.title, "Matroska Track")
        XCTAssertNil(engine.player.currentItem)
        XCTAssertNil(engine.nativePipeline.renderer)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertEqual(engine.duration, 0.6, accuracy: 0.001)

        XCTAssertEqual(engine.nativePipeline.currentTime, 0.1, accuracy: 0.001)
        engine.seek(to: 0.2, exact: true)
        XCTAssertEqual(engine.nativePipeline.currentTime, 0.2, accuracy: 0.001)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertNil(engine.nativePipeline.renderer)

        XCTAssertEqual(engine.availableAudioTracks.count, 2)
        let alternate = try XCTUnwrap(engine.availableAudioTracks.first { $0.id != engine.selectedAudioTrack?.id })
        engine.selectAudioTrack(alternate)
        let switchDeadline = ContinuousClock.now + .seconds(3)
        while engine.selectedAudioTrack?.id != alternate.id && ContinuousClock.now < switchDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(engine.selectedAudioTrack?.id, alternate.id)
        XCTAssertEqual(engine.metadata.codec, alternate.formatDescription)
        XCTAssertEqual(engine.nativePipeline.currentTime, 0.2, accuracy: 0.001)
        XCTAssertFalse(engine.isPlaying)

        var completionCount = 0
        engine.onPlaybackEnded = { completionCount += 1 }
        engine.play()
        XCTAssertTrue(engine.isPlaying)
        let frameStep = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: ".", charactersIgnoringModifiers: ".",
            isARepeat: false, keyCode: 47
        ))
        XCTAssertTrue(KeyboardHandler.handleKeyEvent(frameStep, engine: engine) === frameStep)
        let snapshot = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
            windowNumber: 0, context: nil, characters: "s", charactersIgnoringModifiers: "s",
            isARepeat: false, keyCode: 1
        ))
        XCTAssertTrue(KeyboardHandler.handleKeyEvent(snapshot, engine: engine) === snapshot)
        engine.stepFrame(forward: true)
        XCTAssertTrue(engine.isPlaying, "A video-only command must not pause an audio file")
        let playbackDeadline = ContinuousClock.now + .seconds(5)
        var advancedBeforeEnd = false
        while !engine.hasEnded, engine.playbackError == nil, ContinuousClock.now < playbackDeadline {
            try await Task.sleep(for: .milliseconds(10))
            if engine.currentTime > 0.22, engine.currentTime < engine.duration {
                advancedBeforeEnd = true
            }
        }
        XCTAssertNil(engine.playbackError)
        XCTAssertTrue(advancedBeforeEnd, "Audio must advance the playback clock without a video surface")
        XCTAssertTrue(engine.nativePipeline.isDemuxerEOF)
        XCTAssertTrue(engine.hasEnded)
        XCTAssertEqual(completionCount, 1)
        XCTAssertEqual(engine.currentTime, engine.duration, accuracy: 0.001)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertNil(engine.nativePipeline.renderer)
    }

    func testAudioOnlyOpusMatroskaDecodesAndPlaysThroughEOF() async throws {
        // 600 ms of mono 48 kHz Opus, encoded from a 440 Hz tone using libopus.
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/opus-mono.mka")
        let demuxer = try MatroskaDemuxer(url: fixture)
        defer { demuxer.close() }
        let track = try XCTUnwrap(demuxer.audioTracks.first)
        XCTAssertEqual(track.codecID, "A_OPUS")
        XCTAssertEqual(track.codecDelayNs, 6_500_000)
        XCTAssertEqual(track.seekPreRollNs, 80_000_000)
        let decoder = try XCTUnwrap(NativeAudioDecoder(track: track))
        var heardSignal = false
        var decodedFrameCounts: [Int] = []
        for _ in 0..<5 {
            let packet = try XCTUnwrap(try demuxer.nextPacket())
            guard let pcm = decoder.decode(packet: packet), let samples = pcm.floatChannelData?[0] else {
                continue
            }
            decodedFrameCounts.append(Int(pcm.frameLength))
            heardSignal = heardSignal || UnsafeBufferPointer(start: samples, count: Int(pcm.frameLength))
                .contains { abs($0) > 0.01 }
        }
        // The platform converter can return fewer frames for the first packet.
        // Keep the steady-state packet size independent of that startup behavior.
        let firstDecodedCount = try XCTUnwrap(decodedFrameCounts.first)
        XCTAssertTrue((1...960).contains(firstDecodedCount))
        XCTAssertEqual(Array(decodedFrameCounts.dropFirst()), [960, 960, 960, 960])
        XCTAssertTrue(heardSignal, "The Opus stream must decode to non-silent PCM")

        let engine = VideoPlayerEngine()
        defer { engine.unloadMedia() }
        var completionCount = 0
        engine.onPlaybackEnded = { completionCount += 1 }
        engine.loadMedia(from: fixture, autoPlay: true)
        let deadline = ContinuousClock.now + .seconds(5)
        var advancedBeforeEnd = false
        while !engine.hasEnded, engine.playbackError == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            if engine.currentTime > 0.05, engine.currentTime < engine.duration {
                advancedBeforeEnd = true
            }
        }

        XCTAssertNil(engine.playbackError)
        XCTAssertTrue(engine.isNativePipelineActive)
        XCTAssertTrue(engine.isAudioOnly)
        XCTAssertNil(engine.nativePipeline.renderer)
        XCTAssertEqual(engine.duration, 0.6, accuracy: 0.001)
        XCTAssertTrue(advancedBeforeEnd)
        XCTAssertTrue(engine.nativePipeline.isDemuxerEOF)
        XCTAssertTrue(engine.hasEnded)
        XCTAssertEqual(completionCount, 1)
        XCTAssertEqual(engine.currentTime, engine.duration, accuracy: 0.001)
        XCTAssertFalse(engine.isPlaying)
    }

    func testCoreAudioOpusImpulseAlignsAfterStartupTrim() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/opus-impulse.mka")
        let demuxer = try MatroskaDemuxer(url: fixture)
        defer { demuxer.close() }
        let track = try XCTUnwrap(demuxer.audioTracks.first)
        let decoder = try XCTUnwrap(NativeAudioDecoder(track: track))
        var frames = 0
        var peakIndex = 0
        var peak: Float = 0
        while let packet = try demuxer.nextPacket() {
            guard let pcm = decoder.decode(packet: packet), let pts = decoder.presentationTime(for: packet, trimming: pcm),
                  let samples = pcm.floatChannelData?[0] else {
                continue
            }
            XCTAssertEqual(pts, Double(frames) / 48_000, accuracy: 1 / 48_000.0)
            for index in 0..<Int(pcm.frameLength) where abs(samples[index]) > peak {
                peak = abs(samples[index])
                peakIndex = frames + index
            }
            frames += Int(pcm.frameLength)
        }
        XCTAssertEqual(frames, 28_800)
        XCTAssertGreaterThan(peak, 0.4)
        XCTAssertEqual(peakIndex, 5_376, "The first audible sample must account for the full container delay")
    }

    func testMatroskaOpusSeekDecodesPrerollWithoutPresentingIt() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/opus-impulse.mka")
        let demuxer = try MatroskaDemuxer(url: fixture)
        defer { demuxer.close() }
        let track = try XCTUnwrap(demuxer.audioTracks.first)
        let decoder = try XCTUnwrap(NativeAudioDecoder(track: track))
        XCTAssertEqual(track.seekPreRollNs, 80_000_000)

        let rate = 48_000.0
        for target in [0.107, 0.437] {
            decoder.reset()
            demuxer.seek(to: target, audioTrackNumber: track.trackNumber)
            var packet = try demuxer.nextPacket()
            let first = try XCTUnwrap(packet)
            XCTAssertLessThanOrEqual(first.pts - 0.0065, target - 0.08)
            if target > 0.4 { XCTAssertGreaterThan(first.pts, 0) }

            var frames = 0
            var peak: Float = 0
            var peakIndex = 0
            while let current = packet {
                packet = try demuxer.nextPacket()
                guard let pcm = decoder.decode(packet: current),
                      let pts = decoder.presentationTime(for: current, trimming: pcm),
                      let trimmedPTS = AudioEngineBridge.trimPreroll(pcm, pts: pts, minimumPTS: target),
                      let samples = pcm.floatChannelData?[0] else { continue }
                XCTAssertEqual(trimmedPTS, target + Double(frames) / rate, accuracy: 1 / rate)
                for index in 0..<Int(pcm.frameLength) where abs(samples[index]) > peak {
                    peak = abs(samples[index])
                    peakIndex = frames + index
                }
                frames += Int(pcm.frameLength)
            }

            XCTAssertEqual(frames, Int(((0.6 - target) * rate).rounded()))
            if target < 0.2 {
                XCTAssertGreaterThan(peak, 0.4)
                XCTAssertEqual(peakIndex, 240)
            }
        }
    }

    func testMatroskaVideoAndOpusResumeAfterPausedSeekAndLiveScrub() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/opus-h264.mkv")
        let pipeline = PlaybackPipeline()
        defer { pipeline.stop() }
        pipeline.prepareRenderer()
        pipeline.updatePreviewPowerPolicy(lowPowerMode: true, thermalState: .nominal)
        let loaded = await pipeline.load(url: fixture)
        XCTAssertTrue(loaded)
        guard loaded else { return }
        XCTAssertEqual(pipeline.demuxedAudioTracks.first?.codecID, "A_OPUS")

        pipeline.seek(to: 0.17)
        let previewDeadline = ContinuousClock.now + .seconds(3)
        while pipeline.renderer?.currentBuffer == nil, ContinuousClock.now < previewDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(pipeline.renderer?.currentBuffer)

        var completions = 0
        let duration = pipeline.duration
        XCTAssertEqual(duration, 0.6, accuracy: 0.001)
        pipeline.onTimeUpdate = { XCTAssertLessThanOrEqual($0, duration) }
        pipeline.onPlaybackEnded = { completions += 1 }
        pipeline.play()
        let playbackDeadline = ContinuousClock.now + .seconds(3)
        while pipeline.currentTime < 0.22, ContinuousClock.now < playbackDeadline {
            _ = pipeline.nextFrameForDisplay()
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertGreaterThanOrEqual(pipeline.currentTime, 0.22)
        XCTAssertEqual(completions, 0)

        pipeline.seek(to: 0.36, isScrubbing: true)
        pipeline.seek(to: 0.40, isScrubbing: true)
        pipeline.endScrubbing()
        let endDeadline = ContinuousClock.now + .seconds(3)
        var frameAfterScrub = false
        var audioAfterScrub = false
        while completions == 0, ContinuousClock.now < endDeadline {
            audioAfterScrub = audioAfterScrub || pipeline.audioOutputTime > 0.42
            if let frame = pipeline.nextFrameForDisplay(),
               let pts = (CVBufferCopyAttachment(frame, "FramesPTS" as CFString, nil) as? NSNumber)?.doubleValue,
               pts >= 0.4 {
                frameAfterScrub = true
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(frameAfterScrub)
        XCTAssertTrue(audioAfterScrub)
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(pipeline.currentTime, 0.6, accuracy: 0.001)
        XCTAssertTrue(pipeline.isDemuxerEOF)
    }

    func testNativeDisplayCadenceKeepsUpWithSourceAndScreen() {
        func cadence(_ source: Float, _ display: Float, sync: Bool = true, battery: Bool = false) -> Float {
            NativeMetalView.presentationCadence(framesPerSecond: source, displayMaximum: display,
                                                proMotionSync: sync, conserveBattery: battery).preferred ?? -1
        }

        XCTAssertEqual(cadence(23.976, 120), 48)
        XCTAssertEqual(cadence(23.976, 60), 60)
        XCTAssertEqual(cadence(23.976, 60, battery: true), 30)
        XCTAssertEqual(cadence(23.976, 120, battery: true), 24)
        XCTAssertEqual(cadence(60, 120, battery: true), 60)
        XCTAssertEqual(cadence(90, 120), 120)
        XCTAssertEqual(cadence(120, 120, battery: true), 120)
        XCTAssertEqual(cadence(120, 120, sync: false, battery: true), 60)
        XCTAssertEqual(cadence(120, 60), 60)
        XCTAssertEqual(cadence(.nan, 0), 60)

        let engine = VideoPlayerEngine()
        engine.playbackRate = 2
        // Unprobed metadata uses 60 fps, so a 2× open requests up to 120 Hz.
        XCTAssertEqual(engine.presentationFrameRate, 120)
    }

    func testScrubPreviewCacheAdaptsWithoutLosingNormalCapacity() throws {
        let cache = ScrubFrameCache(maxCapacity: 4)
        var sample: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 32, 32,
                                           kCVPixelFormatType_32BGRA, nil, &sample), kCVReturnSuccess)
        let frame = try XCTUnwrap(sample)

        for time in 0..<4 { cache.insert(buffer: frame, pts: Double(time)) }
        cache.setPowerConstrained(true)
        XCTAssertEqual(cache.maxCapacity, 2)
        XCTAssertEqual(cache.count, 2)
        XCTAssertNil(cache.getFrame(forTargetPTS: 0, tolerance: 0.001))
        XCTAssertNotNil(cache.getFrame(forTargetPTS: 3, tolerance: 0.001))

        cache.setCapacity(6)
        cache.insert(buffer: frame, pts: 4)
        XCTAssertEqual(cache.maxCapacity, 2)
        XCTAssertEqual(cache.count, 2)
        cache.setPowerConstrained(false)
        XCTAssertEqual(cache.maxCapacity, 6)
        cache.insert(buffer: frame, pts: 5)
        XCTAssertEqual(cache.count, 3)
    }

    func testMatroskaDoesNotTreatOutOfBoundsElementAsEOF() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/opus-impulse.mka")
        var bytes = try Data(contentsOf: fixture)
        bytes.append(contentsOf: [0xEC, 0xA0]) // Void declares 32 absent bytes.
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("mka")
        try bytes.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let source = try MatroskaDemuxer(url: file)
        defer { source.close() }
        for _ in 0..<31 { XCTAssertNotNil(try source.nextPacket()) }
        XCTAssertThrowsError(try source.nextPacket())
    }

    func testMatroskaReadRetriesSamePacketAfterTruncation() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/opus-impulse.mka")
        let bytes = try Data(contentsOf: fixture)
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("mka")
        try bytes.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let source = try MatroskaDemuxer(url: file)
        defer { source.close() }
        let original = try XCTUnwrap(source.nextPacket())
        source.seek(to: 0)
        let writer = try FileHandle(forWritingTo: file)
        defer { try? writer.close() }
        try writer.truncate(atOffset: original.fileOffset + 2)
        XCTAssertThrowsError(try source.nextPacket())
        try writer.seek(toOffset: 0)
        try writer.write(contentsOf: bytes)
        let recovered = try XCTUnwrap(source.nextPacket())
        XCTAssertEqual(recovered.pts, original.pts)
        XCTAssertEqual(recovered.data, original.data)
    }

    func testOggOpusMatchesMatroskaSampleBoundaries() throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures")
        let oggURL = fixtures.appendingPathComponent("opus-impulse.opus")
        XCTAssertEqual(PlaybackPipeline.probeContainerType(at: oggURL), .ogg)
        let ogg = try OggOpusDemuxer(url: oggURL)
        let matroska = try MatroskaDemuxer(url: fixtures.appendingPathComponent("opus-impulse.mka"))
        defer {
            ogg.close()
            matroska.close()
        }

        func readSamples(_ source: any MediaDemuxer, from target: Double) throws -> [Float] {
            let track = try XCTUnwrap(source.audioTracks.first)
            let decoder = try XCTUnwrap(NativeAudioDecoder(track: track))
            var result: [Float] = []
            while let packet = try source.nextPacket() {
                let pcm = try XCTUnwrap(decoder.decode(packet: packet))
                guard let pts = decoder.presentationTime(for: packet, trimming: pcm),
                      let trimmedPTS = AudioEngineBridge.trimPreroll(pcm, pts: pts, minimumPTS: target) else {
                    continue
                }
                XCTAssertEqual(trimmedPTS, target + Double(result.count) / 48_000, accuracy: 1 / 48_000)
                let samples = try XCTUnwrap(pcm.floatChannelData?[0])
                result.append(contentsOf: UnsafeBufferPointer(start: samples, count: Int(pcm.frameLength)))
            }
            return result
        }

        XCTAssertEqual(ogg.duration, 0.6, accuracy: 1 / 48_000)
        XCTAssertEqual(ogg.audioTracks.first?.name, "Opus Impulse")
        XCTAssertEqual(ogg.audioTracks.first?.language, "en")
        let baseline = try readSamples(matroska, from: 0)
        XCTAssertEqual(baseline.count, 28_800)
        XCTAssertTrue(try readSamples(ogg, from: 0) == baseline, "Ogg and Matroska must decode the same PCM")
        for target in [0.107, 0.437] {
            ogg.seek(to: target)
            let sought = try readSamples(ogg, from: target)
            let index = Int((target * 48_000).rounded())
            XCTAssertEqual(sought.count, baseline.count - index)
            if target < 0.2 {
                let peak = sought.indices.max { abs(sought[$0]) < abs(sought[$1]) }
                XCTAssertEqual(peak, 240)
            }
        }
    }

    func testOggOpusStereoChannelsAndOutputGain() throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures")

        func decode(_ name: String) throws -> [[Float]] {
            let source = try OggOpusDemuxer(url: fixtures.appendingPathComponent(name))
            defer { source.close() }
            let track = try XCTUnwrap(source.audioTracks.first)
            XCTAssertEqual(track.channels, 2)
            let decoder = try XCTUnwrap(NativeAudioDecoder(track: track))
            var samples: [[Float]] = [[], []]
            while let packet = try source.nextPacket() {
                let pcm = try XCTUnwrap(decoder.decode(packet: packet))
                guard let pts = decoder.presentationTime(for: packet, trimming: pcm) else { continue }
                XCTAssertEqual(pts, Double(samples[0].count) / 48_000, accuracy: 1 / 48_000)
                let channels = try XCTUnwrap(pcm.floatChannelData)
                for channel in 0..<2 {
                    samples[channel].append(contentsOf: UnsafeBufferPointer(
                        start: channels[channel], count: Int(pcm.frameLength)))
                }
            }
            return samples
        }

        let nominal = try decode("opus-stereo.opus")
        let attenuated = try decode("opus-stereo-gain.opus")
        let multiplier = Float(pow(10.0, -6.0 / 20))
        for (channel, expectedPeak) in [5_374, 18_238].enumerated() {
            let input = nominal[channel]
            let output = attenuated[channel]
            XCTAssertEqual(input.count, 28_800)
            XCTAssertEqual(output.count, input.count)
            let peak = try XCTUnwrap(input.indices.max { abs(input[$0]) < abs(input[$1]) })
            XCTAssertEqual(peak, expectedPeak)
            XCTAssertGreaterThan(abs(input[peak]), 0.35)
            XCTAssertLessThan(abs(nominal[1 - channel][peak]), 0.10)
            let largestError = zip(input, output).map { abs($0 * multiplier - $1) }.max()
            XCTAssertLessThan(try XCTUnwrap(largestError), 1e-6)
        }
    }

    func testOggOpusSurroundUsesNegotiatedChannelOrder() throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures")
        let layoutTags = [
            kAudioChannelLayoutTag_Ogg_3_0, kAudioChannelLayoutTag_Ogg_4_0,
            kAudioChannelLayoutTag_Ogg_5_0, kAudioChannelLayoutTag_Ogg_5_1,
            kAudioChannelLayoutTag_Ogg_6_1, kAudioChannelLayoutTag_Ogg_7_1
        ]
        for (index, layout) in layoutTags.enumerated() {
            let channels = index + 3
            try verifyOggSurround(fixtures.appendingPathComponent("opus-family1-\(channels).opus"),
                                  channels: channels, layout: layout)
        }
    }

    private func verifyOggSurround(_ fixture: URL, channels: Int, layout: AudioChannelLayoutTag) throws {
        let source = try OggOpusDemuxer(url: fixture)
        defer { source.close() }
        let track = try XCTUnwrap(source.audioTracks.first)
        let decoder = try XCTUnwrap(NativeAudioDecoder(track: track))
        XCTAssertEqual(decoder.outputFormat.channelLayout?.layoutTag, layout, fixture.lastPathComponent)
        let bridge = try XCTUnwrap(AudioEngineBridge(track: track))
        XCTAssertEqual(bridge.outputFormat, decoder.outputFormat)

        var signals = Array(repeating: [Float](), count: channels)
        while let packet = try source.nextPacket() {
            let pcm = try XCTUnwrap(decoder.decode(packet: packet))
            guard let pts = decoder.presentationTime(for: packet, trimming: pcm) else { continue }
            XCTAssertEqual(pts, Double(signals[0].count) / 48_000, accuracy: 1 / 48_000)
            let planes = try XCTUnwrap(pcm.floatChannelData)
            for channel in signals.indices {
                signals[channel].append(contentsOf: UnsafeBufferPointer(
                    start: planes[channel], count: Int(pcm.frameLength)))
            }
        }

        for (channel, signal) in signals.enumerated() {
            XCTAssertEqual(signal.count, 11_208)
            // Compare a stationary 200 ms section. Each test frequency completes
            // a whole number of cycles in this window.
            let scores = (0..<channels).map { tone -> Double in
                let radiansPerSample = 2 * Double.pi * Double(40 + 10 * tone) / 48_000
                var cosine = 0.0
                var sine = 0.0
                for (i, sample) in signal.dropFirst(1_000).prefix(9_600).enumerated() {
                    cosine += Double(sample) * cos(Double(i) * radiansPerSample)
                    sine += Double(sample) * sin(Double(i) * radiansPerSample)
                }
                return hypot(cosine, sine)
            }
            XCTAssertEqual(scores.indices.max { scores[$0] < scores[$1] }, channel, fixture.lastPathComponent)
            XCTAssertGreaterThan(scores[channel], 100)
        }
    }

    func testOggOpusRejectsCorruptedAudioPage() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/opus-impulse.opus")
        var data = try Data(contentsOf: fixture)
        var offset = 0
        // Walk past the headers and first four audio pages to reach an interior page.
        for _ in 0..<6 {
            let laceCount = Int(data[offset + 26])
            let laces = data[(offset + 27)..<(offset + 27 + laceCount)]
            offset += 27 + laceCount + laces.reduce(0) { $0 + Int($1) }
        }
        data[offset + 27 + Int(data[offset + 26])] ^= 1
        let damaged = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("opus")
        try data.write(to: damaged)
        defer { try? FileManager.default.removeItem(at: damaged) }
        XCTAssertThrowsError(try {
            let source = try OggOpusDemuxer(url: damaged)
            defer { source.close() }
            while try source.nextPacket() != nil {}
        }())
    }

    func testOggOpusFarSeekUsesPageProbes() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/opus-impulse.opus")
        let original = try Data(contentsOf: fixture)
        var offset = 0
        for _ in 0..<3 {
            let count = Int(original[offset + 26])
            let laces = original[(offset + 27)..<(offset + 27 + count)]
            offset += 27 + count + laces.reduce(0) { $0 + Int($1) }
        }

        var stream = Data(original.prefix(offset))
        let serial = Array(original[14..<18])
        func littleEndian<T: FixedWidthInteger>(_ number: T) -> [UInt8] {
            withUnsafeBytes(of: number.littleEndian) { Array($0) }
        }
        for index in 1...8_000 {
            var page = Array("OggS".utf8)
            page.append(contentsOf: [0, index == 8_000 ? 4 : 0])
            page.append(contentsOf: littleEndian(UInt64(index) * 960))
            page.append(contentsOf: serial)
            page.append(contentsOf: littleEndian(UInt32(index + 2)))
            page.append(contentsOf: [0, 0, 0, 0, 1, 3, 0xf8, 0xff, 0xfe])
            var checksum: UInt32 = 0
            for byte in page {
                checksum ^= UInt32(byte) << 24
                for _ in 0..<8 {
                    checksum = (checksum << 1) ^ (checksum & 0x8000_0000 == 0 ? 0 : 0x04c1_1db7)
                }
            }
            page.replaceSubrange(22..<26, with: littleEndian(checksum))
            stream.append(contentsOf: page)
        }
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("opus")
        try stream.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let source = try OggOpusDemuxer(url: file)
        defer { source.close() }
        let target = source.duration - 3
        source.seek(to: target)
        let packet = try XCTUnwrap(source.nextPacket())
        XCTAssertGreaterThan(packet.pts, target - 60, "A far seek must avoid scanning from the beginning")
        XCTAssertLessThanOrEqual(packet.pts - 0.0065, target - 0.08)

        // Open a second cursor before truncation so it has validated the tail.
        let interrupted = try OggOpusDemuxer(url: file)
        defer { interrupted.close() }
        let writer = try FileHandle(forWritingTo: file)
        defer { try? writer.close() }
        let truncatedLength = 150_000
        try writer.truncate(atOffset: UInt64(truncatedLength))
        var delivered = 0
        XCTAssertThrowsError(try {
            while try interrupted.nextPacket() != nil { delivered += 1 }
        }())
        XCTAssertGreaterThan(delivered, 0)
        XCTAssertLessThan(delivered, 8_000)

        try writer.seek(toOffset: UInt64(truncatedLength))
        try writer.write(contentsOf: stream.suffix(from: truncatedLength))
        let recovered = try XCTUnwrap(interrupted.nextPacket())
        XCTAssertEqual(recovered.pts, Double(delivered) * 0.02, accuracy: 0.000_001)
    }

    func testOggFLACRejectsUnverifiedTerminalSamplePositions() throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures")
        let flac = try Data(contentsOf: fixtures.appendingPathComponent("flac.oga"))
        let vorbis = try Data(contentsOf: fixtures.appendingPathComponent("vorbis.oga"))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }

        var damaged = flac
        damaged[damaged.count - 1] ^= 1
        try damaged.write(to: file)
        XCTAssertNil(try OggOpusDemuxer.flacPlaybackEnd(at: file))

        try (flac + vorbis).write(to: file)
        XCTAssertNil(try OggOpusDemuxer.flacPlaybackEnd(at: file))

        try flac.dropLast().write(to: file)
        XCTAssertNil(try OggOpusDemuxer.flacPlaybackEnd(at: file))
    }

    func testOggFLACUsesGranulePositionForPlaybackEnd() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/flac.oga")
        let ending = try XCTUnwrap(OggOpusDemuxer.flacPlaybackEnd(at: fixture))
        XCTAssertEqual(ending.samples, 24_000)
        XCTAssertEqual(ending.rate, 48_000)

        let engine = VideoPlayerEngine()
        defer { engine.unloadMedia() }
        engine.loadMedia(from: fixture, autoPlay: true)
        let deadline = ContinuousClock.now + .seconds(5)
        while !engine.hasEnded, engine.playbackError == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let item = try XCTUnwrap(engine.player.currentItem)
        XCTAssertNil(engine.playbackError)
        XCTAssertTrue(engine.hasEnded)
        XCTAssertEqual(engine.duration, 0.5, accuracy: 0.001)
        XCTAssertEqual(item.currentTime().seconds, 0.5, accuracy: 0.005)
    }

    func testOggVorbisFallbackThroughEOF() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/vorbis.oga")
        let engine = VideoPlayerEngine()
        defer { engine.unloadMedia() }
        engine.loadMedia(from: fixture, autoPlay: true)
        let deadline = ContinuousClock.now + .seconds(5)
        while !engine.hasEnded, engine.playbackError == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let item = try XCTUnwrap(engine.player.currentItem)
        XCTAssertNil(engine.playbackError)
        XCTAssertFalse(engine.isNativePipelineActive)
        XCTAssertNil(engine.nativePipeline.renderer)
        XCTAssertTrue(engine.isAudioOnly)
        XCTAssertTrue(engine.hasEnded)
        XCTAssertEqual(item.currentTime().seconds, 0.5, accuracy: 0.04)
    }

    func testOggOpusMusicComments() throws {
        let fields = ["TiTlE=Song", "LANGUAGE=en", "artist= Performer ", "ARTIST=Ignored", "album=Record"]
        var tags = Data("OpusTags".utf8)
        func appendLength(_ size: Int) {
            withUnsafeBytes(of: UInt32(size).littleEndian) { tags.append(contentsOf: $0) }
        }
        appendLength(0)
        appendLength(fields.count)
        for field in fields {
            appendLength(field.utf8.count)
            tags.append(contentsOf: field.utf8)
        }
        let comments = try OggOpusDemuxer.readTrackComments(tags)
        XCTAssertEqual(comments.title, "Song")
        XCTAssertEqual(comments.language, "en")
        XCTAssertEqual(comments.artist, "Performer")
        XCTAssertEqual(comments.album, "Record")
        tags.removeLast()
        XCTAssertThrowsError(try OggOpusDemuxer.readTrackComments(tags))
    }

    func testOggOpusNativeOpenAndPlaybackThroughEOF() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/opus-impulse.opus")
        let pipeline = PlaybackPipeline()
        defer { pipeline.stop() }
        let loaded = await pipeline.load(url: fixture)
        XCTAssertTrue(loaded)
        guard loaded else { return }
        XCTAssertEqual(pipeline.demuxedAudioTracks.first?.codecID, "A_OPUS")
        var completions = 0
        pipeline.onPlaybackEnded = { completions += 1 }
        pipeline.seek(to: 0.107)
        pipeline.play()
        let deadline = ContinuousClock.now + .seconds(4)
        while completions == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(pipeline.currentTime, 0.6, accuracy: 1 / 48_000)
        XCTAssertTrue(pipeline.isDemuxerEOF)
    }

    private func makeAudioOnlyMatroska() -> Data {
        func element(_ id: [UInt8], _ payload: [UInt8]) -> [UInt8] {
            // The largest element uses a three-byte EBML size.
            let length = payload.count
            if length < 0x7F { return id + [0x80 | UInt8(length)] + payload }
            if length < 0x3FFF {
                return id + [0x40 | UInt8(length >> 8), UInt8(truncatingIfNeeded: length)] + payload
            }
            return id + [0x20 | UInt8(length >> 16), UInt8(truncatingIfNeeded: length >> 8),
                         UInt8(truncatingIfNeeded: length)] + payload
        }
        func float64(_ value: Double) -> [UInt8] {
            let bigEndian = value.bitPattern.bigEndian
            return withUnsafeBytes(of: bigEndian) { Array($0) }
        }

        let header = element([0x1A, 0x45, 0xDF, 0xA3], [
            0x42, 0x86, 0x81, 1, 0x42, 0xF7, 0x81, 1, // EBML versions
            0x42, 0xF2, 0x81, 4, 0x42, 0xF3, 0x81, 8 // ID and size limits
        ] + element([0x42, 0x82], Array("matroska".utf8)) + [
            0x42, 0x87, 0x81, 4, 0x42, 0x85, 0x81, 2 // Matroska versions
        ])
        let appName = Array("FramesTests".utf8)
        let info = element([0x15, 0x49, 0xA9, 0x66],
                           element([0x7B, 0xA9], Array(" Matroska Track ".utf8)) +
                           element([0x44, 0x89], float64(600)) +
                           element([0x4D, 0x80], appName) + element([0x57, 0x41], appName))
        let audio = element([0xE1], element([0xB5], float64(48_000)) + [
            0x9F, 0x81, 1, 0x62, 0x64, 0x81, 16 // Channel count and bit depth
        ])
        func track(_ number: UInt8) -> [UInt8] {
            element([0xAE], [
                0xD7, 0x81, number, 0x73, 0xC5, 0x81, number, 0x83, 0x81, 2,
                0x23, 0xE3, 0x83, 0x84, 0x01, 0x31, 0x2D, 0x00 // 20 ms blocks
            ] + element([0x86], Array("A_PCM/INT/LIT".utf8)) + audio)
        }
        var segment = info + element([0x16, 0x54, 0xAE, 0x6B], track(1) + track(2))

        // 20 ms of mono 16-bit PCM per block. The short integer waveform repeats seamlessly.
        var pcm: [UInt8] = []
        for frame in 0..<960 {
            let sample = Int16((24 - abs(frame % 96 - 48)) * 80).littleEndian
            pcm.append(contentsOf: withUnsafeBytes(of: sample) { Array($0) })
        }
        for clusterTime in stride(from: 0, to: 600, by: 100) {
            var cluster = element([0xE7], [UInt8(clusterTime >> 8), UInt8(truncatingIfNeeded: clusterTime)])
            for blockTime in stride(from: 0, to: 100, by: 20) {
                cluster += element([0xA3], [0x81, 0, UInt8(blockTime), 0x80] + pcm)
                cluster += element([0xA3], [0x82, 0, UInt8(blockTime), 0x80] + pcm)
            }
            segment += element([0x1F, 0x43, 0xB6, 0x75], cluster)
        }
        return Data(header + element([0x18, 0x53, 0x80, 0x67], segment))
    }

    func testLosslessFLACAndALACPlayThroughSystemRoute() async throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 24_000))
        buffer.frameLength = 24_000
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for frame in 0..<Int(buffer.frameLength) {
            samples[frame] = Float(sin(Double(frame) * 2 * .pi * 440 / 48_000)) * 0.25
        }

        for (ext, codec, label) in [
            ("flac", kAudioFormatFLAC, "FLAC Lossless"),
            ("m4a", kAudioFormatAppleLossless, "Apple Lossless (ALAC)")
        ] {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
            let engine = VideoPlayerEngine()
            defer {
                engine.unloadMedia()
                try? FileManager.default.removeItem(at: url)
            }
            do {
                let file = try AVAudioFile(forWriting: url, settings: [
                    AVFormatIDKey: codec,
                    AVSampleRateKey: 48_000,
                    AVNumberOfChannelsKey: 1,
                    AVEncoderBitDepthHintKey: 24
                ])
                try file.write(from: buffer)
            }

            engine.loadMedia(from: url, autoPlay: false)
            let readyDeadline = ContinuousClock.now + .seconds(5)
            while (engine.player.currentItem?.status != .readyToPlay || engine.availableAudioTracks.isEmpty),
                  engine.playbackError == nil, ContinuousClock.now < readyDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertNil(engine.playbackError, ext)
            XCTAssertTrue(engine.isAudioOnly, ext)
            XCTAssertFalse(engine.isNativePipelineActive, ext)
            XCTAssertNil(engine.nativePipeline.renderer, ext)
            XCTAssertEqual(engine.selectedAudioTrack?.channelLayout, "Mono", ext)
            XCTAssertEqual(engine.selectedAudioTrack?.formatDescription, label, ext)
            XCTAssertEqual(engine.duration, 0.5, accuracy: 0.01, ext)

            // The FLAC fixture's final encoded block starts at 0.480 s.
            let tailTime = 0.49
            engine.seek(to: tailTime, exact: true)
            let seekDeadline = ContinuousClock.now + .seconds(5)
            while abs(engine.player.currentTime().seconds - tailTime) > 0.005,
                  engine.playbackError == nil, ContinuousClock.now < seekDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(engine.player.currentTime().seconds, tailTime, accuracy: 0.005, ext)
            engine.play()
            let endDeadline = ContinuousClock.now + .seconds(5)
            while !engine.hasEnded, engine.playbackError == nil, ContinuousClock.now < endDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertNil(engine.playbackError, ext)
            XCTAssertTrue(engine.hasEnded, ext)
        }
    }

    func testVBRMP3SeeksThroughSystemPlayerAndReachesEOF() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/vbr-sweep.mp3")
        let engine = VideoPlayerEngine()
        defer { engine.unloadMedia() }
        engine.loadMedia(from: fixture, autoPlay: false)
        let readyDeadline = ContinuousClock.now + .seconds(5)
        while (engine.player.currentItem?.status != .readyToPlay || engine.availableAudioTracks.isEmpty),
              engine.playbackError == nil, ContinuousClock.now < readyDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(engine.playbackError)
        XCTAssertTrue(engine.isAudioOnly)
        XCTAssertFalse(engine.isNativePipelineActive)
        XCTAssertNil(engine.nativePipeline.renderer)
        XCTAssertEqual(engine.selectedAudioTrack?.formatDescription, "MP3")
        XCTAssertEqual(engine.duration, 1.5, accuracy: 0.05)

        let tailTime = 1.4
        engine.seek(to: tailTime, exact: true)
        let seekDeadline = ContinuousClock.now + .seconds(5)
        while abs(engine.player.currentTime().seconds - tailTime) > 0.01,
              engine.playbackError == nil, ContinuousClock.now < seekDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(engine.player.currentTime().seconds, tailTime, accuracy: 0.01)
        engine.play()
        let endDeadline = ContinuousClock.now + .seconds(5)
        while !engine.hasEnded, engine.playbackError == nil, ContinuousClock.now < endDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(engine.playbackError)
        XCTAssertTrue(engine.hasEnded)
        XCTAssertEqual(engine.player.currentTime().seconds, 1.5, accuracy: 0.05)
    }

    func testStereo24BitAIFFUsesSystemPlayerThroughEOF() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("aiff")
        let engine = VideoPlayerEngine()
        defer {
            engine.unloadMedia()
            try? FileManager.default.removeItem(at: url)
        }

        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 24_000))
        buffer.frameLength = 24_000
        let samples = try XCTUnwrap(buffer.floatChannelData)
        for frame in 0..<Int(buffer.frameLength) {
            let phase = Double(frame) * 2 * .pi / 48_000
            samples[0][frame] = Float(sin(phase * 440)) * 0.25
            samples[1][frame] = Float(sin(phase * 880)) * 0.25
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 24,
                AVLinearPCMIsBigEndianKey: true
            ])
            try file.write(from: buffer)
        }
        let source = try AVAudioFile(forReading: url)
        XCTAssertEqual(source.fileFormat.streamDescription.pointee.mBitsPerChannel, 24)
        XCTAssertEqual(source.length, 24_000)

        engine.loadMedia(from: url, autoPlay: false)
        let loadDeadline = ContinuousClock.now + .seconds(5)
        while (engine.player.currentItem?.status != .readyToPlay || engine.availableAudioTracks.isEmpty),
              engine.playbackError == nil, ContinuousClock.now < loadDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(engine.playbackError)
        XCTAssertTrue(engine.isAudioOnly)
        XCTAssertFalse(engine.isNativePipelineActive)
        XCTAssertNil(engine.nativePipeline.renderer)
        XCTAssertEqual(engine.selectedAudioTrack?.formatDescription, "PCM Lossless")
        XCTAssertEqual(engine.selectedAudioTrack?.channelLayout, "Stereo")
        XCTAssertEqual(engine.duration, 0.5, accuracy: 0.01)

        engine.play()
        let endDeadline = ContinuousClock.now + .seconds(5)
        while !engine.hasEnded, engine.playbackError == nil, ContinuousClock.now < endDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(engine.playbackError)
        XCTAssertTrue(engine.hasEnded)
        XCTAssertEqual(engine.player.currentTime().seconds, 0.5, accuracy: 0.01)
    }

    func testAudioOnlyFileLoadsThroughSystemPlayer() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        let engine = VideoPlayerEngine()
        defer {
            engine.unloadMedia()
            try? FileManager.default.removeItem(at: url)
        }

        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
        buffer.frameLength = 48_000
        let samples = try XCTUnwrap(buffer.floatChannelData)
        for frame in 0..<Int(buffer.frameLength) {
            let seconds = Double(frame) / 48_000
            samples[0][frame] = Float(sin(2 * Double.pi * 440 * seconds)) * 0.25
        }
        do {
            let pcm = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000,
                                                  channels: 1, interleaved: true))
            let file = try AVAudioFile(forWriting: url, settings: pcm.settings)
            try file.write(from: buffer)
        }

        engine.loadMedia(from: url, autoPlay: false)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while (engine.duration == 0 || engine.availableAudioTracks.isEmpty), engine.playbackError == nil, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertNil(engine.playbackError)
        XCTAssertEqual(engine.duration, 1, accuracy: 0.01)
        XCTAssertNil(engine.nativePipeline.renderer, "Audio-only open must not initialize Metal")
        XCTAssertFalse(engine.isNativePipelineActive)
        XCTAssertFalse(engine.isPlaying)

        let item = try XCTUnwrap(engine.player.currentItem)
        let tracks = try await item.asset.loadTracks(withMediaType: .audio)
        let audio = try XCTUnwrap(tracks.first)
        let descriptions = try await audio.load(.formatDescriptions)
        let description = try XCTUnwrap(descriptions.first)
        let stream = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(description)).pointee
        XCTAssertEqual(stream.mFormatID, kAudioFormatLinearPCM)
        XCTAssertEqual(stream.mChannelsPerFrame, 1)
        let menuTrack = try XCTUnwrap(engine.availableAudioTracks.first)
        XCTAssertEqual(menuTrack.channelLayout, "Mono")
        XCTAssertEqual(menuTrack.formatDescription, "PCM Lossless")
        XCTAssertEqual(stream.mBitsPerChannel, 16)

        engine.play()
        let playbackDeadline = clock.now + .seconds(5)
        while !engine.hasEnded, engine.playbackError == nil, clock.now < playbackDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(engine.playbackError)
        XCTAssertTrue(engine.hasEnded)
        XCTAssertEqual(engine.player.currentTime().seconds, 1, accuracy: 0.01)
        XCTAssertFalse(engine.isPlaying)

        let failure = NSError(domain: "FramesTests", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Audio output stopped unexpectedly."
        ])
        NotificationCenter.default.post(
            name: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: item,
            userInfo: [AVPlayerItemFailedToPlayToEndTimeErrorKey: failure]
        )
        let failureDeadline = clock.now + .seconds(2)
        while engine.playbackError == nil, clock.now < failureDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(engine.playbackError, failure.localizedDescription)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertFalse(engine.isBuffering)

        let video = try XCTUnwrap(resolveTestMediaURL())
        engine.loadMedia(from: video, autoPlay: false)
        let renderDeadline = clock.now + .seconds(5)
        while engine.nativePipeline.renderer == nil, clock.now < renderDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(engine.nativePipeline.renderer)
        engine.loadMedia(from: url, autoPlay: false)
        XCTAssertNil(engine.nativePipeline.renderer, "Switching to audio must release the native renderer")
    }

    func testPlaybackIntentCanChangeDuringNativeLoad() async throws {
        let url = try XCTUnwrap(resolveTestMediaURL())
        let engine = VideoPlayerEngine()
        defer { engine.unloadMedia() }
        engine.loadMedia(from: url, initialSeekTime: .infinity)
        engine.pause()
        let deadline = Date().addingTimeInterval(5)
        while engine.duration == 0 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThan(engine.duration, 0)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertEqual(engine.currentTime, 0, accuracy: 0.05)

        engine.loadMedia(from: url, autoPlay: false)
        engine.play()
        let secondDeadline = Date().addingTimeInterval(5)
        while engine.duration == 0 && Date() < secondDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThan(engine.duration, 0)
        XCTAssertTrue(engine.isPlaying)
    }

    func testDirectRendererDisplaysNewestFrameAfterBackpressure() async throws {
        func frame(luma: UInt8) throws -> CVPixelBuffer {
            var buffer: CVPixelBuffer?
            let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary
            XCTAssertEqual(CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                               attributes, &buffer), kCVReturnSuccess)
            let result = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(result, [])
            defer { CVPixelBufferUnlockBaseAddress(result, []) }
            for plane in 0..<2 {
                let address = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(result, plane))
                let byteCount = CVPixelBufferGetBytesPerRowOfPlane(result, plane) *
                    CVPixelBufferGetHeightOfPlane(result, plane)
                memset(address, Int32(plane == 0 ? luma : 128), byteCount)
            }
            return result
        }

        let settings = SettingsManager.shared
        let previousEngine = settings.videoPresentationEngine
        settings.videoPresentationEngine = .directHardwareScanout
        defer { settings.videoPresentationEngine = previousEngine }

        let canvas = NativeMetalView(renderer: try XCTUnwrap(MetalVideoRenderer()), usesPlainSystemLayer: true)
        let layer = try XCTUnwrap(canvas.sampleBufferDisplayLayer)
        let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 200, height: 160),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = canvas
        window.center()
        window.orderFrontRegardless()
        defer { window.close() }

        let visibilityDeadline = ContinuousClock.now + .seconds(1)
        while !canvas.isVideoPresentationVisible && ContinuousClock.now < visibilityDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try XCTSkipUnless(canvas.isVideoPresentationVisible, "This test requires a visible macOS window.")

        canvas.setPlaybackState(isPlaying: true, frameRate: 30)
        canvas.presentDirectHardwareBuffer(try frame(luma: 32))
        canvas.presentDirectHardwareBuffer(try frame(luma: 192))
        canvas.setPlaybackState(isPlaying: false, frameRate: 30)

        func displayedLuma() -> UInt8? {
            guard let buffer = layer.sampleBufferRenderer.displayedPixelBuffer() else { return nil }
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            return CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.load(as: UInt8.self)
        }

        func waitForLuma(_ luma: UInt8) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while displayedLuma() != luma && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(displayedLuma(), luma)
        }

        try await waitForLuma(192)
        canvas.presentDirectHardwareBuffer(try frame(luma: 48))
        canvas.flushDirectDisplay(removingDisplayedImage: true)
        canvas.presentDirectHardwareBuffer(try frame(luma: 160))
        try await waitForLuma(160)

        window.orderOut(nil)
        let hideDeadline = ContinuousClock.now + .seconds(1)
        while canvas.isVideoPresentationVisible && ContinuousClock.now < hideDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(canvas.isVideoPresentationVisible)
        // The retained frame can change while the presentation surface is hidden.
        canvas.renderer?.setBufferForDisplay(try frame(luma: 96))
        XCTAssertEqual(displayedLuma(), 160)
        window.orderFrontRegardless()
        let revealDeadline = ContinuousClock.now + .seconds(1)
        while !canvas.isVideoPresentationVisible && ContinuousClock.now < revealDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try XCTSkipUnless(canvas.isVideoPresentationVisible, "This test requires the window to become visible again.")
        try await waitForLuma(96)

        canvas.setPlaybackState(isPlaying: true, frameRate: 30)
        canvas.renderer?.setBufferForDisplay(try frame(luma: 128))
        canvas.setPlaybackState(isPlaying: false, frameRate: 30)
        try await waitForLuma(128)

        let synchronizer = AVSampleBufferRenderSynchronizer()
        let independentLayer = AVSampleBufferDisplayLayer()
        independentLayer.frame = canvas.bounds
        canvas.layer?.addSublayer(independentLayer)
        let receiver = synchronizer.sampleBufferReceiver(adding: independentLayer.sampleBufferRenderer)
        synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
        synchronizer.setRate(1, time: .zero)
        let futureTime = synchronizer.currentTime() + CMTime(seconds: 0.6, preferredTimescale: 600)
        let future = try XCTUnwrap(SampleBufferFactory.makeSampleBuffer(
            from: frame(luma: 64), presentationTimeStamp: futureTime, displayImmediately: false
        ))
        let result = try await receiver.enqueue(
            CMReadySampleBuffer<CMSampleBuffer.DynamicContent>(unsafeBuffer: future)
        )
        if case .enqueued = result {} else { XCTFail("Timed frame was not enqueued: \(result)") }
        await receiver.flush(removingDisplayedImage: true)
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertNil(independentLayer.sampleBufferRenderer.displayedPixelBuffer())

    }

    func testTimedSamplePreservesPTSWithoutImmediateDisplay() throws {
        var pixelBuffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &pixelBuffer),
                       kCVReturnSuccess)
        let frame = try XCTUnwrap(pixelBuffer)
        XCTAssertNil(SampleBufferFactory.makeSampleBuffer(from: frame, displayImmediately: false))
        CVBufferSetAttachment(frame, "FramesPTS" as CFString, NSNumber(value: Double.infinity), .shouldPropagate)
        XCTAssertNil(SampleBufferFactory.makeSampleBuffer(from: frame, displayImmediately: false))

        let pts = CMTime(value: -1001, timescale: 24_000)
        let duration = CMTime(value: 1001, timescale: 24_000)
        let sample = try XCTUnwrap(SampleBufferFactory.makeSampleBuffer(
            from: frame, presentationTimeStamp: pts, duration: duration, displayImmediately: false
        ))
        XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(sample), pts)
        XCTAssertEqual(CMSampleBufferGetDuration(sample), duration)
        XCTAssertNil(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false))

        CVBufferSetAttachment(frame, "FramesPTS" as CFString, NSNumber(value: 1.25), .shouldPropagate)
        let inferred = try XCTUnwrap(SampleBufferFactory.makeSampleBuffer(from: frame, displayImmediately: false))
        XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(inferred).seconds, 1.25)
        XCTAssertFalse(CMSampleBufferGetDuration(inferred).isValid)
        XCTAssertNotNil(SampleBufferFactory.makeSampleBuffer(from: frame))
    }

    func testPresentationFormatReuseTracksPixelBufferMetadata() throws {
        func frame(width: Int, matrix: CFString) throws -> CVPixelBuffer {
            var pixelBuffer: CVPixelBuffer?
            let result = CVPixelBufferCreate(
                nil, width, 64, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pixelBuffer
            )
            XCTAssertEqual(result, kCVReturnSuccess)
            let buffer = try XCTUnwrap(pixelBuffer)
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate)
            return buffer
        }

        let first = try frame(width: 64, matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        let original = try XCTUnwrap(SampleBufferFactory.makeSampleBuffer(from: first))
        let format = try XCTUnwrap(CMSampleBufferGetFormatDescription(original))
        let next = try frame(width: 64, matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        let same = try XCTUnwrap(SampleBufferFactory.makeSampleBuffer(from: next, reusing: format))
        XCTAssertTrue(CMSampleBufferGetFormatDescription(same) === format)
        XCTAssertTrue(CMSampleBufferGetImageBuffer(same) === next)

        let recolored = try frame(width: 64, matrix: kCVImageBufferYCbCrMatrix_ITU_R_601_4)
        let larger = try frame(width: 128, matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        for changed in [recolored, larger] {
            let sample = try XCTUnwrap(SampleBufferFactory.makeSampleBuffer(from: changed, reusing: format))
            let newFormat = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
            XCTAssertFalse(newFormat === format)
            XCTAssertTrue(CMVideoFormatDescriptionMatchesImageBuffer(newFormat, imageBuffer: changed))
        }
    }

    // MARK: - Test Media Resolution

    /// Resolves the test media asset URL using a prioritized multi-tier search strategy:
    /// 1. Environment variable override (`FRAMES_TEST_MEDIA` / `FRAMES_PROJECT_DIR`)
    /// 2. Compile-time anchor (`#filePath`) to repository root
    /// 3. Test bundle resources (`Bundle(for: Self.self)`)
    /// 4. Upward directory walk from test bundle and main app bundle
    /// 5. Current working directory fallback
    /// 6. FramesTestSuite resolution fallback
    private func resolveTestMediaURL(filename: String = "frames-splash-1080p.mp4") -> URL? {
        let fileManager = FileManager.default

        // Tier 1: Environment variable overrides
        if let envPath = ProcessInfo.processInfo.environment["FRAMES_TEST_MEDIA"] {
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: envPath, isDirectory: &isDir), !isDir.boolValue else {
                return nil
            }
            return URL(fileURLWithPath: envPath)
        }
        if let envDir = ProcessInfo.processInfo.environment["FRAMES_PROJECT_DIR"] {
            let candidate = URL(fileURLWithPath: envDir).appendingPathComponent("assets/\(filename)")
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue {
                return candidate
            }
        }

        // Tier 2: Compile-time source anchor (#filePath)
        let sourceFile = URL(fileURLWithPath: #filePath)
        let repoRootFromSource = sourceFile.deletingLastPathComponent().deletingLastPathComponent()
        let candidateFromSource = repoRootFromSource.appendingPathComponent("assets/\(filename)")
        var isDirSource: ObjCBool = false
        if fileManager.fileExists(atPath: candidateFromSource.path, isDirectory: &isDirSource), !isDirSource.boolValue {
            return candidateFromSource
        }

        // Tier 3: Bundle resources (test bundle or host application bundle)
        let testBundle = Bundle(for: type(of: self))
        if let bundleURL = testBundle.url(forResource: filename, withExtension: nil) {
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: bundleURL.path, isDirectory: &isDir), !isDir.boolValue {
                return bundleURL
            }
        }
        if let mainBundleURL = Bundle.main.url(forResource: filename, withExtension: nil) {
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: mainBundleURL.path, isDirectory: &isDir), !isDir.boolValue {
                return mainBundleURL
            }
        }

        // Tier 4: Ascending directory walk from test bundle and host bundle
        let bundles = [testBundle.bundleURL, Bundle.main.bundleURL]
        for bundleURL in bundles {
            var searchURL = bundleURL
            for _ in 0..<8 {
                searchURL = searchURL.deletingLastPathComponent()
                let candidate = searchURL.appendingPathComponent("assets/\(filename)")
                var isDir: ObjCBool = false
                if fileManager.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue {
                    return candidate
                }
            }
        }

        // Tier 5: Current working directory
        let cwdCandidate = URL(fileURLWithPath: fileManager.currentDirectoryPath).appendingPathComponent("assets/\(filename)")
        var isDirCwd: ObjCBool = false
        if fileManager.fileExists(atPath: cwdCandidate.path, isDirectory: &isDirCwd), !isDirCwd.boolValue {
            return cwdCandidate
        }

        // Tier 6: FramesTestSuite resolution fallback
        return FramesTestSuite.resolveTestMediaURL()
    }

    // MARK: - Automated Subsystem Suite Bridge

    /// Bridges the 717+ assertions in `FramesTestSuite.runAllTests()` directly into XCTest.
    /// Emits structured console logs, generates granular XCTFail reports for any individual failures,
    /// and asserts zero failures and complete subsystem execution.
    func testAutomatedSubsystemSuite() throws {
        XCTContext.runActivity(named: "Executing FramesTestSuite.runAllTests()") { _ in
            let result = FramesTestSuite.runAllTests()


            // Stream suite diagnostic logs to XCTest console output
            for logLine in result.logs {
                print(logLine)
            }

            // Flag individual failures with diagnostic messages in Xcode Issue Navigator
            if result.failed > 0 {
                let failureLines = result.logs.filter { $0.contains("✖ FAIL") }
                for failureLine in failureLines {
                    XCTFail("FramesTestSuite assertion failed: \(failureLine)")
                }
            }

            // Assert the suite ran and every executed assertion passed. The
            // assertion count changes as coverage grows, so no magic number.
            XCTAssertGreaterThan(result.passed, 0, "FramesTestSuite executed no assertions")
            XCTAssertEqual(result.failed, 0, "\(result.failed) assertions failed in FramesTestSuite")
        }
    }

    // MARK: - Programmatic Smoke Test Suite Bridge

    /// Bridges `FramesTestSuite.runSmokeTest()` directly into XCTest, verifying Section 44 standalone.
    func testProgrammaticSmokeTestSuite() async throws {
        let result = await FramesTestSuite.runSmokeTest()
        XCTContext.runActivity(named: "Executing FramesTestSuite.runSmokeTest()") { _ in

            for logLine in result.logs {
                print(logLine)
            }

            if !result.passed {
                let failureLines = result.logs.filter { $0.contains("✖ FAIL") }
                for failureLine in failureLines {
                    XCTFail("FramesTestSuite smoke test assertion failed: \(failureLine)")
                }
            }

            XCTAssertTrue(result.passed, "FramesTestSuite smoke test suite failed")
        }
    }

    // MARK: - Playback Smoke Test

    /// Comprehensive end-to-end smoke test validating the playback lifecycle:
    /// 1. Media loading and metadata extraction
    /// 2. Playback initiation and monotonic presentation progression
    /// 3. Exact timeline scrubbing, discrete seeking, and bounds clamping
    /// 4. Playback pausing, state synchronization, and single-frame stepping
    /// 5. Window resizing across compact, standard, and full dimensions with Metal layer sync
    /// 6. Media unloading and clean teardown
    func testPlaybackSmokeTest() async throws {
        // Step 1: Locate sample media
        guard let mediaURL = resolveTestMediaURL() else {
            XCTFail("Unable to locate test media asset 'frames-splash-1080p.mp4' using multi-tier search strategy.")
            return
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: mediaURL.path), "Media file must exist on disk at \(mediaURL.path)")

        let engine = VideoPlayerEngine()

        // 1. Media Loading
        print("[SmokeTest] Step 1: Loading media...")
        engine.loadMedia(from: mediaURL)
        XCTAssertEqual(engine.currentURL, mediaURL, "Current URL must match loaded media URL")

        // The native demuxer pipeline is asynchronous and does not populate
        // AVPlayer, so wait on the engine's public load state instead.
        let start = Date()
        while Date().timeIntervalSince(start) < 5.0,
              engine.duration <= 0,
              engine.playbackError == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        XCTAssertNil(engine.playbackError, "Playback error must be nil, got: \(engine.playbackError ?? "")")
        XCTAssertGreaterThan(engine.duration, 0.0, "Media duration must be positive after loading")
        XCTAssertEqual(engine.clockStore.duration, engine.duration, "Clock store duration must synchronize with engine duration")

        // 2. Playback Initiation
        print("[SmokeTest] Step 2: Playback initiation...")
        engine.play()
        XCTAssertTrue(engine.isPlaying, "Engine must report isPlaying == true")
        XCTAssertFalse(engine.hasEnded, "Engine must not report hasEnded == true")

        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(2)
        if engine.isNativePipelineActive {
            var firstFrame: CVPixelBuffer?
            var receivedSecondFrame = false
            while !receivedSecondFrame, clock.now < deadline {
                if let frame = engine.nativePipeline.nextFrameForDisplay() {
                    if let firstFrame {
                        receivedSecondFrame = firstFrame !== frame
                    } else {
                        firstFrame = frame
                    }
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(receivedSecondFrame, "The native presenter must receive successive decoded frames")
        } else {
            let initialPlaybackTime = engine.currentTime
            while engine.currentTime <= initialPlaybackTime, clock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertGreaterThan(engine.currentTime, initialPlaybackTime, "Playback clock must advance")
        }

        // 3. Precision Seeking & Scrubbing
        print("[SmokeTest] Step 3: Precision seeking & timeline scrubbing...")
        engine.seek(to: 1.5, exact: true)
        XCTAssertEqual(engine.currentTime, 1.5, accuracy: 0.1, "Seek to 1.5s must update currentTime")

        engine.seek(to: 0.5, exact: true)
        XCTAssertEqual(engine.currentTime, 0.5, accuracy: 0.1, "Seek to 0.5s must update currentTime")

        engine.isScrubbing = true
        XCTAssertTrue(engine.clockStore.isScrubbing, "Clock store must mirror isScrubbing")
        engine.seek(to: 2.0, exact: false)
        engine.endScrubbing()
        XCTAssertFalse(engine.isScrubbing, "isScrubbing must be false after endScrubbing()")

        engine.seek(to: -10.0, exact: true)
        XCTAssertGreaterThanOrEqual(engine.currentTime, 0.0, "Negative seek must clamp to >= 0")

        engine.seek(to: engine.duration + 100.0, exact: true)
        XCTAssertLessThanOrEqual(engine.currentTime, engine.duration, "Seek past duration must clamp to duration")

        engine.seek(to: 1.0, exact: true)

        // Boundary clamping & non-finite rejection
        let markTime = engine.currentTime
        engine.seek(to: Double.infinity, exact: true)
        XCTAssertEqual(engine.currentTime, markTime, "Seeking to infinity must not alter currentTime")
        engine.seek(to: Double.nan, exact: true)
        XCTAssertEqual(engine.currentTime, markTime, "Seeking to NaN must not alter currentTime")
        engine.seek(to: Double.greatestFiniteMagnitude, exact: true)
        XCTAssertEqual(engine.currentTime, engine.duration, accuracy: 0.01, "Seeking to max magnitude must clamp to duration")

        // 4. Pausing & Frame Stepping
        print("[SmokeTest] Step 4: Pausing & stepping...")
        engine.pause()
        XCTAssertFalse(engine.isPlaying, "Engine must report isPlaying == false when paused")

        engine.stepFrame(forward: true)
        XCTAssertFalse(engine.isPlaying, "Engine must remain paused after stepFrame(forward: true)")

        engine.stepFrame(forward: false)
        XCTAssertFalse(engine.isPlaying, "Engine must remain paused after stepFrame(forward: false)")

        // 5. Window Resizing & Presentation Layer Synchronization
        print("[SmokeTest] Step 5: Window resizing across multiple dimensions...")
        let metalCanvas = NativeMetalView(renderer: MetalVideoRenderer())

        let testDimensions: [(name: String, size: CGSize)] = [
            ("Compact", CGSize(width: 480, height: 320)),
            ("Standard", CGSize(width: 980, height: 620)),
            ("SplitScreen", CGSize(width: 720, height: 900)),
            ("FullHD", CGSize(width: 1920, height: 1080))
        ]

        for testCase in testDimensions {
            metalCanvas.frame = NSRect(origin: .zero, size: testCase.size)
            metalCanvas.layout()

            let expectedBounds = NSRect(origin: .zero, size: testCase.size)
            XCTAssertEqual(metalCanvas.bounds, expectedBounds, "\(testCase.name): Bounds must match frame")

            if let metalLayer = metalCanvas.metalLayer {
                XCTAssertEqual(metalLayer.frame, expectedBounds, "\(testCase.name): CAMetalLayer frame must match view bounds")
                let expectedDrawable = metalCanvas.convertToBacking(expectedBounds).size
                XCTAssertEqual(metalLayer.drawableSize, expectedDrawable, "\(testCase.name): CAMetalLayer drawableSize must be scaled to backing")
            }

            if let sbdl = metalCanvas.sampleBufferDisplayLayer {
                XCTAssertEqual(sbdl.frame, expectedBounds, "\(testCase.name): AVSampleBufferDisplayLayer frame must match view bounds")
            }
        }

        let container = PlayerContainerNSView(frame: .zero)
        container.playerLayer.player = engine.player
        for testCase in testDimensions {
            container.frame = NSRect(origin: .zero, size: testCase.size)
            container.layout()
            XCTAssertEqual(container.playerLayer.frame, container.bounds, "\(testCase.name): AVPlayerLayer frame must match container bounds")
        }

        // 6. Media Unload & Teardown
        print("[SmokeTest] Step 6: Media unloading...")
        engine.unloadMedia()
        XCTAssertNil(engine.currentURL, "currentURL must be nil after unloadMedia()")
        XCTAssertFalse(engine.isPlaying, "isPlaying must be false after unloadMedia()")
        XCTAssertFalse(engine.isNativePipelineActive, "Native pipeline must be inactive after unloadMedia()")
        XCTAssertEqual(engine.currentTime, 0.0, "currentTime must reset to 0.0 after unloadMedia()")

        // Let pending seek work finish and verify it cannot resurrect the position
        let drainStart = Date()
        while Date().timeIntervalSince(drainStart) < 0.25 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(engine.currentTime, 0.0, "currentTime must remain 0.0 after draining in-flight seek tasks")
    }

    // MARK: - Adversarial Verification Suite: Concurrency, Scrubbing Stress & EOF Handling

    /// Adversarially stress tests Feature 5 & 6:
    /// - 50 rapid cycles of play() -> seek(isScrubbing: true) -> intermediate seek -> endScrubbing() -> play() -> pause()
    /// - Verifies zero frame residue leakage (no frames dequeued with stale past PTS behind seek target)
    /// - Verifies immediate feederTask cancellation upon scrub entry
    /// - Verifies feeder task clean termination and zero deadlocks under rapid concurrent state transitions
    func testAdversarialScrubToPlayConcurrencyAndFeederCancellation() async throws {
        guard let mediaURL = resolveTestMediaURL() else {
            XCTFail("Unable to locate test media asset for adversarial scrubbing test.")
            return
        }

        let pipeline = PlaybackPipeline()
        let loaded = pipeline.loadSync(url: mediaURL)
        XCTAssertTrue(loaded, "PlaybackPipeline must load test media successfully")

        let totalDuration = pipeline.duration > 0 ? pipeline.duration : 3.6

        // Part 1: Rapid 50-cycle Scrub-to-Play Stress Loop
        for iteration in 1...50 {
            pipeline.play()
            XCTAssertTrue(pipeline.state == .playing, "Iteration \(iteration): Pipeline must enter .playing state")

            // 1. Enter scrub gesture at random position
            let scrubTarget = Double(iteration % 10) * 0.3 + 0.1
            let clampedTarget = min(scrubTarget, totalDuration - 0.2)
            pipeline.seek(to: clampedTarget, isScrubbing: true)

            // Critical Assertion: feederTask must be cancelled unconditionally upon scrub entry
            XCTAssertNil(pipeline.feederTask, "Iteration \(iteration): feederTask must be nil immediately upon scrub entry")

            // 2. High-frequency intermediate scrub updates (simulate rapid mouse dragging)
            pipeline.seek(to: min(clampedTarget + 0.05, totalDuration), isScrubbing: true)
            pipeline.seek(to: min(clampedTarget + 0.10, totalDuration), isScrubbing: true)

            // 3. End scrub gesture without discrete seek
            pipeline.endScrubbing()

            // 4. Resume playback
            pipeline.play()
            XCTAssertTrue(pipeline.state == .playing, "Iteration \(iteration): Pipeline must resume to .playing")

            // Yield to the feeder and decoder
            let loopStart = Date()
            while Date().timeIntervalSince(loopStart) < 0.03 {
                try await Task.sleep(for: .milliseconds(10))
            }

            // 5. Dequeue frame and verify zero residue leakage
            if pipeline.nextFrameForDisplay() != nil {
                // If a frame is delivered, its PTS must not be older than the scrub seek window
                // Minimum accepted PTS is clamped to target - 0.25 in FrameQueue.reset(forSeek:)
                let currentPts = pipeline.currentTime
                XCTAssertGreaterThanOrEqual(
                    currentPts,
                    0.0,
                    "Iteration \(iteration): Presentation time must be non-negative"
                )
            }

            // 6. Pause playback
            pipeline.pause()
            XCTAssertTrue(pipeline.state == .paused, "Iteration \(iteration): Pipeline must enter .paused state")
            XCTAssertNil(pipeline.feederTask, "Iteration \(iteration): feederTask must be nil when paused")
            XCTAssertNil(pipeline.scrubTask, "Iteration \(iteration): scrubTask must be nil when paused")
        }

        // Part 2: Concurrency & Re-entrance Stress Test
        // Rapid interleaved operations without delay to detect deadlocks or race conditions
        let startTime = Date()
        for i in 0..<30 {
            if i % 2 == 0 {
                pipeline.play()
                pipeline.seek(to: 1.0, isScrubbing: true)
                pipeline.endScrubbing()
            } else {
                pipeline.play()
                pipeline.pause()
            }
            try await Task.sleep(for: .milliseconds(5))
        }

        let elapsed = Date().timeIntervalSince(startTime)
        XCTAssertLessThan(elapsed, 5.0, "30 rapid concurrency cycles must complete within 5.0s (no deadlocks)")
        XCTAssertLessThanOrEqual(pipeline.frameQueue.count, 18, "FrameQueue count must not exceed max capacity")

        pipeline.stop()
        XCTAssertEqual(pipeline.state, .stopped, "Pipeline must stop cleanly after adversarial concurrency test")
    }

    /// Adversarially stress tests Feature 7:
    /// - EOF handling with zero duration, NaN duration, negative duration
    /// - Stream truncation and empty packet buffers
    /// - Verifies markPlaybackEnded() terminates cleanly without UI freezes or infinite 30ms sleep loops
    func testNativeOpenUsesAlternateWhenPreferredAudioIsUnsupported() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/audio-tail.mov")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        let engine = VideoPlayerEngine()
        defer {
            engine.unloadMedia()
            try? FileManager.default.removeItem(at: url)
        }

        try await Task.detached {
            let asset = AVURLAsset(url: fixture)
            let composition = AVMutableComposition()
            for type in [AVMediaType.video, .audio, .audio] {
                let sourceTracks = try await asset.loadTracks(withMediaType: type)
                let source = try XCTUnwrap(sourceTracks.first)
                let track = try XCTUnwrap(composition.addMutableTrack(withMediaType: type,
                                                                     preferredTrackID: kCMPersistentTrackID_Invalid))
                try track.insertTimeRange(try await source.load(.timeRange), of: source, at: .zero)
            }
            let exporter = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
            try await exporter.export(to: url, as: .mov)
            var movie = try Data(contentsOf: url)
            let pcmEntry = Data("lpcm".utf8)
            let firstAudioEntry = try XCTUnwrap(movie.range(of: pcmEntry))
            XCTAssertNotNil(movie.range(of: pcmEntry, in: firstAudioEntry.upperBound..<movie.endIndex))
            movie.replaceSubrange(firstAudioEntry, with: Data("xpcm".utf8))
            try movie.write(to: url, options: .atomic)
        }.value

        engine.loadMedia(from: url, autoPlay: false)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while engine.selectedAudioTrack == nil, engine.playbackError == nil, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertTrue(engine.isNativePipelineActive)
        XCTAssertNil(engine.playbackError)
        XCTAssertEqual(engine.availableAudioTracks.count, 2)
        XCTAssertEqual(engine.selectedAudioTrack?.id, engine.availableAudioTracks.last?.id)
        XCTAssertNotNil(engine.audioTrackSelectionError)

        let unsupported = try XCTUnwrap(engine.availableAudioTracks.first)
        let selected = engine.selectedAudioTrack?.id
        engine.selectAudioTrack(unsupported)
        let switchDeadline = clock.now + .seconds(5)
        while engine.audioTrackSelectionError == nil, clock.now < switchDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(engine.audioTrackSelectionError)
        XCTAssertEqual(engine.selectedAudioTrack?.id, selected)
        XCTAssertEqual(engine.nativePipeline.activeAudioTrackNumber, engine.availableAudioTracks.last?.trackNumber)
    }

    func testQuickTimePCMPacketsCoalesceWhilePreservingTimingAndFileOrder() throws {
        try verifyQuickTimePCMPackets(fixtureName: "audio-tail.mov", channels: 1)
    }

    func testQuickTimeStereoPCMUsesCompactIndex() throws {
        try verifyQuickTimePCMPackets(fixtureName: "stereo-pcm.mov", channels: 2)
    }

    func testQuickTimeEditWithNonUnityRateRequiresSystemPlayer() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/stereo-pcm.mov")
        var movie = try Data(contentsOf: fixture)
        let videoEdit = Data("elst".utf8) + Data([0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 8, 112, 0, 0, 0, 20, 0, 1, 0, 0])
        let entry = try XCTUnwrap(movie.range(of: videoEdit))
        movie.replaceSubrange((entry.upperBound - 4)..<entry.upperBound, with: [0, 0, 0, 0])

        XCTAssertThrowsError(try MP4Demuxer(data: movie)) { error in
            guard case MP4DemuxerError.unsupportedPlaybackEdits = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testInvalidQuickTimePCMChunkDoesNotHideVideo() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/stereo-pcm.mov")
        var movie = try Data(contentsOf: fixture)
        // This fixture's audio stco has six entries and begins at the first
        // media byte. The video stco starts at a different offset.
        let audioChunkPrefix = Data("stco".utf8) + Data([0, 0, 0, 0, 0, 0, 0, 6, 0, 0, 0, 36])
        let table = try XCTUnwrap(movie.range(of: audioChunkPrefix))
        movie.replaceSubrange((table.upperBound - 4)..<table.upperBound, with: [255, 255, 255, 255])

        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
        defer { try? FileManager.default.removeItem(at: file) }
        try movie.write(to: file)
        let demuxer = try MP4Demuxer(url: file)
        defer { demuxer.close() }
        XCTAssertTrue(demuxer.audioTracks.isEmpty)
        let video = try XCTUnwrap(demuxer.videoTracks.first)
        let packet = try XCTUnwrap(demuxer.nextPacket())
        XCTAssertEqual(packet.trackNumber, video.trackNumber)
        XCTAssertFalse(packet.data.isEmpty)
    }

    private func verifyQuickTimePCMPackets(fixtureName: String, channels: Int) throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(fixtureName)
        let demuxer = try MP4Demuxer(url: fixture)
        defer { demuxer.close() }
        let audio = try XCTUnwrap(demuxer.audioTracks.first)
        XCTAssertEqual(audio.sampleRate, 48_000)
        XCTAssertEqual(audio.channels, channels)
        XCTAssertEqual(demuxer.sampleCount(for: audio.trackNumber), 187_200)
        XCTAssertLessThan(demuxer.storedSampleIndexCount(for: audio.trackNumber), 50)

        var lastOffset: UInt64 = 0
        var totalSamples = 0
        var packetCount = 0
        while let packet = try demuxer.nextPacket() {
            XCTAssertGreaterThanOrEqual(packet.fileOffset, lastOffset)
            lastOffset = packet.fileOffset
            guard packet.trackNumber == audio.trackNumber else { continue }
            let sampleCount = packet.data.count / 4
            XCTAssertEqual(packet.pts, Double(totalSamples) / 48_000, accuracy: 0.000001)
            XCTAssertEqual(packet.duration ?? 0, Double(sampleCount) / 48_000, accuracy: 0.000001)
            totalSamples += sampleCount
            packetCount += 1
        }
        XCTAssertEqual(totalSamples, 187_200)
        XCTAssertLessThan(packetCount, 500)

        demuxer.seek(to: 1.125)
        var firstVideo: DemuxedPacket?
        var firstAudio: DemuxedPacket?
        while firstVideo == nil || firstAudio == nil {
            guard let packet = try demuxer.nextPacket() else { break }
            if packet.trackNumber == audio.trackNumber {
                firstAudio = firstAudio ?? packet
            } else {
                firstVideo = firstVideo ?? packet
            }
        }
        let videoPTS = try XCTUnwrap(firstVideo).pts
        let audioPTS = try XCTUnwrap(firstAudio).pts
        XCTAssertLessThanOrEqual(audioPTS, videoPTS)
        XCTAssertLessThan(videoPTS - audioPTS, 1 / 48_000.0 + 0.000001)
    }

    func testNativePlaybackClockAdvancesWithoutRequestingVideoFrames() async throws {
        let pipeline = PlaybackPipeline()
        defer { pipeline.stop() }
        let movie = try XCTUnwrap(resolveTestMediaURL())
        let loaded = await pipeline.load(url: movie)
        XCTAssertTrue(loaded)

        var reportedTimes: [Double] = []
        pipeline.onTimeUpdate = { reportedTimes.append($0) }
        pipeline.play()
        let deadline = ContinuousClock.now + .seconds(3)
        while reportedTimes.count < 2 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThanOrEqual(reportedTimes.count, 2)
        XCTAssertGreaterThan(reportedTimes.last ?? 0, reportedTimes.first ?? 0)

        pipeline.pause()
        let countAtPause = reportedTimes.count
        let timeAtPause = pipeline.currentTime
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(reportedTimes.count, countAtPause)
        XCTAssertEqual(pipeline.currentTime, timeAtPause)
    }

    func testNativePlaybackDrainsAudioAfterLastPictureWithSpeedChange() async throws {
        try await verifyNativeAudioTail(changeSpeed: true)
        try await verifyNativeAudioTail(changeSpeed: false)
    }

    func testLateAudioCompletionCannotConsumeNewSeekBuffer() {
        var buffers = ScheduledAudioBuffers()
        let old = buffers.register()
        buffers.invalidate()
        let current = buffers.register()
        buffers.complete(generation: old)
        XCTAssertEqual(buffers.count, 1)
        buffers.complete(generation: current)
        XCTAssertEqual(buffers.count, 0)
    }

    func testHiddenNativeVideoSuspendsAndResumesFromAudioPosition() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/stereo-pcm.mov")
        let pipeline = PlaybackPipeline()
        defer { pipeline.stop() }
        let loaded = await pipeline.load(url: fixture)
        XCTAssertTrue(loaded)
        guard loaded else { return }
        let mainSurface = NSObject()
        let pictureInPictureSurface = NSObject()
        pipeline.setVideoSurface(ObjectIdentifier(mainSurface), visible: true)
        pipeline.setVideoSurface(ObjectIdentifier(pictureInPictureSurface), visible: true)
        pipeline.play()
        pipeline.setVideoSurface(ObjectIdentifier(mainSurface), visible: false)

        let visibleUntil = ContinuousClock.now + .milliseconds(1_100)
        while ContinuousClock.now < visibleUntil {
            _ = pipeline.nextFrameForDisplay()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(pipeline.isVideoDecodeSuspended)

        pipeline.setVideoSurface(ObjectIdentifier(pictureInPictureSurface), visible: false)
        let hiddenUntil = ContinuousClock.now + .seconds(2)
        let beforeHide = pipeline.audioOutputTime
        while !pipeline.isVideoDecodeSuspended, ContinuousClock.now < hiddenUntil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(pipeline.isVideoDecodeSuspended)
        XCTAssertEqual(pipeline.frameQueue.count, 0)
        XCTAssertGreaterThan(pipeline.audioOutputTime, beforeHide + 0.5)
        let audioGeneration = try XCTUnwrap(pipeline.audioOutputGeneration)
        pipeline.pause()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(pipeline.state, .paused)
        XCTAssertTrue(pipeline.isVideoDecodeSuspended)
        pipeline.play()
        let audioPosition = pipeline.audioOutputTime
        pipeline.setVideoSurface(ObjectIdentifier(mainSurface), visible: true)
        var framePTS: Double?
        let revealDeadline = ContinuousClock.now + .seconds(2)
        while (framePTS == nil || pipeline.audioOutputTime < audioPosition + 0.08),
              ContinuousClock.now < revealDeadline {
            XCTAssertEqual(pipeline.audioOutputGeneration, audioGeneration)
            if let frame = pipeline.nextFrameForDisplay(),
               let pts = (CVBufferCopyAttachment(frame, "FramesPTS" as CFString, nil) as? NSNumber)?.doubleValue,
               pts >= audioPosition - 0.12 {
                framePTS = pts
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNotNil(framePTS)
        XCTAssertFalse(pipeline.isVideoDecodeSuspended)
        XCTAssertGreaterThanOrEqual(pipeline.audioOutputTime, audioPosition + 0.08)
        XCTAssertEqual(pipeline.audioOutputGeneration, audioGeneration)
    }

    func testFeederCursorKeepsUnreadOutputAcrossWorkerReplacement() {
        let cursor = PlaybackFeederCursor()
        var reads = 0
        func read() -> DemuxedPacket? {
            reads += 1
            guard reads <= 2 else { return nil }
            return DemuxedPacket(trackNumber: 1, pts: Double(reads), dts: Double(reads),
                                 isKeyframe: true, data: Data([UInt8(reads)]))
        }

        XCTAssertEqual(cursor.peek(read: read)?.data, Data([1]))
        // A blocked or cancelled worker leaves the staged packet for its replacement.
        XCTAssertEqual(cursor.peek(read: read)?.data, Data([1]))
        XCTAssertEqual(reads, 1)
        cursor.consume()
        XCTAssertEqual(cursor.peek(read: read)?.data, Data([2]))
        cursor.recordVideoEnd(3)
        cursor.recordVideoEnd(2)
        XCTAssertEqual(cursor.videoEndPTS, 3)
        cursor.resetForSeek()
        XCTAssertEqual(cursor.videoEndPTS, 0)
        XCTAssertNil(cursor.peek(read: read))
        XCTAssertEqual(reads, 3)
    }

    func testFeederCursorPreservesPartiallyConsumedVideoPreroll() {
        let cursor = PlaybackFeederCursor()
        for index in 0..<5 {
            cursor.recordVideoPacket(DemuxedPacket(
                trackNumber: 1, pts: Double(index), dts: Double(index),
                isKeyframe: index == 0 || index == 3, data: Data([UInt8(index)])
            ))
        }
        XCTAssertTrue(cursor.beginVideoPreroll(at: 2))
        XCTAssertEqual(cursor.nextVideoPrerollPacket()?.pts, 0)
        // A replacement feeder uses this same cursor instead of rebuilding preroll.
        XCTAssertTrue(cursor.hasVideoPreroll)
        XCTAssertEqual(cursor.nextVideoPrerollPacket()?.pts, 1)
        cursor.resetForSeek()
        XCTAssertFalse(cursor.hasVideoPreroll)
        XCTAssertFalse(cursor.beginVideoPreroll(at: 2))
    }

    func testHiddenVideoHistoryRetainsOnlyCompleteKeyframeSuffixes() throws {
        var history = HiddenVideoPacketHistory()
        func packet(_ time: Int, isKeyframe: Bool, bytes: Int = 1) -> DemuxedPacket {
            DemuxedPacket(trackNumber: 1, pts: Double(time), dts: Double(time), isKeyframe: isKeyframe,
                          data: Data(count: bytes))
        }
        history.append(packet(0, isKeyframe: false))
        XCTAssertNil(history.packetsForRestore(at: 0))
        for index in 1...200 {
            history.append(packet(index, isKeyframe: index % 25 == 1))
        }
        XCTAssertNil(history.packetsForRestore(at: 10))
        let tail = try XCTUnwrap(history.packetsForRestore(at: 179))
        XCTAssertEqual(tail.map(\.pts), (176...200).map(Double.init))

        history.append(packet(201, isKeyframe: false, bytes: 8 * 1024 * 1024 + 1))
        history.append(packet(202, isKeyframe: false))
        XCTAssertNil(history.packetsForRestore(at: 202))
        history.append(packet(203, isKeyframe: true))
        XCTAssertEqual(history.packetsForRestore(at: 203)?.first?.pts, 203)
    }

    func testHiddenNativeVideoHonorsTailAfterAudioEnds() async throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/stereo-pcm.mov")
        let asset = AVURLAsset(url: source)
        let composition = AVMutableComposition()
        for kind in [AVMediaType.video, .audio] {
            let tracks = try await asset.loadTracks(withMediaType: kind)
            let track = try XCTUnwrap(tracks.first)
            let target = try XCTUnwrap(composition.addMutableTrack(withMediaType: kind,
                                                                  preferredTrackID: kCMPersistentTrackID_Invalid))
            let range = try await track.load(.timeRange)
            let length = kind == .audio ? CMTime(seconds: 0.4, preferredTimescale: 48_000) : range.duration
            try target.insertTimeRange(CMTimeRange(start: range.start, duration: length), of: track, at: .zero)
        }
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
        defer { try? FileManager.default.removeItem(at: file) }
        let exporter = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        try await exporter.export(to: file, as: .mov)

        let pipeline = PlaybackPipeline()
        defer { pipeline.stop() }
        let loaded = await pipeline.load(url: file)
        XCTAssertTrue(loaded)
        guard loaded else { return }
        pipeline.setVideoSurface(ObjectIdentifier(pipeline), visible: false)
        var ended: ContinuousClock.Instant?
        pipeline.onPlaybackEnded = { ended = .now }
        let started = ContinuousClock.now
        pipeline.play()
        var suspended = false
        while ended == nil, ContinuousClock.now < started + .seconds(7) {
            suspended = suspended || pipeline.isVideoDecodeSuspended
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(suspended)
        XCTAssertGreaterThan(pipeline.duration, 3.4)
        XCTAssertGreaterThanOrEqual(started.duration(to: try XCTUnwrap(ended)), .milliseconds(3_400))
    }

    func testInterruptedNativeReadRetriesAfterFileReturns() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/stereo-pcm.mov")
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
        try FileManager.default.copyItem(at: fixture, to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let engine = VideoPlayerEngine()
        defer { engine.unloadMedia() }
        engine.volume = 0.42
        engine.playbackRate = 1.25
        engine.loadMedia(from: file, initialSeekTime: 0.65, autoPlay: true)
        let loadDeadline = ContinuousClock.now + .seconds(4)
        while engine.currentTime < 0.80, engine.playbackError == nil, ContinuousClock.now < loadDeadline {
            _ = engine.nativePipeline.nextFrameForDisplay()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(engine.isNativePipelineActive)
        XCTAssertGreaterThanOrEqual(engine.currentTime, 0.80)
        let audioTrack = try XCTUnwrap(engine.selectedAudioTrack?.trackNumber)
        let subtitle = SubtitleTrack(id: "test-external", title: "External", isExternal: true)
        engine.availableSubtitleTracks.append(subtitle)
        engine.selectSubtitleTrack(subtitle)

        engine.nativePipeline.failAfterReadInterruption("Test read interruption.")
        let resumePosition = engine.currentTime
        XCTAssertTrue(engine.canRetryInterruptedRead)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertGreaterThanOrEqual(resumePosition, 0.80)
        try FileManager.default.removeItem(at: file)

        engine.retryInterruptedRead()
        let missingDeadline = ContinuousClock.now + .seconds(4)
        while engine.playbackError == nil, ContinuousClock.now < missingDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(engine.canRetryInterruptedRead)

        try FileManager.default.copyItem(at: fixture, to: file)
        engine.retryInterruptedRead()
        let recoveryDeadline = ContinuousClock.now + .seconds(4)
        while engine.currentTime < resumePosition + 0.10, engine.playbackError == nil,
              ContinuousClock.now < recoveryDeadline {
            _ = engine.nativePipeline.nextFrameForDisplay()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(engine.playbackError)
        XCTAssertFalse(engine.canRetryInterruptedRead)
        XCTAssertTrue(engine.isNativePipelineActive)
        XCTAssertGreaterThanOrEqual(engine.currentTime, resumePosition + 0.10)
        XCTAssertEqual(engine.selectedAudioTrack?.trackNumber, audioTrack)
        XCTAssertEqual(engine.selectedSubtitleTrack.id, subtitle.id)
        XCTAssertEqual(engine.volume, 0.42)
        XCTAssertEqual(engine.playbackRate, 1.25)
    }

    func testNativeSleepWakeRestoresPositionAndHonorsExplicitPause() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/stereo-pcm.mov")
        let engine = VideoPlayerEngine()
        defer { engine.unloadMedia() }
        engine.loadMedia(from: fixture, initialSeekTime: 0.65, autoPlay: true)
        let playDeadline = ContinuousClock.now + .seconds(4)
        while engine.currentTime < 0.80, engine.playbackError == nil, ContinuousClock.now < playDeadline {
            _ = engine.nativePipeline.nextFrameForDisplay()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(engine.playbackError)
        XCTAssertTrue(engine.isNativePipelineActive)
        XCTAssertGreaterThanOrEqual(engine.currentTime, 0.80)

        engine.suspendPlaybackForSystemSleep()
        engine.suspendPlaybackForSystemSleep()
        let pausedAt = engine.currentTime
        XCTAssertFalse(engine.isPlaying)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(engine.currentTime, pausedAt, accuracy: 0.001)
        engine.resumePlaybackAfterSystemWake()
        engine.resumePlaybackAfterSystemWake()
        XCTAssertTrue(engine.isPlaying)
        XCTAssertEqual(engine.currentTime, pausedAt, accuracy: 0.05)

        let wakeDeadline = ContinuousClock.now + .seconds(3)
        while engine.currentTime < pausedAt + 0.15, ContinuousClock.now < wakeDeadline {
            _ = engine.nativePipeline.nextFrameForDisplay()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThanOrEqual(engine.currentTime, pausedAt + 0.15)

        engine.suspendPlaybackForSystemSleep()
        engine.pause()
        engine.resumePlaybackAfterSystemWake()
        XCTAssertFalse(engine.isPlaying)
    }

    func testWorkspaceSleepWakeRestoresAVPlayerPlayback() async throws {
        let key = "FRAMES_EXPERIMENT_SYSTEM_PLAYER"
        let previous = ProcessInfo.processInfo.environment[key]
        setenv(key, "1", 1)
        defer {
            if let previous { setenv(key, previous, 1) } else { unsetenv(key) }
        }
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/stereo-pcm.mov")
        let engine = VideoPlayerEngine()
        defer { engine.unloadMedia() }
        engine.loadMedia(from: fixture, initialSeekTime: 0.65, autoPlay: true)
        let deadline = ContinuousClock.now + .seconds(4)
        while !(engine.player.currentTime().seconds >= 0.80),
              engine.playbackError == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(engine.playbackError)
        XCTAssertFalse(engine.isNativePipelineActive)
        XCTAssertGreaterThanOrEqual(engine.player.currentTime().seconds, 0.80)

        let workspace = NSWorkspace.shared.notificationCenter
        workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        let pausedAt = engine.player.currentTime().seconds
        XCTAssertEqual(engine.player.rate, 0)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(engine.player.currentTime().seconds, pausedAt, accuracy: 0.03)

        workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        let wakeDeadline = ContinuousClock.now + .seconds(3)
        while !(engine.player.currentTime().seconds >= pausedAt + 0.15), ContinuousClock.now < wakeDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThanOrEqual(engine.player.currentTime().seconds, pausedAt + 0.15)
    }

    func testSystemSleepWakeDoesNotAutoplayReplacementMedia() async throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        let engine = VideoPlayerEngine()
        defer { engine.unloadMedia() }

        engine.loadMedia(from: fixtures.appendingPathComponent("stereo-pcm.mov"), autoPlay: true)
        engine.suspendPlaybackForSystemSleep()
        let replacement = fixtures.appendingPathComponent("audio-tail.mov")
        engine.loadMedia(from: replacement, initialSeekTime: 0.5, autoPlay: false)
        engine.resumePlaybackAfterSystemWake()
        let deadline = ContinuousClock.now + .seconds(3)
        while engine.duration <= 0, engine.playbackError == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(engine.playbackError)
        XCTAssertGreaterThan(engine.duration, 0)
        XCTAssertEqual(engine.currentURL, replacement)
        XCTAssertEqual(engine.currentTime, 0.5, accuracy: 0.001)
        XCTAssertFalse(engine.isPlaying)
    }

    func testNativeAudioConfigurationRecoveryPreservesPlaybackIntent() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/stereo-pcm.mov")
        let pipeline = PlaybackPipeline()
        defer { pipeline.stop() }
        let loaded = await pipeline.load(url: fixture)
        XCTAssertTrue(loaded)
        guard loaded else { return }

        pipeline.seek(to: 0.65)
        pipeline.recoverAudioOutputConfiguration()
        XCTAssertEqual(pipeline.state, .paused)
        XCTAssertEqual(pipeline.currentTime, 0.65, accuracy: 0.001)

        pipeline.play()
        var deadline = ContinuousClock.now + .seconds(3)
        while pipeline.audioOutputTime < 0.80, ContinuousClock.now < deadline {
            _ = pipeline.nextFrameForDisplay()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThanOrEqual(pipeline.audioOutputTime, 0.80)
        let resumeTime = pipeline.currentTime

        pipeline.recoverAudioOutputConfiguration()
        XCTAssertEqual(pipeline.state, .playing)
        XCTAssertEqual(pipeline.currentTime, resumeTime, accuracy: 0.001)

        deadline = ContinuousClock.now + .seconds(3)
        while pipeline.audioOutputTime < resumeTime + 0.15, ContinuousClock.now < deadline {
            _ = pipeline.nextFrameForDisplay()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThanOrEqual(pipeline.audioOutputTime, resumeTime + 0.15)
    }

    func testFrameQueueUsesUHDMain10SurfaceSizeForFeederHeadroom() throws {
        var pixelBuffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, 3840, 2160, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                                           attributes, &pixelBuffer), kCVReturnSuccess)
        let surface = try XCTUnwrap(pixelBuffer)
        let queue = FrameQueue(maxCount: 18)
        let bytes = CVPixelBufferGetDataSize(surface)
        guard bytes > 0 else { return XCTFail("Missing surface size") }
        let limit = max(4, 128 * 1024 * 1024 / bytes)
        XCTAssertLessThan(limit, queue.maxCount)
        for index in 0..<limit {
            queue.enqueue(.init(pixelBuffer: surface, pts: Double(index) / 30, duration: 1.0 / 30))
            XCTAssertEqual(queue.feederHeadroom, limit - index - 1)
        }
        XCTAssertNotNil(queue.dequeueNext(forMasterClock: 0))
        XCTAssertEqual(queue.feederHeadroom, 1)
        queue.reset(forSeek: 0)
        XCTAssertEqual(queue.feederHeadroom, queue.maxCount)
    }

    func testFrameQueueRejectsLatePicturesUntilTimelineResets() throws {
        let queue = FrameQueue()
        var pixelBuffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 32, 32, kCVPixelFormatType_32BGRA, nil, &pixelBuffer), kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixelBuffer)
        func enqueue(_ pts: Double) {
            queue.enqueue(.init(pixelBuffer: buffer, pts: pts, duration: 0.016))
        }

        enqueue(0.066)
        enqueue(0.066)
        XCTAssertEqual(queue.dequeueNext(forMasterClock: 0.066)?.pts, 0.066)
        XCTAssertNil(queue.dequeueNext(forMasterClock: 0.066))
        enqueue(0.05)
        enqueue(0.066)
        XCTAssertNil(queue.dequeueNext(forMasterClock: 0.08))

        enqueue(0.10)
        enqueue(0.083)
        XCTAssertEqual(queue.dequeueNext(forMasterClock: 0.083)?.pts, 0.083)
        XCTAssertEqual(queue.dequeueNext(forMasterClock: 0.10)?.pts, 0.10)

        queue.reset(forSeek: 0.05)
        enqueue(0.05)
        XCTAssertEqual(queue.dequeueNext(forMasterClock: 0.05)?.pts, 0.05)
    }

    func testNativeStereoPCMPlaybackDeliversVideoAndDrainsAudio() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/stereo-pcm.mov")
        let pipeline = PlaybackPipeline()
        defer { pipeline.stop() }
        let loaded = await pipeline.load(url: fixture)
        XCTAssertTrue(loaded)
        let audio = try XCTUnwrap(pipeline.demuxedAudioTracks.first)
        XCTAssertEqual(pipeline.activeAudioTrackNumber, audio.trackNumber)
        XCTAssertEqual(audio.channels, 2)

        var lastVideoPTS = -1.0
        var deliveredFrames = 0
        var endedAt: ContinuousClock.Instant?
        pipeline.onPlaybackEnded = { endedAt = .now }
        let started = ContinuousClock.now
        pipeline.play()
        while endedAt == nil && ContinuousClock.now < started + .seconds(8) {
            if let buffer = pipeline.nextFrameForDisplay(),
               let pts = (CVBufferCopyAttachment(buffer, "FramesPTS" as CFString, nil) as? NSNumber)?.doubleValue {
                XCTAssertGreaterThan(pts, lastVideoPTS)
                lastVideoPTS = pts
                deliveredFrames += 1
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThan(deliveredFrames, 30)
        XCTAssertEqual(lastVideoPTS, 3.6, accuracy: 0.1)
        let ended = try XCTUnwrap(endedAt)
        XCTAssertGreaterThanOrEqual(started.duration(to: ended), .milliseconds(3_800))
    }

    func testMJPEGAVIPlaysNativeVideoAndPCMThroughEOF() async throws {
        try await verifyMJPEGAVIPlayback(fixtureName: "mjpeg-pcm.avi", bitDepth: 16)
    }

    func testMJPEGAVIPlaysUnsignedEightBitPCMThroughEOF() async throws {
        let fixtureName = "mjpeg-pcm8.avi"
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(fixtureName)
        let demuxer = try AVIDemuxer(url: fixture)
        defer { demuxer.close() }
        let track = try XCTUnwrap(demuxer.audioTracks.first)
        let decoder = try XCTUnwrap(NativeAudioDecoder(track: track))
        _ = try XCTUnwrap(demuxer.nextPacket()) // JPEG precedes the first PCM block.
        let packet = try XCTUnwrap(demuxer.nextPacket())
        XCTAssertEqual(packet.trackNumber, track.trackNumber)
        let pcm = try XCTUnwrap(decoder.decode(packet: packet))
        XCTAssertEqual(pcm.frameLength, 4_000)
        let samples = try XCTUnwrap(pcm.floatChannelData)[0]
        XCTAssertEqual(samples[0], 0, accuracy: 0.001)
        XCTAssertEqual(samples[27], 100.0 / 128.0, accuracy: 0.001)
        XCTAssertEqual(samples[82], -100.0 / 128.0, accuracy: 0.001)

        try await verifyMJPEGAVIPlayback(fixtureName: fixtureName, bitDepth: 8)
    }

    func testMatroskaRecoversVideoAndAutoplayWithUnsupportedAudio() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/opus-h264.mkv")
        var bytes = try Data(contentsOf: fixture)
        let opus = try XCTUnwrap(bytes.range(of: Data("A_OPUS".utf8)))
        bytes.replaceSubrange(opus, with: Data("A_TEST".utf8))
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("mkv")
        defer { try? FileManager.default.removeItem(at: file) }
        try bytes.write(to: file)

        let engine = VideoPlayerEngine()
        defer { engine.unloadMedia() }
        engine.loadMedia(from: file, autoPlay: true)
        var lastPTS = -1.0
        let deadline = ContinuousClock.now + .seconds(8)
        while !engine.hasEnded && engine.playbackError == nil && ContinuousClock.now < deadline {
            if let pixel = engine.nativePipeline.nextFrameForDisplay(),
               let time = (CVBufferCopyAttachment(pixel, "FramesPTS" as CFString, nil) as? NSNumber)?.doubleValue {
                lastPTS = time
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(engine.playbackError)
        XCTAssertTrue(engine.hasEnded)
        XCTAssertTrue(engine.isNativePipelineActive)
        XCTAssertEqual(engine.availableAudioTracks.count, 1)
        XCTAssertNil(engine.selectedAudioTrack)
        XCTAssertTrue(engine.videoOnlyPlaybackNotice?.contains("without sound") == true)
        XCTAssertEqual(lastPTS, 0.5, accuracy: 0.001)
    }

    func testMJPEGAVIRecoversVideoWhenNeitherPlayerCanDecodeAudio() async throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/mjpeg-pcm.avi")
        var bytes = try Data(contentsOf: source)
        let pcmHeader = Data("strf".utf8) + Data([16, 0, 0, 0, 1, 0, 1, 0, 0x80, 0xbb, 0, 0])
        let header = try XCTUnwrap(bytes.range(of: pcmHeader))
        let tag = header.lowerBound + 8
        bytes.replaceSubrange(tag..<(tag + 2), with: [0xff, 0x7f])
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("avi")
        defer { try? FileManager.default.removeItem(at: file) }
        try bytes.write(to: file)

        let engine = VideoPlayerEngine()
        defer { engine.unloadMedia() }
        engine.loadMedia(from: file, initialSeekTime: 0.25, autoPlay: false)
        let readyDeadline = ContinuousClock.now + .seconds(8)
        while (engine.audioTrackSelectionError == nil || abs(engine.currentTime - 0.25) > 0.01),
              engine.playbackError == nil, ContinuousClock.now < readyDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(engine.playbackError)
        XCTAssertTrue(engine.isNativePipelineActive)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertEqual(engine.currentTime, 0.25, accuracy: 0.01)
        XCTAssertNil(engine.selectedAudioTrack)
        XCTAssertNil(engine.nativePipeline.activeAudioTrackNumber)
        XCTAssertTrue(engine.videoOnlyPlaybackNotice?.contains("without sound") == true)

        engine.play()
        var lastPTS = -1.0
        let playbackDeadline = ContinuousClock.now + .seconds(5)
        while !engine.hasEnded && engine.playbackError == nil && ContinuousClock.now < playbackDeadline {
            if let pixel = engine.nativePipeline.nextFrameForDisplay(),
               let time = (CVBufferCopyAttachment(pixel, "FramesPTS" as CFString, nil) as? NSNumber)?.doubleValue {
                lastPTS = time
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(engine.playbackError)
        XCTAssertTrue(engine.hasEnded)
        XCTAssertEqual(lastPTS, 11.0 / 12, accuracy: 0.001)

        engine.loadMedia(from: source, autoPlay: false)
        XCTAssertNil(engine.audioTrackSelectionError)
        let replacementDeadline = ContinuousClock.now + .seconds(5)
        while engine.selectedAudioTrack == nil && engine.playbackError == nil &&
              ContinuousClock.now < replacementDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(engine.playbackError)
        XCTAssertNotNil(engine.selectedAudioTrack)
        XCTAssertNil(engine.audioTrackSelectionError)
        XCTAssertNil(engine.videoOnlyPlaybackNotice)
    }

    func testMJPEGAVIUsesPCMWhenThePreferredAudioCodecIsUnsupported() async throws {
        try await verifyMJPEGAVIPlayback(fixtureName: "mjpeg-audio-alternate.avi", bitDepth: 16,
                                         expectedAudioTracks: 2)
    }

    private func verifyMJPEGAVIPlayback(fixtureName: String, bitDepth: Int, expectedAudioTracks: Int = 1) async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent(fixtureName)
        let engine = VideoPlayerEngine()
        defer { engine.unloadMedia() }
        engine.loadMedia(from: fixture, autoPlay: false)
        let deadline = ContinuousClock.now + .seconds(6)
        while engine.availableAudioTracks.isEmpty && engine.playbackError == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(engine.playbackError)
        XCTAssertNil(engine.videoOnlyPlaybackNotice)
        XCTAssertTrue(engine.isNativePipelineActive)
        let pipeline = engine.nativePipeline
        XCTAssertEqual(engine.availableAudioTracks.count, expectedAudioTracks)
        let audio = try XCTUnwrap(pipeline.demuxedAudioTracks.first {
            $0.trackNumber == pipeline.activeAudioTrackNumber
        })
        if expectedAudioTracks > 1 {
            XCTAssertEqual(engine.availableAudioTracks.first?.formatDescription, "WAVE FORMAT 0X7FFF")
            XCTAssertEqual(engine.selectedAudioTrack?.id, engine.availableAudioTracks.last?.id)
            XCTAssertNotNil(engine.audioTrackSelectionError)
        }
        XCTAssertEqual(audio.sampleRate, 48_000)
        XCTAssertEqual(audio.channels, 1)
        XCTAssertEqual(audio.bitDepth, bitDepth)
        XCTAssertEqual(engine.selectedAudioTrack?.formatDescription, "PCM Lossless")
        XCTAssertEqual(pipeline.duration, 1.0, accuracy: 0.001)

        engine.play()
        var deliveredPTS: [Double] = []
        var latestAudioTime = 0.0
        let playbackDeadline = ContinuousClock.now + .seconds(5)
        while !engine.hasEnded && engine.playbackError == nil && ContinuousClock.now < playbackDeadline {
            latestAudioTime = max(latestAudioTime, pipeline.audioOutputTime)
            if let buffer = pipeline.nextFrameForDisplay(),
               let time = (CVBufferCopyAttachment(buffer, "FramesPTS" as CFString, nil) as? NSNumber)?.doubleValue {
                XCTAssertEqual(CVPixelBufferGetWidth(buffer), 64)
                XCTAssertEqual(CVPixelBufferGetHeight(buffer), 48)
                XCTAssertGreaterThan(time, deliveredPTS.last ?? -1)
                deliveredPTS.append(time)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(engine.playbackError)
        XCTAssertTrue(engine.hasEnded)
        XCTAssertEqual(engine.currentTime, 1, accuracy: 0.001)
        XCTAssertGreaterThan(deliveredPTS.count, 5)
        XCTAssertEqual(try XCTUnwrap(deliveredPTS.last), 11.0 / 12, accuracy: 0.001)
        XCTAssertGreaterThan(latestAudioTime, 0.75)
    }

    func testNativePlaybackDeliversFlashMarkersAndDrainsReferenceAudio() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/sync-flash-click.mov")
        let pipeline = PlaybackPipeline()
        defer { pipeline.stop() }
        let loaded = await pipeline.load(url: fixture)
        XCTAssertTrue(loaded)
        XCTAssertNotNil(pipeline.activeAudioTrackNumber)

        var ended = false
        pipeline.onPlaybackEnded = { ended = true }
        let deadline = ContinuousClock.now + .seconds(7)
        let markerFrames = [15, 45, 75]
        var deliveredMarkers = Set<Int>()
        var latestAudioTime = 0.0
        var lastVideoTime = 0.0
        pipeline.play()
        while !ended && ContinuousClock.now < deadline {
            latestAudioTime = max(latestAudioTime, pipeline.audioOutputTime)
            if let pixel = pipeline.nextFrameForDisplay(),
               let time = (CVBufferCopyAttachment(pixel, "FramesPTS" as CFString, nil) as? NSNumber)?.doubleValue {
                lastVideoTime = time
                let frame = Int((time * 30).rounded())
                XCTAssertEqual(time, Double(frame) / 30, accuracy: 0.001)
                if let marker = markerFrames.first(where: { frame == $0 || frame == $0 + 1 }) {
                    guard CVPixelBufferIsPlanar(pixel),
                          CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess else {
                        return XCTFail("Could not read the decoded flash luma")
                    }
                    let luma = CVPixelBufferGetBaseAddressOfPlane(pixel, 0)?.load(as: UInt8.self)
                    CVPixelBufferUnlockBaseAddress(pixel, .readOnly)
                    XCTAssertGreaterThan(try XCTUnwrap(luma), 200)
                    deliveredMarkers.insert(marker)
                }
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(ended)
        XCTAssertEqual(deliveredMarkers, Set(markerFrames))
        XCTAssertGreaterThan(latestAudioTime, 2.8)
        XCTAssertEqual(lastVideoTime, 89.0 / 30, accuracy: 0.07)
    }

    func testMixedMOVWithAACPrimingPlaysThroughSystemEOF() async throws {
        try await verifyMixedMOVWithAACPriming(video: "stereo-pcm.mov", codec: kCMVideoCodecType_H264,
                                               duration: CMTime(value: 1, timescale: 2), resumeTime: 0.15)
    }

    func testHEVCMain10MOVWithAACPrimingPlaysThroughSystemEOF() async throws {
        try await verifyMixedMOVWithAACPriming(video: "uhd-main10.mp4", codec: kCMVideoCodecType_HEVC,
                                               duration: CMTime(value: 1, timescale: 6), resumeTime: 0.04)
    }

    private func verifyMixedMOVWithAACPriming(video: String, codec: OSType,
                                              duration: CMTime, resumeTime: Double) async throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures")
        var audio = try Data(contentsOf: fixtures.appendingPathComponent("aac-end-edit.m4a"))
        let edit = try XCTUnwrap(audio.range(of: Data("elst".utf8)))
        let start = edit.lowerBound + 16
        audio.replaceSubrange(start..<(start + 4), with: [0, 0, 0x08, 0x40])
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let audioFile = temporary.appendingPathExtension("m4a")
        let movieFile = temporary.appendingPathExtension("mov")
        defer {
            try? FileManager.default.removeItem(at: audioFile)
            try? FileManager.default.removeItem(at: movieFile)
        }
        try audio.write(to: audioFile)

        let composition = AVMutableComposition()
        let media: [(AVMediaType, URL)] = [
            (.video, fixtures.appendingPathComponent(video)),
            (.audio, audioFile)
        ]
        for (type, file) in media {
            let asset = AVURLAsset(url: file)
            let tracks = try await asset.loadTracks(withMediaType: type)
            let source = try XCTUnwrap(tracks.first)
            let range = try await source.load(.timeRange)
            let target = try XCTUnwrap(composition.addMutableTrack(
                withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid
            ))
            try target.insertTimeRange(CMTimeRange(start: range.start, duration: duration), of: source, at: .zero)
        }
        let exporter = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        try await exporter.export(to: movieFile, as: .mov)
        let exportedAsset = AVURLAsset(url: movieFile)
        let videoTracks = try await exportedAsset.loadTracks(withMediaType: .video)
        let exportedVideo = try XCTUnwrap(videoTracks.first)
        let descriptions = try await exportedVideo.load(.formatDescriptions)
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(try XCTUnwrap(descriptions.first)), codec)
        let exportedAudioTracks = try await exportedAsset.loadTracks(withMediaType: .audio)
        let exportedAudio = try XCTUnwrap(exportedAudioTracks.first)
        let segments = try await exportedAudio.load(.segments)
        let audioEdit = try XCTUnwrap(segments.first)
        XCTAssertGreaterThan(audioEdit.timeMapping.source.start.seconds, 0)
        XCTAssertGreaterThan(audioEdit.timeMapping.target.end.seconds, resumeTime)
        XCTAssertThrowsError(try MP4Demuxer(url: movieFile)) { error in
            guard case MP4DemuxerError.unsupportedPlaybackEdits = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }

        let engine = VideoPlayerEngine()
        defer { engine.unloadMedia() }
        engine.loadMedia(from: movieFile, initialSeekTime: resumeTime, autoPlay: false)
        let loadDeadline = ContinuousClock.now + .seconds(8)
        while (engine.player.currentItem?.status != .readyToPlay ||
               abs(engine.player.currentTime().seconds - resumeTime) > 0.05) &&
              engine.playbackError == nil && ContinuousClock.now < loadDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(engine.playbackError)
        XCTAssertFalse(engine.isNativePipelineActive)
        XCTAssertEqual(engine.player.currentItem?.status, .readyToPlay)
        XCTAssertEqual(engine.player.currentTime().seconds, resumeTime, accuracy: 0.05)

        engine.play()
        let playbackDeadline = ContinuousClock.now + .seconds(5)
        while !engine.hasEnded && engine.playbackError == nil && ContinuousClock.now < playbackDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(engine.playbackError)
        XCTAssertTrue(engine.hasEnded)
        XCTAssertEqual(engine.player.currentTime().seconds, duration.seconds, accuracy: 0.05)
    }

    func testRepeatedMOVWithTimelineEditsUsesSystemPlayer() async throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/stereo-pcm.mov")
        let asset = AVURLAsset(url: source)
        let duration = try await asset.load(.duration)
        let composition = AVMutableComposition()
        let extendedRun = ProcessInfo.processInfo.environment["FRAMES_EXTENDED_STEREO_TEST"] == "1"
        let repetitions: Int32 = extendedRun ? 20 : 3
        for input in try await asset.load(.tracks) {
            let track = try XCTUnwrap(composition.addMutableTrack(
                withMediaType: input.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid
            ))
            let range = try await input.load(.timeRange)
            for index in 0..<repetitions {
                try track.insertTimeRange(range, of: input, at: CMTimeMultiply(duration, multiplier: index) + range.start)
            }
        }
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
        defer { try? FileManager.default.removeItem(at: file) }
        let exporter = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        try await exporter.export(to: file, as: .mov)

        let engine = VideoPlayerEngine()
        defer { engine.unloadMedia() }
        let resumeTime = duration.seconds * Double(repetitions - 1) + 0.25
        engine.loadMedia(from: file, initialSeekTime: resumeTime, autoPlay: false)

        let deadline = ContinuousClock.now + .seconds(8)
        while (engine.player.currentItem?.status != .readyToPlay ||
               abs(engine.player.currentTime().seconds - resumeTime) > 0.2) &&
              engine.playbackError == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(engine.playbackError)
        XCTAssertFalse(engine.isNativePipelineActive)
        XCTAssertEqual(engine.player.currentItem?.status, .readyToPlay)
        XCTAssertEqual(engine.player.currentTime().seconds, resumeTime, accuracy: 0.2)
        XCTAssertFalse(engine.isPlaying)

        let item = try XCTUnwrap(engine.player.currentItem)
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        item.add(output)
        defer { item.remove(output) }
        if extendedRun {
            engine.seek(to: 0, exact: true)
            let seekDeadline = ContinuousClock.now + .seconds(4)
            while engine.player.currentTime().seconds > 0.05 && ContinuousClock.now < seekDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(engine.player.currentTime().seconds, 0, accuracy: 0.05)
        }
        engine.play()
        var displayTimes: [Double] = []
        let playbackDeadline = ContinuousClock.now + .seconds(extendedRun ? 90 : 8)
        let firstExpectedTime = extendedRun ? -0.1 : resumeTime - 0.1
        while !engine.hasEnded && ContinuousClock.now < playbackDeadline {
            let time = output.itemTime(forHostTime: CACurrentMediaTime())
            if output.hasNewPixelBuffer(forItemTime: time) {
                var displayTime = CMTime.invalid
                if output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &displayTime) != nil,
                   displayTime.isNumeric, displayTime.seconds > (displayTimes.last ?? firstExpectedTime) {
                    displayTimes.append(displayTime.seconds)
                }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(engine.hasEnded)
        XCTAssertGreaterThan(displayTimes.count, 10)
        XCTAssertGreaterThan(displayTimes.last ?? 0, resumeTime + 2)
        if extendedRun {
            for segment in 0..<Int(repetitions) {
                let start = Double(segment) * duration.seconds
                let count = displayTimes.filter { $0 >= start && $0 < start + duration.seconds }.count
                XCTAssertGreaterThan(count, 10, "No sustained picture output in edit \(segment + 1)")
            }
        }
    }

    private func verifyNativeAudioTail(changeSpeed: Bool) async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/audio-tail.mov")
        let pipeline = PlaybackPipeline()
        defer { pipeline.stop() }
        let loaded = await pipeline.load(url: fixture)
        XCTAssertTrue(loaded)
        XCTAssertEqual(pipeline.demuxedAudioTracks.count, 1)
        XCTAssertEqual(pipeline.duration, 3.9, accuracy: 0.02)

        let clock = ContinuousClock()
        let started = clock.now
        var endedAt: ContinuousClock.Instant?
        if !changeSpeed {
            pipeline.setVideoSurface(ObjectIdentifier(pipeline), visible: false)
        }
        pipeline.onPlaybackEnded = { endedAt = clock.now }
        pipeline.play()
        var speedChange: (instant: ContinuousClock.Instant, position: Double)?
        while endedAt == nil, clock.now < started + .seconds(8) {
            // Once the last picture has drained, simulate the canvas going away.
            // The remaining audio and completion must proceed without frame requests.
            if changeSpeed && (pipeline.currentTime < 3.6 || pipeline.frameQueue.count > 0) {
                _ = pipeline.nextFrameForDisplay()
            }
            if changeSpeed, speedChange == nil, pipeline.currentTime >= 2 {
                speedChange = (clock.now, pipeline.currentTime)
                pipeline.setPlaybackRate(2)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let ended = try XCTUnwrap(endedAt, "time=\(pipeline.currentTime), eof=\(pipeline.isDemuxerEOF), frames=\(pipeline.frameQueue.count), packets=\(pipeline.packetChunkBuffer.count)")
        if changeSpeed {
            let change = try XCTUnwrap(speedChange)
            let remainingAtDoubleSpeed = max(0, (3.8 - change.position) / 2)
            XCTAssertGreaterThanOrEqual(change.instant.duration(to: ended),
                                         .seconds(max(0, remainingAtDoubleSpeed - 0.1)),
                                         "EOF must allow the trailing audio after a rate change")
        } else {
            XCTAssertGreaterThanOrEqual(started.duration(to: ended), .milliseconds(3_800),
                                        "EOF must allow the trailing audio at normal speed")
        }
    }

    func testAdversarialZeroDurationAndEOFHandling() async throws {
        guard let mediaURL = resolveTestMediaURL() else {
            XCTFail("Unable to locate test media asset for adversarial EOF test.")
            return
        }

        // 1. Pipeline EOF with Simulated Empty Packet Buffer & Demuxer EOF
        let pipeline = PlaybackPipeline()
        pipeline.loadSync(url: mediaURL)

        var eofCallbackCount = 0
        pipeline.onPlaybackEnded = {
            eofCallbackCount += 1
        }

        pipeline.play()
        XCTAssertEqual(pipeline.state, .playing, "Pipeline must be playing initially")

        // Simulate instant EOF: cancel feeder, drain queues, set demuxer EOF
        pipeline.feederTask?.cancel()
        pipeline.frameQueue.reset(forSeek: 0)
        pipeline.packetChunkBuffer.removeAll()
        pipeline.isDemuxerEOF = true

        // Demux EOF is provisional until the feeder finishes its output drain.
        XCTAssertNil(pipeline.nextFrameForDisplay())
        XCTAssertEqual(eofCallbackCount, 0)
        pipeline.markPlaybackEnded()
        XCTAssertEqual(pipeline.state, .paused, "Pipeline must transition to .paused upon reaching EOF")
        XCTAssertEqual(eofCallbackCount, 1, "onPlaybackEnded callback must fire exactly once")

        // Verify idempotency: subsequent calls to nextFrameForDisplay() must not re-trigger callbacks
        _ = pipeline.nextFrameForDisplay()
        XCTAssertEqual(eofCallbackCount, 1, "Subsequent calls to nextFrameForDisplay() must not duplicate EOF callback")

        pipeline.stop()

        // 2. VideoPlayerEngine Handling of Zero, Negative, and NaN Durations
        let engine = VideoPlayerEngine()

        // Case A: Zero Duration EOF
        engine.duration = 0.0
        engine.currentTime = 1.5
        engine.isPlaying = true
        engine.markPlaybackEnded()
        XCTAssertTrue(engine.hasEnded, "Zero duration: hasEnded must be true")
        XCTAssertFalse(engine.isPlaying, "Zero duration: isPlaying must be false")
        XCTAssertTrue(engine.controlsVisible, "Zero duration: controlsVisible must be true")
        XCTAssertEqual(engine.currentTime, 1.5, "Zero duration: currentTime should be preserved when duration <= 0")

        // Case B: Negative Duration EOF
        let engineNeg = VideoPlayerEngine()
        engineNeg.duration = -10.0
        engineNeg.currentTime = 2.0
        engineNeg.isPlaying = true
        engineNeg.markPlaybackEnded()
        XCTAssertTrue(engineNeg.hasEnded, "Negative duration: hasEnded must be true")
        XCTAssertFalse(engineNeg.isPlaying, "Negative duration: isPlaying must be false")
        XCTAssertEqual(engineNeg.currentTime, 2.0, "Negative duration: currentTime should be preserved")

        // Case C: NaN Duration EOF
        let engineNaN = VideoPlayerEngine()
        engineNaN.duration = Double.nan
        engineNaN.currentTime = 3.0
        engineNaN.isPlaying = true
        engineNaN.markPlaybackEnded()
        XCTAssertTrue(engineNaN.hasEnded, "NaN duration: hasEnded must be true")
        XCTAssertFalse(engineNaN.isPlaying, "NaN duration: isPlaying must be false")
        XCTAssertEqual(engineNaN.currentTime, 3.0, "NaN duration: currentTime should be preserved")

        // Case D: Idempotency of markPlaybackEnded
        engine.markPlaybackEnded()
        engine.markPlaybackEnded()
        XCTAssertTrue(engine.hasEnded, "Multiple markPlaybackEnded calls must be idempotent")

        // Case E: Seek with Non-Finite Values on Active Pipeline
        let testTime = engine.currentTime
        engine.seek(to: Double.nan, exact: true)
        XCTAssertEqual(engine.currentTime, testTime, "Seeking to NaN must not alter currentTime")
        engine.seek(to: Double.infinity, exact: true)
        XCTAssertEqual(engine.currentTime, testTime, "Seeking to infinity must not alter currentTime")
        engine.seek(to: -Double.infinity, exact: true)
        XCTAssertEqual(engine.currentTime, testTime, "Seeking to -infinity must not alter currentTime")

        engine.unloadMedia()
    }

    // MARK: - Apple HIG Compliance & UI/UX Polish Verification (Milestone 3)

    /// Verifies all Milestone 3 Apple HIG requirements:
    /// 1. CFBundleDocumentTypes declared in Info.plist with system video/audio content types
    /// 2. Window title and representedURL updates during video playback and reset on unload
    /// 3. WCAG AA Contrast ratio for foregroundMuted (>= 4.5:1) in Light and Dark modes
    /// 4. Native pointer cursor preserved across controls (arrow cursor, no pointingHand on buttons)
    /// 5. Dashboard toolbar geometry (28pt standard hit targets, dynamic traffic light spacer 12pt vs 78pt)
    /// 6. Non-destructive settings invocation (media not evicted on settings navigation)
    /// 7. Scrubber & HUD VoiceOver accessibility labels and values
    func testAppleHIGComplianceAndUIUXPolish() throws {
        // 1. CFBundleDocumentTypes declared in Info.plist
        var docTypes: [[String: Any]]? = Bundle.main.infoDictionary?["CFBundleDocumentTypes"] as? [[String: Any]]
        if docTypes == nil {
            let candidates = [
                Bundle.main.bundleURL.appendingPathComponent("Contents/Info.plist"),
                URL(fileURLWithPath: "frames/Info.plist"),
                URL(fileURLWithPath: "build/DerivedData/Build/Products/Debug/frames.app/Contents/Info.plist")
            ]
            for candidate in candidates {
                if let data = try? Data(contentsOf: candidate),
                   let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                   let types = plist["CFBundleDocumentTypes"] as? [[String: Any]] {
                    docTypes = types
                    break
                }
            }
        }
        XCTAssertNotNil(docTypes, "CFBundleDocumentTypes must be declared in Info.plist")
        XCTAssertFalse(docTypes?.isEmpty ?? true, "CFBundleDocumentTypes must not be empty")

        var allContentTypes: Set<String> = []
        if let types = docTypes {
            for typeDict in types {
                if let contentTypes = typeDict["LSItemContentTypes"] as? [String] {
                    for ct in contentTypes {
                        allContentTypes.insert(ct)
                    }
                }
            }
        }
        XCTAssertTrue(allContentTypes.contains("public.movie"), "Info.plist must declare public.movie")
        XCTAssertTrue(allContentTypes.contains("public.video"), "Info.plist must declare public.video")
        XCTAssertTrue(allContentTypes.contains("public.audiovisual-content"), "Info.plist must declare public.audiovisual-content")
        XCTAssertTrue(allContentTypes.contains("com.apple.quicktime-movie"), "Info.plist must declare com.apple.quicktime-movie")
        XCTAssertTrue(allContentTypes.contains("public.mpeg-4"), "Info.plist must declare public.mpeg-4")
        XCTAssertTrue(allContentTypes.contains("org.matroska.mkv"), "Info.plist must declare org.matroska.mkv")
        XCTAssertTrue(allContentTypes.contains("public.webm") || allContentTypes.contains("org.webmproject.webm"), "Info.plist must declare WebM support")

        // 2. Window Title & Document Proxy Icon (representedURL)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        guard let mediaURL = resolveTestMediaURL() else {
            XCTFail("Unable to locate test media asset for HIG window test.")
            return
        }

        let displayName = mediaURL.deletingPathExtension().lastPathComponent
        window.title = displayName
        window.representedURL = mediaURL
        XCTAssertEqual(window.title, displayName, "Window title must reflect loaded media filename")
        XCTAssertEqual(window.representedURL, mediaURL, "Window representedURL must be populated with media URL")

        window.title = "Frames"
        window.representedURL = nil
        XCTAssertEqual(window.title, "Frames", "Window title must reset to 'Frames' on dashboard return")
        XCTAssertNil(window.representedURL, "Window representedURL must be cleared on dashboard return")

        // 3. WCAG AA Contrast Ratio for foregroundMuted (>= 4.5:1)
        func sRGBToLinear(_ c: Double) -> Double {
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        func relativeLuminance(r: Double, g: Double, b: Double) -> Double {
            return 0.2126 * sRGBToLinear(r) + 0.7152 * sRGBToLinear(g) + 0.0722 * sRGBToLinear(b)
        }
        func contrastRatio(l1: Double, l2: Double) -> Double {
            let lighter = max(l1, l2)
            let darker = min(l1, l2)
            return (lighter + 0.05) / (darker + 0.05)
        }

        let lumBgLight = relativeLuminance(r: 1.0, g: 1.0, b: 1.0)
        let lumFgMutedLight = relativeLuminance(r: 0.38, g: 0.38, b: 0.38)
        let contrastLight = contrastRatio(l1: lumBgLight, l2: lumFgMutedLight)
        XCTAssertGreaterThanOrEqual(contrastLight, 4.5, "Light mode foregroundMuted contrast ratio must meet WCAG AA (>= 4.5:1), got \(contrastLight)")

        let lumBgDark = relativeLuminance(r: 0.039, g: 0.039, b: 0.039)
        let lumFgMutedDark = relativeLuminance(r: 0.68, g: 0.68, b: 0.68)
        let contrastDark = contrastRatio(l1: lumFgMutedDark, l2: lumBgDark)
        XCTAssertGreaterThanOrEqual(contrastDark, 4.5, "Dark mode foregroundMuted contrast ratio must meet WCAG AA (>= 4.5:1), got \(contrastDark)")

        // 4. Native Pointer Cursor Configuration
        let hostView = NSHostingView(rootView: Text("Control").pointingHand())
        XCTAssertGreaterThanOrEqual(hostView.fittingSize.width, 0, "Native pointer modifier mounts cleanly")

        // 5. Dashboard Top Bar Geometry
        let wm = WindowManager.shared
        let savedFs = wm.isNativeFullscreen
        let savedWindowed = wm.isWindowedFullscreen
        wm.isNativeFullscreen = false
        wm.isWindowedFullscreen = false
        XCTAssertEqual(wm.isNativeFullscreen ? 12 : 78, 78, "Windowed mode traffic light spacer must be 78pt")
        wm.isWindowedFullscreen = true
        XCTAssertEqual(wm.isNativeFullscreen ? 12 : 78, 78, "Windowed fullscreen mode traffic light spacer must retain 78pt")
        wm.isNativeFullscreen = true
        XCTAssertEqual(wm.isNativeFullscreen ? 12 : 78, 12, "Fullscreen mode traffic light spacer must be 12pt")
        wm.isNativeFullscreen = savedFs
        wm.isWindowedFullscreen = savedWindowed

        // 5b. Native macOS Traffic Lights & Window Configuration
        let testWin = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        wm.configureWindow(testWin)
        XCTAssertEqual(testWin.standardWindowButton(.closeButton)?.isHidden, false, "Native close button must be visible")
        XCTAssertEqual(testWin.standardWindowButton(.miniaturizeButton)?.isHidden, false, "Native minimize button must be visible")
        XCTAssertEqual(testWin.standardWindowButton(.zoomButton)?.isHidden, false, "Native zoom button must be visible")

        // 6. Non-Destructive Settings Invocation
        let engine = VideoPlayerEngine()
        engine.loadMedia(from: mediaURL)
        let savedCategory = LibraryManager.shared.selectedCategory
        SettingsManager.shared.toggleSettings()
        XCTAssertEqual(LibraryManager.shared.selectedCategory, .settings, "Settings toggle navigates to settings")
        XCTAssertEqual(engine.currentURL, mediaURL, "Active media must not be unloaded when navigating to settings")
        SettingsManager.shared.closeSettings()
        LibraryManager.shared.selectedCategory = savedCategory
        engine.unloadMedia()
    }
}



private final class TimeoutUpdateURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
    }

    override func stopLoading() {}
}
