/// fzf-like matching for the palette: each space-separated word of the query must appear in the text in order,
/// letters apart allowed, ignoring case. Runs together and starts of words (camel case humps too) score higher, gaps lower.
public enum Fuzzy {
    /// Higher is better; nil when some word doesn't match.
    public static func score(_ query: String, _ text: String) -> Int? {
        let original = Array(text)
        // Per character, so indices line up with `original` (lowercasing can change a string's length).
        let text = original.map { Character($0.lowercased().count == 1 ? $0.lowercased() : String($0)) }
        let starts = original.indices.map { index in
            index == 0 || !(original[index - 1].isLetter || original[index - 1].isNumber)
                || (original[index].isUppercase && original[index - 1].isLowercase)
        }
        var total = 0
        for word in query.lowercased().split(separator: " ") {
            guard let score = score(Array(word), text, starts) else { return nil }
            total += score
        }
        return total
    }

    private static func score(_ word: [Character], _ text: [Character], _ starts: [Bool]) -> Int? {
        // The best of the greedy matches starting at each place the first letter appears: one greedy pass from the
        // first would miss "gh" as a word start in "logging github".
        var best: Int?
        for start in text.indices where text[start] == word[0] {
            var score = 0, last = -2, at = start
            for letter in word {
                guard let found = text[at...].firstIndex(of: letter) else { return best }
                score += 16
                if found == last + 1 { score += 12 }
                if starts[found] { score += 10 }
                if last >= 0 { score -= min(found - last - 1, 8) }
                last = found
                at = found + 1
            }
            best = max(best ?? .min, score)
        }
        return best
    }

    /// The indices of `texts` that match, best first; equal scores keep their order (an empty query keeps all).
    public static func rank(_ query: String, _ texts: [String]) -> [Int] {
        guard query.contains(where: { $0 != " " }) else { return Array(texts.indices) }
        return texts.indices.compactMap { index in score(query, texts[index]).map { (index, $0) } }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
            .map(\.0)
    }

    /// `index` moved by `step`, wrapping at either end.
    public static func step(_ index: Int, by step: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return ((index + step) % count + count) % count
    }
}
