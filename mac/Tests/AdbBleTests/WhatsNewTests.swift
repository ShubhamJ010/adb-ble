import XCTest
@testable import AdbBle

/// `WhatsNewStore.parse` reads the bundled CHANGELOG.md, so its section
/// selection and entry parsing are the contract with release notes.
final class WhatsNewTests: XCTestCase {
    private let promoted = """
    # Changelog

    ## [Unreleased]

    ## 0.0.68 (26 Dec 2026)

    ### Features

    1. **Adaptive notes**: Panel fits short displays.

    ## 0.0.67 (21 Dec 2026)

    ### Fixes

    1. **Legacy fix**: Still there.
    """

    func testParsesNumberedSectionsEntriesAndMultiline() {
        let text = """

        ## [Unreleased]

        ### Breaking changes

        1. **First lead**: First line of detail
           continues on the next line.

        ### Features

        1. **Feature lead**: Feature detail.

        ### Fixes

        1. **Fix lead**: Fix detail.

        ## 0.0.67 (21 Dec 2026)

        - **Old**: Ignored while Unreleased has entries.
        """
        let release = WhatsNewStore.parse(text, version: "0.0.67")

        XCTAssertEqual(release?.title, "Unreleased")
        XCTAssertEqual(release?.date, nil)
        XCTAssertEqual(release?.isUnreleased, true)
        XCTAssertEqual(release?.sections.map(\.kind), [.breaking, .features, .fixes])
        XCTAssertEqual(
            release?.sections.first?.entries.first?.lead,
            "First lead"
        )
        XCTAssertEqual(
            release?.sections.first?.entries.first?.detail,
            "First line of detail continues on the next line."
        )
        XCTAssertEqual(release?.entryCount, 3)
        XCTAssertEqual(release?.sections[1].entries.first?.lead, "Feature lead")
        XCTAssertEqual(release?.sections[2].entries.first?.detail, "Fix detail.")
    }

    func testEmptyUnreleasedFallsBackToExactVersion() {
        let release = WhatsNewStore.parse(promoted, version: "0.0.68")

        XCTAssertEqual(release?.title, "0.0.68")
        XCTAssertEqual(release?.date, "26 Dec 2026")
        XCTAssertEqual(release?.isUnreleased, false)
        XCTAssertEqual(release?.sections.map(\.kind), [.features])
        XCTAssertEqual(release?.sections.first?.entries.first?.lead, "Adaptive notes")
        XCTAssertEqual(release?.entryCount, 1)
    }

    func testVersionMatchRequiresExactToken() {
        XCTAssertNil(WhatsNewStore.parse(promoted, version: "0.0.6"))
        XCTAssertNotNil(WhatsNewStore.parse(promoted, version: "0.0.68"))
        XCTAssertNotNil(WhatsNewStore.parse(promoted, version: "0.0.67"))
    }

    func testLegacyBulletEntriesParse() {
        let legacyText = """

        ## 0.0.67 (21 Dec 2026)

        - **Legacy bullet**: Old release notes use bullet lists.
        """
        XCTAssertNil(WhatsNewStore.parse(legacyText, version: "0.0.67"))

        let legacyFixes = """

        ## 0.0.66 (20 Dec 2026)

        ### Fixes

        - **Legacy bullet**: Old release notes use bullet lists.
          Second line detail.
        """
        let parsed = WhatsNewStore.parse(legacyFixes, version: "0.0.66")
        XCTAssertEqual(parsed?.sections.map(\.kind), [.fixes])
        XCTAssertEqual(parsed?.sections.first?.entries.first?.lead, "Legacy bullet")
        XCTAssertEqual(parsed?.sections.first?.entries.first?.detail, "Old release notes use bullet lists. Second line detail.")
    }

    func testParagraphWithoutLeadKeepsDetail() {
        let text = """

        ## [Unreleased]

        ### Fixes

        1. Plain detail without lead
           continues here.
        """
        let release = WhatsNewStore.parse(text, version: "0.0.67")
        XCTAssertEqual(release?.sections.first?.entries.first?.lead, "")
        XCTAssertEqual(release?.sections.first?.entries.first?.detail, "Plain detail without lead continues here.")
    }

    func testParseReturnsNilWithoutEntries() {
        XCTAssertNil(WhatsNewStore.parse("# Changelog\n\n## [Unreleased]\n\n## 0.0.67 (21 Dec 2026)\n", version: "0.0.67"))
        XCTAssertNil(WhatsNewStore.parse("", version: "0.0.67"))
    }

    func testLayoutClampsHeightToVisibleFrame() {
        XCTAssertEqual(WhatsNewLayout.width, 680)
        XCTAssertEqual(WhatsNewLayout.preferredHeight, 720)
        XCTAssertEqual(WhatsNewLayout.height(visibleHeight: 1200), 720)
        XCTAssertEqual(WhatsNewLayout.height(visibleHeight: 720), 656)
        XCTAssertEqual(WhatsNewLayout.height(visibleHeight: 400), 336)
        XCTAssertEqual(WhatsNewLayout.height(visibleHeight: 100), WhatsNewLayout.minimumHeight)
        XCTAssertEqual(WhatsNewLayout.height(visibleHeight: 0), WhatsNewLayout.preferredHeight)
    }
}
