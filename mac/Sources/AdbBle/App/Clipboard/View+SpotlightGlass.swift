import SwiftUI

extension View {
    func spotlightGlass(cornerRadius: CGFloat, isHeader: Bool) -> some View {
        modifier(SpotlightGlassModifier(cornerRadius: cornerRadius, isHeader: isHeader))
    }
}
