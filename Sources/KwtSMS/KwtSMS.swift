import Foundation

// MARK: - Response types

/// Result from the `verify()` method.
public struct VerifyResult: Sendable {
    public let ok: Bool
    public let balance: Double?
    public let error: String?
}

/// Result from a single-batch `send()` call (up to 200 numbers).
public struct SendResult: Sendable {
    public let result: String
    public let msgId: String?
    public let numbers: Int?
    public let pointsCharged: Double? // Int? -> Double?, keep decimal credits
    public let balanceAfter: Double?
    public let unixTimestamp: Int?
    public let code: String?
    public let description: String?
    public let action: String?
    public let invalid: [InvalidEntry]
    /// True when this is the stored OK result of an earlier send with the same `clientRef`.
    public internal(set) var alreadySent: Bool = false
    /// Set together with `alreadySent`.
    public internal(set) var note: String? = nil
    /// Failed batches of a send to more than 200 numbers (batch 1 is the first 200); empty otherwise.
    public internal(set) var errors: [BatchError] = []
    /// Numbers that got no SMS and cost nothing because their owner blocked them; empty when none.
    public internal(set) var blockedNumbers: [String] = []
}

/// Result from a bulk `send()` call (>200 numbers, auto-batched).
public struct BulkSendResult: Sendable {
    public let result: String  // "OK", "PARTIAL", or "ERROR"
    public let bulk: Bool
    public let batches: Int
    public let numbers: Int
    public let pointsCharged: Double // Int -> Double, keep decimal credits
    public let balanceAfter: Double?
    public let msgIds: [String]
    public let errors: [BatchError]
    public let invalid: [InvalidEntry]
    public let code: String?
    public let description: String?
    public internal(set) var action: String? = nil
    /// Numbers of all batches that got no SMS because their owner blocked them; empty when none.
    public internal(set) var blockedNumbers: [String] = []
}

/// Error from a single batch within a bulk send.
public struct BatchError: Sendable {
    public let batch: Int
    public let code: String
    public let description: String
    public internal(set) var action: String? = nil
}

/// Result from the `validate()` method.
public struct ValidateResult: @unchecked Sendable {
    public let ok: [String]
    public let er: [String]
    public let nr: [String]
    public let rejected: [InvalidEntry]
    public let error: String?
    public let raw: [String: Any]?
}

/// Result from the `senderIds()` method.
public struct SenderIdResult: Sendable {
    public let result: String
    public let senderIds: [String]
    public let code: String?
    public let description: String?
    public let action: String?
}

/// Result from the `coverage()` method.
public struct CoverageResult: Sendable {
    public let result: String
    public let prefixes: [String]
    public let code: String?
    public let description: String?
    public let action: String?
}

/// Result from the `status()` method.
public struct StatusResult: Sendable {
    public let result: String
    public let status: String?
    public let statusDescription: String?
    public let code: String?
    public let description: String?
    public let action: String?
}

/// A single delivery report entry.
public struct DeliveryReportEntry: Sendable {
    public let number: String
    public let status: String
}

/// Result from the `deliveryReport()` method.
public struct DeliveryReportResult: Sendable {
    public let result: String
    public let report: [DeliveryReportEntry]
    public let code: String?
    public let description: String?
    public let action: String?
}

// MARK: - KwtSMS Client

// DocC sample number replaced by placeholder 965XXXXXXXX (old one is a real person).
/// kwtSMS API client for sending SMS messages from Swift.
///
/// Thread-safe: uses `actor` isolation for internal mutable state.
/// All API methods are `async` and use Swift concurrency.
///
/// Usage:
/// ```swift
/// let sms = KwtSMS(username: "swift_username", password: "swift_password")
/// let result = try await sms.send(mobile: "965XXXXXXXX", message: "Hello!")
/// ```
public actor KwtSMS {
    private let username: String
    private let password: String
    private let senderId: String
    nonisolated let testMode: Bool  // internal (was private) so unit tests can read the parsed env value
    private let logFile: String

    /// Library version, sent in the User-Agent. The release workflow fails when it differs from the tag.
    // added so kwtSMS can count accounts per integration.
    public static let version = "0.6.0"

    /// The User-Agent this client sends: "[app token ]kwtsms-swift/<version>".
    // added for per-integration counts.
    public nonisolated let userAgent: String

    private var _cachedBalance: Double?
    private var _cachedPurchased: Double?

    private static let clientRefMaxLength = 128
    private static let clientRefMaxEntries = 1000

    // What a reference was used for. Bytes, because String equality also matches other encodings.
    private struct RefContent: Equatable {
        let numbers: [String]
        let message: [UInt8]
        let sender: [UInt8]
        let test: Bool
    }

    private struct RefEntry {
        let content: RefContent
        var result: SendResult? // nil while the first send is still running
    }

    // Client reference memory. Never sent to the API.
    private var refs: [String: RefEntry] = [:]
    private var refOrder: [String] = []

    // Changed only by the tests, which point the client at a local server.
    var baseURL = defaultBaseURL
    var timeout = requestTimeout

    func useServer(_ url: String, timeout: TimeInterval = requestTimeout) {
        baseURL = url
        self.timeout = timeout
    }

    /// The last known balance from a `verify()` or successful `send()` call.
    public var cachedBalance: Double? { _cachedBalance }

    /// The total purchased credits from the last `verify()` call.
    public var cachedPurchased: Double? { _cachedPurchased }

    /// Create a new kwtSMS client with explicit credentials.
    ///
    /// - Parameters:
    ///   - username: Your kwtSMS API username.
    ///   - password: Your kwtSMS API password.
    ///   - senderId: Sender ID to use. Defaults to "KWT-SMS" (testing only).
    ///   - testMode: If true, messages are queued but not delivered; their credits are held until
    ///     you delete them from the Sending Queue (test sends are not free).
    ///   - logFile: Path to JSONL log file. Empty string disables logging.
    ///   - appName: Product token of the calling app or plugin, e.g. "kwtsms-wordpress/3.5.2", sent before
    ///     the library token in the User-Agent.
    public init(
        username: String,
        password: String,
        senderId: String = "KWT-SMS",
        testMode: Bool = false,
        logFile: String = "",
        appName: String = ""
    ) {
        self.userAgent = KwtSMS.buildUserAgent(appName: appName)
        self.username = username
        self.password = password
        self.senderId = senderId
        self.testMode = testMode
        self.logFile = logFile
    }

    /// Build the User-Agent from an optional app token. The token is caller input, so control characters
    /// (CR/LF would split the header) and non-ASCII characters are removed, whitespace runs become '-',
    /// leading and trailing '-' are trimmed, and it is cut to 64 bytes. Empty gives the library token only.
    // added for per-integration counts.
    public static func buildUserAgent(appName: String = "") -> String {
        var kept = ""
        for scalar in appName.unicodeScalars {
            let v = scalar.value
            if v >= 0x20 && v < 0x7f {
                kept.unicodeScalars.append(scalar)
            } else if v > 0x9f && scalar.properties.isWhitespace {
                kept.unicodeScalars.append(" ")
            }
        }
        let words = kept.split(whereSeparator: { $0 == " " }).joined(separator: "-")
        var app = Substring(words).drop(while: { $0 == "-" })
        while app.last == "-" { app = app.dropLast() }
        // Only ASCII is left, so 64 characters are 64 bytes.
        var cut = String(app.prefix(64))
        while cut.hasSuffix("-") { cut.removeLast() }
        let lib = "kwtsms-swift/\(version)"
        return cut.isEmpty ? lib : "\(cut) \(lib)"
    }

    /// Create a kwtSMS client from environment variables and/or a `.env` file.
    ///
    /// Reads `KWTSMS_USERNAME`, `KWTSMS_PASSWORD`, `KWTSMS_SENDER_ID`,
    /// `KWTSMS_TEST_MODE`, `KWTSMS_LOG_FILE` from the process environment first,
    /// then falls back to values in the `.env` file.
    ///
    /// - Parameter envFile: Path to `.env` file. Defaults to ".env".
    /// - Returns: A configured KwtSMS instance.
    public static func fromEnv(envFile: String = ".env") -> KwtSMS {
        let fileVars = loadEnvFile(envFile)

        func resolve(_ key: String, fallback: String = "") -> String {
            if let envVal = ProcessInfo.processInfo.environment[key], !envVal.isEmpty {
                return envVal
            }
            return fileVars[key] ?? fallback
        }

        let username = resolve("KWTSMS_USERNAME")
        let password = resolve("KWTSMS_PASSWORD")
        let senderId = resolve("KWTSMS_SENDER_ID", fallback: "KWT-SMS")
        let testModeStr = resolve("KWTSMS_TEST_MODE", fallback: "0")
        let logFile = resolve("KWTSMS_LOG_FILE", fallback: "")
        // Same values as the other kwtSMS libraries: 1, true, yes, on, any case.
        let testMode = ["1", "true", "yes", "on"].contains(
            testModeStr.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())

        return KwtSMS(
            username: username,
            password: password,
            senderId: senderId,
            testMode: testMode,
            logFile: logFile
        )
    }

    // MARK: - Credentials payload

    private var authPayload: [String: Any] {
        ["username": username, "password": password]
    }

    // MARK: - verify()

    /// Test credentials and get the current balance. Never throws.
    ///
    /// - Returns: A `VerifyResult` with ok, balance, and error fields.
    public func verify() async -> VerifyResult {
        do {
            let response = try await apiRequest(
                endpoint: "balance",
                payload: authPayload,
                logFile: logFile,
                userAgent: userAgent
            )

            let result = response["result"] as? String ?? ""
            if result == "OK" {
                let available = asDouble(response["available"])
                let purchased = asDouble(response["purchased"])
                _cachedBalance = available
                _cachedPurchased = purchased
                return VerifyResult(ok: true, balance: available, error: nil)
            } else {
                let enriched = enrichError(response)
                let desc = enriched["description"] as? String ?? "Unknown error"
                let action = enriched["action"] as? String
                let errorMsg = action != nil ? "\(desc) \(action!)" : desc
                return VerifyResult(ok: false, balance: nil, error: errorMsg)
            }
        } catch {
            return VerifyResult(ok: false, balance: nil, error: error.localizedDescription)
        }
    }

    // MARK: - balance()

    /// Get the current SMS credit balance.
    ///
    /// Returns the live balance on success, or the cached value if the API call fails.
    /// Returns nil if no cached value exists and the API call fails.
    ///
    /// - Returns: The available balance, or nil.
    public func balance() async -> Double? {
        let result = await verify()
        if result.ok {
            return result.balance
        }
        return _cachedBalance
    }

    // MARK: - send()

    /// Send an SMS to one or more phone numbers.
    ///
    /// Validates and normalizes all phone numbers locally before calling the API.
    /// Automatically cleans the message text (strips emojis, HTML, control chars).
    /// For >200 numbers, auto-batches with 0.5s delay between batches.
    ///
    /// - Parameters:
    ///   - mobile: A single phone number or comma-separated list.
    ///   - message: The SMS message text.
    ///   - sender: Optional sender ID override. Uses the client's default if nil.
    /// - Returns: A `SendResult` for single-batch, or throws for errors.
    public func send(mobile: String, message: String, sender: String? = nil) async -> SendResult {
        let phones = mobile.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        return await sendToPhones(phones, message: message, sender: sender)
    }

    /// Send an SMS to an array of phone numbers.
    ///
    /// - Parameters:
    ///   - mobiles: Array of phone number strings.
    ///   - message: The SMS message text.
    ///   - sender: Optional sender ID override.
    /// - Returns: A `SendResult` for single-batch or indicates bulk was needed.
    public func send(mobiles: [String], message: String, sender: String? = nil) async -> SendResult {
        return await sendToPhones(mobiles, message: message, sender: sender)
    }

    /// Send an SMS to an array of phone numbers, returning a BulkSendResult when >200.
    ///
    /// - Parameters:
    ///   - mobiles: Array of phone number strings.
    ///   - message: The SMS message text.
    ///   - sender: Optional sender ID override.
    /// - Returns: A `BulkSendResult` with per-batch tracking.
    public func sendBulk(mobiles: [String], message: String, sender: String? = nil) async -> BulkSendResult {
        return await sendBulkInternal(mobiles, message: message, sender: sender)
    }

    // MARK: - send() with a client reference

    /// Send an SMS with a client reference, so the same send is not made twice.
    ///
    /// - Parameters:
    ///   - mobile: A single phone number or comma-separated list.
    ///   - message: The SMS message text.
    ///   - sender: Optional sender ID override.
    ///   - clientRef: Your reference, max 128 characters. With more than 200 numbers the call returns
    ///     `ERR_INVALID_INPUT` and sends nothing. A repeat after an
    ///     OK or `UNKNOWN_OUTCOME` result returns that result and sends nothing. Kept in this instance only,
    ///     last 1000 references, never sent to the API. Nil means no reference.
    public func send(mobile: String, message: String, sender: String? = nil, clientRef: String?) async -> SendResult {
        let phones = mobile.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        return await sendToPhones(phones, message: message, sender: sender, clientRef: clientRef)
    }

    /// Send an SMS to an array of phone numbers with a client reference.
    public func send(mobiles: [String], message: String, sender: String? = nil, clientRef: String?) async -> SendResult {
        return await sendToPhones(mobiles, message: message, sender: sender, clientRef: clientRef)
    }

    // MARK: - validate()

    /// Validate phone numbers with the kwtSMS API.
    ///
    /// Runs local validation first, then sends valid numbers to the API.
    ///
    /// - Parameter phones: Array of phone number strings to validate.
    /// - Returns: A `ValidateResult` with ok, er, nr, rejected, and raw fields.
    public func validate(phones: [String]) async -> ValidateResult {
        var validNumbers: [String] = []
        var rejected: [InvalidEntry] = []

        for phone in phones {
            let (valid, error, normalized) = validatePhoneInput(phone)
            if valid {
                validNumbers.append(normalized)
            } else {
                rejected.append(InvalidEntry(input: phone, error: error ?? "Invalid"))
            }
        }

        validNumbers = deduplicatePhones(validNumbers)

        if validNumbers.isEmpty {
            return ValidateResult(ok: [], er: [], nr: [], rejected: rejected, error: "All numbers failed local validation", raw: nil)
        }

        do {
            var payload = authPayload
            payload["mobile"] = validNumbers.joined(separator: ",")

            let response = try await apiRequest(endpoint: "validate", payload: payload, logFile: logFile, userAgent: userAgent)
            let result = response["result"] as? String ?? ""

            if result == "OK", let mobile = response["mobile"] as? [String: Any] {
                let ok = (mobile["OK"] as? [String]) ?? []
                let er = (mobile["ER"] as? [String]) ?? []
                let nr = (mobile["NR"] as? [String]) ?? []
                return ValidateResult(ok: ok, er: er, nr: nr, rejected: rejected, error: nil, raw: response)
            } else {
                let enriched = enrichError(response)
                let desc = enriched["description"] as? String ?? "Unknown error"
                return ValidateResult(ok: [], er: [], nr: [], rejected: rejected, error: desc, raw: response)
            }
        } catch {
            return ValidateResult(ok: [], er: [], nr: [], rejected: rejected, error: error.localizedDescription, raw: nil)
        }
    }

    // MARK: - senderIds()

    /// List available sender IDs on the account.
    ///
    /// - Returns: A `SenderIdResult` with the list of sender IDs or an error.
    public func senderIds() async -> SenderIdResult {
        do {
            let response = try await apiRequest(endpoint: "senderid", payload: authPayload, logFile: logFile, userAgent: userAgent)
            let result = response["result"] as? String ?? ""

            if result == "OK" {
                let ids = (response["senderid"] as? [String]) ?? []
                return SenderIdResult(result: "OK", senderIds: ids, code: nil, description: nil, action: nil)
            } else {
                let enriched = enrichError(response)
                return SenderIdResult(
                    result: "ERROR",
                    senderIds: [],
                    code: enriched["code"] as? String,
                    description: enriched["description"] as? String,
                    action: enriched["action"] as? String
                )
            }
        } catch {
            return SenderIdResult(result: "ERROR", senderIds: [], code: nil, description: error.localizedDescription, action: nil)
        }
    }

    // MARK: - coverage()

    /// List active country prefixes for SMS delivery.
    ///
    /// - Returns: A `CoverageResult` with active prefixes or an error.
    public func coverage() async -> CoverageResult {
        do {
            let response = try await apiRequest(endpoint: "coverage", payload: authPayload, logFile: logFile, userAgent: userAgent)
            let result = response["result"] as? String ?? ""

            if result == "OK" {
                let prefixes = (response["prefixes"] as? [String]) ?? []
                return CoverageResult(result: "OK", prefixes: prefixes, code: nil, description: nil, action: nil)
            } else {
                let enriched = enrichError(response)
                return CoverageResult(
                    result: "ERROR",
                    prefixes: [],
                    code: enriched["code"] as? String,
                    description: enriched["description"] as? String,
                    action: enriched["action"] as? String
                )
            }
        } catch {
            return CoverageResult(result: "ERROR", prefixes: [], code: nil, description: error.localizedDescription, action: nil)
        }
    }

    // MARK: - status()

    /// Check the status of a sent message by its message ID.
    ///
    /// - Parameter msgId: The message ID returned from a successful `send()`.
    /// - Returns: A `StatusResult` with the message status.
    public func status(msgId: String) async -> StatusResult {
        do {
            var payload = authPayload
            payload["msgid"] = msgId

            let response = try await apiRequest(endpoint: "status", payload: payload, logFile: logFile, userAgent: userAgent)
            let result = response["result"] as? String ?? ""

            if result == "OK" {
                return StatusResult(
                    result: "OK",
                    status: response["status"] as? String,
                    statusDescription: response["description"] as? String,
                    code: nil,
                    description: nil,
                    action: nil
                )
            } else {
                let enriched = enrichError(response)
                return StatusResult(
                    result: "ERROR",
                    status: nil,
                    statusDescription: nil,
                    code: enriched["code"] as? String,
                    description: enriched["description"] as? String,
                    action: enriched["action"] as? String
                )
            }
        } catch {
            return StatusResult(result: "ERROR", status: nil, statusDescription: nil, code: nil, description: error.localizedDescription, action: nil)
        }
    }

    // MARK: - deliveryReport()

    /// Get delivery reports for a sent message (international numbers only).
    ///
    /// Kuwait numbers do not have delivery reports. Wait at least 5 minutes
    /// after sending before checking DLR for international numbers.
    ///
    /// - Parameter msgId: The message ID returned from a successful `send()`.
    /// - Returns: A `DeliveryReportResult` with per-number delivery status.
    public func deliveryReport(msgId: String) async -> DeliveryReportResult {
        do {
            var payload = authPayload
            payload["msgid"] = msgId

            let response = try await apiRequest(endpoint: "dlr", payload: payload, logFile: logFile, userAgent: userAgent)
            let result = response["result"] as? String ?? ""

            if result == "OK" {
                var entries: [DeliveryReportEntry] = []
                if let report = response["report"] as? [[String: Any]] {
                    for item in report {
                        let number = item["Number"] as? String ?? ""
                        let status = item["Status"] as? String ?? ""
                        entries.append(DeliveryReportEntry(number: number, status: status))
                    }
                }
                return DeliveryReportResult(result: "OK", report: entries, code: nil, description: nil, action: nil)
            } else {
                let enriched = enrichError(response)
                return DeliveryReportResult(
                    result: "ERROR",
                    report: [],
                    code: enriched["code"] as? String,
                    description: enriched["description"] as? String,
                    action: enriched["action"] as? String
                )
            }
        } catch {
            return DeliveryReportResult(result: "ERROR", report: [], code: nil, description: error.localizedDescription, action: nil)
        }
    }

    // MARK: - Private send helpers

    private func sendToPhones(_ phones: [String], message: String, sender: String?, clientRef: String? = nil) async -> SendResult {
        if let ref = clientRef, ref.isEmpty || ref.unicodeScalars.count > KwtSMS.clientRefMaxLength {
            return SendResult(
                result: "ERROR", msgId: nil, numbers: nil, pointsCharged: nil,
                balanceAfter: nil, unixTimestamp: nil, code: "ERR_INVALID_INPUT",
                description: "clientRef must be 1 to \(KwtSMS.clientRefMaxLength) characters. Nothing was sent.",
                action: apiErrors["ERR_INVALID_INPUT"], invalid: []
            )
        }

        // Clean message
        let cleaned = cleanMessage(message)
        if cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return SendResult(
                result: "ERROR", msgId: nil, numbers: nil, pointsCharged: nil,
                balanceAfter: nil, unixTimestamp: nil, code: "ERR009",
                description: "Message is empty after cleaning.",
                action: apiErrors["ERR009"], invalid: []
            )
        }

        // Validate all numbers
        var validNumbers: [String] = []
        var invalid: [InvalidEntry] = []

        for phone in phones {
            let (valid, error, normalized) = validatePhoneInput(phone)
            if valid {
                validNumbers.append(normalized)
            } else {
                invalid.append(InvalidEntry(input: phone, error: error ?? "Invalid"))
            }
        }

        // Deduplicate
        validNumbers = deduplicatePhones(validNumbers)

        if validNumbers.isEmpty {
            return SendResult(
                result: "ERROR", msgId: nil, numbers: nil, pointsCharged: nil,
                balanceAfter: nil, unixTimestamp: nil, code: "ERR_INVALID_INPUT",
                description: "All phone numbers are invalid.",
                action: apiErrors["ERR_INVALID_INPUT"], invalid: invalid
            )
        }

        if clientRef != nil && validNumbers.count > 200 {
            return SendResult(
                result: "ERROR", msgId: nil, numbers: nil, pointsCharged: nil,
                balanceAfter: nil, unixTimestamp: nil, code: "ERR_INVALID_INPUT",
                description: "clientRef can be used with at most 200 numbers per call. Nothing was sent.",
                action: apiErrors["ERR_INVALID_INPUT"], invalid: invalid
            )
        }

        // If >200 numbers, delegate to bulk send and return a summary as SendResult
        if validNumbers.count > 200 {
            let bulk = await sendBulkInternal(phones, message: message, sender: sender)
            return SendResult(
                result: bulk.result, msgId: bulk.msgIds.first, numbers: bulk.numbers,
                pointsCharged: bulk.pointsCharged, balanceAfter: bulk.balanceAfter,
                unixTimestamp: nil, code: bulk.code, description: bulk.description,
                action: bulk.action,
                invalid: bulk.invalid,
                errors: bulk.errors,
                blockedNumbers: bulk.blockedNumbers
            )
        }

        // Single batch send
        guard let ref = clientRef else {
            return await sendSingleBatch(validNumbers, message: cleaned, sender: sender, invalid: invalid)
        }
        // No suspension point between the check and the claim, so the actor makes this atomic.
        let content = RefContent(
            numbers: validNumbers.sorted(), message: Array(cleaned.utf8),
            sender: Array((sender ?? senderId).utf8), test: testMode)
        if let early = refBegin(ref, content) { return early }
        let result = await sendSingleBatch(validNumbers, message: cleaned, sender: sender, invalid: [])
        refEnd(ref, result)
        return result.with(invalid: invalid)
    }

    // Claims a reference. Returns a result to hand back (nothing is sent), or nil to go ahead.
    private func refBegin(_ ref: String, _ content: RefContent) -> SendResult? {
        guard let entry = refs[ref] else {
            refs[ref] = RefEntry(content: content, result: nil)
            refOrder.append(ref)
            // Drop the oldest finished ones; a running send keeps its reference.
            var index = 0
            while refOrder.count > KwtSMS.clientRefMaxEntries && index < refOrder.count {
                if refs[refOrder[index]]?.result == nil {
                    index += 1
                } else {
                    refs.removeValue(forKey: refOrder.remove(at: index))
                }
            }
            return nil
        }
        if entry.content != content {
            return SendResult(
                result: "ERROR", msgId: nil, numbers: nil, pointsCharged: nil,
                balanceAfter: nil, unixTimestamp: nil, code: "REFERENCE_REUSED",
                description: "This client reference was already used for a different message.",
                action: "Use a new reference for each new message.",
                invalid: []
            )
        }
        guard var stored = entry.result else {
            return SendResult(
                result: "ERROR", msgId: nil, numbers: nil, pointsCharged: nil,
                balanceAfter: nil, unixTimestamp: nil, code: "SEND_IN_PROGRESS",
                description: "A send with this clientRef is still running. Nothing was sent.",
                action: "Wait for the first send to finish before you use this clientRef again.",
                invalid: []
            )
        }
        if stored.result == "OK" {
            stored.alreadySent = true
            stored.note = "Already sent with this clientRef. Nothing was sent again."
        }
        return stored
    }

    // Keeps an OK or unknown result for the reference; forgets it after any other error.
    private func refEnd(_ ref: String, _ result: SendResult) {
        guard refs[ref] != nil else { return }
        if result.result == "OK" || result.code == "UNKNOWN_OUTCOME" {
            refs[ref]?.result = result
        } else {
            refs.removeValue(forKey: ref)
            refOrder.removeAll { $0 == ref }
        }
    }

    private func sendSingleBatch(
        _ numbers: [String],
        message: String,
        sender: String?,
        invalid: [InvalidEntry],
        retryCount: Int = 0
    ) async -> SendResult {
        var payload = authPayload
        payload["sender"] = sender ?? senderId
        payload["mobile"] = numbers.joined(separator: ",")
        payload["message"] = message
        payload["test"] = testMode ? "1" : "0"

        do {
            let response = try await apiRequest(endpoint: "send", payload: payload, logFile: logFile, userAgent: userAgent,
                                                baseURL: baseURL, timeout: timeout)
            let result = response["result"] as? String ?? ""

            if result == "OK" {
                let balanceAfter = asDouble(response["balance-after"])
                if let bal = balanceAfter {
                    _cachedBalance = bal
                }
                return SendResult(
                    result: "OK",
                    msgId: response["msg-id"] as? String,
                    numbers: asInt(response["numbers"]),
                    pointsCharged: asDouble(response["points-charged"]), // asInt -> asDouble
                    balanceAfter: balanceAfter,
                    unixTimestamp: asInt(response["unix-timestamp"]),
                    code: nil, description: nil, action: nil,
                    invalid: invalid,
                    blockedNumbers: response["blocked-numbers"] as? [String] ?? []
                )
            } else {
                let enriched = enrichError(response)
                let code = enriched["code"] as? String ?? ""

                // ERR013 (queue full): retry up to 3 times with backoff
                if code == "ERR013" && retryCount < 3 {
                    let delays: [UInt64] = [30_000_000_000, 60_000_000_000, 120_000_000_000]
                    try? await Task.sleep(nanoseconds: delays[retryCount])
                    return await sendSingleBatch(numbers, message: message, sender: sender, invalid: invalid, retryCount: retryCount + 1)
                }

                return SendResult(
                    result: "ERROR", msgId: nil, numbers: nil, pointsCharged: nil,
                    balanceAfter: nil, unixTimestamp: nil,
                    code: code,
                    description: enriched["description"] as? String,
                    action: enriched["action"] as? String,
                    invalid: invalid
                )
            }
        } catch {
            let unknown = error is UnknownOutcomeError
            return SendResult(
                result: "ERROR", msgId: nil, numbers: nil, pointsCharged: nil,
                balanceAfter: nil, unixTimestamp: nil, code: unknown ? "UNKNOWN_OUTCOME" : nil,
                description: error.localizedDescription, action: unknown ? unknownOutcomeAction : nil,
                invalid: invalid
            )
        }
    }

    private func sendBulkInternal(_ phones: [String], message: String, sender: String?) async -> BulkSendResult {
        // Clean message
        let cleaned = cleanMessage(message)
        if cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return BulkSendResult(
                result: "ERROR", bulk: true, batches: 0, numbers: 0,
                pointsCharged: 0, balanceAfter: nil, msgIds: [], errors: [],
                invalid: [], code: "ERR009", description: "Message is empty after cleaning."
            )
        }

        // Validate all numbers
        var validNumbers: [String] = []
        var invalid: [InvalidEntry] = []

        for phone in phones {
            let (valid, error, normalized) = validatePhoneInput(phone)
            if valid {
                validNumbers.append(normalized)
            } else {
                invalid.append(InvalidEntry(input: phone, error: error ?? "Invalid"))
            }
        }

        validNumbers = deduplicatePhones(validNumbers)

        if validNumbers.isEmpty {
            return BulkSendResult(
                result: "ERROR", bulk: true, batches: 0, numbers: 0,
                pointsCharged: 0, balanceAfter: nil, msgIds: [], errors: [],
                invalid: invalid, code: "ERR_INVALID_INPUT",
                description: "All phone numbers are invalid."
            )
        }

        // Split into batches of 200
        let batchSize = 200
        var batches: [[String]] = []
        var start = 0
        while start < validNumbers.count {
            let end = min(start + batchSize, validNumbers.count)
            batches.append(Array(validNumbers[start..<end]))
            start = end
        }

        var allMsgIds: [String] = []
        var allErrors: [BatchError] = []
        var totalNumbers = 0
        var blockedNumbers: [String] = []
        var totalPoints = 0.0 // Double, keep decimal credits
        var lastBalance: Double?

        for (index, batch) in batches.enumerated() {
            if index > 0 {
                // 0.5s delay between batches (max 2 req/s)
                try? await Task.sleep(nanoseconds: 500_000_000)
            }

            let result = await sendSingleBatch(batch, message: cleaned, sender: sender, invalid: [])

            if result.result == "OK" {
                if let msgId = result.msgId { allMsgIds.append(msgId) }
                totalNumbers += result.numbers ?? 0
                blockedNumbers += result.blockedNumbers
                totalPoints += result.pointsCharged ?? 0 // Double
                lastBalance = result.balanceAfter ?? lastBalance
            } else {
                allErrors.append(BatchError(
                    batch: index + 1,
                    code: result.code ?? "UNKNOWN",
                    description: result.description ?? "Unknown error",
                    action: result.action
                ))
            }
        }

        let overallResult: String
        if allErrors.isEmpty {
            overallResult = "OK"
        } else if allMsgIds.isEmpty {
            overallResult = "ERROR"
        } else {
            overallResult = "PARTIAL"
        }

        let lost = allErrors.first { $0.code == "UNKNOWN_OUTCOME" }
        // With nothing accepted, a lost batch must not read as a plain failure.
        let top = overallResult == "ERROR" ? lost ?? allErrors.first : allErrors.first

        return BulkSendResult(
            result: overallResult,
            bulk: true,
            batches: batches.count,
            numbers: totalNumbers,
            pointsCharged: totalPoints,
            balanceAfter: lastBalance,
            msgIds: allMsgIds,
            errors: allErrors,
            invalid: invalid,
            code: top?.code,
            description: top?.description,
            action: lost == nil ? nil : unknownOutcomeAction,
            blockedNumbers: blockedNumbers
        )
    }
}

// MARK: - Helpers

extension SendResult {
    func with(invalid: [InvalidEntry]) -> SendResult {
        SendResult(
            result: result, msgId: msgId, numbers: numbers, pointsCharged: pointsCharged,
            balanceAfter: balanceAfter, unixTimestamp: unixTimestamp, code: code,
            description: description, action: action, invalid: invalid,
            alreadySent: alreadySent, note: note, blockedNumbers: blockedNumbers
        )
    }
}

// internal (was private) so the unit test can call it
func asDouble(_ value: Any?) -> Double? {
    if let d = value as? Double { return d }
    if let i = value as? Int { return Double(i) }
    if let s = value as? String { return Double(s) }
    return nil
}

private func asInt(_ value: Any?) -> Int? {
    if let i = value as? Int { return i }
    if let d = value as? Double { return Int(d) }
    if let s = value as? String { return Int(s) }
    return nil
}
