#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# Use the actual payload on hosts without the iOS ActivityKit framework.
sed -e '/^import ActivityKit/d' -e 's/: ActivityAttributes {/{/' -e '/^@available/d' \
    Shared/HRMActivityAttributes.swift > "$tmp/Attributes.swift"
cat > "$tmp/main.swift" <<'SWIFT'
import Foundation
let old = HRMActivityAttributes.ContentState(bpm: 75, sensorContact: true,
                                            deviceName: "A", lastUpdate: Date())
var next = old
next.lastUpdate.addTimeInterval(1)
func check(_ seconds: TimeInterval, retry: Bool = false) {
    precondition(LiveCadence.interval(previous: old, next: next, retry: retry) == seconds)
}
precondition(LiveCadence.interval(previous: nil, next: next, retry: false) == 0)
check(14)
check(5, retry: true)
next.bpm = 80
check(2)
next = old
next.sensorContact = nil
check(2)
next = old
next.secondaryBPMs = [73]
check(2)
next = old
next.lowestBatteryPercent = 10
check(2)
next = old
next.deviceName = "B"
check(2)
let start = Date(timeIntervalSince1970: 1000)
let deadline = start.addingTimeInterval(LiveCadence.restartInterval)
func due(_ seconds: Double, active: Bool = true, retry: Double = 0) -> Bool {
    LiveCadence.restartDue(now: start.addingTimeInterval(seconds), deadline: deadline,
                           active: active, retryAfter: start.addingTimeInterval(retry))
}
precondition(!due(899.99))
precondition(due(900))
precondition(!due(1800, active: false))
precondition(due(1800))
precondition(!due(929, retry: 930))
precondition(due(930, retry: 930))
print("Live Activity cadence checks passed")
SWIFT
swiftc "$tmp/Attributes.swift" HRMRecorder/LiveCadence.swift "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
