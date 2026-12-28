import ActivityKit
import SwiftUI
import WidgetKit

/// Mirrors the definition in the app target. ActivityKit matches activities by
/// type name, so this must stay identical to `MurmurDictationAttributes` there.
struct MurmurDictationAttributes: ActivityAttributes, Sendable {
    struct ContentState: Codable, Hashable, Sendable {
        var startedAt: Date
        var isPaused: Bool = false
        var standbyUntil: Date? = nil
        var shortcut: ShortcutPhase? = nil
    }

    enum ShortcutPhase: String, Codable, Sendable {
        case listening, transcribing, copyPending
    }

    var title: String
}

@main
struct MurmurWidgetBundle: WidgetBundle {
    var body: some Widget {
        MurmurDictationLiveActivity()
    }
}

struct MurmurDictationLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: MurmurDictationAttributes.self) { context in
            // Lock Screen / banner presentation.
            HStack(spacing: 12) {
                Image(systemName: icon(for: context.state))
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.purple)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title(for: context))
                        .font(.subheadline.weight(.semibold))
                    Text(detail(for: context.state))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                timer(for: context.state)
                    .font(.system(size: 22, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.purple)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 90, alignment: .trailing)
            }
            .padding(14)
            .activityBackgroundTint(Color.black.opacity(0.6))
            .activitySystemActionForegroundColor(.purple)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.center) {
                    VStack(spacing: 6) {
                        HStack(spacing: 8) {
                            Image(systemName: icon(for: context.state))
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(.purple)
                            Text(title(for: context))
                                .font(.subheadline.weight(.semibold))
                        }
                        timer(for: context.state)
                            .font(.system(size: 30, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.purple)
                            .multilineTextAlignment(.center)
                        if context.state.shortcut != nil {
                            Text(detail(for: context.state))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
            } compactLeading: {
                Image(systemName: icon(for: context.state))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.purple)
            } compactTrailing: {
                Group {
                    if context.state.standbyUntil != nil {
                        Text("Ready")
                    } else if context.state.shortcut == .transcribing {
                        Text("…")
                    } else if context.state.shortcut == .copyPending {
                        Text("Copy")
                    } else {
                        timer(for: context.state)
                    }
                }
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.purple)
                .frame(maxWidth: 52)
            } minimal: {
                Image(systemName: icon(for: context.state))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.purple)
            }
            .keylineTint(.purple)
        }
    }

    private func title(for context: ActivityViewContext<MurmurDictationAttributes>) -> String {
        if context.state.standbyUntil != nil { return "Murmur is ready" }
        switch context.state.shortcut {
        case .transcribing: return "Murmur is transcribing"
        case .copyPending: return "Dictation is ready"
        case .listening, nil: break
        }
        return context.state.isPaused ? "Murmur is paused" : context.attributes.title
    }

    private func icon(for state: MurmurDictationAttributes.ContentState) -> String {
        switch state.shortcut {
        case .transcribing: return "text.bubble"
        case .copyPending: return "doc.on.clipboard"
        case .listening, nil: return state.standbyUntil == nil ? "waveform" : "mic"
        }
    }

    private func detail(for state: MurmurDictationAttributes.ContentState) -> String {
        if state.standbyUntil != nil { return "Tap Dictate on the keyboard. Open Murmur to end." }
        switch state.shortcut {
        case .listening: return "Run the shortcut again to finish"
        case .transcribing: return "Turning your speech into text"
        case .copyPending: return "Run the shortcut again or open Murmur to copy"
        case nil: return "Open Murmur to finish or pause"
        }
    }

    @ViewBuilder
    private func timer(for state: MurmurDictationAttributes.ContentState) -> some View {
        if state.shortcut == .transcribing || state.shortcut == .copyPending {
            EmptyView()
        } else if let expiry = state.standbyUntil {
            Text(timerInterval: min(state.startedAt, expiry)...expiry, countsDown: true)
        } else {
            Text(state.startedAt, style: .timer)
        }
    }
}
