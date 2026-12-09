import XCTest
@testable import DualStream

final class ReleaseNotesTests: XCTestCase {
    private let sample = """
    ### Build 36 — PSN profile card
    - **Your PlayStation profile in Settings › PSN account**: your PSN avatar, your `online ID`.
    - The profile is refreshed once a day.

    ### Build 35 — Smoother Wi-Fi
    - **Fewer stutters**: on Wi-Fi.

    ### Build 34 — Settings overhaul
    - Older entry, see [the site](https://example.com).
    """

    func testOnlyNewerBuildsAreKept() {
        let notes = ReleaseNotes.parse(sample, newerThanBuild: 35)
        XCTAssertEqual(notes.blocks.map(\.kind), [.heading, .bullet, .bullet])
        XCTAssertEqual(notes.blocks[0].text, "Build 36 — PSN profile card")
        XCTAssertEqual(notes.blocks[1].lead, "Your PlayStation profile in Settings › PSN account")
        XCTAssertEqual(notes.blocks[1].text, "your PSN avatar, your online ID.")
        XCTAssertNil(notes.blocks[2].lead)
    }

    func testEverythingShownWhenNoBuildIsNewer() {
        let notes = ReleaseNotes.parse(sample, newerThanBuild: 99)
        XCTAssertEqual(notes.blocks.filter { $0.kind == .heading }.count, 3)
        XCTAssertEqual(notes.blocks.last?.text, "Older entry, see the site.")
    }

    func testNotesWithoutBuildHeadings() {
        let notes = ReleaseNotes.parse("Plain **text**\n- item", newerThanBuild: 3)
        XCTAssertEqual(notes.blocks.map(\.text), ["Plain text", "item"])
    }
}
