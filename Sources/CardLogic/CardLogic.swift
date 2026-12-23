// Derived in part from op-why (MIT, see LICENSES/op-why.txt).
import CoreGraphics

/// Attaches one card to the first new prompt that can only belong to this request.
public struct PromptTracker {
    public enum Sight: Equatable {
        case nothing
        case prompt(CGRect)
        /// A prompt appeared, but it could belong to someone else. The card stays hidden for good.
        case unclear
    }

    private let initial: Set<Int>
    private var selected: Int?
    private var isUnclear = false

    /// Windows that were already open can never be attributed to this request.
    public init(initial: Set<Int>) { self.initial = initial }

    public mutating func look(at visible: [Int: CGRect], hasCompetitor: () -> Bool) -> Sight {
        if isUnclear { return .unclear }
        guard let fresh = visible.keys.filter({ !initial.contains($0) }).min() else { return .nothing }
        guard visible.count == 1, !hasCompetitor() else {
            isUnclear = true
            return .unclear
        }
        if selected == nil { selected = fresh }
        return selected == fresh ? visible[fresh].map(Sight.prompt) ?? .nothing : .nothing
    }
}

/// Below, above, right or left of the prompt. Nil when the card would cover it or leave the screen.
public func placement(near box: CGRect, in area: CGRect, size: CGSize) -> CGRect? {
    let x = min(max(area.minX, box.midX - size.width / 2), area.maxX - size.width)
    let y = min(max(area.minY, box.maxY - size.height), area.maxY - size.height)
    return [CGPoint(x: x, y: box.minY - size.height - 10), CGPoint(x: x, y: box.maxY + 10),
            CGPoint(x: box.maxX + 10, y: y), CGPoint(x: box.minX - size.width - 10, y: y)]
        .map { CGRect(origin: $0, size: size).integral }
        .first { area.contains($0) && !box.intersects($0) }
}
