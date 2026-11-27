import SwiftUI

struct MediaWidgetView: View {
    let media: PhoneMediaState
    @Bindable var model: AppModel
    @State private var prevClickTrigger = 0
    @State private var nextClickTrigger = 0

    var body: some View {
        let _ = model.iconCacheEpoch // subscribe to image cache updates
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

            GlassGroup(spacing: 5) {
                HStack(spacing: 5) {
                    Button {
                        prevClickTrigger += 1
                        model.sendMediaCommand("prev")
                    } label: {
                        Image(systemName: "backward.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                            .symbolEffect(.bounce, value: prevClickTrigger)
                    }
                    .buttonStyle(MediaControlButtonPressStyle())

                    Button {
                        model.sendMediaCommand(media.playing ? "pause" : "play")
                    } label: {
                        Image(systemName: media.playing ? "pause.fill" : "play.fill")
                            .font(.system(size: 12.5, weight: .bold))
                            .symbolReplaceTransition()
                            .animation(.spring(response: 0.36, dampingFraction: 0.72), value: media.playing)
                    }
                    .buttonStyle(MediaControlButtonPressStyle(isPlayPause: true))

                    Button {
                        nextClickTrigger += 1
                        model.sendMediaCommand("next")
                    } label: {
                        Image(systemName: "forward.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                            .symbolEffect(.bounce, value: nextClickTrigger)
                    }
                    .buttonStyle(MediaControlButtonPressStyle())
                }
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(
            Color.primary.opacity(0.04),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.8)
        )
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
                        AppIconBadge(appHash: media.appHash, epoch: model.iconCacheEpoch, size: 13)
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

    func makeBody(configuration: Configuration) -> some View {
        MediaControlButtonBody(configuration: configuration, isPlayPause: isPlayPause)
    }

    private struct MediaControlButtonBody: View {
        let configuration: Configuration
        let isPlayPause: Bool
        @State private var isHovered = false

        var body: some View {
            let label = configuration.label
                .foregroundStyle(isPlayPause ? .primary : (isHovered ? .primary : .secondary))
                .scaleEffect(configuration.isPressed ? 0.84 : (isHovered ? 1.06 : 1.0))
                .frame(width: isPlayPause ? 32 : 26, height: isPlayPause ? 32 : 26)
                .contentShape(Circle())

            Group {
                if #available(macOS 26.0, *) {
                    label
                        .glassEffect(
                            (isPlayPause || isHovered || configuration.isPressed)
                                ? .regular.interactive()
                                : .clear.interactive(),
                            in: Circle()
                        )
                } else {
                    label
                        .background(
                            Circle()
                                .fill(
                                    isPlayPause
                                        ? Color.primary.opacity(configuration.isPressed ? 0.16 : (isHovered ? 0.12 : 0.08))
                                        : Color.primary.opacity(configuration.isPressed ? 0.12 : (isHovered ? 0.07 : 0.0))
                                )
                        )
                }
            }
            .animation(.spring(response: 0.24, dampingFraction: 0.58), value: configuration.isPressed)
            .animation(.easeInOut(duration: 0.14), value: isHovered)
            .onHover { isHovered = $0 }
        }
    }
}
