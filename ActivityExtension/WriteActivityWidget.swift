import InscribeActivity
import SwiftUI
import WidgetKit

@main
struct InscribeWidgets: WidgetBundle {
    var body: some Widget {
        WriteActivityWidget()
    }
}

/// A write in progress, in the menu bar: the step and how far it has got, expanding to the
/// image, the drive and the time left.
struct WriteActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: WriteActivityAttributes.self) { context in
            // The banner presentation.
            WriteActivitySummary(attributes: context.attributes, state: context.state)
                .padding()
        } dynamicIsland: { context in
            let state = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    StepSymbol(state: state)
                        .font(.title2)
                        .accessibilityHidden(true)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Percent(state: state)
                        .font(.title3.weight(.semibold))
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(state.title)
                        .font(.headline)
                        .lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    WriteActivityDetails(attributes: context.attributes, state: state)
                }
            } compactLeading: {
                StepSymbol(state: state)
            } compactTrailing: {
                // Leading and trailing read as one: the step, then how far it has got.
                if state.fraction != nil {
                    Percent(state: state)
                        .font(.caption.weight(.semibold))
                } else if state.isFinal {
                    EmptyView()
                } else {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .controlSize(.mini)
                }
            } minimal: {
                MinimalProgress(state: state)
            }
        }
    }
}

/// The banner: everything at once.
struct WriteActivitySummary: View {
    let attributes: WriteActivityAttributes
    let state: WriteActivityState

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            StepSymbol(state: state)
                .font(.title)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(state.title)
                        .font(.headline)
                    Spacer()
                    Percent(state: state)
                        .font(.headline)
                }
                WriteActivityDetails(attributes: attributes, state: state)
            }
        }
    }
}

/// What's being written where, then the progress bar and time left, or what happened.
struct WriteActivityDetails: View {
    let attributes: WriteActivityAttributes
    let state: WriteActivityState

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("“\(attributes.imageName)” to “\(attributes.driveName)”")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            if let fraction = state.fraction {
                ProgressView(value: fraction)
            } else if !state.isFinal {
                ProgressView()
                    .progressViewStyle(.linear)
            }
            if let detail = state.detail {
                Text(detail)
                    .font(.subheadline)
                    .lineLimit(2)
            } else if let end = state.estimatedEnd {
                // Counts down between updates, so the activity keeps moving (HIG: Progress indicators).
                // The time is read once: a second reading could fall after `end` and empty the range.
                let now = Date.now
                if end > now {
                    HStack(spacing: 4) {
                        Text(timerInterval: now...end, countsDown: true)
                            .monospacedDigit()
                        Text("left")
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct StepSymbol: View {
    let state: WriteActivityState

    var body: some View {
        Image(systemName: state.symbolName)
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(tint)
            .accessibilityLabel(state.title)
    }

    private var tint: Color {
        switch state.step {
        case .finished: .green
        case .failed, .waitingForPermission: .orange
        default: .accentColor
        }
    }
}

/// "42%", or nothing for steps that don't report how far they've got.
struct Percent: View {
    let state: WriteActivityState

    var body: some View {
        if let fraction = state.fraction {
            Text(fraction, format: .percent.precision(.fractionLength(0)))
                .monospacedDigit()
                .contentTransition(.numericText(value: fraction))
        }
    }
}

/// A ring that fills as the step goes on, around the step's symbol.
struct MinimalProgress: View {
    let state: WriteActivityState

    var body: some View {
        if let fraction = state.fraction {
            ProgressView(value: fraction) {
                Image(systemName: state.symbolName)
                    .font(.system(size: 8, weight: .bold))
            }
            .progressViewStyle(.circular)
            .accessibilityLabel(state.title)
            .accessibilityValue(Text(fraction, format: .percent.precision(.fractionLength(0))))
        } else {
            StepSymbol(state: state)
        }
    }
}
