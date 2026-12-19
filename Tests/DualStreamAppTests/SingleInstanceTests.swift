import XCTest
@testable import DualStream

final class SingleInstanceTests: XCTestCase {
    private typealias C = SingleInstance.Candidate

    func testFirstLaunchedCopyStays() {
        let early = C(pid: 900, launchDate: Date(timeIntervalSince1970: 100))
        let late = C(pid: 100, launchDate: Date(timeIntervalSince1970: 107))
        XCTAssertEqual(SingleInstance.keeper(among: [late, early]), early)
    }

    func testSameLaunchTimeKeepsLowestPid() {
        let date = Date(timeIntervalSince1970: 100)
        let a = C(pid: 501, launchDate: date)
        let b = C(pid: 502, launchDate: date)
        XCTAssertEqual(SingleInstance.keeper(among: [b, a]), a)
        XCTAssertEqual(SingleInstance.keeper(among: [a, b]), a)
    }

    func testMissingLaunchDateFallsBackToPid() {
        let a = C(pid: 10, launchDate: nil)
        let b = C(pid: 20, launchDate: Date())
        XCTAssertEqual(SingleInstance.keeper(among: [b, a]), a)
    }

    func testAloneStays() {
        let me = C(pid: 42, launchDate: Date())
        XCTAssertEqual(SingleInstance.keeper(among: [me]), me)
    }
}
