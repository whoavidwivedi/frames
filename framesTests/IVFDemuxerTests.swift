import AVFoundation
import XCTest
@testable import frames

final class IVFDemuxerTests: XCTestCase {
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

    private nonisolated static func writeVariableRateH264(to url: URL) async throws {
        let width = 64
        let height = 64
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAllowFrameReorderingKey: false,
                AVVideoMaxKeyFrameIntervalKey: 2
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
        for (index, tick) in [0, 30, 90, 120, 210, 240].enumerated() {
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
                memset(bytes, Int32(index * 40), CVPixelBufferGetDataSize(frame))
            }
            CVPixelBufferUnlockBaseAddress(frame, [])
            guard adaptor.append(frame, withPresentationTime: CMTime(value: Int64(tick), timescale: 600)) else {
                throw writer.error ?? CocoaError(.fileWriteUnknown)
            }
        }
        writer.endSession(atSourceTime: CMTime(value: 270, timescale: 600))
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
