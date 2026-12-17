import Foundation

/// How large the cockpit is drawn. One row of cards at full size is wider than
/// a laptop screen once there are four, so type and cards shrink together, and
/// only as far as it takes to fit.
public enum PanelLayout {
    /// Burn Bar's sizes were tuned for a Linux bar at arm's length and read
    /// small on a Mac, so this is the size whenever there is room.
    public static let fullScale = 1.25
    /// Below this the small print stops being readable.
    public static let minScale = 0.85
    /// A card's width at scale 1.
    public static let card = 330.0
    public static let gap = 12.0
    public static let padding = 14.0
    /// The popover's own edge, and a little air on both sides.
    static let margin = 32.0

    public static func width(lanes: Int, scale: Double) -> Double {
        let n = Double(max(1, lanes))
        return n * (card * scale).rounded() + (n - 1) * gap + 2 * padding
    }

    public static func scale(lanes: Int, screenWidth: Double?) -> Double {
        guard let screenWidth else { return fullScale }
        let n = Double(max(1, lanes))
        // Whole points per card, so rounding cannot push the row back over the edge.
        let perCard = ((screenWidth - margin - 2 * padding - (n - 1) * gap) / n).rounded(.down)
        return min(fullScale, max(minScale, perCard / card))
    }
}
