import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Base URL for all kwtSMS API endpoints.
let defaultBaseURL = "https://www.kwtsms.com/API/"

/// Default timeout for API requests (15 seconds).
let requestTimeout: TimeInterval = 15

let unknownOutcomeAction = "The message may have been accepted. Check the Sending Queue or message "
    + "reports in your kwtSMS account before you send it again."

/// A send failed after the request may have reached kwtSMS; it may have been accepted.
/// Not a KwtSMSError case, so that exhaustive switches in callers keep compiling.
struct UnknownOutcomeError: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

// URL errors that can only happen before the request is written. A timeout is not one:
// URLSession uses the same code for a connect and a read timeout.
private let notSentCodes: Set<URLError.Code> = [
    .badURL, .unsupportedURL, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost,
    .notConnectedToInternet, .internationalRoamingOff, .dataNotAllowed,
    .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
    .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot,
    .clientCertificateRejected, .clientCertificateRequired,
]

/// True when the request cannot have reached the server.
func failedBeforeSending(_ error: Error) -> Bool {
    guard let urlError = error as? URLError else { return false }
    if notSentCodes.contains(urlError.code) { return true }
    #if canImport(FoundationNetworking)
    // Linux reports TLS failures as "unknown"; these libcurl messages only come from the handshake.
    if urlError.code == .unknown {
        let text = urlError.localizedDescription
        return ["SSL certificate problem", "SSL_connect", "SSL: no alternative certificate"]
            .contains { text.contains($0) }
    }
    #endif
    return false
}

/// Perform a POST request to a kwtSMS API endpoint.
///
/// Always uses POST with JSON content type. Reads response bodies for 4xx/5xx errors
/// because kwtSMS returns JSON error details in 403 responses.
///
/// - Parameters:
///   - endpoint: The API endpoint name (e.g. "send", "balance").
///   - payload: The request body as a dictionary.
///   - logFile: Path to the JSONL log file. Empty string disables logging.
///   - userAgent: User-Agent header.
/// - Returns: Parsed JSON response as a dictionary.
/// - Throws: `KwtSMSError.networkError` or `KwtSMSError.invalidResponse`.
func apiRequest(
    endpoint: String,
    payload: [String: Any],
    logFile: String = "",
    userAgent: String = KwtSMS.buildUserAgent(),
    baseURL: String = defaultBaseURL,
    timeout: TimeInterval = requestTimeout
) async throws -> [String: Any] {
    let isSend = endpoint == "send"
    let urlString = baseURL + endpoint + "/"
    guard let url = URL(string: urlString) else {
        throw KwtSMSError.networkError("Invalid URL: \(urlString)")
    }

    var request = makeAPIRequest(url: url, userAgent: userAgent)

    let jsonData: Data
    do {
        jsonData = try JSONSerialization.data(withJSONObject: payload)
    } catch {
        throw KwtSMSError.networkError("Failed to serialize request: \(error.localizedDescription)")
    }
    request.httpBody = jsonData
    request.timeoutInterval = timeout

    // A send gets its own session: a reused connection that drops can be retried
    // silently by the HTTP stack, which would send the message twice.
    let session = isSend
        ? URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
        : URLSession.shared
    defer { if isSend { session.finishTasksAndInvalidate() } }

    let data: Data
    let status: Int
    do {
        (data, status) = try await performRequest(request, session: session)
    } catch {
        let urlError = error as? URLError
        let timedOut = urlError?.code == .timedOut
        let message = timedOut ? "Request timed out after \(Int(timeout)) seconds" : error.localizedDescription
        writeLog(logFile: logFile, endpoint: endpoint, request: payload, responseBody: "", ok: false, errorMessage: message)
        if isSend && !failedBeforeSending(error) {
            throw UnknownOutcomeError(reason: message)
        }
        throw KwtSMSError.networkError(message)
    }

    let responseBody = String(data: data, encoding: .utf8) ?? ""

    if isSend, let reason = unclearSendReply(status: status, data: data) {
        writeLog(logFile: logFile, endpoint: endpoint, request: payload, responseBody: responseBody, ok: false, errorMessage: reason)
        throw UnknownOutcomeError(reason: reason)
    }

    // Parse JSON response (read body even for 4xx/5xx, kwtSMS returns JSON in error bodies)
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        writeLog(logFile: logFile, endpoint: endpoint, request: payload, responseBody: responseBody, ok: false, errorMessage: "Invalid JSON response")
        throw KwtSMSError.invalidResponse("Could not parse response as JSON: \(responseBody.prefix(200))")
    }

    let isOK = (json["result"] as? String) == "OK"
    writeLog(logFile: logFile, endpoint: endpoint, request: payload, responseBody: responseBody, ok: isOK, errorMessage: nil)

    return preferExactCredits(json) // prefer *-exact credit fields
}

/// Nil when the reply to a send is a clear answer, else the reason it is not.
private func unclearSendReply(status: Int, data: Data) -> String? {
    if data.isEmpty { return "HTTP \(status): empty response body" }
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let result = json["result"] as? String else {
        return "HTTP \(status): no readable result in the reply"
    }
    let apiError = result == "ERROR" && (json["code"] as? String ?? "").hasPrefix("ERR")
    if (300..<400).contains(status) && !apiError { return "HTTP \(status): redirect not followed" }
    return status >= 500 && !apiError ? "HTTP \(status): server error" : nil
}

/// A followed 307 or 308 would POST the message a second time.
private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Sets each plain credit key to its *-exact value when that is a number; the *-exact keys stay.
/// Answers without *-exact keys are returned unchanged.
/// prefer *-exact credit fields
func preferExactCredits(_ json: [String: Any]) -> [String: Any] {
    var out = json
    for key in ["available", "purchased", "points-charged", "balance-after"] {
        if let exact = json[key + "-exact"], exact is Double || exact is Int {
            out[key] = exact
        }
    }
    return out
}

/// Build the POST request with the JSON and User-Agent headers.
/// split out so a unit test can check the User-Agent header; it is set on the URLRequest
/// because Linux URLSession may ignore a User-Agent on the session configuration.
func makeAPIRequest(url: URL, userAgent: String) -> URLRequest {
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
    request.timeoutInterval = requestTimeout
    return request
}

/// Cross-platform async URLSession wrapper.
///
/// On Apple platforms, URLSession.data(for:) is available natively.
/// On Linux (FoundationNetworking), we bridge the callback-based API to async.
private func performRequest(_ request: URLRequest, session: URLSession) async throws -> (Data, Int) {
    #if canImport(FoundationNetworking)
    return try await withCheckedThrowingContinuation { continuation in
        session.dataTask(with: request) { data, response, error in
            if let error = error {
                continuation.resume(throwing: error)
            } else if let data = data {
                continuation.resume(returning: (data, (response as? HTTPURLResponse)?.statusCode ?? 0))
            } else {
                continuation.resume(throwing: KwtSMSError.networkError("No data received"))
            }
        }.resume()
    }
    #else
    let result: (Data, URLResponse) = try await session.data(for: request)
    return (result.0, (result.1 as? HTTPURLResponse)?.statusCode ?? 0)
    #endif
}
