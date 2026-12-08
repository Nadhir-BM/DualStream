import XCTest
@testable import DualStreamKit

/// Live check against Sony's servers and a real PS4 (main PS4 of the account). Skipped unless
/// DS_LIVE_PSN_TOKEN and DS_LIVE_PSN_ACCOUNT (base64) are set. Logs no token or identifier.
final class PS4LivePSNTests: XCTestCase {
    func testPS4ThroughPSN() throws {
        let env = ProcessInfo.processInfo.environment
        guard let token = env["DS_LIVE_PSN_TOKEN"], let accountB64 = env["DS_LIVE_PSN_ACCOUNT"],
              let account = Data(base64Encoded: accountB64), account.count == 8 else {
            throw XCTSkip("live PSN test not configured")
        }
        let logger = DSTelemetryLogger()
        logger.setSink { rec in print("LIVE [\(rec.message)]") }
        let start = Date()
        let connection = DSInternetConnection(
            target: DSInternetTarget(accessToken: token, accountIDBytes: account, consoleDUIDHex: ""),
            platform: .ps4Modern, logger: logger)
        defer { connection.close() }
        do {
            try connection.establish(accountIDBytes: account)
            print(String(format: "LIVE STEP establish OK in %.1f s (PS4 woke, joined, control hole punched, PSN registration accepted)", Date().timeIntervalSince(start)))
            let (nonce, response) = try connection.requestSessionNonce(platform: .ps4Modern)
            print("LIVE STEP sess/init HTTP \(response.statusCode) nonce: \(nonce != nil) RP-Version: \(response.value(caseInsensitive: "RP-Version") ?? "-")")
            XCTAssertNotNil(nonce)
        } catch {
            print("LIVE FAILED after \(String(format: "%.1f", Date().timeIntervalSince(start))) s: \(error.localizedDescription)")
            throw error
        }
    }
}
