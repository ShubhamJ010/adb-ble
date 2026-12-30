import SwiftUI

struct MediaWidgetView: View {
    let media: PhoneMediaState
    @Bindable var model: AppModel
    @State private var prevClickTrigger = 0
    @State private var nextClickTrigger = 0
    @State private var albumArtColor: Color = .accentColor

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
    }

    var body: some View {
        let _ = model.appList.iconCacheEpoch // subscribe to image cache updates
        HStack(spacing: 10) {
            albumArtView

            VStack(alignment: .leading, spacing: 2.5) {
                Text(media.track.isEmpty ? "Playing" : media.track)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if !media.artist.isEmpty {
                    Text(media.artist)
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                if media.durSec > 0 {
                    let progress = min(1.0, max(0.0, Double(media.posSec) / Double(media.durSec)))
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.primary.opacity(0.08))
                                .frame(height: 2)
                            Capsule()
                                .fill(Color.primary.opacity(0.35))
                                .frame(width: geo.size.width * progress, height: 2)
                        }
                    }
                    .frame(height: 2)
                    .padding(.top, 1)
                }
            }

            Spacer(minLength: 6)

            HStack(spacing: 5) {
                MediaTransportButton(
                    systemImage: "backward.fill",
                    trigger: prevClickTrigger,
                    tint: albumArtColor
                ) {
                    prevClickTrigger += 1
                    model.media.sendMediaCommand("prev")
                }

                Button {
                    model.media.sendMediaCommand(media.playing ? "pause" : "play")
                } label: {
                    Image(systemName: media.playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 12.5, weight: .bold))
                        .symbolReplaceTransition()
                        .animation(.spring(response: 0.36, dampingFraction: 0.72), value: media.playing)
                }
                .buttonStyle(MediaControlButtonPressStyle(isPlayPause: true, tint: albumArtColor))

                MediaTransportButton(
                    systemImage: "forward.fill",
                    trigger: nextClickTrigger,
                    tint: albumArtColor
                ) {
                    nextClickTrigger += 1
                    model.media.sendMediaCommand("next")
                }
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background {
            ZStack {
                Color.primary.opacity(0.04)
                SurfaceRadialGlow(color: albumArtColor, isActive: true)
            }
        }
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.8)
        }
        .onChange(of: media.artHash, initial: true) { _, _ in
            refreshAlbumArtColor()
        }
        .onChange(of: model.appList.iconCacheEpoch) { _, _ in
            refreshAlbumArtColor()
        }
    }

    private func refreshAlbumArtColor() {
        guard let artHash = media.artHash,
              let art = IconCache.shared.cachedAlbumArtImage(for: artHash),
              let color = art.dominantBleedColor
        else {
            albumArtColor = .accentColor
            return
        }
        albumArtColor = color
    }

    @ViewBuilder
    private var albumArtView: some View {
        if let artHash = media.artHash, let artImg = IconCache.shared.cachedAlbumArtImage(for: artHash) {
            Image(nsImage: artImg)
                .resizable()
                .scaledToFill()
                .frame(width: 42, height: 42)
                .clipShape(RoundedRectangle(cornerRadius: 8.5, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.8)
                )
                .shadow(color: .black.opacity(0.16), radius: 3, x: 0, y: 1.5)
                .overlay(alignment: .bottomTrailing) {
                    if media.appHash != 0 {
                        AppIconBadge(appHash: media.appHash, epoch: model.appList.iconCacheEpoch, size: 13)
                            .background(
                                Circle()
                                    .fill(Color(nsColor: .windowBackgroundColor))
                                    .frame(width: 16, height: 16)
                            )
                            .offset(x: 2, y: 2)
                    }
                }
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color.accentColor.opacity(0.20),
                                Color.accentColor.opacity(0.06)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                if let appIcon = IconCache.shared.cachedAppIconImage(for: media.appHash) {
                    Image(nsImage: appIcon)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 22, height: 22)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                } else {
                    Image(systemName: "music.note")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(Color.accentColor.opacity(0.85))
                }
            }
            .frame(width: 42, height: 42)
            .overlay(
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.8)
            )
        }
    }
}

struct MediaControlButtonPressStyle: ButtonStyle {
    var isPlayPause: Bool = false
    var tint: Color = .accentColor

    func makeBody(configuration: Configuration) -> some View {
        let label = configuration.label
            .foregroundStyle(isPlayPause ? .primary : .secondary)
            .scaleEffect(configuration.isPressed ? (isPlayPause ? 0.84 : 0.92) : 1.0)
            .frame(width: isPlayPause ? 32 : 26, height: isPlayPause ? 32 : 26)
            .contentShape(Circle())

        return Group {
            if isPlayPause {
                label
                    .liquidGlass(tint: tint, tintOpacity: 0.32, interactive: true, in: Circle())
            } else {
                label
                    .liquidGlass(tint: tint, tintOpacity: 0.08, interactive: true, in: Circle())
            }
        }
        .animation(.spring(response: 0.24, dampingFraction: 0.58), value: configuration.isPressed)
    }
}

private struct MediaTransportButton: View {
    let systemImage: String
    let trigger: Int
    let tint: Color
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 10.5, weight: .semibold))
                .symbolEffect(.bounce, value: trigger)
        }
        .buttonStyle(MediaControlButtonPressStyle(tint: tint))
        .overlay {
            Circle()
                .fill(tint.opacity(isHovered ? 0.09 : 0))
                .blur(radius: 4)
                .padding(-2)
                .allowsHitTesting(false)
                .animation(.easeInOut(duration: 0.15), value: isHovered)
        }
        .onHover { isHovered = $0 }
    }
}
