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
                deviceClipboardCard
                DeviceStorageCard(model: model)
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
                .font(.system(size: 18, weight: .heavy))
                .foregroundStyle(.white.opacity(0.96))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 6)
            HeaderStatusControls(model: model)
        }
        .frame(height: 28)
    }

}
