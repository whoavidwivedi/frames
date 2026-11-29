import Foundation
@preconcurrency import AVFoundation

nonisolated public struct SubtitleCue: Sendable, Identifiable, Equatable {
    public let id: UUID
    public let startTime: Double
    public let endTime: Double
    public let text: String

    public init(id: UUID = UUID(), startTime: Double, endTime: Double, text: String) {
        self.id = id
        self.startTime = startTime
        self.endTime = endTime
        self.text = text
    }
}

nonisolated public struct SubtitleTrack: Sendable, Identifiable, Equatable {
    public let id: String
    public let title: String
    public let languageCode: String?
    public let isExternal: Bool
    public var cues: [SubtitleCue]
    public let avOption: AVMediaSelectionOption?
    public let trackNumber: UInt64?

    public init(
        id: String,
        title: String,
        languageCode: String? = nil,
        isExternal: Bool = false,
        cues: [SubtitleCue] = [],
        avOption: AVMediaSelectionOption? = nil,
        trackNumber: UInt64? = nil
    ) {
        self.id = id
        self.title = title
        self.languageCode = languageCode
        self.isExternal = isExternal
        self.cues = cues
        self.avOption = avOption
        self.trackNumber = trackNumber
    }

    mutating func insertCue(_ cue: SubtitleCue) {
        var lower = 0
        var upper = cues.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if cues[middle].startTime < cue.startTime {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        var insertion = lower
        while insertion < cues.count && cues[insertion].startTime == cue.startTime {
            let existing = cues[insertion]
            if existing.endTime == cue.endTime && existing.text == cue.text { return }
            insertion += 1
        }
        cues.insert(cue, at: insertion)
    }

    public static let off = SubtitleTrack(id: "off", title: "Off")
}
