import Foundation

nonisolated public enum DemuxedTrackType: UInt64, Sendable {
    case video = 1
    case audio = 2
    case complex = 3
    case logo = 16
    case subtitle = 17
    case buttons = 18
    case control = 32
    case unknown = 0
}

/// Represents a media track extracted from a Matroska or WebM container.
nonisolated public struct DemuxedTrack: Sendable, Identifiable {
    public var id: UInt64 { trackNumber }

    public let trackNumber: UInt64
    public let trackUID: UInt64
    public let type: DemuxedTrackType
    public let codecID: String
    public let codecPrivate: Data?

    // Video Properties
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let displayWidth: Int
    public let displayHeight: Int
    public let defaultDurationNs: UInt64?
    public let bitsPerChannel: Int

    // Color & HDR Metadata
    public let colorPrimaries: UInt64?
    public let transferCharacteristics: UInt64?
    public let matrixCoefficients: UInt64?

    // Audio Properties
    public let sampleRate: Double
    public let channels: Int
    public let bitDepth: Int
    /// QuickTime v2 `lpcm` format-specific flags: bit 0 = float, bit 1 = big-endian.
    public let pcmFormatFlags: UInt32
    /// Byte order declared by an `enda` extension box (`true` = big-endian).
    public let pcmBigEndian: Bool?
    public let codecDelayNs: UInt64
    public let seekPreRollNs: UInt64

    // Metadata
    public let name: String?
    public let language: String?
    public let isDefault: Bool
    public let isForced: Bool

    public init(
        trackNumber: UInt64,
        trackUID: UInt64 = 0,
        type: DemuxedTrackType,
        codecID: String,
        codecPrivate: Data? = nil,
        pixelWidth: Int = 0,
        pixelHeight: Int = 0,
        displayWidth: Int = 0,
        displayHeight: Int = 0,
        defaultDurationNs: UInt64? = nil,
        bitsPerChannel: Int = 8,
        colorPrimaries: UInt64? = nil,
        transferCharacteristics: UInt64? = nil,
        matrixCoefficients: UInt64? = nil,
        sampleRate: Double = 0,
        channels: Int = 0,
        bitDepth: Int = 16,
        pcmFormatFlags: UInt32 = 0,
        pcmBigEndian: Bool? = nil,
        codecDelayNs: UInt64 = 0,
        seekPreRollNs: UInt64 = 0,
        name: String? = nil,
        language: String? = nil,
        isDefault: Bool = false,
        isForced: Bool = false
    ) {
        self.trackNumber = trackNumber
        self.trackUID = trackUID
        self.type = type
        self.codecID = codecID
        self.codecPrivate = codecPrivate
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.displayWidth = displayWidth > 0 ? displayWidth : pixelWidth
        self.displayHeight = displayHeight > 0 ? displayHeight : pixelHeight
        self.defaultDurationNs = defaultDurationNs
        self.bitsPerChannel = bitsPerChannel
        self.colorPrimaries = colorPrimaries
        self.transferCharacteristics = transferCharacteristics
        self.matrixCoefficients = matrixCoefficients
        self.sampleRate = sampleRate
        self.channels = channels
        self.bitDepth = bitDepth
        self.pcmFormatFlags = pcmFormatFlags
        self.pcmBigEndian = pcmBigEndian
        self.codecDelayNs = codecDelayNs
        self.seekPreRollNs = seekPreRollNs
        self.name = name
        self.language = language
        self.isDefault = isDefault
        self.isForced = isForced
    }

    public var isVideo: Bool { type == .video }
    public var isAudio: Bool { type == .audio }
    public var isSubtitle: Bool { type == .subtitle }

    // MARK: - Codec Identification
    public var isH264: Bool {
        codecID == "V_MPEG4/ISO/AVC" || codecID == "V_MS/VFW/FOURCC" || codecID == "avc1" || codecID == "avc3"
    }

    public var isHEVC: Bool {
        codecID == "V_MPEGH/ISO/HEVC" || codecID == "hvc1" || codecID == "hev1"
    }

    public var isVP9: Bool {
        codecID == "V_VP9" || codecID == "vp09"
    }

    public var isAV1: Bool {
        codecID == "V_AV1" || codecID == "av01"
    }

    public var isProRes: Bool {
        codecID.starts(with: "V_PRORES") || codecID.starts(with: "ap")
    }

    public var isAAC: Bool {
        codecID == "A_AAC" || codecID.starts(with: "A_AAC") || codecID == "mp4a"
    }

    public var isFLAC: Bool {
        codecID == "A_FLAC" || codecID == "flac" || codecID == "fLaC"
    }

    public var isOpus: Bool {
        codecID == "A_OPUS" || codecID == "Opus" || codecID == "opus"
    }

    public var isAC3: Bool {
        codecID == "A_AC3" || codecID == "ac-3"
    }

    public var isEAC3: Bool {
        codecID == "A_EAC3" || codecID == "ec-3"
    }

    public var isALAC: Bool {
        codecID == "A_ALAC" || codecID == "alac"
    }

    public var isDTS: Bool {
        codecID.starts(with: "A_DTS")
    }

    public var isTrueHD: Bool {
        codecID == "A_TRUEHD" || codecID == "A_MLP"
    }

    public var isHDR: Bool {
        // BT.2020 Primaries (9) and SMPTE ST 2084 PQ (16) or ARIB STD-B67 HLG (18)
        transferCharacteristics == 16 || transferCharacteristics == 18
    }

    public var estimatedFPS: Double? {
        guard let defaultDurationNs = defaultDurationNs, defaultDurationNs > 0 else { return nil }
        return 1_000_000_000.0 / Double(defaultDurationNs)
    }
}
