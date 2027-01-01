import Foundation
import CryptoKit

// MARK: - Helpers

extension Data {
    var lowerHex: String {
        map { String(format: "%02x", $0) }.joined()
    }

    var base64URLNoPad: String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URLNoPad string: String) {
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64.append(String(repeating: "=", count: 4 - remainder))
        }
        self.init(base64Encoded: base64)
    }
}

private func sha256Hex(_ data: Data) -> String {
    Data(SHA256.hash(data: data)).lowerHex
}

private func hmacSHA256Base64URL(key: Data, message: Data) -> String {
    let mac = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key))
    return Data(mac).base64URLNoPad
}

public func randomHex(byteCount: Int = 16) -> String {
    var bytes = [UInt8](repeating: 0, count: byteCount)
    _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
    return Data(bytes).lowerHex
}

private func isoTimestampMillis(from date: Date = Date()) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: date)
}

private func parseISO8601(_ value: String) -> Date? {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let withFrac = ISO8601DateFormatter()
    withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = withFrac.date(from: trimmed) { return date }
    let plain = ISO8601DateFormatter()
    plain.formatOptions = [.withInternetDateTime]
    return plain.date(from: trimmed)
}

private func describeNetworkError(_ error: Error, method: String, urlString: String) -> String {
    let ns = error as NSError
    let failingURL = (ns.userInfo[NSURLErrorFailingURLStringErrorKey] as? String)
        ?? (ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL)?.absoluteString
        ?? urlString
    return "\(ns.localizedDescription) [domain=\(ns.domain), code=\(ns.code), method=\(method), url=\(failingURL)]"
}

// MARK: - URLSession Delegate (diagnostics for -1103)

private final class SignedSessionURLSessionDelegate: NSObject, URLSessionDataDelegate {
    private let onLog: (@Sendable (String, String) -> Void)?

    init(onLog: (@Sendable (String, String) -> Void)?) {
        self.onLog = onLog
        super.init()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse {
            let headers = http.allHeaderFields.reduce(into: [String: String]()) { partial, entry in
                partial[String(describing: entry.key)] = String(describing: entry.value)
            }
            let contentLength = headers.first { $0.key.caseInsensitiveCompare("Content-Length") == .orderedSame }?.value ?? "(none)"
            let contentEncoding = headers.first { $0.key.caseInsensitiveCompare("Content-Encoding") == .orderedSame }?.value ?? "(none)"
            let transferEncoding = headers.first { $0.key.caseInsensitiveCompare("Transfer-Encoding") == .orderedSame }?.value ?? "(none)"
            let expected = http.expectedContentLength
            let countExpected = dataTask.countOfBytesExpectedToReceive
            let urlString = http.url?.absoluteString ?? dataTask.originalRequest?.url?.absoluteString ?? "(unknown)"
            onLog?(
                "DEBUG",
                "RESPONSE HEADERS \(http.statusCode) \(dataTask.originalRequest?.httpMethod ?? "GET") \(urlString) Content-Length=\(contentLength) Content-Encoding=\(contentEncoding) Transfer-Encoding=\(transferEncoding) expectedContentLength=\(expected) countOfBytesExpectedToReceive=\(countExpected)"
            )
        } else {
            onLog?("DEBUG", "RESPONSE HEADERS (non-HTTP) expectedContentLength=\(response.expectedContentLength)")
        }
        completionHandler(.allow)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        if let error {
            let ns = error as NSError
            onLog?(
                "ERROR",
                "TASK COMPLETED WITH ERROR [domain=\(ns.domain), code=\(ns.code)] \(ns.localizedDescription) countOfBytesReceived=\(task.countOfBytesReceived) countOfBytesExpectedToReceive=\(task.countOfBytesExpectedToReceive)"
            )
        }
    }
}

// MARK: - DataTask cancellation box

private final class DataTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    private var cancelled = false

    func set(_ task: URLSessionTask) {
        lock.lock()
        self.task = task
        let shouldCancel = cancelled
        lock.unlock()
        if shouldCancel { task.cancel() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let current = task
        lock.unlock()
        current?.cancel()
    }
}

// MARK: - Config & Record

public struct SignedSessionEndpoints: Codable, Sendable {
    public var tickets: String
    public var bootstrap: String
    public var challenge: String
    public var exchange: String
    public var refresh: String

    public init(
        tickets: String = "",
        bootstrap: String = "/bootstrap",
        challenge: String = "/challenge",
        exchange: String = "/session/exchange",
        refresh: String = ""
    ) {
        self.tickets = tickets
        self.bootstrap = bootstrap
        self.challenge = challenge
        self.exchange = exchange
        self.refresh = refresh
    }
}

public struct SignedSessionConfig: Codable, Sendable {
    public var namespace: String
    public var baseUrl: String
    public var sharedDeviceVerification: Bool
    public var proofOfWork: Bool
    public var appVersion: String
    public var platform: String
    public var callbackUrl: String
    public var schemeLabel: String
    public var headerPrefix: String
    public var timeWindowSeconds: Int
    public var endpoints: SignedSessionEndpoints

    public init(
        namespace: String,
        baseUrl: String,
        sharedDeviceVerification: Bool = false,
        proofOfWork: Bool = false,
        appVersion: String = "ext-1.0",
        platform: String = "extension",
        callbackUrl: String = "mornye://session-grant",
        schemeLabel: String = "SPOTIFLAC-HMAC-V1",
        headerPrefix: String = "X-Sig-",
        timeWindowSeconds: Int = 300,
        endpoints: SignedSessionEndpoints = SignedSessionEndpoints()
    ) {
        self.namespace = namespace
        self.baseUrl = baseUrl
        self.sharedDeviceVerification = sharedDeviceVerification
        self.proofOfWork = proofOfWork
        self.appVersion = appVersion.isEmpty ? "ext-1.0" : appVersion
        self.platform = platform.isEmpty ? "extension" : platform
        self.callbackUrl = callbackUrl.isEmpty ? "mornye://session-grant" : callbackUrl
        self.schemeLabel = schemeLabel.isEmpty ? "SPOTIFLAC-HMAC-V1" : schemeLabel
        self.headerPrefix = headerPrefix.isEmpty ? "X-Sig-" : headerPrefix
        self.timeWindowSeconds = timeWindowSeconds > 0 ? timeWindowSeconds : 300
        self.endpoints = SignedSessionEndpoints(
            tickets: endpoints.tickets,
            bootstrap: endpoints.bootstrap.isEmpty ? "/bootstrap" : endpoints.bootstrap,
            challenge: endpoints.challenge.isEmpty ? "/challenge" : endpoints.challenge,
            exchange: endpoints.exchange.isEmpty ? "/session/exchange" : endpoints.exchange,
            refresh: endpoints.refresh
        )
    }

    public func endpointURL(for pathOrRelative: String) -> URL? {
        let baseStr = baseUrl.hasSuffix("/") ? baseUrl : baseUrl + "/"
        guard let base = URL(string: baseStr),
              base.scheme?.lowercased() == "https",
              let baseHost = base.host, !baseHost.isEmpty else {
            return nil
        }
        let cleaned = pathOrRelative.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let relative = cleaned.hasPrefix("/") ? String(cleaned.dropFirst()) : cleaned
        guard let resolved = URL(string: relative, relativeTo: base)?.absoluteURL,
              resolved.scheme?.lowercased() == base.scheme?.lowercased(),
              resolved.host?.lowercased() == baseHost.lowercased(),
              resolved.port == base.port,
              resolved.fragment == nil else {
            return nil
        }
        return resolved
    }
}

public struct SignedSessionRecord: Codable, Sendable {
    public var installId: String = ""
    public var sessionId: String = ""
    public var sessionSecret: String = ""
    public var expiresAt: String = ""
    public var refreshAfter: String = ""
    public var capabilities: [String] = []

    public init(
        installId: String = "",
        sessionId: String = "",
        sessionSecret: String = "",
        expiresAt: String = "",
        refreshAfter: String = "",
        capabilities: [String] = []
    ) {
        self.installId = installId
        self.sessionId = sessionId
        self.sessionSecret = sessionSecret
        self.expiresAt = expiresAt
        self.refreshAfter = refreshAfter
        self.capabilities = capabilities
    }

    public func isUsable(at now: Date = Date()) -> Bool {
        guard !sessionId.trimmingCharacters(in: .whitespaces).isEmpty,
              !sessionSecret.trimmingCharacters(in: .whitespaces).isEmpty else {
            return false
        }
        if let exp = parseISO8601(expiresAt) {
            return now < exp
        }
        return true
    }

    public func isRefreshDue(config: SignedSessionConfig, at now: Date = Date()) -> Bool {
        guard !config.endpoints.refresh.isEmpty, isUsable(at: now) else { return false }
        if let refresh = parseISO8601(refreshAfter) {
            return now >= refresh
        }
        if let exp = parseISO8601(expiresAt) {
            return now < exp && exp.timeIntervalSince(now) <= 3600
        }
        return false
    }

    public func sameSession(as other: SignedSessionRecord) -> Bool {
        !sessionId.isEmpty && sessionId == other.sessionId && sessionSecret == other.sessionSecret
    }

    public var generation: String {
        guard !sessionId.isEmpty, !sessionSecret.isEmpty else { return "" }
        return sha256Hex(Data("\(sessionId)\n\(sessionSecret)".utf8))
    }

    public mutating func clearSession() {
        sessionId = ""
        sessionSecret = ""
        expiresAt = ""
        refreshAfter = ""
        capabilities = []
    }
}

// MARK: - Request Signing (HMAC-SHA256)

public enum SignedRequestSigner {
    public static func signedHeaders(
        config: SignedSessionConfig,
        record: SignedSessionRecord,
        method: String,
        url: URL,
        body: Data,
        now: Date = Date(),
        nonce: String = randomHex(byteCount: 16)
    ) throws -> [String: String] {
        guard config.timeWindowSeconds > 0 else {
            throw SignedSessionError.invalidConfig("timeWindowSeconds must be > 0")
        }
        let timestamp = isoTimestampMillis(from: now)
        let bodyHash = sha256Hex(body)
        let unixSeconds = Int64(now.timeIntervalSince1970)
        let window = unixSeconds / Int64(config.timeWindowSeconds)

        let rolling = hmacSHA256Base64URL(
            key: Data(record.sessionSecret.utf8),
            message: Data("\(window):\(record.sessionId)".utf8)
        )

        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let escapedPath = components?.percentEncodedPath.isEmpty == false
            ? components!.percentEncodedPath
            : "/"

        let canonical = [
            config.schemeLabel,
            method.uppercased(),
            escapedPath,
            "",
            bodyHash,
            timestamp,
            nonce,
            record.sessionId,
            config.appVersion,
            config.platform
        ].joined(separator: "\n")

        let signature = hmacSHA256Base64URL(
            key: Data(rolling.utf8),
            message: Data(canonical.utf8)
        )

        let p = config.headerPrefix
        return [
            "\(p)Session": record.sessionId,
            "\(p)Timestamp": timestamp,
            "\(p)Nonce": nonce,
            "\(p)Body-SHA256": bodyHash,
            "\(p)Signature": signature,
            "\(p)App-Version": config.appVersion,
            "\(p)Platform": config.platform
        ]
    }
}

// MARK: - Error Contract

public struct ErrorContract: Sendable {
    public var error: String = ""
    public var code: String = ""
    public var origin: String = ""
    public var action: String = ""
    public var retryable: Bool = false
    public var retryMode: String = ""
    public var retryAfterSeconds: Int = 0
    private var retryDenied: Bool = false

    public static func parse(body: Data) -> ErrorContract {
        guard let raw = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return ErrorContract()
        }
        var lower: [String: Any] = [:]
        for (k, v) in raw { lower[k.lowercased()] = v }

        var contract = ErrorContract()
        contract.error = (lower["error"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        contract.code = (lower["code"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        contract.origin = (lower["origin"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        contract.action = (lower["action"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        contract.retryMode = (lower["retry_mode"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let flag = lower["retryable"] as? Bool {
            contract.retryable = flag
            contract.retryDenied = !flag
        }
        let retryRaw = (lower["retry_after_seconds"] as? Int) ?? (lower["retry_after"] as? Int) ?? 0
        contract.retryAfterSeconds = max(0, retryRaw)
        return contract
    }

    public func gatewayAction(status: Int) -> String {
        switch (status, origin, code, action) {
        case (401, "gateway", "SESSION_INVALID", "bootstrap_session"): return "bootstrap_session"
        case (428, "gateway", "VERIFY_REQUIRED", "verify"): return "verify"
        default: return ""
        }
    }

    public func providerRetry(status: Int) -> Bool {
        status == 503
            && origin == "provider"
            && code == "PROVIDER_UNAVAILABLE"
            && retryable
            && retryMode == "same_operation"
    }

    public func replaceTicket(status: Int) -> Bool {
        status == 403
            && code == "TICKET_INVALID"
            && retryable
            && (origin.isEmpty || origin == "gateway")
            && (retryMode.isEmpty || retryMode == "same_operation")
    }

    public func busy(status: Int) -> Bool {
        status == 429
            && code == "V2_BUSY"
            && (origin.isEmpty || origin == "gateway")
            && !retryDenied
            && (retryMode.isEmpty || retryMode == "same_operation")
    }

    public func requestAuthInvalid(status: Int) -> Bool {
        status == 403
            && origin == "gateway"
            && code == "REQUEST_AUTH_INVALID"
            && action.isEmpty
    }

    public static func providerDelay(seconds: Int, attempt: Int) -> TimeInterval {
        let backoffMs = 250 << min(attempt, 4)
        let jitterMs = Int.random(in: 0..<max(1, backoffMs / 4))
        let baseMs = max(max(0, seconds) * 1000, backoffMs)
        return TimeInterval(baseMs + jitterMs) / 1000.0
    }
}

// MARK: - Proof-of-Work (sha256-lz-v1)

public struct PoWPolicy: Sendable, Equatable {
    public let maxBits: UInt8
    public let maxTtlMs: UInt64

    public static let algorithm = "sha256-lz-v1"
    public static let maxAllowedBits: UInt8 = 16
    public static let maxAllowedTtlMs: UInt64 = 30_000

    private struct DiscoveryPayload: Decodable {
        struct Capabilities: Decodable {
            let version: UInt8
            let optional: Bool
            let algorithms: [String]
            let free_bootstrap_offer: Bool
            let post_session_offer: Bool
            let max_bits: UInt8
            let max_ttl_ms: UInt64
            let answer_path: String
        }
        let status: String
        let version: String
        let device_verification: UInt8
        let pow_v2: Capabilities
    }

    public static func parse(from headers: [String: String]) -> PoWPolicy? {
        let matches = headers.filter { $0.key.lowercased() == "x-mornye-pow-discovery" }
        guard matches.count == 1,
              let value = matches.first?.value,
              value.count <= 2048,
              let data = Data(base64URLNoPad: value),
              let decoded = try? JSONDecoder().decode(DiscoveryPayload.self, from: data) else {
            return nil
        }
        let p = decoded.pow_v2
        guard decoded.status == "ok",
              decoded.version == "v2",
              decoded.device_verification == 1,
              p.version == 1,
              p.optional,
              !p.free_bootstrap_offer,
              p.post_session_offer,
              p.algorithms.contains(algorithm),
              (1...maxAllowedBits).contains(p.max_bits),
              (1...maxAllowedTtlMs).contains(p.max_ttl_ms),
              p.answer_path == "/v2/pow/answer" else {
            return nil
        }
        return PoWPolicy(maxBits: p.max_bits, maxTtlMs: p.max_ttl_ms)
    }
}

public struct PoWChallenge: Decodable, Sendable {
    public let eligible: Bool
    public let v: UInt8
    public let alg: String
    public let op: String
    public let challenge: String
    public let bits: UInt8
    public let server_time_ms: UInt64
    public let expires_at_ms: UInt64
}

public enum PoWSolver {
    public struct Answer: Encodable, Sendable {
        public let v: UInt8 = 1
        public let op: String
        public let challenge: String
        public let counter: UInt64
    }

    public static func solve(
        challenge: PoWChallenge,
        policy: PoWPolicy,
        budgetSeconds: TimeInterval = 5.0
    ) -> Data? {
        guard challenge.eligible,
              challenge.v == 1,
              challenge.alg == PoWPolicy.algorithm,
              challenge.op.count == 32,
              challenge.op.allSatisfy({ $0.isHexDigit && !$0.isUppercase }),
              challenge.challenge.count == 32,
              (1...policy.maxBits).contains(challenge.bits),
              challenge.server_time_ms > 0,
              challenge.expires_at_ms > challenge.server_time_ms else {
            return nil
        }

        let lifetimeMs = challenge.expires_at_ms - challenge.server_time_ms
        guard (1...policy.maxTtlMs).contains(lifetimeMs),
              let challengeBytes = Data(base64URLNoPad: challenge.challenge),
              challengeBytes.count == 24 else {
            return nil
        }

        let deadline = Date().addingTimeInterval(min(budgetSeconds, TimeInterval(lifetimeMs) / 1000.0))
        var input = Data(count: 32)
        input.replaceSubrange(0..<24, with: challengeBytes)

        for counter in 0..<UInt64(262_144) {
            if counter % 128 == 0 && Date() >= deadline {
                return nil
            }
            var be = counter.bigEndian
            withUnsafeBytes(of: &be) { ptr in
                input.replaceSubrange(24..<32, with: ptr)
            }
            let digest = Array(SHA256.hash(data: input))
            let head = (UInt16(digest[0]) << 8) | UInt16(digest[1])
            if head.leadingZeroBitCount >= Int(challenge.bits) {
                let answer = Answer(op: challenge.op, challenge: challengeBytes.base64URLNoPad, counter: counter)
                return try? JSONEncoder().encode(answer)
            }
        }
        return nil
    }
}

// MARK: - Client

public enum SignedSessionError: LocalizedError {
    case invalidConfig(String)
    case invalidRoute(String)
    case clockSkew
    case verificationRequired(String)
    case missingTicket
    case ticketSessionMismatch
    case unavailableSession

    public var errorDescription: String? {
        switch self {
        case .invalidConfig(let m): return m
        case .invalidRoute(let m): return m
        case .clockSkew: return "CLOCK_SKEW"
        case .verificationRequired(let url): return "VERIFY_REQUIRED: \(url)"
        case .missingTicket: return "no pending ticket for this operation"
        case .ticketSessionMismatch: return "ticket does not match issuing session"
        case .unavailableSession: return "gateway did not issue a usable session"
        }
    }
}

public enum BootstrapResult: Sendable {
    case sessionReady
    case verificationRequired(authURL: String, callbackURL: String, state: String)
}

public struct SignedFetchResult: Sendable {
    public let statusCode: Int
    public let ok: Bool
    public let requestURL: String
    public let url: String
    public let body: String
    public let headers: [String: String]
    public let contract: ErrorContract
}

public actor SignedSessionClient {
    public let config: SignedSessionConfig
    private var record: SignedSessionRecord
    private var blockedGeneration: String = ""
    private var issuedTicket: (id: String, handle: String, generation: String, mintBody: Data)?
    private let session: URLSession
    private let delegate: SignedSessionURLSessionDelegate?
    private let onBootstrap: (@Sendable () async throws -> String)?
    private let onRefresh: (@Sendable () async throws -> Void)?
    private let onLog: (@Sendable (String, String) -> Void)?

    public init(
        config: SignedSessionConfig,
        record: SignedSessionRecord = SignedSessionRecord(),
        urlSession: URLSession? = nil,
        onBootstrap: (@Sendable () async throws -> String)? = nil,
        onRefresh: (@Sendable () async throws -> Void)? = nil,
        onLog: (@Sendable (String, String) -> Void)? = nil
    ) {
        self.config = config
        self.record = record
        self.onBootstrap = onBootstrap
        self.onRefresh = onRefresh
        self.onLog = onLog

        if let urlSession {
            self.session = urlSession
            self.delegate = nil
        } else {
            let delegate = SignedSessionURLSessionDelegate(onLog: onLog)
            let configuration = URLSessionConfiguration.default
            configuration.timeoutIntervalForRequest = 60
            configuration.timeoutIntervalForResource = 120
            self.session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
            self.delegate = delegate
        }
    }

    public func updateRecord(_ newRecord: SignedSessionRecord) {
        self.record = newRecord
        if !newRecord.generation.isEmpty && newRecord.generation != blockedGeneration {
            blockedGeneration = ""
        }
    }

    public func currentRecord() -> SignedSessionRecord {
        record
    }

    public func signedFetch(
        method: String,
        path: String,
        body: Data = Data(),
        headers: [String: String] = [:]
    ) async throws -> SignedFetchResult {
        let upperMethod = method.trimmingCharacters(in: .whitespaces).uppercased()
        let route = String(path.split(separator: "?", maxSplits: 1).first ?? "")

        if route.lowercased().contains("/device/migrate") || route.contains("..") || route.contains("//") {
            throw SignedSessionError.invalidRoute("reserved or invalid signed route")
        }

        let ticketHeader = "\(config.headerPrefix)Ticket"
        let suppliedTicket = headers.first { $0.key.caseInsensitiveCompare(ticketHeader) == .orderedSame }
        let isTicketed = suppliedTicket != nil
        let isMint = upperMethod == "POST"
            && path == config.endpoints.tickets
            && !path.isEmpty
            && headers.isEmpty
            && body.count <= 4096

        var activeTicket: (id: String, handle: String, generation: String, mintBody: Data)?
        if isMint || isTicketed {
            activeTicket = issuedTicket
            issuedTicket = nil
        }
        if isTicketed && activeTicket == nil {
            throw SignedSessionError.missingTicket
        }

        if !isTicketed && record.isRefreshDue(config: config) {
            if let onRefresh {
                try? await onRefresh()
            } else {
                try? await refresh()
            }
        }

        if !record.isUsable() || record.generation == blockedGeneration {
            let verifyURL = try await runBootstrap()
            if !verifyURL.isEmpty {
                throw SignedSessionError.verificationRequired(verifyURL)
            }
            guard record.isUsable(), record.generation != blockedGeneration else {
                throw SignedSessionError.unavailableSession
            }
        }

        var requestHeaders = headers
        if let saved = activeTicket, let supplied = suppliedTicket {
            guard saved.handle == supplied.value || saved.id == supplied.value,
                  saved.generation == record.generation else {
                throw SignedSessionError.ticketSessionMismatch
            }
            requestHeaders[supplied.key] = saved.id
        }

        let started = Date()
        var sessionRetries = 0
        var providerRetries = 0
        var authRetried = false

        while true {
            let (status, reqURL, respURL, respBody, respHeaders) = try await performSignedRequest(
                method: upperMethod,
                path: path,
                body: body,
                extraHeaders: requestHeaders
            )

            var visibleBody = respBody
            if isMint, status == 200, let ticketId = extractTicketId(from: respBody) {
                let handle = randomHex(byteCount: 16)
                issuedTicket = (id: ticketId, handle: handle, generation: record.generation, mintBody: body)
                var obj: [String: Any] = ["ticket_id": handle]
                if let raw = try? JSONSerialization.jsonObject(with: respBody) as? [String: Any],
                   let expires = raw["expires_in"] {
                    obj["expires_in"] = expires
                }
                if let encoded = try? JSONSerialization.data(withJSONObject: obj) {
                    visibleBody = encoded
                }
            }

            let contract = (200..<300).contains(status) ? ErrorContract() : ErrorContract.parse(body: respBody)
            if status == 403 && contract.code == "CLOCK_SKEW" {
                throw SignedSessionError.clockSkew
            }

            if contract.replaceTicket(status: status),
               upperMethod == "POST",
               let saved = activeTicket,
               let ticketKey = suppliedTicket?.key {
                activeTicket = nil
                let delay = ErrorContract.providerDelay(seconds: contract.retryAfterSeconds, attempt: 0)
                if Date().timeIntervalSince(started) + delay < 50 {
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    let (rStatus, _, _, rBody, _) = try await performSignedRequest(
                        method: "POST",
                        path: config.endpoints.tickets,
                        body: saved.mintBody,
                        extraHeaders: [:]
                    )
                    if rStatus == 200, let newId = extractTicketId(from: rBody), newId != saved.id {
                        requestHeaders[ticketKey] = newId
                        continue
                    }
                }
            }

            let isBusy = contract.busy(status: status)
            if isBusy || contract.providerRetry(status: status) {
                let maxRetries = isBusy ? 4 : 2
                let delay = ErrorContract.providerDelay(seconds: contract.retryAfterSeconds, attempt: providerRetries)
                if providerRetries < maxRetries && Date().timeIntervalSince(started) + delay < 50 {
                    providerRetries += 1
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    continue
                }
            }

            if contract.requestAuthInvalid(status: status) && !isTicketed && !authRetried {
                authRetried = true
                continue
            }

            let action = contract.gatewayAction(status: status)
            if !action.isEmpty && sessionRetries < 1 {
                if action == "bootstrap_session" {
                    record.clearSession()
                    blockedGeneration = ""
                } else if action == "verify" {
                    blockedGeneration = record.generation
                }
                let verifyURL = try await runBootstrap()
                if !verifyURL.isEmpty {
                    throw SignedSessionError.verificationRequired(verifyURL)
                }
                if !isTicketed && record.isUsable() {
                    sessionRetries += 1
                    continue
                }
            }

            return SignedFetchResult(
                statusCode: status,
                ok: (200..<300).contains(status),
                requestURL: reqURL,
                url: respURL,
                body: String(decoding: visibleBody, as: UTF8.self),
                headers: respHeaders,
                contract: contract
            )
        }
    }

    public func bootstrap() async throws -> BootstrapResult {
        if record.isUsable() && record.generation != blockedGeneration {
            return .sessionReady
        }
        if record.installId.trimmingCharacters(in: .whitespaces).isEmpty {
            record.installId = randomHex(byteCount: 16)
        }

        guard let baseURL = config.endpointURL(for: config.endpoints.bootstrap),
              var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw SignedSessionError.invalidRoute("invalid bootstrap URL")
        }
        components.queryItems = [
            URLQueryItem(name: "app_version", value: config.appVersion),
            URLQueryItem(name: "install_id", value: record.installId)
        ]
        guard let url = components.url else {
            throw SignedSessionError.invalidRoute("cannot build bootstrap URL")
        }

        let started = Date()
        var attempt = 0
        let data: Data

        while true {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.httpMethod = "GET"
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("Mornye/\(config.appVersion)", forHTTPHeaderField: "User-Agent")

            let (respData, response): (Data, URLResponse)
            do {
                (respData, response) = try await performDataTask(request: request)
            } catch {
                let detail = describeNetworkError(error, method: "GET", urlString: url.absoluteString)
                onLog?("ERROR", "bootstrap failed: \(detail)")
                throw SignedSessionError.invalidRoute(detail)
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0

            if status == 429 {
                let contract = ErrorContract.parse(body: respData)
                if contract.code != "V2_BUSY" {
                    throw SignedSessionError.invalidRoute("GATEWAY_RATE_LIMITED")
                }
                let delay = ErrorContract.providerDelay(seconds: contract.retryAfterSeconds, attempt: attempt)
                if !contract.busy(status: 429) || attempt >= 2 || Date().timeIntervalSince(started) + delay >= 25 {
                    throw SignedSessionError.invalidRoute("SERVER_BUSY")
                }
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                attempt += 1
                continue
            }

            if !(200..<300).contains(status) {
                let contract = ErrorContract.parse(body: respData)
                if status == 403 && contract.code == "CLOCK_SKEW" {
                    throw SignedSessionError.clockSkew
                }
                throw SignedSessionError.invalidRoute("bootstrap failed: HTTP \(status) (\(url.absoluteString))")
            }

            data = respData
            break
        }

        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SignedSessionError.invalidRoute("invalid bootstrap JSON")
        }

        if let session = parseSessionRecord(from: obj),
           !session.sessionId.isEmpty || !session.sessionSecret.isEmpty {
            guard session.isUsable(), parseISO8601(session.expiresAt) != nil else {
                throw SignedSessionError.invalidRoute("invalid or expired bootstrap session")
            }
            record.sessionId = session.sessionId
            record.sessionSecret = session.sessionSecret
            record.expiresAt = session.expiresAt
            record.refreshAfter = session.refreshAfter
            record.capabilities = session.capabilities
            blockedGeneration = ""
            return .sessionReady
        }

        var authURL = (obj["auth_url"] as? String) ?? ""
        if authURL.isEmpty {
            authURL = (obj["challenge_url"] as? String) ?? ""
        }
        let challengeId = (obj["challenge_id"] as? String) ?? ""
        var state = randomHex(byteCount: 16)

        if let parsed = URLComponents(string: authURL),
           let serverState = parsed.queryItems?.first(where: { $0.name == "state" })?.value,
           !serverState.trimmingCharacters(in: .whitespaces).isEmpty {
            state = serverState.trimmingCharacters(in: .whitespaces)
        } else if !authURL.isEmpty, var parsed = URLComponents(string: authURL) {
            var items = parsed.queryItems ?? []
            items.append(URLQueryItem(name: "state", value: state))
            parsed.queryItems = items
            authURL = parsed.string ?? authURL
        }

        let callbackURL = withQuery(config.callbackUrl, items: [("state", state)]) ?? config.callbackUrl
        if authURL.isEmpty && !challengeId.isEmpty {
            let cb = withQuery(config.callbackUrl, items: [("cb_version", "v2grant"), ("state", state)]) ?? config.callbackUrl
            if let baseChallenge = config.endpointURL(for: config.endpoints.challenge)?.absoluteString {
                authURL = withQuery(baseChallenge, items: [("id", challengeId), ("cb", cb)]) ?? ""
            }
        }

        guard !authURL.isEmpty else {
            throw SignedSessionError.invalidRoute("bootstrap returned no session or challenge")
        }
        return .verificationRequired(authURL: authURL, callbackURL: callbackURL, state: state)
    }

    public func completeGrant(_ grant: String) async throws {
        guard let url = config.endpointURL(for: config.endpoints.exchange) else {
            throw SignedSessionError.invalidRoute("invalid exchange URL")
        }
        if record.installId.trimmingCharacters(in: .whitespaces).isEmpty {
            record.installId = randomHex(byteCount: 16)
        }

        let payload: [String: String] = [
            "grant": grant,
            "install_id": record.installId,
            "app_version": config.appVersion,
            "platform": config.platform
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)

        for attempt in 0..<3 {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("Mornye/\(config.appVersion)", forHTTPHeaderField: "User-Agent")

            let (respData, response): (Data, URLResponse)
            do {
                (respData, response) = try await performDataTask(request: request)
            } catch {
                let detail = describeNetworkError(error, method: "POST", urlString: url.absoluteString)
                onLog?("ERROR", "exchange failed: \(detail)")
                throw SignedSessionError.invalidRoute(detail)
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let contract = ErrorContract.parse(body: respData)

            if contract.busy(status: status) && contract.retryAfterSeconds < 30 && attempt < 2 {
                let delay = ErrorContract.providerDelay(seconds: contract.retryAfterSeconds, attempt: attempt)
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                continue
            }

            if !(200..<300).contains(status) {
                if status == 403 && contract.code == "CLOCK_SKEW" {
                    throw SignedSessionError.clockSkew
                }
                throw SignedSessionError.invalidRoute("session exchange failed: HTTP \(status) (\(url.absoluteString))")
            }

            guard let obj = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
                  let exchanged = parseSessionRecord(from: obj),
                  exchanged.isUsable(),
                  parseISO8601(exchanged.expiresAt) != nil else {
                throw SignedSessionError.invalidRoute("session exchange response missing session fields")
            }

            record.sessionId = exchanged.sessionId
            record.sessionSecret = exchanged.sessionSecret
            record.expiresAt = exchanged.expiresAt
            record.refreshAfter = exchanged.refreshAfter
            record.capabilities = exchanged.capabilities
            blockedGeneration = ""
            return
        }
        throw SignedSessionError.invalidRoute("session exchange did not complete")
    }

    public func refresh() async throws {
        guard !config.endpoints.refresh.isEmpty,
              record.isRefreshDue(config: config),
              record.generation != blockedGeneration else {
            return
        }
        let body = try JSONSerialization.data(withJSONObject: ["install_id": record.installId])
        let (status, _, _, respData, _) = try await performSignedRequest(
            method: "POST",
            path: config.endpoints.refresh,
            body: body,
            extraHeaders: [:]
        )
        guard (200..<300).contains(status) else {
            throw SignedSessionError.invalidRoute("session refresh failed: HTTP \(status)")
        }
        guard let obj = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
              let refreshed = parseSessionRecord(from: obj) else {
            throw SignedSessionError.invalidRoute("invalid session refresh response")
        }
        if refreshed.sessionId.isEmpty != refreshed.sessionSecret.isEmpty {
            throw SignedSessionError.invalidRoute("invalid session refresh response")
        }
        if !refreshed.expiresAt.isEmpty {
            guard let exp = parseISO8601(refreshed.expiresAt), exp > Date() else {
                throw SignedSessionError.invalidRoute("expired session refresh response")
            }
            record.expiresAt = refreshed.expiresAt
        }
        if !refreshed.refreshAfter.isEmpty { record.refreshAfter = refreshed.refreshAfter }
        if !refreshed.sessionId.isEmpty { record.sessionId = refreshed.sessionId }
        if !refreshed.sessionSecret.isEmpty { record.sessionSecret = refreshed.sessionSecret }
        if !refreshed.capabilities.isEmpty { record.capabilities = refreshed.capabilities }
    }

    private func runBootstrap() async throws -> String {
        if let onBootstrap {
            return try await onBootstrap()
        }
        switch try await bootstrap() {
        case .sessionReady:
            return ""
        case .verificationRequired(let authURL, _, _):
            return authURL
        }
    }

    private func performDataTask(request: URLRequest) async throws -> (Data, URLResponse) {
        let session = self.session
        let taskBox = DataTaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, URLResponse), Error>) in
                let task = session.dataTask(with: request) { data, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let data, let response {
                        continuation.resume(returning: (data, response))
                    } else {
                        continuation.resume(throwing: SignedSessionError.invalidRoute("empty response"))
                    }
                }
                taskBox.set(task)
                task.resume()
            }
        } onCancel: {
            taskBox.cancel()
        }
    }

    private func performSignedRequest(
        method: String,
        path: String,
        body: Data,
        extraHeaders: [String: String]
    ) async throws -> (Int, String, String, Data, [String: String]) {
        guard let url = config.endpointURL(for: path) else {
            throw SignedSessionError.invalidRoute("invalid signed session URL: \(path)")
        }

        let signed = try SignedRequestSigner.signedHeaders(
            config: config,
            record: record,
            method: method,
            url: url,
            body: body,
            nonce: randomHex(byteCount: 12)
        )

        var merged: [String: String] = [:]
        for (k, v) in signed { merged[k.lowercased()] = v }
        if !body.isEmpty {
            merged["content-type"] = "application/json"
        }

        for (rawKey, value) in extraHeaders {
            let key = rawKey.lowercased()
            let forbidden = (merged[key] != nil && key != "content-type")
                || key.hasPrefix("x-mornye-device-")
                || key.hasPrefix("x-mornye-pow")
                || key == "x-mornye-auth-intent"
                || key == "x-mornye-package-sha256"
                || key == "host"
                || key == "content-length"
                || key == "transfer-encoding"
            if forbidden {
                throw SignedSessionError.invalidRoute("cannot override signed request headers")
            }
            merged[key] = value
        }

        if merged["accept"] == nil {
            merged["accept"] = "application/json"
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = method
        if !body.isEmpty { request.httpBody = body }
        for (k, v) in merged { request.setValue(v, forHTTPHeaderField: k) }
        request.setValue("Mornye/\(config.appVersion)", forHTTPHeaderField: "User-Agent")

        onLog?("DEBUG", "REQUEST \(method) \(url.absoluteString) bodyBytes=\(body.count)")

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await performDataTask(request: request)
        } catch {
            let detail = describeNetworkError(error, method: method, urlString: url.absoluteString)
            onLog?("ERROR", "SIGNED transport error: \(detail)")
            throw SignedSessionError.invalidRoute(detail)
        }

        let http = response as? HTTPURLResponse
        var respHeaders: [String: String] = [:]
        http?.allHeaderFields.forEach { key, val in
            respHeaders[String(describing: key)] = String(describing: val)
        }
        return (
            http?.statusCode ?? 0,
            url.absoluteString,
            http?.url?.absoluteString ?? url.absoluteString,
            data,
            respHeaders
        )
    }

    private func parseSessionRecord(from obj: [String: Any]) -> SignedSessionRecord? {
        var lower: [String: Any] = [:]
        for (k, v) in obj { lower[k.lowercased()] = v }
        let refreshAfter = (lower["refresh_after"] as? String) ?? ""
        if !refreshAfter.isEmpty && parseISO8601(refreshAfter) == nil {
            return nil
        }
        return SignedSessionRecord(
            installId: record.installId,
            sessionId: (lower["session_id"] as? String) ?? "",
            sessionSecret: (lower["session_secret"] as? String) ?? "",
            expiresAt: (lower["expires_at"] as? String) ?? "",
            refreshAfter: refreshAfter,
            capabilities: (lower["capabilities"] as? [String]) ?? []
        )
    }

    private func withQuery(_ urlString: String, items: [(String, String)]) -> String? {
        guard var components = URLComponents(string: urlString) else { return nil }
        var queryItems = components.queryItems ?? []
        for (name, value) in items {
            queryItems.removeAll { $0.name == name }
            queryItems.append(URLQueryItem(name: name, value: value))
        }
        components.queryItems = queryItems
        return components.string
    }

    private func extractTicketId(from data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let raw = (obj["ticket_id"] as? String) ?? (obj["ticket"] as? String)
        guard let id = raw, !id.isEmpty, id.count <= 4096 else { return nil }
        return id
    }
}
