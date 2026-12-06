import Foundation

/// The zoom values the Crown clicks through: round percents whose step grows with the
/// zoom, so every click changes it by roughly the same share in both directions
/// (2–4% below 100%, 2.5–6% above). 100–200% keeps the 5% steps the linear Crown had;
/// the step doubles with every doubling of zoom and halves below 100% (2%, then 1%
/// below 50%), so halving the zoom takes about as many clicks as doubling it.
/// Equal 5% steps below 100% made zooming out twice as fast as zooming in.
/// Free log2 steps gave equal shares but odd percents.
enum CanvasZoomStops {
    /// (first percent of the band, step) — each band runs to the next one's start.
    private static let bands: [(start: Int, step: Int)] = [
        (25, 1), (50, 2), (100, 5), (200, 10), (400, 20), (800, 50), (1600, 100), (3200, 200), (6400, 400), (12_800, 800), (25_600, 1600)
    ]
    static let maximumPercent = 51_200

    /// Crown position per stop: the 0.05 of the log2 Crown, whose turning felt right.
    static let crownStep = 0.05

    /// All stops as zoom factors, ascending: 0.25 … 512.
    static let all: [Double] = {
        var percents: [Int] = []
        for (index, band) in bands.enumerated() {
            let end = index + 1 < bands.count ? bands[index + 1].start : maximumPercent + band.step
            percents.append(contentsOf: stride(from: band.start, to: end, by: band.step))
        }
        return percents.filter { $0 <= maximumPercent }.map { Double($0) / 100 }
    }()

    /// The stops either side of 100% show as 100%: leaving it takes one extra click in
    /// either direction, whatever the step there.
    static let snapRange: ClosedRange<Double> = {
        let center = all.firstIndex(of: 1) ?? 0
        return all[max(0, center - 1)]...all[min(all.count - 1, center + 1)]
    }()

    /// The zoom the canvas shows for the Crown's stop.
    static func shown(_ crownZoom: Double) -> Double {
        snapRange.lowerBound - 0.000_1 <= crownZoom && crownZoom <= snapRange.upperBound + 0.000_1 ? 1 : crownZoom
    }

    /// Index of the stop nearest to `zoom` (by ratio).
    static func index(nearest zoom: Double) -> Int {
        guard zoom > 0 else { return 0 }
        var best = 0, bestDistance = Double.infinity
        for (index, stop) in all.enumerated() {
            let distance = abs(log(stop / zoom))
            if distance < bestDistance { best = index; bestDistance = distance }
        }
        return best
    }

    /// Index of the highest stop at or below `limit`.
    static func lastIndex(atMost limit: Double) -> Int {
        all.lastIndex { $0 <= limit + 0.000_1 } ?? 0
    }
}
