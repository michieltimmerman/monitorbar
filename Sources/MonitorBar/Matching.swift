// Match points: brightness levels that look the same across the screens, as
// the user set them by eye. Each point holds the built-in display's level (the
// leader) and, for every other screen, the level that matched it. While
// following, a screen's level for any leader level is read off the line through
// its points.
//
// Nothing here knows about nits. Published brightness curves for monitors are
// rare and those of two screens seldom comparable; what the eye settled on is
// the measurement.
import Foundation

struct MatchPoint: Codable, Identifiable, Equatable {
    var id = UUID()
    /// The built-in display's level, 0 to 1.
    var leader: Double
    /// A screen's level by slot (`Matching.slot`): the screen and the control
    /// that was its brightness at the time. A screen that changes control (HDR
    /// switched on or off) needs points of its own for the other one, since
    /// the two controls are different scales.
    var levels: [String: Double]
}

enum Matching {
    /// Two points this close on the leader's scale are one point: saving again
    /// after a small correction replaces the first.
    static let sameLeader = 0.02

    static func slot(_ key: String, _ control: Control) -> String { "\(key):\(control.rawValue)" }

    /// The level for a slot at a leader level; nil when no point has the slot,
    /// in which case the screen is left alone.
    ///
    /// Between two points the line between them. Below the lowest point the
    /// line down to zero, so every screen reaches its dimmest together. Above
    /// the highest the last line carries on (with one point: the line from
    /// zero through it), which keeps the ratio the user last confirmed and
    /// never jumps to full.
    static func level(slot: String, leader: Double, points: [MatchPoint]) -> Double? {
        var known = points.compactMap { p in p.levels[slot].map { (x: p.leader, y: $0) } }
            .sorted { $0.x < $1.x }
        guard let first = known.first else { return nil }
        if first.x > 0 { known.insert((0, 0), at: 0) }
        guard known.count > 1 else { return clamp(first.y) }
        var a = known[known.count - 2], b = known[known.count - 1]
        for i in 1..<known.count where leader <= known[i].x {
            a = known[i - 1]
            b = known[i]
            break
        }
        guard b.x > a.x else { return clamp(b.y) }
        return clamp(a.y + (b.y - a.y) * (leader - a.x) / (b.x - a.x))
    }

    /// `points` with `point` added, replacing one at the same leader level.
    static func adding(_ point: MatchPoint, to points: [MatchPoint]) -> [MatchPoint] {
        var kept = points.filter { abs($0.leader - point.leader) > sameLeader }
        kept.append(point)
        return kept.sorted { $0.leader < $1.leader }
    }

    private static func clamp(_ v: Double) -> Double { min(1, max(0, v)) }
}
