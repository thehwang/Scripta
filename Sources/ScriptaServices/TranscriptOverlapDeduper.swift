import Foundation
import ScriptaCore

/// Removes chunk-boundary echo and near-duplicate segments from offline Whisper output.
public enum TranscriptOverlapDeduper {
    /// Typical file-ASR overlap window (seconds).
    public static let defaultOverlapWindow: Double = 2.5

    public static func dedupe(
        _ segments: [TranscriptSegment],
        overlapWindow: Double = defaultOverlapWindow
    ) -> [TranscriptSegment] {
        guard !segments.isEmpty else { return [] }

        let cleaned = segments.map { seg in
            TranscriptSegment(
                start: seg.start,
                end: max(seg.end, seg.start),
                text: collapseInternalRepetition(seg.text)
            )
        }.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        guard !cleaned.isEmpty else { return [] }

        var out: [TranscriptSegment] = [cleaned[0]]
        for seg in cleaned.dropFirst() {
            guard let last = out.last else {
                out.append(seg)
                continue
            }

            let nearInTime =
                seg.start <= last.end + 0.15
                || abs(seg.start - last.start) <= overlapWindow
                || (seg.start >= last.start && seg.start <= last.end + overlapWindow)

            if nearInTime {
                if let merged = mergeNearDuplicate(previous: last, next: seg) {
                    out[out.count - 1] = merged
                    continue
                }

                let stripped = stripOverlapPrefix(previous: last.text, next: seg.text)
                if stripped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    out[out.count - 1] = TranscriptSegment(
                        start: last.start,
                        end: max(last.end, seg.end),
                        text: last.text
                    )
                    continue
                }
                if stripped != seg.text {
                    let next = TranscriptSegment(start: seg.start, end: seg.end, text: stripped)
                    if let merged = mergeNearDuplicate(previous: last, next: next) {
                        out[out.count - 1] = merged
                        continue
                    }
                    if wordCount(stripped) <= 2 && wordOverlapRatio(last.text, stripped) > 0.5 {
                        out[out.count - 1] = TranscriptSegment(
                            start: last.start,
                            end: max(last.end, seg.end),
                            text: last.text
                        )
                        continue
                    }
                    out.append(next)
                    continue
                }
            }

            if normalize(seg.text) == normalize(last.text) {
                out[out.count - 1] = TranscriptSegment(
                    start: last.start,
                    end: max(last.end, seg.end),
                    text: last.text
                )
                continue
            }

            out.append(seg)
        }

        return out.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    // MARK: - merge helpers

    public static func mergeNearDuplicate(previous: TranscriptSegment, next: TranscriptSegment) -> TranscriptSegment? {
        let a = normalize(previous.text)
        let b = normalize(next.text)
        if a.isEmpty || b.isEmpty { return nil }

        if a == b {
            return TranscriptSegment(
                start: min(previous.start, next.start),
                end: max(previous.end, next.end),
                text: previous.text.count >= next.text.count ? previous.text : next.text
            )
        }

        let ratio = wordOverlapRatio(previous.text, next.text)
        let containment = containmentRatio(previous.text, next.text)

        if ratio >= 0.72 || containment >= 0.85 {
            let text = previous.text.count >= next.text.count ? previous.text : next.text
            return TranscriptSegment(
                start: min(previous.start, next.start),
                end: max(previous.end, next.end),
                text: text
            )
        }
        return nil
    }

    /// If `next` begins by restating the end of `previous`, drop that shared prefix.
    /// Comparison is case-insensitive; returned text preserves original casing from `next`.
    public static func stripOverlapPrefix(previous: String, next: String) -> String {
        let prevTokens = timedTokens(previous)
        let nextTokens = timedTokens(next)
        guard !prevTokens.isEmpty, !nextTokens.isEmpty else {
            return next.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let prevKeys = prevTokens.map(\.key)
        let nextKeys = nextTokens.map(\.key)

        let maxCheck = min(12, prevKeys.count, nextKeys.count)
        var best = 0
        for n in stride(from: maxCheck, through: 3, by: -1) {
            let suffix = Array(prevKeys.suffix(n))
            let prefix = Array(nextKeys.prefix(n))
            if suffix == prefix {
                best = n
                break
            }
            let mismatches = zip(suffix, prefix).filter { $0.0 != $0.1 }.count
            if mismatches == 1 && n >= 5 {
                best = n
                break
            }
        }

        if best == 0 {
            let tail = Array(prevKeys.suffix(min(16, prevKeys.count)))
            for n in stride(from: min(10, nextKeys.count), through: 4, by: -1) {
                let prefix = Array(nextKeys.prefix(n))
                if tail.containsWindow(prefix) {
                    best = n
                    break
                }
            }
        }

        guard best > 0 else {
            return next.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if best >= nextTokens.count {
            return ""
        }
        // Slice original `next` from the start of the first kept token.
        let startIdx = nextTokens[best].range.lowerBound
        return String(next[startIdx...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Collapse immediate repeated clauses inside one segment (preserves casing).
    public static func collapseInternalRepetition(_ text: String) -> String {
        let tokens = timedTokens(text)
        guard tokens.count >= 4 else {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let keys = tokens.map(\.key)
        let half = keys.count / 2
        if keys.count >= 6, keys.count % 2 == 0 {
            let left = Array(keys.prefix(half))
            let right = Array(keys.suffix(half))
            if left == right {
                let end = tokens[half - 1].range.upperBound
                return String(text[text.startIndex..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        var i = 0
        var keepRanges: [Range<String.Index>] = []
        while i < tokens.count {
            var collapsed = false
            for n in stride(from: min(8, (tokens.count - i) / 2), through: 4, by: -1) {
                let a = Array(keys[i..<(i + n)])
                let b = Array(keys[(i + n)..<(i + 2 * n)])
                if a == b {
                    keepRanges.append(tokens[i].range.lowerBound..<tokens[i + n - 1].range.upperBound)
                    i += 2 * n
                    collapsed = true
                    break
                }
            }
            if !collapsed {
                keepRanges.append(tokens[i].range)
                i += 1
            }
        }

        // Rebuild from original slices with single spaces between kept tokens/groups.
        var parts: [String] = []
        for range in keepRanges {
            parts.append(String(text[range]))
        }
        return parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - metrics / tokenize

    struct TimedToken {
        let key: String
        let range: Range<String.Index>
    }

    static func timedTokens(_ text: String) -> [TimedToken] {
        var out: [TimedToken] = []
        var idx = text.startIndex
        while idx < text.endIndex {
            while idx < text.endIndex, !text[idx].isLetter, !text[idx].isNumber {
                idx = text.index(after: idx)
            }
            guard idx < text.endIndex else { break }
            var end = idx
            while end < text.endIndex, text[end].isLetter || text[end].isNumber {
                end = text.index(after: end)
            }
            let range = idx..<end
            out.append(TimedToken(key: String(text[range]).lowercased(), range: range))
            idx = end
        }
        return out
    }

    static func wordOverlapRatio(_ a: String, _ b: String) -> Double {
        let wa = Set(timedTokens(a).map(\.key))
        let wb = Set(timedTokens(b).map(\.key))
        guard !wa.isEmpty, !wb.isEmpty else { return 0 }
        return Double(wa.intersection(wb).count) / Double(wa.union(wb).count)
    }

    static func containmentRatio(_ a: String, _ b: String) -> Double {
        let wa = Set(timedTokens(a).map(\.key))
        let wb = Set(timedTokens(b).map(\.key))
        guard !wa.isEmpty, !wb.isEmpty else { return 0 }
        let smaller = wa.count <= wb.count ? wa : wb
        let larger = wa.count <= wb.count ? wb : wa
        return Double(smaller.intersection(larger).count) / Double(smaller.count)
    }

    static func wordCount(_ text: String) -> Int {
        timedTokens(text).count
    }

    static func normalize(_ text: String) -> String {
        timedTokens(text).map(\.key).joined(separator: " ")
    }
}

private extension Array where Element: Equatable {
    func containsWindow(_ window: [Element]) -> Bool {
        guard window.count <= count else { return false }
        if window.isEmpty { return true }
        for i in 0...(count - window.count) {
            if Array(self[i..<(i + window.count)]) == window {
                return true
            }
        }
        return false
    }
}
