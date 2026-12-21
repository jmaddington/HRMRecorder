import SwiftUI
import UIKit

/// Main-queue snapshots. Persist a bounded history without names, IDs or BPM.
/// Batch high-frequency events so sampling never requires a disk write.
final class LiveDiagnostics: NSObject {
    struct Entry: Codable {
        let date: Date
        let message: String
    }
    private struct Snapshot: Codable {
        var entries: [Entry] = []
        var sensor: Date?
        var saved: Date?
        var attempted: Date?
        var completed: Date?
        var observed: Date?
        var warning: Date?
    }
    private let key = "liveActivity.diagnostics.v1"
    private var snapshot = Snapshot()
    private var lastFlush = Date.distantPast
    private var attempts: [Date] = []
    var state = "Idle"
    var sensor: Date? {
        get { snapshot.sensor }
        set { snapshot.sensor = newValue }
    }
    var saved: Date? {
        get { snapshot.saved }
        set { snapshot.saved = newValue }
    }
    var completed: Date? {
        get { snapshot.completed }
        set { snapshot.completed = newValue }
    }
    var observed: Date? {
        get { snapshot.observed }
        set { snapshot.observed = newValue }
    }
    var attempted: Date? { snapshot.attempted }
    var warning: Date? { snapshot.warning }
    var entries: [Entry] { snapshot.entries }
    var recentCount: Int { attempts.filter { $0.timeIntervalSinceNow > -3600 }.count }

    override init() {
        super.init()
        if let data = UserDefaults.standard.data(forKey: key),
           let prior = try? JSONDecoder().decode(Snapshot.self, from: data) {
            snapshot = prior
        }
        NotificationCenter.default.addObserver(self, selector: #selector(memoryWarning),
            name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(persist),
            name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    func begin(restoring: Bool) {
        if !restoring {
            snapshot = Snapshot(entries: snapshot.entries, warning: snapshot.warning)
            attempts.removeAll()
        }
        event(restoring ? "Recording restored" : "Recording started")
    }

    func attempt(_ date: Date) {
        attempts.removeAll { date.timeIntervalSince($0) >= 3600 }
        attempts.append(date)
        snapshot.attempted = date
        event("Update submitted", flush: false)
    }

    @objc private func memoryWarning() {
        snapshot.warning = Date()
        event("App memory warning")
    }

    func event(_ message: String, flush: Bool = true) {
        snapshot.entries.append(Entry(date: Date(), message: message))
        if snapshot.entries.count > 200 { snapshot.entries.removeFirst() }
        if flush || lastFlush.timeIntervalSinceNow <= -15 { persist() }
    }

    @objc private func persist() {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        UserDefaults.standard.set(data, forKey: key)
        lastFlush = Date()
    }
}

struct LiveDiagnosticsView: View {
    let log: LiveDiagnostics

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { tick in
            List {
                Section("Recording") {
                    row("Sensor sample", log.sensor, tick.date)
                    row("SQLite write", log.saved, tick.date)
                    row("App memory warning", log.warning, tick.date)
                }
                Section {
                    LabeledContent("State", value: log.state)
                    row("Submitted", log.attempted, tick.date)
                    row("Returned", log.completed, tick.date)
                    row("Observed sample", log.observed, tick.date)
                    LabeledContent("Updates in last hour", value: String(log.recentCount))
                } header: {
                    Text("ActivityKit")
                } footer: {
                    Text("Observed sample shows the reading time reported by ActivityKit. iOS does not confirm display. Counts cover this recording since app launch.")
                }
                Section("Recent events") {
                    ForEach(Array(log.entries.reversed().enumerated()), id: \.offset) { _, entry in
                        HStack {
                            Text(entry.date, format: .dateTime.hour().minute().second())
                                .monospacedDigit().foregroundStyle(.secondary)
                            Text(entry.message)
                        }.font(.caption)
                    }
                }
            }
        }
        .navigationTitle("Live Activity Diagnostics")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ label: String, _ date: Date?, _ now: Date) -> some View {
        LabeledContent(label) {
            if let date {
                Text("\(max(0, Int(now.timeIntervalSince(date)))) s ago").monospacedDigit()
            } else {
                Text("—")
            }
        }
    }
}
