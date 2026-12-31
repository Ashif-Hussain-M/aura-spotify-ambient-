import Foundation

struct LyricLine: Identifiable, Equatable, Sendable {
    let id: Int
    let time: TimeInterval
    let text: String
    let isGapDots: Bool
}

struct KineticWord: Identifiable, Equatable, Sendable {
    let id: Int
    let text: String
    let startTime: TimeInterval
    let endTime: TimeInterval
    let lineIndex: Int
    let wordIndexInLine: Int
}

struct KineticTimeline: Equatable, Sendable {
    let lines: [[KineticWord]]
    let lineEndTimes: [TimeInterval]
    let flatWords: [KineticWord]

    var isEmpty: Bool { flatWords.isEmpty }
}

enum KineticDisplayState: Equatable, Sendable {
    case gap
    case active(lineIndex: Int, wordIndex: Int, wordsInLine: [KineticWord])
}

enum LyricsContent: Equatable, Sendable {
    case idle
    case loading
    case synced([LyricLine])
    case plain([String])
    case instrumental
    case notFound
}

struct CachedLyricsRecord: Codable, Sendable {
    let artist: String
    let trackName: String
    let albumName: String
    let duration: TimeInterval
    let instrumental: Bool
    let syncedLyrics: String?
    let plainLyrics: String?
    let isNotFound: Bool
    let cachedAt: Date
}

enum LRCParser {
    private static let lineTimestampRegex = try! NSRegularExpression(
        pattern: #"\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]"#
    )
    private static let inlineWordTagRegex = try! NSRegularExpression(
        pattern: #"<\d{1,3}:\d{2}(?:[.:]\d{1,3})?>"#
    )

    static func parse(_ lrc: String) -> [LyricLine] {
        struct RawEntry {
            let time: TimeInterval
            let text: String
            let isGapMarker: Bool
        }

        var entries: [RawEntry] = []
        let rawLines = lrc.components(separatedBy: .newlines)

        for rawLine in rawLines {
            let nsLine = rawLine as NSString
            let fullRange = NSRange(location: 0, length: nsLine.length)
            let matches = lineTimestampRegex.matches(in: rawLine, range: fullRange)
            guard !matches.isEmpty else { continue }

            // Extract text after the last timestamp tag
            let lastEnd = matches.last!.range.upperBound
            var text = nsLine.substring(from: lastEnd)
            text = inlineWordTagRegex.stringByReplacingMatches(
                in: text,
                range: NSRange(location: 0, length: (text as NSString).length),
                withTemplate: ""
            )
            let cleanedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let isGapMarker = cleanedText.isEmpty || cleanedText == "♪" || cleanedText == "♫" || cleanedText == "•••"

            for match in matches {
                let minStr = nsLine.substring(with: match.range(at: 1))
                let secStr = nsLine.substring(with: match.range(at: 2))
                guard let mins = Double(minStr), let secs = Double(secStr) else { continue }

                var frac = 0.0
                if match.range(at: 3).location != NSNotFound {
                    let fracStr = nsLine.substring(with: match.range(at: 3))
                    if let val = Double(fracStr) {
                        let divisor = pow(10.0, Double(fracStr.count))
                        frac = val / divisor
                    }
                }

                let time = mins * 60.0 + secs + frac
                entries.append(RawEntry(time: time, text: cleanedText, isGapMarker: isGapMarker))
            }
        }

        entries.sort { $0.time < $1.time }
        guard !entries.isEmpty else { return [] }

        // Keep meaningful lyric lines and convert 5+ second instrumental breaks into pulsing dots
        let realEntries = entries.filter { !$0.isGapMarker }
        guard !realEntries.isEmpty else {
            return [LyricLine(id: 0, time: entries[0].time, text: "", isGapDots: true)]
        }

        var output: [(time: TimeInterval, text: String, isGapDots: Bool)] = []

        if realEntries[0].time >= 5.0 {
            output.append((0.0, "", true))
        }

        for idx in 0..<realEntries.count {
            let curr = realEntries[idx]
            output.append((curr.time, curr.text, false))

            if idx + 1 < realEntries.count {
                let next = realEntries[idx + 1]
                let gap = next.time - curr.time
                if gap >= 5.0 {
                    // Check if the source LRC had an explicit marker inside this gap
                    let markerInGap = entries.first {
                        $0.isGapMarker && $0.time > curr.time + 0.5 && $0.time < next.time - 1.0
                    }
                    let dotTime = markerInGap?.time ?? (curr.time + min(2.8, gap * 0.45))
                    output.append((dotTime, "", true))
                }
            }
        }

        return output.enumerated().map { idx, item in
            LyricLine(id: idx, time: item.time, text: item.text, isGapDots: item.isGapDots)
        }
    }

    static func cleanTrackTitle(_ title: String) -> String {
        var result = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { return result }

        let patterns = [
            // Parenthetical or bracketed feat / remaster / version suffixes
            #"\s*[\(\[]\s*(?:feat\.?|ft\.?|with|remaster(?:ed)?|live|acoustic|radio\s*edit|single\s*version|album\s*version|deluxe|bonus\s*track|explicit|clean|mono|stereo|anniversary|\d{4}\s*remaster)[^\)\]]*[\)\]]"#,
            // Trailing dash suffixes like "- Remastered 2011", "- Live at ...", "- Radio Edit"
            #"\s+[-–—]\s+(?:\d{4}\s+)?(?:remaster(?:ed)?|live(?:\s+at|\s+from|\s+in)?|acoustic|radio\s*edit|single\s*version|album\s*version|deluxe|bonus\s*track|mono|stereo|instrumental|explicit|clean|from\s+the\s+motion\s+picture).*$"#
        ]

        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(location: 0, length: (result as NSString).length)
                result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "")
            }
        }

        let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? title.trimmingCharacters(in: .whitespacesAndNewlines) : trimmed
    }

    static func activeLineIndex(in lines: [LyricLine], at playbackPosition: TimeInterval, leadSeconds: TimeInterval = 0.150) -> Int? {
        guard !lines.isEmpty else { return nil }
        let effectiveTime = playbackPosition + leadSeconds

        // Binary search for the last line with line.time <= effectiveTime
        var low = 0
        var high = lines.count - 1
        var match: Int?

        while low <= high {
            let mid = (low + high) / 2
            if lines[mid].time <= effectiveTime {
                match = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return match
    }

    // MARK: - Kinetic Word-by-Word Timing

    static func estimateSyllables(in word: String) -> Int {
        let letters = word.lowercased().filter { $0.isLetter }
        guard !letters.isEmpty else { return 1 }
        let vowels: Set<Character> = ["a", "e", "i", "o", "u", "y"]
        var count = 0
        var prevWasVowel = false
        for ch in letters {
            let isVowel = vowels.contains(ch)
            if isVowel && !prevWasVowel {
                count += 1
            }
            prevWasVowel = isVowel
        }
        if letters.hasSuffix("e"), !letters.hasSuffix("le"), count > 1 {
            count -= 1
        }
        return max(1, count)
    }

    static func buildKineticTimeline(from lyricLines: [LyricLine], trackDuration: TimeInterval = 0) -> KineticTimeline {
        let sungLines = lyricLines.filter { !$0.isGapDots && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !sungLines.isEmpty else {
            return KineticTimeline(lines: [], lineEndTimes: [], flatWords: [])
        }

        var linesWords: [[KineticWord]] = []
        var lineEnds: [TimeInterval] = []
        var flat: [KineticWord] = []
        var globalID = 0

        for i in 0..<sungLines.count {
            let curr = sungLines[i]
            let rawTokens = curr.text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard !rawTokens.isEmpty else { continue }

            let nextStart: TimeInterval
            if i + 1 < sungLines.count {
                nextStart = max(curr.time + 0.25, sungLines[i + 1].time)
            } else if trackDuration > curr.time + 0.5 {
                nextStart = min(trackDuration, curr.time + max(2.2, Double(rawTokens.count) * 0.55))
            } else {
                nextStart = curr.time + max(2.2, Double(rawTokens.count) * 0.55)
            }

            let rawSpan = nextStart - curr.time
            // If 5+ second gap follows, finish sung line naturally and leave the break open
            let activeSpan: TimeInterval
            if rawSpan >= 5.0 {
                let estimatedSung = max(Double(rawTokens.count) * 0.42, 1.8)
                activeSpan = min(rawSpan - 1.5, min(4.2, estimatedSung))
            } else {
                // Leave a 10% pause at the end of normal lines
                activeSpan = max(0.15, rawSpan * 0.90)
            }

            let wordCount = rawTokens.count
            let minPerWord = 0.120
            let totalMin = Double(wordCount) * minPerWord

            let weights = rawTokens.map { Double(estimateSyllables(in: $0)) }
            let weightSum = max(1.0, weights.reduce(0, +))

            var durations: [TimeInterval] = []
            if totalMin <= activeSpan {
                let extra = activeSpan - totalMin
                durations = weights.map { minPerWord + extra * ($0 / weightSum) }
            } else {
                // Rapid-fire line: distribute proportionally within activeSpan
                durations = weights.map { max(0.06, activeSpan * ($0 / weightSum)) }
            }

            var cursor = curr.time
            var lineWords: [KineticWord] = []
            let currentLineIndex = linesWords.count

            for (wIdx, token) in rawTokens.enumerated() {
                let dur = durations[wIdx]
                let w = KineticWord(
                    id: globalID,
                    text: token,
                    startTime: cursor,
                    endTime: cursor + dur,
                    lineIndex: currentLineIndex,
                    wordIndexInLine: wIdx
                )
                globalID += 1
                lineWords.append(w)
                flat.append(w)
                cursor += dur
            }

            linesWords.append(lineWords)
            lineEnds.append(cursor)
        }

        return KineticTimeline(lines: linesWords, lineEndTimes: lineEnds, flatWords: flat)
    }

    static func kineticState(
        in timeline: KineticTimeline,
        at playbackPosition: TimeInterval,
        leadSeconds: TimeInterval = 0.120
    ) -> (state: KineticDisplayState, nextTransitionTrackTime: TimeInterval?) {
        guard !timeline.flatWords.isEmpty else {
            return (.gap, nil)
        }

        let t = playbackPosition + leadSeconds
        let flat = timeline.flatWords

        // Binary search last word with startTime <= t
        var low = 0
        var high = flat.count - 1
        var candidateIdx: Int?

        while low <= high {
            let mid = (low + high) / 2
            if flat[mid].startTime <= t {
                candidateIdx = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }

        guard let idx = candidateIdx else {
            // Before the very first word
            return (.gap, flat[0].startTime)
        }

        let word = flat[idx]
        let lineEnd = timeline.lineEndTimes[word.lineIndex]

        if t < lineEnd {
            // Currently inside this line! Next event is either next word in same line or lineEnd fade-out
            let nextWordInLine = (word.wordIndexInLine + 1 < timeline.lines[word.lineIndex].count)
                ? timeline.lines[word.lineIndex][word.wordIndexInLine + 1].startTime
                : lineEnd
            return (.active(lineIndex: word.lineIndex, wordIndex: word.wordIndexInLine, wordsInLine: timeline.lines[word.lineIndex]), nextWordInLine)
        } else {
            // In the 10% end-of-line pause or a 5s+ instrumental gap
            let nextLineStart = (idx + 1 < flat.count) ? flat[idx + 1].startTime : nil
            return (.gap, nextLineStart)
        }
    }
}
