import Foundation

nonisolated public enum SubtitleParser {
    public static let sidecarExtensions = ["srt", "vtt", "ass", "ssa", "sub"]

    public static func parse(content: String) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        let contentWithoutBOM = content.first == "\u{FEFF}" ? String(content.dropFirst()) : content
        let normalized = contentWithoutBOM.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if normalized.split(separator: "\n").prefix(while: { !$0.contains("-->") }).contains(where: {
            $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("[Events]") == .orderedSame
        }) {
            return parseASS(normalized)
        }
        let blocks = normalized.components(separatedBy: "\n\n")

        for block in blocks {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: true).map { String($0).trimmingCharacters(in: .whitespaces) }
            guard !lines.isEmpty else { continue }

            var timeLineIndex: Int?
            for (idx, line) in lines.enumerated() {
                if line.contains("-->") {
                    timeLineIndex = idx
                    break
                }
            }

            guard let timeIndex = timeLineIndex else { continue }
            let timeLine = lines[timeIndex]
            let timeParts = timeLine.components(separatedBy: "-->")
            guard timeParts.count == 2 else { continue }

            let startStr = timeParts[0].trimmingCharacters(in: .whitespaces)
            let endRaw = timeParts[1].trimmingCharacters(in: .whitespaces)
            let endStr = endRaw.components(separatedBy: .whitespaces).first(where: { !$0.isEmpty }) ?? endRaw

            guard let startTime = parseTimestamp(startStr),
                  let endTime = parseTimestamp(endStr),
                  endTime > startTime else { continue }

            let textLines = lines[(timeIndex + 1)...]
            guard !textLines.isEmpty else { continue }

            let rawText = textLines.joined(separator: "\n")
            let cleanText = cleanPlainText(rawText)

            if !cleanText.isEmpty {
                cues.append(SubtitleCue(startTime: startTime, endTime: endTime, text: cleanText))
            }
        }

        return cues.sorted { $0.startTime < $1.startTime }
    }

    // SSA v4 and ASS v4+ put Start and End in the same columns, with Text last.
    private static func parseASS(_ content: String) -> [SubtitleCue] {
        var inEvents = false
        var fieldCount = 10
        var timeColumns: (start: Int, end: Int)? = (1, 2)
        var cues: [SubtitleCue] = []

        for rawLine in content.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") && line.hasSuffix("]") {
                inEvents = line.caseInsensitiveCompare("[Events]") == .orderedSame
                continue
            }
            guard inEvents, let separator = line.firstIndex(of: ":") else { continue }
            let key = line[..<separator].lowercased()
            let value = line[line.index(after: separator)...]
            if key == "format" {
                let fields = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                fieldCount = fields.count
                if fields.last == "text", let start = fields.firstIndex(of: "start"), let end = fields.firstIndex(of: "end") {
                    timeColumns = (start, end)
                } else {
                    timeColumns = nil
                }
                continue
            }
            guard key == "dialogue", let timeColumns else { continue }
            let fields = value.split(separator: ",", maxSplits: fieldCount - 1, omittingEmptySubsequences: false)
            guard fields.count == fieldCount,
                  let start = parseTimestamp(fields[timeColumns.start].trimmingCharacters(in: .whitespaces)),
                  let end = parseTimestamp(fields[timeColumns.end].trimmingCharacters(in: .whitespaces)),
                  start >= 0, end > start,
                  let rawText = fields.last else { continue }

            let text = cleanASSText(rawText)
            if !text.isEmpty {
                cues.append(SubtitleCue(startTime: start, endTime: end, text: text))
            }
        }
        return cues.sorted { $0.startTime < $1.startTime }
    }

    private static func cleanASSText(_ rawText: Substring) -> String {
        var result = ""
        var remaining = rawText
        var drawing = false
        while let open = remaining.firstIndex(of: "{"),
              let close = remaining[open...].firstIndex(of: "}") {
            if !drawing { result += remaining[..<open] }
            let tags = remaining[remaining.index(after: open)..<close]
            for tag in tags.split(separator: "\\") where tag.hasPrefix("p") {
                let value = tag.dropFirst().prefix(while: \.isNumber)
                if let scale = Int(value) { drawing = scale > 0 }
            }
            remaining = remaining[remaining.index(after: close)...]
        }
        if !drawing { result += remaining }
        return cleanPlainText(result.replacingOccurrences(of: "\\n", with: " ")
            .replacingOccurrences(of: "\\h", with: "\u{00A0}"))
    }

    public static func parseTimestamp(_ str: String) -> Double? {
        let clean = str.replacingOccurrences(of: ",", with: ".")
        let parts = clean.split(separator: ":")

        if parts.count == 3 {
            guard let h = Double(parts[0]),
                  let m = Double(parts[1]),
                  let s = Double(parts[2]) else { return nil }
            let total = h * 3600.0 + m * 60.0 + s
            return total.isFinite ? total : nil
        } else if parts.count == 2 {
            guard let m = Double(parts[0]),
                  let s = Double(parts[1]) else { return nil }
            let total = m * 60.0 + s
            return total.isFinite ? total : nil
        }
        return nil
    }

    public static func cleanSubtitleCueText(_ text: String) -> String {
        var str = text
        // If ASS/SSA format (fields separated by commas, e.g. ReadOrder, Layer, Style, Name, MarginL, MarginR, MarginV, Effect, Text)
        if str.contains(",") {
            let parts = str.components(separatedBy: ",")
            if parts.count >= 9 {
                let first = parts[0].trimmingCharacters(in: .whitespaces)
                let second = parts[1].trimmingCharacters(in: .whitespaces)
                if Int(first) != nil && Int(second) != nil {
                    str = parts[8...].joined(separator: ",")
                }
            }
        }
        return cleanASSText(str[...])
    }

    private static func cleanPlainText(_ text: String) -> String {
        var str = text
        // Remove HTML tags <i>, <b>, <font>, etc.
        str = str.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        // Replace literal \N or \n with newlines
        str = str.replacingOccurrences(of: "\\N", with: "\n")
        return str.trimmingCharacters(in: .whitespacesAndNewlines)
    }

}
