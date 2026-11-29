//
//  FrameCaptureEngine.swift
//  frames
//
//  High-resolution frame snapshot capture engine for Apple Silicon Metal & VideoToolbox pipelines.
//  Exports current playback frame or scrub frame at native resolution to ~/Pictures/Frames.
//

import AppKit
import CoreVideo
import Foundation

public final class FrameCaptureEngine {
    public static let shared = FrameCaptureEngine()

    public struct SnapshotMetadata: Equatable {
        public let fileName: String
        public let fileURL: URL
        public let timestampSeconds: Double
        public let formattedTime: String
        public let width: Int
        public let height: Int
    }

    public enum CaptureError: Error, LocalizedError {
        case imageCreationFailed
        case encodingFailed
        case frameUnavailable

        public var errorDescription: String? {
            switch self {
            case .imageCreationFailed: return "Could not create an image from the current video frame."
            case .encodingFailed: return "Could not encode the video frame as PNG."
            case .frameUnavailable: return "The current video frame is unavailable for capture."
            }
        }
    }

    private let picturesFolder: URL

    public init(customFolder: URL? = nil) {
        if let custom = customFolder {
            self.picturesFolder = custom
        } else {
            let defaultPics = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Pictures")
            self.picturesFolder = defaultPics.appendingPathComponent("Frames", isDirectory: true)
        }
    }

    /// Resolves the destination directory, creating it if needed.
    public func ensureDestinationDirectoryExists() throws -> URL {
        if !FileManager.default.fileExists(atPath: picturesFolder.path) {
            try FileManager.default.createDirectory(at: picturesFolder, withIntermediateDirectories: true, attributes: nil)
        }
        return picturesFolder
    }

    /// Generates a standardized snapshot filename.
    /// Format: `Frames_<VideoTitle>_<HH-MM-SS>_<UUID>.png`
    public func generateSnapshotFileName(videoTitle: String, timestampSeconds: Double) -> String {
        let cleanTitle = videoTitle
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: "_")
        let titlePart = cleanTitle.isEmpty ? "Video" : String(cleanTitle.prefix(32))

        let totalSeconds = Int(max(0, timestampSeconds))
        let h = totalSeconds / 3600
        let m = (totalSeconds % 3600) / 60
        let s = totalSeconds % 60
        let timePart = String(format: "%02d-%02d-%02d", h, m, s)
        let shortId = String(UUID().uuidString.prefix(6))

        return "Frames_\(titlePart)_\(timePart)_\(shortId).png"
    }

    /// Saves a `CGImage` or `CVPixelBuffer` to the snapshots folder.
    public func saveFrame(
        pixelBuffer: CVPixelBuffer?,
        videoTitle: String,
        timestampSeconds: Double
    ) throws -> SnapshotMetadata {
        guard let buffer = pixelBuffer else { throw CaptureError.frameUnavailable }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }

        let ciImage = CIImage(cvPixelBuffer: buffer)
        let context = CIContext(options: [.useSoftwareRenderer: false])
        guard let cgImage = context.createCGImage(ciImage, from: ciImage.extent) else {
            throw CaptureError.imageCreationFailed
        }
        let framePTS = CVBufferCopyAttachment(buffer, "FramesPTS" as CFString, nil) as? NSNumber
        return try saveImage(cgImage, videoTitle: videoTitle, timestampSeconds: framePTS?.doubleValue ?? timestampSeconds)
    }

    func saveImage(_ image: CGImage, videoTitle: String, timestampSeconds: Double) throws -> SnapshotMetadata {
        guard timestampSeconds.isFinite, timestampSeconds < Double(Int.max) else {
            throw CaptureError.frameUnavailable
        }
        let destinationDir = try ensureDestinationDirectoryExists()
        let fileName = generateSnapshotFileName(videoTitle: videoTitle, timestampSeconds: timestampSeconds)
        let fileURL = destinationDir.appendingPathComponent(fileName)
        let bitmapRep = NSBitmapImageRep(cgImage: image)
        guard let pngData = bitmapRep.representation(using: .png, properties: [:]) else {
            throw CaptureError.encodingFailed
        }
        try pngData.write(to: fileURL, options: .atomic)

        let totalSeconds = Int(max(0, timestampSeconds))
        let formattedTime = String(format: "%02d:%02d:%02d", totalSeconds / 3600, (totalSeconds % 3600) / 60, totalSeconds % 60)

        return SnapshotMetadata(
            fileName: fileName,
            fileURL: fileURL,
            timestampSeconds: timestampSeconds,
            formattedTime: formattedTime,
            width: image.width,
            height: image.height
        )
    }

    /// Opens the captured file or directory in macOS Finder.
    public func revealInFinder(url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
