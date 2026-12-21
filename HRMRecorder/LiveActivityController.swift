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

    private let startKey = "liveActivity.attached"
    private var restartAt = Date.distantFuture
    private var wakeup: Task<Void, Never>?

    func begin(id: String, start: Date, restoring: Bool = false) {
        session = (id, start)
        diagnostics.begin(restoring: restoring)
        if !restoring { UserDefaults.standard.removeObject(forKey: dismissalKey) }
        let saved = UserDefaults.standard.dictionary(forKey: startKey)
        if restoring, let existing = Live.activities.first(where: {
            abs($0.attributes.sessionStartedAt.timeIntervalSince(start)) < 1 &&
            ($0.activityState == .active || $0.activityState == .stale)
        }) {
            latest = existing.content.state
            let previous = saved?["activity"] as? String == existing.id ? saved?["start"] as? Date : nil
            attach(existing, started: previous ?? Date())
        } else if restoring, saved?["session"] as? String == id {
            // A swipe while the process was gone has no observer callback.
            UserDefaults.standard.set(id, forKey: dismissalKey)
            diagnostics.event("Previously attached activity missing • manual restart available")
        }
        reconcile()
    }

    // Samples and scene activation also check the deadline. This wakeup
    // covers a quiet strap while the app remains on screen.
    private func scheduleCheck(at deadline: Date) {
        wakeup?.cancel()
        wakeup = Task { @MainActor [weak self] in
            let delay = max(0, deadline.timeIntervalSinceNow)
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.reconcile()
        }
    }

    private func attach(_ live: Live, started: Date) {
        guard let session else { return }
        UserDefaults.standard.set(["session": session.id, "activity": live.id,
                                   "start": started] as [String: Any], forKey: startKey)
        restartAt = started.addingTimeInterval(LiveCadence.restartInterval)
        scheduleCheck(at: restartAt)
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
        wakeup?.cancel()
        wakeup = nil
        restartAt = .distantFuture
        UserDefaults.standard.removeObject(forKey: startKey)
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

    // Keep the current display and observers if the request fails.
    private func requestActivity(start: Date, reading: Reading, fresh: Bool,
                                 now: Date, scheduled: Bool) -> Bool {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            diagnostics.state = "Disabled"
            diagnostics.event("Live Activities disabled")
            return false
        }
        do {
            let replacement = try Live.request(attributes: .init(sessionStartedAt: start),
                                               content: content(reading), pushType: nil)
            if activity?.activityState == .dismissed {
                Task { await replacement.end(nil, dismissalPolicy: .immediate) }
                reconcile()
                return true
            }
            if activity != nil {
                diagnostics.event(scheduled ? "15-minute restart" : "Replacing stalled activity")
                retire()
            }
            submitted = fresh ? reading : nil
            attempted = fresh ? now : nil
            attach(replacement, started: now)
            return true
        } catch {
            if activity == nil { diagnostics.state = "Request failed" }
            diagnostics.event("Request failed • " + String(describing: (error as NSError).code))
            return false
        }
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
        let due = LiveCadence.restartDue(now: now, deadline: restartAt,
                                         active: active, retryAfter: retryAfter)
        var stalled = false
        if let live = activity, fresh {
            let lag = now.timeIntervalSince(live.content.state.lastUpdate)
            if lag >= 15, attempted != nil {
                if stalledSince == nil {
                    stalledSince = now
                    diagnostics.event("Activity content behind")
                }
            } else {
                stalledSince = nil
            }
            if let since = stalledSince {
                stalled = now.timeIntervalSince(since) >= 30
            }
        }
        if !active, activity == nil { diagnostics.state = "Awaiting foreground" }
        if active, now >= retryAfter, activity == nil || due || stalled {
            retryAfter = now.addingTimeInterval(30)
            if requestActivity(start: session.start, reading: reading, fresh: fresh,
                               now: now, scheduled: due) { return }
            if due { scheduleCheck(at: retryAfter) }
        }
        guard let live = activity, fresh else { return }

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
