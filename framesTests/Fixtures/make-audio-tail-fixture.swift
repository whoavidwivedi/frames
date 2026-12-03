import AVFoundation
import Foundation

let args = CommandLine.arguments
guard args.count == 3 || (args.count == 4 && args[3] == "--stereo-int16") else {
    fatalError("Usage: swift make-audio-tail-fixture.swift input.mp4 output.mov [--stereo-int16]")
}
let stereo = args.count == 4
let source = AVURLAsset(url: URL(fileURLWithPath: args[1]))
let output = URL(fileURLWithPath: args[2])
let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
defer { try? FileManager.default.removeItem(at: temporary) }

let composition = AVMutableComposition()
let video = try await source.loadTracks(withMediaType: .video).first!
let videoRange = try await video.load(.timeRange)
let picture = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
try picture.insertTimeRange(videoRange, of: video, at: .zero)

let sampleRate = 48_000.0
let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: stereo ? 2 : 1)!
let lastClick = Int((videoRange.duration.seconds + 0.2) * sampleRate)
let frameCount = lastClick + 4_800
let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount))!
pcm.frameLength = AVAudioFrameCount(frameCount)
let samples = pcm.floatChannelData![0]
for frame in 0..<frameCount { samples[frame] = 0 }
for click in [4_800, lastClick] {
    for offset in 0..<480 {
        let envelope = 1 - Double(offset) / 480
        samples[click + offset] = Float(0.7 * envelope * sin(2 * .pi * 1000 * Double(offset) / sampleRate))
    }
}
if stereo {
    pcm.floatChannelData![1].update(from: samples, count: frameCount)
}
do {
    let fileFormat = stereo
        ? AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 2, interleaved: true)!
        : format
    let file = try AVAudioFile(forWriting: temporary, settings: fileFormat.settings)
    try file.write(from: pcm)
}

let audio = AVURLAsset(url: temporary)
let audioTrack = try await audio.loadTracks(withMediaType: .audio).first!
let sound = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
try sound.insertTimeRange(try await audioTrack.load(.timeRange), of: audioTrack, at: .zero)
let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough)!
try await exporter.export(to: output, as: .mov)
let result = AVURLAsset(url: output)
for track in try await result.load(.tracks) {
    let range = try await track.load(.timeRange)
    print("\(track.mediaType.rawValue): \(range.duration.seconds) s")
}
print("Final click at sample \(lastClick) (\(Double(lastClick) / sampleRate) s)")
