import Foundation

struct TranscriptComparison: Sendable {
    struct Token: Sendable {
        let word: String
        let changed: Bool
    }

    struct Row: Identifiable, Sendable {
        let id: Int
        let start: Double?
        let end: Double?
        let left: [Token]
        let right: [Token]
    }

    private(set) var rows: [Row] = []

    /// Join overlapping media intervals, not segment numbers. A long passage
    /// on one side may cover several shorter ones on the other.
    init(left: FullTranscript?, right: FullTranscript?) {
        var timed: [(segment: TranscriptSegment, side: Int)] = []
        var untimed = [[String](), [String]()]
        for (side, transcript) in [left, right].enumerated() {
            guard let transcript else { continue }
            for segment in transcript.segments {
                if segment.start >= 0, segment.end > segment.start, segment.end.isFinite {
                    timed.append((segment, side))
                } else {
                    untimed[side].append(segment.text)
                }
            }
            if let text = transcript.untimedText { untimed[side].append(text) }
        }
        timed.sort { $0.segment.start < $1.segment.start }
        var pending = timed[...]
        while let first = pending.popFirst() {
            var end = first.segment.end
            var passages = [[String](), [String]()]
            passages[first.side].append(first.segment.text)
            while let next = pending.first, next.segment.start < end {
                // A tiny overlap between adjacent phrases must not chain the
                // entire conversation into one row when engines drift apart.
                if !passages[next.side].isEmpty && next.segment.end > end { break }
                passages[next.side].append(next.segment.text)
                end = max(end, next.segment.end)
                pending = pending.dropFirst()
            }
            append(passages, start: first.segment.start, end: end)
        }
        append(untimed, start: nil, end: nil)
    }

    private mutating func append(_ passages: [[String]], start: Double?, end: Double?) {
        let words = passages.map { $0.flatMap { $0.split(whereSeparator: \.isWhitespace).map(String.init) } }
        guard !words[0].isEmpty || !words[1].isEmpty else { return }
        var left = words[0].map { Token(word: $0, changed: false) }
        var right = words[1].map { Token(word: $0, changed: false) }
        if words[0] != words[1] {
            // Bound the quadratic diff for a provider's entire untimed transcript.
            if left.count + right.count > 800 {
                left = words[0].map { Token(word: $0, changed: true) }
                right = words[1].map { Token(word: $0, changed: true) }
            } else {
                for change in words[1].difference(from: words[0]) {
                    switch change {
                    case .remove(let i, let word, _): left[i] = Token(word: word, changed: true)
                    case .insert(let i, let word, _): right[i] = Token(word: word, changed: true)
                    }
                }
            }
        }
        rows.append(.init(id: rows.count, start: start, end: end, left: left, right: right))
    }

    func activeRow(at seconds: Double) -> Int? {
        var lower = 0, upper = rows.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if let start = rows[middle].start, start <= seconds { lower = middle + 1 }
            else { upper = middle }
        }
        guard lower > 0, let end = rows[lower - 1].end, seconds < end else { return nil }
        return lower - 1
    }
}
