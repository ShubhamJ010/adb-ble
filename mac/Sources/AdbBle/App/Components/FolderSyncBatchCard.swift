import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct FolderSyncBatchCard: View {
    let batch: FolderSyncBatch
    let onAction: () -> Void

    var tint: Color { Color(nsColor: batch.overallStatus.nsColor) }

    var progressValue: Double {
        guard !batch.items.isEmpty else { return 0 }
        return Double(batch.completedCount) / Double(batch.items.count)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Text(batch.title)
                    .font(.system(size: 16, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(tint)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Button(action: onAction) {
                    HStack(spacing: 5) {
                        Image(systemName: batch.isRunning ? "stop.fill" : "xmark")
                        Text(batch.isRunning ? "Stop" : "Dismiss").lineLimit(1)
                    }
                    .font(.system(size: 10.5, weight: .semibold))
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(Color.primary)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .contentShape(Capsule())
                    .liquidGlass(tint: tint, tintOpacity: 0.55, interactive: true, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(batch.isRunning ? "Stop folder sync" : "Dismiss folder sync")
            }

            if batch.items.count == 1, let only = batch.items.first {
                HStack(spacing: 6) {
                    Image(systemName: only.mode.symbolName)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(tint)
                    Text(only.detail)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(only.status == .error ? Color.red : .secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                }
            }

            if batch.isRunning && batch.items.count == 1 {
                ProgressView().progressViewStyle(.linear).controlSize(.small)
            } else {
                ProgressView(value: progressValue)
                    .progressViewStyle(.linear)
                    .tint(tint)
                    .controlSize(.small)
            }

            if batch.items.count > 1 {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(batch.items) { item in
                        HStack(spacing: 6) {
                            Circle()
                                .fill(Color(nsColor: item.status.nsColor))
                                .frame(width: 6, height: 6)
                            Text(item.name)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer(minLength: 6)
                            Text(item.detail)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(item.status == .error ? Color.red : .secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
