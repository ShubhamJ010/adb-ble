import AppKit
import Observation
import SwiftUI

extension View {
    /// Magic-replace morph for the stream symbol (macOS 15+; plain replace below).
    @ViewBuilder
    func streamSymbolTransition() -> some View {
        if #available(macOS 15.0, *) {
            contentTransition(.symbolEffect(
                .replace.magic(fallback: .downUp.wholeSymbol),
                options: .nonRepeating
            ))
        } else {
            contentTransition(.symbolEffect(.replace))
        }
    }
}
