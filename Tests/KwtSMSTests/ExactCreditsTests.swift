// FILE:      Tests/KwtSMSTests/ExactCreditsTests.swift
// CREATED:   2026-12-09 15:38 +03
// TASK:      #2172
// AUTHOR:    M Alhassoun
// WHAT:      *-exact credit fields: the plain key takes the exact value; answers without them are unchanged.
// WHY:       accounts with a credit factor above 1.00 get rounded plain fields plus decimal *-exact fields.
// USAGE:     swift test --filter ExactCreditsTests
// DEPENDS:   no network, no credentials.

import XCTest
@testable import KwtSMS

final class ExactCreditsTests: XCTestCase {

    private func load(_ json: String) throws -> [String: Any] {
        let obj = try JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
        return preferExactCredits(obj)
    }

    // 2026-12-09 15:38 +03: prefer *-exact credit fields (#2172)
    func testBalanceExactWins() throws {
        let r = try load("{\"result\":\"OK\",\"available\":44,\"purchased\":0,\"available-exact\":44.5,\"purchased-exact\":0}")
        XCTAssertEqual(asDouble(r["available"]), 44.5)
        XCTAssertEqual(asDouble(r["purchased"]), 0.0)
        XCTAssertEqual(asDouble(r["available-exact"]), 44.5)
    }

    // 2026-12-09 15:38 +03: prefer *-exact credit fields (#2172)
    func testSendExactWins() throws {
        let r = try load("{\"result\":\"OK\",\"numbers\":1,\"points-charged\":3,\"balance-after\":44,\"points-charged-exact\":2.5,\"balance-after-exact\":44.5}")
        XCTAssertEqual(asDouble(r["points-charged"]), 2.5)
        XCTAssertEqual(asDouble(r["balance-after"]), 44.5)
        XCTAssertEqual(asDouble(r["points-charged-exact"]), 2.5)
    }

    // 2026-12-09 15:38 +03: prefer *-exact credit fields (#2172)
    func testNoExactKeysUnchanged() throws {
        let r = try load("{\"result\":\"OK\",\"numbers\":1,\"points-charged\":3,\"balance-after\":44}")
        XCTAssertEqual(asDouble(r["points-charged"]), 3.0)
        XCTAssertEqual(asDouble(r["balance-after"]), 44.0)
        XCTAssertNil(r["points-charged-exact"])
    }
}
