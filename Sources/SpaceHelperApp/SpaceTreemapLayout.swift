import CoreGraphics

enum SpaceTreemapLayout {
    /// Splits along the longer edge and keeps each rectangle proportional to its positive weight.
    static func rectangles(for weights: [Double], in bounds: CGRect) -> [CGRect] {
        var rectangles = Array(repeating: CGRect.zero, count: weights.count)
        func place(_ range: Range<Int>, in bounds: CGRect) {
            guard let first = range.first else { return }
            guard range.count > 1 else {
                rectangles[first] = bounds
                return
            }

            let half = weights[range].reduce(0, +) / 2
            var split = first + 1
            var leadingWeight = weights[first]
            while split < range.upperBound - 1 && leadingWeight + weights[split] / 2 < half {
                leadingWeight += weights[split]
                split += 1
            }
            let trailing = split..<range.upperBound
            let ratio = leadingWeight / (leadingWeight + weights[trailing].reduce(0, +))
            let horizontal = bounds.width >= bounds.height
            let (leadingBounds, trailingBounds) = bounds.divided(
                atDistance: ratio * (horizontal ? bounds.width : bounds.height),
                from: horizontal ? .minXEdge : .minYEdge
            )
            place(first..<split, in: leadingBounds)
            place(trailing, in: trailingBounds)
        }

        place(weights.indices, in: bounds)
        return rectangles
    }
}
