import SwiftUI
import Charts

// AIDEV-NOTE: HR history graphs (HRMRecorder-flq), ported from the jmdash HR chart. Three mark
// layers per contiguous run: AreaMark min-max band, monotone LineMark of avg, PointMark per bucket.
// Data is ALWAYS pre-aggregated buckets from HRDatabase.bucketedSamples — raw samples are never
// materialized (memory-light hard constraint). iOS 17+ Swift Charts scrolling APIs are fine here:
// the app target is 18.6 (only the widget is 16.1).

// MARK: - Shared chart component

/// The chart + legend, shared by the history and per-session screens.
/// The parent owns the viewport/scroll state; this view owns only gestures.
struct HRGraphChart: View {
    let buckets: [HRDatabase.HRBucket]
    /// Bucket width the series was aggregated at (sizes the degenerate domain).
    let bucketSeconds: Double
    @Binding var viewport: HRGraphViewport?
    @Binding var scrollPositionDate: Date
    /// Time under the user's finger while they hold the chart; nil otherwise.
    @Binding var selectedDate: Date?
    /// Raw reading nearest a time, within a tolerance. Called off the main thread.
    let findReading: (Date, TimeInterval) -> HRDatabase.Reading?

    /// What the held finger is pointing at. `reading` is nil over a recording gap.
    private struct Inspection {
        let touched: Date
        let reading: HRDatabase.Reading?
    }
    @State private var inspection: Inspection?
    @State private var lookupInFlight = false

    // AIDEV-NOTE: HRGRAPH-PINCH01 — pinch base is @GestureState (jmdash FIX-B): captured on the
    // gesture's first frame, auto-reset by SwiftUI on end AND cancel, so a cancelled pinch can
    // never leave a stale base that skews the next one.
    @GestureState private var magnifyBase: TimeInterval?

    var body: some View {
        VStack(spacing: 12) {
            header
            chart
            legend
        }
        .padding(.vertical, 4)
        .onChange(of: selectedDate) { _, _ in inspect() }
    }

    /// Exact reading while the chart is held, otherwise the span on screen. Both
    /// are always laid out so the chart doesn't move under the finger.
    private var header: some View {
        ZStack(alignment: .leading) {
            headerLines(visibleSpanLabel, Text("Touch and hold for exact readings"))
                .opacity(inspection == nil ? 1 : 0)
                .accessibilityHidden(inspection != nil)
            headerLines(inspection?.reading.map { "\($0.bpm) bpm" } ?? "No reading",
                        Text(inspection?.reading?.date ?? inspection?.touched ?? .distantPast,
                             format: .dateTime.weekday().month().day().year().hour().minute().second()))
                .opacity(inspection == nil ? 0 : 1)
                .accessibilityHidden(inspection == nil)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("graphHeader")
    }

    private func headerLines(_ title: String, _ detail: Text) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.headline)
            detail
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(0.6)
    }

    private var visibleSpanLabel: String {
        let span = viewport?.visibleRange ?? degenerateXDomain
        return (span.lowerBound..<span.upperBound).formatted(date: .abbreviated, time: .shortened)
    }

    // AIDEV-NOTE: HRGRAPH-HOLD01 — plotted points are bucket averages, so the exact value comes from
    // the DB. One lookup at a time: drags coalesce to the newest position instead of queueing reads.
    private func inspect() {
        guard let target = selectedDate else {
            inspection = nil
            return
        }
        guard !lookupInFlight else { return }
        lookupInFlight = true
        let find = findReading
        // About a fingertip on screen, and never narrower than one plotted point.
        let tolerance = max(visibleDomainLength * 0.06, bucketSeconds)
        DispatchQueue.global(qos: .userInteractive).async {
            let reading = find(target, tolerance)
            DispatchQueue.main.async {
                lookupInFlight = false
                guard let latest = selectedDate else { return }
                inspection = Inspection(touched: target, reading: reading)
                if latest != target { inspect() }
            }
        }
    }

    private var chart: some View {
        // One series PER contiguous run: adjacent marks in a single series always connect, so
        // distinct series values are what makes the line/band break at recording gaps (HRGRAPH-GAP01).
        let runs = HRGraphSeries.contiguousRuns(buckets)
        return Chart {
            ForEach(Array(runs.enumerated()), id: \.offset) { runIndex, run in
                ForEach(run) { bucket in
                    AreaMark(
                        x: .value("Time", bucket.startDate),
                        yStart: .value("Min", bucket.minBPM),
                        yEnd: .value("Max", bucket.maxBPM),
                        series: .value("Run", "band-\(runIndex)")
                    )
                    .foregroundStyle(Color.red.opacity(0.15))
                }

                ForEach(run) { bucket in
                    LineMark(
                        x: .value("Time", bucket.startDate),
                        y: .value("Avg HR", bucket.avgBPM),
                        series: .value("Run", "line-\(runIndex)")
                    )
                    .foregroundStyle(.red)
                    .interpolationMethod(.monotone)
                }

                // AIDEV-NOTE: HRGRAPH-GAP02 — a one-bucket run (lone session flanked by gaps) has no
                // line segment; the point glyph guarantees every real reading stays visible.
                ForEach(run) { bucket in
                    PointMark(
                        x: .value("Time", bucket.startDate),
                        y: .value("Avg HR", bucket.avgBPM)
                    )
                    .foregroundStyle(.red)
                    .symbolSize(run.count == 1 ? 40 : 12)
                }
            }

            if let inspection {
                RuleMark(x: .value("Time", inspection.reading?.date ?? inspection.touched))
                    .foregroundStyle(Color.secondary)
                    .lineStyle(StrokeStyle(lineWidth: 1))
                if let reading = inspection.reading {
                    PointMark(
                        x: .value("Time", reading.date),
                        y: .value("Reading", Double(reading.bpm))
                    )
                    .foregroundStyle(Color.primary)
                    .symbolSize(70)
                }
            }
        }
        .chartYAxisLabel("bpm")
        // AIDEV-NOTE: HRGRAPH-AXIS01 — never use automatic X values here: Charts lays them out for the
        // WHOLE scrollable span (1H over 2 years = ~70k labels) and hangs the main thread.
        .chartXAxis {
            AxisMarks(values: HRGraphAxis.ticks(around: viewport?.visibleRange ?? degenerateXDomain)) { _ in
                AxisGridLine()
                AxisTick()
                AxisValueLabel(format: visibleDomainLength > 36 * 3600
                               ? .dateTime.month(.abbreviated).day()
                               : .dateTime.hour().minute())
            }
        }
        .chartYScale(domain: HRGraphSeries.yDomain(buckets))
        // Scrollable window only when there's something to scroll; the degenerate branch pins a
        // fixed domain around the lone bucket so it can never scroll out of view and render blank.
        .modifier(HRGraphViewportModifier(
            viewport: viewport,
            visibleLength: visibleDomainLength,
            degenerateDomain: degenerateXDomain,
            scrollPosition: $scrollPositionDate,
            magnifyGesture: magnifyGesture))
        .chartXSelection(value: $selectedDate)
        .frame(height: 300)
        .accessibilityIdentifier("hrChart")
        // The chart writes scrollPositionDate as the user drags; clamp it back into the data
        // bounds and, if clamping moved it, write the clamped value back (converges immediately).
        // AIDEV-NOTE: HRGRAPH-SCROLL01 — epsilon guard skips no-op viewport writes (echoes from
        // apply/magnify/clamp write-backs) so they can't recompute the chart body needlessly.
        .onChange(of: scrollPositionDate) { _, newValue in
            guard var vp = viewport else { return }
            let clamped = vp.clampScroll(newValue)
            if abs(clamped.timeIntervalSince(vp.scrollPosition)) > 0.001 {
                vp.setScrollPosition(clamped)
                viewport = vp
            }
            if clamped != newValue {
                scrollPositionDate = clamped
            }
        }
    }

    private var legend: some View {
        HStack(spacing: 16) {
            HStack(spacing: 4) {
                Rectangle()
                    .fill(Color.red)
                    .frame(width: 12, height: 2)
                Text("Average")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Red line: average heart rate")
            HStack(spacing: 4) {
                Rectangle()
                    .fill(Color.red.opacity(0.15))
                    .frame(width: 12, height: 12)
                Text("Min–max range")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Shaded band: minimum to maximum heart rate range")
            Spacer()
        }
    }

    /// `.chartXVisibleDomain` length; positive sentinel when unscrollable so
    /// Swift Charts never receives a zero/negative domain.
    private var visibleDomainLength: TimeInterval {
        if let vp = viewport, vp.visibleLength > 0 { return vp.visibleLength }
        return 24 * 3600
    }

    /// Fixed domain for the 0/1-bucket case, centered on the lone bucket and
    /// scaled to the bucket width so a short session isn't lost in a huge axis.
    private var degenerateXDomain: ClosedRange<Date> {
        let center = buckets.first?.startDate ?? Date()
        let half = max(bucketSeconds * 10, 60)
        return center.addingTimeInterval(-half)...center.addingTimeInterval(half)
    }

    /// Pinch-to-zoom over the loaded buckets (never re-queries; clamping lives
    /// in HRGraphViewport). First frame may read a nil base — fall back to the
    /// current length, which is exactly what would have been captured.
    private var magnifyGesture: some Gesture {
        MagnifyGesture()
            .updating($magnifyBase) { _, state, _ in
                if state == nil { state = viewport?.visibleLength }
            }
            .onChanged { value in
                guard var vp = viewport, !vp.isDegenerate else { return }
                let base = magnifyBase ?? vp.visibleLength
                vp.applyMagnification(value.magnification, base: base)
                viewport = vp
                scrollPositionDate = vp.scrollPosition
            }
    }
}

/// Two mutually exclusive X-axis branches (port of jmdash's modifier): a native scrollable window
/// with the pinch attached as `.simultaneousGesture` (so two-finger zoom and one-finger pan are
/// recognized independently), or a fixed domain when there is nothing to scroll.
private struct HRGraphViewportModifier<G: Gesture>: ViewModifier {
    let viewport: HRGraphViewport?
    let visibleLength: TimeInterval
    let degenerateDomain: ClosedRange<Date>
    @Binding var scrollPosition: Date
    let magnifyGesture: G

    func body(content: Content) -> some View {
        if let viewport {
            content
                // Explicit: the loaded buckets may cover only part of the scrollable span.
                .chartXScale(domain: viewport.dataStart...viewport.dataEnd)
                .chartScrollableAxes(.horizontal)
                .chartXVisibleDomain(length: visibleLength)
                .chartScrollPosition(x: $scrollPosition)
                .simultaneousGesture(magnifyGesture)
        } else {
            content
                .chartXScale(domain: degenerateDomain)
        }
    }
}

// MARK: - Summary card

/// Min / Avg / Max / Samples row computed from loaded buckets (no extra query).
/// Shows dashes when there is nothing to summarize.
struct HRGraphSummaryRow: View {
    let summary: HRGraphSeries.Summary?

    var body: some View {
        HStack(spacing: 12) {
            stat("Min", summary.map { "\($0.minBPM)" })
            stat("Avg", summary.map { String(format: "%.0f", $0.avgBPM) })
            stat("Max", summary.map { "\($0.maxBPM)" })
            stat("Samples", summary.map { "\($0.sampleCount)" })
        }
        .padding(.vertical, 4)
    }

    private func stat(_ title: String, _ value: String?) -> some View {
        VStack(spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value ?? "–")
                .font(.system(size: 18, weight: .semibold))
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - History graph (all sessions, scrollable)

/// Whole-history HR graph behind the "Graphs" link, spanning every session and
/// strap. The segmented range sets how much time fits on screen; it opens on the
/// most recent recording and scrolls back to the first.
struct HRHistoryGraphView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var hr: HeartRateManager
    @Environment(\.scenePhase) private var scenePhase

    @State private var range: HRGraphRange
    @State private var buckets: [HRDatabase.HRBucket] = []
    @State private var loadedBucketSeconds: Double = 1
    @State private var viewport: HRGraphViewport?
    @State private var scrollPositionDate = Date()
    @State private var selectedDate: Date?
    @State private var loadedOnce = false
    @State private var hasRecordings = false
    /// Span `buckets` was fetched for (HRGRAPH-PAGE01).
    @State private var loadedPage: Range<Date>?
    @State private var refreshTimer: Timer?
    @State private var loadGeneration = 0
    /// True while the newest-generation load is running; timer ticks skip
    /// instead of piling further reads onto the serial DB queue.
    @State private var loadInFlight = false
    /// Sticky reset intent: survives a reset load being superseded by an
    /// interleaved non-reset (timer) load, so the reset still applies.
    @State private var viewportNeedsReset = false
    /// Whether the screen is on screen (onAppear/onDisappear), so a scenePhase
    /// flip back to .active never resurrects the timer for a covered view.
    @State private var isVisible = false

    /// `initialRange` exists for the DEBUG screenshot flow (deterministic
    /// captures of each range); in-app navigation uses the default.
    init(initialRange: HRGraphRange = .hour24) {
        _range = State(initialValue: initialRange)
    }

    var body: some View {
        List {
            Section {
                Picker("Range", selection: $range) {
                    ForEach(HRGraphRange.allCases) { r in
                        Text(r.label).tag(r)
                    }
                }
                .pickerStyle(.segmented)
            }

            Section {
                if !hasRecordings {
                    if loadedOnce { emptyState }
                } else {
                    HRGraphChart(buckets: buckets,
                                 bucketSeconds: loadedBucketSeconds,
                                 viewport: $viewport,
                                 scrollPositionDate: $scrollPositionDate,
                                 selectedDate: $selectedDate,
                                 findReading: { [db = model.db] date, tolerance in
                                     db.nearestReading(to: date, within: tolerance, sessionID: nil)
                                 })
                }
            }

            if hasRecordings {
                Section("Summary") {
                    HRGraphSummaryRow(summary: HRGraphSeries.summarize(
                        HRGraphSeries.visible(buckets, in: viewport,
                                              bucketSeconds: loadedBucketSeconds)))
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Graphs")
        .onAppear {
            isVisible = true
            reload(resetViewport: !loadedOnce)
            startRefreshTimer()
        }
        .onDisappear {
            isVisible = false
            stopRefreshTimer()
        }
        // AIDEV-NOTE: HRGRAPH-BG01 — onDisappear does NOT fire on backgrounding, and this app stays
        // alive there (bluetooth-central); scenePhase must kill the timer or it polls for hours.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                guard isVisible else { return }
                reload(resetViewport: false)   // catch up on samples missed while backgrounded
                startRefreshTimer()
            } else {
                stopRefreshTimer()
            }
        }
        .onChange(of: range) { _, _ in reload(resetViewport: true) }
        .onChange(of: viewport) { _, _ in loadPageIfNeeded() }
        // One extra reload when recording toggles, so the final samples of a
        // just-stopped session (or the first of a new one) appear promptly.
        .onChange(of: hr.isRecording) { _, _ in reload(resetViewport: false) }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "chart.xyaxis.line")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text("No recordings yet")
                .font(.subheadline.weight(.medium))
            Text("Heart-rate graphs appear here after your first recording.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
    }

    // AIDEV-NOTE: HRGRAPH-LOAD01 — reads run off-main (HRDatabase serializes internally); a
    // generation token drops stale results if the range changes mid-flight. Insert path untouched.
    // AIDEV-NOTE: HRGRAPH-RESET01 — reset intent is sticky (viewportNeedsReset), not per-call: if a
    // timer load supersedes a reset load, the survivor still applies the reset (no stale-VP rebase).
    private func reload(resetViewport: Bool) {
        if resetViewport { viewportNeedsReset = true }
        loadGeneration += 1
        let generation = loadGeneration
        loadInFlight = true
        let db = model.db
        let selected = range
        let current = viewportNeedsReset ? nil : viewport
        DispatchQueue.global(qos: .userInitiated).async {
            var target: HRGraphViewport?
            var page: Range<Date>?
            var rows: [HRDatabase.HRBucket] = []
            let extent = db.sampleExtent()
            if let extent {
                let fresh = HRGraphViewport(first: extent.first, last: extent.last, range: selected)
                target = fresh.map { f in
                    // Keep the user's zoom/scroll; a window at the newest data follows it (HRGRAPH-VP02).
                    current?.withUpdatedBounds(dataStart: f.dataStart, dataEnd: f.dataEnd) ?? f
                }
                // No viewport means everything recorded sits in one bucket.
                let span = target?.pageToLoad(for: selected)
                    ?? extent.first..<extent.last.addingTimeInterval(1)
                rows = db.bucketedSamples(sessionID: nil, from: span.lowerBound, to: span.upperBound,
                                          bucketSeconds: selected.bucketSeconds)
                page = span
            }
            DispatchQueue.main.async {
                guard generation == loadGeneration else { return }
                loadInFlight = false
                hasRecordings = extent != nil
                buckets = rows
                loadedBucketSeconds = selected.bucketSeconds
                loadedPage = page
                apply(target, resetViewport: viewportNeedsReset)
                viewportNeedsReset = false
                loadedOnce = true
                loadPageIfNeeded()   // the user may have scrolled on during the read
            }
        }
    }

    private func loadPageIfNeeded() {
        guard !loadInFlight, let viewport, let loadedPage,
              viewport.needsPage(beyond: loadedPage, for: range) else { return }
        reload(resetViewport: false)
    }

    private func apply(_ target: HRGraphViewport?, resetViewport: Bool) {
        var next = target
        if !resetViewport, let live = viewport, let target {
            // Rebase the viewport as it is NOW, not as it was when the read started.
            next = live.withUpdatedBounds(dataStart: target.dataStart, dataEnd: target.dataEnd)
        }
        viewport = next
        // Writing an unchanged position would stop a scroll that is still coasting.
        if let next, abs(next.scrollPosition.timeIntervalSince(scrollPositionDate)) > 0.001 {
            scrollPositionDate = next.scrollPosition
        }
    }

    // AIDEV-NOTE: HRGRAPH-TICK01 — gentle 5 s refresh, only while this screen is visible AND the
    // scene is active AND a recording is on; ticks skip while a load is in flight (no queue pile-up)
    // or while the user holds the chart (the data must not slide under the finger).
    private func startRefreshTimer() {
        stopRefreshTimer()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
            guard hr.isRecording, !loadInFlight, selectedDate == nil else { return }
            reload(resetViewport: false)
        }
    }

    private func stopRefreshTimer() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }
}

// MARK: - Per-session graph

extension HRDatabase.SessionInfo {
    /// Prefer recorded sensor identity over the advertised BLE name.
    var sensorLabel: String? {
        let identity = [manufacturer, model].compactMap { $0 }.joined(separator: " ")
        if !identity.isEmpty {
            return bodyLocation.map { "\(identity) (\($0))" } ?? identity
        }
        return deviceName
    }
}

/// Detail screen for one recorded session: metadata, the graph over the
/// session's own span, summary stats, and the session CSV export.
struct SessionGraphView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var hr: HeartRateManager
    @Environment(\.scenePhase) private var scenePhase

    /// Starts as the caller's snapshot; re-fetched once when the recording
    /// stops so `endedAt` lands and the duration freezes (HRGRAPH-END01).
    @State private var session: HRDatabase.SessionInfo

    @State private var buckets: [HRDatabase.HRBucket] = []
    @State private var loadedBucketSeconds: Double = 1
    @State private var viewport: HRGraphViewport?
    @State private var scrollPositionDate = Date()
    @State private var selectedDate: Date?
    @State private var loadedOnce = false
    @State private var shareURL: URL?
    @State private var refreshTimer: Timer?
    @State private var loadGeneration = 0
    /// True while the newest-generation load is running; timer ticks skip
    /// instead of piling further reads onto the serial DB queue.
    @State private var loadInFlight = false
    /// Whether the screen is on screen (onAppear/onDisappear), so a scenePhase
    /// flip back to .active never resurrects the timer for a covered view.
    @State private var isVisible = false

    init(session: HRDatabase.SessionInfo) {
        _session = State(initialValue: session)
    }

    /// This screen was opened on the session currently being recorded.
    /// When the recording flag flips false, `.onChange` below runs one final
    /// reload (the last ≤5 s of samples) and re-fetches the session row so
    /// `endedAt` is set and the displayed duration stops counting.
    private var isActive: Bool {
        session.endedAt == nil && hr.isRecording && hr.activeSessionID == session.id
    }

    var body: some View {
        List {
            Section("Session") {
                LabeledContent("Started") {
                    Text(session.startedAt,
                         format: .dateTime.year().month().day().hour().minute())
                }
                LabeledContent(isActive ? "Elapsed" : "Duration", value: durationString)
                if let sensor = session.sensorLabel {
                    LabeledContent("Sensor", value: sensor)
                }
                if isActive {
                    Label("Recording", systemImage: "record.circle")
                        .foregroundStyle(.red)
                }
            }

            Section {
                if buckets.isEmpty {
                    if loadedOnce {
                        Text("No samples in this session")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 24)
                    }
                } else {
                    HRGraphChart(buckets: buckets,
                                 bucketSeconds: loadedBucketSeconds,
                                 viewport: $viewport,
                                 scrollPositionDate: $scrollPositionDate,
                                 selectedDate: $selectedDate,
                                 findReading: { [db = model.db, id = session.id] date, tolerance in
                                     db.nearestReading(to: date, within: tolerance, sessionID: id)
                                 })
                }
            }

            if let summary = HRGraphSeries.summarize(buckets) {
                Section("Summary") {
                    HRGraphSummaryRow(summary: summary)
                }
            }

            Section {
                Button {
                    shareURL = model.db.exportCSV(sessionID: session.id)
                } label: {
                    Label("Export Session as CSV", systemImage: "square.and.arrow.up")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(session.startedAt.formatted(date: .abbreviated, time: .shortened))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $shareURL) { url in
            ShareSheet(items: [url])
        }
        .onAppear {
            isVisible = true
            reload(resetViewport: !loadedOnce)
            startRefreshTimer()
        }
        .onDisappear {
            isVisible = false
            stopRefreshTimer()
        }
        // Same scenePhase contract as HRGRAPH-BG01: no polling while backgrounded.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                guard isVisible else { return }
                if session.endedAt == nil { reload(resetViewport: false) }
                startRefreshTimer()
            } else {
                stopRefreshTimer()
            }
        }
        // AIDEV-NOTE: HRGRAPH-END01 — recording stopped: one final reload catches the last ≤5 s of
        // samples, the row re-fetch sets endedAt so durationString stops tracking Date(), and the
        // refresh timer stops (its ticks would be pure no-ops once the session has ended).
        .onChange(of: hr.isRecording) { _, recording in
            guard !recording, session.endedAt == nil else { return }
            reload(resetViewport: false)
            refreshSessionRow()
            stopRefreshTimer()
        }
    }

    /// Re-fetch this session's row off-main (DB reads are `queue.sync`) and
    /// swap the snapshot, freezing `endedAt`/duration once recording stops.
    /// If the row was deleted while this screen is open, freeze the local
    /// copy instead so the Duration row stops advancing from Date().
    private func refreshSessionRow() {
        let db = model.db
        let id = session.id
        DispatchQueue.global(qos: .userInitiated).async {
            let updated = db.session(id: id)
            DispatchQueue.main.async {
                if let updated {
                    session = updated
                } else if session.endedAt == nil {
                    session.endedAt = Date()
                }
            }
        }
    }

    private var durationString: String {
        let end = session.endedAt ?? Date()
        let s = max(0, Int(end.timeIntervalSince(session.startedAt)))
        return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
    }

    private func reload(resetViewport: Bool) {
        loadGeneration += 1
        let generation = loadGeneration
        loadInFlight = true
        // AIDEV-NOTE: HRGRAPH-STATE01 — capture every @State value on main BEFORE dispatching;
        // refreshSessionRow can swap `session` concurrently and @State must never be read off-main.
        let db = model.db
        let sessionID = session.id
        let from = session.startedAt
        // +1 s slop on the exclusive upper bound so a sample stamped exactly
        // at ended_at can't be dropped; active sessions read up to now.
        let to = session.endedAt.map { $0.addingTimeInterval(1) } ?? Date()
        let duration = max(1, to.timeIntervalSince(from))
        // ≤ ~400 buckets; short sessions approach raw 1 Hz (width floor is 1 s).
        let width = max(1.0, duration / 400.0)
        DispatchQueue.global(qos: .userInitiated).async {
            let rows = db.bucketedSamples(sessionID: sessionID, from: from, to: to,
                                          bucketSeconds: width)
            DispatchQueue.main.async {
                guard generation == loadGeneration else { return }
                loadInFlight = false
                apply(rows, bucketSeconds: width, resetViewport: resetViewport)
                loadedOnce = true
            }
        }
    }

    private func apply(_ rows: [HRDatabase.HRBucket],
                       bucketSeconds: Double,
                       resetViewport: Bool) {
        buckets = rows
        loadedBucketSeconds = bucketSeconds
        let fresh = HRGraphViewport(buckets: rows, bucketSeconds: bucketSeconds)
        if !resetViewport, let current = viewport, let fresh = fresh {
            let rebased = current.withUpdatedBounds(dataStart: fresh.dataStart,
                                                    dataEnd: fresh.dataEnd)
            viewport = rebased
            scrollPositionDate = rebased.scrollPosition
        } else {
            viewport = fresh
            if let vp = fresh { scrollPositionDate = vp.scrollPosition }
        }
    }

    // Same cadence contract as HRGRAPH-TICK01; additionally gated on this
    // being the active session, so viewing an old session costs nothing.
    private func startRefreshTimer() {
        stopRefreshTimer()
        guard session.endedAt == nil else { return }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
            guard isActive, !loadInFlight, selectedDate == nil else { return }
            reload(resetViewport: false)
        }
    }

    private func stopRefreshTimer() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }
}
