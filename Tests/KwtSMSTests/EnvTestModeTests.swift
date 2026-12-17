// FILE:      Tests/KwtSMSTests/EnvTestModeTests.swift
// WHAT:      Unit tests for KWTSMS_TEST_MODE parsing in fromEnv.
// WHY:       1, true, yes, on (any case, spaces ignored) = test mode; everything else = live.
// USAGE:     swift test --filter EnvTestModeTests
// DEPENDS:   no network, no credentials.

import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import KwtSMS

final class EnvTestModeTests: XCTestCase {

    private func parse(_ value: String) -> Bool {
        let saved = ProcessInfo.processInfo.environment["KWTSMS_TEST_MODE"]
        setenv("KWTSMS_TEST_MODE", value, 1)
        defer {
            if let saved = saved { setenv("KWTSMS_TEST_MODE", saved, 1) } else { unsetenv("KWTSMS_TEST_MODE") }
        }
        // Missing env file: only process variables are read.
        return KwtSMS.fromEnv(envFile: "no-such-file.env").testMode
    }

    func testTestModeOn() {
        for value in ["1", "true", "yes", "on", "Yes", " TRUE "] {
            XCTAssertTrue(parse(value), "KWTSMS_TEST_MODE=\(value)")
        }
    }

    func testTestModeOff() {
        // "" is empty: falls back to the default "0", so live.
        for value in ["no", "0", "off", ""] {
            XCTAssertFalse(parse(value), "KWTSMS_TEST_MODE=\(value)")
        }
    }
}
