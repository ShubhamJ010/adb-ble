import CoreImage
import CoreVideo
import QuartzCore
import SwiftUI

struct MirrorStateOverlay: View {
    let state: MirrorOverlayState
    let tint: Color
    let typedCount: Int
    let hoverToWake: Bool
    let iconEpoch: Int

    @Environment(\.accessibilityReduceMotion) var reduceMotion

    var body: some View {
        ZStack {
            MirrorGlassBackdrop(tint: tint)

            GlassGroup(spacing: 14) {
                VStack(spacing: 14) {
                    ZStack {
                        // Static symbol (or target app icon while loading): no
                        // repeating pulse, so idle states do no continuous work.
                        if case .loading(_, _, let package?) = state {
                            AppIconBadge(
                                appHash: CborCodec.appHash16(package),
                                epoch: iconEpoch,
                                size: 34
                            )
                        } else {
                            Image(systemName: symbolName)
                                .font(.system(size: 23, weight: .medium))
                                .foregroundStyle(tint)
                        }
                    }
                    .frame(width: 58, height: 58)
                    .background(Circle().fill(tint.opacity(0.12)))
                    .liquidGlass(tint: tint, tintOpacity: 0.20, clear: false, in: Circle())
                    .overlay(Circle().strokeBorder(tint.opacity(0.32), lineWidth: 0.75))
                    .scaleEffect(state == .lockedPin && typedCount > 0 ? 0.96 : 1.0)
                    .animation(
                        reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.7),
                        value: typedCount
                    )

                    VStack(spacing: 4) {
                        Text(title)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.96))

                        Text(subtitle)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.66))
                            .multilineTextAlignment(.center)
                    }

                    bottomAccessory
                }
                .padding(.horizontal, 20)
            }
        }
    }

    @ViewBuilder
    var bottomAccessory: some View {
        switch state {
        case .loading:
            ProgressView()
                .controlSize(.small)
                .colorScheme(.dark)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .liquidGlass(tint: tint, tintOpacity: 0.14, clear: true, in: Capsule())

        case .asleep:
            Label(
                hoverToWake ? "Hover or click to wake" : "Click to wake",
                systemImage: hoverToWake ? "cursorarrow.motionlines" : "hand.tap"
            )
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.white.opacity(0.78))
            .padding(.horizontal, 11)
            .padding(.vertical, 5)
            .liquidGlass(tint: tint, tintOpacity: 0.14, clear: true, in: Capsule())

        case .lockedPin:
            if typedCount > 0 {
                MirrorPinDotsPill(count: typedCount, tint: tint)
                    .transition(.scale(scale: 0.9).combined(with: .opacity))
            } else {
                Text("Type on Mac · ⏎ to unlock")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.74))
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .liquidGlass(tint: tint, tintOpacity: 0.14, clear: true, in: Capsule())
            }

        case .privateScreen:
            Text("Biometrics on phone · Esc Back")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.74))
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .liquidGlass(tint: tint, tintOpacity: 0.14, clear: true, in: Capsule())
        }
    }

    var symbolName: String {
        switch state {
        case .loading: return "iphone"
        case .asleep: return "moon.zzz.fill"
        case .lockedPin: return "lock.fill"
        case .privateScreen: return "lock.shield.fill"
        }
    }

    var title: String {
        switch state {
        case .loading(let title, _, _): return title
        case .asleep: return "Phone Asleep"
        case .lockedPin: return "Phone Locked"
        case .privateScreen: return "Private Screen"
        }
    }

    var subtitle: String {
        switch state {
        case .loading(_, let subtitle, _):
            return subtitle
        case .asleep:
            return "Display is off to save battery"
        case .lockedPin:
            return typedCount > 0 ? "Press ⏎ to unlock · ⌫ to edit" : "Enter PIN or password"
        case .privateScreen:
            return "Protected by Android · input active"
        }
    }
}
