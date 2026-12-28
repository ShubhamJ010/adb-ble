import Compression
import Foundation

/// What the Finder Quick Look card and the APK icon action need to know about
/// an `.apk` file: package identity, SDK levels, the app's own icon, and the
/// build layout. Everything is read straight out of the zip, so the preview
/// works on an offline Mac with no Android SDK and no `aapt`/`apksigner`.
struct ApkMetadata {
    let packageName: String
    let versionName: String?
    let versionCode: Int64?
    let minSdk: Int?
    let targetSdk: Int?
    let label: String?
    let permissions: [String]
    let architectures: [String]
    let dexCount: Int
    let signingSchemes: [String]
    /// The app's icon: one bitmap, or an adaptive icon's two layers.
    let icon: ApkIcon
    let fileSize: Int64
    let modified: Date?
    /// `android:requiredSplitTypes` (e.g. `base__abi,base__density` on a
    /// Play base APK). Non-empty with no native libs means the config
    /// splits are missing and `adb install` will refuse the file.
    let requiredSplitTypes: String?

    var displayName: String {
        if let label, !label.isEmpty { return label }
        return packageName
    }

    static func read(url: URL) throws -> ApkMetadata {
        let zip = try ZipArchive(url: url)
        guard let manifestBytes = zip.data(for: "AndroidManifest.xml") else {
            throw ApkError.manifestMissing
        }
        let manifest = AndroidManifest(data: manifestBytes)
        let table = zip.data(for: "resources.arsc").flatMap(ResourceTable.init)

        let label = resolveText(manifest.label, table: table)
        let icon = readIcon(manifest.icon, table: table, zip: zip)
        let names = zip.names

        var architectures: [String] = []
        for name in names where name.hasPrefix("lib/") && name.hasSuffix(".so") {
            let parts = name.split(separator: "/")
            guard parts.count >= 3 else { continue }
            let abi = String(parts[1])
            if !architectures.contains(abi) { architectures.append(abi) }
        }
        let abiOrder = ["arm64-v8a", "armeabi-v7a", "armeabi", "x86_64", "x86", "mips", "riscv64"]
        architectures.sort {
            (abiOrder.firstIndex(of: $0) ?? abiOrder.count) < (abiOrder.firstIndex(of: $1) ?? abiOrder.count)
        }

        let dexCount = names.filter { name in
            guard name.hasSuffix(".dex") else { return false }
            let base = name.split(separator: "/").last.map(String.init) ?? ""
            return base == "classes.dex" || base.hasPrefix("classes")
        }.count

        var schemes: [String] = []
        if names.contains(where: { name in
            name.hasPrefix("META-INF/")
                && (name.hasSuffix(".RSA") || name.hasSuffix(".DSA") || name.hasSuffix(".EC"))
        }) {
            schemes.append("v1")
        }
        if zip.hasSigningBlock { schemes.append("v2+") }

        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return ApkMetadata(
            packageName: manifest.packageName ?? "",
            versionName: manifest.versionName,
            versionCode: manifest.versionCode,
            minSdk: manifest.minSdk,
            targetSdk: manifest.targetSdk,
            label: label,
            permissions: manifest.permissions,
            architectures: architectures,
            dexCount: dexCount,
            signingSchemes: schemes,
            icon: icon,
            fileSize: Int64(values?.fileSize ?? 0),
            modified: values?.contentModificationDate,
            requiredSplitTypes: manifest.requiredSplitTypes
        )
    }

    // MARK: - Resource resolution

    static func resolveText(_ value: AttrValue?, table: ResourceTable?) -> String? {
        guard let value else { return nil }
        if let string = value.string, !string.isEmpty { return string }
        if let ref = value.ref, let string = table?.displayString(for: ref) { return string }
        return nil
    }

    /// Decoded icon for an `android:icon` value. A legacy icon is one bitmap; an
    /// adaptive icon keeps its background and foreground apart so the card can
    /// stack them the way a launcher does. Vector-only icons are rendered, so the
    /// real art shows instead of a letter.
    static func readIcon(_ icon: AttrValue?, table: ResourceTable?, zip: ZipArchive) -> ApkIcon {
        var candidates: [String] = []
        if let ref = icon?.ref, let path = table?.imagePath(for: ref) { candidates.append(path) }
        if let string = icon?.string { candidates.append(string) }

        for path in candidates {
            guard path.hasSuffix(".xml") else {
                guard let data = zip.data(for: path) else { continue }
                return ApkIcon(foreground: data, background: nil, backgroundColor: nil)
            }
            guard let xml = zip.data(for: path) else { continue }
            guard let drawable = ApkVectorIcon.parse(xml, color: { table?.color(for: $0) }) else { continue }
            switch drawable {
            case .adaptive(let backgroundRef, let foregroundRef, _):
                let background = backgroundRef.flatMap { resolve($0, table: table, zip: zip) }
                let foreground = foregroundRef.flatMap { resolve($0, table: table, zip: zip) }
                // The background layer is full-bleed: a vector background is
                // rendered edge to edge, never at the standalone inset.
                let backgroundImage = materialize(background, inset: 0)
                let backgroundColor = background?.color
                if let document = foreground?.document {
                    // Draw the art over its background once, both edge to edge:
                    // an adaptive foreground's own coordinates already leave
                    // the safe-zone padding a launcher masks to.
                    let image = ApkVectorIcon.render(
                        document,
                        size: 512,
                        background: backgroundColor,
                        backgroundImage: backgroundImage,
                        inset: 0
                    )
                    return ApkIcon(foreground: image, background: nil, backgroundColor: nil)
                }
                if let foreground {
                    return ApkIcon(
                        foreground: materialize(foreground, inset: 0),
                        background: backgroundImage,
                        backgroundColor: backgroundColor
                    )
                }
                if backgroundImage != nil || backgroundColor != nil {
                    return ApkIcon(foreground: nil, background: backgroundImage, backgroundColor: backgroundColor)
                }
            case .layer, .inset, .vector:
                // Standalone icon: a vector keeps its padding inset. An
                // adaptive icon (handled above) composites its layers itself.
                if let resolved = resolve(drawable, table: table, zip: zip),
                   let image = materialize(resolved, inset: 0.10) {
                    return ApkIcon(foreground: image, background: nil, backgroundColor: nil)
                }
            }
        }
        return .none
    }

    /// Follows a drawable reference through colours, bitmaps, layer lists and
    /// vectors until it finds something an icon can be drawn from.
    static func resolve(
        _ ref: UInt32,
        table: ResourceTable?,
        zip: ZipArchive,
        depth: Int = 0
    ) -> Resolved? {
        guard depth < 5 else { return nil }
        if let color = table?.color(for: ref) { return Resolved(image: nil, color: color) }
        guard let path = table?.imagePath(for: ref), let data = zip.data(for: path) else { return nil }
        guard path.hasSuffix(".xml") else { return Resolved(image: data, color: nil) }
        guard let drawable = ApkVectorIcon.parse(data, color: { table?.color(for: $0) }) else { return nil }
        return resolve(drawable, table: table, zip: zip, depth: depth)
    }

    static func resolve(
        _ drawable: ApkVectorIcon.Drawable,
        table: ResourceTable?,
        zip: ZipArchive,
        depth: Int = 0
    ) -> Resolved? {
        switch drawable {
        case .vector(let document):
            // Not pre-rendered: callers pick the inset (adaptive layers are
            // full-bleed, standalone icons get padding).
            return Resolved(image: nil, color: nil, document: document)
        case .layer(let items):
            return resolveLayerItems(items, table: table, zip: zip, depth: depth + 1)
        case .inset(let reference, let insets):
            guard let part = resolve(reference, table: table, zip: zip, depth: depth + 1) else { return nil }
            return Resolved(
                image: ApkVectorIcon.composite(
                    size: 512,
                    layers: [(image: materialize(part, inset: 0), color: part.color, rect: layerRect(insets: insets))]
                ),
                color: nil
            )
        case .adaptive(let backgroundRef, let foregroundRef, _):
            let background = backgroundRef.flatMap { resolve($0, table: table, zip: zip, depth: depth + 1) }
            let foreground = foregroundRef.flatMap { resolve($0, table: table, zip: zip, depth: depth + 1) }
            if let document = foreground?.document {
                let image = ApkVectorIcon.render(
                    document,
                    size: 512,
                    background: background?.color,
                    backgroundImage: materialize(background, inset: 0),
                    inset: 0
                )
                return Resolved(image: image, color: background?.color)
            }
            return foreground ?? background
        }
    }

    /// Renders a resolved drawable to image data at the given inset: a vector
    /// document is drawn, a bitmap passes through, a colour becomes a patch.
    static func materialize(_ resolved: Resolved?, inset: CGFloat) -> Data? {
        guard let resolved else { return nil }
        if let document = resolved.document {
            return ApkVectorIcon.render(
                document,
                size: 512,
                background: resolved.color,
                inset: inset
            )
        }
        if let image = resolved.image { return image }
        if let color = resolved.color {
            return ApkVectorIcon.solidImage(color: color, size: 512)
        }
        return nil
    }

    /// Composites every layer-list item, in order, each inside its insets.
    static func resolveLayerItems(
        _ items: [ApkVectorIcon.LayerItem],
        table: ResourceTable?,
        zip: ZipArchive,
        depth: Int = 0
    ) -> Resolved? {
        var layers: [(image: Data?, color: UInt32?, rect: CGRect)] = []
        for item in items {
            guard let part = resolve(item.reference, table: table, zip: zip, depth: depth + 1) else { continue }
            layers.append((
                image: materialize(part, inset: 0),
                color: part.color,
                rect: layerRect(insets: item.insets)
            ))
        }
        guard !layers.isEmpty else { return nil }
        return Resolved(
            image: ApkVectorIcon.composite(size: 512, layers: layers),
            color: nil
        )
    }

    static func layerRect(insets: ApkVectorIcon.EdgeInsets) -> CGRect {
        let size: CGFloat = 512
        return CGRect(
            x: size * insets.left,
            y: size * insets.top,
            width: max(0, size * (1 - insets.left - insets.right)),
            height: max(0, size * (1 - insets.top - insets.bottom))
        )
    }

}
