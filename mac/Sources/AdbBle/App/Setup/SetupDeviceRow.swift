import SwiftUI

struct SetupDeviceRow: View {
    let device: AdbDevice
    let isRegistered: Bool
    var isSelected = true
    var isSelectable = false
    var onSelect: (() -> Void)? = nil

    var body: some View {
        Group {
            if let onSelect, isSelectable {
                Button(action: onSelect) {
                    rowBody
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(device.displayName), \(isRegistered ? "set up" : "ready")")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            } else {
                rowBody
                    .accessibilityElement(children: .combine)
            }
        }
    }

    var rowBody: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let highlighted = isSelectable && isSelected
        return HStack(spacing: 12) {
            Image(systemName: "iphone.gen3")
                .font(.body)
                .foregroundStyle(isSelected ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                .frame(width: 32, height: 32)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(device.displayName)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                Text(device.serial)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 6)

            HStack(spacing: 5) {
                Circle()
                    .fill(isRegistered ? Color.secondary : Color.green)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(isRegistered ? "Set up" : "Ready")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if isSelectable {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            highlighted ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.05),
            in: shape
        )
        .overlay(
            shape.strokeBorder(
                highlighted ? Color.accentColor.opacity(0.6) : Color.primary.opacity(0.08),
                lineWidth: highlighted ? 1 : 0.7
            )
        )
        .contentShape(shape)
    }
}
