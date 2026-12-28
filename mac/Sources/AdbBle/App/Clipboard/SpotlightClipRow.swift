import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

struct SpotlightClipRow: View {
    let row: SpotlightClipRowModel
    let isSelected: Bool
    let isCopied: Bool
    var isSaved = false
    let onHover: (Bool) -> Void
    let onActivate: () -> Void
    let onCopyButton: () -> Void
    var onSaveButton: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) var reduceMotion

    var highlightShape: RoundedRectangle {
        // Concentric with the result card: outer corner radius minus padding.
        RoundedRectangle(
            cornerRadius: SpotlightClipLayout.bodyCornerRadius - SpotlightClipLayout.bodyPadding,
            style: .continuous
        )
    }

    var body: some View {
        HStack(spacing: 12) {
            leading

            VStack(alignment: .leading, spacing: 2) {
                Text(row.title)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .shadow(color: .black.opacity(0.35), radius: 1, x: 0, y: 0.5)

                Text(row.subtitle)
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(.white.opacity(0.72))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .shadow(color: .black.opacity(0.30), radius: 1, x: 0, y: 0.5)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                if let onSaveButton {
                    Button(action: onSaveButton) {
                        Image(systemName: isSaved ? "checkmark" : "arrow.down.to.line")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.95))
                            .contentTransition(.symbolEffect(.replace))
                            .frame(width: 32, height: 32)
                            .background(
                                Circle()
                                    .fill(Color.white.opacity(isSelected ? 0.28 : 0.20))
                                    .background(Circle().fill(Color.black.opacity(0.28)))
                            )
                            .contentShape(Circle())
                            .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: isSaved)
                    }
                    .buttonStyle(.plain)
                    .help(isSaved ? "Saved to Downloads" : "Save to Downloads (↩)")
                    .accessibilityLabel("Save \(row.title) to Downloads")
                }

                if let linkURL = row.linkURL {
                    Button {
                        NSWorkspace.shared.open(linkURL)
                    } label: {
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.95))
                            .frame(width: 32, height: 32)
                            .background(
                                Circle()
                                    .fill(Color.white.opacity(isSelected ? 0.28 : 0.20))
                                    .background(Circle().fill(Color.black.opacity(0.28)))
                            )
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Open in browser (↩)")
                    .accessibilityLabel("Open \(row.title) in browser")
                }

                Button(action: onCopyButton) {
                    Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.95))
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 32, height: 32)
                        .background(
                            Circle()
                                .fill(Color.white.opacity(isSelected ? 0.28 : 0.20))
                                .background(Circle().fill(Color.black.opacity(0.28)))
                        )
                        .contentShape(Circle())
                        .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: isCopied)
                }
                .buttonStyle(.plain)
                .help(isCopied ? "Copied" : (row.linkURL != nil || onSaveButton != nil ? "Copy (⇧↩)" : "Copy (↩)"))
                .accessibilityLabel("Copy \(row.title)")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: SpotlightClipLayout.rowHeight)
        .background(
            highlightShape.fill(
                Color.white.opacity(isSelected ? 0.14 : 0)
            )
        )
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isSelected)
        .contentShape(highlightShape)
        .onTapGesture(perform: onActivate)
        .onHover(perform: onHover)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(row.title), \(row.subtitle)")
        .accessibilityAddTraits(.isButton)
    }

    var leading: some View {
        let thumbShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return ZStack(alignment: .bottomTrailing) {
            if let image = row.thumbnail {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 40, height: 40)
                    .clipped()
                    .clipShape(thumbShape)
                    .overlay(
                        thumbShape.strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
                    )
            } else if let favicon = row.favicon {
                Image(nsImage: favicon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 24, height: 24)
                    .frame(width: 40, height: 40)
                    .background(thumbShape.fill(Color.white.opacity(0.10)))
                    .clipShape(thumbShape)
                    .overlay(
                        thumbShape.strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
                    )
            } else if row.symbolName == "doc.text.fill" {
                Image(nsImage: SpotlightClipRowModel.plainTextIcon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 40, height: 40)
            } else {
                Image(systemName: row.symbolName)
                    .font(.system(size: row.linkURL != nil ? 20 : 28, weight: .regular))
                    .foregroundStyle(.white.opacity(0.95))
                    .frame(width: 40, height: 40)
            }

            if row.thumbnail != nil, let favicon = row.favicon {
                Image(nsImage: favicon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 14, height: 14)
                    .padding(2)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color.black.opacity(0.72))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                    )
                    .offset(x: 4, y: 4)
            }
        }
        .frame(width: 40, height: 40)
    }
}
