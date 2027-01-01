import SwiftUI

extension MenuBarView {
    var deviceShadeContent: some View {
        deviceShadeStack
            .background(
                GeometryReader { proxy in
                    Color.clear
                        .preference(key: DeviceShadeTopKey.self, value: proxy.frame(in: .named("menuRoot")).minY)
                }
            )
            .fixedSize(horizontal: false, vertical: true)
            .coordinateSpace(name: "deviceShade")
            .onPreferenceChange(DeviceClipTopKey.self) { value in
                guard clipCardTop == nil || abs(value - (clipCardTop ?? 0)) > 0.5 else { return }
                clipCardTop = value
                scheduleShadeHeightReport()
            }
            .onPreferenceChange(DeviceShadeTopKey.self) { value in
                guard abs(value - shadeTopY) > 0.5 else { return }
                shadeTopY = value
                scheduleShadeHeightReport()
            }
    }
    var deviceShadeStack: some View {
        VStack(spacing: 18) {
            ActivityWidgetPanel(
                model: model,
                focus: widgetFocus,
                hostWindow: { hostWindowBox.window }
            )
            telemetryCard
            if model.link.isGattConnected {
                let storageReveal = shadeReveal(start: 0.24, span: 0.76)
                deviceClipboardCard
                if model.events.enabled && model.events.showQuickEvents {
                    QuickEventsCard(events: model.events)
                        .modifier(ShadeCardRevealModifier(reveal: storageReveal))
                }
                DeviceStorageCard(model: model)
                    .modifier(ShadeCardRevealModifier(reveal: storageReveal))
            } else if !model.setup.registry.isEmpty {
                let cardShape = RoundedRectangle(cornerRadius: 14, style: .continuous)
                DeviceSwitcherView(model: model, showsHeader: true) { record in
                    model.deviceSwitch.switchToDevice(record)
                }
                .padding(14)
                .background(Color.primary.opacity(0.04), in: cardShape)
                .overlay(
                    cardShape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .top)
    }
    var header: some View {
        HStack(alignment: .center, spacing: 10) {
            Text(model.deviceSwitch.reconnectTargetName ?? "ADB BLE")
                .font(.system(size: 17, weight: .heavy))
                .foregroundStyle(.white.opacity(0.96))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 6)
            HeaderStatusControls(model: model)
        }
        .padding(.horizontal, 5)
        .padding(.top, 2)
        .frame(height: 28)
    }

    private func shadeReveal(start: CGFloat, span: CGFloat) -> CGFloat {
        guard !reduceMotion else { return 1 }
        let t = min(1, max(0, (shadeState.progress - start) / span))
        return t * t * (3 - 2 * t)
    }
}

private struct ShadeCardRevealModifier: ViewModifier {
    let reveal: CGFloat
    var minOpacity: CGFloat = 0
    var maxBlur: CGFloat = 5
    var maxOffset: CGFloat = 10
    var minScale: CGFloat = 0.96

    func body(content: Content) -> some View {
        let clamped = min(1, max(0, reveal))
        let opacity = minOpacity + (1 - minOpacity) * clamped
        let blur = clamped >= 0.999 ? 0 : (1 - clamped) * maxBlur
        content
            .opacity(opacity)
            .scaleEffect(minScale + (1 - minScale) * clamped, anchor: .top)
            .offset(y: (1 - clamped) * -maxOffset)
            .blur(radius: blur)
    }
}
