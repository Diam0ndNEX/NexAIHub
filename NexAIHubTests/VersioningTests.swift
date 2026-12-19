import XCTest
@testable import NexAIHub

/// M19: version plumbing ("version (build)", app-vs-bridge compatibility
/// in plain words) and the CHANGELOG.md parser behind Settings > What's new.
final class VersioningTests: XCTestCase {
    // MARK: parse

    func testParseFullVersion() {
        let v = Versioning.parse("2.0.0")
        XCTAssertEqual(v?.major, 2)
        XCTAssertEqual(v?.minor, 0)
        XCTAssertEqual(v?.patch, 0)
    }

    func testParseShortVersionsFillWithZeroes() {
        let two = Versioning.parse("2.0")
        XCTAssertEqual(two?.major, 2)
        XCTAssertEqual(two?.minor, 0)
        XCTAssertEqual(two?.patch, 0)
        let one = Versioning.parse("3")
        XCTAssertEqual(one?.major, 3)
        XCTAssertEqual(one?.minor, 0)
        XCTAssertEqual(one?.patch, 0)
    }

    func testParseIgnoresBuildSuffix() {
        // "2.0.0 (47)" is the display form; parse must still read 2.0.0.
        let v = Versioning.parse("2.0.0 (47)")
        XCTAssertEqual(v?.major, 2)
        XCTAssertEqual(v?.minor, 0)
        XCTAssertEqual(v?.patch, 0)
    }

    func testParseInvalidReturnsNil() {
        XCTAssertNil(Versioning.parse("abc"))
        XCTAssertNil(Versioning.parse("2.x.0"))
        XCTAssertNil(Versioning.parse(""))
    }

    // MARK: milestone comparison

    func testComparesMilestone() {
        XCTAssertEqual(Versioning.comparesMilestone("2.0.0", "2.0.0"),
                       .orderedSame)
        // Patch levels may differ — only the milestone (major.minor) matters.
        XCTAssertEqual(Versioning.comparesMilestone("2.0.1", "2.0.0"),
                       .orderedSame)
        XCTAssertEqual(Versioning.comparesMilestone("2.0.0", "2.1.0"),
                       .orderedAscending)
        XCTAssertEqual(Versioning.comparesMilestone("2.1.0", "2.0.0"),
                       .orderedDescending)
        XCTAssertEqual(Versioning.comparesMilestone("3.0.0", "2.9.9"),
                       .orderedDescending)
        XCTAssertNil(Versioning.comparesMilestone("garbage", "2.0.0"))
    }

    // MARK: compatibility message

    func testCompatibilityNilWhenFitTogether() {
        XCTAssertNil(Versioning.compatibilityMessage(appVersion: "2.0.0",
                                                     bridgeVersion: nil))
        XCTAssertNil(Versioning.compatibilityMessage(appVersion: "2.0.0",
                                                     bridgeVersion: ""))
        // Same milestone, different patches: fine.
        XCTAssertNil(Versioning.compatibilityMessage(appVersion: "2.0.0",
                                                     bridgeVersion: "2.0.3"))
    }

    func testCompatibilitySaysUpdateAppWhenBridgeIsNewer() {
        // Bridge 2.1.0 > app 2.0.0: the APP is the stale side.
        let message = Versioning.compatibilityMessage(appVersion: "2.0.0",
                                                      bridgeVersion: "2.1.0")
        XCTAssertNotNil(message)
        XCTAssertTrue(message?.contains("Update the app") == true,
                      "plain words must say which side to update: \(message ?? "")")
    }

    func testCompatibilitySaysUpdateBridgeWhenAppIsNewer() {
        // App 2.1.0 > bridge 2.0.0: the BRIDGE is the stale side.
        let message = Versioning.compatibilityMessage(appVersion: "2.1.0",
                                                      bridgeVersion: "2.0.0")
        XCTAssertNotNil(message)
        XCTAssertTrue(message?.contains("Update the bridge") == true,
                      "plain words must say which side to update: \(message ?? "")")
    }

    // MARK: display string

    func testVersionBuildString() {
        // "2.0.0 (47)" — what Settings and onboarding show.
        let shown = Versioning.appVersionBuild
        XCTAssertTrue(shown.contains("(") && shown.contains(")"),
                      "version (build) form expected, got: \(shown)")
        XCTAssertFalse(shown.isEmpty)
    }

    // MARK: changelog parsing

    func testChangelogParseFixture() {
        let markdown = """
        # Changelog

        Intro text that is not an entry.

        ## 2.0.0 - 2026-12-19
        - First new thing
        - Second new thing

        ## 1.0.0 - 2026-12-13
        * Old thing with a star bullet
        """
        let entries = Changelog.parse(markdown)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].version, "2.0.0")
        XCTAssertEqual(entries[0].date, "2026-12-19")
        XCTAssertEqual(entries[0].lines, ["First new thing", "Second new thing"])
        XCTAssertEqual(entries[1].version, "1.0.0")
        XCTAssertEqual(entries[1].lines, ["Old thing with a star bullet"])
    }

    func testChangelogParseEmpty() {
        XCTAssertEqual(Changelog.parse("").count, 0)
        XCTAssertEqual(Changelog.parse("# Changelog\n\nno entries here").count, 0)
    }

    /// The bundled CHANGELOG.md must exist in the app bundle and its
    /// newest entry must be the app's own version — the in-app What's
    /// new and the repo file can never drift apart.
    func testBundledChangelogMatchesAppVersion() {
        let entries = Changelog.entries()
        XCTAssertFalse(entries.isEmpty,
                       "CHANGELOG.md must be bundled with the app")
        XCTAssertEqual(entries.first?.version, Versioning.appVersion,
                       "newest changelog entry must be the shipped version")
    }
}