@testable import AdbBle
import AppKit
import XCTest

/// Regression tests for the APK icon renderer: adaptive backgrounds must be
/// full-bleed and actually drawn, layer lists composite every item, and
/// even-odd / gradient / clip fills render the way Android draws them.
final class ApkIconTests: XCTestCase {
    private func pixel(_ data: Data, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        guard let image = ApkVectorIcon.cgImage(from: data),
              let provider = image.dataProvider,
              let bytes = provider.data as Data?
        else { return (0, 0, 0, 0) }
        let bpr = image.bytesPerRow
        // Y is measured from the top of the image.
        let row = (image.height - 1 - y) * bpr + x * image.bitsPerPixel / 8
        return (bytes[row], bytes[row + 1], bytes[row + 2], bytes[row + 3])
    }

    private func rectPath(_ rect: CGRect) -> CGPath {
        CGPath(rect: rect, transform: nil)
    }

    private func document(_ nodes: [ApkVectorIcon.Node]) -> ApkVectorIcon.VectorDocument {
        ApkVectorIcon.VectorDocument(viewport: CGSize(width: 108, height: 108), nodes: nodes)
    }

    func testBackgroundImageIsDrawnBehindVector() throws {
        // Regression: NSImage.draw into a bare CGContext silently dropped the
        // adaptive background, leaving pastel art on a white tile.
        let backing = try XCTUnwrap(ApkVectorIcon.solidImage(color: 0xFF1B1821, size: 108))
        let art = ApkVectorIcon.Path(data: rectPath(CGRect(x: 24, y: 24, width: 60, height: 60)))
        var artWithFill = art
        artWithFill.fill = .solid(0xFFD0BCFF)
        let rendered = try XCTUnwrap(ApkVectorIcon.render(
            document([.path(artWithFill)]),
            size: 108,
            background: nil,
            backgroundImage: backing,
            inset: 0
        ))
        let corner = pixel(rendered, x: 4, y: 4)
        // The dark backing colour (0x1B1821), allowing for premultiplied reads.
        XCTAssertLessThan(Int(corner.r), 64)
        XCTAssertLessThan(Int(corner.g), 64)
        XCTAssertLessThan(Int(corner.b), 80)
        XCTAssertGreaterThan(corner.a, 200)
        let centre = pixel(rendered, x: 54, y: 54)
        XCTAssertGreaterThan(Int(centre.r), 180)
    }

    func testEvenOddFillLeavesHole() throws {
        let donut = CGMutablePath()
        donut.addRect(CGRect(x: 10, y: 10, width: 88, height: 88))
        donut.addRect(CGRect(x: 34, y: 34, width: 40, height: 40))
        var path = ApkVectorIcon.Path(data: donut)
        path.fill = .solid(0xFFFF0000)
        path.evenOdd = true
        let rendered = try XCTUnwrap(ApkVectorIcon.render(document([.path(path)]), size: 108, background: nil, inset: 0))
        XCTAssertEqual(pixel(rendered, x: 54, y: 54).a, 0, accuracy: 8)
        XCTAssertGreaterThan(pixel(rendered, x: 15, y: 15).a, 240)
    }

    func testGradientFill() throws {
        var gradient = ApkVectorIcon.Gradient()
        gradient.kind = .linear
        gradient.x1 = 0
        gradient.y1 = 54
        gradient.x2 = 108
        gradient.y2 = 54
        gradient.stops = [(offset: 0, color: 0xFF000000), (offset: 1, color: 0xFFFFFFFF)]
        var path = ApkVectorIcon.Path(data: rectPath(CGRect(x: 0, y: 0, width: 108, height: 108)))
        path.fill = .gradient(gradient)
        let rendered = try XCTUnwrap(ApkVectorIcon.render(document([.path(path)]), size: 108, background: nil, inset: 0))
        let left = pixel(rendered, x: 8, y: 54)
        let right = pixel(rendered, x: 100, y: 54)
        XCTAssertLessThan(Int(left.r), 80)
        XCTAssertGreaterThan(Int(right.r), 180)
    }

    func testClipPathLimitsChildren() throws {
        var path = ApkVectorIcon.Path(data: rectPath(CGRect(x: 0, y: 0, width: 108, height: 108)))
        path.fill = .solid(0xFF00FF00)
        let node = ApkVectorIcon.Node.clip(rectPath(CGRect(x: 0, y: 0, width: 54, height: 108)), false, [.path(path)])
        let rendered = try XCTUnwrap(ApkVectorIcon.render(document([node]), size: 108, background: nil, inset: 0))
        XCTAssertGreaterThan(pixel(rendered, x: 10, y: 54).a, 240)
        XCTAssertEqual(pixel(rendered, x: 90, y: 54).a, 0, accuracy: 8)
    }

    func testCompositeDrawsEveryLayerInItsRect() throws {
        let red = try XCTUnwrap(ApkVectorIcon.solidImage(color: 0xFFFF0000, size: 108))
        let blue = try XCTUnwrap(ApkVectorIcon.solidImage(color: 0xFF0000FF, size: 108))
        let rendered = try XCTUnwrap(ApkVectorIcon.composite(size: 108, layers: [
            (image: red, color: nil, rect: CGRect(x: 0, y: 0, width: 108, height: 108)),
            (image: blue, color: nil, rect: CGRect(x: 54, y: 0, width: 54, height: 108)),
        ]))
        XCTAssertEqual(pixel(rendered, x: 10, y: 54).r, 0xFF, accuracy: 6)
        let right = pixel(rendered, x: 80, y: 54)
        XCTAssertEqual(right.b, 0xFF, accuracy: 6)
        XCTAssertEqual(right.r, 0, accuracy: 6)
    }

    func testFrameworkColorsResolveWithoutTable() {
        // `@android:color/system_*` ids are public constants, never in an
        // APK's resources.arsc; ssJanitor chains 0x7f030004 -> 0x01060042
        // and used to render blank white.
        let table = ResourceTable(Data())
        XCTAssertEqual(table.color(for: 0x0106_0042), 0xFF00_2214)
        XCTAssertEqual(table.color(for: 0x0106_003A), 0xFF8D_F5E3)
        XCTAssertEqual(table.color(for: 0x0106_000B), 0xFFFF_FFFF)
        XCTAssertEqual(table.color(for: 0x0106_000C), 0xFF00_0000)
        XCTAssertNil(table.color(for: 0x7F03_0004))
        XCTAssertNil(ResourceTable.frameworkColor(0x0108_0093))
    }

    func testFinderCGImageFillsWholeBitmap() throws {
        // Regression: in the thumbnail appex the tile landed in one quadrant
        // only (NSImage rasterization at 2× backing scale).
        let cg = try XCTUnwrap(ApkIconRenderer.finderCGImage(for: nil, size: 108))
        XCTAssertEqual(cg.width, 108)
        XCTAssertEqual(cg.height, 108)
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]))
        // Art reaches centre and all four corners of the tile (letter tile).
        for point in [(54, 54), (10, 10), (98, 98)] {
            XCTAssertNotEqual(pixel(png, x: point.0, y: point.1).a, 0)
        }
    }

    func testFinderCGImageCornersUseBackgroundColor() throws {
        // Regression: transparent squircle corners showed Dock's white page
        // behind the thumbnail as white corner slivers.
        let background = try XCTUnwrap(ApkVectorIcon.solidImage(color: 0xFF00_2214, size: 108))
        let metadata = ApkMetadata(
            packageName: "com.example.app",
            versionName: nil,
            versionCode: nil,
            minSdk: nil,
            targetSdk: nil,
            label: "Example",
            permissions: [],
            architectures: [],
            dexCount: 1,
            signingSchemes: [],
            icon: ApkIcon(foreground: nil, background: background, backgroundColor: nil),
            fileSize: 0,
            modified: nil,
            requiredSplitTypes: nil
        )
        let cg = try XCTUnwrap(ApkIconRenderer.finderCGImage(for: metadata, size: 108))
        let png = try XCTUnwrap(NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]))
        for point in [(2, 2), (105, 2), (2, 105), (105, 105)] {
            let corner = pixel(png, x: point.0, y: point.1)
            XCTAssertGreaterThan(corner.a, 240)
            XCTAssertLessThan(Int(corner.r), 40)
            XCTAssertGreaterThan(Int(corner.g), 15)
        }
    }

    // MARK: - Zip bounds & entry scoring

    private struct ZipEntrySpec {
        var name: String
        var method: UInt16
        var data: [UInt8]
        var uncompressedSize: Int
        var compressedSize: Int

        init(name: String, method: UInt16, data: [UInt8], uncompressedSize: Int, compressedSize: Int? = nil) {
            self.name = name
            self.method = method
            self.data = data
            self.uncompressedSize = uncompressedSize
            self.compressedSize = compressedSize ?? data.count
        }
    }

    /// Minimal zip writer for parser tests (the reader ignores CRCs).
    private func makeZip(entries: [ZipEntrySpec]) throws -> URL {
        func u16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
        func u32(_ v: Int) -> [UInt8] {
            [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
        }
        var local: [UInt8] = []
        var central: [UInt8] = []
        for entry in entries {
            let name = [UInt8](entry.name.utf8)
            let offset = local.count
            local += u32(0x0403_4B50) + u16(20) + u16(0) + u16(Int(entry.method)) + u16(0) + u16(0)
                + u32(0) + u32(entry.compressedSize) + u32(entry.uncompressedSize)
                + u16(name.count) + u16(0) + name + entry.data
            central += u32(0x0201_4B50) + u16(20) + u16(20) + u16(0) + u16(Int(entry.method))
                + u16(0) + u16(0) + u32(0) + u32(entry.compressedSize) + u32(entry.uncompressedSize)
                + u16(name.count) + u16(0) + u16(0) + u16(0) + u16(0) + u32(0) + u32(offset) + name
        }
        var bytes = local + central
        bytes += u32(0x0605_4B50) + u16(0) + u16(0) + u16(entries.count) + u16(entries.count)
            + u32(central.count) + u32(local.count) + u16(0)
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("adbble-zip-test-\(UUID().uuidString).apk")
        try Data(bytes).write(to: url)
        return url
    }

    func testZipStoredEntryRoundTripsAndMetadataReads() throws {
        let url = try makeZip(entries: [
            ZipEntrySpec(name: "AndroidManifest.xml", method: 0, data: [UInt8]("hello".utf8), uncompressedSize: 5),
        ])
        defer { try? FileManager.default.removeItem(at: url) }
        let zip = try ZipArchive(url: url)
        XCTAssertEqual(zip.data(for: "AndroidManifest.xml"), Data("hello".utf8))
        let metadata = try ApkMetadata.read(url: url)
        XCTAssertEqual(metadata.packageName, "")
        XCTAssertEqual(metadata.dexCount, 0)
        XCTAssertTrue(metadata.icon.isEmpty)
        XCTAssertNil(metadata.requiredSplitTypes)
    }

    func testZipOversizeClaimsAreRejectedBeforeAllocating() throws {
        // Deflated entry claiming ~2 GiB uncompressed, and a stored entry
        // claiming 40 MiB compressed: both must be refused by the caps,
        // not allocated/read.
        let url = try makeZip(entries: [
            ZipEntrySpec(name: "AndroidManifest.xml", method: 8, data: [0xFF, 0xFF],
                         uncompressedSize: Int(Int32.max)),
            ZipEntrySpec(name: "resources.arsc", method: 0, data: [1, 2, 3],
                         uncompressedSize: 3, compressedSize: 40 * 1024 * 1024),
        ])
        defer { try? FileManager.default.removeItem(at: url) }
        let zip = try ZipArchive(url: url)
        XCTAssertNil(zip.data(for: "AndroidManifest.xml"))
        XCTAssertNil(zip.data(for: "resources.arsc"))
        XCTAssertThrowsError(try ApkMetadata.read(url: url))
    }

    func testImageScorePrefersXMLThenExplicitDensity() throws {
        let score = try XCTUnwrap(ResourceTable.imageScore(path: "res/x.xml", density: 0xFFFE))
        // anydpi adaptive XML beats the densest bitmap.
        XCTAssertGreaterThan(score, try XCTUnwrap(ResourceTable.imageScore(path: "res/x.png", density: 640)))
        // Any XML beats any bitmap; explicit density beats nodpi.
        XCTAssertGreaterThan(
            try XCTUnwrap(ResourceTable.imageScore(path: "res/x.xml", density: 160)),
            try XCTUnwrap(ResourceTable.imageScore(path: "res/x.png", density: 640))
        )
        XCTAssertGreaterThan(
            try XCTUnwrap(ResourceTable.imageScore(path: "res/x.png", density: 480)),
            try XCTUnwrap(ResourceTable.imageScore(path: "res/x.png", density: 0xFFFF))
        )
        XCTAssertEqual(
            ResourceTable.imageScore(path: "res/x.png", density: 0xFFFF),
            ResourceTable.imageScore(path: "res/x.png", density: 0)
        )
        XCTAssertNil(ResourceTable.imageScore(path: "res/x.txt", density: 640))
    }

    func testMissingIconFallsBackToPackageLetterTile() throws {
        func tilePixel(_ package: String) throws -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
            let metadata = ApkMetadata(
                packageName: package, versionName: nil, versionCode: nil, minSdk: nil,
                targetSdk: nil, label: nil, permissions: [], architectures: [], dexCount: 0,
                signingSchemes: [], icon: .none, fileSize: 0, modified: nil, requiredSplitTypes: nil
            )
            let cg = try XCTUnwrap(ApkIconRenderer.finderCGImage(for: metadata, size: 108))
            let png = try XCTUnwrap(NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]))
            return pixel(png, x: 20, y: 20) // inside the squircle, clear of the letter
        }
        let first = try tilePixel("com.example.alpha")
        let second = try tilePixel("org.sample.beta")
        XCTAssertGreaterThan(first.a, 200)
        XCTAssertGreaterThan(second.a, 200)
        XCTAssertTrue(first.r != second.r || first.g != second.g || first.b != second.b)
        XCTAssertEqual(try tilePixel("com.example.alpha").r, first.r)
    }

    func testFinderStampVersionRoundTrip() throws {
        let file = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("adbble-icon-test-\(UUID().uuidString).apk")
        FileManager.default.createFile(atPath: file.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertNil(ApkFinderIcons.stampedVersion(file))
        ApkFinderIcons.setStampedVersion(file)
        XCTAssertEqual(ApkFinderIcons.stampedVersion(file), ApkFinderIcons.stampVersion)
    }
}
