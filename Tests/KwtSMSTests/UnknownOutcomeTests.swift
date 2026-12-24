// Unknown outcome and client reference, against a server on 127.0.0.1. Never calls the live API.

import XCTest
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
@testable import KwtSMS

private enum Reply {
    case http(Int, String)
    case close
    case reset
    case silent
    case redirect(Int)
}

/// Minimal HTTP server: reads one request at a time and answers as told.
private final class Server: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var held: [Int32] = []
    private let listener: Int32
    private let delay: TimeInterval
    let port: UInt16

    var requests: Int { lock.lock(); defer { lock.unlock() }; return count }
    var url: String { "http://127.0.0.1:\(port)/API/" }

    init(delay: TimeInterval = 0, _ reply: @escaping @Sendable (Int) -> Reply) {
        self.delay = delay
        #if canImport(Glibc)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = bind(fd, $0, length)
                _ = getsockname(fd, $0, &length)
            }
        }
        _ = listen(fd, 16)
        listener = fd
        port = UInt16(bigEndian: address.sin_port)

        Thread.detachNewThread { [self] in
            while true {
                let client = accept(listener, nil, nil)
                if client < 0 { return }
                Thread.detachNewThread { [self] in serve(client, reply) }
            }
        }
    }

    private func serve(_ client: Int32, _ reply: @Sendable (Int) -> Reply) {
        while readRequest(client) {
            lock.lock()
            count += 1
            let number = count
            lock.unlock()
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }

            switch reply(number) {
            case .http(let status, let body):
                let text = "HTTP/1.1 \(status) X\r\nContent-Type: application/json\r\n"
                    + "Content-Length: \(body.utf8.count)\r\n\r\n\(body)"
                _ = text.withCString { send(client, $0, strlen($0), 0) }
                continue
            case .redirect(let status):
                let text = "HTTP/1.1 \(status) X\r\nLocation: http://127.0.0.1:\(port)/API/again/\r\nContent-Length: 0\r\n\r\n"
                _ = text.withCString { send(client, $0, strlen($0), 0) }
                continue
            case .close:
                break
            case .reset:
                var option = linger(l_onoff: 1, l_linger: 0)
                setsockopt(client, SOL_SOCKET, SO_LINGER, &option, socklen_t(MemoryLayout<linger>.size))
            case .silent:
                lock.lock()
                held.append(client)
                lock.unlock()
                return
            }
            break
        }
        close(client)
    }

    private func readRequest(_ client: Int32) -> Bool {
        var data = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let got = recv(client, &buffer, buffer.count, 0)
            if got <= 0 { return false }
            data += buffer[0..<got]
            let text = String(decoding: data, as: UTF8.self)
            guard let end = text.range(of: "\r\n\r\n") else { continue }
            let length = text[..<end.lowerBound].components(separatedBy: "\r\n")
                .first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
            if text[end.upperBound...].utf8.count >= length { return true }
        }
    }

    deinit { held.forEach { _ = close($0) } }
}

final class UnknownOutcomeTests: XCTestCase {

    private func assertReused(_ result: SendResult, _ label: String, line: UInt = #line) {
        XCTAssertEqual(result.code, "REFERENCE_REUSED", label, line: line)
        XCTAssertEqual(result.description, "This client reference was already used for a different message.", label, line: line)
        XCTAssertEqual(result.action, "Use a new reference for each new message.", label, line: line)
    }

    func testRepliesThatAreNoVerdict() async {
        let cases: [(Int, String)] = [
            (300, "{\"result\":\"ERROR\",\"code\":\"ERR010\",\"description\":\"x\"}"),
            (307, "{\"result\":\"ERROR\",\"code\":\"ERR010\",\"description\":\"x\"}"),
            (307, "{\"result\":\"OK\",\"msg-id\":\"m1\",\"numbers\":1,\"points-charged\":1,\"balance-after\":9}"),
            (200, "{\"result\":null,\"code\":\"ERR010\"}"),
            (500, "{\"result\":null,\"code\":\"ERR010\"}"),
            (200, "{\"result\":null}"),
            (500, "{\"result\":\"OK\",\"msg-id\":\"m1\",\"numbers\":1,\"points-charged\":1,\"balance-after\":9}"),
            (503, "{\"result\":\"ERROR\",\"code\":\"X1\"}"),
        ]
        for (status, body) in cases {
            let server = Server { _ in .http(status, body) }
            let sms = await client(server.url)
            assertUnknown(await sms.send(mobile: number, message: "Hello"), "\(status) \(body)")
        }
    }

    func testRedirectDoesNotPostTheSendAgain() async {
        for status in [302, 307, 308] {
            let server = Server { $0 == 1 ? .redirect(status) : .http(200, Self.ok) }
            let sms = await client(server.url)
            assertUnknown(await sms.send(mobile: number, message: "Hello"), "\(status)")
            XCTAssertEqual(server.requests, 1, "\(status)")
        }
    }

    func testFinishedReferenceWithOtherContentIsRefused() async {
        let server = Server { $0 == 1 ? .http(200, Self.ok) : .close }
        let sms = await client(server.url)
        _ = await sms.send(mobile: number, message: "Hello", clientRef: "a")
        assertReused(await sms.send(mobile: number, message: "Another code", clientRef: "a"), "message")
        assertReused(await sms.send(mobile: "99900000002", message: "Hello", clientRef: "a"), "number")
        assertReused(await sms.send(mobile: number, message: "Hello", sender: "OTHER", clientRef: "a"), "sender")
        // The refusals left the first result in place.
        let again = await sms.send(mobile: number, message: "Hello", clientRef: "a")
        XCTAssertTrue(again.alreadySent)
        XCTAssertEqual(server.requests, 1)

        // The same holds for a reference with an unknown outcome.
        assertUnknown(await sms.send(mobile: number, message: "Hello", clientRef: "b"))
        assertReused(await sms.send(mobile: number, message: "Another code", clientRef: "b"), "unknown")
        XCTAssertEqual(server.requests, 2)
    }

    func testNumberOrderAndDuplicatesAreTheSameContent() async {
        let server = Server { _ in .http(200, Self.ok) }
        let sms = await client(server.url)
        _ = await sms.send(mobiles: [number, "99900000002"], message: "Hello", clientRef: "a")
        let again = await sms.send(mobiles: ["99900000002", "+" + number, "99900000002"], message: "Hello", clientRef: "a")
        XCTAssertTrue(again.alreadySent)
        assertReused(await sms.send(mobiles: [number], message: "Hello", clientRef: "a"), "fewer numbers")
        XCTAssertEqual(server.requests, 1)
    }

    func testRunningReferenceIsComparedAndNeverDropped() async {
        let release = DispatchSemaphore(value: 0)
        let server = Server {
            if $0 == 1 { release.wait() }
            return .http(200, Self.ok)
        }
        let sms = await client(server.url, timeout: 120)
        let phone = number
        let first = Task { await sms.send(mobile: phone, message: "Hello", clientRef: "a") }
        while server.requests == 0 { try? await Task.sleep(nanoseconds: 10_000_000) }

        assertReused(await sms.send(mobile: number, message: "Another code", clientRef: "a"), "running")
        for i in 0..<1000 { _ = await sms.send(mobile: number, message: "Hello", clientRef: "\(i)") }
        let second = await sms.send(mobile: number, message: "Hello", clientRef: "a")
        XCTAssertEqual(second.code, "SEND_IN_PROGRESS")
        // The oldest finished reference made room instead.
        let oldest = await sms.send(mobile: number, message: "Hello", clientRef: "0")
        XCTAssertFalse(oldest.alreadySent)

        release.signal()
        let done = await first.value
        XCTAssertEqual(done.result, "OK")
    }

    func testSendOfManyNumbersListsTheFailedBatches() async {
        let server = Server {
            switch $0 {
            case 2: return .close
            case 3: return .http(200, #"{"result":"ERROR","code":"ERR010","description":"zero"}"#)
            default: return .http(200, Self.ok)
            }
        }
        let sms = await client(server.url)
        let numbers = (1...450).map { String(format: "999%08d", $0) }
        let result = await sms.send(mobiles: numbers, message: "Hello")
        XCTAssertEqual(result.result, "PARTIAL")
        XCTAssertEqual(result.errors.map { $0.batch }, [2, 3])
        XCTAssertEqual(result.errors.map { $0.code }, ["UNKNOWN_OUTCOME", "ERR010"])
    }


    func testErr038IsFinalAndFreesTheClientRef() async {
        let server = Server { $0 == 1 ? .http(406, #"{"result":"ERROR","code":"ERR038","description":"blocked"}"#) : .http(200, Self.ok) }
        let sms = await client(server.url)
        let result = await sms.send(mobile: number, message: "Hello", clientRef: "a")
        XCTAssertEqual(result.result, "ERROR")
        XCTAssertEqual(result.code, "ERR038")
        XCTAssertEqual(result.description, "blocked")
        XCTAssertEqual(result.action, apiErrors["ERR038"])
        XCTAssertEqual(server.requests, 1)
        let again = await sms.send(mobile: number, message: "Hello", clientRef: "a")
        XCTAssertEqual(again.result, "OK")
        XCTAssertEqual(server.requests, 2)
    }

    func testBlockedNumbersAreReadAlsoOnARepeatedRef() async {
        let body = #"{"result":"OK","msg-id":"abc","numbers":1,"blocked-numbers":["99900000002"],"new-field":1}"#
        let server = Server { $0 == 1 ? .http(200, body) : .http(200, Self.ok) }
        let sms = await client(server.url)
        for repeated in [false, true] {
            let result = await sms.send(mobiles: [number, "99900000002"], message: "Hello", clientRef: "a")
            XCTAssertEqual(result.result, "OK")
            XCTAssertEqual(result.alreadySent, repeated)
            XCTAssertEqual(result.blockedNumbers, ["99900000002"])
        }
        let other = await sms.send(mobile: number, message: "Hello")
        XCTAssertEqual(other.blockedNumbers, [])
    }

    func testBlockedNumbersOfAllBatchesAreJoined() async {
        let server = Server {
            .http(200, #"{"result":"OK","msg-id":"m","numbers":1,"blocked-numbers":["9990000000\#($0)"]}"#)
        }
        let sms = await client(server.url)
        let numbers = (1...201).map { String(format: "999%08d", $0) }
        let result = await sms.send(mobiles: numbers, message: "Hello")
        XCTAssertEqual(result.blockedNumbers, ["99900000001", "99900000002"])
        let bulk = await sms.sendBulk(mobiles: numbers, message: "Hello")
        XCTAssertEqual(bulk.blockedNumbers, ["99900000003", "99900000004"])
    }

    // Country code 999 is unassigned, so this can never be a real number.
    private let number = "99900000001"
    private static let ok = #"{"result":"OK","msg-id":"abc","numbers":1,"points-charged":1,"balance-after":9}"#

    private func client(_ url: String, timeout: TimeInterval = 10) async -> KwtSMS {
        let sms = KwtSMS(username: "swift_username", password: "swift_password", testMode: true, logFile: "")
        await sms.useServer(url, timeout: timeout)
        return sms
    }

    private func assertUnknown(_ result: SendResult, _ label: String = "", line: UInt = #line) {
        XCTAssertEqual(result.result, "ERROR", label, line: line)
        XCTAssertEqual(result.code, "UNKNOWN_OUTCOME", "\(label) \(result.description ?? "")", line: line)
        XCTAssertEqual(result.action, unknownOutcomeAction, label, line: line)
    }

    // A request that never left keeps today's network error: no code, no action.
    private func assertNotSent(_ result: SendResult, line: UInt = #line) {
        XCTAssertEqual(result.result, "ERROR", line: line)
        XCTAssertNil(result.code, result.description ?? "", line: line)
        XCTAssertTrue(result.description?.hasPrefix("Network error: ") ?? false, result.description ?? "", line: line)
    }

    func testReadTimeoutIsUnknown() async {
        let server = Server { _ in .silent }
        let sms = await client(server.url, timeout: 1)
        assertUnknown(await sms.send(mobile: number, message: "Hello"))
        XCTAssertEqual(server.requests, 1)
    }

    func testClosedAndResetConnectionsAreUnknown() async {
        for reply in [Reply.close, Reply.reset] {
            let server = Server { _ in reply }
            let sms = await client(server.url)
            assertUnknown(await sms.send(mobile: number, message: "Hello"), "\(reply)")
            XCTAssertEqual(server.requests, 1, "\(reply)")
        }
    }

    func testDroppedSecondSendIsNotResent() async {
        let server = Server { $0 == 1 ? .http(200, Self.ok) : .close }
        let sms = await client(server.url)
        let first = await sms.send(mobile: number, message: "Hello")
        XCTAssertEqual(first.result, "OK")
        assertUnknown(await sms.send(mobile: number, message: "Hello again"))
        XCTAssertEqual(server.requests, 2)
    }

    func testUnclearRepliesAreUnknown() async {
        let cases: [(Int, String)] = [
            (500, ""), (502, "<html>bad gateway</html>"), (500, #"{"result":"ERROR"}"#),
            (503, #"{"result":"OK"}"#), (200, ""), (200, "not json"), (200, "[1]"),
            (200, #"{"message":"hi"}"#), (403, "<html>blocked</html>"),
        ]
        for (status, body) in cases {
            let server = Server { _ in .http(status, body) }
            let sms = await client(server.url)
            assertUnknown(await sms.send(mobile: number, message: "Hello"), "\(status) \(body)")
        }
    }

    func testApiErrorCodeStays() async {
        for status in [200, 403, 500] {
            let server = Server { _ in .http(status, #"{"result":"ERROR","code":"ERR010","description":"zero"}"#) }
            let sms = await client(server.url)
            let result = await sms.send(mobile: number, message: "Hello")
            XCTAssertEqual(result.code, "ERR010", "\(status)")
        }
    }

    func testConnectionRefusedIsNetworkError() async {
        let sms = await client("http://127.0.0.1:1/API/")
        assertNotSent(await sms.send(mobile: number, message: "Hello"))
    }

    func testDnsFailureIsNetworkError() async {
        let sms = await client("http://kwtsms.invalid/API/", timeout: 60)
        assertNotSent(await sms.send(mobile: number, message: "Hello"))
    }

    func testTlsFailureIsNetworkError() async {
        // The server hangs up in the middle of the handshake.
        let listener = HangUp()
        let sms = await client("https://127.0.0.1:\(listener.port)/API/")
        let result = await sms.send(mobile: number, message: "Hello")
        #if canImport(FoundationNetworking)
        // The wording depends on the libcurl version; one that does not name the handshake stays unknown.
        if result.code != nil { return assertUnknown(result) }
        #endif
        assertNotSent(result)
    }

    #if canImport(FoundationNetworking)
    func testOnlyHandshakeMessagesCountAsNotSent() {
        func unknown(_ text: String) -> URLError {
            URLError(.unknown, userInfo: [NSLocalizedDescriptionKey: text])
        }
        XCTAssertTrue(failedBeforeSending(unknown("SSL certificate problem: self-signed certificate")))
        XCTAssertFalse(failedBeforeSending(unknown("OpenSSL SSL_read: unexpected eof while reading")))
    }
    #endif

    func testOtherCallsKeepTheirErrors() async {
        let server = Server { _ in .http(500, "") }
        let sms = await client(server.url)
        let result = await apiStatus(sms, server.url)
        XCTAssertTrue(result is KwtSMSError, "\(String(describing: result))")
    }

    private func apiStatus(_ sms: KwtSMS, _ url: String) async -> Error? {
        do {
            _ = try await apiRequest(endpoint: "status", payload: [:], baseURL: url)
            return nil
        } catch {
            return error
        }
    }

    func testBadClientRefSendsNothing() async {
        let server = Server { _ in .http(200, Self.ok) }
        let sms = await client(server.url)
        for ref in ["", String(repeating: "x", count: 129)] {
            let result = await sms.send(mobile: number, message: "Hello", clientRef: ref)
            XCTAssertEqual(result.code, "ERR_INVALID_INPUT")
        }
        XCTAssertEqual(server.requests, 0)
    }

    func testSameClientRefAfterOkSendsNothing() async {
        let server = Server { _ in .http(200, Self.ok) }
        let sms = await client(server.url)
        let ref = String(repeating: "x", count: 128)
        let first = await sms.send(mobile: number, message: "Hello", clientRef: ref)
        let second = await sms.send(mobiles: [number], message: "Hello", clientRef: ref)
        XCTAssertFalse(first.alreadySent)
        XCTAssertTrue(second.alreadySent)
        XCTAssertNotNil(second.note)
        XCTAssertEqual(second.msgId, "abc")
        XCTAssertEqual(server.requests, 1)
    }

    func testSameClientRefAfterUnknownSendsNothing() async {
        let server = Server { _ in .close }
        let sms = await client(server.url)
        assertUnknown(await sms.send(mobile: number, message: "Hello", clientRef: "r1"))
        let second = await sms.send(mobile: number, message: "Hello", clientRef: "r1")
        assertUnknown(second)
        XCTAssertFalse(second.alreadySent)
        XCTAssertEqual(server.requests, 1)
    }

    func testSameClientRefWhileRunningIsInProgress() async {
        let server = Server(delay: 1) { _ in .http(200, Self.ok) }
        let sms = await client(server.url)
        let phone = number
        async let a = sms.send(mobile: phone, message: "Hello", clientRef: "r1")
        async let b = sms.send(mobile: phone, message: "Hello", clientRef: "r1")
        let results = await [a, b]
        XCTAssertEqual(results.filter { $0.result == "OK" }.count, 1)
        XCTAssertEqual(results.filter { $0.code == "SEND_IN_PROGRESS" }.count, 1)
        XCTAssertEqual(server.requests, 1)
    }

    func testClientRefIsFreeAfterApiAndNetworkError() async {
        let server = Server { $0 == 1 ? .http(200, #"{"result":"ERROR","code":"ERR008"}"#) : .http(200, Self.ok) }
        let sms = await client("http://127.0.0.1:1/API/")
        assertNotSent(await sms.send(mobile: number, message: "Hello", clientRef: "r1"))
        await sms.useServer(server.url)
        let refused = await sms.send(mobile: number, message: "Hello", clientRef: "r1")
        XCTAssertEqual(refused.code, "ERR008")
        let sent = await sms.send(mobile: number, message: "Hello", clientRef: "r1")
        XCTAssertEqual(sent.result, "OK")
        XCTAssertEqual(server.requests, 2)
    }

    func testOnlyTheLast1000ClientRefsAreKept() async {
        let server = Server { _ in .http(200, Self.ok) }
        let sms = await client(server.url)
        for i in 0...1000 {
            _ = await sms.send(mobile: number, message: "Hello", clientRef: "r\(i)")
        }
        let kept = await sms.send(mobile: number, message: "Hello", clientRef: "r1")
        let dropped = await sms.send(mobile: number, message: "Hello", clientRef: "r0")
        XCTAssertTrue(kept.alreadySent)
        XCTAssertFalse(dropped.alreadySent)
        XCTAssertEqual(server.requests, 1002)
    }

    private func numbers(_ count: Int) -> [String] {
        (0..<count).map { String(99_900_000_001 + $0) }
    }

    func testClientRefWithOver200NumbersSendsNothing() async {
        let server = Server { _ in .http(200, Self.ok) }
        let sms = await client(server.url)
        let result = await sms.send(mobiles: numbers(201), message: "Hello", clientRef: "r1")
        XCTAssertEqual(result.code, "ERR_INVALID_INPUT")
        XCTAssertEqual(server.requests, 0)
    }

    func testClientRefCountsNumbersAfterDuplicatesAreRemoved() async {
        let server = Server { _ in .http(200, Self.ok) }
        let sms = await client(server.url)
        let result = await sms.send(mobiles: numbers(200) + numbers(5), message: "Hello", clientRef: "r1")
        XCTAssertEqual(result.result, "OK")
        XCTAssertEqual(server.requests, 1)
    }

    func testBulkWithNothingAcceptedAndALostBatchIsUnknown() async {
        for firstIsApiError in [false, true] {
            let server = Server { n in
                firstIsApiError && n == 1 ? .http(200, #"{"result":"ERROR","code":"ERR010"}"#) : .close
            }
            let sms = await client(server.url)
            let bulk = await sms.sendBulk(mobiles: numbers(250), message: "Hello")
            XCTAssertEqual(bulk.result, "ERROR")
            XCTAssertEqual(bulk.code, "UNKNOWN_OUTCOME")
            XCTAssertEqual(bulk.action, unknownOutcomeAction)
            XCTAssertEqual(bulk.errors.count, 2)
        }
        let server = Server { _ in .close }
        let sms = await client(server.url)
        assertUnknown(await sms.send(mobiles: numbers(250), message: "Hello"))
    }

    func testBulkListsTheLostBatchAndContinues() async {
        let server = Server { $0 == 2 ? .close : .http(200, Self.ok) }
        let sms = await client(server.url)
        let result = await sms.sendBulk(mobiles: numbers(450), message: "Hello")
        XCTAssertEqual(result.result, "PARTIAL")
        XCTAssertEqual(result.errors.map { $0.batch }, [2])
        XCTAssertEqual(result.errors.first?.code, "UNKNOWN_OUTCOME")
        XCTAssertEqual(result.errors.first?.action, unknownOutcomeAction)
        XCTAssertEqual(result.msgIds.count, 2)
        XCTAssertEqual(server.requests, 3)
    }
}

/// Reads the first bytes of a TLS handshake, then closes.
private final class HangUp: @unchecked Sendable {
    let port: UInt16

    init() {
        #if canImport(Glibc)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = bind(fd, $0, length)
                _ = getsockname(fd, $0, &length)
            }
        }
        _ = listen(fd, 4)
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread {
            let client = accept(fd, nil, nil)
            if client < 0 { return }
            var buffer = [UInt8](repeating: 0, count: 4096)
            _ = recv(client, &buffer, buffer.count, 0)
            close(client)
            close(fd)
        }
    }
}
