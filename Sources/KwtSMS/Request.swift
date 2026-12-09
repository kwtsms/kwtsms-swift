import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Base URL for all kwtSMS API endpoints.
private let baseURL = "https://www.kwtsms.com/API/"

/// Default timeout for API requests (15 seconds).
private let requestTimeout: TimeInterval = 15

/// Perform a POST request to a kwtSMS API endpoint.
///
/// Always uses POST with JSON content type. Reads response bodies for 4xx/5xx errors
/// because kwtSMS returns JSON error details in 403 responses.
///
/// - Parameters:
///   - endpoint: The API endpoint name (e.g. "send", "balance").
///   - payload: The request body as a dictionary.
///   - logFile: Path to the JSONL log file. Empty string disables logging.
///   - userAgent: User-Agent header (2026-11-05 14:22 +03: added, #939).
/// - Returns: Parsed JSON response as a dictionary.
/// - Throws: `KwtSMSError.networkError` or `KwtSMSError.invalidResponse`.
func apiRequest(
    endpoint: String,
    payload: [String: Any],
    logFile: String = "",
    userAgent: String = KwtSMS.buildUserAgent()
) async throws -> [String: Any] {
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

    let data: Data
    do {
        data = try await performRequest(request)
    } catch let error as URLError where error.code == .timedOut {
        writeLog(logFile: logFile, endpoint: endpoint, request: payload, responseBody: "", ok: false, errorMessage: "Request timed out after \(Int(requestTimeout))s")
        throw KwtSMSError.networkError("Request timed out after \(Int(requestTimeout)) seconds")
    } catch {
        writeLog(logFile: logFile, endpoint: endpoint, request: payload, responseBody: "", ok: false, errorMessage: error.localizedDescription)
        throw KwtSMSError.networkError(error.localizedDescription)
    }

    let responseBody = String(data: data, encoding: .utf8) ?? ""

    // Parse JSON response (read body even for 4xx/5xx, kwtSMS returns JSON in error bodies)
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        writeLog(logFile: logFile, endpoint: endpoint, request: payload, responseBody: responseBody, ok: false, errorMessage: "Invalid JSON response")
        throw KwtSMSError.invalidResponse("Could not parse response as JSON: \(responseBody.prefix(200))")
    }

    let isOK = (json["result"] as? String) == "OK"
    writeLog(logFile: logFile, endpoint: endpoint, request: payload, responseBody: responseBody, ok: isOK, errorMessage: nil)

    return preferExactCredits(json) // 2026-12-09 15:38 +03: prefer *-exact credit fields (#2172)
}

/// Sets each plain credit key to its *-exact value when that is a number; the *-exact keys stay.
/// Answers without *-exact keys are returned unchanged.
/// 2026-12-09 15:38 +03: prefer *-exact credit fields (#2172)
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
/// 2026-11-05 14:22 +03: split out so a unit test can check the User-Agent header; it is set on the URLRequest
/// because Linux URLSession may ignore a User-Agent on the session configuration (#939).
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
private func performRequest(_ request: URLRequest) async throws -> Data {
    #if canImport(FoundationNetworking)
    return try await withCheckedThrowingContinuation { continuation in
        URLSession.shared.dataTask(with: request) { data, _, error in
            if let error = error {
                continuation.resume(throwing: error)
            } else if let data = data {
                continuation.resume(returning: data)
            } else {
                continuation.resume(throwing: KwtSMSError.networkError("No data received"))
            }
        }.resume()
    }
    #else
    let result: (Data, URLResponse) = try await URLSession.shared.data(for: request)
    return result.0
    #endif
}
