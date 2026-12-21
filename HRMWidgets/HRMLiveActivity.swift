import ActivityKit
import SwiftUI
import WidgetKit

/// The `HRMWidgets` app-extension entry point. ActivityKit renders these views
/// using `ContentState` the app pushes through `LiveActivityController`; the
/// extension never reads heart-rate data itself.
///
/// No availability annotations are needed: the extension target deploys to
/// iOS 16.1, exactly the floor for `ActivityConfiguration` / `DynamicIsland`,
/// so every symbol here is available without a guard.
@main
struct HRMWidgetsBundle: WidgetBundle {
    var body: some Widget {
        HRMLiveActivity()
    }
}

struct HRMLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: HRMActivityAttributes.self) { context in
            // Force a dark canvas with explicitly light foregrounds so the
            // lock screen can never end up dark-on-dark (the system's
            // light-mode `.secondary` over a tinted-dark background was the
            // failure mode this guards against). `Color.black` is opaque to
            // give a fully predictable backdrop, and the inner view uses
            // explicit white tones rather than `.primary`/`.secondary`.
            LockScreenHRView(context: context)
                .activityBackgroundTint(Color.black)
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(displayBPM(context), systemImage: "heart.fill")
                        .opacity(context.isStale ? 0.45 : 1)
                        .font(.title2.bold().monospacedDigit())
                        .foregroundStyle(.red)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(context.attributes.sessionStartedAt, style: .timer)
                        .font(.title3.monospacedDigit())
                        .foregroundStyle(Color.white.opacity(0.75))
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 64)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 3) {
                        Freshness(context: context)
                        HStack(spacing: 6) {
                            Image(systemName: "sensor.tag.radiowaves.forward")
                            Text(context.state.deviceName).lineLimit(1)
                            if !context.isStale, let extra = secondarySummary(context.state.secondaryBPMs) {
                                Text(extra).monospacedDigit()
                            }
                            Spacer()
                            batteryBadge(context.state.lowestBatteryPercent)
                            contactBadge(context.state.sensorContact)
                        }
                        .font(.caption)
                        .foregroundStyle(Color.white.opacity(0.75))
                    }
                }
            } compactLeading: {
                Image(systemName: "heart.fill").foregroundStyle(.red)
            } compactTrailing: {
                Text(context.isStale ? "—" : displayBPM(context))
                    .monospacedDigit()
                    .foregroundStyle(.white)
            } minimal: {
                Text(context.isStale ? "—" : displayBPM(context)).monospacedDigit().foregroundStyle(.red)
            }
            .keylineTint(.red)
        }
    }

    @ViewBuilder
    private func contactBadge(_ contact: Bool?) -> some View {
        if let contact {
            Label(contact ? "Contact OK" : "Poor contact",
                   systemImage: contact ? "checkmark.circle" : "exclamationmark.triangle")
                .foregroundStyle(contact ? .green : .orange)
        }
    }

    @ViewBuilder
    fileprivate func batteryBadge(_ percent: Int?) -> some View {
        if let pct = percent {
            Label("\(pct)%", systemImage: batteryIconName(pct))
                .foregroundStyle(batteryColor(pct))
                .monospacedDigit()
        }
    }
}

private func displayBPM(_ context: ActivityViewContext<HRMActivityAttributes>) -> String {
    context.state.lastUpdate == .distantPast ? "—" : String(context.state.bpm)
}

private struct Freshness: View {
    let context: ActivityViewContext<HRMActivityAttributes>

    var body: some View {
        HStack(spacing: 4) {
            if context.state.lastUpdate == .distantPast {
                Text("Waiting for sensor")
            } else {
                Text(context.isStale ? "Stale • last reading" : "Updated")
                Text(context.state.lastUpdate, format: .dateTime.hour().minute().second())
                if context.isStale {
                    Text("• age")
                    Text(context.state.lastUpdate, style: .timer)
                }
            }
            Spacer(minLength: 0)
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(context.isStale ? Color.orange : Color.white.opacity(0.75))
        .lineLimit(1)
    }
}

/// Lock-screen / banner presentation. Foreground tones are explicit white
/// shades (not `.primary`/`.secondary`) so the always-dark background tint
/// can never resolve to dark-on-dark when the user is in light mode.
struct LockScreenHRView: View {
    let context: ActivityViewContext<HRMActivityAttributes>

    var body: some View {
        VStack(spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "heart.fill")
                    .foregroundStyle(.red)
                Text(displayBPM(context))
                    .opacity(context.isStale ? 0.45 : 1)
                    .font(.system(size: 44, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                Text("bpm")
                    .font(.headline)
                    .foregroundStyle(Color.white.opacity(0.75))
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text("Recording")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.red)
                    Text(context.attributes.sessionStartedAt, style: .timer)
                        .font(.title3.monospacedDigit())
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.trailing)
                }
            }
            Freshness(context: context)
            HStack(spacing: 6) {
                Image(systemName: "sensor.tag.radiowaves.forward")
                Text(context.state.deviceName).lineLimit(1)
                if !context.isStale, let extra = secondarySummary(context.state.secondaryBPMs) {
                    Text(extra).monospacedDigit()
                }
                Spacer()
                if let pct = context.state.lowestBatteryPercent {
                    Label("\(pct)%", systemImage: batteryIconName(pct))
                        .foregroundStyle(batteryColor(pct))
                        .monospacedDigit()
                }
                if let contact = context.state.sensorContact, !contact {
                    Label("Poor skin contact", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
            }
            .font(.caption)
            .foregroundStyle(Color.white.opacity(0.75))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

/// Compact "+ 72 · 75" tag for any additional straps recording into the same
/// session. `nil`/empty (the single-strap case) renders nothing, so the
/// lock screen and Dynamic Island are unchanged for one strap.
private func secondarySummary(_ bpms: [Int]?) -> String? {
    guard let bpms, !bpms.isEmpty else { return nil }
    return "+ " + bpms.map(String.init).joined(separator: " · ")
}

/// SF Symbol bucket for a battery percent.
fileprivate func batteryIconName(_ pct: Int) -> String {
    switch pct {
    case ...10:  return "battery.0percent"
    case ...25:  return "battery.25percent"
    case ...50:  return "battery.50percent"
    case ...75:  return "battery.75percent"
    default:     return "battery.100percent"
    }
}

/// Tint a strap battery percent. ≤10% red, ≤20% yellow; otherwise the
/// activity's normal white-on-black tone.
fileprivate func batteryColor(_ pct: Int) -> Color {
    if pct <= 10 { return .red }
    if pct <= 20 { return .yellow }
    return Color.white.opacity(0.75)
}
