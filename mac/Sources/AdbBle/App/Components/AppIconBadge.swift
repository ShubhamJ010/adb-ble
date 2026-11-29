import SwiftUI

struct AppIconBadge: View {
    let appHash: UInt16
    let epoch: Int
    var size: CGFloat = 22

    var body: some View {
        let _ = epoch // subscribe to cache epoch updates
        if let nsImg = IconCache.shared.cachedAppIconImage(for: appHash) {
            Image(nsImage: nsImg)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
        } else {
            Image(systemName: "app.badge.fill")
                .font(.system(size: size * 0.72))
                .foregroundStyle(.white.opacity(0.88))
                .frame(width: size, height: size)
        }
    }
}
