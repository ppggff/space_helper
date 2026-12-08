// Alignment scoring and backtrace adapted from fzf v0.74.0, src/algo/algo.go.
// https://github.com/junegunn/fzf/blob/v0.74.0/src/algo/algo.go
// Copyright (c) 2013-2026 Junegunn Choi. MIT license in Resources/fzf-LICENSE.txt.

enum FzfMatch {
    enum CharacterClass: Int {
        case whitespace, nonWord, delimiter, lower, upper, letter, number

        init(_ scalar: Unicode.Scalar) {
            if scalar.properties.isLowercase { self = .lower }
            else if scalar.properties.isUppercase { self = .upper }
            else if scalar.properties.numericType != nil { self = .number }
            else if scalar.properties.isAlphabetic { self = .letter }
            else if scalar.properties.isWhitespace { self = .whitespace }
            else if "/,:;|".unicodeScalars.contains(scalar) { self = .delimiter }
            else { self = .nonWord }
        }
    }

    private static let matchScore = 16
    private static let gapStart = -3
    private static let gapExtension = -1
    private static let boundary = 8
    private static let consecutiveBonus = 4

    private static func bonus(from previous: CharacterClass, to current: CharacterClass) -> Int {
        if current != .whitespace {
            switch previous {
            case .whitespace: return boundary + 2
            case .delimiter: return boundary + 1
            case .nonWord: return boundary
            default: break
            }
        }
        if (previous == .lower && current == .upper) || (previous != .number && current == .number) {
            return boundary + gapExtension
        }
        switch current {
        case .whitespace: return boundary + 2
        case .nonWord, .delimiter: return boundary
        default: return 0
        }
    }

    static func positions(in letters: [Unicode.Scalar], classes: [CharacterClass], query: [Unicode.Scalar]) -> [Int] {
        guard !query.isEmpty, query.count <= letters.count else { return [] }
        var first: [Int] = []
        var last = 0
        for index in letters.indices where letters[index] == query[min(first.count, query.count - 1)] {
            if first.count < query.count { first.append(index) }
            last = index
        }
        guard first.count == query.count, let start = first.first else { return [] }
        let width = last - start + 1
        // Bound temporary storage for very long names or search terms.
        guard query.count <= 100_000 / width else { return first }

        let bonuses = (start...last).map { index in
            bonus(from: index == 0 ? .whitespace : classes[index - 1], to: classes[index])
        }
        var scores = Array(repeating: 0, count: width * query.count)
        var runs = scores
        var bestScore = 0
        var bestColumn = 0
        var inGap = false
        for column in 0..<width {
            if letters[start + column] == query[0] {
                let score = matchScore + 2 * bonuses[column]
                scores[column] = score
                runs[column] = 1
                inGap = false
                if query.count == 1, score > bestScore {
                    bestScore = score
                    bestColumn = column
                    if bonuses[column] >= boundary { break }
                }
            } else {
                scores[column] = max(scores[column - 1] + (inGap ? gapExtension : gapStart), 0)
                inGap = true
            }
        }
        if query.count == 1 { return [start + bestColumn] }

        for row in 1..<query.count {
            let offset = row * width
            inGap = false
            for column in (first[row] - start)..<width {
                let cell = offset + column
                let gap = scores[cell - 1] + (inGap ? gapExtension : gapStart)
                var score = 0
                var run = 0
                if letters[start + column] == query[row] {
                    let diagonal = cell - width - 1
                    score = scores[diagonal] + matchScore
                    var extra = bonuses[column]
                    run = runs[diagonal] + 1
                    if run > 1 {
                        let firstBonus = bonuses[column - run + 1]
                        if extra >= boundary && extra > firstBonus { run = 1 }
                        else { extra = max(extra, consecutiveBonus, firstBonus) }
                    }
                    if score + extra < gap {
                        score += bonuses[column]
                        run = 0
                    } else { score += extra }
                }
                runs[cell] = run
                inGap = score < gap
                scores[cell] = max(score, gap, 0)
                if row == query.count - 1, scores[cell] > bestScore {
                    bestScore = scores[cell]
                    bestColumn = column
                }
            }
        }

        var row = query.count - 1
        var column = bestColumn
        var preferMatch = true
        var result: [Int] = []
        while column >= first[row] - start {
            let cell = row * width + column
            let diagonal = row > 0 ? scores[cell - width - 1] : 0
            let left = column > first[row] - start ? scores[cell - 1] : 0
            let score = scores[cell]
            if letters[start + column] == query[row], score > diagonal,
               score > left || (score == left && preferMatch) {
                result.append(start + column)
                if row == 0 { return result.reversed() }
                row -= 1
            }
            let next = cell + width + 1
            preferMatch = runs[cell] > 1 || (next < runs.count && runs[next] > 0)
            column -= 1
        }
        return first
    }
}
