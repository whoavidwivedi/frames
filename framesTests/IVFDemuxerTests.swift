import AVFoundation
import VideoToolbox
import os
import XCTest
@testable import frames

final class IVFDemuxerTests: XCTestCase {
    func testVideoToolboxReceivesOnlyExplicitDecodeTimestamps() {
        let packet = DemuxedPacket(trackNumber: 1, pts: 0.1, dts: -0.02, isKeyframe: true,
                                   data: Data(), hasExplicitDecodeTimestamp: true)
        XCTAssertEqual(VideoToolboxDecoder.decodeTimestamp(for: packet).seconds, -0.02, accuracy: 0.000_001)
        let inferred = DemuxedPacket(trackNumber: 1, pts: 0.1, dts: 0.1, isKeyframe: true, data: Data())
        XCTAssertFalse(VideoToolboxDecoder.decodeTimestamp(for: inferred).isValid)
    }

    func testUnbrandedMOVPreservesSignedCompositionOffsets() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/sync-flash-click.mov")
        var bytes = try Data(contentsOf: fixture)
        XCTAssertEqual(bytes[4..<8], Data("ftyp".utf8))
        // Keep every media offset fixed while removing the brand information.
        bytes.replaceSubrange(4..<8, with: Data("free".utf8))
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
        defer { try? FileManager.default.removeItem(at: file) }
        try bytes.write(to: file)

        let demuxer = try MP4Demuxer(url: file)
        defer { demuxer.close() }
        let track = try XCTUnwrap(demuxer.videoTracks.first)
        XCTAssertEqual(demuxer.majorBrand, .ftyp)
        var decodeOrder: [Double] = []
        var presentationOrder: [Double] = []
        while let packet = try demuxer.nextVideoPacket(trackNumber: track.trackNumber) {
            decodeOrder.append(packet.dts)
            presentationOrder.append(packet.pts)
        }
        XCTAssertEqual(decodeOrder.count, 90)
        XCTAssertEqual(decodeOrder, decodeOrder.sorted())
        XCTAssertNotEqual(presentationOrder, presentationOrder.sorted())
        for (frame, time) in presentationOrder.sorted().enumerated() {
            XCTAssertEqual(time, Double(frame) / 30, accuracy: 0.000_001)
        }
    }

    func testMOVFrameInspectionReadsOnlyTheSelectedVideoTrack() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/stereo-pcm.mov")
        let demuxer = try MP4Demuxer(url: fixture)
        defer { demuxer.close() }
        let video = try XCTUnwrap(demuxer.videoTracks.first)
        let audio = try XCTUnwrap(demuxer.audioTracks.first)
        demuxer.seekVideo(trackNumber: video.trackNumber, to: 2)
        let first = try XCTUnwrap(demuxer.nextVideoPacket(trackNumber: video.trackNumber))
        let second = try XCTUnwrap(demuxer.nextVideoPacket(trackNumber: video.trackNumber))
        XCTAssertTrue(first.isKeyframe)
        XCTAssertEqual(second.trackNumber, video.trackNumber)
        XCTAssertGreaterThan(second.dts, first.dts)
        XCTAssertEqual(VideoToolboxDecoder.decodeTimestamp(for: second).seconds, second.dts, accuracy: 0.000_001)
        XCTAssertNil(try demuxer.nextVideoPacket(trackNumber: audio.trackNumber))
        while let packet = try demuxer.nextPacket() {
            if packet.trackNumber == audio.trackNumber {
                XCTAssertEqual(packet.pts, 0, accuracy: 0.01)
                return
            }
        }
        XCTFail("Frame inspection consumed the audio track")
    }

    func testMOVOpenRejectsBoxExtendingPastEndOfFile() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/stereo-pcm.mov")
        var bytes = try Data(contentsOf: fixture)
        let offset = UInt64(bytes.count)
        bytes.append(contentsOf: [0, 0, 0, 32, 0x6d, 0x64, 0x61, 0x74]) // mdat
        XCTAssertThrowsError(try MP4Demuxer(data: bytes)) { error in
            guard case MP4DemuxerError.invalidBoxHeader(let invalidOffset) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(invalidOffset, offset)
        }
    }

    func testMOVRejectsOversizedVideoSampleBeforeReadingPayload() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/stereo-pcm.mov")
        var bytes = try Data(contentsOf: fixture)
        let sampleSizes = try XCTUnwrap(bytes.range(of: Data("stsz".utf8)))
        let firstSample = sampleSizes.lowerBound + 16
        bytes.replaceSubrange(firstSample..<(firstSample + 4), with: [0x04, 0x00, 0x00, 0x01])
        let source = try MP4Demuxer(data: bytes)
        defer { source.close() }
        let video = try XCTUnwrap(source.videoTracks.first)
        XCTAssertThrowsError(try source.nextVideoPacket(trackNumber: video.trackNumber)) { error in
            guard case MP4DemuxerError.readLimitExceeded(let count) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(count, 64 * 1024 * 1024 + 1)
        }
    }

    func testMOVPackedPCMStartTrimPreservesCompactIndex() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/stereo-pcm.mov")
        var bytes = try Data(contentsOf: fixture)
        let videoEdit = try XCTUnwrap(bytes.range(of: Data("elst".utf8)))
        let audioEdit = try XCTUnwrap(bytes.range(of: Data("elst".utf8), in: videoEdit.upperBound..<bytes.endIndex))
        let audioStart = audioEdit.lowerBound + 16
        XCTAssertEqual(Array(bytes[audioStart..<(audioStart + 4)]), [0, 0, 0, 0])
        func firstAudioPacket(from source: MP4Demuxer, track: UInt64) throws -> DemuxedPacket {
            while let packet = try source.nextPacket() {
                if packet.trackNumber == track { return packet }
            }
            throw CocoaError(.fileReadCorruptFile)
        }

        let baseline = try MP4Demuxer(data: bytes)
        defer { baseline.close() }
        let track = try XCTUnwrap(baseline.audioTracks.first)
        let original = try firstAudioPacket(from: baseline, track: track.trackNumber)
        bytes.replaceSubrange(audioStart..<(audioStart + 4), with: [0, 0, 0, 1])
        let trimmed = try MP4Demuxer(data: bytes)
        defer { trimmed.close() }
        let edited = try firstAudioPacket(from: trimmed, track: track.trackNumber)
        XCTAssertEqual(edited.pts, 0)
        XCTAssertEqual(edited.fileOffset, original.fileOffset + 4)
        XCTAssertEqual(edited.data.prefix(16), original.data.dropFirst(4).prefix(16))
        XCTAssertEqual(trimmed.sampleCount(for: track.trackNumber),
                       baseline.sampleCount(for: track.trackNumber) - 1)
        XCTAssertLessThan(trimmed.storedSampleIndexCount(for: track.trackNumber), 50)
    }

    func testMOVPackedPCMEndEditStopsAtTheDeclaredBoundary() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/stereo-pcm.mov")
        var bytes = try Data(contentsOf: fixture)
        let videoEdit = try XCTUnwrap(bytes.range(of: Data("elst".utf8)))
        let audioEdit = try XCTUnwrap(bytes.range(of: Data("elst".utf8), in: videoEdit.upperBound..<bytes.endIndex))
        let duration = audioEdit.lowerBound + 12
        bytes.replaceSubrange(duration..<(duration + 4), with: [0, 0, 0x04, 0xb0])
        let source = try MP4Demuxer(data: bytes)
        defer { source.close() }
        XCTAssertEqual(source.movieTimescale, 600)
        let audio = try XCTUnwrap(source.audioTracks.first)
        XCTAssertEqual(source.sampleCount(for: audio.trackNumber), 96_000)
        var frames = 0
        var audioEnd = 0.0
        while let packet = try source.nextPacket() {
            if packet.trackNumber == audio.trackNumber {
                frames += packet.data.count / 4
                audioEnd = packet.pts + (packet.duration ?? 0)
            }
        }
        XCTAssertEqual(frames, 96_000)
        XCTAssertEqual(audioEnd, 2, accuracy: 0.000_001)
    }

    func testMP4AACEndEditTrimsDecodedPCMAtExactSample() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/aac-end-edit.m4a")
        var bytes = try Data(contentsOf: fixture)
        let edit = try XCTUnwrap(bytes.range(of: Data("elst".utf8)))
        let duration = edit.lowerBound + 12
        for expectedFrames: UInt32 in [24_000, 24_576, 50_175] {
            let encoded = withUnsafeBytes(of: expectedFrames.bigEndian) { Array($0) }
            bytes.replaceSubrange(duration..<(duration + 4), with: encoded)
            let demuxer = try MP4Demuxer(data: bytes)
            defer { demuxer.close() }
            let track = try XCTUnwrap(demuxer.audioTracks.first)
            let decoder = try XCTUnwrap(NativeAudioDecoder(track: track))
            var decodedFrames: UInt32 = 0
            var end = 0.0
            while let packet = try demuxer.nextPacket() {
                let pcm = try XCTUnwrap(decoder.decode(packet: packet))
                let time = try XCTUnwrap(decoder.presentationTime(for: packet, trimming: pcm))
                decodedFrames += pcm.frameLength
                end = time + Double(pcm.frameLength) / pcm.format.sampleRate
                XCTAssertEqual(end, packet.pts + (packet.duration ?? 0), accuracy: 0.000_001)
            }
            XCTAssertEqual(decodedFrames, expectedFrames)
            XCTAssertEqual(end, Double(expectedFrames) / 48_000, accuracy: 0.000_001)

            // Seeking into the last access unit must keep its trim after decoder reset.
            demuxer.seek(to: end - 1.0 / 96_000)
            decoder.reset()
            let lastPacket = try XCTUnwrap(demuxer.nextPacket())
            let lastPCM = try XCTUnwrap(decoder.decode(packet: lastPacket))
            let lastPTS = try XCTUnwrap(decoder.presentationTime(for: lastPacket, trimming: lastPCM))
            XCTAssertEqual(lastPTS + Double(lastPCM.frameLength) / lastPCM.format.sampleRate, end, accuracy: 0.000_001)
            XCTAssertNil(try demuxer.nextPacket())
        }
    }

    func testMP4AACPrimingEditUsesSystemTimeline() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/aac-end-edit.m4a")
        var bytes = try Data(contentsOf: fixture)
        let edit = try XCTUnwrap(bytes.range(of: Data("elst".utf8)))
        let start = edit.lowerBound + 16
        // Core Audio AAC priming uses 2,112 source frames, crossing two access units.
        bytes.replaceSubrange(start..<(start + 4), with: [0, 0, 0x08, 0x40])
        XCTAssertThrowsError(try MP4Demuxer(data: bytes)) { error in
            guard case MP4DemuxerError.unsupportedPlaybackEdits = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }

        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("m4a")
        defer { try? FileManager.default.removeItem(at: file) }
        try bytes.write(to: file)
        let asset = AVURLAsset(url: file)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        let segments = try await track.load(.segments)
        let segment = try XCTUnwrap(segments.first)
        XCTAssertEqual(segment.timeMapping.source.start.seconds, 2_112.0 / 48_000, accuracy: 0.000_001)
        XCTAssertEqual(segment.timeMapping.target.start.seconds, 0, accuracy: 0.000_001)
        XCTAssertEqual(segment.timeMapping.target.duration.seconds, 0.5, accuracy: 0.000_001)

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading(), String(describing: reader.error))
        var frames = 0
        var lastEnd = CMTime.zero
        while let buffer = output.copyNextSampleBuffer() {
            let timestamp = CMSampleBufferGetPresentationTimeStamp(buffer)
            XCTAssertEqual(timestamp.seconds, lastEnd.seconds, accuracy: 0.000_001)
            frames += CMSampleBufferGetNumSamples(buffer)
            lastEnd = timestamp + CMSampleBufferGetDuration(buffer)
        }
        XCTAssertEqual(reader.status, .completed, String(describing: reader.error))
        XCTAssertEqual(frames, 24_000)
        XCTAssertEqual(lastEnd.seconds, 0.5, accuracy: 0.000_001)
    }

    func testAVIReadRecoversAtSamePacketAfterTruncation() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/mjpeg-pcm.avi")
        let bytes = try Data(contentsOf: fixture)
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("avi")
        defer { try? FileManager.default.removeItem(at: file) }
        try bytes.write(to: file)
        let demuxer = try AVIDemuxer(url: file)
        defer { demuxer.close() }
        let reference = try AVIDemuxer(url: fixture)
        defer { reference.close() }
        _ = try XCTUnwrap(demuxer.nextPacket())
        _ = try XCTUnwrap(reference.nextPacket())
        let expected = try XCTUnwrap(reference.nextPacket())

        let writer = try FileHandle(forWritingTo: file)
        defer { try? writer.close() }
        try writer.truncate(atOffset: expected.fileOffset + 1)
        XCTAssertThrowsError(try demuxer.nextPacket())
        try writer.seek(toOffset: 0)
        try writer.write(contentsOf: bytes)
        let recovered = try XCTUnwrap(demuxer.nextPacket())
        XCTAssertEqual(recovered.trackNumber, expected.trackNumber)
        XCTAssertEqual(recovered.pts, expected.pts)
        XCTAssertEqual(recovered.data, expected.data)
    }

    func testIVFReadRecoversAtSamePacketAfterTruncation() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/vp9.ivf")
        let bytes = try Data(contentsOf: fixture)
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("ivf")
        defer { try? FileManager.default.removeItem(at: file) }
        try bytes.write(to: file)
        let demuxer = try IVFDemuxer(url: file)
        defer { demuxer.close() }
        let expected = try XCTUnwrap(demuxer.nextPacket())
        demuxer.seek(to: 0)
        let writer = try FileHandle(forWritingTo: file)
        defer { try? writer.close() }
        try writer.truncate(atOffset: expected.fileOffset)
        XCTAssertThrowsError(try demuxer.nextPacket())

        try writer.seek(toOffset: 0)
        try writer.write(contentsOf: bytes)
        let recovered = try XCTUnwrap(demuxer.nextPacket())
        XCTAssertEqual(recovered.fileOffset, expected.fileOffset)
        XCTAssertEqual(recovered.pts, expected.pts)
        XCTAssertEqual(recovered.data, expected.data)
    }

    func testMatroskaReadRecoversAtSamePacketAfterTruncation() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/opus-h264.mkv")
        let bytes = try Data(contentsOf: fixture)
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("mkv")
        defer { try? FileManager.default.removeItem(at: file) }
        try bytes.write(to: file)
        let demuxer = try MatroskaDemuxer(url: file)
        defer { demuxer.close() }
        let expected = try XCTUnwrap(demuxer.nextPacket())
        demuxer.seek(to: 0)
        let writer = try FileHandle(forWritingTo: file)
        defer { try? writer.close() }
        try writer.truncate(atOffset: expected.fileOffset)
        XCTAssertThrowsError(try demuxer.nextPacket())

        try writer.seek(toOffset: 0)
        try writer.write(contentsOf: bytes)
        let recovered = try XCTUnwrap(demuxer.nextPacket())
        XCTAssertEqual(recovered.fileOffset, expected.fileOffset)
        XCTAssertEqual(recovered.pts, expected.pts)
        XCTAssertEqual(recovered.data, expected.data)
    }

    func testMOVReadRecoversAtSameSampleAfterTruncation() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/stereo-pcm.mov")
        let bytes = try Data(contentsOf: fixture)
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
        try bytes.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let source = try MP4Demuxer(url: file)
        defer { source.close() }
        let video = try XCTUnwrap(source.videoTracks.first)
        let original = try XCTUnwrap(source.nextVideoPacket(trackNumber: video.trackNumber))
        source.seekVideo(trackNumber: video.trackNumber, to: 0)
        let writer = try FileHandle(forWritingTo: file)
        defer { try? writer.close() }
        try writer.truncate(atOffset: 0)
        XCTAssertThrowsError(try source.nextVideoPacket(trackNumber: video.trackNumber))
        XCTAssertFalse(original.data.isEmpty)
        try writer.seek(toOffset: 0)
        try writer.write(contentsOf: bytes)
        let recovered = try XCTUnwrap(source.nextVideoPacket(trackNumber: video.trackNumber))
        XCTAssertEqual(recovered.pts, original.pts)
        XCTAssertEqual(recovered.data, original.data)
    }

    @MainActor
    func testNativeFrameStepTraversesVariableTimestampsInBothDirections() async throws {
        try await verifyVariableRateFrameSteps()
    }

    @MainActor
    func testNativeFrameStepWithCoreAnimationCompatibleSurfaces() async throws {
        let key = "FRAMES_EXPERIMENT_CA_COMPATIBLE_SURFACES"
        let previousValue = ProcessInfo.processInfo.environment[key]
        setenv(key, "1", 1)
        defer {
            if let previousValue {
                setenv(key, previousValue, 1)
            } else {
                unsetenv(key)
            }
        }
        XCTAssertEqual(ProcessInfo.processInfo.environment[key], "1")
        try await verifyVariableRateFrameSteps()
    }

    @MainActor
    private func verifyVariableRateFrameSteps() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        try await Task.detached(priority: .utility) {
            try await Self.writeVariableRateH264(to: url)
        }.value

        let pipeline = PlaybackPipeline()
        let loaded = await pipeline.load(url: url)
        XCTAssertTrue(loaded, "Failed to load the H.264 frame-step fixture: \(pipeline.state)")
        defer { pipeline.stopDeferringHeavyTeardown() }
        for (forward, tick) in [(true, 30), (true, 90), (false, 30), (false, 0)] {
            pipeline.stepFrame(forward: forward)
            let expected = Double(tick) / 600
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(3)
            while abs(pipeline.currentTime - expected) > 0.001, clock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(pipeline.currentTime, expected, accuracy: 0.001)
            let displayed = try XCTUnwrap(pipeline.renderer?.currentBuffer)
            let pts = try XCTUnwrap(CVBufferCopyAttachment(displayed, "FramesPTS" as CFString, nil) as? NSNumber)
            XCTAssertEqual(pts.doubleValue, expected, accuracy: 0.001)
            XCTAssertEqual(pipeline.state, .paused)
        }
    }

    @MainActor
    func testFrameStepStartsAtPresentedPictureAndContinuesFromStepResult() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        try await Self.writeVariableRateH264(to: url)
        let pipeline = PlaybackPipeline()
        defer { pipeline.stopDeferringHeavyTeardown() }
        let loaded = await pipeline.load(url: url)
        XCTAssertTrue(loaded)

        var pixelBuffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &pixelBuffer), kCVReturnSuccess)
        let presented = try XCTUnwrap(pixelBuffer)
        CVBufferSetAttachment(presented, "FramesPTS" as CFString, NSNumber(value: 0.05), .shouldNotPropagate)
        pipeline.setVideoSurface(ObjectIdentifier(pipeline), visible: true) { presented }

        pipeline.stepFrame(forward: true)
        pipeline.stepFrame(forward: true)
        let deadline = ContinuousClock.now + .seconds(3)
        while abs(pipeline.currentTime - 0.20) > 0.001, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(pipeline.currentTime, 0.20, accuracy: 0.001)
    }

    func testLongGOPDecoderDeliversAllReorderedPictures() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let ticks = (0..<75).map { $0 * 20 }
        try await Self.writeVariableRateH264(to: url, ticks: ticks, allowsReordering: true)
        let source = try MP4Demuxer(url: url)
        defer { source.close() }
        let track = try XCTUnwrap(source.videoTracks.first)
        let decoded = OSAllocatedUnfairLock(initialState: [Int]())
        let decoder = try XCTUnwrap(VideoToolboxDecoder(track: track, onFrame: { frame in
            decoded.withLock { $0.append(Int((frame.pts * 600).rounded())) }
        }))
        var keyframes = 0
        var reordered = false
        while let packet = try source.nextVideoPacket(trackNumber: track.trackNumber) {
            if packet.isKeyframe { keyframes += 1 }
            reordered = reordered || abs(packet.dts - packet.pts) > 0.001
            XCTAssertTrue(decoder.decode(packet: packet))
        }
        decoder.waitForFrames()
        XCTAssertTrue(reordered, "The fixture must exercise separate presentation and decode timelines")
        XCTAssertLessThanOrEqual(keyframes, 3)
        XCTAssertEqual(decoded.withLock { $0.sorted() }, ticks)
    }

    private nonisolated static func writeVariableRateH264(to url: URL, ticks: [Int] = [0, 30, 90, 120, 210, 240],
                                                               allowsReordering: Bool = false) async throws {
        let width = 64
        let height = 64
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAllowFrameReorderingKey: allowsReordering,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoMaxKeyFrameIntervalKey: allowsReordering ? 60 : 2
            ]
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ])
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? CocoaError(.fileWriteUnknown)
        }
        writer.startSession(atSourceTime: .zero)
        let pool = try XCTUnwrap(adaptor.pixelBufferPool)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(3)
        for (index, tick) in ticks.enumerated() {
            while !input.isReadyForMoreMediaData, clock.now < deadline {
                try await Task.sleep(for: .milliseconds(2))
            }
            guard input.isReadyForMoreMediaData else {
                writer.cancelWriting()
                throw CocoaError(.fileWriteUnknown)
            }
            var pixelBuffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer)
            let frame = try XCTUnwrap(pixelBuffer)
            CVPixelBufferLockBaseAddress(frame, [])
            if let bytes = CVPixelBufferGetBaseAddress(frame) {
                memset(bytes, Int32(index * 40 % 256), CVPixelBufferGetDataSize(frame))
            }
            CVPixelBufferUnlockBaseAddress(frame, [])
            guard adaptor.append(frame, withPresentationTime: CMTime(value: Int64(tick), timescale: 600)) else {
                throw writer.error ?? CocoaError(.fileWriteUnknown)
            }
        }
        writer.endSession(atSourceTime: CMTime(value: Int64((ticks.last ?? 0) + 30), timescale: 600))
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? CocoaError(.fileWriteUnknown)
        }
    }

    func testIndexedDecodeOrderAndKeyframeSeek() throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        for codec in ["vp9", "av1"] {
            let source = try IVFDemuxer(url: fixtures.appendingPathComponent(codec + ".ivf"))
            defer { source.close() }
            XCTAssertEqual(source.duration, 1, accuracy: 0.001)
            for i in 0..<6 {
                let packet = try XCTUnwrap(source.nextPacket())
                XCTAssertEqual(packet.pts, Double(i) / 6, accuracy: 0.001)
                XCTAssertEqual(packet.isKeyframe, i % 3 == 0)
            }
            XCTAssertNil(try source.nextPacket())
            source.seek(to: 0.9)
            XCTAssertEqual(try source.nextPacket()?.pts, 0.5)
        }
    }
}

extension IVFDemuxerTests {
    func testUHDMain10DeliversHardwareDecodedTenBitFrames() throws {
        try XCTSkipUnless(VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC),
                          "This Mac does not expose a hardware HEVC decoder.")
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/uhd-main10.mp4")
        let source = try MP4Demuxer(url: fixture)
        defer { source.close() }
        let track = try XCTUnwrap(source.videoTracks.first)
        let frames = OSAllocatedUnfairLock(initialState: [VideoToolboxDecoder.DecodedVideoFrame]())
        let hardwareKey = SettingsManager.hardwareAccelerationKey
        let previousSetting = UserDefaults.standard.object(forKey: hardwareKey)
        UserDefaults.standard.set(true, forKey: hardwareKey)
        defer { UserDefaults.standard.set(previousSetting, forKey: hardwareKey) }
        let decoder = try XCTUnwrap(VideoToolboxDecoder(track: track) { decoded in
            frames.withLock { $0.append(decoded) }
        })
        defer { decoder.invalidate() }
        XCTAssertTrue(decoder.isHardwareAccelerated)
        while let packet = try source.nextVideoPacket(trackNumber: track.trackNumber) {
            XCTAssertTrue(decoder.decode(packet: packet))
        }
        decoder.waitForFrames()

        let delivered = frames.withLock { $0.sorted { $0.pts < $1.pts } }
        XCTAssertEqual(delivered.count, 4)
        for (index, frame) in delivered.enumerated() {
            XCTAssertEqual(frame.pts, Double(index) / 24, accuracy: 0.000_001)
            XCTAssertEqual(CVPixelBufferGetWidth(frame.pixelBuffer), 3840)
            XCTAssertEqual(CVPixelBufferGetHeight(frame.pixelBuffer), 2160)
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(frame.pixelBuffer),
                           kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
            XCTAssertNotNil(CVPixelBufferGetIOSurface(frame.pixelBuffer))
        }
    }

    func testMain10AndSDRRemainDistinct() throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        let source = try MP4Demuxer(url: fixtures.appendingPathComponent("uhd-main10.mp4"))
        defer { source.close() }
        let video = try XCTUnwrap(source.videoTracks.first)
        XCTAssertEqual(video.pixelWidth, 3840)
        XCTAssertEqual(video.pixelHeight, 2160)
        XCTAssertEqual(video.bitsPerChannel, 10)
        // This encoder emitted Main 10 with an unspecified transfer and no colr atom.
        XCTAssertFalse(video.isHDR)
        for transfer: UInt64 in [16, 18] {
            let hdr = DemuxedTrack(trackNumber: 1, type: .video, codecID: "hvc1",
                                   bitsPerChannel: 10, colorPrimaries: 9, transferCharacteristics: transfer)
            XCTAssertTrue(hdr.isHDR)
        }
        let sdr = DemuxedTrack(trackNumber: 1, type: .video, codecID: "hvc1",
                               bitsPerChannel: 10, colorPrimaries: 9, transferCharacteristics: 1)
        XCTAssertFalse(sdr.isHDR)
    }
}

final class StereoPCMTests: XCTestCase {
    func testQuickTimeOffsetBinaryPCMPlacesStereoSamples() throws {
        let track = DemuxedTrack(trackNumber: 1, type: .audio, codecID: "raw ",
                                 sampleRate: 48_000, channels: 2, bitDepth: 8)
        let decoder = try XCTUnwrap(NativeAudioDecoder(track: track))
        let packet = DemuxedPacket(trackNumber: 1, pts: 0, dts: 0, isKeyframe: true,
                                   data: Data([192, 128, 128, 64]))
        let pcm = try XCTUnwrap(decoder.decode(packet: packet))
        XCTAssertEqual(pcm.frameLength, 2)
        let channels = try XCTUnwrap(pcm.floatChannelData)
        XCTAssertEqual(channels[0][0], 0.5, accuracy: 0.01)
        XCTAssertEqual(channels[1][0], 0, accuracy: 0.01)
        XCTAssertEqual(channels[0][1], 0, accuracy: 0.01)
        XCTAssertEqual(channels[1][1], -0.5, accuracy: 0.01)
    }

    func testChannelPlacementAcrossSampleFormats() throws {
        for (codec, width, big, floating) in [
            ("SOWT", 16, false, false), ("TWOS", 16, true, false),
            ("A_PCM/INT/LIT", 24, false, false), ("A_PCM/INT/BIG", 24, true, false),
            ("A_PCM/INT/LIT", 32, false, false), ("FL32", 32, true, true), ("FL64", 64, true, true),
            ("A_PCM/FLOAT/IEEE", 32, false, true), ("A_PCM/FLOAT/IEEE", 64, false, true)
        ] {
            let track = DemuxedTrack(trackNumber: 1, type: .audio, codecID: codec, sampleRate: 48000, channels: 2, bitDepth: width)
            let decoder = try XCTUnwrap(NativeAudioDecoder(track: track))
            let signals = [0.5, 0, 0, -0.5, 0.25, 0.25]
            var bytes = Data()
            for level in signals {
                let bits: UInt64
                if floating { bits = width == 32 ? UInt64(Float(level).bitPattern) : level.bitPattern }
                else { bits = UInt64(bitPattern: Int64(level * pow(2, Double(width-1)))) }
                for i in 0..<width/8 {
                    let index = big ? width/8-1-i : i
                    bytes.append(UInt8(truncatingIfNeeded: bits >> (8*index)))
                }
            }
            let packet = DemuxedPacket(trackNumber: 1, pts: 0, dts: 0, isKeyframe: true, data: bytes)
            let pcm = try XCTUnwrap(decoder.decode(packet: packet))
            for i in signals.indices { XCTAssertEqual(pcm.floatChannelData![i % 2][i / 2], Float(signals[i]), "\(codec) at sample \(i)") }
        }
    }
}


final class LibraryAvailabilityTests: XCTestCase {
    @MainActor
    func testUnavailableLibraryRestoresImportedVideoOnReconnect() throws {
        let suite = "FramesLibraryTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let video = folder.appendingPathComponent("movie.mp4")
        defer { try? FileManager.default.removeItem(at: folder) }
        let savedFolder = FolderItem(path: folder.path, name: "Movies")
        defaults.set(try JSONEncoder().encode([savedFolder]), forKey: "frames_saved_folders_v1")
        defaults.set([video.path], forKey: "frames_saved_individual_videos_v1")
        defaults.set([video.path], forKey: "frames_saved_favorites_v1")
        defaults.set([video.path: ["progress": 0.5, "duration": 20.0]], forKey: "frames_saved_progress_v1")

        let library = LibraryManager(defaults: defaults)
        library.verifyAndPruneMissingFiles()
        XCTAssertEqual(library.folders.map(\.id), [savedFolder.id])
        XCTAssertTrue(library.videos.isEmpty)
        XCTAssertTrue(library.isFavorite(url: video))
        XCTAssertEqual(library.savedResumeTime(for: video)?.seconds, 10)

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: video)
        XCTAssertTrue(library.verifyAndPruneMissingFiles())
        XCTAssertEqual(library.videos.map(\.url), [video])
        XCTAssertTrue(library.videos.first?.isFavorite == true)
        XCTAssertEqual(library.savedResumeTime(for: video)?.seconds, 10)
    }
}

final class MatroskaTimingTests: XCTestCase {
    func testNativeOpusDecoderDeliversFullLongPacket() throws {
        let track = DemuxedTrack(
            trackNumber: 1, type: .audio, codecID: "A_OPUS", sampleRate: 48_000, channels: 1
        )
        let decoder = try XCTUnwrap(NativeAudioDecoder(track: track))
        // Code 3 with six constant-length 20 ms Opus silence frames.
        var bytes = Data([0xfb, 6])
        for _ in 0..<6 { bytes.append(contentsOf: [0xff, 0xfe]) }
        let packet = DemuxedPacket(trackNumber: 1, pts: 0, dts: 0, isKeyframe: true, data: bytes)
        // Prime the codec so its initial filter delay does not affect this count.
        let primer = DemuxedPacket(trackNumber: 1, pts: 0, dts: 0, isKeyframe: true,
                                   data: Data([0xf8, 0xff, 0xfe]))
        XCTAssertNotNil(decoder.decode(packet: primer))
        let output = try XCTUnwrap(decoder.decode(packet: packet))
        XCTAssertEqual(output.frameLength, 5_760)
    }

    func testLacedOpusPacketsUseCumulativePacketDurations() throws {
        // Build identical SimpleBlocks in the three Matroska lacing modes.
        // Opus TOCs describe 20 ms, 10 ms and 20 ms at a 48 kHz output rate.
        let packets: [UInt8] = [0xf8, 0xff, 0xfe, 0xf0, 0xff, 0xfe, 0xf8, 0xff, 0xfe]
        let lacingModes: [(flags: UInt8, sizes: [UInt8])] = [
            (0x82, [3, 3]),       // Xiph: two explicit lengths
            (0x84, []),           // Fixed size: three equal packets
            (0x86, [0x83, 0xbf]) // EBML: first size 3, subsequent delta 0
        ]
        let fixtureURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("mka")
        defer { try? FileManager.default.removeItem(at: fixtureURL) }
        for (flags, sizes) in lacingModes {
            let sampleRate = element([0xb5], [0x47, 0x3b, 0x80, 0x00]) // Float32 48000
            let audio = element([0xe1], sampleRate + element([0x9f], [2]))
            let trackFields = element([0xd7], [1]) + element([0x83], [2])
                + element([0x86], Array("A_OPUS".utf8)) + audio
            let tracks = element([0x16, 0x54, 0xae, 0x6b], element([0xae], trackFields))
            let block = element([0xa3], [0x81, 0, 0, flags, 2] + sizes + packets)
            let cluster = element([0x1f, 0x43, 0xb6, 0x75], element([0xe7], [0]) + block)
            let header = element([0x1a, 0x45, 0xdf, 0xa3], element([0x42, 0x82], Array("matroska".utf8)))
            let segment = element([0x18, 0x53, 0x80, 0x67], tracks + cluster)
            try Data(header + segment).write(to: fixtureURL, options: .atomic)

            let demuxer = try MatroskaDemuxer(url: fixtureURL)
            defer { demuxer.close() }
            XCTAssertEqual(demuxer.audioTracks.first?.sampleRate, 48_000)
            for (timestamp, duration) in [(0.0, 0.020), (0.020, 0.010), (0.030, 0.020)] {
                let packet = try XCTUnwrap(demuxer.nextPacket(), "Lacing flags: \(flags)")
                XCTAssertEqual(packet.pts, timestamp, accuracy: 0.000001)
                XCTAssertEqual(try XCTUnwrap(packet.duration), duration, accuracy: 0.000001)
            }
            XCTAssertNil(try demuxer.nextPacket())
        }
    }

    private func element(_ identifier: [UInt8], _ payload: [UInt8]) -> [UInt8] {
        precondition(payload.count < 127)
        return identifier + [0x80 | UInt8(payload.count)] + payload
    }

    func testOpusDurationComesFromPacketTOC() throws {
        let twentyMilliseconds = Data([0xf8, 0xff])
        let duration = try XCTUnwrap(MatroskaDemuxer.opusPacketDuration(twentyMilliseconds))
        XCTAssertEqual(duration, 0.020, accuracy: 0.000001)
        XCTAssertEqual(try XCTUnwrap(MatroskaDemuxer.opusPacketDuration(Data([0xf9, 0xff]))),
                       0.040, accuracy: 0.000001)
        XCTAssertNil(MatroskaDemuxer.opusPacketDuration(Data([0xfb, 7])))
        XCTAssertNil(MatroskaDemuxer.opusPacketDuration(Data([0xfb])))
    }
}
