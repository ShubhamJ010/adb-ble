import ActivityKit
import SwiftUI
import WidgetKit

@main
struct AdbBleLiveActivities: WidgetBundle {
    var body: some Widget {
        CallLiveActivityWidget()
        TransferLiveActivityWidget()
    }
}

// MARK: - Call

/// Menu bar expanded card = `LiveCallCard`; the menu bar compact item and the
/// Dynamic Island use the same avatar, timer and push buttons. Native macOS
/// controls only.
struct CallLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: CallActivityAttributes.self) { context in
            LiveCallCard(attributes: context.attributes, state: context.state)
        } dynamicIsland: { context in
            let ringing = context.state.phase == CallActivityPhase.ringing
            // Expanded: one intrinsic-size row — big avatar, caller text,
            // waveform, action button(s) last. No Spacer/maxWidth frames:
            // flexible widths mis-measure in the Mac expanded capsule and
            // scramble/clip. Uniform 12pt padding aligns every radius.
            return DynamicIsland {
                DynamicIslandExpandedRegion(.bottom) {
                    HStack(spacing: 14) {
                        LiveCallAvatar(hash: context.state.contactHash, name: context.attributes.callerName, size: 48)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(context.attributes.callerName)
                                .font(.headline)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            LiveCallStatusText(attributes: context.attributes, state: context.state)
                        }
                        if ringing {
                            Image(systemName: "phone.fill")
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(LiveCardMetrics.green)
                                .accessibilityHidden(true)
                        } else {
                            LiveCallWaveform(tick: context.state.tick)
                        }
                        LiveCallActions(isRinging: ringing)
                    }
                    .padding(12)
                }
            } compactLeading: {
                LiveCallCompactLeading(attributes: context.attributes, state: context.state)
            } compactTrailing: {
                LiveCallCompactTrailing(state: context.state)
            } minimal: {
                LiveCallMinimal(attributes: context.attributes, state: context.state)
            }
            .contentMargins(.horizontal, 6, for: .compactLeading)
            .contentMargins(.horizontal, 6, for: .compactTrailing)
            .keylineTint(ringing ? LiveCardMetrics.green : nil)
        }
    }
}

// MARK: - Transfer

/// Menu bar expanded card = `LiveTransferCard`; compact shows the file glyph
/// with the percent beside it. Native macOS controls only.
struct TransferLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: TransferActivityAttributes.self) { context in
            LiveTransferCard(attributes: context.attributes, state: context.state)
        } dynamicIsland: { context in
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    LiveTransferGlyph(attributes: context.attributes, state: context.state, font: .title)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(context.attributes.displayName)
                            .font(.headline)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .minimumScaleFactor(0.8)
                            .allowsTightening(true)
                        LiveTransferStatusText(attributes: context.attributes, state: context.state)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    LiveTransferPercentText(state: context.state)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 10) {
                        LiveTransferProgress(state: context.state)
                        HStack(spacing: 0) {
                            Spacer(minLength: 0)
                            LiveTransferActions(attributes: context.attributes, state: context.state)
                        }
                    }
                }
            } compactLeading: {
                LiveTransferCompactLeading(attributes: context.attributes, state: context.state)
            } compactTrailing: {
                LiveTransferCompactTrailing(state: context.state)
            } minimal: {
                LiveTransferMinimal(attributes: context.attributes, state: context.state)
            }
            .keylineTint(LiveTransferTint.color(for: context.state.phase))
        }
    }
}
