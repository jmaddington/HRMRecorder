import Foundation

enum LiveCadence {
    static func interval(previous: HRMActivityAttributes.ContentState?,
                         next: HRMActivityAttributes.ContentState,
                         retry: Bool) -> TimeInterval {
        guard var previous else { return 0 }
        if retry { return 5 }
        previous.lastUpdate = next.lastUpdate
        // Leave a little room for BLE jitter before the 15-second stale date.
        return previous == next ? 14 : 2
    }
}
