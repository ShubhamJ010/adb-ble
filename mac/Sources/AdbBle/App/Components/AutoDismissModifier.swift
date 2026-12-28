import AppKit
import Observation
import SwiftUI

struct AutoDismissModifier: ViewModifier {
    let delay: TimeInterval?
    let key: AnyHashable
    let onDismiss: (() -> Void)?
    @State var isHovered = false

    struct TaskKey: Equatable {
        let key: AnyHashable
        let isHovered: Bool
        let delay: TimeInterval?
    }

    func body(content: Content) -> some View {
        content
            .onHover { isHovered = $0 }
            .task(id: TaskKey(key: key, isHovered: isHovered, delay: delay)) {
                guard let delay, !isHovered, let onDismiss else { return }
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                onDismiss()
            }
    }
}
