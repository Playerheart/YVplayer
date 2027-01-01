import Foundation
import JavaScriptCore
import CryptoKit
import Combine

@MainActor
final class ExtensionRuntime: ObservableObject {
    @Published private(set) var isSearching = false
    @Published private(set) var downloadingCandidateIDs: Set<String> = []
    @Published var lastStatus: String?

    private let fm = FileManager.default
    private let workerQueue = DispatchQueue(label: "losslessplayer.extension.runtime", qos: .userInitiated)
    private var lastSearchExtensions: [String: InstalledExtension] = [:]

    func search(
        query: String,
        using extensions: [InstalledExtension],
        store: ExtensionStore
    ) async -> [RemoteTrackCandidate] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !extensions.isEmpty else {
            return []
        }

        isSearching = true
        lastStatus = nil

        var allResults: [RemoteTrackCandidate] = []
        var failedCount = 0

        for ext in extensions {
            guard let script = store.readEntryScript(for: ext), !script.isEmpty else {
                failedCount += 1
                continue
            }
            lastSearchExtensions[ext.id] = ext

            do {
                let items = try await executeSearch(query: trimmed, script: script, ext: ext)
                allResults.append(contentsOf: items)
            } catch {
                failedCount += 1
                lastStatus = "Ошибка \(ext.displayName): \(error.localizedDescription)"
            }
        }

        isSearching = false
        if allResults.isEmpty && failedCount > 0 && lastStatus == nil {
            lastStatus = "Плагины не вернули результатов (ошибок: \(failedCount))."
        } else if !allResults.isEmpty {
            lastStatus = "Найдено треков: \(allResults.count)."
        }

        return allResults
    }

    func downloadTrack(
        _ candidate: RemoteTrackCandidate,
        to tracksDirectory: URL,
        store: ExtensionStore? = nil
    ) async throws -> URL {
        downloadingCandidateIDs.insert(candidate.id)
        defer { downloadingCandidateIDs.remove(candidate.id) }

        if !fm.fileExists(atPath: tracksDirectory.path) {
            try fm.createDirectory(at: tracksDirectory, withIntermediateDirectories: true)
        }

        // Если плагин вернул прямую ссылку (упрощённые плагины)
        if let directURL = URL(string: candidate.downloadURL),
           directURL.scheme == "https" || directURL.scheme == "http" {
            let saved = try await downloadDirectHTTP(
                url: directURL,
                candidate: candidate,
                to: tracksDirectory
            )
            lastStatus = "Сохранено: \(saved.lastPathComponent)"
            return saved
        }

        // Двухшаговый контракт Mornye: download(trackID, quality, outputPath, onProgress, options)
        let ext = store?.installedExtension(id: candidate.extensionID)
            ?? lastSearchExtensions[candidate.extensionID]
        guard let ext, let script = store?.readEntryScript(for: ext), !script.isEmpty else {
            throw ExtensionError.archiveInvalid("Скрипт плагина «\(candidate.extensionID)» недоступен.")
        }

        let baseName = sanitizedFileName("\(candidate.artist) - \(candidate.title)")
        let outputURL = uniqueDestinationURL(
            in: tracksDirectory,
            baseName: baseName,
            fileExtension: candidate.fileExtension.isEmpty ? "flac" : candidate.fileExtension
        )

        let rawTrackID = candidate.downloadURL.isEmpty ? candidate.id : candidate.downloadURL
        let savedPath = try await executePluginDownload(
            trackID: rawTrackID,
            quality: "LOSSLESS",
            outputPath: outputURL.path,
            script: script,
            ext: ext
        )

        let savedURL = URL(fileURLWithPath: savedPath)
        lastStatus = "Сохранено: \(savedURL.lastPathComponent)"
        return savedURL
    }

    // MARK: - Direct HTTP fallback

    private func downloadDirectHTTP(
        url: URL,
        candidate: RemoteTrackCandidate,
        to tracksDirectory: URL
    ) async throws -> URL {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 90)
        request.setValue("LosslessPlayer/1.0", forHTTPHeaderField: "User-Agent")
        candidate.headers?.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }

        let (tempURL, response) = try await URLSession.shared.download(for: request)
        defer { try? fm.removeItem(at: tempURL) }

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw ExtensionError.badHTTPStatus(http.statusCode)
        }

        let fileExt = resolvedFileExtension(for: candidate, response: response, sourceURL: url)
        let baseName = sanitizedFileName("\(candidate.artist) - \(candidate.title)")
        let destinationURL = uniqueDestinationURL(in: tracksDirectory, baseName: baseName, fileExtension: fileExt)
        try fm.moveItem(at: tempURL, to: destinationURL)
        return destinationURL
    }

    // MARK: - JS Execution

    private func executeSearch(
        query: String,
        script: String,
        ext: InstalledExtension
    ) async throws -> [RemoteTrackCandidate] {
        try await withCheckedThrowingContinuation { continuation in
            workerQueue.async {
                guard let context = JSContext() else {
                    continuation.resume(returning: [])
                    return
                }

                var jsErrorMessage: String?
                context.exceptionHandler = { _, exception in
                    jsErrorMessage = exception?.toString()
                }

                self.installHostBridge(into: context, extensionID: ext.id)
                context.evaluateScript(script)

                if let jsErrorMessage {
                    continuation.resume(throwing: ExtensionError.archiveInvalid(jsErrorMessage))
                    return
                }

                // Вызываем initialize({}), если зарегистрирован
                _ = context.evaluateScript("""
                (function() {
                    var ext = globalThis.__registeredExtension;
                    if (ext && typeof ext.initialize === 'function') {
                        try { ext.initialize({}); } catch (e) {}
                    }
                })();
                """)

                let escapedQuery = Self.jsonLiteral(query)
                let invocation = """
                (function() {
                    var ext = globalThis.__registeredExtension;
                    var result = null;
                    if (ext && typeof ext.searchTracks === 'function') {
                        result = ext.searchTracks(\(escapedQuery), 20);
                    } else if (ext && typeof ext.customSearch === 'function') {
                        result = ext.customSearch(\(escapedQuery), { filter: "track", limit: 20 });
                    } else if (typeof searchTracks === 'function') {
                        result = searchTracks(\(escapedQuery), 20);
                    } else if (typeof search === 'function') {
                        result = search(\(escapedQuery));
                    }
                    return JSON.stringify(result || []);
                })();
                """

                if let rawValue = context.evaluateScript(invocation),
                   let jsonString = rawValue.toString(),
                   jsonString != "null",
                   jsonString != "undefined",
                   let data = jsonString.data(using: .utf8) {
                    let parsed = Self.parseCandidates(from: data, extensionID: ext.id)
                    continuation.resume(returning: parsed)
                    return
                }

                if let jsErrorMessage {
                    continuation.resume(throwing: ExtensionError.archiveInvalid(jsErrorMessage))
                    return
                }

                continuation.resume(returning: [])
            }
        }
    }

    private func executePluginDownload(
        trackID: String,
        quality: String,
        outputPath: String,
        script: String,
        ext: InstalledExtension
    ) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            workerQueue.async {
                guard let context = JSContext() else {
                    continuation.resume(throwing: ExtensionError.archiveInvalid("Не удалось создать JSContext."))
                    return
                }

                var jsErrorMessage: String?
                context.exceptionHandler = { _, exception in
                    jsErrorMessage = exception?.toString()
                }

                self.installHostBridge(into: context, extensionID: ext.id)
                context.evaluateScript(script)

                if let jsErrorMessage {
                    continuation.resume(throwing: ExtensionError.archiveInvalid(jsErrorMessage))
                    return
                }

                let escapedID = Self.jsonLiteral(trackID)
                let escapedQuality = Self.jsonLiteral(quality)
                let escapedPath = Self.jsonLiteral(outputPath)

                let invocation = """
                (function() {
                    var ext = globalThis.__registeredExtension;
                    if (ext && typeof ext.initialize === 'function') {
                        try { ext.initialize({}); } catch (e) {}
                    }
                    if (!ext || typeof ext.download !== 'function') {
                        return JSON.stringify({ success: false, error_message: "Плагин не реализует метод download()." });
                    }
                    var res = ext.download(\(escapedID), \(escapedQuality), \(escapedPath), function() {}, { allowFallback: true });
                    return JSON.stringify(res || { success: false, error_message: "Пустой ответ от download()." });
                })();
                """

                guard let raw = context.evaluateScript(invocation)?.toString(),
                      let data = raw.data(using: .utf8),
                      let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    continuation.resume(throwing: ExtensionError.archiveInvalid(jsErrorMessage ?? "Не удалось разобрать ответ плагина."))
                    return
                }

                let success = (dict["success"] as? Bool) ?? false
                if success, let filePath = dict["file_path"] as? String, !filePath.isEmpty {
                    continuation.resume(returning: filePath)
                } else {
                    let message = (dict["error_message"] as? String) ?? "Не удалось скачать трек."
                    continuation.resume(throwing: ExtensionError.fileWriteFailed(message))
                }
            }
        }
    }

    // MARK: - Mornye Host Bridge

    private func installHostBridge(into context: JSContext, extensionID: String) {
        let storagePrefix = "losslessplayer.ext.storage.\(extensionID)."

        // registerExtension
        context.evaluateScript("""
        globalThis.__registeredExtension = null;
        function registerExtension(obj) {
            globalThis.__registeredExtension = obj || null;
        }
        """)

        // btoa / atob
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

        // log + console
        let noopLog: @convention(block) (String) -> Void = { _ in }
        let logObj = JSValue(newObjectIn: context)
        for level in ["info", "warn", "error", "debug"] {
            logObj?.setObject(noopLog, forKeyedSubscript: level as NSString)
        }
        context.setObject(logObj, forKeyedSubscript: "log" as NSString)

        let consoleObj = JSValue(newObjectIn: context)
        for level in ["log", "warn", "error", "debug"] {
            consoleObj?.setObject(noopLog, forKeyedSubscript: level as NSString)
        }
        context.setObject(consoleObj, forKeyedSubscript: "console" as NSString)

        // storage
        let storageGet: @convention(block) (String) -> String? = { key in
            UserDefaults.standard.string(forKey: storagePrefix + key)
        }
        let storageSet: @convention(block) (String, String) -> Void = { key, value in
            UserDefaults.standard.set(value, forKey: storagePrefix + key)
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

        // utils
        let sha256Block: @convention(block) (String) -> String = { input in
            let digest = SHA256.hash(data: Data(input.utf8))
            return digest.map { String(format: "%02x", $0) }.joined()
        }
        let sleepBlock: @convention(block) (Int) -> Bool = { ms in
            Thread.sleep(forTimeInterval: Double(max(0, ms)) / 1000.0)
            return true
        }
        context.setObject(sha256Block, forKeyedSubscript: "__sha256" as NSString)
        context.setObject(sleepBlock, forKeyedSubscript: "__sleep" as NSString)
        context.evaluateScript("""
        var utils = {
            appUserAgent: function() { return "LosslessPlayer/1.0 (iOS)"; },
            randomUserAgent: function() { return "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"; },
            appVersion: function() { return "1.0.0"; },
            sha256: function(s) { return __sha256(String(s || "")); },
            base64Decode: function(s) { return atob(String(s || "")); },
            sleep: function(ms) { return __sleep(Number(ms || 0)); },
            isDownloadCancelled: function() { return false; },
            isRequestCancelled: function() { return false; },
            getResolutionRemainingMs: function() { return 90000; }
        };
        """)

        // http (GET / POST)
        let httpRequest: @convention(block) (String, String, String?, String?) -> String = { method, urlString, body, headersJSON in
            guard let url = URL(string: urlString),
                  url.scheme == "https" || url.scheme == "http" else {
                return Self.encodeJSON(["statusCode": 0, "body": "", "error": "Invalid URL"])
            }

            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            request.httpMethod = method

            if let headersJSON,
               let hData = headersJSON.data(using: .utf8),
               let headers = try? JSONSerialization.jsonObject(with: hData) as? [String: Any] {
                for (k, v) in headers {
                    request.setValue(String(describing: v), forHTTPHeaderField: k)
                }
            }
            if let body, method.uppercased() != "GET" {
                request.httpBody = body.data(using: .utf8)
            }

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
                    for (k, v) in http.allHeaderFields {
                        responseHeaders[String(describing: k)] = String(describing: v)
                    }
                }
                if let data {
                    bodyString = String(data: data, encoding: .utf8) ?? ""
                }
                semaphore.signal()
            }
            task.resume()
            _ = semaphore.wait(timeout: .now() + 25)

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
            }
        };
        """)

        // file (exists / delete / download / downloadSegments)
        let fileExists: @convention(block) (String) -> Bool = { path in
            FileManager.default.fileExists(atPath: path)
        }
        let fileDelete: @convention(block) (String) -> Bool = { path in
            (try? FileManager.default.removeItem(atPath: path)) != nil
        }
        let fileDownload: @convention(block) (String, String, String?) -> String = { urlString, outputPath, headersJSON in
            Self.syncDownloadFile(urlString: urlString, outputPath: outputPath, headersJSON: headersJSON)
        }
        let fileDownloadSegments: @convention(block) (String, String, String?) -> String = { urlsJSON, outputPath, headersJSON in
            Self.syncDownloadSegments(urlsJSON: urlsJSON, outputPath: outputPath, headersJSON: headersJSON)
        }
        context.setObject(fileExists, forKeyedSubscript: "__fileExists" as NSString)
        context.setObject(fileDelete, forKeyedSubscript: "__fileDelete" as NSString)
        context.setObject(fileDownload, forKeyedSubscript: "__fileDownload" as NSString)
        context.setObject(fileDownloadSegments, forKeyedSubscript: "__fileDownloadSegments" as NSString)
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
            }
        };
        """)

        // fetch polyfill for simpler plugins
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

    // MARK: - Sync File Helpers

    private static func syncDownloadFile(urlString: String, outputPath: String, headersJSON: String?) -> String {
        guard let url = URL(string: urlString), url.scheme == "https" || url.scheme == "http" else {
            return encodeJSON(["success": false, "error": "Invalid download URL", "error_type": "download_error"])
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
        task.resume()
        _ = sem.wait(timeout: .now() + 95)

        guard errMsg == nil, (200...299).contains(status), let downloadedTemp else {
            if let downloadedTemp { try? FileManager.default.removeItem(at: downloadedTemp) }
            let type = (status == 401 || status == 403) ? "expired_stream" : "download_error"
            return encodeJSON(["success": false, "error": errMsg ?? "HTTP \(status)", "error_type": type])
        }

        let dest = URL(fileURLWithPath: outputPath)
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.moveItem(at: downloadedTemp, to: dest)
            return encodeJSON(["success": true])
        } catch {
            try? FileManager.default.removeItem(at: downloadedTemp)
            return encodeJSON(["success": false, "error": error.localizedDescription, "error_type": "download_error"])
        }
    }

    private static func syncDownloadSegments(urlsJSON: String, outputPath: String, headersJSON: String?) -> String {
        guard let uData = urlsJSON.data(using: .utf8),
              let urlStrings = try? JSONSerialization.jsonObject(with: uData) as? [String],
              !urlStrings.isEmpty else {
            return encodeJSON(["success": false, "error": "Empty segment list", "error_type": "download_error"])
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
            return encodeJSON(["success": false, "error": "Cannot open output file", "error_type": "download_error"])
        }
        defer { try? handle.close() }

        for uStr in urlStrings {
            guard let url = URL(string: uStr) else {
                try? FileManager.default.removeItem(at: dest)
                return encodeJSON(["success": false, "error": "Invalid segment URL", "error_type": "download_error"])
            }
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
            headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }

            let sem = DispatchSemaphore(value: 0)
            var status = 0
            var chunk: Data?
            var errMsg: String?

            URLSession.shared.dataTask(with: req) { data, resp, err in
                if let err { errMsg = err.localizedDescription }
                if let http = resp as? HTTPURLResponse { status = http.statusCode }
                chunk = data
                sem.signal()
            }.resume()
            _ = sem.wait(timeout: .now() + 35)

            guard errMsg == nil, (200...299).contains(status), let chunk else {
                try? FileManager.default.removeItem(at: dest)
                let type = (status == 401 || status == 403) ? "expired_stream" : "download_error"
                return encodeJSON(["success": false, "error": errMsg ?? "HTTP \(status)", "error_type": type])
            }
            handle.write(chunk)
        }
        return encodeJSON(["success": true])
    }

    // MARK: - Candidate Parsing

    private static func parseCandidates(from data: Data, extensionID: String) -> [RemoteTrackCandidate] {
        guard let root = try? JSONSerialization.jsonObject(with: data) else { return [] }

        let items: [[String: Any]]
        if let array = root as? [[String: Any]] {
            items = array
        } else if let dict = root as? [String: Any],
                  let nested = (dict["tracks"] as? [[String: Any]])
                    ?? (dict["items"] as? [[String: Any]])
                    ?? (dict["results"] as? [[String: Any]]) {
            items = nested
        } else {
            return []
        }

        return items.compactMap { item in
            // Фильтруем альбомы/артистов/плейлисты, если вернулся смешанный поиск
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

            // В downloadURL сохраняем либо прямую ссылку, либо ID трека для 2-шагового download()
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

            let ext = ((item["ext"] as? String)
                ?? (item["file_extension"] as? String)
                ?? (item["format"] as? String)
                ?? "flac")
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                .lowercased()
            let headers = item["headers"] as? [String: String]
            let artworkURL = (item["artwork_url"] as? String)
                ?? (item["cover_url"] as? String)
                ?? (item["images"] as? String)
                ?? (item["cover"] as? String)

            return RemoteTrackCandidate(
                id: id,
                extensionID: extensionID,
                title: title,
                artist: artist,
                album: album,
                duration: duration,
                qualityBadge: cleanQuality,
                fileExtension: ext.isEmpty ? "flac" : ext,
                downloadURL: downloadTarget,
                headers: headers,
                artworkURL: artworkURL
            )
        }
    }

    // MARK: - Utilities

    private func resolvedFileExtension(
        for candidate: RemoteTrackCandidate,
        response: URLResponse,
        sourceURL: URL
    ) -> String {
        let fromURL = sourceURL.pathExtension.lowercased()
        if ["flac", "wav", "m4a", "mp3", "alac", "aac", "ogg", "opus"].contains(fromURL) {
            return fromURL
        }
        if let mime = response.mimeType?.lowercased() {
            if mime.contains("flac") { return "flac" }
            if mime.contains("wav") { return "wav" }
            if mime.contains("mp4") || mime.contains("m4a") || mime.contains("aac") { return "m4a" }
            if mime.contains("mpeg") || mime.contains("mp3") { return "mp3" }
        }
        return candidate.fileExtension.isEmpty ? "flac" : candidate.fileExtension
    }

    private func sanitizedFileName(_ raw: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let cleaned = raw.components(separatedBy: forbidden).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "track_\(Int(Date().timeIntervalSince1970))" : cleaned
    }

    private func uniqueDestinationURL(in directory: URL, baseName: String, fileExtension: String) -> URL {
        var candidate = directory.appendingPathComponent("\(baseName).\(fileExtension)")
        var index = 1
        while fm.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(baseName) (\(index)).\(fileExtension)")
            index += 1
        }
        return candidate
    }

    private static func jsonLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let arrayString = String(data: data, encoding: .utf8),
              arrayString.count >= 2 else {
            return "\"\""
        }
        return String(arrayString.dropFirst().dropLast())
    }

    private static func encodeJSON(_ dict: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }
}
