import AVFoundation
import CoreVideo
import Darwin
import Foundation

guard CommandLine.arguments.count == 2 else {
    fatalError("Usage: swift make-sync-fixture.swift output.mov")
}

let output = URL(fileURLWithPath: CommandLine.arguments[1])
let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
defer { try? FileManager.default.removeItem(at: directory) }

let video = directory.appendingPathComponent("picture.mov")
let audio = directory.appendingPathComponent("sound.wav")
let width = 320
let height = 180
let frameRate: Int32 = 30
let sampleRate = 48_000
let frameCount = 90
let markers = [15, 45, 75]

let writer = try AVAssetWriter(outputURL: video, fileType: .mov)
let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
    AVVideoCodecKey: AVVideoCodecType.h264,
    AVVideoWidthKey: width,
    AVVideoHeightKey: height
])
let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
    kCVPixelBufferWidthKey as String: width,
    kCVPixelBufferHeightKey as String: height
])
writer.add(input)
guard writer.startWriting() else { fatalError(String(describing: writer.error)) }
writer.startSession(atSourceTime: .zero)
guard let pool = adaptor.pixelBufferPool else { fatalError("Missing video pixel buffer pool") }
for frame in 0..<frameCount {
    let deadline = ContinuousClock.now + .seconds(5)
    while !input.isReadyForMoreMediaData, writer.status == .writing, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(2))
    }
    guard input.isReadyForMoreMediaData else { fatalError(String(describing: writer.error)) }
    var storage: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &storage) == kCVReturnSuccess,
          let buffer = storage else { fatalError("Could not allocate a video frame") }
    let level: Int32 = markers.contains(frame) || markers.contains(frame - 1) ? 255 : 0
    CVPixelBufferLockBaseAddress(buffer, [])
    memset(CVPixelBufferGetBaseAddress(buffer), level, CVPixelBufferGetBytesPerRow(buffer) * height)
    CVPixelBufferUnlockBaseAddress(buffer, [])
    guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: frameRate)) else {
        fatalError(String(describing: writer.error))
    }
}
let duration = CMTime(value: Int64(frameCount), timescale: frameRate)
writer.endSession(atSourceTime: duration)
input.markAsFinished()
await writer.finishWriting()
guard writer.status == .completed else { fatalError(String(describing: writer.error)) }

let format = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 1)!
let sampleCount = frameCount * sampleRate / Int(frameRate)
let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sampleCount))!
pcm.frameLength = AVAudioFrameCount(sampleCount)
let samples = pcm.floatChannelData![0]
samples.update(repeating: 0, count: sampleCount)
for frame in markers {
    let start = frame * sampleRate / Int(frameRate)
    for offset in 0..<240 {
        let phase = 2 * Double.pi * Double(offset) / 24
        samples[start + offset] = Float(0.7 * cos(phase) * (1 - Double(offset) / 240))
    }
}
do {
    let settings = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(sampleRate),
                                 channels: 1, interleaved: true)!.settings
    let file = try AVAudioFile(forWriting: audio, settings: settings)
    try file.write(from: pcm)
}

let composition = AVMutableComposition()
for (url, mediaType) in [(video, AVMediaType.video), (audio, AVMediaType.audio)] {
    let asset = AVURLAsset(url: url)
    guard let source = try await asset.loadTracks(withMediaType: mediaType).first,
          let target = composition.addMutableTrack(withMediaType: mediaType,
                                                    preferredTrackID: kCMPersistentTrackID_Invalid) else {
        fatalError("Could not add \(mediaType.rawValue) track")
    }
    try target.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: source, at: .zero)
}
let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough)!
try await exporter.export(to: output, as: .mov)
