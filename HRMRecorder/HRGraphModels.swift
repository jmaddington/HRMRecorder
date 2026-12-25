import Foundation
import CoreGraphics

// AIDEV-NOTE: Pure, Foundation-only graph math ported from the jmdash HR chart (HRMRecorder-flq).
// No SwiftUI here — gap-splitting, summary math, and zoom/scroll clamping stay UI-independent.

/// Preset trailing windows for the history graph, anchored to "now" at query time.
enum HRGraphRange: String, CaseIterable, Identifiable {
    case hour1, hour6, hour24, day7, day30

    var id: String { rawValue }

    var label: String {
        switch self {
        case .hour1:  return "1H"
        case .hour6:  return "6H"
        case .hour24: return "24H"
        case .day7:   return "7D"
        case .day30:  return "30D"
        }
    }

    var windowSeconds: TimeInterval {
        switch self {
        case .hour1:  return 3600
        case .hour6:  return 6 * 3600
        case .hour24: return 24 * 3600
        case .day7:   return 7 * 24 * 3600
        case .day30:  return 30 * 24 * 3600
        }
    }

    /// Bucket width scaled for ~300 buckets per window — comfortably under
    /// `HRDatabase`'s defensive row cap and cheap for Swift Charts to render.
    var bucketSeconds: Double { windowSeconds / 300 }
}

/// Pure helpers over `HRDatabase.HRBucket` series.
enum HRGraphSeries {

    // AIDEV-NOTE: HRGRAPH-GAP01 — split the series into contiguous runs so the chart's line/band
    // BREAK at recording gaps instead of drawing a segment across them (which would invent HR data
    // that never happened — recording is session-based, so gaps are common). The DB only returns
    // buckets that contain data, so a gap is simply a jump in bucketIndex of more than 1.
    static func contiguousRuns(_ buckets: [HRDatabase.HRBucket]) -> [[HRDatabase.HRBucket]] {
        var runs: [[HRDatabase.HRBucket]] = []
        var current: [HRDatabase.HRBucket] = []
        for bucket in buckets {
            if let last = current.last, bucket.bucketIndex != last.bucketIndex + 1 {
                runs.append(current)
                current = []
            }
            current.append(bucket)
        }
        if !current.isEmpty { runs.append(current) }
        return runs
    }

    struct Summary: Equatable {
        let sampleCount: Int
        let minBPM: Int
        let avgBPM: Double
        let maxBPM: Int
    }

    /// Whole-window stats from the buckets alone (no extra query). The
    /// count-weighted average is exact because each bucket's avg is exact.
    static func summarize(_ buckets: [HRDatabase.HRBucket]) -> Summary? {
        var count = 0
        var weighted = 0.0
        var lo = Int.max
        var hi = Int.min
        for b in buckets {
            count += b.count
            weighted += b.avgBPM * Double(b.count)
            lo = min(lo, b.minBPM)
            hi = max(hi, b.maxBPM)
        }
        guard count > 0 else { return nil }
        return Summary(sampleCount: count, minBPM: lo,
                       avgBPM: weighted / Double(count), maxBPM: hi)
    }

    /// Buckets overlapping the viewport's visible window (all of them without a viewport).
    static func visible(_ buckets: [HRDatabase.HRBucket], in viewport: HRGraphViewport?,
                        bucketSeconds: Double) -> [HRDatabase.HRBucket] {
        guard let range = viewport?.visibleRange else { return buckets }
        return buckets.filter {
            $0.startDate < range.upperBound
                && $0.startDate.addingTimeInterval(bucketSeconds) > range.lowerBound
        }
    }

    /// Y-axis domain padded a little beyond the observed min/max so the line
    /// isn't flush against the plot edges. Falls back to a typical HR band
    /// when empty; a flat series (min == max) gets a fixed ±10 bpm window.
    static func yDomain(_ buckets: [HRDatabase.HRBucket]) -> ClosedRange<Double> {
        guard let low = buckets.map({ Double($0.minBPM) }).min(),
              let high = buckets.map({ Double($0.maxBPM) }).max() else {
            return 40...180
        }
        if high > low {
            let padding = Swift.max((high - low) * 0.1, 5)
            return (low - padding)...(high + padding)
        }
        return (low - 10)...(high + 10)
    }
}

/// X-axis ticks on round local times, for the visible window only (HRGRAPH-AXIS01).
enum HRGraphAxis {
    private static let minute = 60.0, hour = 3600.0, day = 86400.0
    private static let steps: [TimeInterval] = [
        15, 30, minute, 2 * minute, 5 * minute, 10 * minute, 15 * minute, 30 * minute,
        hour, 2 * hour, 3 * hour, 6 * hour, 12 * hour, day, 2 * day, 7 * day, 14 * day
    ]

    /// At most ~5 ticks on screen, plus one screen either side so a swipe has labels ready.
    static func ticks(around visible: ClosedRange<Date>, calendar: Calendar = .current) -> [Date] {
        let length = visible.upperBound.timeIntervalSince(visible.lowerBound)
        guard length > 0 else { return [] }
        let step = steps.first { length / $0 <= 5 } ?? (length / 5 / day).rounded(.up) * day
        let lo = visible.lowerBound.addingTimeInterval(-length)
        let hi = visible.upperBound.addingTimeInterval(length)

        // Walk local days so ticks land on local midnight/hours even across DST changes.
        var out: [Date] = []
        var dayStart = calendar.startOfDay(for: lo)
        let epoch = calendar.startOfDay(for: Date(timeIntervalSinceReferenceDate: 0))
        while dayStart <= hi {
            guard let next = calendar.date(byAdding: .day, value: 1, to: dayStart),
                  next > dayStart else { break }
            if step >= day {
                let index = calendar.dateComponents([.day], from: epoch, to: dayStart).day ?? 0
                if index % Int(step / day) == 0, dayStart >= lo { out.append(dayStart) }
            } else {
                let skipped = max(0, (lo.timeIntervalSince(dayStart) / step).rounded(.up))
                var tick = dayStart.addingTimeInterval(skipped * step)
                while tick < next, tick <= hi {
                    out.append(tick)
                    tick = tick.addingTimeInterval(step)
                }
            }
            dayStart = next
        }
        return out
    }
}

// AIDEV-NOTE: HRGRAPH-VP01 — slimmed port of jmdash's HRChartViewport: pure value type owning ONLY
// the visible X-window (a rendering concern over already-loaded buckets). Pinch changes
// `visibleLength`, scroll moves `scrollPosition` (leading edge). It never queries the DB itself — zoom
// shows buckets at their loaded resolution; HRHistoryGraphView pages more in (HRGRAPH-PAGE01). jmdash's reducer/identity machinery is NOT
// ported: HRMRecorder loads synchronously from local SQLite, so there is no stale-while-revalidate
// ordering problem — the caller simply resets on a range change and rebases on a live refresh.
struct HRGraphViewport: Equatable {
    /// Leading (earliest) edge of the scrollable data.
    let dataStart: Date
    /// Trailing (latest) edge of the scrollable data.
    let dataEnd: Date
    /// Zoom-in floor. Scales with bucket width so a pinch can never land on
    /// fewer than a handful of buckets (there is no finer data to show).
    let minVisibleLength: TimeInterval
    /// Zoom-out ceiling. The history graph scrolls over far more than it loads,
    /// so its window may never grow past the selected range.
    let maxVisibleLength: TimeInterval
    /// Width of the visible window in seconds.
    private(set) var visibleLength: TimeInterval
    /// Leading edge (Date) of the visible window.
    private(set) var scrollPosition: Date

    /// Tolerance for deciding the window's right edge is "at" the trailing
    /// edge — such a window keeps following new data after a live refresh.
    static let trailingEpsilon: TimeInterval = 1

    var fullLength: TimeInterval { max(0, dataEnd.timeIntervalSince(dataStart)) }
    var effectiveMaxLength: TimeInterval { min(maxVisibleLength, fullLength) }
    var effectiveMinLength: TimeInterval { min(minVisibleLength, effectiveMaxLength) }
    var visibleRange: ClosedRange<Date> {
        scrollPosition...scrollPosition.addingTimeInterval(visibleLength)
    }
    var isDegenerate: Bool { fullLength <= 0 }

    init(dataStart: Date, dataEnd: Date, minVisibleLength: TimeInterval,
         maxVisibleLength: TimeInterval = .infinity) {
        let lo = min(dataStart, dataEnd)
        let hi = max(dataStart, dataEnd)
        self.dataStart = lo
        self.dataEnd = hi
        self.minVisibleLength = max(1, minVisibleLength)
        self.maxVisibleLength = max(1, maxVisibleLength)
        // Open as wide as allowed, on the most recent data.
        let length = min(self.maxVisibleLength, hi.timeIntervalSince(lo))
        self.visibleLength = length
        self.scrollPosition = max(lo, hi.addingTimeInterval(-length))
    }

    /// Build from an ascending bucket series. Returns nil when there is
    /// nothing to scroll/zoom (fewer than 2 buckets, or zero span) so the
    /// caller can fall back to a fixed degenerate domain instead.
    init?(buckets: [HRDatabase.HRBucket], bucketSeconds: Double) {
        guard let lo = buckets.first?.startDate,
              let hi = buckets.last?.startDate, hi > lo else { return nil }
        // Buckets are plotted at their leading edge but cover a full width.
        self.init(dataStart: lo, dataEnd: hi.addingTimeInterval(bucketSeconds),
                  minVisibleLength: max(60, bucketSeconds * 8))
    }

    /// Scroll over the whole recorded extent, `range` at a time. Edges snap to
    /// bucket boundaries. Nil when everything recorded falls in one bucket.
    init?(first: Date, last: Date, range: HRGraphRange) {
        let width = range.bucketSeconds
        let lo = (first.timeIntervalSince1970 / width).rounded(.down)
        let hi = (last.timeIntervalSince1970 / width).rounded(.down)
        guard hi > lo else { return nil }
        self.init(dataStart: Date(timeIntervalSince1970: lo * width),
                  dataEnd: Date(timeIntervalSince1970: (hi + 1) * width),
                  minVisibleLength: max(60, width * 8),
                  maxVisibleLength: range.windowSeconds)
    }

    // AIDEV-NOTE: HRGRAPH-PAGE01 — the history graph loads only the visible window plus half a range
    // either side (~600 buckets max), so scrolling through years never grows memory.
    /// Bucket-aligned span to load around the visible window.
    func pageToLoad(for range: HRGraphRange) -> Range<Date> {
        let width = range.bucketSeconds
        let margin = range.windowSeconds / 2
        let lo = max(dataStart, visibleRange.lowerBound.addingTimeInterval(-margin))
        let hi = min(dataEnd, visibleRange.upperBound.addingTimeInterval(margin))
        let from = (lo.timeIntervalSince1970 / width).rounded(.down) * width
        let to = (hi.timeIntervalSince1970 / width).rounded(.up) * width
        return Date(timeIntervalSince1970: from)..<Date(timeIntervalSince1970: to)
    }

    /// Whether the window is closing in on the edge of the loaded page.
    func needsPage(beyond loaded: Range<Date>, for range: HRGraphRange) -> Bool {
        let lead = range.windowSeconds / 5
        let lo = max(dataStart, visibleRange.lowerBound.addingTimeInterval(-lead))
        let hi = min(dataEnd, visibleRange.upperBound.addingTimeInterval(lead))
        return lo < loaded.lowerBound || hi > loaded.upperBound
    }

    /// Pinch magnification: fingers apart (factor > 1) zoom IN => smaller
    /// window. `base` is the visible length captured at gesture start so a
    /// continuous pinch is relative, not compounding. Garbage factors/bases
    /// are ignored so a bad gesture can never poison `.chartXVisibleDomain`.
    mutating func applyMagnification(_ factor: CGFloat, base: TimeInterval) {
        guard fullLength > 0 else { return }
        guard factor.isFinite, factor > 0 else { return }
        guard base.isFinite, base > 0 else { return }
        setVisibleLengthAnchored(base / TimeInterval(factor))
    }

    /// Clamp-only length change (no anchoring). Used by `withUpdatedBounds`.
    mutating func setVisibleLength(_ length: TimeInterval) {
        guard fullLength > 0, length.isFinite, length > 0 else { return }
        visibleLength = length.clamped(to: effectiveMinLength...effectiveMaxLength)
        scrollPosition = clampScroll(scrollPosition)
    }

    /// Length change with a natural zoom anchor: if the old window sat at the
    /// trailing (most-recent) edge, keep its right edge pinned to `dataEnd`;
    /// otherwise preserve the window center (the user's point of interest).
    mutating func setVisibleLengthAnchored(_ length: TimeInterval) {
        guard fullLength > 0, length.isFinite, length > 0 else { return }
        let oldRightEdge = scrollPosition.addingTimeInterval(visibleLength)
        let wasTrailing = oldRightEdge >= dataEnd.addingTimeInterval(-Self.trailingEpsilon)
        let oldCenter = scrollPosition.addingTimeInterval(visibleLength / 2)
        let clamped = length.clamped(to: effectiveMinLength...effectiveMaxLength)
        visibleLength = clamped
        if wasTrailing {
            scrollPosition = clampScroll(dataEnd.addingTimeInterval(-clamped))
        } else {
            scrollPosition = clampScroll(oldCenter.addingTimeInterval(-clamped / 2))
        }
    }

    /// Clamp a proposed leading edge so the window never leaves the data:
    /// `[dataStart, dataEnd - visibleLength]`.
    func clampScroll(_ proposed: Date) -> Date {
        let maxStart = dataEnd.addingTimeInterval(-visibleLength)
        let upperBound = max(dataStart, maxStart)
        if proposed < dataStart { return dataStart }
        if proposed > upperBound { return upperBound }
        return proposed
    }

    mutating func setScrollPosition(_ proposed: Date) {
        scrollPosition = clampScroll(proposed)
    }

    // AIDEV-NOTE: HRGRAPH-VP02 — live-refresh rebase (port of jmdash withUpdatedBounds): re-home the
    // user's current zoom/scroll onto new data bounds. A trailing-pinned window keeps following the
    // newest samples; a window scrolled into history stays put. Prevents a 5 s refresh from yanking
    // a zoomed-in user back to full range.
    func withUpdatedBounds(dataStart newStart: Date, dataEnd newEnd: Date) -> HRGraphViewport {
        let oldRightEdge = scrollPosition.addingTimeInterval(visibleLength)
        let wasTrailing = oldRightEdge >= dataEnd.addingTimeInterval(-Self.trailingEpsilon)

        var rebased = HRGraphViewport(dataStart: newStart, dataEnd: newEnd,
                                      minVisibleLength: minVisibleLength,
                                      maxVisibleLength: maxVisibleLength)
        guard rebased.fullLength > 0 else { return rebased }

        rebased.setVisibleLength(visibleLength)
        if wasTrailing {
            rebased.setScrollPosition(rebased.dataEnd.addingTimeInterval(-rebased.visibleLength))
        } else {
            rebased.setScrollPosition(scrollPosition)
        }
        return rebased
    }
}

private extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        if self < range.lowerBound { return range.lowerBound }
        if self > range.upperBound { return range.upperBound }
        return self
    }
}
