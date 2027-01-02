import Foundation
import AVFoundation
import JavaScriptCore
import CryptoKit
import CommonCrypto

extension ExtensionRuntime {
    nonisolated func installHostBridge(
        into context: JSContext,
        extensionID: String,
        displayName: String? = nil,
        reportDownloadProgress: Bool = true,
        activeCandidateID: String? = nil
    ) {
        let storagePrefix = "losslessplayer.ext.storage.\(extensionID)."
        let bodyLimit = maxBodyLogLength
        let extLabel = displayName ?? extensionID

        context.evaluateScript("""
        globalThis.__registeredExtension = null;
        function registerExtension(obj) {
            globalThis.__registeredExtension = obj || null;
        }
        var gobackend = {
            checkISRCExists: function() { return { exists: false, filePath: "" }; },
            getAudioQuality: function() { return null; },
            getLyricsLRC: function() { return null; }
        };
        """)

        let btoa: @convention(block) (String) -> String = { input in
            Data(input.utf8).base64EncodedString()
        }
        context.setObject(btoa, forKeyedSubscript: "btoa" as NSString)

        let atob: @convention(block) (String) -> String = { input in
            guard let data = Data(base64Encoded: input),
                  let decoded = String(data: data, encoding: .utf8) else {
                return ""
            }
            return decoded
        }
        context.setObject(atob, forKeyedSubscript: "atob" as NSString)

        let logBridge: @convention(block) (String, String) -> Void = { [weak self] level, message in
            self?.appendLog(level: level.uppercased(), category: "JS:\(extensionID)", message: message)
        }
        context.setObject(logBridge, forKeyedSubscript: "__logBridge" as NSString)
        context.evaluateScript("""
        function __formatLogArgs(args) {
            var out = [];
            for (var i = 0; i < args.length; i++) {
                var item = args[i];
                if (typeof item === 'string') { out.push(item); }
                else {
                    try { out.push(JSON.stringify(item)); }
                    catch (e) { out.push(String(item)); }
                }
            }
            return out.join(' ');
        }
        var log = {
            info: function() { __logBridge("INFO", __formatLogArgs(arguments)); },
            warn: function() { __logBridge("WARN", __formatLogArgs(arguments)); },
            error: function() { __logBridge("ERROR", __formatLogArgs(arguments)); },
            debug: function() { __logBridge("DEBUG", __formatLogArgs(arguments)); }
        };
        var console = {
            log: function() { __logBridge("INFO", __formatLogArgs(arguments)); },
            warn: function() { __logBridge("WARN", __formatLogArgs(arguments)); },
            error: function() { __logBridge("ERROR", __formatLogArgs(arguments)); },
            debug: function() { __logBridge("DEBUG", __formatLogArgs(arguments)); }
        };
        """)

        let storageGet: @convention(block) (String) -> String? = { [weak self] key in
            let value = UserDefaults.standard.string(forKey: storagePrefix + key)
            self?.appendLog(level: "DEBUG", category: "STORAGE:\(extensionID)", message: "GET \"\(key)\" -> \(value != nil ? "(\(value!.count) chars)" : "nil")")
            return value
        }
        let storageSet: @convention(block) (String, String) -> Void = { [weak self] key, value in
            UserDefaults.standard.set(value, forKey: storagePrefix + key)
            self?.appendLog(level: "DEBUG", category: "STORAGE:\(extensionID)", message: "SET \"\(key)\" (\(value.count) chars)")
        }
        context.setObject(storageGet, forKeyedSubscript: "__storageGet" as NSString)
        context.setObject(storageSet, forKeyedSubscript: "__storageSet" as NSString)
        context.evaluateScript("""
        var storage = {
            get: function(key) {
                var raw = __storageGet(String(key));
                if (raw === null || raw === undefined) return null;
                try { return JSON.parse(raw); } catch (e) { return raw; }
            },
            set: function(key, val) {
                __storageSet(String(key), typeof val === 'string' ? val : JSON.stringify(val));
            }
        };
        """)

        let sha256Block: @convention(block) (String) -> String = { input in
            let digest = SHA256.hash(data: Data(input.utf8))
            return digest.map { String(format: "%02x", $0) }.joined()
        }
        let md5Block: @convention(block) (String) -> String = { input in
            let digest = Insecure.MD5.hash(data: Data(input.utf8))
            return digest.map { String(format: "%02x", $0) }.joined()
        }
        let randomHexBlock: @convention(block) (Int) -> String = { count in
            let byteCount = max(1, min(count, 64))
            var bytes = [UInt8](repeating: 0, count: byteCount)
            _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        let sleepBlock: @convention(block) (Int) -> Bool = { ms in
            Thread.sleep(forTimeInterval: Double(max(0, ms)) / 1000.0)
            return true
        }
        let isCancelledBlock: @convention(block) () -> Bool = { [weak self] in
            self?.isCandidateCancelled(activeCandidateID) ?? false
        }
        context.setObject(sha256Block, forKeyedSubscript: "__sha256" as NSString)
        context.setObject(md5Block, forKeyedSubscript: "__md5" as NSString)
        context.setObject(randomHexBlock, forKeyedSubscript: "__randomHex" as NSString)
        context.setObject(sleepBlock, forKeyedSubscript: "__sleep" as NSString)
        context.setObject(isCancelledBlock, forKeyedSubscript: "__isDownloadCancelled" as NSString)
        context.evaluateScript("""
        var utils = {
            appUserAgent: function() { return "LosslessPlayer/1.0 (iOS)"; },
            randomUserAgent: function() { return "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"; },
            appVersion: function() { return "1.0.0"; },
            sha256: function(s) { return __sha256(String(s || "")); },
            md5: function(s) { return __md5(String(s || "")); },
            randomHex: function(n) { return __randomHex(Number(n || 16)); },
            base64Encode: function(s) { return btoa(String(s || "")); },
            base64Decode: function(s) { return atob(String(s || "")); },
            sleep: function(ms) { return __sleep(Number(ms || 0)); },
            isDownloadCancelled: function() { return Boolean(__isDownloadCancelled()); },
            isRequestCancelled: function() { return Boolean(__isDownloadCancelled()); },
            getResolutionRemainingMs: function() { return 90000; }
        };
        """)

        let httpRequest: @convention(block) (String, String, String?, String?) -> String = { [weak self] method, urlString, body, headersJSON in
            guard let url = URL(string: urlString),
                  url.scheme == "https" || url.scheme == "http" else {
                self?.appendLog(level: "ERROR", category: "HTTP:\(extensionID)", message: "INVALID URL: \(method) \(urlString)")
                return Self.encodeJSON(["statusCode": 0, "body": "", "error": "Invalid URL"])
            }

            let upperMethod = method.uppercased()
            let isDeezerGateway = urlString.contains("deezer.com/ajax/gw-light.php")
            let gatewayKey = "deezer.gw-light"

            if isDeezerGateway, let self {
                let blockedUntil = self.gatewayCacheLock.withLock { self.gatewayUnavailableUntil[gatewayKey] }
                if let blockedUntil, blockedUntil > Date() {
                    self.appendLog(level: "WARN", category: "HTTP:\(extensionID)", message: "SKIPPED \(upperMethod) \(urlString) (cached unreachable)")
                    return Self.encodeJSON(["statusCode": 0, "body": "", "error": "Gateway temporarily skipped after timeout"])
                }
            }

            let reqTimeout: TimeInterval = isDeezerGateway ? 4 : 20
            let semTimeout: TimeInterval = isDeezerGateway ? 5 : 25

            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: reqTimeout)
            request.httpMethod = upperMethod

            if let headersJSON,
               let hData = headersJSON.data(using: .utf8),
               let headers = try? JSONSerialization.jsonObject(with: hData) as? [String: Any] {
                for (k, v) in headers {
                    request.setValue(String(describing: v), forHTTPHeaderField: k)
                }
            }
            if let body, upperMethod != "GET", upperMethod != "HEAD" {
                request.httpBody = body.data(using: .utf8)
            }

            let reqHeadersStr = headersJSON ?? "{}"
            let reqBodyStr = body.map { self?.truncateForLog($0, limit: bodyLimit) ?? $0 } ?? ""
            self?.appendLog(
                level: "INFO",
                category: "HTTP:\(extensionID)",
                message: "REQUEST \(upperMethod) \(urlString)\nReqHeaders: \(reqHeadersStr)\(reqBodyStr.isEmpty ? "" : "\nReqBody: \(reqBodyStr)")"
            )

            let start = Date()
            let semaphore = DispatchSemaphore(value: 0)
            var statusCode = 0
            var bodyString = ""
            var responseHeaders: [String: String] = [:]
            var errorText: String?

            let task = URLSession.shared.dataTask(with: request) { data, response, error in
                if let error {
                    errorText = error.localizedDescription
                }
                if let http = response as? HTTPURLResponse {
                    statusCode = http.statusCode
                    responseHeaders = Self.stringifyHeaders(http.allHeaderFields)
                }
                if let data {
                    bodyString = String(data: data, encoding: .utf8) ?? ""
                }
                semaphore.signal()
            }
            task.resume()
            let waitResult = semaphore.wait(timeout: .now() + semTimeout)
            let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)

            if waitResult == .timedOut {
                task.cancel()
                errorText = "Request timed out after \(Int(semTimeout))s"
            }

            if isDeezerGateway, (errorText != nil || statusCode == 0), let self {
                self.gatewayCacheLock.withLock {
                    self.gatewayUnavailableUntil[gatewayKey] = Date().addingTimeInterval(600)
                }
                self.appendLog(level: "WARN", category: "HTTP:\(extensionID)", message: "Cached gw-light.php unreachable for 600s")
            }

            let resBodyPreview = self?.truncateForLog(bodyString, limit: bodyLimit) ?? bodyString
            self?.appendLog(
                level: (errorText != nil || statusCode >= 400) ? "ERROR" : "INFO",
                category: "HTTP:\(extensionID)",
                message: "RESPONSE \(statusCode) \(upperMethod) \(urlString) (\(elapsedMs) ms)\(errorText != nil ? "\nError: \(errorText!)" : "")\nResHeaders: \(Self.encodeJSON(responseHeaders))\nResBody (\(bodyString.count) chars): \(resBodyPreview)"
            )

            var payload: [String: Any] = [
                "statusCode": statusCode,
                "body": bodyString,
                "headers": responseHeaders
            ]
            if let errorText { payload["error"] = errorText }
            return Self.encodeJSON(payload)
        }
        context.setObject(httpRequest, forKeyedSubscript: "__httpRequest" as NSString)
        context.evaluateScript("""
        var http = {
            get: function(url, headers) {
                return JSON.parse(__httpRequest("GET", String(url), null, headers ? JSON.stringify(headers) : null));
            },
            post: function(url, body, headers) {
                return JSON.parse(__httpRequest("POST", String(url), body !== undefined && body !== null ? String(body) : "", headers ? JSON.stringify(headers) : null));
            },
            put: function(url, body, headers) {
                return JSON.parse(__httpRequest("PUT", String(url), body !== undefined && body !== null ? String(body) : "", headers ? JSON.stringify(headers) : null));
            },
            delete: function(url, headers) {
                return JSON.parse(__httpRequest("DELETE", String(url), null, headers ? JSON.stringify(headers) : null));
            },
            request: function(method, url, body, headers) {
                return JSON.parse(__httpRequest(String(method || "GET"), String(url), body !== undefined && body !== null ? String(body) : null, headers ? JSON.stringify(headers) : null));
            }
        };
        """)

        let signedSessionConfigure: @convention(block) (String) -> String = { [weak self] configJSON in
            guard let self, let data = configJSON.data(using: .utf8) else {
                return Self.encodeJSON(["ok": false, "error": "Invalid config JSON"])
            }
            do {
                let config = try JSONDecoder().decode(SignedSessionConfig.self, from: data)
                self.saveSignedSessionConfig(config, for: extensionID)
                let record = Self.loadSignedSessionRecord(for: extensionID)
                let client = self.makeSignedSessionClient(config: config, record: record, extensionID: extensionID)
                self.sessionLock.withLock {
                    self.signedSessionClients[extensionID] = client
                }
                self.appendLog(level: "INFO", category: "SESSION:\(extensionID)", message: "JS configured namespace=\(config.namespace)")
                return Self.encodeJSON(["ok": true])
            } catch {
                self.appendLog(level: "ERROR", category: "SESSION:\(extensionID)", message: "Config decode failed: \(error.localizedDescription)")
                return Self.encodeJSON(["ok": false, "error": error.localizedDescription])
            }
        }

        let signedSessionAvailable: @convention(block) () -> Bool = { [weak self] in
            let available = self?.getOrCreateSignedSessionClient(for: extensionID) != nil
            self?.appendLog(level: "DEBUG", category: "SESSION:\(extensionID)", message: "isAvailable() -> \(available)")
            return available
        }

        let signedSessionStatus: @convention(block) () -> String = { [weak self] in
            guard let self, let client = self.getOrCreateSignedSessionClient(for: extensionID) else {
                self?.appendLog(level: "ERROR", category: "SESSION:\(extensionID)", message: "status() -> client is nil")
                return Self.encodeJSON(["authenticated": false, "verification_required": false, "error": "signed session runtime is not available"])
            }
            let sem = DispatchSemaphore(value: 0)
            var result = "{}"
            let hasPending = self.cachedPendingAuth(for: extensionID) != nil
            Task.detached {
                let rec = await client.currentRecord()
                let config = client.config
                result = Self.encodeJSON([
                    "authenticated": rec.isUsable() && !hasPending,
                    "verification_required": hasPending,
                    "expires_at": rec.expiresAt,
                    "install_id": rec.installId,
                    "session_id": rec.sessionId,
                    "app_version": config.appVersion,
                    "platform": config.platform
                ])
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 5)
            self.appendLog(level: "DEBUG", category: "SESSION:\(extensionID)", message: "status() -> \(result)")
            return result
        }

        let signedSessionPreflight: @convention(block) () -> String = { [weak self] in
            guard let self, let client = self.getOrCreateSignedSessionClient(for: extensionID) else {
                self?.appendLog(level: "ERROR", category: "SESSION:\(extensionID)", message: "preflight() -> client is nil")
                return Self.encodeJSON(["ok": false, "error": "signed session runtime is not available"])
            }
            let sem = DispatchSemaphore(value: 0)
            var result = "{}"
            Task.detached {
                do {
                    switch try await client.bootstrap() {
                    case .sessionReady:
                        let rec = await client.currentRecord()
                        Self.saveSignedSessionRecord(rec, for: extensionID)
                        result = Self.encodeJSON(["ok": true, "needsVerification": false])
                    case .verificationRequired(let authURL, let callbackURL, let state):
                        self.storePendingAuth((authURL, callbackURL, state), for: extensionID)
                        result = Self.encodeJSON([
                            "ok": false,
                            "needsVerification": true,
                            "error": "VERIFY_REQUIRED",
                            "open_auth_url": authURL,
                            "auth_url": authURL
                        ])
                    }
                } catch {
                    result = Self.encodeJSON(["ok": false, "error": error.localizedDescription])
                }
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 30)
            self.appendLog(level: "DEBUG", category: "SESSION:\(extensionID)", message: "preflight() -> \(result)")
            return result
        }

        let signedSessionCompleteGrant: @convention(block) (String) -> String = { [weak self] grant in
            guard let self, let client = self.getOrCreateSignedSessionClient(for: extensionID) else {
                self?.appendLog(level: "ERROR", category: "SESSION:\(extensionID)", message: "completeGrant() -> client is nil")
                return Self.encodeJSON(["ok": false, "error": "signed session runtime is not available"])
            }
            let sem = DispatchSemaphore(value: 0)
            var result = "{}"
            Task.detached {
                do {
                    try await client.completeGrant(grant)
                    let rec = await client.currentRecord()
                    Self.saveSignedSessionRecord(rec, for: extensionID)
                    self.sessionLock.withLock {
                        _ = self.pendingAuthState.removeValue(forKey: extensionID)
                    }
                    result = Self.encodeJSON(["ok": true, "expires_at": rec.expiresAt])
                } catch {
                    result = Self.encodeJSON(["ok": false, "error": error.localizedDescription])
                }
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 35)
            self.appendLog(level: "DEBUG", category: "SESSION:\(extensionID)", message: "completeGrant() -> \(result)")
            return result
        }

        let signedSessionClear: @convention(block) () -> String = { [weak self] in
            guard let self, let client = self.getOrCreateSignedSessionClient(for: extensionID) else {
                self?.appendLog(level: "DEBUG", category: "SESSION:\(extensionID)", message: "clear() -> client is nil")
                return Self.encodeJSON(["ok": true])
            }
            let sem = DispatchSemaphore(value: 0)
            Task.detached {
                var rec = await client.currentRecord()
                rec.clearSession()
                await client.updateRecord(rec)
                Self.saveSignedSessionRecord(rec, for: extensionID)
                self.sessionLock.withLock {
                    _ = self.pendingAuthState.removeValue(forKey: extensionID)
                }
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 5)
            self.appendLog(level: "DEBUG", category: "SESSION:\(extensionID)", message: "clear() -> ok")
            return Self.encodeJSON(["ok": true])
        }

        let signedSessionFetch: @convention(block) (String, String, String?, String?) -> String = { [weak self] method, path, body, headersJSON in
            guard let self, let client = self.getOrCreateSignedSessionClient(for: extensionID) else {
                self?.appendLog(level: "ERROR", category: "SESSION:\(extensionID)", message: "fetch(\(method) \(path)) -> client is nil")
                return Self.encodeJSON(["statusCode": 0, "status": 0, "ok": false, "body": "", "error": "signed session runtime is not available"])
            }

            let bodyData = body?.data(using: .utf8) ?? Data()
            var extraHeaders: [String: String] = [:]
            if let headersJSON,
               let hData = headersJSON.data(using: .utf8),
               let dict = try? JSONSerialization.jsonObject(with: hData) as? [String: Any] {
                for (k, v) in dict {
                    extraHeaders[k] = String(describing: v)
                }
            }

            if reportDownloadProgress {
                self.setDownloadProgress(0.10, status: "Запрос к серверу (\(path))...")
            }
            self.appendLog(level: "INFO", category: "SESSION:\(extensionID)", message: "SIGNED \(method.uppercased()) \(path)")
            let start = Date()
            let sem = DispatchSemaphore(value: 0)
            var output = Self.encodeJSON(["statusCode": 0, "status": 0, "ok": false, "body": "", "error": "Request timed out"])

            Task.detached {
                do {
                    let res = try await client.signedFetch(
                        method: method,
                        path: path,
                        body: bodyData,
                        headers: extraHeaders
                    )
                    let rec = await client.currentRecord()
                    Self.saveSignedSessionRecord(rec, for: extensionID)
                    var payload: [String: Any] = [
                        "statusCode": res.statusCode,
                        "status": res.statusCode,
                        "ok": res.ok,
                        "requestURL": res.requestURL,
                        "url": res.url,
                        "body": res.body,
                        "headers": res.headers,
                        "retryAfterSeconds": res.contract.retryAfterSeconds
                    ]
                    if !res.contract.code.isEmpty || !res.contract.origin.isEmpty || !res.contract.action.isEmpty {
                        payload["error"] = res.contract.error
                        payload["code"] = res.contract.code
                        payload["origin"] = res.contract.origin
                        payload["action"] = res.contract.action
                        payload["retryable"] = res.contract.retryable
                        payload["retryMode"] = res.contract.retryMode
                    }
                    output = Self.encodeJSON(payload)
                    let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)
                    let preview = self.truncateForLog(res.body, limit: bodyLimit)
                    self.appendLog(
                        level: res.ok ? "INFO" : "ERROR",
                        category: "SESSION:\(extensionID)",
                        message: "SIGNED RESPONSE \(res.statusCode) \(method.uppercased()) \(res.requestURL) (\(elapsedMs) ms)\nResBody (\(res.body.count) chars): \(preview)"
                    )
                } catch SignedSessionError.verificationRequired(let authURL) {
                    let cb = client.config.callbackUrl
                    let extractedState = Self.extractState(from: authURL)
                    self.storePendingAuth((authURL, cb, extractedState), for: extensionID)
                    output = Self.encodeJSON([
                        "statusCode": 428,
                        "status": 428,
                        "ok": false,
                        "needsVerification": true,
                        "error": "VERIFY_REQUIRED",
                        "open_auth_url": authURL,
                        "auth_url": authURL
                    ])
                    self.appendLog(level: "WARN", category: "SESSION:\(extensionID)", message: "VERIFY_REQUIRED: \(authURL)")
                } catch {
                    output = Self.encodeJSON([
                        "statusCode": 0,
                        "status": 0,
                        "ok": false,
                        "body": "",
                        "error": error.localizedDescription
                    ])
                    self.appendLog(level: "ERROR", category: "SESSION:\(extensionID)", message: "SIGNED ERROR: \(error.localizedDescription)")
                }
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 60)
            return output
        }

        context.setObject(signedSessionConfigure, forKeyedSubscript: "__ssConfigure" as NSString)
        context.setObject(signedSessionAvailable, forKeyedSubscript: "__ssAvailable" as NSString)
        context.setObject(signedSessionStatus, forKeyedSubscript: "__ssStatus" as NSString)
        context.setObject(signedSessionPreflight, forKeyedSubscript: "__ssPreflight" as NSString)
        context.setObject(signedSessionCompleteGrant, forKeyedSubscript: "__ssCompleteGrant" as NSString)
        context.setObject(signedSessionClear, forKeyedSubscript: "__ssClear" as NSString)
        context.setObject(signedSessionFetch, forKeyedSubscript: "__ssFetch" as NSString)
        context.evaluateScript("""
        var signedSession = {
            configure: function(cfg) { return JSON.parse(__ssConfigure(JSON.stringify(cfg || {}))); },
            isAvailable: function() { return Boolean(__ssAvailable()); },
            status: function() { return JSON.parse(__ssStatus()); },
            preflight: function() { return JSON.parse(__ssPreflight()); },
            completeGrant: function(grant) { return JSON.parse(__ssCompleteGrant(String(grant || ""))); },
            clear: function() { return JSON.parse(__ssClear()); },
            fetch: function(method, path, body, headers) {
                var bodyStr = body !== undefined && body !== null ? (typeof body === 'string' ? body : JSON.stringify(body)) : null;
                var hdrStr = headers ? JSON.stringify(headers) : null;
                return JSON.parse(__ssFetch(String(method || "GET"), String(path || ""), bodyStr, hdrStr));
            },
            get: function(path, headers) {
                return signedSession.fetch("GET", path, null, headers);
            },
            post: function(path, body, headers) {
                return signedSession.fetch("POST", path, body, headers);
            }
        };
        var session = {
            configure: function(cfg) { return signedSession.configure(cfg); },
            isAvailable: function() { return signedSession.isAvailable(); },
            status: function() { return signedSession.status(); },
            preflight: function() { return signedSession.preflight(); },
            clear: function() { return signedSession.clear(); },
            signedFetch: function(method, path, body, headers) {
                return signedSession.fetch(method, path, body, headers);
            },
            completeGrant: function(grant) {
                var res = signedSession.completeGrant(grant || "");
                res.success = Boolean(res && (res.ok || res.success));
                return res;
            }
        };
        """)

        let fileExists: @convention(block) (String) -> Bool = { path in
            FileManager.default.fileExists(atPath: path)
        }
        let fileDelete: @convention(block) (String) -> Bool = { [weak self] path in
            let ok = (try? FileManager.default.removeItem(atPath: path)) != nil
            self?.appendLog(level: "DEBUG", category: "FILE:\(extensionID)", message: "DELETE \(path) -> \(ok)")
            return ok
        }
        let fileDownload: @convention(block) (String, String, String?) -> String = { [weak self] urlString, outputPath, headersJSON in
            guard let self else {
                return Self.encodeJSON(["success": false, "error": "Runtime released", "error_type": "cancelled"])
            }
            if reportDownloadProgress {
                self.setDownloadProgress(0.18, status: "Скачивание аудиофайла...")
            }
            self.appendLog(level: "INFO", category: "FILE:\(extensionID)", message: "DOWNLOAD START \(urlString) -> \(outputPath)\nHeaders: \(headersJSON ?? "{}")")
            let result = self.syncDownloadFile(
                urlString: urlString,
                outputPath: outputPath,
                headersJSON: headersJSON,
                candidateID: activeCandidateID
            )
            self.appendLog(level: "INFO", category: "FILE:\(extensionID)", message: "DOWNLOAD END -> \(result)")
            if reportDownloadProgress {
                self.setDownloadProgress(0.86, status: "Обработка и расшифровка...")
            }
            return result
        }
        let fileDownloadSegments: @convention(block) (String, String, String?) -> String = { [weak self] urlsJSON, outputPath, headersJSON in
            guard let self else {
                return Self.encodeJSON(["success": false, "error": "Runtime released", "error_type": "cancelled"])
            }
            if reportDownloadProgress {
                self.setDownloadProgress(0.16, status: "Скачивание сегментов (\(extLabel))...")
            }
            self.appendLog(level: "INFO", category: "FILE:\(extensionID)", message: "DOWNLOAD SEGMENTS START -> \(outputPath)\nHeaders: \(headersJSON ?? "{}")")
            let result = self.syncDownloadSegments(
                urlsJSON: urlsJSON,
                outputPath: outputPath,
                headersJSON: headersJSON,
                candidateID: activeCandidateID,
                onSegmentProgress: reportDownloadProgress ? { done, total in
                    let frac = Double(done) / Double(max(total, 1))
                    let unified = 0.16 + frac * 0.68
                    let pct = Int((unified * 100).rounded())
                    self.setDownloadProgress(unified, status: "Загрузка (\(extLabel)): \(pct)%")
                } : nil
            )
            self.appendLog(level: "INFO", category: "FILE:\(extensionID)", message: "DOWNLOAD SEGMENTS END -> \(result)")
            if reportDownloadProgress {
                self.setDownloadProgress(0.86, status: "Сборка файла...")
            }
            return result
        }
        let fileTransformPatternedBlocks: @convention(block) (String, String, String?, JSValue?) -> String = { [weak self] inputPath, outputPath, optionsJSON, onProgress in
            self?.appendLog(level: "INFO", category: "FILE:\(extensionID)", message: "TRANSFORM START \(inputPath) -> \(outputPath)")
            let result = Self.syncTransformPatternedBlocks(
                inputPath: inputPath,
                outputPath: outputPath,
                optionsJSON: optionsJSON,
                onProgress: { processed, total in
                    if let onProgress, !onProgress.isNull, !onProgress.isUndefined {
                        onProgress.call(withArguments: [processed, total])
                    }
                }
            )
            self?.appendLog(level: "INFO", category: "FILE:\(extensionID)", message: "TRANSFORM END -> \(result)")
            return result
        }
        context.setObject(fileExists, forKeyedSubscript: "__fileExists" as NSString)
        context.setObject(fileDelete, forKeyedSubscript: "__fileDelete" as NSString)
        context.setObject(fileDownload, forKeyedSubscript: "__fileDownload" as NSString)
        context.setObject(fileDownloadSegments, forKeyedSubscript: "__fileDownloadSegments" as NSString)
        context.setObject(fileTransformPatternedBlocks, forKeyedSubscript: "__fileTransformPatternedBlocks" as NSString)
        context.evaluateScript("""
        var file = {
            exists: function(path) { return __fileExists(String(path || "")); },
            delete: function(path) { return __fileDelete(String(path || "")); },
            download: function(url, outputPath, opts) {
                var headers = opts && opts.headers ? JSON.stringify(opts.headers) : null;
                return JSON.parse(__fileDownload(String(url), String(outputPath), headers));
            },
            downloadSegments: function(urls, outputPath, opts) {
                var headers = opts && opts.headers ? JSON.stringify(opts.headers) : null;
                return JSON.parse(__fileDownloadSegments(JSON.stringify(urls || []), String(outputPath), headers));
            },
            transformPatternedBlocks: function(inputPath, outputPath, opts, onProgress) {
                var optsJSON = opts ? JSON.stringify(opts) : "{}";
                var cb = (typeof onProgress === 'function') ? onProgress : null;
                return JSON.parse(__fileTransformPatternedBlocks(String(inputPath || ""), String(outputPath || ""), optsJSON, cb));
            }
        };
        """)

        context.evaluateScript("""
        function fetch(url, options) {
            var method = (options && options.method) ? String(options.method).toUpperCase() : "GET";
            var headers = (options && options.headers) ? options.headers : null;
            var body = (options && options.body !== undefined) ? String(options.body) : null;
            var res = JSON.parse(__httpRequest(method, String(url), body, headers ? JSON.stringify(headers) : null));
            return {
                ok: res.statusCode >= 200 && res.statusCode < 300,
                status: res.statusCode,
                text: function() { return res.body; },
                json: function() { return JSON.parse(res.body || "{}"); }
            };
        }
        """)
    }

    nonisolated private func syncDownloadFile(
        urlString: String,
        outputPath: String,
        headersJSON: String?,
        candidateID: String?
    ) -> String {
        if isCandidateCancelled(candidateID) {
            return Self.encodeJSON(["success": false, "error": "cancelled", "error_type": "cancelled"])
        }
        guard let url = URL(string: urlString), url.scheme == "https" || url.scheme == "http" else {
            return Self.encodeJSON(["success": false, "error": "Invalid download URL", "error_type": "download_error"])
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 90)
        if let headersJSON,
           let hData = headersJSON.data(using: .utf8),
           let headers = try? JSONSerialization.jsonObject(with: hData) as? [String: Any] {
            for (k, v) in headers { request.setValue(String(describing: v), forHTTPHeaderField: k) }
        }

        let sem = DispatchSemaphore(value: 0)
        var status = 0
        var downloadedTemp: URL?
        var errMsg: String?

        let task = URLSession.shared.downloadTask(with: request) { temp, response, error in
            if let error { errMsg = error.localizedDescription }
            if let http = response as? HTTPURLResponse { status = http.statusCode }
            if let temp {
                let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try? FileManager.default.moveItem(at: temp, to: copy)
                downloadedTemp = copy
            }
            sem.signal()
        }
        cancelLock.withLock { activeDownloadURLTask = task }
        task.resume()
        _ = sem.wait(timeout: .now() + 95)
        cancelLock.withLock {
            if activeDownloadURLTask === task { activeDownloadURLTask = nil }
        }

        if isCandidateCancelled(candidateID) {
            if let downloadedTemp { try? FileManager.default.removeItem(at: downloadedTemp) }
            return Self.encodeJSON(["success": false, "error": "cancelled", "error_type": "cancelled"])
        }

        guard errMsg == nil, (200...299).contains(status), let downloadedTemp else {
            if let downloadedTemp { try? FileManager.default.removeItem(at: downloadedTemp) }
            let type = (status == 401 || status == 403) ? "expired_stream" : "download_error"
            return Self.encodeJSON(["success": false, "error": errMsg ?? "HTTP \(status)", "error_type": type, "statusCode": status])
        }

        let dest = URL(fileURLWithPath: outputPath)
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.moveItem(at: downloadedTemp, to: dest)
            let size = (try? FileManager.default.attributesOfItem(atPath: outputPath)[.size] as? Int64) ?? 0
            return Self.encodeJSON(["success": true, "bytes": size, "statusCode": status])
        } catch {
            try? FileManager.default.removeItem(at: downloadedTemp)
            return Self.encodeJSON(["success": false, "error": error.localizedDescription, "error_type": "download_error"])
        }
    }

    nonisolated private func syncDownloadSegments(
        urlsJSON: String,
        outputPath: String,
        headersJSON: String?,
        candidateID: String?,
        onSegmentProgress: ((Int, Int) -> Void)? = nil
    ) -> String {
        guard let uData = urlsJSON.data(using: .utf8),
              let urlStrings = try? JSONSerialization.jsonObject(with: uData) as? [String],
              !urlStrings.isEmpty else {
            return Self.encodeJSON(["success": false, "error": "Empty segment list", "error_type": "download_error"])
        }

        let headers: [String: String] = {
            guard let headersJSON,
                  let hData = headersJSON.data(using: .utf8),
                  let dict = try? JSONSerialization.jsonObject(with: hData) as? [String: Any] else { return [:] }
            var out: [String: String] = [:]
            for (k, v) in dict { out[k] = String(describing: v) }
            return out
        }()

        let dest = URL(fileURLWithPath: outputPath)
        try? FileManager.default.removeItem(at: dest)
        FileManager.default.createFile(atPath: outputPath, contents: nil)
        guard let handle = FileHandle(forWritingAtPath: outputPath) else {
            return Self.encodeJSON(["success": false, "error": "Cannot open output file", "error_type": "download_error"])
        }
        defer { try? handle.close() }

        var totalBytes: Int64 = 0
        let total = urlStrings.count
        for (index, uStr) in urlStrings.enumerated() {
            if isCandidateCancelled(candidateID) {
                try? FileManager.default.removeItem(at: dest)
                return Self.encodeJSON(["success": false, "error": "cancelled", "error_type": "cancelled"])
            }
            guard let url = URL(string: uStr) else {
                try? FileManager.default.removeItem(at: dest)
                return Self.encodeJSON(["success": false, "error": "Invalid segment URL", "error_type": "download_error"])
            }
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
            headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }

            let sem = DispatchSemaphore(value: 0)
            var status = 0
            var chunk: Data?
            var errMsg: String?

            let task = URLSession.shared.dataTask(with: req) { data, resp, err in
                if let err { errMsg = err.localizedDescription }
                if let http = resp as? HTTPURLResponse { status = http.statusCode }
                chunk = data
                sem.signal()
            }
            cancelLock.withLock { activeDownloadURLTask = task }
            task.resume()
            _ = sem.wait(timeout: .now() + 35)
            cancelLock.withLock {
                if activeDownloadURLTask === task { activeDownloadURLTask = nil }
            }

            if isCandidateCancelled(candidateID) {
                try? FileManager.default.removeItem(at: dest)
                return Self.encodeJSON(["success": false, "error": "cancelled", "error_type": "cancelled"])
            }

            guard errMsg == nil, (200...299).contains(status), let chunk else {
                try? FileManager.default.removeItem(at: dest)
                let type = (status == 401 || status == 403) ? "expired_stream" : "download_error"
                return Self.encodeJSON(["success": false, "error": errMsg ?? "HTTP \(status)", "error_type": type, "statusCode": status])
            }
            handle.write(chunk)
            totalBytes += Int64(chunk.count)
            onSegmentProgress?(index + 1, total)
        }
        return Self.encodeJSON(["success": true, "segments": urlStrings.count, "bytes": totalBytes])
    }

    nonisolated private static func syncTransformPatternedBlocks(
        inputPath: String,
        outputPath: String,
        optionsJSON: String?,
        onProgress: ((Int64, Int64) -> Void)? = nil
    ) -> String {
        guard let optionsData = optionsJSON?.data(using: .utf8),
              let opts = try? JSONSerialization.jsonObject(with: optionsData) as? [String: Any] else {
            return encodeJSON(["success": false, "error": "Invalid transform options"])
        }

        let algorithm = (opts["algorithm"] as? String)?.lowercased() ?? "blowfish"
        let mode = (opts["mode"] as? String)?.lowercased() ?? "cbc"
        let operationStr = (opts["operation"] as? String)?.lowercased() ?? "decrypt"
        let padding = (opts["padding"] as? String)?.lowercased() ?? "none"
        let keyEncoding = (opts["keyEncoding"] as? String)?.lowercased() ?? "hex"
        let ivEncoding = (opts["ivEncoding"] as? String)?.lowercased() ?? "hex"
        let keyStr = (opts["key"] as? String) ?? ""
        let ivStr = (opts["iv"] as? String) ?? ""
        let segmentSize = max(1, (opts["segmentSize"] as? Int) ?? 2048)
        let transformEvery = max(1, (opts["transformEvery"] as? Int) ?? 3)
        let transformOffset = (opts["transformOffset"] as? Int) ?? 0
        let transformPartial = (opts["transformPartial"] as? Bool) ?? false

        guard algorithm == "blowfish", mode == "cbc", padding == "none" else {
            return encodeJSON(["success": false, "error": "Unsupported cipher config: \(algorithm)/\(mode)/\(padding)"])
        }

        func decodeBytes(_ value: String, encoding: String) -> [UInt8]? {
            if encoding == "hex" {
                let chars = Array(value.trimmingCharacters(in: .whitespacesAndNewlines))
                guard chars.count % 2 == 0 else { return nil }
                var out: [UInt8] = []
                out.reserveCapacity(chars.count / 2)
                for i in stride(from: 0, to: chars.count, by: 2) {
                    guard let byte = UInt8(String(chars[i...i + 1]), radix: 16) else { return nil }
                    out.append(byte)
                }
                return out
            } else if encoding == "base64" {
                guard let data = Data(base64Encoded: value) else { return nil }
                return Array(data)
            }
            return Array(value.utf8)
        }

        guard let keyBytes = decodeBytes(keyStr, encoding: keyEncoding), !keyBytes.isEmpty,
              let ivBytes = decodeBytes(ivStr, encoding: ivEncoding), ivBytes.count == kCCBlockSizeBlowfish else {
            return encodeJSON(["success": false, "error": "Invalid key or IV"])
        }

        let ccOperation: CCOperation = (operationStr == "encrypt") ? CCOperation(kCCEncrypt) : CCOperation(kCCDecrypt)
        let fm = FileManager.default
        let outputURL = URL(fileURLWithPath: outputPath)
        let outputDir = outputURL.deletingLastPathComponent()
        try? fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        try? fm.removeItem(at: outputURL)
        guard fm.createFile(atPath: outputPath, contents: nil),
              let inputHandle = FileHandle(forReadingAtPath: inputPath),
              let outputHandle = FileHandle(forWritingAtPath: outputPath) else {
            return encodeJSON(["success": false, "error": "Failed to open input or output file"])
        }
        defer {
            try? inputHandle.close()
            try? outputHandle.close()
        }

        let totalSize = (try? fm.attributesOfItem(atPath: inputPath)[.size] as? Int64) ?? 0
        let reportStep: Int64 = 1_048_576
        var nextReport = reportStep
        var processed: Int64 = 0
        var segmentIndex = 0
        var outBuffer = [UInt8](repeating: 0, count: segmentSize)

        do {
            while true {
                guard let chunk = try inputHandle.read(upToCount: segmentSize), !chunk.isEmpty else {
                    break
                }

                let isFullSegment = chunk.count == segmentSize
                let matchesPattern = ((segmentIndex - transformOffset) % transformEvery) == 0
                let shouldTransform = matchesPattern && (isFullSegment || transformPartial) && (chunk.count % kCCBlockSizeBlowfish == 0)

                if shouldTransform {
                    var numBytesMoved = 0
                    let status = chunk.withUnsafeBytes { inRaw -> CCCryptorStatus in
                        guard let inPtr = inRaw.baseAddress else { return CCCryptorStatus(kCCParamError) }
                        return CCCrypt(
                            ccOperation,
                            CCAlgorithm(kCCAlgorithmBlowfish),
                            CCOptions(0),
                            keyBytes,
                            keyBytes.count,
                            ivBytes,
                            inPtr,
                            chunk.count,
                            &outBuffer,
                            outBuffer.count,
                            &numBytesMoved
                        )
                    }
                    guard status == kCCSuccess else {
                        try? fm.removeItem(at: outputURL)
                        return encodeJSON(["success": false, "error": "Blowfish CCCrypt failed with status \(status)"])
                    }
                    try outputHandle.write(contentsOf: Data(bytes: outBuffer, count: numBytesMoved))
                } else {
                    try outputHandle.write(contentsOf: chunk)
                }

                processed += Int64(chunk.count)
                segmentIndex += 1
                if processed >= nextReport {
                    onProgress?(processed, totalSize)
                    nextReport = processed + reportStep
                }
            }
        } catch {
            try? fm.removeItem(at: outputURL)
            return encodeJSON(["success": false, "error": error.localizedDescription])
        }

        onProgress?(processed, totalSize)
        return encodeJSON(["success": true, "path": outputPath, "bytes": processed])
    }

    nonisolated static func parseCandidates(
        from data: Data,
        extensionID: String
    ) -> ([RemoteTrackCandidate], Set<String>) {
        guard let root = try? JSONSerialization.jsonObject(with: data) else { return ([], []) }

        let items: [[String: Any]]
        if let array = root as? [[String: Any]] {
            items = array
        } else if let dict = root as? [String: Any],
                  let nested = (dict["tracks"] as? [[String: Any]])
                    ?? (dict["items"] as? [[String: Any]])
                    ?? (dict["results"] as? [[String: Any]]) {
            items = nested
        } else {
            return ([], [])
        }

        var lyricsIDs: Set<String> = []

        let candidates: [RemoteTrackCandidate] = items.compactMap { item in
            if let itemType = (item["item_type"] as? String)?.lowercased(),
               !itemType.isEmpty, itemType != "track" {
                return nil
            }

            let title = (item["title"] as? String) ?? (item["name"] as? String) ?? "Без названия"
            let artist = (item["artist"] as? String) ?? (item["artists"] as? String) ?? (item["artist_name"] as? String) ?? "Неизвестный исполнитель"
            let album = (item["album"] as? String) ?? (item["album_name"] as? String) ?? ""

            let providerTrackID = (item["tidal_id"] as? String)
                ?? (item["id"] as? String)
                ?? ""
            let directURL = (item["download_url"] as? String)
                ?? (item["downloadURL"] as? String)
                ?? (item["url"] as? String)
                ?? ""

            let downloadTarget = directURL.isEmpty ? providerTrackID : directURL
            guard !downloadTarget.isEmpty else { return nil }

            let id = providerTrackID.isEmpty ? "\(extensionID)-\(downloadTarget.hashValue)" : providerTrackID
            let duration: TimeInterval = {
                if let ms = item["duration_ms"] as? Double, ms > 0 { return ms / 1000.0 }
                if let ms = item["duration_ms"] as? Int, ms > 0 { return Double(ms) / 1000.0 }
                if let sec = item["duration"] as? TimeInterval, sec > 0 { return sec }
                if let sec = item["duration_sec"] as? TimeInterval, sec > 0 { return sec }
                return 0
            }()

            let quality = (item["audio_quality"] as? String)
                ?? (item["quality"] as? String)
                ?? (item["format"] as? String)?.uppercased()
                ?? "LOSSLESS"
            let cleanQuality = quality.isEmpty ? "LOSSLESS" : quality

            let headers = item["headers"] as? [String: String]
            let artworkURL = (item["artwork_url"] as? String)
                ?? (item["cover_url"] as? String)
                ?? (item["images"] as? String)
                ?? (item["cover"] as? String)

            let releaseDate: String? = {
                if let s = item["release_date"] as? String, !s.isEmpty { return s }
                if let s = item["releaseDate"] as? String, !s.isEmpty { return s }
                if let s = item["date"] as? String, !s.isEmpty { return s }
                if let y = item["year"] as? Int, y > 0 { return String(y) }
                if let s = item["year"] as? String, !s.isEmpty { return s }
                return nil
            }()

            let previewURL: String? = {
                if let s = item["preview_url"] as? String, !s.isEmpty { return s }
                if let s = item["preview"] as? String, !s.isEmpty { return s }
                return nil
            }()

            let hasLyricsFlag: Bool = {
                if (item["has_lyrics"] as? Bool) == true { return true }
                if (item["lyrics_available"] as? Bool) == true { return true }
                if (item["synced_lyrics_available"] as? Bool) == true { return true }
                for key in ["lyrics", "synced_lyrics", "lrc", "lyrics_lrc"] {
                    if let s = item[key] as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        return true
                    }
                }
                return false
            }()
            if hasLyricsFlag {
                lyricsIDs.insert(id)
            }

            return RemoteTrackCandidate(
                id: id,
                extensionID: extensionID,
                title: title,
                artist: artist,
                album: album,
                duration: duration,
                qualityBadge: cleanQuality,
                fileExtension: "m4a",
                downloadURL: downloadTarget,
                headers: headers,
                artworkURL: artworkURL,
                releaseDate: releaseDate,
                previewURL: previewURL
            )
        }

        return (candidates, lyricsIDs)
    }

    nonisolated static func stringifyHeaders(_ raw: [AnyHashable: Any]) -> [String: String] {
        var out: [String: String] = [:]
        for (k, v) in raw {
            out[String(describing: k)] = String(describing: v)
        }
        return out
    }

    nonisolated static func jsonLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let arrayString = String(data: data, encoding: .utf8),
              arrayString.count >= 2 else {
            return "\"\""
        }
        return String(arrayString.dropFirst().dropLast())
    }

    nonisolated static func encodeJSON(_ dict: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }
}

enum ALACConverterBridge {
    static func fourCCString(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF)
        ]
        return String(bytes: bytes, encoding: .ascii) ?? String(format: "0x%08X", code)
    }

    static func isALACFile(url: URL) async -> Bool {
        guard url.pathExtension.lowercased() == "m4a" else { return false }
        let asset = AVURLAsset(url: url)
        guard let audioTracks = try? await asset.loadTracks(withMediaType: .audio),
              let track = audioTracks.first,
              let formatDescriptions = try? await track.load(.formatDescriptions),
              let rawDesc = formatDescriptions.first else {
            return false
        }
        let subType = CMFormatDescriptionGetMediaSubType(rawDesc)
        return subType == kAudioFormatAppleLossless
    }

    private static func resolveBitDepth(
        subType: FourCharCode,
        asbd: AudioStreamBasicDescription,
        hintedBitDepth: Int?
    ) -> Int {
        if subType == kAudioFormatAppleLossless {
            switch asbd.mFormatFlags {
            case kAppleLosslessFormatFlag_16BitSourceData:
                return 16
            case kAppleLosslessFormatFlag_20BitSourceData,
                 kAppleLosslessFormatFlag_24BitSourceData,
                 kAppleLosslessFormatFlag_32BitSourceData:
                return 24
            default:
                break
            }
        }
        if asbd.mBitsPerChannel >= 24 {
            return 24
        } else if asbd.mBitsPerChannel == 16 {
            return 16
        }
        return (hintedBitDepth ?? 0) >= 24 ? 24 : 16
    }

    static func remuxOrConvertToALAC(
        sourceURL: URL,
        destinationURL: URL,
        isAlreadyALAC: Bool,
        hintedBitDepth: Int?,
        hintedSampleRate: Double?,
        metadata: [AVMetadataItem],
        log: @escaping (String, String) -> Void
    ) async throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }

        let asset = AVURLAsset(url: sourceURL)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard let audioTrack = audioTracks.first else {
            log("ERROR", "В исходном файле нет аудиодорожки: \(sourceURL.path)")
            throw ExtensionError.fileWriteFailed("В файле отсутствует аудиодорожка для обработки ALAC.")
        }

        let formatDescriptions = try await audioTrack.load(.formatDescriptions)
        let rawDesc = formatDescriptions.first

        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: destinationURL, fileType: .m4a)
        if !metadata.isEmpty {
            writer.metadata = metadata
        }

        let readerOutput: AVAssetReaderTrackOutput
        let writerInput: AVAssetWriterInput

        if isAlreadyALAC, let rawDesc {
            if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(rawDesc)?.pointee {
                let subType = CMFormatDescriptionGetMediaSubType(rawDesc)
                let detectedBits = resolveBitDepth(subType: subType, asbd: asbd, hintedBitDepth: hintedBitDepth)
                log("INFO", "ALAC passthrough ремукс без перекодирования: subType=\(fourCCString(subType)), sampleRate=\(asbd.mSampleRate), channels=\(asbd.mChannelsPerFrame), formatFlags=\(asbd.mFormatFlags), detectedBitDepth=\(detectedBits)")
            } else {
                log("INFO", "ALAC passthrough ремукс без перекодирования")
            }

            readerOutput = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
            writerInput = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: rawDesc)
        } else {
            var sampleRate: Double = (hintedSampleRate ?? 0) > 0 ? hintedSampleRate! : 44_100
            var channels: Int = 2
            var bitDepth: Int = (hintedBitDepth ?? 0) >= 24 ? 24 : 16

            if let rawDesc {
                let subType = CMFormatDescriptionGetMediaSubType(rawDesc)
                if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(rawDesc)?.pointee {
                    if asbd.mSampleRate > 0 { sampleRate = asbd.mSampleRate }
                    if asbd.mChannelsPerFrame > 0 { channels = Int(asbd.mChannelsPerFrame) }
                    bitDepth = resolveBitDepth(subType: subType, asbd: asbd, hintedBitDepth: hintedBitDepth)
                    log("INFO", "ASBD источника: subType=\(fourCCString(subType)), sampleRate=\(asbd.mSampleRate), channels=\(asbd.mChannelsPerFrame), bitsPerChannel=\(asbd.mBitsPerChannel), formatFlags=\(asbd.mFormatFlags) -> target=\(bitDepth)bit/\(Int(sampleRate))Hz/\(channels)ch")
                } else {
                    log("WARN", "ASBD пуст, subType=\(fourCCString(subType)) -> fallback \(bitDepth)bit/\(Int(sampleRate))Hz/\(channels)ch")
                }
            }

            let readerOutputSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: bitDepth,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
            readerOutput = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: readerOutputSettings)

            let writerInputSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatAppleLossless,
                AVEncoderBitDepthHintKey: bitDepth,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels
            ]
            writerInput = AVAssetWriterInput(mediaType: .audio, outputSettings: writerInputSettings)
        }

        readerOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(readerOutput) else {
            log("ERROR", "reader.canAdd(readerOutput) == false")
            throw ExtensionError.fileWriteFailed("Не удалось настроить чтение аудиодорожки для ALAC.")
        }
        reader.add(readerOutput)

        writerInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(writerInput) else {
            log("ERROR", "writer.canAdd(writerInput) == false")
            throw ExtensionError.fileWriteFailed("Не удалось настроить запись ALAC (.m4a).")
        }
        writer.add(writerInput)

        guard reader.startReading() else {
            let err = reader.error ?? ExtensionError.fileWriteFailed("Не удалось запустить чтение исходного файла.")
            log("ERROR", "reader.startReading() failed: \(err.localizedDescription)")
            throw err
        }
        guard writer.startWriting() else {
            let err = writer.error ?? ExtensionError.fileWriteFailed("Не удалось запустить запись ALAC.")
            log("ERROR", "writer.startWriting() failed: \(err.localizedDescription)")
            throw err
        }
        writer.startSession(atSourceTime: .zero)
        log("INFO", "Старт обработки: \(sourceURL.lastPathComponent) -> \(destinationURL.lastPathComponent) (passthrough=\(isAlreadyALAC))")

        let queue = DispatchQueue(label: "losslessplayer.alac.transcode", qos: .userInitiated)
        let lock = NSLock()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var didFinish = false
            var sampleCount = 0

            func complete(_ result: Result<Void, Error>) {
                let shouldResume: Bool = lock.withLock {
                    if didFinish { return false }
                    didFinish = true
                    return true
                }
                guard shouldResume else { return }
                switch result {
                case .success:
                    continuation.resume(returning: ())
                case .failure(let error):
                    try? FileManager.default.removeItem(at: destinationURL)
                    continuation.resume(throwing: error)
                }
            }

            nonisolated(unsafe) let safeWriterInput = writerInput
            nonisolated(unsafe) let safeReaderOutput = readerOutput
            nonisolated(unsafe) let safeWriter = writer
            nonisolated(unsafe) let safeReader = reader

            safeWriterInput.requestMediaDataWhenReady(on: queue) {
                let alreadyDone = lock.withLock { didFinish }
                if alreadyDone { return }

                while safeWriterInput.isReadyForMoreMediaData {
                    if let sampleBuffer = safeReaderOutput.copyNextSampleBuffer() {
                        sampleCount += 1
                        if !safeWriterInput.append(sampleBuffer) {
                            let writerErr = safeWriter.error?.localizedDescription ?? "unknown"
                            let readerErr = safeReader.error?.localizedDescription ?? "none"
                            log("ERROR", "writerInput.append() failed на сэмпле #\(sampleCount): writerStatus=\(safeWriter.status.rawValue), writerErr=\(writerErr), readerStatus=\(safeReader.status.rawValue), readerErr=\(readerErr)")
                            safeReader.cancelReading()
                            safeWriter.cancelWriting()
                            complete(.failure(safeWriter.error ?? ExtensionError.fileWriteFailed("Ошибка записи ALAC-сэмпла.")))
                            return
                        }
                    } else {
                        let shouldMark = lock.withLock {
                            if didFinish { return false }
                            return true
                        }
                        if !shouldMark { return }

                        safeWriterInput.markAsFinished()
                        let readerStatus = safeReader.status
                        let readerError = safeReader.error
                        log("INFO", "Чтение завершено: samples=\(sampleCount), readerStatus=\(readerStatus.rawValue), writerStatus=\(safeWriter.status.rawValue). Вызов finishWriting()...")

                        safeWriter.finishWriting {
                            if readerStatus == .failed {
                                log("ERROR", "reader failed после чтения: \(readerError?.localizedDescription ?? "unknown")")
                                complete(.failure(readerError ?? ExtensionError.fileWriteFailed("Ошибка чтения исходного аудио.")))
                            } else if safeWriter.status == .completed {
                                log("INFO", "writer.finishWriting() completed, записано сэмплов: \(sampleCount)")
                                complete(.success(()))
                            } else {
                                log("ERROR", "writer.finishWriting() failed: status=\(safeWriter.status.rawValue), error=\(safeWriter.error?.localizedDescription ?? "unknown")")
                                complete(.failure(safeWriter.error ?? ExtensionError.fileWriteFailed("Не удалось завершить запись ALAC.")))
                            }
                        }
                        return
                    }
                }
            }
        }
    }
}
