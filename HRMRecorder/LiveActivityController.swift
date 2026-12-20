import ActivityKit
import UIKit

/// HeartRateManager delivers samples on the main queue. Keep observer callbacks
/// on that queue too, and ignore late events from a previous activity.
final class LiveActivityController {
    typealias Live = Activity<HRMActivityAttributes>
    typealias Reading = HRMActivityAttributes.ContentState
    let diagnostics = LiveDiagnostics()
    private var activity: Live?
    private var session: (id: String, start: Date)?
    private var latest: Reading?
    private var submitted: Reading?
    private var attempted: Date?
    private var pending: Task<Void, Never>?
    private var observers: [Task<Void, Never>] = []
    private var retryAfter = Date.distantPast
    private var stalledSince: Date?
    private let dismissalKey = "liveActivity.dismissedSession"

    func begin(id: String, start: Date, restoring: Bool = false) {
        session = (id, start)
        diagnostics.begin(restoring: restoring)
        if !restoring { UserDefaults.standard.removeObject(forKey: dismissalKey) }
        if restoring, let existing = Live.activities.first(where: {
            abs($0.attributes.sessionStartedAt.timeIntervalSince(start)) < 1 &&
            ($0.activityState == .active || $0.activityState == .stale)
        }) {
            latest = existing.content.state
            attach(existing)
        }
        reconcile()
    }

    private func attach(_ live: Live) {
        activity = live
        diagnostics.state = String(describing: live.activityState)
        diagnostics.event("Attached • " + diagnostics.state)
        observers = [
            Task { @MainActor [weak self] in
                for await state in live.activityStateUpdates {
                    guard !Task.isCancelled, let self, self.activity?.id == live.id else { return }
                    self.diagnostics.state = String(describing: state)
                    self.diagnostics.event("State • " + self.diagnostics.state)
                    self.reconcile()
                }
            },
            Task { @MainActor [weak self] in
                for await content in live.contentUpdates {
                    guard !Task.isCancelled, let self, self.activity?.id == live.id else { return }
                    self.diagnostics.observed = content.state.lastUpdate == .distantPast ? nil : content.state.lastUpdate
                    self.diagnostics.event("Content observed", flush: false)
                }
            }
        ]
    }

    private func detach() {
        observers.forEach { $0.cancel() }
        observers.removeAll()
        pending?.cancel()
        pending = nil
        activity = nil
        submitted = nil
        attempted = nil
        stalledSince = nil
    }

    private func retire() {
        guard let live = activity else { return }
        detach()
        Task { await live.end(nil, dismissalPolicy: .immediate) }
    }

    func end() {
        retire()
        session = nil
        latest = nil
        retryAfter = .distantPast
        diagnostics.state = "Stopped"
        diagnostics.event("Recording stopped")
    }

    func restart() {
        guard session != nil else { return }
        UserDefaults.standard.removeObject(forKey: dismissalKey)
        retire()
        retryAfter = .distantPast
        diagnostics.event("Manual restart")
        reconcile()
    }

    func update(_ reading: Reading) {
        latest = reading
        reconcile()
    }

    private func content(_ reading: Reading) -> ActivityContent<Reading> {
        let deadline = reading.lastUpdate == .distantPast ? nil : reading.lastUpdate.addingTimeInterval(15)
        return ActivityContent(state: reading, staleDate: deadline)
    }

    /// Called on samples, foreground transitions and lifecycle changes.
    func reconcile(foreground: Bool = false) {
        guard let session else { return }
        let now = Date()
        if let live = activity {
            switch live.activityState {
            case .dismissed:
                UserDefaults.standard.set(session.id, forKey: dismissalKey)
                detach()
                diagnostics.state = "Dismissed"
                diagnostics.event("Dismissed • manual restart available")
                return
            case .ended:
                detach()
                diagnostics.state = "Ended"
                diagnostics.event("Activity ended")
            default: break
            }
        }
        guard UserDefaults.standard.string(forKey: dismissalKey) != session.id else {
            diagnostics.state = "Dismissed"
            return
        }
        // Request while we still have foreground time, even if the first
        // strap notification arrives after lock. Never invent a sample time.
        let current = latest.flatMap { now.timeIntervalSince($0.lastUpdate) < 15 ? $0 : nil }
        let fresh = current != nil
        let reading = current ?? Reading(bpm: 0, sensorContact: nil,
                                               deviceName: "Heart-Rate Strap", lastUpdate: .distantPast)
        let active = UIApplication.shared.applicationState == .active
        if let live = activity {
            guard fresh else { return }
            // A returned update isn't proof that the widget rendered it.
            // Only replace after sustained content lag with fresh BLE data.
            let lag = now.timeIntervalSince(live.content.state.lastUpdate)
            if lag >= 15, attempted != nil {
                if stalledSince == nil {
                    stalledSince = now
                    diagnostics.event("Activity content behind")
                }
            } else {
                stalledSince = nil
            }
            if let since = stalledSince, now.timeIntervalSince(since) >= 30,
               active, now >= retryAfter {
                diagnostics.event("Replacing stalled activity")
                retire()
            }
        }
        guard let live = activity else {
            guard active else { diagnostics.state = "Awaiting foreground"; return }
            guard now >= retryAfter else { return }
            retryAfter = now.addingTimeInterval(30)
            guard ActivityAuthorizationInfo().areActivitiesEnabled else {
                diagnostics.state = "Disabled"
                diagnostics.event("Live Activities disabled")
                return
            }
            do {
                let live = try Live.request(attributes: .init(sessionStartedAt: session.start),
                                            content: content(reading), pushType: nil)
                submitted = fresh ? reading : nil
                attempted = fresh ? now : nil
                attach(live)
            } catch {
                diagnostics.state = "Request failed"
                diagnostics.event("Request failed • " + String(describing: (error as NSError).code))
            }
            return
        }

        let elapsed = now.timeIntervalSince(attempted ?? .distantPast)
        let interval = LiveCadence.interval(previous: submitted, next: reading,
                                            retry: stalledSince != nil)
        guard foreground || elapsed >= interval else { return }
        if pending != nil {
            guard elapsed >= 15 else { return }
            pending?.cancel()
            diagnostics.event("Retrying timed-out update")
        }
        submitted = reading
        attempted = now
        diagnostics.attempt(now)
        let payload = content(reading)
        pending = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            await live.update(payload)
            guard !Task.isCancelled, let self, self.activity?.id == live.id else { return }
            self.pending = nil
            self.diagnostics.completed = Date()
            self.diagnostics.event("Update returned", flush: false)
        }
    }
}
