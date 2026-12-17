import Foundation

/// A context's local spelling rules, applied only during explicit transcript review.
struct TranscriptGlossary {
    private var replacements: [String: String] = [:]

    init(_ text: String) throws {
        for (index, line) in text.components(separatedBy: .newlines).enumerated() {
            if line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            let pair = line.components(separatedBy: "=").map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2, pair.allSatisfy({ !$0.isEmpty && $0.count <= 120 }) else {
                throw SettingsValidationError("Glossary line \(index + 1) needs ‘heard = correct’ with up to 120 characters per term.")
            }
            guard replacements.count < 200 else {
                throw SettingsValidationError("Use up to 200 glossary entries per project.")
            }
            let key = pair[0].lowercased()
            guard replacements[key] == nil else {
                throw SettingsValidationError("Glossary line \(index + 1) repeats a term. Keep one spelling for it.")
            }
            replacements[key] = pair[1]
        }
    }

    /// One pass over each original segment. Long phrases win over short ones,
    /// and replacements never become input to another rule in the same pass.
    func preview(_ input: FullTranscript) -> FullTranscript? {
        guard !replacements.isEmpty else { return nil }
        let alternatives = replacements.keys.sorted { $0.count > $1.count }
            .map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        let word = #"[\p{L}\p{M}\p{N}_]"#
        guard let regex = try? NSRegularExpression(
            pattern: "(?<!\(word))(?:\(alternatives))(?!\(word))", options: .caseInsensitive
        ) else { return nil }
        func corrected(_ text: String) -> String {
            let buffer = NSMutableString(string: text)
            for match in regex.matches(in: text, range: NSRange(location: 0, length: buffer.length)).reversed() {
                if let replacement = replacements[buffer.substring(with: match.range).lowercased()] {
                    buffer.replaceCharacters(in: match.range, with: replacement)
                }
            }
            return buffer as String
        }
        var copy = input
        for (index, segment) in input.segments.enumerated() {
            let text = corrected(segment.text)
            guard text != segment.text else { continue }
            copy.segments[index].text = text
            // A phrase can collapse to one token. Keep segment times, not stale word evidence.
            copy.segments[index].words = []
        }
        copy.untimedText = input.untimedText.map(corrected)
        return copy.segments == input.segments && copy.untimedText == input.untimedText ? nil : copy
    }
}
